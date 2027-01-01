import 'dart:convert';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:splitken_core/splitken_core.dart';

import 'store.dart';

/// The most operations 1 sync request may send.
const int maxOpsPerSync = 500;

/// The most members a group may have, founders included.
const int maxMembers = 50;

/// The most bytes a request body may hold.
const int maxBodyBytes = 1 << 20;

/// The HTTP API. See `api/openapi.yaml` for the full description.
Handler buildApi(Store store, {String Function()? newId}) {
  final makeId = newId ?? newGroupId;
  final router = Router()
    ..get('/health', (Request _) => _json(200, {'status': 'ok'}))
    ..post('/v1/groups', (Request request) async {
      final body = await _body(request);
      final name = body['name'];
      final currency = body['currency'];
      final members = body['members'];
      if (name is! String || name.trim().isEmpty || name.length > 80) {
        throw _ApiError(
          422,
          'bad_group',
          'A group name is 1 to 80 characters.',
        );
      }
      if (currency is! String || !RegExp(r'^[A-Z]{3}$').hasMatch(currency)) {
        throw _ApiError(
          422,
          'bad_group',
          'currency is a 3-letter ISO 4217 code such as CAD.',
        );
      }
      if (members is! List || members.isEmpty || members.length > maxMembers) {
        throw _ApiError(
          422,
          'bad_group',
          'A group starts with 1 to $maxMembers members.',
        );
      }
      final founders = <Member>[];
      for (final (i, m) in members.indexed) {
        if (m is! String || m.trim().isEmpty || m.length > 60) {
          throw _ApiError(
            422,
            'bad_member',
            'A member name is 1 to 60 characters.',
          );
        }
        founders.add(Member('m${i + 1}', m.trim()));
      }
      // 2 founders with 1 name could not be told apart in balances or
      // settle-up lines. Case does not count: Ana and ana are 1 name, as
      // nameKey says.
      final names = <String>{};
      for (final f in founders) {
        if (!names.add(nameKey(f.name))) {
          throw _ApiError(
            422,
            'bad_member',
            '"${f.name}" is listed twice. Each member needs a name of their own.',
          );
        }
      }
      final group = Group(
        id: makeId(),
        name: name.trim(),
        currency: currency,
        founders: founders,
      );
      await store.createGroup(group);
      return _json(201, {...group.toJson(), 'seq': 0});
    })
    ..get('/v1/groups/<id>', (Request request, String id) async {
      final group = await _group(store, id);
      final ops = await store.opsSince(id, 0);
      final state = fold(group.founders, ops);
      return _json(200, {
        ...group.toJson(),
        'members': [for (final m in state.members) m.toJson()],
        'seq': ops.isEmpty ? 0 : ops.last.seq,
      });
    })
    ..post('/v1/groups/<id>/sync', (Request request, String id) async {
      final group = await _group(store, id);
      final body = await _body(request);
      final since = body['since'] ?? 0;
      final raw = body['ops'] ?? const [];
      if (since is! int || since < 0) {
        throw _ApiError(422, 'bad_sync', 'since is a seq of 0 or more.');
      }
      if (raw is! List || raw.length > maxOpsPerSync) {
        throw _ApiError(
          422,
          'bad_sync',
          'ops is a list of at most $maxOpsPerSync operations.',
        );
      }
      final ops = <Op>[];
      for (final o in raw) {
        if (o is! Map<String, Object?>) {
          throw _ApiError(422, 'bad_op', 'Each operation is a JSON object.');
        }
        ops.add(Op.fromJson(o).withoutSeq());
      }
      // A device can only have seen seqs the server gave out. A since past
      // the newest means its copy came from somewhere else, such as a server
      // whose data was restored from an older back-up. Nothing is stored,
      // such that the device can fetch the group again from 0, then re-send.
      final newest = await store.latestSeq(id);
      if (since > newest) {
        throw _ApiError(
          409,
          'seq_ahead',
          'since is $since, past this group\'s newest seq $newest. '
              'Fetch the group again from 0.',
        );
      }
      final stored = await store.append(id, ops, (existing, fresh) {
        _check(group, existing, fresh);
      });
      final out = await store.opsSince(id, since);
      return _json(200, {
        'stored': stored,
        'seq': await store.latestSeq(id),
        'ops': [for (final op in out) op.toJson()],
      });
    })
    ..get('/v1/groups/<id>/balances', (Request request, String id) async {
      final group = await _group(store, id);
      final state = fold(group.founders, await store.opsSince(id, 0));
      final net = balances(state.members, state.expenses);
      return _json(200, {
        'currency': group.currency,
        'net': net,
        'settle': [for (final t in settleUp(state.members, net)) t.toJson()],
      });
    })
    ..get('/v1/groups/<id>/totals', (Request request, String id) async {
      final group = await _group(store, id);
      final state = fold(group.founders, await store.opsSince(id, 0));
      return _json(200, _totals(group, state));
    })
    ..get('/v1/groups/<id>/expenses.csv', (Request request, String id) async {
      final group = await _group(store, id);
      final state = fold(group.founders, await store.opsSince(id, 0));
      return Response.ok(
        _expensesCsv(group, state),
        headers: {
          'content-type': 'text/csv; charset=utf-8',
          'content-disposition': 'attachment; filename="expenses.csv"',
        },
      );
    });

  return const Pipeline()
      .addMiddleware(_cors)
      .addMiddleware(_errors)
      .addHandler(router.call);
}

/// What the group spent, and each member's part of it, in cents, from the
/// core's [spending]: paid is the sum of the expenses a member paid, share the
/// sum of their split shares. Transfers are left out. The paid values and the
/// share values each add up to spent.
Map<String, Object?> _totals(Group group, GroupState state) {
  final s = spending(state.members, state.expenses);
  return {
    'currency': group.currency,
    'spent': s.spentCents,
    'members': [
      for (final m in state.members)
        {
          'id': m.id,
          'name': m.name,
          'paid': s.paid[m.id],
          'share': s.share[m.id],
        },
    ],
  };
}

/// The expenses that are not deleted, as CSV (RFC 4180, CRLF line ends), in
/// the order of [GroupState.expenses]: 1 row each, with members by name and
/// each participant's share as the split gives it.
String _expensesCsv(Group group, GroupState state) {
  final names = {for (final m in state.members) m.id: m.name};
  final rows = [
    [
      'description',
      'amount',
      'currency',
      'paid_by',
      'split',
      'shares',
      'transfer',
    ],
    for (final e in state.expenses)
      [
        _text(e.description),
        formatCents(e.amountCents),
        group.currency,
        _text(names[e.paidBy]!),
        e.method.name,
        _text(
          [
            for (final (i, cents) in splitExpense(e).indexed)
              '${names[e.participants[i]]} ${formatCents(cents)}',
          ].join('; '),
        ),
        e.isTransfer ? 'yes' : 'no',
      ],
  ];
  return '${rows.map((r) => r.map(_csvField).join(',')).join('\r\n')}\r\n';
}

/// A field that a spreadsheet could read as a formula gets a ' in front, as
/// OWASP's CSV injection page advises, since any member may write a
/// description or a name: 1 that starts with =, +, -, @, their full-width
/// forms, a tab, a carriage return, a line feed.
String _text(String value) =>
    RegExp('^[=+\\-@\t\r\n\uFF1D\uFF0B\uFF0D\uFF20]').hasMatch(value)
    ? "'$value"
    : value;

/// Quotes a field that holds a comma, a quote, a line break, as RFC 4180 asks.
String _csvField(String value) => RegExp(r'[",\r\n]').hasMatch(value)
    ? '"${value.replaceAll('"', '""')}"'
    : value;

/// Checks new operations against the group as the stored ones leave it,
/// 1 at a time, such that an expense may name a member added earlier in the
/// same batch. Any broken rule refuses the whole batch.
void _check(Group group, List<Op> existing, List<Op> fresh) {
  final seen = [...existing];
  for (final op in fresh) {
    final state = fold(group.founders, seen);
    final memberIds = {for (final m in state.members) m.id};
    try {
      if (op.kind == OpKind.expense) {
        op.expense!.validate(memberIds);
        splitExpense(op.expense!);
      }
      if (op.kind == OpKind.member && !memberIds.contains(op.member!.id)) {
        // m1, m2 and so on are the server's ids for founders. A device names
        // the members it adds with its own prefix, such that ids never clash.
        if (RegExp(r'^m\d+$').hasMatch(op.member!.id)) {
          throw SplitError(
            'bad_member',
            'Member ids m1, m2 and so on are for founders.',
          );
        }
        if (memberIds.length >= maxMembers) {
          throw SplitError(
            'too_many_members',
            'A group has at most $maxMembers members.',
          );
        }
      }
    } on SplitError catch (e) {
      throw _ApiError(422, e.code, e.message, opId: op.opId);
    }
    seen.add(op);
  }
}

Future<Group> _group(Store store, String id) async {
  final group = await store.group(id);
  if (group == null) {
    throw _ApiError(404, 'not_found', 'No group with that id.');
  }
  return group;
}

Future<Map<String, Object?>> _body(Request request) async {
  final length = request.contentLength;
  if (length != null && length > maxBodyBytes) {
    throw _ApiError(
      413,
      'too_large',
      'A request body is at most $maxBodyBytes bytes.',
    );
  }
  // A body sent in chunks has no length up front. Count its bytes while
  // reading, and keep none past the limit, rather than hold all of it.
  // Up to 8 times the limit, the rest is read and dropped, such that the
  // client still gets the 413 answer. Past that, reading stops.
  final bytes = BytesBuilder(copy: false);
  var total = 0;
  await for (final chunk in request.read()) {
    total += chunk.length;
    if (total > 8 * maxBodyBytes) break;
    if (total <= maxBodyBytes) bytes.add(chunk);
  }
  if (total > maxBodyBytes) {
    throw _ApiError(
      413,
      'too_large',
      'A request body is at most $maxBodyBytes bytes.',
    );
  }
  final String text;
  try {
    text = (request.encoding ?? utf8).decode(bytes.takeBytes());
  } on FormatException {
    // A body that is not UTF-8 cannot be JSON.
    throw _ApiError(400, 'bad_json', 'The body is a JSON object.');
  }
  try {
    final json = jsonDecode(text);
    if (json is Map<String, Object?>) return json;
  } on FormatException {
    // Falls through to the error below.
  }
  throw _ApiError(400, 'bad_json', 'The body is a JSON object.');
}

class _ApiError implements Exception {
  _ApiError(this.status, this.code, this.message, {this.opId});

  final int status;
  final String code;
  final String message;
  final String? opId;
}

Response _json(int status, Object body) => Response(
  status,
  body: jsonEncode(body),
  headers: {'content-type': 'application/json'},
);

Handler _errors(Handler inner) => (request) async {
  try {
    return await inner(request);
  } on _ApiError catch (e) {
    return _json(e.status, {
      'error': e.code,
      'message': e.message,
      if (e.opId != null) 'opId': e.opId,
    });
  } on SplitError catch (e) {
    return _json(422, {'error': e.code, 'message': e.message});
  }
};

/// The apps' web builds call the API from another origin. Nothing rides on
/// cookies (the group id is the key), so any origin may call.
Handler _cors(Handler inner) => (request) async {
  const headers = {
    'access-control-allow-origin': '*',
    'access-control-allow-methods': 'GET, POST, OPTIONS',
    'access-control-allow-headers': 'content-type',
    'access-control-max-age': '600',
  };
  if (request.method == 'OPTIONS') return Response(204, headers: headers);
  final response = await inner(request);
  return response.change(headers: headers);
};
