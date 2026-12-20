// Fixed interaction action library (R3/W5). Pure data + a small presentation state machine:
// no DOM, no three.js, no network. The host is the only authority for seats, items and lights;
// this module only shapes what the page shows while a request is pending and after its receipt.
//
// There is no licensed animation clip in this package. Every pose is one of the existing
// programmatic poses (idle / sit / reach / carry / release) driven by actor.js and vrm.js.
// One local player performs at most one action at a time; a pending action never lands the player
// on a seat and never moves an item.

// The host lease expires after 6s without its 2s heartbeat; a page request never waits longer.
export const ACTION_TIMEOUT_MS = 6000;
export const RECOVERY_MS = 250;
export const RELEASE_MS = 180;

const freezeAction = (value) => Object.freeze({
  ...value,
  stages: Object.freeze(value.stages.map((stage) => Object.freeze({ ...stage }))),
  animationClip: null,
  authoritative: true,
});

export const FIXED_ACTIONS = Object.freeze({
  'light.toggle': freezeAction({
    kind: 'light', pendingPose: 'reach', completedPose: 'idle', recoveryPose: 'idle',
    stages: [{ name: 'reach', durationMs: 180, pose: 'reach' }, { name: 'settle', durationMs: 220, pose: 'idle' }],
  }),
  'seat.sit': freezeAction({
    kind: 'seat', pendingPose: 'idle', completedPose: 'sit', recoveryPose: 'idle',
    stages: [{ name: 'reach', durationMs: 180, pose: 'reach' }, { name: 'join', durationMs: 250, pose: 'sit' }, { name: 'settle', durationMs: 300, pose: 'sit' }],
  }),
  'seat.stand': freezeAction({
    kind: 'seat', pendingPose: 'sit', completedPose: 'idle', recoveryPose: 'sit',
    stages: [{ name: 'lean', durationMs: 160, pose: 'reach' }, { name: 'rise', durationMs: 240, pose: 'idle' }],
  }),
  'item.pick': freezeAction({
    kind: 'item', pendingPose: 'reach', completedPose: 'carry', recoveryPose: 'idle',
    stages: [{ name: 'reach', durationMs: 180, pose: 'reach' }, { name: 'join', durationMs: 240, pose: 'carry' }, { name: 'settle', durationMs: 200, pose: 'carry' }],
  }),
  'item.place': freezeAction({
    kind: 'item', pendingPose: 'carry', completedPose: 'release', recoveryPose: 'carry',
    stages: [{ name: 'lower', durationMs: 180, pose: 'reach' }, { name: 'release', durationMs: 240, pose: 'release' }, { name: 'settle', durationMs: 180, pose: 'idle' }],
  }),
});

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

/** Presentation context derived only from the last authoritative object snapshot. */
export function createActionState({ seatedObjectId = null, heldObjectId = null } = {}) {
  return {
    pending: null,
    phase: 'stable',
    pose: seatedObjectId ? 'sit' : heldObjectId ? 'carry' : 'idle',
    seatedObjectId,
    heldObjectId,
    until: 0,
    landing: null,
    lastReceipt: null,
  };
}

/** Restores presentation context from `home.objects` (no old pending/local prediction survives). */
export function restoreActionState({ seatedObjectId = null, heldObjectId = null } = {}) {
  return createActionState({ seatedObjectId, heldObjectId });
}

const stablePose = (state) => (state.seatedObjectId ? 'sit' : state.heldObjectId ? 'carry' : 'idle');

/** Local UX precondition check; the host re-validates every rule. */
export function actionPrecondition(state, request) {
  const def = FIXED_ACTIONS[request?.action];
  if (!def || typeof request.objectId !== 'string' || request.objectId.length === 0) return 'invalid_argument';
  if (request.action === 'seat.sit') {
    if (state.seatedObjectId === request.objectId) return 'already_seated';
    if (state.seatedObjectId || state.heldObjectId) return 'object_in_use';
  } else if (request.action === 'seat.stand') {
    if (!state.seatedObjectId) return 'not_seated';
    if (state.seatedObjectId !== request.objectId) return 'invalid_argument';
  } else if (request.action === 'item.pick') {
    if (state.heldObjectId || state.seatedObjectId) return 'object_in_use';
  } else if (request.action === 'item.place') {
    if (!state.heldObjectId || state.heldObjectId !== request.objectId) return 'not_holding';
  }
  return null;
}

/** Starts one pending request; it never changes seated/held authority or lands the actor. */
export function beginAction(state, request, now = 0) {
  if (state.pending) return { ok: false, reason: 'object_in_use', state };
  const reason = actionPrecondition(state, request);
  if (reason) return { ok: false, reason, state };
  const def = FIXED_ACTIONS[request.action];
  return {
    ok: true,
    reason: null,
    state: {
      ...state,
      pending: { requestId: String(request.requestId ?? ''), action: request.action, objectId: request.objectId, startedAt: now },
      phase: 'pending',
      pose: def.pendingPose,
      until: 0,
    },
  };
}

function cleanReceipt(receipt) {
  const out = {
    requestId: receipt?.requestId ?? null,
    commandId: receipt?.commandId ?? null,
    action: receipt?.action ?? null,
    objectId: receipt?.objectId ?? null,
    status: receipt?.status ?? null,
    objectRevision: receipt?.objectRevision ?? null,
    layoutVersion: receipt?.layoutVersion ?? null,
  };
  if (typeof receipt?.reason === 'string') out.reason = receipt.reason;
  if (typeof receipt?.state === 'string') out.state = receipt.state;
  if (typeof receipt?.claimId === 'string') out.claimId = receipt.claimId;
  if (isObj(receipt?.landing)) out.landing = { ...receipt.landing };
  return out;
}

/**
 * Applies the host receipt that answers the one pending request. A late receipt with another
 * requestId, a non-terminal status or a different action/object is ignored. A rejection keeps the
 * authoritative seated/held context and blends back to that pose; only completion changes context.
 */
export function settleAction(state, receipt, now = 0) {
  const pending = state.pending;
  if (!pending || !isObj(receipt) || !pending.requestId || receipt.requestId !== pending.requestId
    || receipt.action !== pending.action || receipt.objectId !== pending.objectId) {
    return { applied: false, state };
  }
  if (receipt.status !== 'completed' && receipt.status !== 'rejected') return { applied: false, state };
  const def = FIXED_ACTIONS[pending.action];
  const lastReceipt = cleanReceipt(receipt);
  if (receipt.status === 'rejected') {
    const pose = pending.action === 'seat.stand' && state.seatedObjectId ? 'sit'
      : pending.action === 'item.place' && state.heldObjectId ? 'carry'
        : pending.action === 'seat.sit' ? 'idle' : def.recoveryPose;
    return {
      applied: true,
      state: {
        ...state, pending: null, phase: 'recover', pose, until: now + RECOVERY_MS, lastReceipt,
      },
    };
  }
  const next = { ...state, pending: null, lastReceipt, landing: isObj(receipt.landing) ? { ...receipt.landing } : state.landing };
  if (pending.action === 'seat.sit') {
    next.seatedObjectId = pending.objectId;
    next.phase = 'stable';
    next.pose = 'sit';
    next.until = 0;
  } else if (pending.action === 'seat.stand') {
    next.seatedObjectId = null;
    next.phase = 'stable';
    next.pose = stablePose(next);
    next.until = 0;
  } else if (pending.action === 'item.pick') {
    next.heldObjectId = pending.objectId;
    next.phase = 'stable';
    next.pose = 'carry';
    next.until = 0;
  } else if (pending.action === 'item.place') {
    next.heldObjectId = null;
    next.phase = 'settle';
    next.pose = 'release';
    next.until = now + RELEASE_MS;
  } else {
    next.phase = 'settle';
    next.pose = def.completedPose;
    next.until = now + 180;
  }
  return { applied: true, state: next };
}

/** Advances only presentation timers: request timeout, recovery blend and settle timers. */
export function advanceAction(state, now = 0) {
  if (state.pending && now - state.pending.startedAt >= ACTION_TIMEOUT_MS) {
    return {
      ...state,
      pending: null,
      phase: 'recover',
      pose: state.seatedObjectId ? 'sit' : state.heldObjectId ? 'carry' : 'idle',
      until: now + RECOVERY_MS,
      lastReceipt: {
        requestId: state.pending.requestId, commandId: null, action: state.pending.action,
        objectId: state.pending.objectId, status: 'rejected', reason: 'timeout',
      },
    };
  }
  if ((state.phase === 'recover' || state.phase === 'settle') && now >= state.until) {
    return { ...state, phase: 'stable', pose: stablePose(state), until: 0 };
  }
  return state;
}

/**
 * Clears pending/local prediction on pause or disconnect. Context stays frozen unless
 * `clearContext` is set (fresh home/reload/restart), in which case old seat/hold guesses are gone.
 */
export function cancelAction(state, reason = 'cancelled', { clearContext = false } = {}) {
  const base = clearContext ? createActionState() : { ...state, pending: null };
  return {
    ...base,
    pending: null,
    phase: 'recover',
    pose: clearContext ? 'idle' : stablePose(base),
    until: 0,
    lastReceipt: { status: 'cancelled', reason, requestId: state.pending?.requestId ?? null },
  };
}

/** Human-facing helper for the 3D button while an action is pending. */
export function pendingLabel(action) {
  return {
    'light.toggle': '正在开灯…',
    'seat.sit': '正在坐下…',
    'seat.stand': '正在起身…',
    'item.pick': '正在拿起…',
    'item.place': '正在放下…',
  }[action] ?? '处理中…';
}
