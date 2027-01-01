// Read-only post-deploy check. Rebuild from public GitHub data, never from the
// generated snapshot on the machine which ran Wrangler.
import assert from 'node:assert/strict';
import { prepareReleases } from './sync-cloudflare/prepare-releases.mjs';

const tag = process.argv[2];
if (!/^v\d+\.\d+\.\d+(?:-beta\.\d+)?$/.test(tag ?? '')) {
  throw new Error('请传入本次预期的 Latest 或最高 Beta 标签，例如 v3.3.0。');
}
const snapshot = await prepareReleases(tag);
const origin = 'https://togata-sync.togata.workers.dev/v1/releases/';
console.log(`GitHub Latest ${snapshot.latest.tag_name} · ${snapshot.revision}`);

async function verify(path, expected) {
  const nodes = new Set();
  for (let i = 0; i < 6; i++) {
    const response = await fetch(origin + path, { redirect: 'error', signal: AbortSignal.timeout(30000) });
    assert.equal(response.status, 200, path);
    assert.equal(response.headers.get('x-togata-revision'), snapshot.revision, `${path} 线上版本清单未同步`);
    assert.match(response.headers.get('cache-control') ?? '', /\bno-store\b/i);
    assert.deepEqual(await response.json(), expected, `${path} 内容与 GitHub 不符`);
    const node = response.headers.get('cf-ray')?.split('-').at(-1);
    const status = response.headers.get('x-togata-cache');
    assert.match(node ?? '', /^[A-Z]{3}$/);
    assert.ok(status === 'HIT' || status === 'MISS', `${path} 缺少缓存状态`);
    console.log(`${path} · ${node} · ${status}`);
    if (nodes.has(node) && status === 'HIT') return;
    nodes.add(node);
  }
  throw new Error(`${path} 没有在同一节点复现缓存命中`);
}

await verify('latest', snapshot.latest);
for (const [index, page] of snapshot.pages.entries()) {
  await verify(String(index + 1), page);
  if (page.length < 100) break;
}
console.log(`线上发布清单与 GitHub 一致，共 ${snapshot.pages.flat().length} 个版本。`);
