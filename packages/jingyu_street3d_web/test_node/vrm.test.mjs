// node --test for the v1.5 VRM additions: web/src/vrm-model.js (references, fallback, GLB header),
// web/src/vrm-motion.js (programmatic idle/walk/sit/wave poses) and the bundled VRM fixture.
// These modules are pure, so no three.js or DOM is involved here; vrm.js itself is covered by the
// headless Edge render check in scripts/vrm-evidence.mjs.
import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import * as M from '../web/src/vrm-model.js';
import * as V from '../web/src/vrm-motion.js';
import * as P from '../web/src/protocol.js';

const BASE = 'https://appassets.androidplatform.net/web/index.html';

function glbHeader({ magic = 0x46546c67, version = 2, length = 20, declaredLength = length, jsonLength = 4, jsonType = 0x4e4f534a } = {}) {
  const bytes = new Uint8Array(length);
  const view = new DataView(bytes.buffer);
  view.setUint32(0, magic, true);
  view.setUint32(4, version, true);
  view.setUint32(8, declaredLength, true);
  view.setUint32(12, jsonLength, true);
  view.setUint32(16, jsonType, true);
  return bytes;
}

// Tiny helper: GLB JSON chunk of the bundled fixture, decoded without three.js.
function fixtureJson() {
  const bytes = readFileSync(new URL('../web/assets/vrm/default.glb', import.meta.url));
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const length = view.getUint32(12, true);
  return JSON.parse(bytes.subarray(20, 20 + length).toString('utf8'));
}

describe('vrm-model.js: GLB header and the bundled fixture', () => {
  test('accepts a well-formed GLB 2.0 header and rejects bad magic/version/length/json chunk', () => {
    assert.deepEqual(M.validateGlbHeader(glbHeader()), { ok: true });
    assert.equal(M.validateGlbHeader(glbHeader({ magic: 0x12345678 })).ok, false);
    assert.match(M.validateGlbHeader(glbHeader({ magic: 0 })).reason, /magic/);
    assert.match(M.validateGlbHeader(glbHeader({ version: 1 })).reason, /version/);
    assert.match(M.validateGlbHeader(glbHeader({ declaredLength: 24 })).reason, /length/);
    assert.match(M.validateGlbHeader(glbHeader({ jsonLength: 0 })).reason, /empty JSON/);
    assert.match(M.validateGlbHeader(glbHeader({ jsonLength: 400 })).reason, /past the end/);
    assert.match(M.validateGlbHeader(glbHeader({ jsonType: 0x4e4942 } )).reason, /first chunk is not JSON/);
    for (const bad of [null, 42, 'gltf', [], {}]) assert.equal(M.validateGlbHeader(bad).ok, false, String(bad));
  });

  test('the bundled default.glb is the redistributable Seed-san VRM 1.0 humanoid', () => {
    const bytes = readFileSync(new URL('../web/assets/vrm/default.glb', import.meta.url));
    assert.deepEqual(M.validateGlbHeader(bytes), { ok: true });
    const json = fixtureJson();
    assert.equal(json.asset.version, '2.0');
    assert.ok(json.extensionsUsed.includes('VRMC_vrm'));
    const vrm = json.extensions.VRMC_vrm;
    assert.equal(vrm.specVersion, '1.0');
    // Required humanoid bones for this page (vrm.js REQUIRED_BONES); the real model may carry more.
    for (const bone of [
      'hips', 'spine', 'head', 'leftUpperArm', 'leftLowerArm', 'leftHand', 'rightUpperArm',
      'rightLowerArm', 'rightHand', 'leftUpperLeg', 'leftLowerLeg', 'leftFoot', 'rightUpperLeg',
      'rightLowerLeg', 'rightFoot',
    ]) assert.ok(bone in vrm.humanoid.humanBones, `missing required bone: ${bone}`);
    // Redistribution gate: Seed-san must keep its licence flags so it stays bundleable and credited.
    assert.equal(vrm.meta.name, 'Seed-san');
    assert.equal(vrm.meta.licenseUrl, 'https://vrm.dev/licenses/1.0/');
    assert.equal(vrm.meta.allowRedistribution, true);
    assert.equal(vrm.meta.avatarPermission, 'everyone');
    assert.equal(vrm.meta.creditNotation, 'required');
    assert.equal(vrm.meta.authors[0], 'VirtualCast, Inc.');
  });
});

describe('vrm-model.js: embedded-resource URL policy', () => {
  test('blob:/data: object URLs created from embedded images are allowed', () => {
    for (const url of [
      'blob:http://127.0.0.1:55737/f580e328-c9d5-4e3a-ae17-bdf9c2f0f7d7',
      'blob:https://appassets.androidplatform.net/2092ba4c-d77e-49e3-9f3f-aa3f2c6ac9af',
      'data:image/png;base64,iVBORw0KGgo=',
    ]) {
      assert.equal(M.isEmbeddedVrmResource(url), true, url);
      assert.equal(M.allowEmbeddedVrmResource(url), url);
    }
  });

  test('every external scheme or path is rejected (regression: real textured VRM failed to parse)', () => {
    for (const url of [
      'http://127.0.0.1:55737/a.png',
      'https://example.com/a.png',
      'file:///sdcard/a.png',
      'ftp://example/a.png',
      './textures/a.png',
      '/sdcard/a.png',
      '../outside/a.png',
      '',
    ]) {
      assert.equal(M.isEmbeddedVrmResource(url), false, url);
      assert.throws(() => M.allowEmbeddedVrmResource(url), /external VRM resource is not allowed/);
    }
    // A blob: scheme cannot be smuggled as a prefix of an external URL, and vice versa.
    assert.equal(M.isEmbeddedVrmResource('http://blob:'), false);
    assert.throws(() => M.allowEmbeddedVrmResource('https://example.com/blob:x'), /external VRM resource/);
  });
});

describe('vrm-model.js: host model references', () => {
  const errorsOf = (value) => M.resolveModelRef(value, { baseUrl: BASE }).errors;

  test('defaults: VRM on, bundled model, no host reference', () => {
    assert.deepEqual(M.defaultVrmConfig(), { enabled: true, url: null, modelId: null });
    assert.deepEqual(M.readVrmConfig(undefined, { baseUrl: BASE }), { vrm: M.defaultVrmConfig(), errors: [] });
    assert.deepEqual(M.readVrmConfig(null, { baseUrl: BASE }), { vrm: M.defaultVrmConfig(), errors: [] });
  });

  test('accepts relative and absolute same-origin http(s) references, strips the hash', () => {
    const rel = M.readVrmConfig({ url: './assets/vrm/local.vrm', modelId: 'sha256_abc-DEF.1' }, { baseUrl: BASE });
    assert.deepEqual(rel.errors, []);
    assert.deepEqual(rel.vrm, { enabled: true, url: 'https://appassets.androidplatform.net/web/assets/vrm/local.vrm', modelId: 'sha256_abc-DEF.1' });
    const abs = M.readVrmConfig({ url: 'https://appassets.androidplatform.net/vrm/a.glb#x' }, { baseUrl: BASE });
    assert.deepEqual(abs.errors, []);
    assert.equal(abs.vrm.url, 'https://appassets.androidplatform.net/vrm/a.glb');
  });

  test('rejects cross-origin, non-http(s), credential and oversized references', () => {
    for (const url of [
      'https://example.com/a.vrm', '//evil.example/a.vrm', 'file:///sdcard/a.vrm',
      'data:application/octet-stream;base64,AAAA', 'javascript:alert(1)',
      'https://someone@appassets.androidplatform.net/a.vrm',
      'a'.repeat(M.MAX_MODEL_URL + 1), '', 42,
    ]) {
      const errors = errorsOf({ url });
      assert.ok(errors.length > 0, `rejected: ${String(url).slice(0, 40)}`);
      assert.equal(M.resolveModelRef({ url }, { baseUrl: BASE }).ref, null);
    }
    assert.match(errorsOf({ url: 'https://example.com/a.vrm' })[0], /page origin/);
  });

  test('modelId is optional but must be a bounded token; bad values are reported, not fatal', () => {
    assert.deepEqual(errorsOf({ url: './a.glb', modelId: 'ok-id_1.2' }), []);
    for (const modelId of ['', 'has space', 'a/b', 'x'.repeat(M.MAX_MODEL_ID + 1), 7]) {
      const r = M.readVrmConfig({ url: './a.glb', modelId }, { baseUrl: BASE });
      assert.ok(r.errors.length > 0, String(modelId));
      assert.equal(r.vrm.url, 'https://appassets.androidplatform.net/web/a.glb');
      assert.equal(r.vrm.modelId, null);
    }
  });

  test('enabled:false disables VRM; a malformed object keeps the documented defaults', () => {
    const off = M.readVrmConfig({ enabled: false }, { baseUrl: BASE });
    assert.deepEqual(off.vrm, { enabled: false, url: null, modelId: null });
    const bad = M.readVrmConfig('nope', { baseUrl: BASE });
    assert.deepEqual(bad.vrm, M.defaultVrmConfig());
    assert.deepEqual(bad.errors, ['hello-ack.config.vrm is not an object']);
    const badFlag = M.readVrmConfig({ enabled: 'yes' }, { baseUrl: BASE });
    assert.deepEqual(badFlag.vrm, M.defaultVrmConfig());
    assert.deepEqual(badFlag.errors, ['hello-ack.config.vrm.enabled must be a boolean']);
  });

  test('vrm-model messages use their own error prefix', () => {
    assert.deepEqual(M.readVrmModelMessage({ enabled: false }, { baseUrl: BASE }).errors, []);
    assert.deepEqual(M.readVrmModelMessage(5, { baseUrl: BASE }).errors, ['vrm-model is not an object']);
    assert.deepEqual(M.readVrmModelMessage({ url: 'https://evil.test/a.glb' }, { baseUrl: BASE }).errors,
      ['vrm-model.url must stay on the page origin']);
  });
});

describe('vrm-model.js: model choice and fallback', () => {
  const host = { enabled: true, url: 'https://appassets.androidplatform.net/vrm/me.vrm', modelId: 'me' };
  const defaultUrl = 'https://appassets.androidplatform.net/web/assets/vrm/default.glb';

  test('only self and own_ai use the host model; other residents use the bundled default', () => {
    assert.deepEqual(M.modelForRole('self', host), { source: 'host', url: host.url, modelId: 'me' });
    assert.deepEqual(M.modelForRole('own_ai', host), { source: 'host', url: host.url, modelId: 'me' });
    for (const role of ['friend', 'visitor', 'other']) {
      assert.deepEqual(M.modelForRole(role, host), { source: 'default', url: null, modelId: null }, role);
      assert.deepEqual(M.modelForRole(role, M.defaultVrmConfig()), { source: 'default', url: null, modelId: null }, role);
    }
    assert.equal(M.modelForRole('self', { enabled: false }), null);
  });

  test('fallback chain: host model then bundled default; disabled has no chain', () => {
    assert.deepEqual(M.fallbackChain(host, defaultUrl), [
      { source: 'host', url: host.url, modelId: 'me' },
      { source: 'default', url: defaultUrl, modelId: null },
    ]);
    assert.deepEqual(M.fallbackChain(M.defaultVrmConfig(), defaultUrl), [{ source: 'default', url: defaultUrl, modelId: null }]);
    assert.deepEqual(M.fallbackChain({ enabled: false }, defaultUrl), []);
  });
});

describe('vrm-model.js: page status payloads', () => {
  test('status payload is bounded, hides unknown states and never carries the model URL', () => {
    assert.deepEqual(M.vrmStatusPayload({ state: 'ready', source: 'host', modelId: 'me', instances: 3 }),
      { state: 'ready', source: 'host', modelId: 'me', instances: 3 });
    assert.deepEqual(M.vrmStatusPayload({ state: 'nope', source: 'nope', modelId: 'bad id', instances: -2 }),
      { state: 'fallback', source: null, modelId: null, instances: 0 });
    const withReason = M.vrmStatusPayload({ state: 'fallback', reason: 'x'.repeat(M.MAX_STATUS_REASON + 50) });
    assert.equal(withReason.reason.length, M.MAX_STATUS_REASON);
    assert.equal('url' in M.vrmStatusPayload({ state: 'ready' }), false);
  });

  test('stats payload omits VRM when disabled and clamps the instance count', () => {
    assert.equal(M.vrmStatsPayload({ state: 'disabled', instances: 8 }), null);
    assert.deepEqual(M.vrmStatsPayload({ state: 'ready', instances: 8 }), { state: 'ready', instances: 8 });
    assert.deepEqual(M.vrmStatsPayload({ state: 'weird', instances: 2 }), { state: 'fallback', instances: 2 });
    assert.deepEqual(M.vrmStatsPayload({ state: 'ready', instances: 'many' }), { state: 'ready', instances: 0 });
  });
});

describe('protocol.js VRM wiring (v1.5+, protocol is now v1.6)', () => {
  test('hello advertises the vrm cap and the three-vrm version; major stays 1', () => {
    assert.match(P.PROTOCOL_VERSION, /^1\.[5-9]$/);
    assert.ok(P.CAPS.includes('vrm'));
    assert.ok(P.PAGE_TYPES.includes('vrm'));
    assert.ok(P.HOST_TYPES.includes('vrm-model'));
    assert.deepEqual(P.helloPayload({ webgl: 2 }).renderer, { three: 'r160', vrm: '3.4.3', webgl: 2 });
    assert.ok(P.helloPayload().caps.includes('vrm'));
  });

  test('hello-ack.config.vrm is validated and defaults to the bundled model', () => {
    const plain = P.validateHelloAck({ v: '1.5', config: {} });
    assert.deepEqual(plain.config.vrm, { enabled: true, url: null, modelId: null });
    assert.deepEqual(plain.errors, []);
    const off = P.validateHelloAck({ v: '1.5', config: { vrm: { enabled: false } } });
    assert.deepEqual(off.config.vrm, { enabled: false, url: null, modelId: null });
    const bad = P.validateHelloAck({ v: '1.5', config: { vrm: { url: 'https://evil.test/a.vrm' } } }, { baseUrl: BASE });
    assert.equal(bad.config.vrm.url, null);
    assert.deepEqual(bad.errors, ['hello-ack.config.vrm.url must stay on the page origin']);
    const local = P.validateHelloAck({ v: '1.5', config: { vrm: { url: './assets/vrm/me.vrm', modelId: 'me' } } }, { baseUrl: BASE });
    assert.deepEqual(local.config.vrm, { enabled: true, url: 'https://appassets.androidplatform.net/web/assets/vrm/me.vrm', modelId: 'me' });
  });

  test('the optional vrm-model message and optional stats.vrm carry through', () => {
    assert.deepEqual(P.validateVrmModel({ enabled: true, url: './assets/vrm/a.glb' }, { baseUrl: BASE }),
      { vrm: { enabled: true, url: 'https://appassets.androidplatform.net/web/assets/vrm/a.glb', modelId: null }, errors: [] });
    const stats = P.statsPayload({ fps: 30, calls: 10, vrm: { state: 'ready', instances: 8 } });
    assert.deepEqual(stats.vrm, { state: 'ready', instances: 8 });
    assert.equal('vrm' in P.statsPayload({ fps: 1 }), false);
  });

  test('the VRM page -> host status message is listed with the page types and has a valid example', () => {
    const spec = readFileSync(new URL('../PROTOCOL.md', import.meta.url), 'utf8');
    assert.match(spec, /# jingyu_street3d_web 桥接协议 v1\.[5-9]/);
    const s4 = spec.split(/^## /m).find((part) => part.startsWith('4.'));
    assert.ok(s4.includes('`vrm`'));
    const s5 = spec.split(/^## /m).find((part) => part.startsWith('5.'));
    assert.ok(s5.includes('`vrm-model`'));
    const block = /```json\r?\n([\s\S]*?)```/.exec(spec.split(/^## /m).find((part) => part.startsWith('8.')))[1];
    const example = block.split(/\r?\n/).filter((l) => l.trim()).map((l) => JSON.parse(l)).find((e) => e.type === 'vrm');
    assert.deepEqual(example.payload, M.vrmStatusPayload(example.payload));
    const helloAck = P.validateHelloAck(JSON.parse(block.split(/\r?\n/).find((l) => l.includes('"hello-ack"'))).payload);
    assert.equal(helloAck.compatible, true);
    assert.equal(helloAck.config.vrm.enabled, true);
  });
});

describe('vrm-motion.js: semantic motions', () => {
  const bone = (pose, name) => pose.bones[name] ?? [0, 0, 0];
  const near = (a, b, msg, eps = 1e-9) => assert.ok(Math.abs(a - b) < eps, `${msg}: ${a} != ${b}`);

  test('targetMotion maps the presence enum and the host aliases', () => {
    assert.equal(V.targetMotion('walk'), 'walk');
    assert.equal(V.targetMotion('wave'), 'wave');
    for (const m of ['sit', 'rest', 'sleep', 'lie']) assert.equal(V.targetMotion(m), 'sit', m);
    for (const m of ['greet', 'talk', 'chat']) assert.equal(V.targetMotion(m), 'wave', m);
    for (const m of ['reach', 'carry', 'release']) assert.equal(V.targetMotion(m), m, m);
    for (const m of ['idle', 'unknown', '', undefined, null]) assert.equal(V.targetMotion(m), 'idle', String(m));
  });

  test('W5 reach/carry/release are programmatic static poses without clips or root motion', () => {
    const reach = V.poseFor('reach');
    const carry = V.poseFor('carry');
    const release = V.poseFor('release');
    assert.ok(bone(reach, 'leftUpperArm')[0] < -1 && bone(reach, 'rightUpperArm')[0] < -1, 'reach raises both arms forward');
    assert.ok(bone(carry, 'leftLowerArm')[0] < -0.8 && bone(carry, 'rightLowerArm')[0] < -0.8, 'carry bends both elbows');
    assert.ok(bone(release, 'spine')[0] > bone(reach, 'spine')[0], 'release leans toward the landing');
    for (const pose of [reach, carry, release]) assert.equal(pose.hipsDrop, 0, 'no root motion');
    const state = V.createPoseState();
    let last = null;
    for (let i = 0; i < 60; i += 1) last = V.stepPose(state, { motion: 'carry', dt: 1 / 30 });
    assert.equal(last.busy, false, 'carry settles to a still pose so an idle held frame does not redraw');
    assert.equal(last.target, 'carry');
  });

  test('idle lowers both arms and keeps the hips at rest', () => {
    const pose = V.poseFor('idle');
    assert.ok(bone(pose, 'leftUpperArm')[2] < -1, 'left arm down');
    assert.ok(bone(pose, 'rightUpperArm')[2] > 1, 'right arm down');
    near(pose.hipsDrop, 0, 'hips drop');
    assert.ok(Math.abs(bone(pose, 'spine')[0]) < 0.1);
  });

  test('walk swings legs and arms in opposition and bobs the hips', () => {
    const forward = V.poseFor('walk', Math.PI / 2);
    assert.ok(bone(forward, 'leftUpperLeg')[0] < 0, 'left leg forward');
    assert.ok(bone(forward, 'rightUpperLeg')[0] > 0, 'right leg back');
    assert.ok(bone(forward, 'leftUpperArm')[0] > 0, 'left arm back');
    assert.ok(bone(forward, 'rightUpperArm')[0] < 0, 'right arm forward');
    assert.ok(forward.hipsDrop > 0, 'walk bob');
    const back = V.poseFor('walk', -Math.PI / 2);
    assert.ok(bone(back, 'leftUpperLeg')[0] > 0, 'left leg back');
    assert.ok(bone(back, 'rightUpperLeg')[0] < 0, 'right leg forward');
    assert.ok(bone(back, 'leftLowerLeg')[0] > 0.5, 'left knee bends on the return stride');
  });

  test('sit drops the hips and bends both knees ~90 degrees', () => {
    const pose = V.poseFor('sit');
    near(pose.hipsDrop, V.HIPS_DROP_SIT, 'hips drop');
    for (const side of ['left', 'right']) {
      assert.ok(bone(pose, `${side}UpperLeg`)[0] < -1.3, `${side} thigh forward`);
      assert.ok(bone(pose, `${side}LowerLeg`)[0] > 1.3, `${side} shin down`);
    }
  });

  test('wave raises the right arm and moves the forearm/hand with the phase', () => {
    const a = V.poseFor('wave', 0);
    const b = V.poseFor('wave', Math.PI / 2);
    assert.ok(bone(a, 'rightUpperArm')[2] < -1.8, 'right arm raised');
    assert.ok(bone(a, 'leftUpperArm')[2] < -1, 'left arm stays down');
    assert.notEqual(bone(a, 'rightLowerArm')[0], bone(b, 'rightLowerArm')[0]);
    assert.notEqual(bone(a, 'rightHand')[1], bone(b, 'rightHand')[1]);
  });

  test('blendPose moves every driven bone (including extras) back toward rest', () => {
    const wave = V.poseFor('wave', 1);
    const idle = V.poseFor('idle');
    const half = V.blendPose(wave, idle, 0.5);
    assert.ok(Math.abs(bone(half, 'rightUpperArm')[2]) < Math.abs(bone(wave, 'rightUpperArm')[2]));
    assert.ok(Math.abs(bone(half, 'rightHand')[1]) > 0, 'extra bone is still blended, not snapped');
    const end = V.blendPose(wave, idle, 1);
    for (let i = 0; i < 3; i += 1) near(bone(end, 'rightUpperArm')[i], bone(idle, 'rightUpperArm')[i], 'right arm at k=1');
    assert.equal(bone(end, 'rightHand')[1], 0);
    assert.ok(V.poseDistance(wave, idle) > 1);
    assert.equal(V.poseDistance(idle, idle), 0);
  });

  test('stepPose: walk and wave are busy, idle and sit settle to a still pose', () => {
    const walk = V.createPoseState();
    for (let i = 0; i < 3; i += 1) {
      const r = V.stepPose(walk, { motion: 'walk', speed: 1.5, dt: 1 / 30 });
      assert.equal(r.busy, true);
      assert.equal(r.target, 'walk');
    }
    assert.ok(walk.phase > 0);

    const idle = V.createPoseState();
    const first = V.stepPose(idle, { motion: 'walk', speed: 1.5, dt: 1 / 30 });
    assert.equal(first.busy, true);
    let settled = null;
    for (let i = 0; i < 60; i += 1) {
      const r = V.stepPose(idle, { motion: 'idle', dt: 1 / 30 });
      if (!r.busy) { settled = i; break; }
    }
    assert.ok(settled !== null && settled < 30, `settled after ${settled} frames`);
    const sit = V.createPoseState();
    for (let i = 0; i < 60; i += 1) {
      const r = V.stepPose(sit, { motion: 'sit', dt: 1 / 30 });
      if (!r.busy) break;
    }
    assert.equal(V.poseDistance(sit.pose, V.poseFor('sit')) < V.SETTLE_EPSILON, true);
    const wave = V.createPoseState();
    assert.equal(V.stepPose(wave, { motion: 'wave', dt: 1 / 30 }).busy, true);
  });

  test('stepPose clamps dt and speed and tolerates missing/NaN input', () => {
    const state = V.createPoseState();
    V.stepPose(state, { motion: 'walk', speed: 100, dt: 10 });
    assert.ok(Number.isFinite(state.phase));
    V.stepPose(state);
    V.stepPose(state, { motion: null, speed: NaN, dt: NaN });
    assert.ok(Number.isFinite(state.phase));
    const frame = V.stepPose(V.createPoseState(), { motion: 'walk', speed: 0, dt: 0 });
    assert.equal(frame.busy, true);
  });
});