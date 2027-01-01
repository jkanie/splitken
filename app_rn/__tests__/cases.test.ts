// Runs every case in spec/cases.json against the TypeScript core. The Dart
// core runs the same file (core/test/cases_test.dart).
import cases from '../../spec/cases.json';
import {
  type Expense,
  SplitError,
  balances,
  expenseFromJson,
  fold,
  formatCents,
  memberFromJson,
  nameKey,
  opFromJson,
  parseCents,
  settleUp,
  splitExpense,
} from '../src/core';

type Case = Record<string, any>;

function caught(action: () => unknown): SplitError {
  try {
    action();
  } catch (e) {
    if (e instanceof SplitError) return e;
    throw e;
  }
  throw new Error('expected a SplitError');
}

const code = (action: () => unknown) => caught(action).code;

const asObject = (net: Map<string, number>) => Object.fromEntries(net);

describe('split', () => {
  test.each((cases.split as Case[]).map((c) => [c.name, c]))('%s', (_, c) => {
    if ('error' in c) {
      // Reading the expense is part of the case: some cases are refused there, before the split.
      const error = caught(() => splitExpense(expenseFromJson(c.expense)));
      expect(error.code).toBe(c.error);
      // Where the case names the message, both cores must word it the same way.
      if ('message' in c) expect(error.message).toBe(c.message);
    } else {
      const expense = expenseFromJson(c.expense);
      const owed = splitExpense(expense);
      expect(owed).toEqual(c.owed);
      expect(owed.reduce((a, b) => a + b, 0)).toBe(expense.amountCents);
    }
  });
});

describe('balances and settle-up', () => {
  test.each((cases.balances as Case[]).map((c) => [c.name, c]))('%s', (_, c) => {
    const members = c.members.map(memberFromJson);
    const expenses: Expense[] = c.expenses.map(expenseFromJson);
    if ('error' in c) {
      expect(code(() => balances(members, expenses))).toBe(c.error);
      return;
    }
    const net = balances(members, expenses);
    expect(asObject(net)).toEqual(c.net);
    expect([...net.keys()]).toEqual(members.map((m: { id: string }) => m.id));
    const transfers = settleUp(members, net);
    expect(transfers).toEqual(c.settle);

    // Paying the suggested transfers leaves every balance at 0.
    const paid: Expense[] = [
      ...expenses,
      ...transfers.map((t, i) => ({
        id: `settle-${i}`,
        description: 'Settle',
        amountCents: t.amountCents,
        paidBy: t.from,
        participants: [t.to],
        method: 'exact' as const,
        weights: [t.amountCents],
        isTransfer: true,
      })),
    ];
    expect(new Set(balances(members, paid).values())).toEqual(new Set([0]));
  });
});

describe('fold', () => {
  test.each((cases.fold as Case[]).map((c) => [c.name, c]))('%s', (_, c) => {
    const founders = c.founders.map(memberFromJson);
    const ops = c.ops.map(opFromJson);
    // Every rotation of the list, forwards and backwards.
    for (let k = 0; k < ops.length; k++) {
      const rotated = [...ops.slice(k), ...ops.slice(0, k)];
      for (const order of [rotated, [...rotated].reverse()]) {
        const state = fold(founders, order);
        expect(state.members).toEqual(c.members);
        expect(state.expenses.map((e) => e.id)).toEqual(c.expenseIds);
        expect(state.expenses.map((e) => e.amountCents)).toEqual(c.amounts);
        expect(asObject(balances(state.members, state.expenses))).toEqual(c.net);
      }
    }
  });
});

describe('ops', () => {
  test.each((cases.ops as Case[]).map((c) => [c.name, c]))('%s', (_, c) => {
    if ('error' in c) {
      const error = caught(() => opFromJson(c.op));
      expect(error.code).toBe(c.error);
      if ('message' in c) expect(error.message).toBe(c.message);
    } else {
      const op = opFromJson(c.op);
      expect(op.kind).toBe(c.kind);
      expect(op.seq).toBe(c.seq);
    }
  });
});

describe('parse and format', () => {
  test.each((cases.parse as Case[]).map((c) => [c.text, c]))('parse "%s"', (_, c) => {
    if ('error' in c) expect(code(() => parseCents(c.text))).toBe(c.error);
    else expect(parseCents(c.text)).toBe(c.cents);
  });

  test.each((cases.format as Case[]).map((c) => [c.cents, c]))('format %s', (_, c) => {
    expect(formatCents(c.cents)).toBe(c.text);
  });
});

describe('member names', () => {
  test.each((cases.names as Case[]).map((c) => [c.name, c]))('%s', (_, c) => {
    expect(nameKey(c.a) === nameKey(c.b)).toBe(c.same);
  });
});
