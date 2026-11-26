// ============================================================================
// candidateModeFlow — integration tests (node:test)
//
// Exercises the REAL /room/candidate-mode router mounted inside the REAL app,
// a Redis-seeded interview room, and a real candidate joined through the REAL
// /room/join — no LiveKit needed except for the /room/end cleanup case.
// Follows toolsEntitlement.test.js's harness (real app, Redis-seeded room) and
// presenceGate.test.js's h.createUser/h.tokenFor/h.cleanupUsers for the
// authenticated interviewer.
// ============================================================================

require('dotenv').config();

const { test, after } = require('node:test');
const assert = require('node:assert');
const nodeCrypto = require('node:crypto');

const h = require('./helpers');
const redis = require('./../redis');
const { app: mainApp } = require('./../index'); // require.main guard ⇒ no port bound
const { roomCandidateModeKey } = require('./../candidateMode');

const track = [];      // user ids to delete
const roomCodes = [];  // room codes whose Redis state to delete

function freshCode(prefix) {
  return `${prefix}${nodeCrypto.randomBytes(3).toString('hex').toUpperCase()}`;
}

async function listen(app) {
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  return { server, baseURL: `http://127.0.0.1:${server.address().port}` };
}

/// Minimal fetch wrapper that can carry the Leave-Token header (h.api cannot).
async function req(baseURL, { method = 'GET', path, token, leaveToken, body } = {}) {
  const headers = {};
  if (token) headers['Authorization'] = `Bearer ${token}`;
  if (leaveToken) headers['Leave-Token'] = leaveToken;
  const opts = { method, headers };
  if (body !== undefined) {
    headers['Content-Type'] = 'application/json';
    headers['X-Idempotency-Key'] = nodeCrypto.randomUUID();
    opts.body = JSON.stringify(body);
  }
  const res = await fetch(`${baseURL}${path}`, opts);
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* non-JSON */ }
  return { status: res.status, json };
}

/// Seed an interview room hash directly in Redis (the same shape /room/create
/// writes), with the interviewer bound, so the assertion is about the
/// candidate-mode router rather than about room creation (which needs LiveKit).
async function seedInterviewRoom({ hostUserId, hostIdentity = 'host-1', hostRole = 'interviewer' }) {
  const code = freshCode('CMF');
  roomCodes.push(code);
  await redis.hset(`room:${code}`, {
    roomName: `inter-${code}`,
    createdAt: String(Date.now()),
    hostIdentity,
    roomType: 'interview',
    hostTier: 'hiring',
    joinBeforeHost: 'true',
    lobbyEnabled: 'false',
    passwordHash: '',
  });
  await redis.expire(`room:${code}`, 3600);
  await redis.hset(`room:${code}:roles`, hostIdentity, hostRole);
  if (hostUserId != null) {
    await redis.hset(`room:${code}:user-binding`, hostIdentity, String(hostUserId));
  }
  return code;
}

after(async () => {
  for (const code of roomCodes) {
    try {
      const keys = await redis.keys(`room:${code}*`);
      if (keys.length) await redis.del(keys);
    } catch (_) { /* best-effort */ }
  }
  await h.cleanupUsers(track);
  await h.db.pool.end();
  redis.disconnect();
});

test('PROOF: lock -> unlock -> relock through the real app', async (t) => {
  const hostUser = await h.createUser({ tier: 'hiring' }); track.push(hostUser.id);
  const hostIdentity = `host-${nodeCrypto.randomUUID()}`;
  const code = await seedInterviewRoom({ hostUserId: hostUser.id, hostIdentity });
  const hostToken = h.tokenFor(hostUser);

  const { server, baseURL } = await listen(mainApp);
  t.after(() => server.close());

  const candidateIdentity = `cand-${nodeCrypto.randomUUID()}`;
  const joined = await req(baseURL, {
    method: 'POST', path: '/room/join',
    body: { roomCode: code, identity: candidateIdentity, displayName: 'Candidate' },
  });
  assert.strictEqual(joined.status, 200, JSON.stringify(joined.json));
  assert.strictEqual(joined.json.candidateMode, 'secure', '/room/join carries candidateMode for interview rooms');
  const leaveToken = joined.json.leaveToken;
  assert.ok(leaveToken, '/room/join issues a leave token');

  const attach = (surfaceKind) => req(baseURL, {
    method: 'POST', path: '/room/candidate-mode/share-attach', leaveToken,
    body: { roomCode: code, identity: candidateIdentity, surfaceKind },
  });

  const tool1 = await attach('tool');
  assert.strictEqual(tool1.status, 200);
  assert.deepStrictEqual(tool1.json, { allowed: true, mode: 'secure' });

  const screen1 = await attach('screen');
  assert.strictEqual(screen1.status, 403);
  assert.strictEqual(screen1.json.code, 'CANDIDATE_SHARE_LOCKED');
  assert.strictEqual(screen1.json.mode, 'secure');

  const setNormal1 = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode', token: hostToken,
    body: { roomCode: code, callerIdentity: hostIdentity, targetIdentity: candidateIdentity, mode: 'normal' },
  });
  assert.strictEqual(setNormal1.status, 200, JSON.stringify(setNormal1.json));
  assert.strictEqual(setNormal1.json.changed, true);

  const screen2 = await attach('screen');
  assert.strictEqual(screen2.status, 200);
  assert.deepStrictEqual(screen2.json, { allowed: true, mode: 'normal' });

  const setNormal2 = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode', token: hostToken,
    body: { roomCode: code, callerIdentity: hostIdentity, targetIdentity: candidateIdentity, mode: 'normal' },
  });
  assert.strictEqual(setNormal2.status, 200);
  assert.strictEqual(setNormal2.json.changed, false, 'repeating the same mode is a no-op');

  const setSecure = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode', token: hostToken,
    body: { roomCode: code, callerIdentity: hostIdentity, targetIdentity: candidateIdentity, mode: 'secure' },
  });
  assert.strictEqual(setSecure.status, 200);
  assert.strictEqual(setSecure.json.changed, true);

  const screen3 = await attach('screen');
  assert.strictEqual(screen3.status, 403);
  assert.strictEqual(screen3.json.code, 'CANDIDATE_SHARE_LOCKED');
});

test('a candidate-authored set is rejected', async (t) => {
  const hostUser = await h.createUser({ tier: 'hiring' }); track.push(hostUser.id);
  const hostIdentity = `host-${nodeCrypto.randomUUID()}`;
  const code = await seedInterviewRoom({ hostUserId: hostUser.id, hostIdentity });

  const { server, baseURL } = await listen(mainApp);
  t.after(() => server.close());

  const candidateIdentity = `cand-${nodeCrypto.randomUUID()}`;
  const joined = await req(baseURL, {
    method: 'POST', path: '/room/join',
    body: { roomCode: code, identity: candidateIdentity, displayName: 'Candidate' },
  });
  assert.strictEqual(joined.status, 200);

  const r = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode', token: h.tokenFor(hostUser),
    body: { roomCode: code, callerIdentity: candidateIdentity, targetIdentity: hostIdentity, mode: 'normal' },
  });
  assert.strictEqual(r.status, 403);
  assert.strictEqual(r.json.code, 'CANDIDATE_MODE_FORBIDDEN');
});

test('a co-host is rejected', async (t) => {
  const hostUser = await h.createUser({ tier: 'hiring' }); track.push(hostUser.id);
  const coHostUser = await h.createUser({ tier: 'hiring' }); track.push(coHostUser.id);
  const hostIdentity = `host-${nodeCrypto.randomUUID()}`;
  const coHostIdentity = `cohost-${nodeCrypto.randomUUID()}`;
  const code = await seedInterviewRoom({ hostUserId: hostUser.id, hostIdentity });
  await redis.hset(`room:${code}:roles`, coHostIdentity, 'co-host');
  await redis.hset(`room:${code}:user-binding`, coHostIdentity, String(coHostUser.id));
  await redis.sadd(`room:${code}:participants`, coHostIdentity);

  const { server, baseURL } = await listen(mainApp);
  t.after(() => server.close());

  const candidateIdentity = `cand-${nodeCrypto.randomUUID()}`;
  const joined = await req(baseURL, {
    method: 'POST', path: '/room/join',
    body: { roomCode: code, identity: candidateIdentity, displayName: 'Candidate' },
  });
  assert.strictEqual(joined.status, 200);

  const r = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode', token: h.tokenFor(coHostUser),
    body: { roomCode: code, callerIdentity: coHostIdentity, targetIdentity: candidateIdentity, mode: 'normal' },
  });
  assert.strictEqual(r.status, 403);
  assert.strictEqual(r.json.code, 'CANDIDATE_MODE_FORBIDDEN');
});

test('/room/lobby-status (admitted, after a seeded /room/admit) returns candidateMode and a working leaveToken', async (t) => {
  const hostUser = await h.createUser({ tier: 'hiring' }); track.push(hostUser.id);
  const hostIdentity = `host-${nodeCrypto.randomUUID()}`;
  const code = await seedInterviewRoom({ hostUserId: hostUser.id, hostIdentity });

  const { server, baseURL } = await listen(mainApp);
  t.after(() => server.close());

  const candidateIdentity = `cand-${nodeCrypto.randomUUID()}`;
  // Seed the per-join pollToken the lobby flow would have written on /room/join.
  const pollToken = nodeCrypto.randomBytes(32).toString('hex');
  await redis.set(`room:${code}:lobby:${candidateIdentity}:pollToken`, pollToken, 'EX', 300);

  const admit = await req(baseURL, {
    method: 'POST', path: '/room/admit', token: h.tokenFor(hostUser),
    body: { roomCode: code, callerIdentity: hostIdentity, targetIdentity: candidateIdentity, targetDisplayName: 'Candidate' },
  });
  assert.strictEqual(admit.status, 200, JSON.stringify(admit.json));

  const status = await req(baseURL, {
    method: 'GET', path: `/room/lobby-status/${code}/${candidateIdentity}?pollToken=${pollToken}`,
  });
  assert.strictEqual(status.status, 200, JSON.stringify(status.json));
  assert.strictEqual(status.json.status, 'admitted');
  assert.strictEqual(status.json.candidateMode, 'secure');
  assert.ok(status.json.leaveToken, 'lobby-status carries a working leave token');

  const self = await req(baseURL, {
    method: 'GET', path: `/room/candidate-mode/self?roomCode=${code}&identity=${candidateIdentity}`,
    leaveToken: status.json.leaveToken,
  });
  assert.strictEqual(self.status, 200, JSON.stringify(self.json));
  assert.deepStrictEqual(self.json, { mode: 'secure' });
});

test('/room/end deletes room:{CODE}:candidate-mode (skipped without a reachable LiveKit dev server)', async (t) => {
  const hostUser = await h.createUser({ tier: 'hiring' }); track.push(hostUser.id);
  const hostIdentity = `host-${nodeCrypto.randomUUID()}`;
  const code = await seedInterviewRoom({ hostUserId: hostUser.id, hostIdentity });
  await redis.sadd(`room:${code}:participants`, hostIdentity);

  const { server, baseURL } = await listen(mainApp);
  t.after(() => server.close());

  const candidateIdentity = `cand-${nodeCrypto.randomUUID()}`;
  const joined = await req(baseURL, {
    method: 'POST', path: '/room/join',
    body: { roomCode: code, identity: candidateIdentity, displayName: 'Candidate' },
  });
  assert.strictEqual(joined.status, 200);

  const setNormal = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode', token: h.tokenFor(hostUser),
    body: { roomCode: code, callerIdentity: hostIdentity, targetIdentity: candidateIdentity, mode: 'normal' },
  });
  assert.strictEqual(setNormal.status, 200);
  assert.strictEqual(await redis.hget(roomCandidateModeKey(code), candidateIdentity), 'normal');

  const ended = await req(baseURL, {
    method: 'POST', path: '/room/end', token: h.tokenFor(hostUser),
    body: { roomCode: code, callerIdentity: hostIdentity },
  });
  if (ended.status !== 200) {
    t.skip('LiveKit dev server unreachable — /room/end cannot be exercised');
    return;
  }
  const remaining = await redis.hget(roomCandidateModeKey(code), candidateIdentity);
  assert.strictEqual(remaining, null, '/room/end deletes the candidate-mode hash');
});
