import { cache, reply, servePair, serveSyncFile } from './space.mjs';
import snapshot from './release-snapshot.json';
import blocklist from './source-blocklist.json';
export { SyncSpace } from './space.mjs';

const utf8 = new TextEncoder();
const releasePaths = new Map([
  ['/v1/releases/latest', snapshot.latest],
  ['/v1/releases/1', snapshot.pages[0]],
  ['/v1/releases/2', snapshot.pages[1]],
  ['/v1/releases/3', snapshot.pages[2]],
]);

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.protocol !== 'https:' || url.href !== url.origin + url.pathname) return reply(400);
    const pair = url.pathname === '/v1/pair';
    const release = releasePaths.get(url.pathname);
    const rules = url.pathname === '/v1/source-blocklist';
    if (!release && !rules && !pair && url.pathname !== '/v1/sync.dat') return reply(400);
    if ((release || rules) && request.method !== 'GET') return reply(405, { Allow: 'GET' });

    const source = request.headers.get('CF-Connecting-IP') ?? 'unknown';
    const key = rules ? `blocklist:${source}` : release ? `releases:${source}` : source;
    const { success } = await env.SOURCE_RATE_LIMIT.limit({ key });
    if (!success) return reply(429, { 'Retry-After': '60' });
    if (rules) return Response.json(blocklist, { headers: cache });
    if (release) return serveRelease(url, release);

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

async function serveRelease(url, release) {
  const key = new Request(`${url.origin}/__togata-cache/${snapshot.revision}${url.pathname}`);
  let response = await caches.default.match(key);
  const status = response ? 'HIT' : 'MISS';
  if (!response) {
    response = Response.json(release, { headers: { 'Cache-Control': 'public, max-age=300' } });
    await caches.default.put(key, response.clone());
  }
  return new Response(response.body, {
    headers: {
      ...cache,
      'Content-Type': 'application/json; charset=utf-8',
      'X-Togata-Cache': status,
      'X-Togata-Revision': snapshot.revision,
    },
  });
}
