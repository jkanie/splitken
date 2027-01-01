import { SplitError } from './errors';
import { checkAmount, trimSpace } from './money';

export type SplitMethod = 'equal' | 'exact' | 'shares' | 'percent';

export const splitMethods: readonly SplitMethod[] = ['equal', 'exact', 'shares', 'percent'];

/**
 * The most members a group may have, as in the Dart core. The server refuses a sync that would add 1 more, and
 * addMember refuses it before it is queued, such that no offline change has to be dropped later for it.
 */
export const maxMembers = 50;

/** The code points whose case nameKey ignores, as start and end pairs. */
const foldedRanges: readonly number[] = [
  0x0000, 0x024f, 0x0370, 0x03ff, 0x0400, 0x0523, 0x0531, 0x0556, 0x1e00, 0x1eff, 0x1f00, 0x1fff,
  0xff21, 0xff3a,
];

function folds(code: number): boolean {
  for (let i = 0; i < foldedRanges.length; i += 2) {
    if (code >= foldedRanges[i] && code <= foldedRanges[i + 1]) return true;
  }
  return false;
}

/**
 * The form of a member name in which 2 names that differ only in case are equal: Ana and ana, Émile
 * and ÉMILE, Οδος and ΟΔΟΣ are each 1 name. The same rule as nameKey in the Dart core: case is ignored
 * for Latin, Greek, Cyrillic, Armenian letters, 1 code point at a time, and final ς counts as σ. İ
 * (U+0130), Ϳ (U+037F) and the letters of every other script keep the case they were typed in, since
 * String.prototype.toLowerCase and the Dart VM lower-case those differently.
 */
export function nameKey(name: string): string {
  let out = '';
  for (const char of name) {
    const code = char.codePointAt(0)!;
    if (code === 0x0130 || code === 0x037f || !folds(code)) {
      out += char;
    } else {
      const lower = char.toLowerCase();
      out += lower === '\u03c2' ? '\u03c3' : lower;
    }
  }
  return out;
}

export interface Member {
  id: string;
  name: string;
}

/**
 * An expense, or a transfer when `isTransfer` is true: `paidBy` paid
 * `amountCents`, and `participants` each owe their part of it.
 *
 * `weights` holds 1 number per participant: cents for `exact`, shares for
 * `shares`, basis points for `percent`. It is empty for `equal`.
 */
export interface Expense {
  id: string;
  description: string;
  amountCents: number;
  paidBy: string;
  participants: string[];
  method: SplitMethod;
  weights: number[];
  isTransfer: boolean;
}

type Json = Record<string, unknown>;

export function isJsonObject(value: unknown): value is Json {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

export function memberFromJson(json: unknown): Member {
  if (!isJsonObject(json) || typeof json.id !== 'string' || typeof json.name !== 'string') {
    throw new SplitError('bad_member', 'A member has a string id and name.');
  }
  return { id: json.id, name: json.name };
}

/** Reads an expense as the API and spec/cases.json write it. */
export function expenseFromJson(json: unknown): Expense {
  if (!isJsonObject(json)) {
    throw new SplitError('bad_expense', 'An expense is a JSON object.');
  }
  const field = <T>(name: string, ok: (v: unknown) => v is T): T => {
    const value = json[name];
    if (!ok(value)) {
      throw new SplitError(
        'bad_expense',
        `The expense field "${name}" is missing or of the wrong type.`,
      );
    }
    return value;
  };
  const isString = (v: unknown): v is string => typeof v === 'string';
  const isInt = (v: unknown): v is number => Number.isSafeInteger(v);
  const isList = (v: unknown): v is unknown[] => Array.isArray(v);

  // The same checks in the same order as the Dart core, such that both name the same problem 1st.
  const weights = json.weights ?? [];
  const isTransfer = json.isTransfer ?? false;
  if (!isList(weights) || typeof isTransfer !== 'boolean') {
    throw new SplitError(
      'bad_expense',
      'weights is a list and isTransfer is true or false, when given.',
    );
  }
  const methodName = json.method ?? 'equal';
  const method = splitMethods.find((m) => m === methodName);
  if (method === undefined) {
    throw new SplitError('bad_expense', `Unknown split method "${String(methodName)}".`);
  }
  return {
    id: field('id', isString),
    description: field('description', isString),
    amountCents: field('amountCents', isInt),
    paidBy: field('paidBy', isString),
    participants: field('participants', isList).map((p) => {
      if (typeof p !== 'string') {
        throw new SplitError('bad_expense', 'A participant must be a member id.');
      }
      return p;
    }),
    method,
    weights: weights.map((w) => {
      if (!isInt(w)) {
        throw new SplitError('bad_expense', 'A weight must be a whole number.');
      }
      return w;
    }),
    isTransfer,
  };
}

/** Checks an expense against the group's members. splitExpense checks the split. */
export function validateExpense(e: Expense, memberIds: ReadonlySet<string>): void {
  if (e.id.length === 0 || e.id.length > 64) {
    throw new SplitError('bad_expense', 'An expense id is 1 to 64 characters.');
  }
  if (trimSpace(e.description).length === 0 || e.description.length > 200) {
    throw new SplitError('bad_expense', 'A description is 1 to 200 characters.');
  }
  checkAmount(e.amountCents);
  if (!memberIds.has(e.paidBy)) {
    throw new SplitError('unknown_member', `The payer "${e.paidBy}" is not in the group.`);
  }
  if (e.participants.length === 0) {
    throw new SplitError('bad_expense', 'An expense needs at least 1 participant.');
  }
  if (new Set(e.participants).size !== e.participants.length) {
    throw new SplitError('bad_expense', 'A participant is listed twice.');
  }
  for (const p of e.participants) {
    if (!memberIds.has(p)) {
      throw new SplitError('unknown_member', `The participant "${p}" is not in the group.`);
    }
  }
  if (e.isTransfer) {
    if (e.participants.length !== 1 || e.participants[0] === e.paidBy) {
      throw new SplitError('bad_transfer', 'A transfer goes from 1 member to 1 other member.');
    }
    if (e.method !== 'exact' || e.weights.length !== 1 || e.weights[0] !== e.amountCents) {
      throw new SplitError(
        'bad_transfer',
        'A transfer has the method exact and 1 weight equal to its amount.',
      );
    }
  }
}
