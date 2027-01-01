// A small copy of the splitken server's rules for the Jest tests: the same
// routes, the same checks (api.dart _check), the same error shapes. The
// Flutter tests run the real Dart server in-process instead, which Jest
// cannot do.
import { ApiClient } from '../src/api';
import {
  type Member,
  type Op,
  SplitError,
  fold,
  maxBodyBytes,
  maxMembers,
  maxOpsPerSync,
  nameKey,
  opFromJson,
  opToJson,
  spending,
  splitExpense,
  validateExpense,
} from '../src/core';

type Reply = { status: number; body: unknown };

export class FakeServer {
  online = true;
  requests = 0;
  private readonly groups = new Map<
    string,
    { id: string; name: string; currency: string; founders: Member[] }
  >();
  private readonly ops = new Map<string, Op[]>();
  private seq = 0;
  private nextId = 1;

  /** Makes a group with no operations, as a server restored from a back-up older than its operations has it. */
  restore(group: { id: string; name: string; currency: string; founders: Member[] }) {
    this.groups.set(group.id, group);
    this.ops.set(group.id, []);
  }

  client(): ApiClient {
    return new ApiClient('http://splitken.test', async (input, init) => {
      this.requests++;
      if (!this.online) throw new TypeError('Network request failed');
      const url = new URL(String(input));
      // The server's own limits: a body of at most maxBodyBytes.
      if (init?.body && new TextEncoder().encode(String(init.body)).length > maxBodyBytes) {
        const message = `A request body is at most ${maxBodyBytes} bytes.`;
        return { status: 413, json: async () => ({ error: 'too_large', message }) } as Response;
      }
      const body = init?.body ? JSON.parse(String(init.body)) : undefined;
      const reply = this.handle(init?.method ?? 'GET', url.pathname, body);
      return { status: reply.status, json: async () => reply.body } as Response;
    });
  }

  private handle(method: string, path: string, body: any): Reply {
    if (method === 'POST' && path === '/v1/groups') {
      const names = (body.members as string[]).map((name) => name.trim());
      const twice = names.find(
        (name, i) => names.findIndex((n) => nameKey(n) === nameKey(name)) !== i,
      );
      if (twice !== undefined) {
        return {
          status: 422,
          body: {
            error: 'bad_member',
            message: `"${twice}" is listed twice. Each member needs a name of their own.`,
          },
        };
      }
      const id = `g${this.nextId++}`;
      const group = {
        id,
        name: String(body.name).trim(),
        currency: body.currency,
        founders: (body.members as string[]).map((name, i) => ({ id: `m${i + 1}`, name })),
      };
      this.groups.set(id, group);
      this.ops.set(id, []);
      return { status: 201, body: { ...group, seq: 0 } };
    }
    const match = /^\/v1\/groups\/([^/]+)(\/sync|\/totals)?$/.exec(path);
    const group = match && this.groups.get(decodeURIComponent(match[1]));
    if (!match || !group)
      return { status: 404, body: { error: 'not_found', message: 'No group with that id.' } };
    const stored = this.ops.get(group.id)!;
    if (!match[2]) return { status: 200, body: { ...group, seq: stored.at(-1)?.seq ?? 0 } };
    if (match[2] === '/totals') return { status: 200, body: this.totals(group, stored) };
    const newest = stored.at(-1)?.seq ?? 0;
    if (body.since > newest) {
      return {
        status: 409,
        body: {
          error: 'seq_ahead',
          message: `since is ${body.since}, past this group's newest seq ${newest}. Fetch the group again from 0.`,
        },
      };
    }

    if ((body.ops as unknown[]).length > maxOpsPerSync) {
      return {
        status: 422,
        body: {
          error: 'bad_sync',
          message: `ops is a list of at most ${maxOpsPerSync} operations.`,
        },
      };
    }
    const fresh: Op[] = (body.ops as unknown[]).map(
      (o) => opToJson(opFromJson(o)) as unknown as Op,
    );
    const seen = [...stored];
    const keys = new Set(stored.map((op) => `${op.clientId}\u0000${op.opId}`));
    const adding: Op[] = [];
    for (const op of fresh) {
      const key = `${op.clientId}\u0000${op.opId}`;
      if (keys.has(key)) continue;
      const state = fold(group.founders, seen);
      const ids = new Set(state.members.map((m) => m.id));
      try {
        if (op.kind === 'expense') {
          validateExpense(op.expense!, ids);
          splitExpense(op.expense!);
        }
        if (op.kind === 'member' && !ids.has(op.member!.id) && /^m\d+$/.test(op.member!.id)) {
          throw new SplitError('bad_member', 'Member ids m1, m2 and so on are for founders.');
        }
        if (op.kind === 'member' && !ids.has(op.member!.id) && ids.size >= maxMembers) {
          throw new SplitError('too_many_members', `A group has at most ${maxMembers} members.`);
        }
      } catch (e) {
        const err = e as SplitError;
        return { status: 422, body: { error: err.code, message: err.message, opId: op.opId } };
      }
      keys.add(key);
      seen.push(op);
      adding.push(op);
    }
    for (const op of adding) stored.push({ ...op, seq: ++this.seq });
    return {
      status: 200,
      body: {
        stored: adding.length,
        seq: stored.at(-1)?.seq ?? 0,
        ops: stored.filter((op) => op.seq! > body.since),
      },
    };
  }

  /** As the server's _totals: both read the spending from their core. */
  private totals(group: { currency: string; founders: Member[] }, stored: Op[]) {
    const state = fold(group.founders, stored);
    const s = spending(state.members, state.expenses);
    return {
      currency: group.currency,
      spent: s.spentCents,
      members: state.members.map((m) => ({
        id: m.id,
        name: m.name,
        paid: s.paid.get(m.id),
        share: s.share.get(m.id),
      })),
    };
  }
}
