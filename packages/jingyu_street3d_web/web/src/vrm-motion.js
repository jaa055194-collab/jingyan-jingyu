// Programmatic VRM locomotion for the 3D street (plan v2.1 section 9.2). Pure module: it has no
// three.js import, so node --test drives it directly; vrm.js applies the result to the normalized
// humanoid bones of a VRM instance.
//
// Four semantic motions match the host's presence enum (idle / walk / sit / wave). The page has no
// licensed VRMA clip in this package, so every pose is generated here; there is no animation asset
// to license. Rotations are Euler XYZ radians in the normalized humanoid space that three-vrm
// defines: +x is the character's left, +y up, +z forward (the same convention as the page's world
// space). The runtime writes them into the normalized bone nodes and lets three-vrm translate them
// back into model-specific raw bone rotations.
//
// On-demand rendering: idle and sit are still poses, so an idle street draws no frames. Only walk
// and wave animate continuously; a pose change blends for about a fifth of a second.

export const BLEND_SECONDS = 0.22;
export const WALK_RAD_PER_SECOND = 2.4;
export const WALK_RAD_PER_METRE = 2.8;
export const WAVE_RAD_PER_SECOND = 7;
export const MAX_STEP_SECONDS = 0.1;
export const SETTLE_EPSILON = 0.002;
export const HIPS_DROP_SIT = 0.42;

// Normalized humanoid bones this package drives; vrm.js resets every other driven bone to rest.
export const POSE_BONES = Object.freeze([
  'spine', 'head',
  'leftUpperArm', 'leftLowerArm', 'rightUpperArm', 'rightLowerArm',
  'leftUpperLeg', 'leftLowerLeg', 'rightUpperLeg', 'rightLowerLeg',
]);

const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v));
const lerp = (a, b, k) => a + (b - a) * k;

/** Presence `motion` (PROTOCOL.md section 5) plus the host's rest/sleep/greet aliases. */
export function targetMotion(motion) {
  switch (motion) {
    case 'walk': return 'walk';
    case 'sit':
    case 'rest':
    case 'sleep':
    case 'lie': return 'sit';
    case 'wave':
    case 'greet':
    case 'talk':
    case 'chat': return 'wave';
    // W5 fixed-action programmatic poses (not presence enum values).
    case 'reach':
    case 'carry':
    case 'release': return motion;
    default: return 'idle';
  }
}

function pose(bones = {}, hipsDrop = 0) {
  const out = {};
  for (const [name, [x = 0, y = 0, z = 0]] of Object.entries(bones)) out[name] = [x, y, z];
  return { hipsDrop, bones: out };
}

/** Lowered arms: left arm rests along +x before lowering, right arm along -x. */
function idlePose() {
  return pose({
    spine: [0.03, 0, 0],
    head: [0.02, 0, 0],
    leftUpperArm: [0.02, 0, -1.15],
    leftLowerArm: [-0.18, 0, 0],
    rightUpperArm: [0.02, 0, 1.15],
    rightLowerArm: [-0.18, 0, 0],
  });
}

function sitPose() {
  return pose({
    spine: [0.12, 0, 0],
    head: [0.05, 0, 0],
    leftUpperArm: [-0.35, 0, -1.05],
    leftLowerArm: [-0.75, 0, 0],
    rightUpperArm: [-0.35, 0, 1.05],
    rightLowerArm: [-0.75, 0, 0],
    leftUpperLeg: [-1.45, 0, 0],
    leftLowerLeg: [1.45, 0, 0],
    leftFoot: [0.1, 0, 0],
    rightUpperLeg: [-1.45, 0, 0],
    rightLowerLeg: [1.45, 0, 0],
    rightFoot: [0.1, 0, 0],
  }, HIPS_DROP_SIT);
}

function walkPose(phase) {
  const swing = Math.sin(phase);
  const bend = Math.max(0, swing);
  const bendOther = Math.max(0, -swing);
  return pose({
    spine: [0.08, 0, 0],
    head: [-0.04, 0, 0],
    // Euler XYZ applies x last, so the arm is first lowered by z and then swung by x.
    leftUpperArm: [swing * 0.5, 0, -1.15],
    leftLowerArm: [-0.18 - bendOther * 0.35, 0, 0],
    rightUpperArm: [-swing * 0.5, 0, 1.15],
    rightLowerArm: [-0.18 - bend * 0.35, 0, 0],
    leftUpperLeg: [-swing * 0.55, 0, 0],
    leftLowerLeg: [bendOther * 0.75 + 0.04, 0, 0],
    leftFoot: [-bendOther * 0.25, 0, 0],
    rightUpperLeg: [swing * 0.55, 0, 0],
    rightLowerLeg: [bend * 0.75 + 0.04, 0, 0],
    rightFoot: [-bend * 0.25, 0, 0],
  }, 0.025 * Math.abs(swing));
}

function wavePose(phase) {
  const wave = Math.sin(phase);
  return pose({
    spine: [0.03, 0, 0],
    head: [0.02, 0, 0],
    leftUpperArm: [0.02, 0, -1.15],
    leftLowerArm: [-0.18, 0, 0],
    rightUpperArm: [-0.1, 0, -2.0],
    rightLowerArm: [-0.15 + wave * 0.35, 0, 0.1],
    rightHand: [0, wave * 0.3, 0],
  });
}

function reachPose() {
  return pose({
    spine: [0.08, 0, 0],
    head: [0.04, 0, 0],
    leftUpperArm: [-1.35, 0, -0.3],
    leftLowerArm: [-0.15, 0, 0],
    rightUpperArm: [-1.35, 0, 0.3],
    rightLowerArm: [-0.15, 0, 0],
  });
}

function carryPose() {
  return pose({
    spine: [0.04, 0, 0],
    head: [0.06, 0, 0],
    leftUpperArm: [-0.9, 0, -0.35],
    leftLowerArm: [-1.05, 0, 0],
    rightUpperArm: [-0.9, 0, 0.35],
    rightLowerArm: [-1.05, 0, 0],
  });
}

function releasePose() {
  return pose({
    spine: [0.26, 0, 0],
    head: [0.12, 0, 0],
    leftUpperArm: [-1.1, 0, -0.2],
    leftLowerArm: [-0.3, 0, 0],
    rightUpperArm: [-1.1, 0, 0.2],
    rightLowerArm: [-0.3, 0, 0],
    leftUpperLeg: [-0.18, 0, 0],
    rightUpperLeg: [0.08, 0, 0],
  });
}

/** Pose for a semantic motion at a phase in radians (walk stride or wave cycle). */
export function poseFor(motion, phase = 0) {
  switch (targetMotion(motion)) {
    case 'walk': return walkPose(phase);
    case 'sit': return sitPose();
    case 'wave': return wavePose(phase);
    case 'reach': return reachPose();
    case 'carry': return carryPose();
    case 'release': return releasePose();
    default: return idlePose();
  }
}

function rotationOf(poseValue, name) {
  return poseValue.bones[name] ?? [0, 0, 0];
}

/** Linear blend between two poses; bones that only one side drives blend toward rest. */
export function blendPose(from, to, k) {
  const t = clamp(Number.isFinite(k) ? k : 0, 0, 1);
  const bones = {};
  const names = new Set([...POSE_BONES, ...Object.keys(from.bones ?? {}), ...Object.keys(to.bones ?? {})]);
  for (const name of names) {
    const a = rotationOf(from, name);
    const b = rotationOf(to, name);
    bones[name] = [lerp(a[0], b[0], t), lerp(a[1], b[1], t), lerp(a[2], b[2], t)];
  }
  return { hipsDrop: lerp(from.hipsDrop ?? 0, to.hipsDrop ?? 0, t), bones };
}

/** Largest per-bone angle difference, in radians; used to decide when a blend has settled. */
export function poseDistance(a, b) {
  let worst = Math.abs((a.hipsDrop ?? 0) - (b.hipsDrop ?? 0));
  const names = new Set([...Object.keys(a.bones ?? {}), ...Object.keys(b.bones ?? {})]);
  for (const name of names) {
    const av = a.bones?.[name] ?? [0, 0, 0];
    const bv = b.bones?.[name] ?? [0, 0, 0];
    for (let i = 0; i < 3; i += 1) worst = Math.max(worst, Math.abs(av[i] - bv[i]));
  }
  return worst;
}

export function createPoseState() {
  const base = poseFor('idle');
  return { motion: 'idle', phase: 0, pose: base };
}

/**
 * Advances one actor's pose by dt seconds. The state object is updated in place; the returned
 * `busy` is true while the actor still needs frames (walking, waving or blending).
 * speed is metres per second and only matters for walk.
 */
export function stepPose(state, { motion = 'idle', speed = 0, dt = 0 } = {}) {
  const target = targetMotion(motion);
  const step = clamp(Number.isFinite(dt) ? dt : 0, 0, MAX_STEP_SECONDS);
  const metres = Number.isFinite(speed) ? clamp(speed, 0, 6) : 0;
  const rate = target === 'walk' ? WALK_RAD_PER_SECOND + metres * WALK_RAD_PER_METRE
    : target === 'wave' ? WAVE_RAD_PER_SECOND : 0;
  state.phase = (state.phase + rate * step) % (Math.PI * 2);
  state.motion = target;
  const wanted = poseFor(target, state.phase);
  const k = step > 0 ? 1 - Math.exp(-step / (BLEND_SECONDS / 3)) : 0;
  state.pose = blendPose(state.pose, wanted, k);
  const moving = target === 'walk' || target === 'wave';
  const busy = moving || poseDistance(state.pose, wanted) > SETTLE_EPSILON;
  return { pose: state.pose, target, busy };
}