const assert = require('node:assert/strict');
const { createHash, randomBytes } = require('node:crypto');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const test = require('node:test');
const { setTimeout: delay } = require('node:timers/promises');
const { Miniflare, convertV4MiniflareOptions } = require('miniflare');

function startWorker(t, configFile, bindings) {
  const config = JSON.parse(readFileSync(join(__dirname, configFile), 'utf8'));
  const space = config.durable_objects.bindings[0];
  const worker = {
    name: config.name,
    modules: [config.main, 'space.mjs'].map(file => ({ type: 'ESModule', path: join(__dirname, file) })),
    modulesRoot: __dirname,
    compatibilityDate: config.compatibility_date,
    bindings,
    durableObjects: {
      [space.name]: {
        className: space.class_name,
        useSQLite: config.migrations[0].new_sqlite_classes.includes(space.class_name),
      },
    },
    ratelimits: Object.fromEntries((config.ratelimits ?? []).map(({ name, ...rate }) => [name, rate])),
  };
  const mf = new Miniflare(convertV4MiniflareOptions(worker));
  t.after(() => mf.dispose());
  return { mf, config };
}

test('私人试用校验授权、密文、并发创建和条件更新', async t => {
  const auth = 'Basic ' + Buffer.from('trial:' + randomBytes(24).toString('hex')).toString('base64');
  const { mf } = startWorker(t, 'wrangler.jsonc', {
    SYNC_AUTH_SHA256: createHash('sha256').update(auth).digest('hex'),
  });
  const url = 'https://trial.invalid/sync.dat';
  const get = () => mf.dispatchFetch(url, { headers: { Authorization: auth } });
  const put = (data, conditions) => mf.dispatchFetch(url, {
    method: 'PUT', headers: { Authorization: auth, ...conditions }, body: data,
  });
  const create = { 'If-None-Match': '*' };
  const a = 'togata1.' + randomBytes(76).toString('base64url');
  const b = 'togata1.' + randomBytes(100).toString('base64url');
  assert.equal((await mf.dispatchFetch(url)).status, 401);
  assert.equal((await mf.dispatchFetch(url, {
    method: 'PUT', headers: { Authorization: 'Basic Zm9vOmJhcg==', ...create }, body: a,
  })).status, 401);
  assert.equal((await mf.dispatchFetch(url + '/')).status, 400);
  assert.equal((await put(a, {})).status, 428);
  assert.equal((await put(a, { ...create, 'If-Match': '*' })).status, 400);
  assert.equal((await put('{"title":"plaintext"}', create)).status, 400);
  assert.equal((await put('togata1.' + 'x'.repeat(2 * 1024 * 1024), create)).status, 413);
  assert.equal((await get()).status, 404);

  const created = await Promise.all([put(a, create), put(b, create)]);
  assert.deepEqual(created.map(r => r.status).sort(), [201, 412]);
  const first = await get();
  assert.equal(first.status, 200);
  assert.equal(await first.text(), created[0].status === 201 ? a : b);
  assert.match(first.headers.get('cache-control'), /no-store/);
  const tag = first.headers.get('etag');
  assert.match(tag, /^"[a-z0-9-]+"$/);
  assert.equal((await get()).headers.get('etag'), tag);
  const update = { 'If-Match': tag };
  const updated = await Promise.all([put(a, update), put(b, update)]);
  assert.deepEqual(updated.map(r => r.status).sort(), [204, 412]);
  assert.equal((await put(b, update)).status, 412);
  const last = await get();
  assert.notEqual(last.headers.get('etag'), tag);
  assert.equal(await last.text(), updated[0].status === 204 ? a : b);
});

const spacesUrl = 'https://spaces.invalid/v1/sync.dat';
const pairUrl = 'https://spaces.invalid/v1/pair';
const inviteHeader = 'X-Togata-Invite';

function credentials() {
  const password = randomBytes(32).toString('base64url');
  const user = createHash('sha256').update(password, 'utf8').digest('hex').slice(0, 32);
  return { user, password };
}

function authorization({ user, password }) {
  return 'Basic ' + Buffer.from(`${user}:${password}`, 'utf8').toString('base64');
}

function pairing(mf, auth) {
  return (id, step, options = {}) => mf.dispatchFetch(pairUrl, {
    method: 'POST', ...options,
    headers: { Authorization: auth, 'X-Togata-Pair': id, 'X-Togata-Step': step, ...options.headers },
  });
}

async function waitForPair(pair, id) {
  // An out-of-order ack distinguishes a registered wait from a request still in transit.
  for (let i = 0; i < 20; i++) {
    const { status } = await pair(id, 'ack');
    if (status === 409) return;
    assert.equal(status, 410);
    await delay(10);
  }
  assert.fail('配对等待请求未到达');
}

test('多用户服务拒绝越界访问，两套凭据隔离，单空间条件写保持原子性', async t => {
  const { mf } = startWorker(t, 'wrangler.spaces.jsonc');
  const first = credentials();
  const second = credentials();
  const firstAuth = authorization(first);
  const secondAuth = authorization(second);
  const forged = authorization({ user: first.user, password: second.password });
  const get = auth => mf.dispatchFetch(spacesUrl, { headers: { Authorization: auth } });
  const put = (auth, data, conditions) => mf.dispatchFetch(spacesUrl, {
    method: 'PUT', headers: { Authorization: auth, ...conditions }, body: data,
  });
  const create = { 'If-None-Match': '*' };
  const a = 'togata1.' + randomBytes(72).toString('base64url');
  const b = 'togata1.' + randomBytes(80).toString('base64url');

  assert.equal((await mf.dispatchFetch(spacesUrl)).status, 401);
  const invalid = [
    'Bearer ' + firstAuth.slice(6),
    authorization({ ...first, password: first.password + '=' }),
    authorization({ ...first, user: 'A' + first.user.slice(1) }),
    authorization({ ...first, password: first.password.slice(0, 42) + '/' }),
    forged,
  ];
  for (const auth of invalid) {
    const denied = await get(auth);
    assert.equal(denied.status, 401);
    assert.equal(await denied.text(), '');
  }
  for (const url of ['http://spaces.invalid/v1/sync.dat', 'https://spaces.invalid/', 'https://spaces.invalid/sync.dat',
    spacesUrl + '/extra', spacesUrl + '?space=other']) {
    assert.equal((await mf.dispatchFetch(url, { headers: { Authorization: firstAuth } })).status, 400);
  }
  const removed = await mf.dispatchFetch(spacesUrl, { method: 'DELETE', headers: { Authorization: firstAuth } });
  assert.equal(removed.status, 405);
  assert.equal(removed.headers.get('allow'), 'GET, PUT');
  assert.equal((await put(firstAuth, a, {})).status, 428);
  assert.equal((await get(firstAuth)).status, 404);

  assert.equal((await put(forged, b, create)).status, 401);
  const created = await Promise.all([put(firstAuth, a, create), put(firstAuth, b, create)]);
  assert.deepEqual(created.map(res => res.status).sort(), [201, 412]);
  const stored = await get(firstAuth);
  assert.equal(await stored.text(), created[0].status === 201 ? a : b);
  const tag = stored.headers.get('etag');
  assert.match(tag, /^"[a-z0-9-]+"$/);
  assert.match(stored.headers.get('cache-control'), /no-store/);
  assert.equal((await get(forged)).status, 401);

  assert.equal((await get(secondAuth)).status, 404);
  const secondCreated = await put(secondAuth, b, create);
  assert.equal(secondCreated.status, 201);
  const secondTag = secondCreated.headers.get('etag');
  const match = { 'If-Match': tag };
  assert.equal((await put(forged, b, match)).status, 401);
  assert.equal((await put(secondAuth, a, match)).status, 412);
  const updated = await Promise.all([put(firstAuth, a, match), put(firstAuth, b, match)]);
  assert.deepEqual(updated.map(res => res.status).sort(), [204, 412]);
  const firstCurrent = await get(firstAuth);
  assert.notEqual(firstCurrent.headers.get('etag'), tag);
  assert.equal(await firstCurrent.text(), updated[0].status === 204 ? a : b);
  const secondCurrent = await get(secondAuth);
  assert.equal(secondCurrent.headers.get('etag'), secondTag);
  assert.equal(await secondCurrent.text(), b);
});

test('多用户服务按来源限流，触发限流后其他来源仍可读取', async t => {
  const { mf, config } = startWorker(t, 'wrangler.spaces.jsonc');
  const rate = config.ratelimits[0].simple;
  const firstSource = '192.0.2.3';
  for (let i = 0; i < rate.limit; i++) {
    const unauthorized = await mf.dispatchFetch(spacesUrl, { headers: { 'CF-Connecting-IP': firstSource } });
    assert.equal(unauthorized.status, 401);
  }
  const auth = authorization(credentials());
  const get = source => mf.dispatchFetch(spacesUrl, {
    headers: { Authorization: auth, 'CF-Connecting-IP': source },
  });
  const limited = await get(firstSource);
  assert.equal(limited.status, 429);
  assert.equal(limited.headers.get('retry-after'), String(rate.period));
  assert.equal((await pairing(mf, auth)(randomBytes(16).toString('hex'), 'cancel', {
    headers: { 'CF-Connecting-IP': firstSource },
  })).status, 429);
  assert.equal((await get('192.0.2.4')).status, 404);
});

test('配对通知校验认证、方法、编号、步骤、邀请和空请求体', async t => {
  const { mf } = startWorker(t, 'wrangler.spaces.jsonc');
  const auth = authorization(credentials());
  const id = randomBytes(16).toString('hex');
  const pair = pairing(mf, auth);
  assert.equal((await mf.dispatchFetch(pairUrl, { method: 'POST' })).status, 401);
  assert.equal((await mf.dispatchFetch(pairUrl + '?step=wait', { method: 'POST' })).status, 400);
  const invalidMethod = await pair(id, 'wait', { method: 'GET' });
  assert.equal(invalidMethod.status, 405);
  assert.equal(invalidMethod.headers.get('allow'), 'POST');
  assert.equal((await pair('', 'wait')).status, 400);
  assert.equal((await pair('A' + id.slice(1), 'wait')).status, 400);
  assert.equal((await pair(id, 'constructor')).status, 400);
  assert.equal((await pair(id, 'wait', { body: 'unexpected' })).status, 400);
  assert.equal((await pair(id, 'join', { headers: { 'Content-Length': '0' } })).status, 410);

  const invite = 'togata1.' + randomBytes(76).toString('base64url');
  for (const step of ['wait', 'join', 'ready', 'done', 'ack', 'cancel']) {
    const response = await pair(id, step, { headers: { [inviteHeader]: invite } });
    assert.equal(response.status, 400, step);
    assert.equal(response.headers.get(inviteHeader), null);
  }
  assert.equal((await pair(id, 'add')).status, 400);
  for (const invalid of ['', '{"text":"plaintext"}', 'togata1.short', invite + '=',
    'togata1.' + randomBytes(763).toString('base64url')]) {
    const response = await pair(id, 'add', { headers: { [inviteHeader]: invalid } });
    assert.equal(response.status, 400);
    assert.equal(response.headers.get(inviteHeader), null);
  }
});

test('邀请只交给匹配的等待端，同空间再次配对无残留', { timeout: 10_000 }, async t => {
  const { mf } = startWorker(t, 'wrangler.spaces.jsonc');
  const auth = authorization(credentials());
  const pair = pairing(mf, auth);
  const otherPair = pairing(mf, authorization(credentials()));
  const get = () => mf.dispatchFetch(spacesUrl, { headers: { Authorization: auth } });
  const put = (data, condition) => mf.dispatchFetch(spacesUrl, {
    method: 'PUT', headers: { Authorization: auth, ...condition }, body: data,
  });

  let writeCondition = { 'If-None-Match': '*' };
  for (let i = 0; i < 2; i++) {
    const id = randomBytes(16).toString('hex');
    const invite = i === 0 ? 'togata1.' + randomBytes(762).toString('base64url') : null;
    const joinStep = invite ? 'add' : 'join';
    const options = invite ? { headers: { [inviteHeader]: invite } } : {};
    const waiting = pair(id, 'wait');
    await waitForPair(pair, id);
    const denied = await otherPair(id, joinStep, options);
    assert.equal(denied.status, 410);
    assert.equal(denied.headers.get(inviteHeader), null);
    const mismatched = await pair(randomBytes(16).toString('hex'), joinStep, options);
    assert.equal(mismatched.status, 410);
    assert.equal(mismatched.headers.get(inviteHeader), null);
    const joining = pair(id, joinStep, options);
    const joined = await waiting;
    assert.equal(joined.status, 204);
    assert.equal(joined.headers.get(inviteHeader), invite);
    assert.match(joined.headers.get('cache-control'), /no-store/);

    const initial = 'togata1.' + randomBytes(76).toString('base64url');
    const written = await put(initial, writeCondition);
    assert.equal(written.status, i === 0 ? 201 : 204);
    const ready = pair(id, 'ready');
    const desktopReady = await joining;
    assert.equal(desktopReady.status, 204);
    assert.equal(desktopReady.headers.get(inviteHeader), null);
    assert.equal(await (await get()).text(), initial);

    const merged = 'togata1.' + randomBytes(80).toString('base64url');
    const updated = await put(merged, { 'If-Match': written.headers.get('etag') });
    assert.equal(updated.status, 204);
    const done = pair(id, 'done');
    const mobileDone = await ready;
    assert.equal(mobileDone.status, 204);
    assert.equal(mobileDone.headers.get(inviteHeader), null);
    assert.equal(await (await get()).text(), merged);
    const ack = await pair(id, 'ack');
    assert.equal(ack.status, 204);
    assert.equal(ack.headers.get(inviteHeader), null);
    const desktopAck = await done;
    assert.equal(desktopAck.status, 204);
    assert.equal(desktopAck.headers.get(inviteHeader), null);
    assert.equal((await pair(id, 'ack')).status, 410);
    writeCondition = { 'If-Match': updated.headers.get('etag') };
  }
});

test('新配对替换旧等待，同编号取消只唤醒本空间', { timeout: 10_000 }, async t => {
  const { mf } = startWorker(t, 'wrangler.spaces.jsonc');
  const pair = pairing(mf, authorization(credentials()));
  const otherPair = pairing(mf, authorization(credentials()));
  const oldId = randomBytes(16).toString('hex');
  const newId = randomBytes(16).toString('hex');
  const first = pair(oldId, 'wait');
  await waitForPair(pair, oldId);
  const second = pair(newId, 'wait');
  assert.equal((await first).status, 410);
  assert.equal((await pair(oldId, 'cancel')).status, 410);
  assert.equal((await otherPair(newId, 'cancel')).status, 410);
  const joining = pair(newId, 'join');
  assert.equal((await second).status, 204);
  assert.equal((await pair(newId, 'cancel')).status, 204);
  assert.equal((await joining).status, 410);
  assert.equal((await pair(newId, 'ready')).status, 410);
});
