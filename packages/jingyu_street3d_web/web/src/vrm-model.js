// VRM model-references and fallback policy for the 3D street page (PROTOCOL.md v1.5).
// Pure module: no DOM and no three.js, so node --test imports it directly.
//
// The bridge never carries model bytes. A host may only hand the page a reference to a model that
// already lives on the device, and the page only accepts same-origin http(s) URLs: the bundled
// default model, or a file the host has put next to the page in the app asset origin.
//
// Fallback chain (plan v2.1 section 8.2/9.1): host model -> bundled default model -> procedural
// chibi (the chibi itself stays in actor.js and needs no decision here).

export const VRM_STATES = Object.freeze(['disabled', 'loading', 'ready', 'fallback']);
export const VRM_SOURCES = Object.freeze(['default', 'host']);
export const MAX_MODEL_URL = 512;
export const MAX_MODEL_ID = 128;
export const MAX_STATUS_REASON = 160;
export const MAX_MODEL_BYTES = 128 * 1024 * 1024;
export const LOCAL_ROLES = Object.freeze(['self', 'own_ai']);
export const DEFAULT_BASE_URL = 'https://appassets.androidplatform.net/web/index.html';
const MODEL_ID_RE = /^[A-Za-z0-9._-]{1,128}$/;
const GLB_MAGIC = 0x46546c67; // 'glTF'
const GLB_VERSION = 2;
const GLB_JSON_CHUNK = 0x4e4f534a; // 'JSON'

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const has = (o, k) => o[k] !== undefined && o[k] !== null;

/**
 * Checks the GLB 2.0 container before three.js parses it: magic, version, declared length, a JSON
 * chunk that fits, and the size budget. Returns { ok: true } or { ok: false, reason }.
 */
export function validateGlbHeader(bytes) {
  let view;
  let length;
  try {
    if (bytes instanceof ArrayBuffer) { view = new DataView(bytes); length = bytes.byteLength; }
    else if (ArrayBuffer.isView(bytes)) { view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength); length = bytes.byteLength; }
    else return { ok: false, reason: 'model bytes are not an ArrayBuffer' };
  } catch {
    return { ok: false, reason: 'model bytes are unreadable' };
  }
  if (length < 20) return { ok: false, reason: 'file is shorter than a GLB header' };
  if (length > MAX_MODEL_BYTES) return { ok: false, reason: `file is larger than ${MAX_MODEL_BYTES} bytes` };
  if (view.getUint32(0, true) !== GLB_MAGIC) return { ok: false, reason: 'not a GLB 2.0 container (magic)' };
  if (view.getUint32(4, true) !== GLB_VERSION) return { ok: false, reason: 'not a GLB 2.0 container (version)' };
  if (view.getUint32(8, true) !== length) return { ok: false, reason: 'GLB length does not match the file size' };
  if (view.getUint32(12, true) === 0) return { ok: false, reason: 'GLB has an empty JSON chunk' };
  if (16 + view.getUint32(12, true) > length) return { ok: false, reason: 'GLB JSON chunk runs past the end of the file' };
  if (view.getUint32(16, true) !== GLB_JSON_CHUNK) return { ok: false, reason: 'GLB first chunk is not JSON' };
  return { ok: true };
}

/**
 * three.js decodes images embedded in a GLB through in-memory `blob:` object URLs (and inline
 * `data:` URLs), not the network. Only those are allowed; every other URL — http(s), file:,
 * ftp:, a path on disk or a traversal — is an external resource and must be rejected. Keeping
 * blob:/data: blocked was what made real textured VRMs fail to parse before the fix.
 */
export function isEmbeddedVrmResource(value) {
  return /^(blob:|data:)/i.test(String(value ?? ''));
}

/** GLTFLoader.setURLModifier for VRM loads: returns url when embedded, throws otherwise. */
export function allowEmbeddedVrmResource(value) {
  const url = String(value);
  if (!isEmbeddedVrmResource(url)) {
    throw new Error(`external VRM resource is not allowed: ${url.slice(0, 80)}`);
  }
  return url;
}

/** Host defaults: VRM on, bundled default model, no host model. */
export function defaultVrmConfig() {
  return { enabled: true, url: null, modelId: null };
}

function clip(s, max) {
  const text = String(s ?? '').replace(/[\u0000-\u001f\u007f]/g, ' ').trim();
  return text.length > max ? text.slice(0, max) : text;
}

// 'https://appassets.androidplatform.net/web/index.html' -> origin with a trailing slash.
function originOf(baseUrl) {
  try { return new URL(baseUrl).origin; } catch { return null; }
}

/**
 * Reads one optional VRM reference {url, modelId} against the page's own origin.
 * Returns { ref, errors }: ref is null when the object names no model. Rejections never throw:
 * the caller reports the errors and keeps the current/default model.
 */
export function resolveModelRef(value, { baseUrl = DEFAULT_BASE_URL, at = 'vrm' } = {}) {
  const errors = [];
  if (!isObj(value)) return { ref: null, errors: [`${at} is not an object`] };
  const ref = { url: null, modelId: null };
  if (has(value, 'url')) {
    if (typeof value.url !== 'string' || value.url.trim() === '' || value.url.length > MAX_MODEL_URL) {
      errors.push(`${at}.url must be a non-empty string of at most ${MAX_MODEL_URL} characters`);
    } else {
      const origin = originOf(baseUrl);
      let parsed = null;
      try { parsed = new URL(value.url, baseUrl); } catch { parsed = null; }
      if (!parsed || (parsed.protocol !== 'https:' && parsed.protocol !== 'http:')) {
        errors.push(`${at}.url must be an http(s) URL`);
      } else if (origin === null || parsed.origin !== origin) {
        errors.push(`${at}.url must stay on the page origin`);
      } else if (parsed.username || parsed.password) {
        errors.push(`${at}.url must not carry credentials`);
      } else {
        parsed.hash = '';
        ref.url = parsed.href;
      }
    }
  }
  if (has(value, 'modelId')) {
    if (typeof value.modelId !== 'string' || !MODEL_ID_RE.test(value.modelId)) {
      errors.push(`${at}.modelId must match ${MODEL_ID_RE}`);
    } else {
      ref.modelId = value.modelId;
    }
  }
  return { ref: ref.url === null ? null : ref, errors };
}

/** hello-ack.config.vrm (optional) -> { vrm, errors }. Absent means the documented defaults. */
export function readVrmConfig(raw, { baseUrl = DEFAULT_BASE_URL, at = 'hello-ack.config.vrm' } = {}) {
  const config = defaultVrmConfig();
  if (raw === undefined || raw === null) return { vrm: config, errors: [] };
  if (!isObj(raw)) return { vrm: config, errors: [`${at} is not an object`] };
  const errors = [];
  if (has(raw, 'enabled')) {
    if (typeof raw.enabled === 'boolean') config.enabled = raw.enabled;
    else errors.push(`${at}.enabled must be a boolean`);
  }
  const { ref, errors: refErrors } = resolveModelRef(raw, { baseUrl, at });
  errors.push(...refErrors);
  if (ref) {
    config.url = ref.url;
    config.modelId = ref.modelId;
  }
  return { vrm: config, errors };
}

/** The optional host -> page `vrm-model` message has the same shape as the hello-ack object. */
export function readVrmModelMessage(raw, { baseUrl = DEFAULT_BASE_URL } = {}) {
  return readVrmConfig(raw, { baseUrl, at: 'vrm-model' });
}

/**
 * Model source for a resident: the locally chosen model only drives the device's own residents
 * (self / own_ai); everyone else uses the bundled default model, so no other device's model is
 * ever downloaded (plan v2.1 section 9.1). Returns null when VRM is disabled (chibi fallback).
 */
export function modelForRole(role, config) {
  const c = config ?? defaultVrmConfig();
  if (!c.enabled) return null;
  if (LOCAL_ROLES.includes(role) && c.url) return { source: 'host', url: c.url, modelId: c.modelId ?? null };
  return { source: 'default', url: null, modelId: null };
}

/** Ordered local model candidates for a host reference: host model first, bundled default second. */
export function fallbackChain(config, defaultUrl) {
  const c = config ?? defaultVrmConfig();
  if (!c.enabled) return [];
  const chain = [];
  if (c.url) chain.push({ source: 'host', url: c.url, modelId: c.modelId ?? null });
  chain.push({ source: 'default', url: defaultUrl, modelId: null });
  return chain;
}

/** Optional status page -> host: bounded, never carries the model URL or bytes. */
export function vrmStatusPayload({ state = 'loading', source = null, modelId = null, instances = 0, reason = null } = {}) {
  const payload = {
    state: VRM_STATES.includes(state) ? state : 'fallback',
    source: VRM_SOURCES.includes(source) ? source : null,
    modelId: typeof modelId === 'string' && MODEL_ID_RE.test(modelId) ? modelId : null,
    instances: Number.isInteger(instances) ? Math.max(0, Math.min(instances, 64)) : 0,
  };
  if (reason !== null && reason !== undefined && String(reason) !== '') payload.reason = clip(reason, MAX_STATUS_REASON);
  return payload;
}

/** Optional stats.vrm: {state, instances}; null when VRM is off so old hosts see the old shape. */
export function vrmStatsPayload({ state = 'disabled', instances = 0 } = {}) {
  if (state === 'disabled') return null;
  return { state: VRM_STATES.includes(state) ? state : 'fallback', instances: Number.isInteger(instances) ? Math.max(0, instances) : 0 };
}