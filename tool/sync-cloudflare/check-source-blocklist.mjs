import { readFile } from 'node:fs/promises';

const baseline = ['localtest.me', '*.localtest.me', 'localhost.direct', '*.localhost.direct'];
const origin = 'togata-sync.togata.workers.dev';
const domain = /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const local = /\.(?:localhost|local|localdomain|internal|home|lan|arpa|onion)$/;

export function checkSourceBlocklist(data) {
  const { version, blocked } = data;
  if (Object.keys(data).length !== 2 || !Number.isSafeInteger(version) || version < 1 || version > 0x7fffffff ||
      !Array.isArray(blocked) || blocked.length > 128 || new Set(blocked).size !== blocked.length) {
    throw new Error('来源拦截规则的版本、结构或条数无效。');
  }
  if (!baseline.every(name => blocked.includes(name)) || (version === 1 && blocked.join() !== baseline.join())) {
    throw new Error('不能移除内置规则或改写内置版本。');
  }
  let size = 0;
  for (const rule of blocked) {
    if (typeof rule !== 'string') throw new Error('来源拦截规则只接受域名字符串。');
    const host = rule.startsWith('*.') ? rule.slice(2) : rule;
    if (host.length > 253 || !domain.test(host) || local.test(host) ||
        (rule === origin || (rule.startsWith('*.') && origin.endsWith('.' + host)))) {
      throw new Error('来源拦截规则中含不规范的公网域名或会拦截更新服务。');
    }
    size += rule.length;
  }
  if (size > 12 * 1024) throw new Error('来源拦截规则中的域名合计超过 12 KiB。');
}

if (import.meta.main) {
  const data = JSON.parse(await readFile(new URL('./source-blocklist.json', import.meta.url), 'utf8'));
  checkSourceBlocklist(data);
  console.log(`Togata source blocklist v${data.version}, ${data.blocked.length} rules`);
}
