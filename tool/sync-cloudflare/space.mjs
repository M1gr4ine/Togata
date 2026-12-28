import { DurableObject } from 'cloudflare:workers';

const maxBytes = 2 * 1024 * 1024;
const maxInviteLength = 1024;
const inviteHeader = 'X-Togata-Invite';
const pairWaitMs = 85_000;
const pairNext = { wait: 'join', join: 'ready', ready: 'done', done: 'ack', ack: null };
export const cache = { 'Cache-Control': 'private, no-store, no-transform' };

export function reply(status, headers = {}) {
  return new Response(null, { status, headers: { ...cache, ...headers } });
}

function validEnvelope(data) {
  return data.length >= 68 && data.length % 4 !== 1 &&
    data.startsWith('togata1.') && !/[^A-Za-z0-9_-]/.test(data.slice(8));
}

export async function serveSyncFile(request, space) {
  if (request.method === 'GET') return space.read();
  if (request.method !== 'PUT') return reply(405, { Allow: 'GET, PUT' });
  const create = request.headers.get('If-None-Match');
  const update = request.headers.get('If-Match');
  if (create === null && update === null) return reply(428);
  if (create !== null && (create !== '*' || update !== null)) return reply(400);

  const size = request.headers.get('Content-Length');
  if (size === null) return reply(411);
  if (Number(size) > maxBytes) return reply(413);
  const data = await request.text();
  if (data.length !== Number(size) || !validEnvelope(data)) return reply(400);
  return space.write(data, update);
}

export async function servePair(request, space) {
  if (request.method !== 'POST') return reply(405, { Allow: 'POST' });
  const id = request.headers.get('X-Togata-Pair');
  const step = request.headers.get('X-Togata-Step');
  if (!/^[a-f0-9]{32}$/.test(id) || (step !== 'cancel' && step !== 'add' && !Object.hasOwn(pairNext, step))) {
    return reply(400);
  }
  const invite = request.headers.get(inviteHeader);
  if (step === 'add') {
    if (invite === null || invite.length > maxInviteLength || !validEnvelope(invite)) return reply(400);
  } else if (invite !== null) {
    return reply(400);
  }
  if (request.body && !(await request.body.getReader().read()).done) return reply(400);
  const result = await space.pair(id, step, invite);
  if (typeof result === 'number') return reply(result);
  return reply(result.status, { [inviteHeader]: result.invitation });
}

export class SyncSpace extends DurableObject {
  #pendingPair = null;

  read() {
    const file = this.ctx.storage.kv.get('file');
    if (!file) return reply(404);
    return new Response(file.data, {
      headers: { ...cache, ETag: file.tag, 'Content-Type': 'application/octet-stream' },
    });
  }

  write(data, matching) {
    // Keep comparison and replacement synchronous in this single SQLite-backed object.
    const kv = this.ctx.storage.kv;
    const file = kv.get('file');
    if ((file?.tag ?? null) !== matching) return reply(412);
    const tag = '"' + crypto.randomUUID() + '"';
    kv.put('file', { tag, data });
    return reply(file ? 204 : 201, { ETag: tag });
  }

  pair(id, step, invite) {
    if (step === 'add') step = 'join';
    const pending = this.#pendingPair;
    if (step === 'wait') {
      pending?.finish(410);
    } else {
      if (pending?.id !== id) return 410;
      if (step === 'cancel') {
        pending.finish(410);
        return 204;
      }
      if (pending.next !== step) return 409;
      pending.finish(204, invite);
      if (step === 'ack') return 204;
    }

    return new Promise(resolve => {
      // Keep the status-only RPC result for calls without invitations during Worker and DO updates.
      const finish = (status, invitation) => {
        clearTimeout(timeout);
        this.#pendingPair = null;
        resolve(invitation ? { status, invitation } : status);
      };
      const timeout = setTimeout(() => finish(410), pairWaitMs);
      this.#pendingPair = { id, next: pairNext[step], finish };
    });
  }
}
