import { reply, servePair, serveSyncFile } from './space.mjs';
export { SyncSpace } from './space.mjs';

const utf8 = new TextEncoder();

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const pair = url.href === url.origin + '/v1/pair';
    if (url.protocol !== 'https:' || (!pair && url.href !== url.origin + '/v1/sync.dat')) return reply(400);

    const source = request.headers.get('CF-Connecting-IP') ?? 'unknown';
    const { success } = await env.SOURCE_RATE_LIMIT.limit({ key: source });
    if (!success) return reply(429, { 'Retry-After': '60' });

    // The allowed credentials are 76 ASCII bytes, including the colon.
    const encoded = request.headers.get('Authorization')?.match(/^Basic +([A-Za-z0-9+/]{102}==)$/i);
    const credentials = encoded && atob(encoded[1]).match(/^([a-f0-9]{32}):([A-Za-z0-9_-]{43})$/);
    if (!credentials) return reply(401);
    const [, user, password] = credentials;
    const digest = await crypto.subtle.digest('SHA-256', utf8.encode(password));
    const name = Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, '0')).join('');
    if (!crypto.subtle.timingSafeEqual(utf8.encode(user), utf8.encode(name.slice(0, 32)))) return reply(401);

    const space = env.SPACE.getByName(name);
    return pair ? servePair(request, space) : serveSyncFile(request, space);
  },
};
