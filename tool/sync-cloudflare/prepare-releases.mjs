import { createHash } from 'node:crypto';
import { writeFile } from 'node:fs/promises';

const repo = 'M1gr4ine/Togata';
const api = `https://api.github.com/repos/${repo}/releases`;
const manifest = 'SHA256SUMS.txt';
const betaPackages = ['Togata-Windows-x64.zip', 'Togata-Android-arm64-v8a.apk', 'Togata-Android-x86_64.apk'];
const stablePackages = [...betaPackages, 'Togata-iOS.ipa', 'Togata-macOS.zip'];
const sha256 = data => createHash('sha256').update(data).digest('hex');
const version = /^v((?:0|[1-9]\d{0,8})(?:\.(?:0|[1-9]\d{0,8})){2})(?:-beta\.([1-9]\d{0,8}))?$/;
const numeric = new Intl.Collator('en', { numeric: true });

function published(row) {
  const { tag_name, draft, prerelease, body, assets } = row;
  if (draft !== false || typeof prerelease !== 'boolean' || typeof tag_name !== 'string' || !Array.isArray(assets)) {
    throw new Error('GitHub 返回的公开版本信息无效。');
  }
  return {
    tag_name, draft, prerelease, body,
    assets: assets.filter(a => a.name === manifest || stablePackages.includes(a.name))
      .map(({ name, size, state, browser_download_url, digest }) => ({ name, size, state, browser_download_url, digest })),
  };
}

async function verifyRelease(release, request) {
  const { tag_name: tag, prerelease, assets } = release;
  const base = `https://github.com/${repo}/releases/download/${tag}/`;
  function asset(name) {
    const found = assets.filter(a => a.name === name);
    if (found.length !== 1 || found[0].state !== 'uploaded' || found[0].browser_download_url !== base + name ||
        !Number.isSafeInteger(found[0].size) || found[0].size <= 0) {
      throw new Error(`${tag} 的 ${name} 缺失、重复或发布信息无效。`);
    }
    return found[0];
  }
  const sums = asset(manifest);
  if (sums.size > 65536) throw new Error(`${tag} 的校验清单过大。`);
  const bytes = new Uint8Array(await (await request(base + manifest)).arrayBuffer());
  if (bytes.length !== sums.size || 'sha256:' + sha256(bytes) !== sums.digest) {
    throw new Error(`${tag} 的校验清单与 GitHub 摘要不符。`);
  }
  const hashes = new Map();
  for (const line of new TextDecoder().decode(bytes).split(/\r?\n/).filter(Boolean)) {
    const match = /^([a-fA-F0-9]{64})  ([^\r\n]+)$/.exec(line);
    if (!match || hashes.has(match[2])) throw new Error(`${tag} 的校验清单格式无效或文件名重复。`);
    hashes.set(match[2], 'sha256:' + match[1].toLowerCase());
  }
  for (const name of prerelease ? betaPackages : stablePackages) {
    if (!hashes.has(name) || asset(name).digest !== hashes.get(name)) {
      throw new Error(`${tag} 的 ${name} 与校验清单不符。`);
    }
  }
}

export async function prepareReleases(expectedTag, fetchUrl = fetch) {
  async function request(url) {
    const response = await fetchUrl(url, {
      signal: AbortSignal.timeout(30_000),
      headers: { 'User-Agent': 'Togata-Release-Publisher' },
    });
    if (response.status !== 200) throw new Error(`读取 ${url} 失败 (HTTP ${response.status})。`);
    return response;
  }
  const latest = published(await (await request(api + '/latest')).json());
  const current = version.exec(latest.tag_name);
  if (latest.prerelease || !current || current[2]) throw new Error('Latest 必须是正式版。');
  const pages = [[], [], []];
  for (let page = 1; page <= pages.length; page++) {
    const rows = await (await request(api + '?per_page=100' + (page === 1 ? '' : '&page=' + page))).json();
    if (!Array.isArray(rows) || rows.length > 100) throw new Error('GitHub 发布列表格式无效。');
    pages[page - 1] = rows.map(published);
    if (rows.length < 100) break;
    if (page === pages.length) throw new Error('发布列表超过客户端检查范围。');
  }
  const releases = pages.flat();
  const stable = releases.find(row => row.tag_name === latest.tag_name);
  if (JSON.stringify(stable) !== JSON.stringify(latest)) throw new Error('Latest 与发布列表不一致。');
  // GitHub orders releases by creation time. Clients compare version numbers.
  let beta;
  for (const row of releases) {
    const tag = version.exec(row.tag_name);
    if (!tag) continue;
    if (Boolean(tag[2]) !== row.prerelease) throw new Error(`${row.tag_name} 与发布渠道不符。`);
    if (numeric.compare(tag[1], current[1]) <= 0) continue;
    if (!row.prerelease) throw new Error(`正式版 ${row.tag_name} 高于 Latest。`);
    if (!beta || numeric.compare(row.tag_name, beta.tag_name) > 0) beta = row;
  }
  if (expectedTag && expectedTag !== latest.tag_name && expectedTag !== beta?.tag_name) {
    throw new Error(`当前公开版本与预期标签 ${expectedTag} 不符。`);
  }
  await verifyRelease(latest, request);
  if (beta) await verifyRelease(beta, request);
  const revision = sha256(JSON.stringify({ latest, pages }));
  return { revision, latest, pages };
}

if (import.meta.main) {
  const snapshot = await prepareReleases(process.env.TOGATA_RELEASE_TAG);
  await writeFile(new URL('./release-snapshot.json', import.meta.url), JSON.stringify(snapshot));
  console.log(`Togata ${snapshot.latest.tag_name}, ${snapshot.pages.flat().length} releases, snapshot ${snapshot.revision}`);
}
