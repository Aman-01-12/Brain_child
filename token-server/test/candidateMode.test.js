// ============================================================================
// candidateMode — unit tests (node:test)
//
// The router is built with a fake store, a spy auditLog, stub validateModerator
// / getRoomData / getParticipantRole, a stub roomService recording calls, and
// onBackground collecting promises, mounted on a throwaway Express app.
// Follows joinGuards.test.js / roomReconcile.test.js's fakes-only style.
//
// Covered: AC1-AC6, AC8, AC9 from requirements.md — both idempotent-double-
// toggle directions, two concurrent identical setNormal requests producing
// exactly one changed:true, every 400/403/404/409/503 case, the exact audit
// metadata shape, and the screen-share-mute assertions. Plus table tests for
// the pure functions, and a real-Redis block for createCandidateModeStore.
// ============================================================================

const { test, after } = require('node:test');
const assert = require('node:assert');
const express = require('express');

const {
  CANDIDATE_MODES,
  SURFACE_KINDS,
  roomCandidateModeKey,
  normalizeCandidateMode,
  isSurfaceAllowed,
  validateSetModeBody,
  validateModeQuery,
  validateCandidateParams,
  validateShareAttachBody,
  createCandidateModeStore,
  createCandidateModeRouter,
} = require('../candidateMode');

const silentLogger = { log() {}, warn() {}, error() {} };

// ---------------------------------------------------------------------------
// Pure function table tests
// ---------------------------------------------------------------------------

test('normalizeCandidateMode: only the literal string "normal" maps to normal', () => {
  const cases = [
    ['normal', 'normal'],
    ['secure', 'secure'],
    [undefined, 'secure'],
    [null, 'secure'],
    ['', 'secure'],
    ['NORMAL', 'secure'],
    ['open', 'secure'],
    [1, 'secure'],
    [{}, 'secure'],
  ];
  for (const [input, expected] of cases) {
    assert.strictEqual(normalizeCandidateMode(input), expected, `normalizeCandidateMode(${JSON.stringify(input)})`);
  }
});

test('isSurfaceAllowed: secure allows only tool; normal allows everything', () => {
  assert.strictEqual(isSurfaceAllowed('secure', 'tool'), true);
  assert.strictEqual(isSurfaceAllowed('secure', 'window'), false);
  assert.strictEqual(isSurfaceAllowed('secure', 'screen'), false);
  for (const kind of SURFACE_KINDS) {
    assert.strictEqual(isSurfaceAllowed('normal', kind), true);
  }
});

test('roomCandidateModeKey builds the documented Redis key', () => {
  assert.strictEqual(roomCandidateModeKey('ABC123'), 'room:ABC123:candidate-mode');
});

test('validateSetModeBody: valid body round-trips', () => {
  const r = validateSetModeBody({
    roomCode: 'ab-12', callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal',
  });
  assert.strictEqual(r.ok, true);
  assert.deepStrictEqual(r.value, { roomCode: 'AB12', callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal' });
});

test('validateSetModeBody: each bad field is named', () => {
  assert.deepStrictEqual(validateSetModeBody({}).fields, {
    roomCode: 'roomCode is required.',
    callerIdentity: 'callerIdentity is required.',
    targetIdentity: 'targetIdentity is required.',
    mode: "mode must be 'secure' or 'normal'.",
  });
  const r = validateSetModeBody({ roomCode: 'ABC', callerIdentity: 'same', targetIdentity: 'same', mode: 'secure' });
  assert.strictEqual(r.ok, false);
  assert.strictEqual(r.fields.targetIdentity, 'targetIdentity must differ from callerIdentity.');
  const control = validateSetModeBody({ roomCode: 'ABC', callerIdentity: 'a\u0000b', targetIdentity: 'c', mode: 'secure' });
  assert.strictEqual(control.ok, false);
  assert.ok(control.fields.callerIdentity);
  const bogusMode = validateSetModeBody({ roomCode: 'ABC', callerIdentity: 'a', targetIdentity: 'b', mode: 'open' });
  assert.strictEqual(bogusMode.ok, false);
  assert.ok(bogusMode.fields.mode);
});

test('validateModeQuery / validateCandidateParams: required fields', () => {
  assert.strictEqual(validateModeQuery({ roomCode: 'abc', callerIdentity: 'x' }).ok, true);
  assert.strictEqual(validateModeQuery({}).ok, false);
  assert.strictEqual(validateCandidateParams({ roomCode: 'abc', identity: 'x' }).ok, true);
  assert.strictEqual(validateCandidateParams({ roomCode: 'abc' }).ok, false);
});

test('validateShareAttachBody: surfaceKind must be exactly tool|window|screen', () => {
  for (const kind of SURFACE_KINDS) {
    assert.strictEqual(validateShareAttachBody({ roomCode: 'abc', identity: 'x', surfaceKind: kind }).ok, true);
  }
  const bad = validateShareAttachBody({ roomCode: 'abc', identity: 'x', surfaceKind: 'display' });
  assert.strictEqual(bad.ok, false);
  assert.ok(bad.fields.surfaceKind);
});

test('CANDIDATE_MODES and SURFACE_KINDS are the documented frozen lists', () => {
  assert.deepStrictEqual(CANDIDATE_MODES, ['secure', 'normal']);
  assert.deepStrictEqual(SURFACE_KINDS, ['tool', 'window', 'screen']);
  assert.ok(Object.isFrozen(CANDIDATE_MODES));
  assert.ok(Object.isFrozen(SURFACE_KINDS));
});

// ---------------------------------------------------------------------------
// Router harness — fakes only
// ---------------------------------------------------------------------------

function makeFakeStore() {
  const modes = new Map(); // `${code}:${identity}` -> 'normal'
  const k = (code, identity) => `${code}:${identity}`;
  return {
    modes,
    async get(code, identity) {
      return modes.get(k(code, identity)) === 'normal' ? 'normal' : 'secure';
    },
    async list(code) {
      const out = {};
      for (const [key, value] of modes.entries()) {
        if (key.startsWith(`${code}:`) && value === 'normal') out[key.slice(code.length + 1)] = 'normal';
      }
      return out;
    },
    async setNormal(code, identity) {
      const key = k(code, identity);
      if (modes.get(key) === 'normal') return false;
      modes.set(key, 'normal');
      return true;
    },
    async setSecure(code, identity) {
      const key = k(code, identity);
      if (modes.get(key) !== 'normal') return false;
      modes.delete(key);
      return true;
    },
  };
}

// A store whose setNormal mimics HSETNX's atomicity under two concurrent
// callers racing for the same key: exactly one sees `false` on entry.
function makeRacyStore() {
  const modes = new Map();
  let pendingWinner = null;
  return {
    async get(code, identity) { return modes.get(`${code}:${identity}`) === 'normal' ? 'normal' : 'secure'; },
    async list() { return {}; },
    async setNormal(code, identity) {
      const key = `${code}:${identity}`;
      // Simulate the race: both callers observe the pre-write state, then
      // only the first to "arrive" (resolved order here) writes.
      if (modes.get(key) === 'normal') return false;
      if (pendingWinner === null) {
        pendingWinner = key;
        await new Promise((r) => setTimeout(r, 5));
        modes.set(key, 'normal');
        return true;
      }
      return false;
    },
    async setSecure(code, identity) {
      const key = `${code}:${identity}`;
      if (modes.get(key) !== 'normal') return false;
      modes.delete(key);
      return true;
    },
  };
}

function makeAuditSpy() {
  const calls = [];
  return { calls, auditLog: (userId, eventType, ip, metadata) => calls.push({ userId, eventType, ip, metadata }) };
}

function makeOnBackground() {
  const promises = [];
  return { promises, onBackground: (p) => promises.push(p) };
}

function makeRoomService() {
  const mutedTracks = [];
  const getParticipantCalls = [];
  return {
    mutedTracks,
    getParticipantCalls,
    participantTracks: [],
    shouldThrowGetParticipant: false,
    async getParticipant(roomName, identity) {
      getParticipantCalls.push({ roomName, identity });
      if (this.shouldThrowGetParticipant) throw new Error('LiveKit unreachable');
      return { tracks: this.participantTracks };
    },
    async mutePublishedTrack(roomName, identity, sid, muted) {
      mutedTracks.push({ roomName, identity, sid, muted });
    },
  };
}

const TrackSource = Object.freeze({ MICROPHONE: 'MICROPHONE', CAMERA: 'CAMERA', SCREEN_SHARE: 'SCREEN_SHARE', SCREEN_SHARE_AUDIO: 'SCREEN_SHARE_AUDIO' });

function noopRateLimit() {
  return (_req, _res, next) => next();
}

function makeApp({
  store = makeFakeStore(),
  auditLogSpy = makeAuditSpy(),
  background = makeOnBackground(),
  roomService = makeRoomService(),
  rooms = new Map(),          // code -> roomData
  participants = new Map(),   // code -> Set(identity)
  roles = new Map(),          // `${code}:${identity}` -> role
  moderatorResult = null,     // override for validateModerator; else derived from roles
  userId = 1,
} = {}) {
  const app = express();
  app.use(express.json());
  app.use((req, _res, next) => { req.user = { userId }; next(); });

  const getRoomData = async (code) => rooms.get(code) || null;
  const getParticipantRole = async (code, identity) => roles.get(`${code}:${identity}`) || 'participant';
  const isModeratorRole = (role) => ['host', 'co-host', 'interviewer'].includes(role);
  const roomParticipantsKey = (code) => `room:${code}:participants`;
  const roomUserBindingKey = (code) => `room:${code}:user-binding`;
  const roomLeaveTokenKey = (code, identity) => `room:${code}:leavetoken:${identity}`;
  const constantTimeEqual = (a, b) => a === b;

  const fakeRedis = {
    bindings: new Map(),     // `${code}:${identity}` -> userId
    leaveTokens: new Map(),  // `${code}:${identity}` -> token
    async sismember(key, identity) {
      const code = key.split(':')[1];
      return (participants.get(code) || new Set()).has(identity) ? 1 : 0;
    },
    async hget(key, identity) {
      if (key.includes(':user-binding')) {
        const code = key.split(':')[1];
        return this.bindings.get(`${code}:${identity}`) || null;
      }
      return null;
    },
    async get(key) {
      // room:{code}:leavetoken:{identity}
      const parts = key.split(':');
      const code = parts[1];
      const identity = parts.slice(3).join(':');
      return this.leaveTokens.get(`${code}:${identity}`) || null;
    },
  };

  const validateModerator = moderatorResult
    ? (async () => moderatorResult)
    : (async (code, callerIdentity) => {
        const role = roles.get(`${code}:${callerIdentity}`) || 'participant';
        return isModeratorRole(role)
          ? { valid: true, role, error: null }
          : { valid: false, role, error: 'Insufficient permissions. Moderator role required.' };
      });

  const router = createCandidateModeRouter({
    store,
    redis: fakeRedis,
    auditLog: auditLogSpy.auditLog,
    requireAuth: (_req, _res, next) => next(),
    validateModerator,
    getRoomData,
    getParticipantRole,
    isModeratorRole,
    roomParticipantsKey,
    roomLeaveTokenKey,
    roomUserBindingKey,
    constantTimeEqual,
    roomService,
    TrackSource,
    rateLimitRoomAction: noopRateLimit,
    logger: silentLogger,
    newRequestId: () => 'req-test-id',
    onBackground: background.onBackground,
  });
  app.use('/room/candidate-mode', router);
  return { app, fakeRedis, rooms, participants, roles };
}

async function listen(app) {
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  return { server, baseURL: `http://127.0.0.1:${server.address().port}` };
}

async function req(baseURL, { method = 'GET', path, leaveToken, body } = {}) {
  const headers = {};
  if (leaveToken) headers['Leave-Token'] = leaveToken;
  const opts = { method, headers };
  if (body !== undefined) {
    headers['Content-Type'] = 'application/json';
    opts.body = JSON.stringify(body);
  }
  const res = await fetch(`${baseURL}${path}`, opts);
  let json = null;
  try { json = await res.json(); } catch { /* empty body */ }
  return { status: res.status, json };
}

function seedInterviewRoom({ rooms, participants, roles }, code, { hostIdentity = 'host-1', meetingId = null } = {}) {
  rooms.set(code, { roomType: 'interview', roomName: `inter-${code}`, meetingId });
  participants.set(code, new Set([hostIdentity]));
  roles.set(`${code}:${hostIdentity}`, 'interviewer');
}

// ---------------------------------------------------------------------------
// AC1-AC3: lock / unlock / relock via the share-attach gate
// ---------------------------------------------------------------------------

test('AC1-AC3: share-attach gate follows the stored mode through a full cycle', async (t) => {
  const store = makeFakeStore();
  const { app, participants, fakeRedis, rooms } = makeApp({ store });
  const code = 'ROOM01';
  seedInterviewRoom({ rooms, participants, roles: new Map() }, code);
  participants.get(code).add('cand-1');
  fakeRedis.leaveTokens.set(`${code}:cand-1`, 'tok-1');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const tool = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode/share-attach', leaveToken: 'tok-1',
    body: { roomCode: code, identity: 'cand-1', surfaceKind: 'tool' },
  });
  assert.strictEqual(tool.status, 200);
  assert.deepStrictEqual(tool.json, { allowed: true, mode: 'secure' });

  const screenLocked = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode/share-attach', leaveToken: 'tok-1',
    body: { roomCode: code, identity: 'cand-1', surfaceKind: 'screen' },
  });
  assert.strictEqual(screenLocked.status, 403);
  assert.strictEqual(screenLocked.json.code, 'CANDIDATE_SHARE_LOCKED');
  assert.strictEqual(screenLocked.json.mode, 'secure');

  const windowLocked = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode/share-attach', leaveToken: 'tok-1',
    body: { roomCode: code, identity: 'cand-1', surfaceKind: 'window' },
  });
  assert.strictEqual(windowLocked.status, 403);

  await store.setNormal(code, 'cand-1');

  const screenUnlocked = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode/share-attach', leaveToken: 'tok-1',
    body: { roomCode: code, identity: 'cand-1', surfaceKind: 'screen' },
  });
  assert.strictEqual(screenUnlocked.status, 200);
  assert.deepStrictEqual(screenUnlocked.json, { allowed: true, mode: 'normal' });

  const self1 = await req(baseURL, {
    method: 'GET', path: `/room/candidate-mode/self?roomCode=${code}&identity=cand-1`, leaveToken: 'tok-1',
  });
  assert.deepStrictEqual(self1.json, { mode: 'normal' });

  await store.setSecure(code, 'cand-1');

  const screenRelocked = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode/share-attach', leaveToken: 'tok-1',
    body: { roomCode: code, identity: 'cand-1', surfaceKind: 'screen' },
  });
  assert.strictEqual(screenRelocked.status, 403);
  assert.strictEqual(screenRelocked.json.code, 'CANDIDATE_SHARE_LOCKED');

  const self2 = await req(baseURL, {
    method: 'GET', path: `/room/candidate-mode/self?roomCode=${code}&identity=cand-1`, leaveToken: 'tok-1',
  });
  assert.deepStrictEqual(self2.json, { mode: 'secure' });
});

// ---------------------------------------------------------------------------
// AC4: idempotent double toggle, including a true concurrent race
// ---------------------------------------------------------------------------

test('AC4: two identical POSTs are changed:true then changed:false, one audit row', async (t) => {
  const audit = makeAuditSpy();
  const { app, rooms, participants, roles } = makeApp({ auditLogSpy: audit });
  const code = 'ROOM02';
  seedInterviewRoom({ rooms, participants, roles }, code);
  participants.get(code).add('cand-1');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const body = { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal' };
  const first = await req(baseURL, { method: 'POST', path: '/room/candidate-mode', body });
  assert.strictEqual(first.status, 200);
  assert.deepStrictEqual(first.json, { roomCode: code, targetIdentity: 'cand-1', mode: 'normal', changed: true });

  const second = await req(baseURL, { method: 'POST', path: '/room/candidate-mode', body });
  assert.strictEqual(second.status, 200);
  assert.strictEqual(second.json.changed, false);

  const audits = audit.calls.filter((c) => c.eventType === 'candidate_mode_changed');
  assert.strictEqual(audits.length, 1, 'exactly one audit row for the real transition');

  // Same holds in the secure direction.
  const back = { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'secure' };
  const toSecure1 = await req(baseURL, { method: 'POST', path: '/room/candidate-mode', body: back });
  assert.strictEqual(toSecure1.json.changed, true);
  const toSecure2 = await req(baseURL, { method: 'POST', path: '/room/candidate-mode', body: back });
  assert.strictEqual(toSecure2.json.changed, false);
  assert.strictEqual(audit.calls.filter((c) => c.eventType === 'candidate_mode_changed').length, 2);
});

test('AC4: two concurrent identical POSTs produce exactly one changed:true and one audit row', async (t) => {
  const audit = makeAuditSpy();
  const { app, rooms, participants, roles } = makeApp({ store: makeRacyStore(), auditLogSpy: audit });
  const code = 'ROOM03';
  seedInterviewRoom({ rooms, participants, roles }, code);
  participants.get(code).add('cand-1');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const body = { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal' };
  const [a, b] = await Promise.all([
    req(baseURL, { method: 'POST', path: '/room/candidate-mode', body }),
    req(baseURL, { method: 'POST', path: '/room/candidate-mode', body }),
  ]);
  const changedTrueCount = [a, b].filter((r) => r.json.changed === true).length;
  assert.strictEqual(changedTrueCount, 1, 'exactly one request sees changed:true');
  assert.strictEqual(audit.calls.filter((c) => c.eventType === 'candidate_mode_changed').length, 1);
});

// ---------------------------------------------------------------------------
// AC5: only the interviewer can toggle
// ---------------------------------------------------------------------------

test('AC5: non-interviewer callers, bad bindings, and bad targets are all rejected', async (t) => {
  const { app, rooms, participants, roles } = makeApp({});
  const callCode = 'ROOM04';
  seedInterviewRoom({ rooms, participants, roles }, callCode);
  participants.get(callCode).add('cand-1');
  participants.get(callCode).add('co-host-1');
  participants.get(callCode).add('mod-1');
  roles.set(`${callCode}:co-host-1`, 'co-host');
  roles.set(`${callCode}:mod-1`, 'host');

  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const post = (body) => req(baseURL, { method: 'POST', path: '/room/candidate-mode', body });

  // From the candidate itself.
  const fromCandidate = await post({ roomCode: callCode, callerIdentity: 'cand-1', targetIdentity: 'mod-1', mode: 'normal' });
  assert.strictEqual(fromCandidate.status, 403);
  assert.strictEqual(fromCandidate.json.code, 'CANDIDATE_MODE_FORBIDDEN');

  // From a co-host.
  const fromCoHost = await post({ roomCode: callCode, callerIdentity: 'co-host-1', targetIdentity: 'cand-1', mode: 'normal' });
  assert.strictEqual(fromCoHost.status, 403);
  assert.strictEqual(fromCoHost.json.code, 'CANDIDATE_MODE_FORBIDDEN');

  // Target is a moderator.
  const targetModerator = await post({ roomCode: callCode, callerIdentity: 'host-1', targetIdentity: 'mod-1', mode: 'normal' });
  assert.strictEqual(targetModerator.status, 409);
  assert.strictEqual(targetModerator.json.code, 'TARGET_NOT_CANDIDATE');

  // Target not in the room.
  const notInRoom = await post({ roomCode: callCode, callerIdentity: 'host-1', targetIdentity: 'ghost-1', mode: 'normal' });
  assert.strictEqual(notInRoom.status, 404);
  assert.strictEqual(notInRoom.json.code, 'CANDIDATE_NOT_IN_ROOM');

  // Not an interview room.
  rooms.set('CALLRM', { roomType: 'call', roomName: 'inter-CALLRM' });
  participants.set('CALLRM', new Set(['host-1', 'cand-1']));
  roles.set('CALLRM:host-1', 'host');
  const callRoom = await post({ roomCode: 'CALLRM', callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal' });
  assert.strictEqual(callRoom.status, 409);
  assert.strictEqual(callRoom.json.code, 'NOT_AN_INTERVIEW_ROOM');
});

test('AC5: a callerIdentity bound to a different user is forbidden', async (t) => {
  const { app, rooms, participants, roles } = makeApp({
    moderatorResult: { valid: false, role: null, error: 'Identity mismatch: caller does not match authenticated user.' },
  });
  const code = 'ROOM05';
  seedInterviewRoom({ rooms, participants, roles }, code);
  participants.get(code).add('cand-1');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const r = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode',
    body: { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal' },
  });
  assert.strictEqual(r.status, 403);
  assert.strictEqual(r.json.code, 'CANDIDATE_MODE_FORBIDDEN');
});

test('AC5: no access token means requireAuth itself rejects with 401', async (t) => {
  // Build the router behind a requireAuth that actually enforces, to prove the
  // mount point composes correctly with a real 401 upstream.
  const app = express();
  app.use(express.json());
  const router = createCandidateModeRouter({
    store: makeFakeStore(),
    redis: { sismember: async () => 0, hget: async () => null, get: async () => null },
    auditLog: () => {},
    requireAuth: (_req, res) => res.status(401).json({ error: 'Unauthorized' }),
    validateModerator: async () => ({ valid: false, role: null, error: 'n/a' }),
    getRoomData: async () => null,
    getParticipantRole: async () => 'participant',
    isModeratorRole: (role) => ['host', 'co-host', 'interviewer'].includes(role),
    roomParticipantsKey: (c) => `room:${c}:participants`,
    roomLeaveTokenKey: (c, i) => `room:${c}:leavetoken:${i}`,
    roomUserBindingKey: (c) => `room:${c}:user-binding`,
    constantTimeEqual: (a, b) => a === b,
    roomService: makeRoomService(),
    TrackSource,
    rateLimitRoomAction: noopRateLimit,
    logger: silentLogger,
  });
  app.use('/room/candidate-mode', router);
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const r = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode',
    body: { roomCode: 'X', callerIdentity: 'a', targetIdentity: 'b', mode: 'normal' },
  });
  assert.strictEqual(r.status, 401);
});

// ---------------------------------------------------------------------------
// AC6: validation and 503 fail-closed handling
// ---------------------------------------------------------------------------

test('AC6: invalid set-mode body is 400 with named fields', async (t) => {
  const { app } = makeApp({});
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const r = await req(baseURL, { method: 'POST', path: '/room/candidate-mode', body: {} });
  assert.strictEqual(r.status, 400);
  assert.strictEqual(r.json.code, 'CANDIDATE_MODE_INVALID_REQUEST');
  assert.ok(r.json.fields.roomCode);
  assert.ok(r.json.fields.callerIdentity);
  assert.ok(r.json.fields.targetIdentity);
  assert.ok(r.json.fields.mode);
  assert.strictEqual(r.json.requestId, 'req-test-id');
});

test('AC6: an out-of-enum surfaceKind is 400', async (t) => {
  const { app, rooms, participants } = makeApp({});
  seedInterviewRoom({ rooms, participants, roles: new Map() }, 'ROOM06');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const r = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode/share-attach', leaveToken: 'whatever',
    body: { roomCode: 'ROOM06', identity: 'cand-1', surfaceKind: 'display' },
  });
  assert.strictEqual(r.status, 400);
});

test('AC6: missing or wrong Leave-Token on candidate endpoints is 403 CANDIDATE_MODE_UNAUTHORIZED', async (t) => {
  const { app, rooms, participants, fakeRedis } = makeApp({});
  const code = 'ROOM07';
  seedInterviewRoom({ rooms, participants, roles: new Map() }, code);
  fakeRedis.leaveTokens.set(`${code}:cand-1`, 'correct-token');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const missing = await req(baseURL, {
    method: 'GET', path: `/room/candidate-mode/self?roomCode=${code}&identity=cand-1`,
  });
  assert.strictEqual(missing.status, 403);
  assert.strictEqual(missing.json.code, 'CANDIDATE_MODE_UNAUTHORIZED');

  const wrong = await req(baseURL, {
    method: 'GET', path: `/room/candidate-mode/self?roomCode=${code}&identity=cand-1`, leaveToken: 'wrong',
  });
  assert.strictEqual(wrong.status, 403);
  assert.strictEqual(wrong.json.code, 'CANDIDATE_MODE_UNAUTHORIZED');
});

test('AC6: a Redis failure on share-attach is 503 and counts as not allowed', async (t) => {
  const { app, rooms, participants, fakeRedis } = makeApp({});
  const code = 'ROOM08';
  seedInterviewRoom({ rooms, participants, roles: new Map() }, code);
  fakeRedis.leaveTokens.set(`${code}:cand-1`, 'tok');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const originalGet = fakeRedis.get.bind(fakeRedis);
  fakeRedis.get = async (key) => {
    if (key.includes('leavetoken')) return originalGet(key);
    throw new Error('redis down');
  };

  // Force the room lookup itself to fail after the leave-token check passes:
  // simplest way is to make getRoomData throw via a room whose roomType getter throws.
  rooms.set(code, {
    get roomType() { throw new Error('redis down'); },
    roomName: `inter-${code}`,
  });

  const r = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode/share-attach', leaveToken: 'tok',
    body: { roomCode: code, identity: 'cand-1', surfaceKind: 'tool' },
  });
  assert.strictEqual(r.status, 503);
  assert.strictEqual(r.json.code, 'CANDIDATE_MODE_UNAVAILABLE');
});

// ---------------------------------------------------------------------------
// AC8: audit metadata shape
// ---------------------------------------------------------------------------

test('AC8: a real transition audits exactly the documented metadata keys', async (t) => {
  const audit = makeAuditSpy();
  const { app, rooms, participants, roles, fakeRedis } = makeApp({ auditLogSpy: audit, userId: 42 });
  const code = 'ROOM09';
  seedInterviewRoom({ rooms, participants, roles }, code, { meetingId: 'meeting-9' });
  participants.get(code).add('cand-1');
  fakeRedis.bindings.set(`${code}:cand-1`, '77');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  const r = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode',
    body: { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal' },
  });
  assert.strictEqual(r.status, 200);
  assert.strictEqual(audit.calls.length, 1);
  const call = audit.calls[0];
  assert.strictEqual(call.userId, 42);
  assert.strictEqual(call.eventType, 'candidate_mode_changed');
  assert.deepStrictEqual(Object.keys(call.metadata).sort(), [
    'callerIdentity', 'callerRole', 'fromMode', 'meetingId', 'requestId',
    'roomCode', 'targetIdentity', 'targetUserId', 'toMode',
  ].sort());
  assert.strictEqual(call.metadata.roomCode, code);
  assert.strictEqual(call.metadata.meetingId, 'meeting-9');
  assert.strictEqual(call.metadata.targetIdentity, 'cand-1');
  assert.strictEqual(call.metadata.targetUserId, '77');
  assert.strictEqual(call.metadata.fromMode, 'secure');
  assert.strictEqual(call.metadata.toMode, 'normal');
  assert.strictEqual(call.metadata.callerIdentity, 'host-1');
  assert.strictEqual(call.metadata.callerRole, 'interviewer');
  assert.strictEqual(call.metadata.requestId, 'req-test-id');

  // A no-op writes nothing further.
  await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode',
    body: { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal' },
  });
  assert.strictEqual(audit.calls.length, 1, 'the repeat writes no audit row');
});

// ---------------------------------------------------------------------------
// AC9: relocking mutes screen shares
// ---------------------------------------------------------------------------

test('AC9: normal->secure mutes exactly the SCREEN_SHARE[_AUDIO] tracks of the target', async (t) => {
  const roomService = makeRoomService();
  roomService.participantTracks = [
    { sid: 'TR_mic', source: TrackSource.MICROPHONE },
    { sid: 'TR_cam', source: TrackSource.CAMERA },
    { sid: 'TR_screen', source: TrackSource.SCREEN_SHARE },
    { sid: 'TR_screen_audio', source: TrackSource.SCREEN_SHARE_AUDIO },
  ];
  const background = makeOnBackground();
  const { app, rooms, participants, roles, } = makeApp({ roomService, background });
  const code = 'ROOM10';
  seedInterviewRoom({ rooms, participants, roles }, code);
  participants.get(code).add('cand-1');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode',
    body: { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal' },
  });
  assert.strictEqual(roomService.mutedTracks.length, 0, 'secure->normal makes no LiveKit call');

  await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode',
    body: { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'secure' },
  });
  await Promise.allSettled(background.promises);

  assert.strictEqual(roomService.mutedTracks.length, 2);
  const sids = roomService.mutedTracks.map((t2) => t2.sid).sort();
  assert.deepStrictEqual(sids, ['TR_screen', 'TR_screen_audio']);
  for (const m of roomService.mutedTracks) assert.strictEqual(m.muted, true);

  // A no-op (already secure) makes no further LiveKit call.
  roomService.mutedTracks.length = 0;
  await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode',
    body: { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'secure' },
  });
  await Promise.allSettled(background.promises);
  assert.strictEqual(roomService.mutedTracks.length, 0);
});

test('AC9: a throwing roomService does not change the 200 response', async (t) => {
  const roomService = makeRoomService();
  roomService.shouldThrowGetParticipant = true;
  const background = makeOnBackground();
  const { app, rooms, participants, roles } = makeApp({ roomService, background });
  const code = 'ROOM11';
  seedInterviewRoom({ rooms, participants, roles }, code);
  participants.get(code).add('cand-1');
  const { server, baseURL } = await listen(app);
  t.after(() => server.close());

  await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode',
    body: { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'normal' },
  });
  const r = await req(baseURL, {
    method: 'POST', path: '/room/candidate-mode',
    body: { roomCode: code, callerIdentity: 'host-1', targetIdentity: 'cand-1', mode: 'secure' },
  });
  assert.strictEqual(r.status, 200);
  assert.strictEqual(r.json.changed, true);
  await Promise.allSettled(background.promises.map((p) => p.catch(() => {})));
});

// ---------------------------------------------------------------------------
// Real-Redis block for createCandidateModeStore
// ---------------------------------------------------------------------------

test('createCandidateModeStore against real local Redis', async (t) => {
  const redis = require('../redis');
  const code = `TESTSTORE${Date.now()}`;
  const identity = 'cand-real-1';
  const store = createCandidateModeStore(redis, 60);

  t.after(async () => {
    await redis.del(roomCandidateModeKey(code));
    redis.disconnect();
  });

  assert.strictEqual(await store.get(code, identity), 'secure', 'absent reads as secure');
  assert.strictEqual(await store.get(code, 'garbage-identity'), 'secure');

  assert.strictEqual(await store.setNormal(code, identity), true, 'first setNormal transitions');
  assert.strictEqual(await store.setNormal(code, identity), false, 'repeat is a no-op');
  assert.strictEqual(await store.get(code, identity), 'normal');

  assert.strictEqual(await store.setSecure(code, identity), true, 'first setSecure transitions');
  assert.strictEqual(await store.setSecure(code, identity), false, 'repeat is a no-op');
  assert.strictEqual(await store.get(code, identity), 'secure');
});
