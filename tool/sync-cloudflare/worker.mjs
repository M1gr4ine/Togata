import { cache, reply, serveSyncFile } from './space.mjs';
export { SyncSpace } from './space.mjs';

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.protocol !== 'https:' || url.search) return reply(400);
    if (url.pathname === '/' && request.method === 'GET') {
      return new Response('Togata 同步测试服务可访问。请在应用内使用完整文件地址。', {
        headers: { ...cache, 'Content-Type': 'text/plain; charset=utf-8' },
      });
    }
    // The client interprets 404 as permission to create a missing file.
    if (url.pathname !== '/sync.dat') return reply(400);
    if (!env.SYNC_AUTH_SHA256) return reply(503);
    const token = request.headers.get('Authorization');
    if (!token?.startsWith('Basic ')) return reply(401);
    const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(token));
    const hex = Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, '0')).join('');
    if (hex !== env.SYNC_AUTH_SHA256) return reply(401);

    return serveSyncFile(request, env.SPACE.getByName('trial'));
  },
};
