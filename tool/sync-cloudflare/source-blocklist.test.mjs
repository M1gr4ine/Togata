import assert from 'node:assert/strict';
import test from 'node:test';
import { checkSourceBlocklist } from './check-source-blocklist.mjs';
import snapshot from './source-blocklist.json' with { type: 'json' };

test('发布前核对来源规则快照，保留内置域名并允许独立升版', () => {
  checkSourceBlocklist(snapshot);
  const version = snapshot.version + 1;
  const blocked = [...snapshot.blocked, 'cdn.example.org', '*.media.example.net'];
  checkSourceBlocklist({ version, blocked });
  for (const invalid of [
    { version: 0, blocked }, { version: 1, blocked }, { version: 2.5, blocked },
    { version, blocked: blocked.slice(1) }, { version, blocked, allowed: [] },
    { version, blocked: [...blocked, ...blocked] },
    { version, blocked: [...blocked, ...Array.from({ length: 128 }, (_, i) => i + '.example.org')] },
    { version, blocked: [...blocked, ...Array.from({ length: 100 }, (_, i) => i + '.' + 'x'.repeat(61) + '.' + 'y'.repeat(61) + '.org')] },
  ]) {
    assert.throws(() => checkSourceBlocklist(invalid));
  }
});

test('不允许注入动作、网址、地址、无效通配符或禁止更新服务', () => {
  for (const rule of [
    'blocked.example.org.', 'EXAMPLE.ORG', '*.org', '*.*.example.org', 'local.lan',
    'https://cdn.example.org', '127.0.0.1', 'host.example.org:443', 'line\nbreak.example.org',
    { domain: 'example.org', action: 'proxy' }, 'togata-sync.togata.workers.dev', '*.workers.dev',
  ]) {
    assert.throws(() => checkSourceBlocklist({ version: 2, blocked: [...snapshot.blocked, rule] }));
  }
});
