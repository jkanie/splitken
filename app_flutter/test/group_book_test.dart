import 'package:flutter_test/flutter_test.dart';
import 'package:splitken/src/api_client.dart';
import 'package:splitken/src/group_book.dart';
import 'package:splitken/src/key_value_store.dart';
import 'package:splitken/src/library.dart';
import 'package:splitken_core/splitken_core.dart';
import 'package:splitken_server/splitken_server.dart' show Group;

import 'support.dart';

Expense dinner(String id, int cents, {String paidBy = 'm1'}) => Expense(
  id: id,
  description: 'Dinner',
  amountCents: cents,
  paidBy: paidBy,
  participants: const ['m1', 'm2', 'm3'],
);

void main() {
  late TestServer server;

  setUp(() => server = TestServer());

  Future<Library> device([MemoryKeyValueStore? store]) =>
      Library.load(server.client(), store ?? MemoryKeyValueStore());

  test('an expense made offline is kept and sent on the next sync', () async {
    final a = await device();
    final book = await a.create('Trip', 'CAD', ['Ana', 'Ben', 'Cy']);
    server.online = false;
    await book.saveExpense(dinner('e1', 1000));
    expect(book.net, {'m1': 666, 'm2': -333, 'm3': -333});
    expect(await book.sync(), isFalse);
    expect(book.pending, hasLength(1));
    expect(book.lastProblem, startsWith('Offline'));

    server.online = true;
    expect(await book.sync(), isTrue);
    expect(book.pending, isEmpty);
    expect(book.confirmed, hasLength(1));
    expect(book.seq, 1);
    expect(book.lastProblem, isNull);
  });

  test('a queue longer than 1 request holds goes in several requests', () async {
    final book = await (await device()).create('Trip', 'CAD', ['Ana', 'Ben', 'Cy']);
    server.online = false;
    for (var i = 0; i < 600; i++) {
      await book.saveExpense(dinner('e$i', 300));
    }
    server.online = true;
    // 1 request with all 600 was refused (at most maxOpsPerSync), every time.
    expect(await book.sync(), isTrue);
    expect(book.pending, isEmpty);
    expect(book.confirmed, hasLength(600));
    expect(book.seq, 600);
    expect(book.lastProblem, isNull);
  });

  test('2 devices that edit the same expense offline end up the same', () async {
    final a = await device();
    final b = await device();
    final onA = await a.create('Flat', 'EUR', ['Ana', 'Ben', 'Cy']);
    final onB = await b.join(onA.meta.id);
    await onA.saveExpense(dinner('e1', 900));
    await onA.sync();
    await onB.sync();
    expect(onB.state.expenses.single.amountCents, 900);

    server.online = false;
    await onA.saveExpense(dinner('e1', 1200));
    await onB.saveExpense(dinner('e1', 1500, paidBy: 'm2'));
    await onB.addMember('Di');
    server.online = true;
    await onA.sync();
    await onB.sync();
    await onA.sync();

    expect(onA.pending, isEmpty);
    expect(onB.pending, isEmpty);
    expect(onA.net, onB.net);
    expect(onA.state.members.map((m) => m.name), ['Ana', 'Ben', 'Cy', 'Di']);
    expect(onA.state.expenses.single.amountCents, onB.state.expenses.single.amountCents);
  });

  test('settling up records a transfer that clears the balances', () async {
    final a = await device();
    final book = await a.create('Lunch', 'CAD', ['Ana', 'Ben', 'Cy']);
    await book.saveExpense(dinner('e1', 1000));
    expect(book.settle.map((t) => (t.from, t.to, t.amountCents)), [
      ('m2', 'm1', 333),
      ('m3', 'm1', 333),
    ]);
    for (final t in book.settle) {
      await book.recordTransfer(t);
    }
    expect(book.settle, isEmpty);
    expect(book.net.values.toSet(), {0});
    expect(await book.sync(), isTrue);
  });

  test('paidLine says who paid and how the expense is split', () async {
    final a = await device();
    final book = await a.create('Lunch', 'CAD', ['Ana', 'Ben', 'Cy']);
    expect(book.paidLine(dinner('e1', 1000)), 'Ana paid, split 3 ways');
    Expense taxi(SplitMethod method, List<String> participants) => Expense(
      id: 'e2',
      description: 'Taxi',
      amountCents: 900,
      paidBy: 'm2',
      participants: participants,
      method: method,
      weights: [for (final _ in participants) 1],
    );
    expect(
      book.paidLine(taxi(SplitMethod.exact, ['m1', 'm2'])),
      'Ben paid, split 2 ways by exact amounts',
    );
    expect(
      book.paidLine(taxi(SplitMethod.shares, ['m1', 'm2'])),
      'Ben paid, split 2 ways by shares',
    );
    expect(
      book.paidLine(taxi(SplitMethod.percent, ['m1', 'm2'])),
      'Ben paid, split 2 ways by percent',
    );
    expect(book.paidLine(taxi(SplitMethod.equal, ['m3'])), 'Ben paid, for Cy only');
    // A settle-up payment's description already says who paid whom.
    await book.saveExpense(dinner('e1', 1000));
    await book.recordTransfer(book.settle.first);
    final transfer = book.state.expenses.last;
    expect(transfer.isTransfer, isTrue);
    expect(book.paidLine(transfer), 'Settle-up payment');
  });

  test('paidCountLine counts the expenses each member paid, without settle-up payments', () async {
    final a = await device();
    final book = await a.create('Lunch', 'CAD', ['Ana', 'Ben', 'Cy']);
    expect(book.paidCountLine('m1'), 'No expenses paid yet');
    await book.saveExpense(dinner('e1', 1000));
    expect(book.paidCountLine('m1'), 'Paid for 1 expense');
    await book.saveExpense(dinner('e2', 600));
    expect(book.paidCountLine('m1'), 'Paid for 2 expenses');
    // A settle-up payment counts for no one, not even the member who paid it.
    final t = book.settle.first;
    await book.recordTransfer(t);
    expect(book.paidCountLine('m1'), 'Paid for 2 expenses');
    expect(book.paidCountLine(t.from), 'No expenses paid yet');
  });

  test('an operation the server refuses is dropped and the rest are sent', () async {
    final a = await device();
    final book = await a.create('Club', 'CAD', ['Ana', 'Ben', 'Cy']);
    await book.saveExpense(dinner('e1', 300));
    book.pending.add(
      Op(
        opId: 'bad1',
        clientId: book.clientId,
        lamport: 50,
        kind: OpKind.member,
        member: const Member('m9', 'Not a founder'),
      ),
    );
    await book.saveExpense(dinner('e2', 600));

    expect(await book.sync(), isTrue);
    expect(book.pending, isEmpty);
    expect(book.confirmed.map((op) => op.opId), isNot(contains('bad1')));
    expect(book.state.expenses.map((e) => e.id), ['e1', 'e2']);
    expect(book.lastProblem, startsWith('A change was refused and removed'));
  });

  test('a wrong expense is refused on the device and nothing changes', () async {
    final a = await device();
    final book = await a.create('Club', 'CAD', ['Ana', 'Ben']);
    final bad = Expense(
      id: 'e1',
      description: 'Tickets',
      amountCents: 1000,
      paidBy: 'm1',
      participants: const ['m1', 'm2'],
      method: SplitMethod.percent,
      weights: const [5000, 4000],
    );
    await expectLater(book.saveExpense(bad), throwsA(isA<SplitError>()));
    expect(book.pending, isEmpty);
  });

  test('groups and pending changes survive a restart', () async {
    final store = MemoryKeyValueStore();
    final first = await device(store);
    final book = await first.create('Trip', 'CAD', ['Ana', 'Ben']);
    server.online = false;
    await book.saveExpense(
      Expense(
        id: 'e1',
        description: 'Gas',
        amountCents: 4000,
        paidBy: 'm2',
        participants: const ['m1', 'm2'],
      ),
    );

    final again = await device(store);
    expect(again.clientId, first.clientId);
    final reloaded = again.books.single;
    expect(reloaded.meta.name, 'Trip');
    expect(reloaded.pending, hasLength(1));
    expect(reloaded.net, {'m1': -2000, 'm2': 2000});
    server.online = true;
    expect(await reloaded.sync(), isTrue);
    expect(store.values[GroupBook.storageKey(book.meta.id)], contains('"pending":[]'));
  });

  test('a 51st member is refused before it is queued', () async {
    final names = [for (var i = 1; i <= maxMembers; i++) 'M$i'];
    final book = await (await device()).create('Club', 'CAD', names);
    await expectLater(
      book.addMember('Extra'),
      throwsA(
        isA<SplitError>()
            .having((e) => e.code, 'code', 'too_many_members')
            .having((e) => e.message, 'message', 'A group has at most 50 members.'),
      ),
    );
    expect(book.pending, isEmpty);
    expect(book.state.members, hasLength(maxMembers));
  });

  test('a member name already in the group is refused, and nothing changes', () async {
    final book = await (await device()).create('Trip', 'CAD', ['Ana', 'Ben']);
    await expectLater(
      book.addMember(' ana '),
      throwsA(
        isA<SplitError>()
            .having((e) => e.code, 'code', 'bad_member')
            .having((e) => e.message, 'message', '"ana" is already a member.'),
      ),
    );
    expect(book.pending, isEmpty);
    final di = await book.addMember('Di');
    await expectLater(book.addMember('DI'), throwsA(isA<SplitError>()));
    expect(book.state.members.map((m) => m.name), ['Ana', 'Ben', 'Di']);
    expect(di.id, startsWith('${book.clientId}-'));
    // A final ς counts as σ, as in the React Native app, so ΟΔΟΣ is Οδος.
    await book.addMember('Οδος');
    await expectLater(book.addMember('ΟΔΟΣ'), throwsA(isA<SplitError>()));
    await expectLater(
      (await device()).create('Road', 'CAD', ['Οδος', 'ΟΔΟΣ']),
      throwsA(isA<RefusedError>()),
    );
    // İ keeps its case, as in the React Native app, so İpek and Ipek are 2.
    await book.addMember('Ipek');
    expect((await book.addMember('İpek')).name, 'İpek');
    expect((await device()).create('Flat', 'CAD', ['Ipek', 'İpek']), completes);
    // The server refuses 2 founders with 1 name in the same way.
    await expectLater(
      (await device()).create('Flat', 'CAD', ['Ana', 'ANA']),
      throwsA(
        isA<RefusedError>()
            .having((e) => e.code, 'code', 'bad_member')
            .having(
              (e) => e.message,
              'message',
              '"ANA" is listed twice. Each member needs a name of their own.',
            ),
      ),
    );
  });

  test('a server restored from an older back-up gets the device\'s copy again', () async {
    final storage = MemoryKeyValueStore();
    final book = await (await device(storage)).create('Trip', 'CAD', ['Ana', 'Ben', 'Cy']);
    await book.saveExpense(dinner('e1', 900));
    await book.saveExpense(dinner('e2', 300, paidBy: 'm2'));
    expect(await book.sync(), isTrue);
    final net = book.net;

    // The same group on a server that lost its operations, then the device again from its storage.
    final restored = TestServer();
    await restored.store.createGroup(
      Group(
        id: book.meta.id,
        name: book.meta.name,
        currency: book.meta.currency,
        founders: book.meta.founders,
      ),
    );
    final again = (await Library.load(restored.client(), storage)).books.single;
    expect(again.seq, greaterThan(0));
    expect(await again.sync(), isTrue);
    expect(again.pending, isEmpty);
    expect(again.confirmed.map((op) => op.expense!.id), ['e1', 'e2']);
    expect(again.net, net);
    expect(again.lastProblem, isNull);
    expect((await restored.store.opsSince(book.meta.id, 0)).length, 2);
  });

  test('making a group with no network says so', () async {
    final a = await device();
    server.online = false;
    await expectLater(a.create('Trip', 'CAD', ['Ana']), throwsA(isA<Exception>()));
    expect(a.books, isEmpty);
  });
}
