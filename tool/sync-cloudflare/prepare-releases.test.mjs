import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import test from 'node:test';
import { prepareReleases } from './prepare-releases.mjs';

const api = 'https://api.github.com/repos/M1gr4ine/Togata/releases';
const stable = 'v3.2.4';
const beta = 'v3.2.5-beta.10';

function fixture() {
  const files = new Map();
  function release(tag, prerelease) {
    const base = `https://github.com/M1gr4ine/Togata/releases/download/${tag}/`;
    const names = ['Togata-Windows-x64.zip', 'Togata-Android-arm64-v8a.apk', 'Togata-Android-x86_64.apk'];
    if (!prerelease) names.push('Togata-iOS.ipa', 'Togata-macOS.zip');
    function file(name, body) {
      const hash = createHash('sha256').update(body).digest('hex');
      return { name, state: 'uploaded', browser_download_url: base + name, size: body.length, digest: 'sha256:' + hash };
    }
    const assets = names.map(name => file(name, name));
    const sums = assets.map(a => `${a.digest.slice(7)}  ${a.name}\n`).join('');
    files.set(base + 'SHA256SUMS.txt', sums);
    assets.push(file('SHA256SUMS.txt', sums));
    return { tag_name: tag, draft: false, prerelease, body: '说明', assets };
  }
  const latest = release(stable, false);
  const rows = [release('v3.2.5-beta.2', true), latest, release(beta, true)];
  const get = async url => {
    if (url === api + '/latest') return Response.json(latest);
    if (url === api + '?per_page=100') return Response.json(rows);
    assert.ok(files.has(url), url);
    return new Response(files.get(url));
  };
  return { latest, rows, get, files };
}

test('发布前校验数值最高的 Beta，正式版和列表一起换版', async () => {
  const { get, rows } = fixture();
  const snapshot = await prepareReleases(beta, get);
  assert.equal(snapshot.latest.tag_name, stable);
  assert.deepEqual(snapshot.pages, [rows, [], []]);
  rows[2].body = '修订说明';
  assert.notEqual((await prepareReleases(stable, get)).revision, snapshot.revision);
  await assert.rejects(prepareReleases('v3.2.5-beta.2', get), /预期标签/);
});

test('拒绝未发布标签、正式版缺包、篡改的清单和不匹配的 Beta 摘要', async () => {
  const { get, rows, latest, files } = fixture();
  await assert.rejects(prepareReleases('v3.2.6', get), /预期标签/);
  rows[2].assets[0].digest = 'sha256:' + '0'.repeat(64);
  await assert.rejects(prepareReleases(beta, get), /Togata-Windows-x64.zip 与校验清单不符/);
  const ipa = latest.assets.splice(3, 1)[0];
  await assert.rejects(prepareReleases(stable, get), /Togata-iOS.ipa 缺失/);
  latest.assets.push(ipa);
  files.set(latest.assets.find(a => a.name === 'SHA256SUMS.txt').browser_download_url, 'wrong');
  await assert.rejects(prepareReleases(stable, get), /校验清单与 GitHub 摘要不符/);
});
