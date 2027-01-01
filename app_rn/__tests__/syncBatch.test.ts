import { type Op, maxBodyBytes, maxOpsPerSync, nextSyncBatch, opToJson } from '../src/core';

// The same cases as nextSyncBatch in core/test/ops_test.dart.
function op(i: number, description = 'Rent', people = 2): Op {
  return {
    opId: `o${i}`,
    clientId: 'phone-1',
    lamport: i + 1,
    kind: 'expense',
    expense: {
      id: `x${i}`,
      description,
      amountCents: 1000,
      paidBy: 'a',
      participants: Array.from({ length: people }, (_, p) => `member-${p}`),
      method: 'equal',
      weights: [],
      isTransfer: false,
    },
  } as Op;
}

const size = (o: Op) => new TextEncoder().encode(JSON.stringify(opToJson(o))).length + 1;

test('nextSyncBatch keeps each request within the server limits', () => {
  expect(nextSyncBatch([])).toBe(0);
  expect(nextSyncBatch(Array.from({ length: 10 }, (_, i) => op(i)))).toBe(10);
  expect(nextSyncBatch(Array.from({ length: 501 }, (_, i) => op(i)))).toBe(maxOpsPerSync);
  // 500 operations of about 4 KB each are about 2 MB of JSON, past the 1 MiB body limit.
  const big = Array.from({ length: 500 }, (_, i) => op(i, 'é'.repeat(2000)));
  const n = nextSyncBatch(big);
  expect(n).toBeLessThan(500);
  const bytes = big.slice(0, n).reduce((sum, o) => sum + size(o), 0);
  expect(bytes).toBeLessThanOrEqual(maxBodyBytes - 1024);
  expect(bytes + size(big[n])).toBeGreaterThan(maxBodyBytes - 1024);
  expect(nextSyncBatch([op(0, 'x'.repeat(maxBodyBytes + 1)), op(1)])).toBe(1);
});
