import 'dart:convert';

import 'package:splitken_core/splitken_core.dart';
import 'package:test/test.dart';

Expense _rent(int cents) => Expense(
  id: 'x1',
  description: 'Rent',
  amountCents: cents,
  paidBy: 'a',
  participants: const ['a', 'b'],
);

void main() {
  test('an operation survives a trip through JSON', () {
    final op = Op(
      opId: 'o1',
      clientId: 'phone-1',
      lamport: 7,
      kind: OpKind.expense,
      expense: _rent(1000),
    );
    final back = Op.fromJson(op.withSeq(3).toJson());
    expect(back.seq, 3);
    expect(back.expense!.toJson(), op.expense!.toJson());
    expect(back.target, 'x1');
  });

  test('a malformed operation is refused with a code', () {
    for (final json in <Map<String, Object?>>[
      {'opId': 'o1', 'clientId': 'c', 'lamport': 1, 'kind': 'teleport'},
      {
        'opId': '',
        'clientId': 'c',
        'lamport': 1,
        'kind': 'delete',
        'expenseId': 'x',
      },
      {
        'opId': 'o1',
        'clientId': 'c',
        'lamport': 0,
        'kind': 'delete',
        'expenseId': 'x',
      },
      {'opId': 'o1', 'clientId': 'c', 'lamport': 1, 'kind': 'delete'},
      {
        'opId': 'o1',
        'clientId': 'c',
        'lamport': 1,
        'kind': 'member',
        'member': {'id': 'm', 'name': ' '},
      },
    ]) {
      expect(
        () => Op.fromJson(json),
        throwsA(isA<SplitError>()),
        reason: '$json',
      );
    }
  });

  test('nextLamport is 1 above the highest seen', () {
    expect(nextLamport(const []), 1);
    expect(
      nextLamport([
        Op(
          opId: 'o1',
          clientId: 'c',
          lamport: 4,
          kind: OpKind.delete,
          expenseId: 'x',
        ),
        Op(
          opId: 'o2',
          clientId: 'd',
          lamport: 9,
          kind: OpKind.delete,
          expenseId: 'y',
        ),
      ]),
      10,
    );
  });

  test(
    'validate refuses a transfer to oneself and a payer not in the group',
    () {
      final members = {'a', 'b'};
      final self = Expense(
        id: 't1',
        description: 'Back',
        amountCents: 100,
        paidBy: 'a',
        participants: const ['a'],
        method: SplitMethod.exact,
        weights: const [100],
        isTransfer: true,
      );
      expect(
        () => self.validate(members),
        throwsA(
          isA<SplitError>().having((e) => e.code, 'code', 'bad_transfer'),
        ),
      );
      final stranger = Expense(
        id: 'x',
        description: 'Tea',
        amountCents: 100,
        paidBy: 'z',
        participants: const ['a'],
      );
      expect(
        () => stranger.validate(members),
        throwsA(
          isA<SplitError>().having((e) => e.code, 'code', 'unknown_member'),
        ),
      );
    },
  );

  test('nextSyncBatch keeps each request within the server limits', () {
    Op op(int i, {String description = 'Rent', int people = 2}) => Op(
      opId: 'o$i',
      clientId: 'phone-1',
      lamport: i + 1,
      kind: OpKind.expense,
      expense: Expense(
        id: 'x$i',
        description: description,
        amountCents: 1000,
        paidBy: 'a',
        participants: [for (var p = 0; p < people; p++) 'member-$p'],
      ),
    );
    expect(nextSyncBatch([]), 0);
    expect(nextSyncBatch([for (var i = 0; i < 10; i++) op(i)]), 10);
    expect(nextSyncBatch([for (var i = 0; i < 501; i++) op(i)]), maxOpsPerSync);
    // 500 operations of about 4 KB each are about 2 MB of JSON, past the
    // 1 MiB body limit.
    final big = [for (var i = 0; i < 500; i++) op(i, description: 'é' * 2000)];
    final n = nextSyncBatch(big);
    expect(n, lessThan(500));
    final bytes = big
        .take(n)
        .fold<int>(
          0,
          (sum, o) => sum + utf8.encode(jsonEncode(o.toJson())).length + 1,
        );
    expect(bytes, lessThanOrEqualTo(maxBodyBytes - 1024));
    expect(
      bytes + utf8.encode(jsonEncode(big[n].toJson())).length + 1,
      greaterThan(maxBodyBytes - 1024),
    );
    // 1 operation goes alone even when it is larger, and the server answers.
    expect(
      nextSyncBatch([op(0, description: 'x' * (maxBodyBytes + 1)), op(1)]),
      1,
    );
  });
}
