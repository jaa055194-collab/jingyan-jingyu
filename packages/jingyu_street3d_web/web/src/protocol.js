// jingyu_street3d_web: page side of the bridge protocol v1.9 (see ../../PROTOCOL.md).
// Pure module: envelope parsing, payload validation and message builders.
// No DOM and no three.js, so node --test imports it directly. Written for this package.
import { QUALITIES, QUALITY_PROFILE_VERSION } from './quality.js';
import { defaultVrmConfig, readVrmConfig, readVrmModelMessage } from './vrm-model.js';
import { MAX_OBJECTS, OBJECT_STATES } from './objects.js';

export const PROTOCOL_VERSION = '1.9';
export const PROTOCOL_MAJOR = 1;
export const MAX_MESSAGE_BYTES = 256 * 1024;
export const MAX_ID_LENGTH = 64;
export const MAX_LABEL_LENGTH = 32;
export const MAX_SPACES = 12;
export const MAX_RESIDENTS = 8;
export const MAX_RESIDENTS_PER_MESSAGE = 32;
export const SLOT_COUNT = 12;
export const MAX_HOME_OBJECTS = MAX_OBJECTS;
export const ID_RE = /^[A-Za-z0-9_-]{1,64}$/;
export const OBJECT_ID_RE = /^[A-Za-z0-9_.:-]{1,64}$/;
export const SLOT_ID_RE = /^[A-Za-z0-9_.:@-]{1,64}$/;
export const INTERACT_ACTIONS = Object.freeze(['light.toggle', 'seat.sit', 'seat.stand', 'item.pick', 'item.place']);
export const INTERACTION_SCOPES = Object.freeze(['door', 'light', 'seat', 'item']);
// Host layouts allow bounded non-ASCII room/item IDs. These never enter URLs or
// filesystem paths; the home bridge only requires non-empty, bounded, control-free text.
export const HOME_ID_RE = /^[^\u0000-\u001F\u007F]{1,64}$/;

export const STYLES = Object.freeze(['seaside', 'forest', 'modern', 'cyber', 'chinese_courtyard']);
export const MOTIONS = Object.freeze(['idle', 'walk', 'sit', 'wave']);
export const RELATIONS = Object.freeze(['self', 'own_ai', 'friend', 'other']);
export const ROLES = Object.freeze(['self', 'own_ai', 'friend', 'visitor', 'other']);
export const CAPS = Object.freeze(['tap', 'camera', 'stats', 'focus', 'theme', 'home', 'vrm', 'interior', 'interact']);
export const HOST_TYPES = Object.freeze(['hello-ack', 'layout', 'presence', 'pause', 'resume', 'theme', 'focus', 'home', 'home-room', 'home-exit', 'home-presence', 'player', 'vrm-model', 'object-state', 'interact-state', 'door-state']);
export const PAGE_TYPES = Object.freeze(['hello', 'ready', 'tap', 'camera', 'error', 'stats', 'input', 'vrm', 'enter-home', 'door-interact', 'room-change', 'interact']);
export const ERROR_CODES = Object.freeze(['bad_envelope', 'unknown_type', 'bad_payload', 'protocol_mismatch', 'webgl_unavailable', 'context_lost', 'internal']);
const ALWAYS_FATAL = new Set(['protocol_mismatch', 'webgl_unavailable']);

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const isNum = (v) => typeof v === 'number' && Number.isFinite(v);
const has = (o, k) => o[k] !== undefined && o[k] !== null;

function show(v) {
  let s;
  try { s = JSON.stringify(v); } catch { s = undefined; }
  return String(s ?? v).slice(0, 40);
}

// Exact UTF-8 byte length of a JS string (a lone surrogate counts 3 bytes, like U+FFFD).
export function utf8Length(s) {
  let n = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c < 0x80) n += 1;
    else if (c < 0x800) n += 2;
    else if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length && (s.charCodeAt(i + 1) & 0xfc00) === 0xdc00) { n += 4; i++; }
    else n += 3;
  }
  return n;
}

// Cut text to at most max characters (code points, so emoji are not split).
export function clipText(s, max = MAX_LABEL_LENGTH) {
  const cps = Array.from(s);
  return cps.length > max ? cps.slice(0, max).join('') : s;
}

// Major part of a version such as '1.0' (a bare number is accepted too); null when unreadable.
export function parseMajor(v) {
  if (isNum(v)) return Math.trunc(v);
  if (typeof v !== 'string') return null;
  const m = /^([0-9]+)(?:[.][0-9]+)?$/.exec(v.trim());
  return m ? Number(m[1]) : null;
}

// '#RRGGBB' or '#RGB' -> lowercase '#rrggbb'; anything else -> null (the caller uses the style colour).
export function normalizeColor(v) {
  if (typeof v !== 'string') return null;
  const m = /^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/.exec(v.trim());
  if (!m) return null;
  const h = m[1].toLowerCase();
  return '#' + (h.length === 3 ? h[0] + h[0] + h[1] + h[1] + h[2] + h[2] : h);
}

export function summarizeErrors(errors) {
  if (!errors || errors.length === 0) return '';
  return errors.length === 1 ? errors[0] : `${errors[0]} (+${errors.length - 1} more)`;
}

function reject(code, message, ref) {
  return { ok: false, error: { code, message, ref } };
}

// Host -> page envelope. Returns { ok: true, msg } or { ok: false, error: { code, message, ref } }.
export function parseEnvelope(raw) {
  let obj = raw;
  if (typeof raw === 'string') {
    if (raw.length * 3 > MAX_MESSAGE_BYTES && utf8Length(raw) > MAX_MESSAGE_BYTES) {
      return reject('bad_envelope', `message is larger than ${MAX_MESSAGE_BYTES} bytes`);
    }
    try { obj = JSON.parse(raw); } catch { return reject('bad_envelope', 'message is not valid JSON'); }
  }
  if (!isObj(obj)) return reject('bad_envelope', 'message is not a JSON object');
  const ref = typeof obj.id === 'string' && obj.id.length > 0 && obj.id.length <= MAX_ID_LENGTH ? obj.id : undefined;
  if (obj.v !== PROTOCOL_MAJOR) return reject('bad_envelope', `envelope v must be 1, got ${show(obj.v)}`, ref);
  if (typeof obj.type !== 'string' || obj.type === '') return reject('bad_envelope', 'envelope type is missing', ref);
  if (!HOST_TYPES.includes(obj.type)) return reject('unknown_type', `unknown type ${show(obj.type)}`, ref);
  let payload = obj.payload;
  if (payload === undefined || payload === null) payload = {};
  else if (!isObj(payload)) return reject('bad_envelope', 'payload is not an object', ref);
  return { ok: true, msg: { v: PROTOCOL_MAJOR, type: obj.type, id: ref, ts: isNum(obj.ts) ? obj.ts : undefined, payload } };
}

// Page -> host envelope object; encodeEnvelope returns the JSON string that goes on the bridge.
export function makeEnvelope(type, payload = {}, { id, ts } = {}) {
  const env = { v: PROTOCOL_MAJOR, type, ts: Math.round(isNum(ts) ? ts : Date.now()), payload };
  if (typeof id === 'string' && id !== '') env.id = id.slice(0, MAX_ID_LENGTH);
  return env;
}

export function encodeEnvelope(type, payload, opts) {
  return JSON.stringify(makeEnvelope(type, payload, opts));
}

export function helloPayload({ webgl = 2 } = {}) {
  return {
    v: PROTOCOL_VERSION,
    caps: [...CAPS],
    limits: { maxSpaces: MAX_SPACES, maxResidents: MAX_RESIDENTS, maxResidentsPerMessage: MAX_RESIDENTS_PER_MESSAGE },
    renderer: { three: 'r160', vrm: '3.4.3', webgl: webgl === 1 ? 1 : 2 },
  };
}

export function readyPayload({ restored = false, spaces = 0, residents = 0 } = {}) {
  return { restored: !!restored, spaces, residents };
}

export function errorPayload(code, message, { fatal = false, ref } = {}) {
  const p = { code, message: String(message ?? '').slice(0, 300), fatal: ALWAYS_FATAL.has(code) || !!fatal };
  if (typeof ref === 'string' && ref !== '') p.ref = ref;
  return p;
}

export function tapPayload(kind, id, spaceId) {
  const p = { kind, id };
  if (kind === 'resident' && spaceId) p.spaceId = spaceId;
  return p;
}

export function cameraPayload(mode, spaceId) {
  const p = { mode };
  if (mode === 'villa' && spaceId) p.spaceId = spaceId;
  return p;
}

// v1.8 optional stats blocks. Every v1.8 block is optional and additive; an old host ignores
// unknown keys, and a v1.8 host keeps reading the v1.3/v1.5 fields above. Numbers are bounded and
// rounded, arrays are capped, so one stats envelope stays far below MAX_MESSAGE_BYTES.
const STATS_MAX_INTERVALS = 600;
const STATS_MAX_ACTION_SAMPLES = 50;
const STATS_ACTION_KINDS = Object.freeze(['input', 'door', 'tap', 'enter-home', 'room-change', 'interact']);
const STATS_ASSET_MODES = Object.freeze(['glb', 'procedural', 'legacy', 'none']);
const STATS_MILESTONES = Object.freeze(['pageReadyMs', 'homeReceivedMs', 'shellAttachedMs', 'cellAttachedMs', 'firstContentSubmitMs', 'visualConfirmedMs', 'interactiveReadyMs']);

const round1 = (v) => Math.round(v * 10) / 10;
const round2 = (v) => Math.round(v * 100) / 100;
const round3 = (v) => Math.round(v * 1000) / 1000;
const count = (v) => (isNum(v) && v >= 0 ? Math.min(1e9, Math.round(v)) : 0);
const optNum = (v, digits = 2) => (isNum(v) ? (digits === 1 ? round1(v) : digits === 3 ? round3(v) : round2(v)) : null);

function cleanStatsWindow(w) {
  const out = {
    // 30 fps acceptance (tool/perf): exact drawn frames over the actual wall-clock window.
    frames: count(w.frames),
    durationMs: count(w.durationMs),
    windowSeq: count(w.windowSeq),
    segment: count(w.segment),
    // Stutter diagnostics: raw render-interval summary (not the 30 fps acceptance ratio).
    intervalCount: count(w.intervalCount),
    renderedFrames: count(w.renderedFrames),
    elapsedMs: optNum(w.elapsedMs, 1) ?? 0,
    dropped: count(w.dropped),
    fps: optNum(w.fps, 3),
    p50Ms: optNum(w.p50Ms, 3),
    p95Ms: optNum(w.p95Ms, 3),
    p99Ms: optNum(w.p99Ms, 3),
    worstMs: optNum(w.worstMs, 3),
    meanMs: optNum(w.meanMs, 3),
    slow1MeanMs: optNum(w.slow1MeanMs, 3),
    low1Fps: optNum(w.low1Fps, 3),
    low1Unavailable: typeof w.low1Unavailable === 'string' ? clipText(w.low1Unavailable, 24) : null,
    cpuStepMeanMs: optNum(w.cpuStepMeanMs),
    cpuStepPeakMs: optNum(w.cpuStepPeakMs),
    callsMean: optNum(w.callsMean),
    callsPeak: optNum(w.callsPeak),
    triangles: count(w.triangles),
    geometries: count(w.geometries),
    textures: count(w.textures),
    programs: count(w.programs),
  };
  if (Array.isArray(w.intervalsUs)) {
    out.intervalsUs = w.intervalsUs
      .filter((v) => isNum(v) && v > 0 && v <= 10_000_000)
      .slice(0, STATS_MAX_INTERVALS)
      .map((v) => Math.round(v));
  }
  return out;
}

function cleanStatsProfile(p) {
  return {
    quality: QUALITIES.includes(p.quality) ? p.quality : 'high',
    profileVersion: Number.isInteger(p.profileVersion) ? p.profileVersion : QUALITY_PROFILE_VERSION,
    adaptiveResolution: p.adaptiveResolution === true,
    pixelRatio: optNum(p.pixelRatio),
    renderScale: optNum(p.renderScale),
    bufferWidth: count(p.bufferWidth),
    bufferHeight: count(p.bufferHeight),
    antialias: p.antialias === true,
    shadowMapSize: count(p.shadowMapSize),
    pageEpochMs: optNum(p.pageEpochMs, 1),
  };
}

function cleanStatsAssets(a) {
  return {
    mode: STATS_ASSET_MODES.includes(a.mode) ? a.mode : 'none',
    shellReady: a.shellReady === true,
    currentCellReady: a.currentCellReady === true,
    loadedCells: count(a.loadedCells),
    doorLeaves: count(a.doorLeaves),
    loadedVrm: a.loadedVrm === true,
    visibleActors: count(a.visibleActors),
    vrmInstances: count(a.vrmInstances),
  };
}

function cleanStatsMilestones(m) {
  const out = {};
  for (const key of STATS_MILESTONES) if (isNum(m[key]) && m[key] >= 0) out[key] = round1(m[key]);
  return out;
}

function cleanStatsActions(a) {
  const samples = [];
  for (const s of Array.isArray(a.samples) ? a.samples.slice(0, STATS_MAX_ACTION_SAMPLES) : []) {
    if (!isObj(s) || !STATS_ACTION_KINDS.includes(s.kind) || !isNum(s.ms) || s.ms < 0) continue;
    samples.push({ kind: s.kind, ms: round1(s.ms) });
  }
  return {
    submitted: count(a.submitted),
    applied: count(a.applied),
    failed: count(a.failed),
    pending: count(a.pending),
    samples,
  };
}

export function statsPayload({
  fps = 0, frameMs = 0, calls = 0, mode = 'idle', shown = 0, culled = 0, unplaced = 0,
  pixelRatio, renderScale, vrm,
  heapUsedMb, window: windowStats, profile, assets, milestones, actions,
} = {}) {
  const p = {
    fps: Math.round(fps * 10) / 10,
    frameMs: Math.round(frameMs * 100) / 100,
    calls, mode,
    residents: { shown, culled, unplaced },
  };
  // Optional since v1.3: the renderer's pixel ratio and the adaptive render scale.
  if (isNum(pixelRatio)) p.pixelRatio = Math.round(pixelRatio * 100) / 100;
  if (isNum(renderScale)) p.renderScale = Math.round(renderScale * 100) / 100;
  // Optional since v1.5: VRM load state and live instance count.
  if (isObj(vrm)) p.vrm = vrm;
  // Optional since v1.8: the W6 measurement blocks (all read-only diagnostics).
  if (isNum(heapUsedMb) && heapUsedMb >= 0) p.heapUsedMb = round2(heapUsedMb);
  if (isObj(windowStats)) p.window = cleanStatsWindow(windowStats);
  if (isObj(profile)) p.profile = cleanStatsProfile(profile);
  if (isObj(assets)) p.assets = cleanStatsAssets(assets);
  if (isObj(milestones)) p.milestones = cleanStatsMilestones(milestones);
  if (isObj(actions)) p.actions = cleanStatsActions(actions);
  return p;
}

// v1.4: the page's walking input, at most 5 per second and only to a host that advertises walk.
// move is a ground vector of length 0..1 in street coordinates (or room-local coordinates when
// `indoor` is true); pos is the page's predicted position. v1.7 adds optional indoor/cellId.
export function inputPayload({ seq = 0, moveX = 0, moveZ = 0, x, z, indoor, cellId } = {}) {
  const p = { seq, move: { x: Math.round(moveX * 1000) / 1000, z: Math.round(moveZ * 1000) / 1000 } };
  if (isNum(x) && isNum(z)) p.pos = { x: Math.round(x * 100) / 100, z: Math.round(z * 100) / 100 };
  if (indoor === true) p.indoor = true;
  if (typeof cellId === 'string' && HOME_ID_RE.test(cellId)) p.cellId = cellId;
  return p;
}

// v1.4: the host's authoritative player position. seq is a non-negative integer, x/z finite numbers,
// yaw optional. v1.7: optional indoor:true and cellId identify an interior room-local correction.
export function validatePlayer(payload) {
  const errors = [];
  const seq = payload?.seq;
  const x = payload?.x;
  const z = payload?.z;
  if (!Number.isInteger(seq) || seq < 0) errors.push('player.seq must be a non-negative integer');
  if (!isNum(x)) errors.push('player.x is not a finite number');
  if (!isNum(z)) errors.push('player.z is not a finite number');
  if (errors.length > 0) return { player: null, errors };
  const player = { seq, x, z };
  if (has(payload, 'yaw')) {
    if (isNum(payload.yaw)) player.yaw = payload.yaw;
    else errors.push('player.yaw is not a finite number');
  }
  if (has(payload, 'indoor')) {
    if (payload.indoor === true) player.indoor = true;
    else errors.push('player.indoor must be true when present');
  }
  if (has(payload, 'cellId')) {
    if (typeof payload.cellId === 'string' && HOME_ID_RE.test(payload.cellId)) player.cellId = payload.cellId;
    else errors.push('player.cellId is missing or invalid');
  }
  return { player: errors.length > 0 ? null : player, errors };
}

// hello-ack payload -> { major, compatible, config, errors }. Bad config fields fall back to defaults.
// baseUrl is the page URL that an optional VRM model reference must resolve against.
export function validateHelloAck(payload, { baseUrl } = {}) {
  const errors = [];
  const major = parseMajor(payload.v);
  const config = { theme: 'light', quality: 'high', maxResidents: MAX_RESIDENTS, statsIntervalMs: 0, adaptiveResolution: true, walk: false, interactions: false, vrm: defaultVrmConfig() };
  const c = payload.config;
  if (has(payload, 'config') && !isObj(c)) errors.push('hello-ack.config is not an object');
  if (isObj(c)) {
    if (has(c, 'theme')) {
      if (c.theme === 'light' || c.theme === 'dark') config.theme = c.theme;
      else errors.push('hello-ack.config.theme must be light or dark');
    }
    if (has(c, 'quality')) {
      if (QUALITIES.includes(c.quality)) config.quality = c.quality;
      else errors.push('hello-ack.config.quality must be low, mid or high');
    }
    if (has(c, 'maxResidents')) {
      if (Number.isInteger(c.maxResidents) && c.maxResidents >= 1 && c.maxResidents <= MAX_RESIDENTS) config.maxResidents = c.maxResidents;
      else errors.push(`hello-ack.config.maxResidents must be an integer 1-${MAX_RESIDENTS}`);
    }
    if (has(c, 'statsIntervalMs')) {
      if (c.statsIntervalMs === 0 || (Number.isInteger(c.statsIntervalMs) && c.statsIntervalMs >= 1000)) config.statsIntervalMs = c.statsIntervalMs;
      else errors.push('hello-ack.config.statsIntervalMs must be 0 or an integer >= 1000');
    }
    if (has(c, 'adaptiveResolution')) {
      if (typeof c.adaptiveResolution === 'boolean') config.adaptiveResolution = c.adaptiveResolution;
      else errors.push('hello-ack.config.adaptiveResolution must be a boolean');
    }
    if (has(c, 'walk')) {
      if (typeof c.walk === 'boolean') config.walk = c.walk;
      else errors.push('hello-ack.config.walk must be a boolean');
    }
    if (has(c, 'interactions')) {
      if (typeof c.interactions === 'boolean') config.interactions = c.interactions;
      else errors.push('hello-ack.config.interactions must be a boolean');
    }
    if (has(c, 'vrm')) {
      const parsed = readVrmConfig(c.vrm, { baseUrl });
      config.vrm = parsed.vrm;
      errors.push(...parsed.errors);
    }
  }
  return { major, compatible: major === PROTOCOL_MAJOR, config, errors };
}

// v1.5: optional host -> page `vrm-model` payload {enabled?, url?, modelId?}; same shape as
// hello-ack.config.vrm. Returns { vrm, errors } and never throws.
export function validateVrmModel(payload, { baseUrl } = {}) {
  return readVrmModelMessage(payload, { baseUrl });
}

function readLabel(o, at, errors) {
  if (!has(o, 'label')) return null;
  if (typeof o.label !== 'string') { errors.push(`${at}.label is not a string`); return null; }
  const label = clipText(o.label);
  if (label !== o.label) errors.push(`${at}.label is longer than ${MAX_LABEL_LENGTH} characters`);
  return label;
}

function readEnum(o, key, allowed, fallback, at, errors) {
  if (!has(o, key)) return fallback;
  if (allowed.includes(o[key])) return o[key];
  errors.push(`${at}.${key} is invalid`);
  return fallback;
}

// v1 checks the structure of rooms and furniture but does not draw them (FR-38/39 are out of scope).
function checkRooms(rooms, at, errors) {
  if (rooms === undefined || rooms === null) return 0;
  if (!Array.isArray(rooms)) { errors.push(`${at} is not an array`); return 0; }
  let n = 0;
  rooms.forEach((room, j) => {
    if (!isObj(room)) { errors.push(`${at}[${j}] is not an object`); return; }
    if (has(room, 'furniture') && !Array.isArray(room.furniture)) errors.push(`${at}[${j}].furniture is not an array`);
    n += 1;
  });
  return n;
}

// layout payload -> { spaces, errors }; spaces is null when the message cannot be used at all.
// Each space: { spaceId, version, style, mainColor, slot, label, relation, roomCount, index }.
export function validateLayout(payload) {
  const errors = [];
  if (!Array.isArray(payload.spaces)) return { spaces: null, errors: ['layout.spaces is not an array'] };
  let list = payload.spaces;
  if (list.length > MAX_SPACES) {
    errors.push(`layout.spaces has ${list.length} entries, only the first ${MAX_SPACES} are used`);
    list = list.slice(0, MAX_SPACES);
  }
  const spaces = [];
  const seen = new Set();
  list.forEach((s, i) => {
    const at = `layout.spaces[${i}]`;
    if (!isObj(s)) { errors.push(`${at} is not an object`); return; }
    if (typeof s.spaceId !== 'string' || !ID_RE.test(s.spaceId)) { errors.push(`${at}.spaceId is invalid`); return; }
    if (seen.has(s.spaceId)) { errors.push(`${at}.spaceId repeats an earlier space`); return; }
    if (!Number.isInteger(s.version) || s.version < 0) { errors.push(`${at}.version is not a non-negative integer`); return; }
    seen.add(s.spaceId);
    let slot = null;
    if (has(s, 'slot')) {
      if (Number.isInteger(s.slot) && s.slot >= 0 && s.slot < SLOT_COUNT) slot = s.slot;
      else errors.push(`${at}.slot must be an integer 0-${SLOT_COUNT - 1}`);
    }
    spaces.push({
      spaceId: s.spaceId,
      version: s.version,
      style: STYLES.includes(s.style) ? s.style : 'modern',
      mainColor: normalizeColor(s.mainColor),
      slot,
      label: readLabel(s, at, errors),
      relation: readEnum(s, 'relation', RELATIONS, 'other', at, errors),
      roomCount: checkRooms(s.rooms, `${at}.rooms`, errors),
      index: i,
    });
  });
  return { spaces, errors };
}

// presence payload -> { t, residents, errors }; residents is null when the message cannot be used.
// Each resident: { residentId, spaceId, x, y, z, motion, updatedAtMs, label, role }.
export function validatePresence(payload) {
  const errors = [];
  if (!isNum(payload.t)) return { t: null, residents: null, errors: ['presence.t is not a finite number'] };
  if (!Array.isArray(payload.residents)) return { t: payload.t, residents: null, errors: ['presence.residents is not an array'] };
  let list = payload.residents;
  if (list.length > MAX_RESIDENTS_PER_MESSAGE) {
    errors.push(`presence.residents has ${list.length} entries, only the first ${MAX_RESIDENTS_PER_MESSAGE} are used`);
    list = list.slice(0, MAX_RESIDENTS_PER_MESSAGE);
  }
  const residents = [];
  const seen = new Set();
  list.forEach((r, i) => {
    const at = `presence.residents[${i}]`;
    if (!isObj(r)) { errors.push(`${at} is not an object`); return; }
    if (typeof r.residentId !== 'string' || !ID_RE.test(r.residentId)) { errors.push(`${at}.residentId is invalid`); return; }
    if (seen.has(r.residentId)) { errors.push(`${at}.residentId repeats an earlier resident`); return; }
    if (typeof r.spaceId !== 'string' || !ID_RE.test(r.spaceId)) { errors.push(`${at}.spaceId is invalid`); return; }
    const bad = ['x', 'y', 'z'].find((k) => !isNum(r[k]));
    if (bad) { errors.push(`${at}.${bad} is not a finite number`); return; }
    seen.add(r.residentId);
    let updatedAtMs = null;
    if (has(r, 'updatedAt')) {
      const ms = typeof r.updatedAt === 'string' ? Date.parse(r.updatedAt) : NaN;
      if (Number.isFinite(ms)) updatedAtMs = ms;
      else errors.push(`${at}.updatedAt is not an ISO-8601 time`);
    }
    residents.push({
      ...(r.role === 'friend' && r.publicVrm?.ownerId === r.residentId &&
          /^[a-f0-9]{64}$/.test(r.publicVrm.sha256) && typeof r.publicVrm.assetId === 'string'
        ? { publicVrm: { ownerId: r.residentId, modelId: r.publicVrm.sha256, assetId: r.publicVrm.assetId } }
        : {}),
      residentId: r.residentId,
      spaceId: r.spaceId,
      x: r.x, y: r.y, z: r.z,
      motion: MOTIONS.includes(r.motion) ? r.motion : 'idle',
      updatedAtMs,
      label: readLabel(r, at, errors),
      role: readEnum(r, 'role', ROLES, 'other', at, errors),
    });
  });
  return { t: payload.t, residents, errors };
}

export function validateTheme(payload) {
  if (payload.mode === 'light' || payload.mode === 'dark') return { mode: payload.mode, errors: [] };
  return { mode: null, errors: ['theme.mode must be light or dark'] };
}

export function validateFocus(payload) {
  const kind = payload.kind;
  if (kind === 'overview') return { focus: { kind }, errors: [] };
  if (kind === 'villa' || kind === 'resident') {
    if (typeof payload.id === 'string' && ID_RE.test(payload.id)) return { focus: { kind, id: payload.id }, errors: [] };
    return { focus: null, errors: [`focus.id is missing or invalid for kind ${kind}`] };
  }
  return { focus: null, errors: ['focus.kind must be overview, villa or resident'] };
}

// Home payloads deliberately retain the furniture that the exterior layout only counts.
// Bounds keep a malformed local snapshot from creating unbounded three.js objects.
const MAX_HOME_ROOMS = 32;
const MAX_HOME_FURNITURE = 128;

function readHomeRooms(raw, at, errors) {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) {
    errors.push(`${at} is not an array`);
    return [];
  }
  let list = raw;
  if (list.length > MAX_HOME_ROOMS) {
    errors.push(`${at} has ${list.length} entries, only the first ${MAX_HOME_ROOMS} are used`);
    list = list.slice(0, MAX_HOME_ROOMS);
  }
  const rooms = [];
  const seen = new Set();
  list.forEach((room, i) => {
    const where = `${at}[${i}]`;
    if (!isObj(room) || typeof room.roomId !== 'string' || !HOME_ID_RE.test(room.roomId)) {
      errors.push(`${where}.roomId is missing or invalid`);
      return;
    }
    if (seen.has(room.roomId)) {
      errors.push(`${where}.roomId repeats an earlier room`);
      return;
    }
    seen.add(room.roomId);
    let furniture = room.furniture ?? [];
    if (!Array.isArray(furniture)) {
      errors.push(`${where}.furniture is not an array`);
      furniture = [];
    }
    if (furniture.length > MAX_HOME_FURNITURE) {
      errors.push(`${where}.furniture has ${furniture.length} entries, only the first ${MAX_HOME_FURNITURE} are used`);
      furniture = furniture.slice(0, MAX_HOME_FURNITURE);
    }
    const items = [];
    const itemIds = new Set();
    furniture.forEach((item, j) => {
      const itemAt = `${where}.furniture[${j}]`;
      if (!isObj(item) || typeof item.itemId !== 'string' || !HOME_ID_RE.test(item.itemId)
        || typeof item.assetId !== 'string' || item.assetId.length < 1 || item.assetId.length > 128) {
        errors.push(`${itemAt} has an invalid itemId or assetId`);
        return;
      }
      if (itemIds.has(item.itemId)) {
        errors.push(`${itemAt}.itemId repeats an earlier item`);
        return;
      }
      const bad = ['x', 'y', 'z', 'rotation'].find((key) => !isNum(item[key]));
      if (bad) {
        errors.push(`${itemAt}.${bad} must be a finite number`);
        return;
      }
      itemIds.add(item.itemId);
      items.push({
        itemId: item.itemId,
        assetId: item.assetId,
        x: item.x,
        y: item.y,
        z: item.z,
        rotation: item.rotation,
      });
    });
    rooms.push({
      roomId: room.roomId,
      name: typeof room.name === 'string' ? clipText(room.name, 128) : room.roomId,
      furniture: items,
    });
  });
  return rooms;
}

function readHomeDoors(raw, at, errors) {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) {
    errors.push(`${at} is not an array`);
    return [];
  }
  const doors = [];
  const seen = new Set();
  raw.slice(0, 64).forEach((entry, i) => {
    const checked = validateDoorState(entry);
    if (!checked.door) {
      errors.push(...checked.errors.map((error) => `${at}[${i}]: ${error}`));
      return;
    }
    if (seen.has(checked.door.doorId)) {
      errors.push(`${at}[${i}].doorId repeats an earlier door`);
      return;
    }
    seen.add(checked.door.doorId);
    doors.push(checked.door);
  });
  return doors;
}

// home payload -> { home, errors }. The renderer accepts only relation=self and
// only self/own_ai residents in that same space, independently of the Dart gate.
// v1.7 optional `doors` restores the host-authoritative door state on (re-)entry.
// v1.9 optional `objects`, `safePoint`, `layoutVersion` and `generation` restore the W5
// object/light/seat/item state and recovery point atomically with the same home frame.
export function validateHome(payload) {
  if (!isObj(payload.space)) return { home: null, errors: ['home.space is not an object'] };
  const checked = validateLayout({ spaces: [payload.space] });
  const errors = [...checked.errors];
  const base = checked.spaces?.[0];
  if (!base) return { home: null, errors };
  const rawRelation = payload.space.relation;
  const visitorFields = ['viewerId', 'hostSpaceId', 'allowedInteractions'].some((key) => has(payload, key));
  let visitor = false;
  let viewerId = null;
  let hostSpaceId = null;
  let allowedInteractions = null;
  if (rawRelation === 'self') {
    // Preserve the original own-home gate: a self payload cannot smuggle a visitor scope.
    if (visitorFields) {
      errors.push('home viewer fields are only valid for an authorized visitor');
      return { home: null, errors };
    }
  } else {
    if (!visitorFields) {
      // Keep the original refusal text for an unauthorized non-self payload.
      errors.push('home.space.relation must be self');
      return { home: null, errors };
    }
    visitor = true;
    if (typeof payload.viewerId !== 'string' || !ID_RE.test(payload.viewerId) || payload.viewerId === base.spaceId) {
      errors.push('home.viewerId is missing or invalid');
    }
    if (typeof payload.hostSpaceId !== 'string' || !ID_RE.test(payload.hostSpaceId) || payload.hostSpaceId !== base.spaceId) {
      errors.push('home.hostSpaceId must name the authorized target space');
    }
    if (!Array.isArray(payload.allowedInteractions) || payload.allowedInteractions.length === 0
      || payload.allowedInteractions.some((scope) => !INTERACTION_SCOPES.includes(scope))
      || payload.allowedInteractions.includes('item')) {
      // Visitors may operate doors/lights/seats only; pick/place is never delegated by this wire.
      errors.push('home.allowedInteractions must list door/light/seat only');
    }
    if (errors.length > 0) return { home: null, errors };
    viewerId = payload.viewerId;
    hostSpaceId = payload.hostSpaceId;
    allowedInteractions = [...new Set(payload.allowedInteractions)];
  }
  const rooms = readHomeRooms(payload.space.rooms, 'home.space.rooms', errors);
  if (rooms.length === 0) {
    errors.push('home has no renderable room');
    return { home: null, errors };
  }
  const presence = validatePresence({ t: 1, residents: payload.residents ?? [] });
  errors.push(...presence.errors.map((error) => error.replace(/^presence\./, 'home.')));
  const residents = (presence.residents ?? []).filter((r) => r.spaceId === base.spaceId
    && (visitor ? ['self', 'own_ai', 'friend', 'visitor'] : ['self', 'own_ai']).includes(r.role)).slice(0, MAX_RESIDENTS);
  const doors = readHomeDoors(payload.doors, 'home.doors', errors);
  const objects = readObjects(payload.objects, 'home.objects', errors);
  let safePoint = null;
  if (has(payload, 'safePoint')) {
    const read = readSafePoint(payload.safePoint, 'home.safePoint');
    safePoint = read.point;
    errors.push(...read.errors);
  }
  let layoutVersion = 0;
  if (has(payload, 'layoutVersion')) {
    if (Number.isInteger(payload.layoutVersion) && payload.layoutVersion >= 0) layoutVersion = payload.layoutVersion;
    else errors.push('home.layoutVersion must be a non-negative integer');
  }
  let generation = 0;
  if (has(payload, 'generation')) {
    if (Number.isInteger(payload.generation) && payload.generation >= 0) generation = payload.generation;
    else errors.push('home.generation must be a non-negative integer');
  }
  let epoch = 0;
  if (has(payload, 'epoch')) {
    if (Number.isInteger(payload.epoch) && payload.epoch >= 0) epoch = payload.epoch;
    else errors.push('home.epoch must be a non-negative integer');
  }
  let controlGen = null;
  if (has(payload, 'controlGen')) {
    if (Number.isInteger(payload.controlGen) && payload.controlGen >= 0) controlGen = payload.controlGen;
    else errors.push('home.controlGen must be a non-negative integer');
  }
  const requested = typeof payload.roomId === 'string' && HOME_ID_RE.test(payload.roomId) ? payload.roomId : null;
  const roomId = rooms.some((room) => room.roomId === requested) ? requested : rooms[0]?.roomId ?? null;
  return {
    home: {
      space: { ...base, rooms },
      residents,
      doors,
      objects,
      safePoint,
      layoutVersion,
      generation,
      epoch,
      controlGen,
      viewerId,
      hostSpaceId,
      allowedInteractions,
      visitor,
      localDefault: payload.localDefault === true,
      roomId,
    },
    errors,
  };
}

// ---- v1.9: W5 authoritative objects, interactions and recovery point ----

function readSafePoint(raw, at) {
  if (!isObj(raw)) return { point: null, errors: [`${at} is not an object`] };
  const errors = [];
  if (!isNum(raw.x)) errors.push(`${at}.x is not a finite number`);
  if (!isNum(raw.z)) errors.push(`${at}.z is not a finite number`);
  if (has(raw, 'yaw') && !isNum(raw.yaw)) errors.push(`${at}.yaw is not a finite number`);
  if (has(raw, 'roomId') && (typeof raw.roomId !== 'string' || !HOME_ID_RE.test(raw.roomId))) errors.push(`${at}.roomId is invalid`);
  if (has(raw, 'cellId') && (typeof raw.cellId !== 'string' || !HOME_ID_RE.test(raw.cellId))) errors.push(`${at}.cellId is invalid`);
  if (errors.length > 0) return { point: null, errors };
  const point = { x: raw.x, z: raw.z };
  if (has(raw, 'yaw')) point.yaw = raw.yaw;
  if (has(raw, 'roomId')) point.roomId = raw.roomId;
  if (has(raw, 'cellId')) point.cellId = raw.cellId;
  return { point, errors: [] };
}

export function validateObjectState(raw) {
  const errors = [];
  if (!isObj(raw)) return { object: null, errors: ['object is not an object'] };
  if (typeof raw.objectId !== 'string' || !OBJECT_ID_RE.test(raw.objectId)) errors.push('object.objectId is missing or invalid');
  if (!['light', 'seat', 'item'].includes(raw.kind)) errors.push('object.kind must be light, seat or item');
  if (typeof raw.roomId !== 'string' || !HOME_ID_RE.test(raw.roomId)) errors.push('object.roomId is missing or invalid');
  if (!Number.isInteger(raw.revision) || raw.revision < 0) errors.push('object.revision must be a non-negative integer');
  const allowed = OBJECT_STATES[raw.kind];
  if (!allowed || !allowed.includes(raw.state)) errors.push('object.state is invalid for its kind');
  for (const flag of ['occupiedBySelf', 'heldBySelf']) {
    if (has(raw, flag) && typeof raw[flag] !== 'boolean') errors.push(`object.${flag} must be a boolean`);
  }
  if (has(raw, 'slotId') && (typeof raw.slotId !== 'string' || !SLOT_ID_RE.test(raw.slotId))) errors.push('object.slotId is invalid');
  for (const coord of ['x', 'z', 'yaw']) {
    if (has(raw, coord) && !isNum(raw[coord])) errors.push(`object.${coord} is not a finite number`);
  }
  if (errors.length > 0) return { object: null, errors };
  const object = {
    objectId: raw.objectId, kind: raw.kind, roomId: raw.roomId, revision: raw.revision, state: raw.state,
  };
  if (typeof raw.occupiedBySelf === 'boolean') object.occupiedBySelf = raw.occupiedBySelf;
  if (typeof raw.heldBySelf === 'boolean') object.heldBySelf = raw.heldBySelf;
  if (has(raw, 'slotId')) object.slotId = raw.slotId;
  for (const coord of ['x', 'z', 'yaw']) if (has(raw, coord)) object[coord] = raw[coord];
  return { object, errors: [] };
}

function readObjects(raw, at, errors) {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) {
    errors.push(`${at} is not an array`);
    return [];
  }
  let list = raw;
  if (list.length > MAX_HOME_OBJECTS) {
    errors.push(`${at} has ${list.length} entries, only the first ${MAX_HOME_OBJECTS} are used`);
    list = list.slice(0, MAX_HOME_OBJECTS);
  }
  const objects = [];
  const seen = new Set();
  list.forEach((entry, i) => {
    const checked = validateObjectState(entry);
    if (!checked.object) {
      errors.push(...checked.errors.map((error) => `${at}[${i}].${error.replace(/^object\./, '')}`));
      return;
    }
    if (seen.has(checked.object.objectId)) {
      errors.push(`${at}[${i}].objectId repeats an earlier object`);
      return;
    }
    seen.add(checked.object.objectId);
    objects.push(checked.object);
  });
  return objects;
}

// host -> page: full authoritative object snapshot for the own interior.
export function validateObjectStateMessage(payload) {
  const errors = [];
  const objects = readObjects(payload?.objects, 'object-state.objects', errors);
  if (!Array.isArray(payload?.objects)) errors.push('object-state.objects is not an array');
  let layoutVersion = null;
  if (Number.isInteger(payload?.layoutVersion) && payload.layoutVersion >= 0) layoutVersion = payload.layoutVersion;
  else errors.push('object-state.layoutVersion must be a non-negative integer');
  let generation = null;
  if (Number.isInteger(payload?.generation) && payload.generation >= 0) generation = payload.generation;
  else errors.push('object-state.generation must be a non-negative integer');
  return { objects, layoutVersion, generation, errors };
}

// host -> page: terminal receipt for one page `interact` request.
export function validateInteractState(payload) {
  const errors = [];
  if (!isObj(payload)) return { receipt: null, errors: ['interact-state is not an object'] };
  if (has(payload, 'requestId') && (typeof payload.requestId !== 'string' || !HOME_ID_RE.test(payload.requestId))) {
    errors.push('interact-state.requestId is invalid');
  }
  if (typeof payload.commandId !== 'string' || !HOME_ID_RE.test(payload.commandId)) errors.push('interact-state.commandId is missing or invalid');
  if (!INTERACT_ACTIONS.includes(payload.action)) errors.push('interact-state.action is invalid');
  if (typeof payload.objectId !== 'string' || !OBJECT_ID_RE.test(payload.objectId)) errors.push('interact-state.objectId is missing or invalid');
  if (payload.status !== 'completed' && payload.status !== 'rejected') errors.push('interact-state.status must be completed or rejected');
  if (!Number.isInteger(payload.objectRevision) || payload.objectRevision < 0) errors.push('interact-state.objectRevision must be a non-negative integer');
  if (!Number.isInteger(payload.layoutVersion) || payload.layoutVersion < 0) errors.push('interact-state.layoutVersion must be a non-negative integer');
  if (has(payload, 'reason') && (typeof payload.reason !== 'string' || payload.reason.length === 0 || payload.reason.length > 64)) errors.push('interact-state.reason is invalid');
  const states = ['on', 'off', 'available', 'occupied', 'placed', 'held'];
  if (has(payload, 'state') && !states.includes(payload.state)) errors.push('interact-state.state is invalid');
  if (has(payload, 'claimId') && (typeof payload.claimId !== 'string' || !HOME_ID_RE.test(payload.claimId))) errors.push('interact-state.claimId is invalid');
  if (has(payload, 'slotId') && (typeof payload.slotId !== 'string' || !SLOT_ID_RE.test(payload.slotId))) errors.push('interact-state.slotId is invalid');
  for (const key of ['generation', 'controlGen']) {
    if (has(payload, key) && (!Number.isInteger(payload[key]) || payload[key] < 0)) errors.push(`interact-state.${key} must be a non-negative integer`);
  }
  let landing = null;
  if (has(payload, 'landing')) {
    const lp = payload.landing;
    if (!isObj(lp) || typeof lp.roomId !== 'string' || !HOME_ID_RE.test(lp.roomId) || !isNum(lp.x) || !isNum(lp.z) || (has(lp, 'yaw') && !isNum(lp.yaw))) {
      errors.push('interact-state.landing is invalid');
    } else {
      landing = { roomId: lp.roomId, x: lp.x, z: lp.z };
      if (has(lp, 'yaw')) landing.yaw = lp.yaw;
    }
  }
  if (errors.length > 0) return { receipt: null, errors };
  const receipt = {
    commandId: payload.commandId, action: payload.action, objectId: payload.objectId,
    status: payload.status, objectRevision: payload.objectRevision, layoutVersion: payload.layoutVersion,
  };
  if (has(payload, 'requestId')) receipt.requestId = payload.requestId;
  if (has(payload, 'reason')) receipt.reason = payload.reason;
  if (has(payload, 'state')) receipt.state = payload.state;
  if (has(payload, 'claimId')) receipt.claimId = payload.claimId;
  if (has(payload, 'slotId')) receipt.slotId = payload.slotId;
  if (has(payload, 'generation')) receipt.generation = payload.generation;
  if (has(payload, 'controlGen')) receipt.controlGen = payload.controlGen;
  if (landing) receipt.landing = landing;
  return { receipt, errors: [] };
}

// page -> host: one fixed action on an authoritative object. The page never sends commandId;
// Flutter generates/reuses it for the host HTTP command idempotency key.
export function interactPayload({ requestId, action, objectId, target, expectedObjectRevision, layoutVersion, slotId, generation, controlGen } = {}) {
  const p = {
    requestId: typeof requestId === 'string' ? requestId.slice(0, MAX_ID_LENGTH) : '',
    action: INTERACT_ACTIONS.includes(action) ? action : '',
    objectId: typeof objectId === 'string' && OBJECT_ID_RE.test(objectId) ? objectId : '',
  };
  if (isObj(target) && isNum(target.x) && isNum(target.z)) {
    p.target = { x: target.x, z: target.z };
    if (isNum(target.yaw)) p.target.yaw = target.yaw;
  }
  if (Number.isInteger(expectedObjectRevision) && expectedObjectRevision >= 0) p.expectedObjectRevision = expectedObjectRevision;
  if (Number.isInteger(layoutVersion) && layoutVersion >= 0) p.layoutVersion = layoutVersion;
  if (typeof slotId === 'string' && SLOT_ID_RE.test(slotId)) p.slotId = slotId;
  if (Number.isInteger(generation) && generation >= 0) p.generation = generation;
  if (Number.isInteger(controlGen) && controlGen >= 0) p.controlGen = controlGen;
  return p;
}

export function validateHomeRoom(payload) {
  if (typeof payload.roomId === 'string' && HOME_ID_RE.test(payload.roomId)) {
    return { roomId: payload.roomId, errors: [] };
  }
  return { roomId: null, errors: ['home-room.roomId is missing or invalid'] };
}

// ---- v1.6: interior entry, doors and room cells (all optional) ----

// page -> host: request to enter the own home through a door. The host decides permission and
// answers with the existing `home` message; a host that does not know this type simply ignores it.
export function enterHomePayload({ spaceId = null, doorId = null } = {}) {
  const p = {};
  if (typeof spaceId === 'string' && ID_RE.test(spaceId)) p.spaceId = spaceId;
  if (typeof doorId === 'string' && HOME_ID_RE.test(doorId)) p.doorId = doorId;
  return p;
}

// page -> host: the player asked to open/close a door. Permission stays with the host; the page
// animates locally and the host may confirm or override with `door-state`.
export function doorInteractPayload({ doorId, open = null } = {}) {
  const p = { doorId: typeof doorId === 'string' ? doorId.slice(0, MAX_ID_LENGTH) : '' };
  if (typeof open === 'boolean') p.open = open;
  return p;
}

// page -> host: the player walked through an open doorway into another cell.
export function roomChangePayload({ roomId } = {}) {
  return { roomId: typeof roomId === 'string' ? roomId.slice(0, MAX_ID_LENGTH) : '' };
}

// host -> page: authoritative door state. `locked` keeps the door shut (permission denied).
// v1.7 optional: `revision` (monotonic object version; stale echoes are ignored by the page) and
// `pendingClose` (the host keeps the door open because someone is standing in the doorway).
export function validateDoorState(payload) {
  const errors = [];
  if (typeof payload?.doorId !== 'string' || !HOME_ID_RE.test(payload.doorId)) {
    errors.push('door-state.doorId is missing or invalid');
  }
  const state = payload?.state;
  if (state !== 'open' && state !== 'closed' && state !== 'locked') {
    errors.push('door-state.state must be open, closed or locked');
  }
  const door = { doorId: payload?.doorId, state };
  if (typeof payload?.reason === 'string') door.reason = clipText(payload.reason, 120);
  if (payload != null && has(payload, 'revision')) {
    if (Number.isInteger(payload.revision) && payload.revision >= 0) door.revision = payload.revision;
    else errors.push('door-state.revision must be a non-negative integer');
  }
  if (payload != null && has(payload, 'pendingClose')) {
    if (typeof payload.pendingClose === 'boolean') door.pendingClose = payload.pendingClose;
    else errors.push('door-state.pendingClose must be a boolean');
  }
  if (errors.length) return { door: null, errors };
  return { door, errors };
}

export function validateEnterHome(payload) {
  const errors = [];
  const out = {};
  if (has(payload, 'spaceId')) {
    if (typeof payload.spaceId === 'string' && ID_RE.test(payload.spaceId)) out.spaceId = payload.spaceId;
    else errors.push('enter-home.spaceId is invalid');
  }
  if (has(payload, 'doorId')) {
    if (typeof payload.doorId === 'string' && HOME_ID_RE.test(payload.doorId)) out.doorId = payload.doorId;
    else errors.push('enter-home.doorId is invalid');
  }
  return { enter: out, errors };
}

export function validateDoorInteract(payload) {
  const errors = [];
  if (typeof payload?.doorId !== 'string' || !HOME_ID_RE.test(payload.doorId)) {
    return { interact: null, errors: ['door-interact.doorId is missing or invalid'] };
  }
  const interact = { doorId: payload.doorId };
  if (has(payload, 'open')) {
    if (typeof payload.open === 'boolean') interact.open = payload.open;
    else errors.push('door-interact.open must be a boolean');
  }
  return { interact: errors.length ? null : interact, errors };
}

export function validateRoomChange(payload) {
  if (typeof payload?.roomId === 'string' && HOME_ID_RE.test(payload.roomId)) {
    return { roomId: payload.roomId, errors: [] };
  }
  return { roomId: null, errors: ['room-change.roomId is missing or invalid'] };
}
