// ============================================================================
// candidateMode.js — interviewer-controlled candidate mode toggle
//
// Holds each interview candidate's mode (secure/normal) in a Redis hash,
// room:{CODE}:candidate-mode; a missing entry means secure. Exposes four
// endpoints: an interviewer-only set, an interviewer snapshot read, a
// candidate self-read, and a candidate share-attach gate — now the single
// place that decides whether a candidate may start a window/screen share.
//
// Dependency-injected (the presence.js / joinGuards.js house pattern): a
// store object wraps every Redis command, the validators are pure, and the
// router takes every dependency through one options object, so it is
// unit-testable with fakes and deletable in one step.
// ============================================================================

const express = require('express');

const CANDIDATE_MODES = Object.freeze(['secure', 'normal']);
const SURFACE_KINDS = Object.freeze(['tool', 'window', 'screen']);

const MAX_IDENTITY_LENGTH = 128;
const MAX_ROOM_CODE_LENGTH = 16;
const CONTROL_CHARS_RE = /[\u0000-\u001F\u007F]/;

function roomCandidateModeKey(code) {
  return `room:${code}:candidate-mode`;
}

/// 'normal' iff value === 'normal', else 'secure'. Absent, expired or any
// unknown value must never unlock a candidate — this is the fail-safe default.
function normalizeCandidateMode(value) {
  return value === 'normal' ? 'normal' : 'secure';
}

// The SFU cannot tell a tool share from a screen share, so this gate decides
// what secure mode allows.
function isSurfaceAllowed(mode, surfaceKind) {
  return mode === 'normal' || surfaceKind === 'tool';
}

function normalizeRoomCode(value) {
  if (typeof value !== 'string') return null;
  const normalized = value.toUpperCase().replace(/[^A-Z0-9]/g, '');
  return (normalized.length >= 1 && normalized.length <= MAX_ROOM_CODE_LENGTH) ? normalized : null;
}

function isValidIdentity(value) {
  return typeof value === 'string' &&
    value.length >= 1 &&
    value.length <= MAX_IDENTITY_LENGTH &&
    !CONTROL_CHARS_RE.test(value);
}

/// Validate the body of POST /room/candidate-mode.
/// Returns { ok: true, value: { roomCode, callerIdentity, targetIdentity, mode } }
/// or { ok: false, fields }.
function validateSetModeBody(body) {
  const fields = {};
  const src = (body && typeof body === 'object') ? body : {};

  const roomCode = normalizeRoomCode(src.roomCode);
  if (roomCode === null) fields.roomCode = 'roomCode is required.';

  if (!isValidIdentity(src.callerIdentity)) fields.callerIdentity = 'callerIdentity is required.';
  if (!isValidIdentity(src.targetIdentity)) fields.targetIdentity = 'targetIdentity is required.';
  if (fields.callerIdentity === undefined && fields.targetIdentity === undefined &&
      src.callerIdentity === src.targetIdentity) {
    fields.targetIdentity = 'targetIdentity must differ from callerIdentity.';
  }

  if (!CANDIDATE_MODES.includes(src.mode)) fields.mode = "mode must be 'secure' or 'normal'.";

  if (Object.keys(fields).length > 0) return { ok: false, fields };

  return {
    ok: true,
    value: {
      roomCode,
      callerIdentity: src.callerIdentity,
      targetIdentity: src.targetIdentity,
      mode: src.mode,
    },
  };
}

/// Validate the query of GET /room/candidate-mode (moderator snapshot).
function validateModeQuery(query) {
  const fields = {};
  const src = (query && typeof query === 'object') ? query : {};

  const roomCode = normalizeRoomCode(src.roomCode);
  if (roomCode === null) fields.roomCode = 'roomCode is required.';
  if (!isValidIdentity(src.callerIdentity)) fields.callerIdentity = 'callerIdentity is required.';

  if (Object.keys(fields).length > 0) return { ok: false, fields };
  return { ok: true, value: { roomCode, callerIdentity: src.callerIdentity } };
}

/// Validate { roomCode, identity } for the candidate self-read and the
/// share-attach gate.
function validateCandidateParams(src) {
  const fields = {};
  const source = (src && typeof src === 'object') ? src : {};

  const roomCode = normalizeRoomCode(source.roomCode);
  if (roomCode === null) fields.roomCode = 'roomCode is required.';
  if (!isValidIdentity(source.identity)) fields.identity = 'identity is required.';

  if (Object.keys(fields).length > 0) return { ok: false, fields };
  return { ok: true, value: { roomCode, identity: source.identity } };
}

/// Validate the body of POST /room/candidate-mode/share-attach.
function validateShareAttachBody(body) {
  const base = validateCandidateParams(body);
  const fields = base.ok ? {} : { ...base.fields };
  const src = (body && typeof body === 'object') ? body : {};

  if (!SURFACE_KINDS.includes(src.surfaceKind)) {
    fields.surfaceKind = "surfaceKind must be 'tool', 'window' or 'screen'.";
  }

  if (Object.keys(fields).length > 0) return { ok: false, fields };
  return { ok: true, value: { roomCode: base.value.roomCode, identity: base.value.identity, surfaceKind: src.surfaceKind } };
}

/// Redis-backed store. Isolates every command so the router can be unit-tested
/// with a fake and the store tested against real Redis.
function createCandidateModeStore(redis, ttlSeconds) {
  return {
    // Absent means secure: a missing, expired or unknown entry must never
    // unlock a candidate.
    async get(code, identity) {
      const value = await redis.hget(roomCandidateModeKey(code), identity);
      return normalizeCandidateMode(value);
    },

    async list(code) {
      const all = await redis.hgetall(roomCandidateModeKey(code));
      const modes = {};
      for (const [identity, value] of Object.entries(all || {})) {
        if (value === 'normal') modes[identity] = 'normal';
      }
      return modes;
    },

    // HSETNX/HDEL report whether a transition happened: repeats are no-ops
    // and each change is audited once.
    async setNormal(code, identity) {
      const key = roomCandidateModeKey(code);
      const results = await redis.multi()
        .hsetnx(key, identity, 'normal')
        .expire(key, ttlSeconds)
        .exec();
      const [err, setResult] = (results && results[0]) || [null, 0];
      if (err) throw err;
      return setResult === 1;
    },

    async setSecure(code, identity) {
      const removed = await redis.hdel(roomCandidateModeKey(code), identity);
      return removed === 1;
    },
  };
}

/// Convenience read used by index.js and scheduling.js on the connect paths.
async function readCandidateMode(redis, code, identity) {
  const value = await redis.hget(roomCandidateModeKey(code), identity);
  return normalizeCandidateMode(value);
}

/// Background, best-effort backstop for a real normal -> secure transition:
/// mute any screen-share track the candidate is still publishing in LiveKit.
/// Never affects the HTTP response — the client's own swap already unpublishes
/// everything; this is defence in depth against a client that did not follow.
function createStopCandidateScreenShares({ roomService, TrackSource, logger = console }) {
  return async function stopCandidateScreenShares(roomName, identity) {
    let participant;
    try {
      participant = await roomService.getParticipant(roomName, identity);
    } catch (err) {
      logger.warn(`[candidate-mode] getParticipant failed for screen-share mute: room=${roomName} identity=${identity}: ${err.message}`);
      return;
    }
    const tracks = (participant && participant.tracks) || [];
    for (const track of tracks) {
      if (track.source === TrackSource.SCREEN_SHARE || track.source === TrackSource.SCREEN_SHARE_AUDIO) {
        try {
          await roomService.mutePublishedTrack(roomName, identity, track.sid, true);
        } catch (err) {
          logger.warn(`[candidate-mode] screen-share mute failed: room=${roomName} identity=${identity} sid=${track.sid}: ${err.message}`);
        }
      }
    }
  };
}

function createCandidateModeRouter({
  store,
  redis,
  auditLog,
  requireAuth,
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
  rateLimitRoomAction,
  logger = console,
  newRequestId = () => require('crypto').randomUUID(),
  onBackground = () => {},
}) {
  const router = express.Router();
  const stopCandidateScreenShares = createStopCandidateScreenShares({ roomService, TrackSource, logger });

  function sendError(res, status, code, error, extra) {
    return res.status(status).json({ error, code, ...(extra || {}) });
  }

  /// Shared leave-token check for the candidate endpoints. `source` picks
  /// whether (roomCode, identity) come from the query or the body.
  function requireLeaveToken(source) {
    return async (req, res, next) => {
      const requestId = req.candidateRequestId;
      const raw = source === 'query' ? req.query : req.body;
      const parsed = validateCandidateParams(raw);
      if (!parsed.ok) {
        return sendError(res, 400, 'CANDIDATE_MODE_INVALID_REQUEST', 'Invalid request.', { requestId, fields: parsed.fields });
      }
      const { roomCode, identity } = parsed.value;
      const supplied = req.get('Leave-Token');
      if (!supplied) {
        return sendError(res, 403, 'CANDIDATE_MODE_UNAUTHORIZED', 'Not authorised for this session.', { requestId });
      }
      let stored;
      try {
        stored = await redis.get(roomLeaveTokenKey(roomCode, identity));
      } catch (err) {
        logger.error(`[candidate-mode] leave-token lookup failed requestId=${requestId}: ${err.message}`);
        return sendError(res, 503, 'CANDIDATE_MODE_UNAVAILABLE', 'Candidate mode is temporarily unavailable.', { requestId });
      }
      if (!stored || !constantTimeEqual(supplied, stored)) {
        logger.warn(`[candidate-mode] leave-token mismatch: code=${roomCode} identity=${identity} requestId=${requestId}`);
        return sendError(res, 403, 'CANDIDATE_MODE_UNAUTHORIZED', 'Not authorised for this session.', { requestId });
      }
      req.candidateCode = roomCode;
      req.candidateIdentity = identity;
      next();
    };
  }

  router.use((req, res, next) => {
    req.candidateRequestId = newRequestId();
    next();
  });

  // =========================================================================
  // POST /room/candidate-mode — interviewer sets a candidate's mode
  // =========================================================================
  router.post('/',
    requireAuth,
    rateLimitRoomAction('candidate-mode', 30),
    async (req, res) => {
      const requestId = req.candidateRequestId;
      const parsed = validateSetModeBody(req.body);
      if (!parsed.ok) {
        return sendError(res, 400, 'CANDIDATE_MODE_INVALID_REQUEST', 'Invalid request.', { requestId, fields: parsed.fields });
      }
      const { roomCode, callerIdentity, targetIdentity, mode } = parsed.value;

      try {
        const roomData = await getRoomData(roomCode);
        if (!roomData) return sendError(res, 404, 'ROOM_NOT_FOUND', 'Invalid or expired room code.', { requestId });
        if (roomData.roomType !== 'interview') {
          return sendError(res, 409, 'NOT_AN_INTERVIEW_ROOM', 'This is not an interview room.', { requestId });
        }

        const validation = await validateModerator(roomCode, callerIdentity, req.user && req.user.userId);
        if (!validation.valid || !['host', 'interviewer'].includes(validation.role)) {
          logger.warn(`[candidate-mode] forbidden: code=${roomCode} caller=${callerIdentity} role=${validation.role} requestId=${requestId}`);
          return sendError(res, 403, 'CANDIDATE_MODE_FORBIDDEN', 'Insufficient permissions. Interviewer role required.', { requestId });
        }

        const isTargetInRoom = await redis.sismember(roomParticipantsKey(roomCode), targetIdentity);
        if (!isTargetInRoom) {
          return sendError(res, 404, 'CANDIDATE_NOT_IN_ROOM', 'Target is not a participant in this room.', { requestId });
        }

        const targetRole = await getParticipantRole(roomCode, targetIdentity);
        if (isModeratorRole(targetRole)) {
          return sendError(res, 409, 'TARGET_NOT_CANDIDATE', 'Target holds a moderator role and is not a candidate.', { requestId });
        }

        const fromMode = mode === 'normal' ? 'secure' : 'normal';
        const changed = mode === 'normal'
          ? await store.setNormal(roomCode, targetIdentity)
          : await store.setSecure(roomCode, targetIdentity);

        if (changed) {
          const targetUserId = await redis.hget(roomUserBindingKey(roomCode), targetIdentity);
          auditLog(req.user.userId, 'candidate_mode_changed', req.ip, {
            roomCode,
            meetingId: roomData.meetingId || null,
            targetIdentity,
            targetUserId: targetUserId || null,
            fromMode,
            toMode: mode,
            callerIdentity,
            callerRole: validation.role,
            requestId,
          });
          console.log(`[audit] Candidate mode changed: code=${roomCode} target=${targetIdentity} from=${fromMode} to=${mode} by=${callerIdentity} requestId=${requestId}`);
          if (mode === 'secure' && roomData.roomName) {
            onBackground(stopCandidateScreenShares(roomData.roomName, targetIdentity));
          }
        } else {
          console.log(`[audit] Candidate mode unchanged (idempotent): code=${roomCode} target=${targetIdentity} mode=${mode} requestId=${requestId}`);
        }

        return res.json({ roomCode, targetIdentity, mode, changed });
      } catch (err) {
        logger.error(`[candidate-mode] set mode failed requestId=${requestId}: ${err.message}`);
        return sendError(res, 503, 'CANDIDATE_MODE_UNAVAILABLE', 'Candidate mode is temporarily unavailable.', { requestId });
      }
    }
  );

  // =========================================================================
  // GET /room/candidate-mode?roomCode=&callerIdentity= — moderator snapshot
  // =========================================================================
  router.get('/',
    requireAuth,
    rateLimitRoomAction('candidate-mode-read', 120),
    async (req, res) => {
      const requestId = req.candidateRequestId;
      const parsed = validateModeQuery(req.query);
      if (!parsed.ok) {
        return sendError(res, 400, 'CANDIDATE_MODE_INVALID_REQUEST', 'Invalid request.', { requestId, fields: parsed.fields });
      }
      const { roomCode, callerIdentity } = parsed.value;

      try {
        const roomData = await getRoomData(roomCode);
        if (!roomData) return sendError(res, 404, 'ROOM_NOT_FOUND', 'Invalid or expired room code.', { requestId });
        if (roomData.roomType !== 'interview') {
          return sendError(res, 409, 'NOT_AN_INTERVIEW_ROOM', 'This is not an interview room.', { requestId });
        }

        const validation = await validateModerator(roomCode, callerIdentity, req.user && req.user.userId);
        if (!validation.valid) {
          logger.warn(`[candidate-mode] forbidden read: code=${roomCode} caller=${callerIdentity} requestId=${requestId}`);
          return sendError(res, 403, 'CANDIDATE_MODE_FORBIDDEN', 'Insufficient permissions. Moderator role required.', { requestId });
        }

        const modes = await store.list(roomCode);
        return res.json({ roomCode, modes });
      } catch (err) {
        logger.error(`[candidate-mode] snapshot read failed requestId=${requestId}: ${err.message}`);
        return sendError(res, 503, 'CANDIDATE_MODE_UNAVAILABLE', 'Candidate mode is temporarily unavailable.', { requestId });
      }
    }
  );

  // =========================================================================
  // GET /room/candidate-mode/self?roomCode=&identity= — candidate self-read
  // Header: Leave-Token
  // =========================================================================
  router.get('/self',
    rateLimitRoomAction('candidate-mode-self', 120),
    requireLeaveToken('query'),
    async (req, res) => {
      const requestId = req.candidateRequestId;
      const roomCode = req.candidateCode;
      const identity = req.candidateIdentity;
      try {
        const roomData = await getRoomData(roomCode);
        if (!roomData) return sendError(res, 404, 'ROOM_NOT_FOUND', 'Invalid or expired room code.', { requestId });
        if (roomData.roomType !== 'interview') {
          return sendError(res, 409, 'NOT_AN_INTERVIEW_ROOM', 'This is not an interview room.', { requestId });
        }
        const mode = await store.get(roomCode, identity);
        return res.json({ mode });
      } catch (err) {
        logger.error(`[candidate-mode] self read failed requestId=${requestId}: ${err.message}`);
        return sendError(res, 503, 'CANDIDATE_MODE_UNAVAILABLE', 'Candidate mode is temporarily unavailable.', { requestId });
      }
    }
  );

  // =========================================================================
  // POST /room/candidate-mode/share-attach — the share gate
  // Header: Leave-Token. Body: { roomCode, identity, surfaceKind }
  // =========================================================================
  router.post('/share-attach',
    rateLimitRoomAction('candidate-share-attach', 30),
    (req, res, next) => {
      const requestId = req.candidateRequestId;
      const parsed = validateShareAttachBody(req.body);
      if (!parsed.ok) {
        return sendError(res, 400, 'CANDIDATE_MODE_INVALID_REQUEST', 'Invalid request.', { requestId, fields: parsed.fields });
      }
      req.candidateSurfaceKind = parsed.value.surfaceKind;
      next();
    },
    requireLeaveToken('body'),
    async (req, res) => {
      const requestId = req.candidateRequestId;
      const roomCode = req.candidateCode;
      const identity = req.candidateIdentity;
      const surfaceKind = req.candidateSurfaceKind;
      try {
        const roomData = await getRoomData(roomCode);
        if (!roomData) return sendError(res, 404, 'ROOM_NOT_FOUND', 'Invalid or expired room code.', { requestId });
        if (roomData.roomType !== 'interview') {
          return sendError(res, 409, 'NOT_AN_INTERVIEW_ROOM', 'This is not an interview room.', { requestId });
        }

        // The gate does not apply to a moderator: the interviewer's own
        // sharing is never gated here.
        const role = await getParticipantRole(roomCode, identity);
        if (isModeratorRole(role)) {
          return res.json({ allowed: true });
        }

        const mode = await store.get(roomCode, identity);
        // The SFU cannot tell a tool share from a screen share, so this gate
        // decides what secure mode allows.
        if (isSurfaceAllowed(mode, surfaceKind)) {
          return res.json({ allowed: true, mode });
        }

        logger.warn(`[candidate-mode] share attach rejected: code=${roomCode} identity=${identity} kind=${surfaceKind} requestId=${requestId}`);
        return sendError(res, 403, 'CANDIDATE_SHARE_LOCKED', 'Screen and window sharing are locked in Secure Interview Mode.', { mode: 'secure', requestId });
      } catch (err) {
        logger.error(`[candidate-mode] share attach failed requestId=${requestId}: ${err.message}`);
        return sendError(res, 503, 'CANDIDATE_MODE_UNAVAILABLE', 'Candidate mode is temporarily unavailable.', { requestId });
      }
    }
  );

  return router;
}

module.exports = {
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
  readCandidateMode,
  createCandidateModeRouter,
};
