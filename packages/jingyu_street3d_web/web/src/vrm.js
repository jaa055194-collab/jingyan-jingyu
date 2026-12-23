// VRM residents for the 3D street page (plan v2.1 section 9; PROTOCOL.md v1.5).
//
// The bundled default model (web/assets/vrm/default.glb, the redistributable Seed-san VRM 1.0 by
// VirtualCast, Inc. under VRM Public License 1.0; creditNotation=required) is fetched once and
// parsed with the vendored three-vrm 3.4.3. Every extra resident is a
// SkeletonUtils-style scene clone with a freshly built VRMHumanoid, so geometry, materials and
// textures are shared between all of them (plan v2.1 section 9.2) and instances can be created
// synchronously after the first parse.
//
// A host may point the page at a model stored on the device instead (hello-ack.config.vrm or the
// optional vrm-model message); only same-origin http(s) references are accepted, model bytes never
// cross the bridge, and a broken host model falls back to the bundled default and then to the
// procedural chibi that main.js keeps as the last resort.
//
// Remote residents (everyone who is not self/own_ai) get no outline, no real-time shadow and no
// springbone simulation, and are skipped entirely while off screen; self/own_ai run the full
// three-vrm update. The page keeps its on-demand renderer: idle and sit are still poses, walk and
// wave animate at the page's 30 fps cap. Nothing here loads or plays audio.
import * as THREE from 'three';
import { ResidentModels } from './resident-models.js';
import { GLTFLoader } from '../vendor/vrm/loaders/GLTFLoader.js';
import { VRMHumanoid, VRMLoaderPlugin, VRMUtils } from '../vendor/vrm/three-vrm.module.js';
import { makeBlobShadow, paletteFor } from './actor.js';
import { makeLabel } from './label.js';
import { createPoseState, POSE_BONES, stepPose } from './vrm-motion.js';
import {
  allowEmbeddedVrmResource, fallbackChain, LOCAL_ROLES, modelForRole, validateGlbHeader,
  vrmStatsPayload,
} from './vrm-model.js';

// Default VRM: a local asset next to the page, resolved from this module so the package is relocatable.
export const DEFAULT_VRM_URL = new URL('../assets/vrm/default.glb', import.meta.url).href;
export const VRM_AVATAR_HEIGHT = 1.72; // metres, feet to the top of the model's rest bounding box
export const VRM_LABEL_GAP = 0.24;
export const REMOTE_SPRING_HZ = 15;
export const LOCAL_SPRING_HZ = 30;
export const REMOTE_SHADOW_SCALE = Object.freeze({ width: 1.05, depth: 0.72 });

// three-vrm requires these bones for a humanoid; a clone that loses one is not usable.
const REQUIRED_BONES = Object.freeze([
  'hips', 'spine', 'head',
  'leftUpperArm', 'leftLowerArm', 'leftHand', 'rightUpperArm', 'rightLowerArm', 'rightHand',
  'leftUpperLeg', 'leftLowerLeg', 'leftFoot', 'rightUpperLeg', 'rightLowerLeg', 'rightFoot',
]);
const ZERO = Object.freeze([0, 0, 0]);
const WALK_SPEED_MIN = 0.05;
const TELEPORT_STEP = 2.5;
const TURN_RATE = 10;

function errorText(e) {
  return e && typeof e.message === 'string' ? e.message : String(e);
}

function parallelTraverse(a, b, callback) {
  callback(a, b);
  for (let i = 0; i < a.children.length; i += 1) parallelTraverse(a.children[i], b.children[i], callback);
}

/**
 * Deep-clones a VRM scene and rewires every SkinnedMesh to the cloned bones. This is the clone
 * logic of three.js examples/jsm/utils/SkeletonUtils.js (MIT, see CREDITS.md): Object3D.clone()
 * alone would leave the clone pointing at the original skeleton.
 */
export function cloneSkinnedScene(source) {
  const sourceLookup = new Map();
  const cloneLookup = new Map();
  const clone = source.clone(true);
  parallelTraverse(source, clone, (sourceNode, clonedNode) => {
    sourceLookup.set(clonedNode, sourceNode);
    cloneLookup.set(sourceNode, clonedNode);
  });
  clone.traverse((node) => {
    if (!node.isSkinnedMesh) return;
    const sourceMesh = sourceLookup.get(node);
    if (!sourceMesh) return;
    node.bindMode = sourceMesh.bindMode;
    node.bindMatrix.copy(sourceMesh.bindMatrix);
    node.bindMatrixInverse.copy(sourceMesh.bindMatrixInverse);
    node.skeleton = sourceMesh.skeleton.clone();
    node.skeleton.bones = sourceMesh.skeleton.bones.map((bone) => cloneLookup.get(bone));
    node.bind(node.skeleton, node.bindMatrix);
  });
  return { clone, cloneLookup };
}

// Builds a usable humanoid for a cloned VRM scene: the clone carries the source normalized rig,
// which is removed and replaced by a fresh VRMHumanoid whose rest pose comes from the clone.
// template.boneNodes maps each human bone of the parsed VRM to the matching node in the prototype
// scene, which is the deepest source that is never posed.
function humanoidForClone(template) {
  const { clone, cloneLookup } = cloneSkinnedScene(template.prototype);
  const oldRig = clone.getObjectByName('VRMHumanoidRig');
  if (oldRig) oldRig.removeFromParent();
  const humanBones = {};
  for (const [name, prototypeNode] of Object.entries(template.boneNodes)) {
    const cloned = cloneLookup.get(prototypeNode);
    if (cloned) humanBones[name] = { node: cloned };
  }
  const missing = REQUIRED_BONES.filter((name) => !humanBones[name]);
  if (missing.length > 0) throw new Error(`cloned VRM lost required bones: ${missing.join(', ')}`);
  const humanoid = new VRMHumanoid(humanBones);
  clone.add(humanoid.normalizedHumanBonesRoot);
  return { scene: clone, humanoid };
}

function applyRemoteMaterialPolicy(root) {
  const seen = new Set();
  root.traverse((node) => {
    if (!node.isMesh && !node.isSkinnedMesh) return;
    node.castShadow = false;
    node.receiveShadow = false;
    for (const material of Array.isArray(node.material) ? node.material : [node.material]) {
      if (!material || seen.has(material)) continue;
      seen.add(material);
      // MToon outline: remove the second pass for residents that are not the local player.
      if (material.isMToonMaterial) {
        try { material.outlineWidthMode = 'none'; } catch { /* older material: fall through */ }
        if (typeof material.outlineWidthFactor === 'number') material.outlineWidthFactor = 0;
      }
    }
  });
}

function applyNoShadow(root) {
  root.traverse((node) => {
    if (node.isMesh || node.isSkinnedMesh) {
      node.castShadow = false;
      node.receiveShadow = false;
    }
  });
}

/** One VRM resident. Same interface as the chibi ResidentActor that main.js falls back to. */
export class VrmResidentActor {
  constructor({ id, spaceId = null, role = 'other', label = '', scale = 1, template, runtime = null }) {
    if (!template?.vrm?.humanoid) throw new Error('no parsed VRM template');
    this.id = id;
    this.role = role;
    this.labelText = label;
    this.visual = 'vrm';
    this.remote = !LOCAL_ROLES.includes(role);
    this.runtime = runtime;
    this.template = template;
    this.pickHeight = VRM_AVATAR_HEIGHT * 0.55;
    this.poseState = createPoseState();
    this.springAcc = 0;
    this.springPeriod = 1 / (this.remote ? REMOTE_SPRING_HZ : LOCAL_SPRING_HZ);

    this.group = new THREE.Group();
    this.group.name = `resident:${id}`;
    this.group.userData = { kind: 'resident', id, spaceId, visual: 'vrm', source: template.source };
    this.group.scale.setScalar(scale);

    // The parsed instance is used in place by the first actor; everyone else gets a clone.
    this.isPrime = !template.primeBusy;
    if (this.isPrime) {
      template.primeBusy = true;
      this.scene = template.vrm.scene;
      this.humanoid = template.vrm.humanoid;
    } else {
      const built = humanoidForClone(template);
      this.scene = built.scene;
      this.humanoid = built.humanoid;
    }
    this.sourceVrm = this.isPrime ? template.vrm : null;
    const hasSpring = !!this.sourceVrm?.springBoneManager;
    this.spring = hasSpring ? this.sourceVrm.springBoneManager : null;

    applyNoShadow(this.scene);
    if (this.remote) applyRemoteMaterialPolicy(this.scene);

    // Feet on the ground, then scale the rest bounding box to a human height.
    this.scene.position.y = -template.minY;
    this.model = new THREE.Group();
    this.model.name = `vrm:${template.url}`;
    this.model.scale.setScalar(VRM_AVATAR_HEIGHT / template.height);
    this.model.add(this.scene);
    this.group.add(this.model);

    this.shadow = makeBlobShadow(REMOTE_SHADOW_SCALE.width, REMOTE_SHADOW_SCALE.depth);
    this.group.add(this.shadow);

    if (label) {
      const accent = roleAccent(id, role);
      this.label = makeLabel(label, { height: 0.3, accent });
      this.label.position.y = VRM_AVATAR_HEIGHT + VRM_LABEL_GAP;
      this.group.add(this.label);
    }

    this.hipsRest = this.isPrime && template.hipsRest
      ? [...template.hipsRest]
      : (() => {
        const hips = this.humanoid.getNormalizedBoneNode('hips');
        return hips ? [hips.position.x, hips.position.y, hips.position.z] : [0, 0, 0];
      })();
    this.heading = 0;
    this.targetHeading = 0;
    this.lastX = NaN;
    this.lastZ = NaN;
    this.visible = true;
    this._resetPose();
    this._applyPose(this.poseState.pose);
    this._advance(0);
  }

  // The parsed scene may be reused after another actor posed it: normalized rest is identity.
  _resetPose() {
    for (const name of Object.keys(this.humanoid.humanBones ?? {})) {
      this.humanoid.getNormalizedBoneNode(name)?.rotation.set(0, 0, 0);
    }
    const hips = this.humanoid.getNormalizedBoneNode('hips');
    if (hips && this.hipsRest) hips.position.set(this.hipsRest[0], this.hipsRest[1], this.hipsRest[2]);
  }

  matches(meta) {
    return meta.role === this.role && (meta.label ?? '') === this.labelText;
  }

  _applyPose(pose) {
    const humanoid = this.humanoid;
    for (const name of POSE_BONES) {
      const node = humanoid.getNormalizedBoneNode(name);
      if (!node) continue;
      const r = pose.bones[name] ?? ZERO;
      node.rotation.set(r[0], r[1], r[2]);
    }
    for (const [name, r] of Object.entries(pose.bones)) {
      if (POSE_BONES.includes(name)) continue;
      const node = humanoid.getNormalizedBoneNode(name);
      if (node) node.rotation.set(r[0], r[1], r[2]);
    }
    const hips = humanoid.getNormalizedBoneNode('hips');
    if (hips) {
      hips.position.set(this.hipsRest[0], this.hipsRest[1] + (pose.hipsDrop ?? 0), this.hipsRest[2]);
    }
  }

  // Springbones and per-frame component updates: full rate for the local player, 15 Hz for remote
  // residents, and nothing at all for clones (they carry no springbone simulation).
  _advance(dt) {
    if (!this.sourceVrm) {
      this.humanoid.update();
      return;
    }
    if (!this.remote) {
      this.sourceVrm.update(dt);
      return;
    }
    this.humanoid.update();
    this.springAcc += dt;
    if (this.springAcc >= this.springPeriod) {
      const delta = this.springAcc;
      this.springAcc = 0;
      this.sourceVrm.nodeConstraintManager?.update?.();
      this.spring?.update(delta);
    }
  }

  /**
   * Moves to a street-space sample {x, y, z, motion} and advances the pose by dt seconds.
   * While `visible` is false (off screen) the pose, springbones and humanoid are not updated at
   * all: the resident is frozen until it comes back into view, and it asks for no frames.
   */
  update(sample, dt, { visible = true } = {}) {
    let speed = 0;
    if (Number.isFinite(this.lastX)) {
      const dx = sample.x - this.lastX;
      const dz = sample.z - this.lastZ;
      const step = Math.hypot(dx, dz);
      if (step <= TELEPORT_STEP) {
        if (dt > 0) speed = step / dt;
        if (step > 1e-4) this.targetHeading = Math.atan2(dx, dz);
      }
    }
    if (Number.isFinite(sample.yaw)) this.targetHeading = sample.yaw;
    this.lastX = sample.x;
    this.lastZ = sample.z;
    this.group.position.set(sample.x, Number.isFinite(sample.y) ? sample.y : 0, sample.z);
    this.visible = visible;

    const diff = wrapAngle(this.targetHeading - this.heading);
    if (!visible) {
      this.heading = this.targetHeading;
      this.group.rotation.y = this.heading;
      return false;
    }
    let busy = Math.abs(diff) > 0.01;
    if (dt <= 0) this.heading = this.targetHeading;
    else if (busy) this.heading = wrapAngle(this.heading + diff * Math.min(1, dt * TURN_RATE));
    else this.heading = this.targetHeading;
    this.group.rotation.y = this.heading;

    const walking = speed > WALK_SPEED_MIN;
    const result = stepPose(this.poseState, { motion: walking ? 'walk' : sample.motion, speed, dt });
    this._applyPose(result.pose);
    this._advance(dt);
    return busy || result.busy;
  }

  dispose() {
    this.group.removeFromParent();
    this.shadow?.geometry?.dispose();
    this.label?.userData.dispose?.();
    if (this.isPrime && this.template) this.template.primeBusy = false;
    this.runtime?._release?.(this);
  }
}

export function wrapAngle(a) {
  return a - Math.PI * 2 * Math.round(a / (Math.PI * 2));
}

function roleAccent(id, role) {
  const ring = paletteFor(id, role).ring;
  return ring !== null ? `#${ring.toString(16).padStart(6, '0')}` : null;
}

/**
 * Loads and caches VRM models, owns the load/fallback state and creates resident instances.
 * onStatus({state, source, modelId, instances, reason}) is called whenever the load state changes.
 */
export class VrmRuntime {
  constructor({
    defaultUrl = DEFAULT_VRM_URL,
    onStatus = () => {},
    onResidentChanged = () => {},
    fetchImpl = (url, init) => fetch(url, init),
    warn = (message) => console.warn(`[vrm] ${message}`),
  } = {}) {
    this.defaultUrl = defaultUrl;
    this.onStatus = onStatus;
    this.fetchImpl = fetchImpl;
    this.warn = warn;
    this.config = { enabled: true, url: null, modelId: null };
    this.state = { state: 'loading', source: null, modelId: null, instances: 0, reason: null };
    this.cache = new Map();
    this.defaultTemplate = null;
    this.hostTemplate = null;
    this.instances = 0;
    this.seq = 0;
    this.disposed = false;
    this.residentModels = new ResidentModels(
      id => { if (!this.disposed) onResidentChanged(id); },
      template => queueMicrotask(() => VRMUtils.deepDispose(template.vrm.scene)),
    );
  }

  available() {
    return this.state.state === 'ready' && !this.disposed && !!this.defaultTemplate;
  }

  stats() {
    return vrmStatsPayload({ state: this.state.state, instances: this.instances });
  }

  status() {
    return { ...this.state, instances: this.instances };
  }

  _setState(patch) {
    const next = { ...this.state, ...patch, instances: this.instances };
    const changed = next.state !== this.state.state || next.source !== this.state.source
      || next.modelId !== this.state.modelId || next.reason !== this.state.reason;
    this.state = next;
    if (changed) {
      try { this.onStatus(this.status()); } catch (e) { this.warn(`status handler failed: ${errorText(e)}`); }
    }
    return changed;
  }

  _fail(reason) {
    this.warn(reason);
    this._setState({ state: 'fallback', reason: reason.slice(0, 300) });
  }

  async _fetchModel(url) {
    const response = await this.fetchImpl(url, { cache: 'no-store', redirect: 'error', credentials: 'omit' });
    if (!response || !response.ok) throw new Error(`HTTP ${response?.status ?? '?'} for VRM model`);
    const type = response.headers?.get?.('content-type') ?? '';
    if (type && !/application\/(octet-stream|gltf-binary)/.test(type) && !/model\//.test(type)) {
      this.warn(`unexpected content-type ${type} for a VRM model`);
    }
    const bytes = await response.arrayBuffer();
    const glb = validateGlbHeader(bytes);
    if (!glb.ok) throw new Error(glb.reason);
    return bytes;
  }

  async _parse(bytes, candidate) {
    // No external network resources: the bundled model embeds everything, and a host model must too.
    // three.js decodes embedded images through local blob: URLs (and inline data: URLs), so those
    // are allowed; anything fetched over http(s)/file is rejected.
    const manager = new THREE.LoadingManager().setURLModifier((url) => allowEmbeddedVrmResource(url));
    const loader = new GLTFLoader(manager).register((parser) => new VRMLoaderPlugin(parser));
    const gltf = await loader.parseAsync(bytes, '');
    const vrm = gltf.userData.vrm;
    if (!vrm || !vrm.humanoid) throw new Error('file is not a VRM 1.0/0.x humanoid');
    const missing = REQUIRED_BONES.filter((name) => !vrm.humanoid.getNormalizedBoneNode(name));
    if (missing.length > 0) throw new Error(`VRM is missing required human bones: ${missing.join(', ')}`);
    VRMUtils.rotateVRM0(vrm);
    vrm.scene.updateMatrixWorld(true);
    const box = new THREE.Box3();
    vrm.scene.traverse((node) => {
      if (!node.isMesh) return;
      box.expandByObject(node);
    });
    const height = box.max.y - box.min.y;
    if (!Number.isFinite(height) || height < 0.3) throw new Error('VRM has no usable body bounds');
    const { clone: prototype, cloneLookup } = cloneSkinnedScene(vrm.scene);
    const boneNodes = {};
    for (const [name, bone] of Object.entries(vrm.humanoid.humanBones)) {
      const prototypeNode = cloneLookup.get(bone.node);
      if (prototypeNode) boneNodes[name] = prototypeNode;
    }
    const hips = vrm.humanoid.getNormalizedBoneNode('hips');
    return {
      source: candidate.source,
      url: candidate.url,
      modelId: candidate.modelId ?? null,
      specVersion: vrm.meta?.metaVersion ?? '1.0',
      vrm,
      prototype,
      boneNodes,
      height,
      minY: box.min.y,
      hipsRest: hips ? [hips.position.x, hips.position.y, hips.position.z] : [0, 0, 0],
      primeBusy: false,
    };
  }

  async loadRoomModel(ref, signal) {
    const url = new URL('/vrm-cache/' + ref.modelId + '.glb', location.origin).href;
    const response = await this.fetchImpl(url, { signal, cache: 'no-store', redirect: 'error', credentials: 'omit' });
    if (!response.ok) throw new Error('room model unavailable');
    const bytes = await response.arrayBuffer();
    const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
    const digest = Array.from(hash, byte => byte.toString(16).padStart(2, '0')).join('');
    if (signal.aborted || digest !== ref.modelId) throw new Error('invalid room model');
    return this._parse(bytes, { source: 'host', url, modelId: ref.modelId });
  }

  async _load(candidate) {
    const cached = this.cache.get(candidate.url);
    if (cached) return cached;
    const promise = (async () => {
      const bytes = await this._fetchModel(candidate.url);
      return this._parse(bytes, candidate);
    })();
    this.cache.set(candidate.url, promise);
    try {
      return await promise;
    } catch (e) {
      if (this.cache.get(candidate.url) === promise) this.cache.delete(candidate.url);
      throw e;
    }
  }

  /**
   * Applies a validated vrm config {enabled, url, modelId}: loads the bundled default model and,
   * when the host named one, that model too. Never throws; failures land in the status.
   */
  async configure(config) {
    if (this.disposed) return this.status();
    const seq = ++this.seq;
    this.hostTemplate = null;
    for (const [url, pending] of this.cache) {
      if (url === this.defaultUrl) continue;
      this.cache.delete(url);
      // Status listeners detach the previous residents in a microtask.
      pending.then(template => queueMicrotask(() => {
        try { VRMUtils.deepDispose(template.vrm.scene); } catch (e) { this.warn(errorText(e)); }
      }), () => {});
    }
    this.config = { enabled: config?.enabled !== false, url: config?.url ?? null, modelId: config?.modelId ?? null };
    if (!this.config.enabled) {
      this._setState({ state: 'disabled', source: null, modelId: null, reason: null });
      return this.status();
    }
    this._setState({ state: 'loading', source: null, modelId: null, reason: this.state.reason });
    let defaultTemplate = null;
    try {
      defaultTemplate = await this._load({ source: 'default', url: this.defaultUrl, modelId: null });
    } catch (e) {
      if (seq === this.seq) this._fail(`bundled default VRM: ${errorText(e)}`);
      return this.status();
    }
    if (seq !== this.seq) return this.status();
    let hostTemplate = null;
    let reason = null;
    if (this.config.url) {
      const hostCandidate = { source: 'host', url: this.config.url, modelId: this.config.modelId };
      try {
        // The same file can stand in for both roles; share the template so primeBusy is shared too.
        hostTemplate = hostCandidate.url === this.defaultUrl
          ? defaultTemplate
          : await this._load(hostCandidate);
      } catch (e) {
        reason = `host VRM ignored, using the bundled default: ${errorText(e)}`;
        this.warn(reason);
      }
    }
    if (seq !== this.seq) return this.status();
    this.defaultTemplate = defaultTemplate;
    this.hostTemplate = hostTemplate;
    this._setState({ state: 'ready', source: hostTemplate ? 'host' : 'default', modelId: hostTemplate?.modelId ?? null, reason });
    return this.status();
  }

  /** Synchronous instance creation; returns null when VRM is off or the model cannot be built. */
  createAvatar(opts) {
    if (!this.available()) return null;
    const model = modelForRole(opts.role, this.config);
    let template = this.residentModels.template(opts.id, opts.role) ??
      (model?.source === 'host' ? this.hostTemplate : this.defaultTemplate);
    if (!template) template = this.defaultTemplate;
    if (!template) return null;
    try {
      const actor = new VrmResidentActor({ ...opts, template, runtime: this });
      this.instances += 1;
      this.state = { ...this.state, instances: this.instances };
      return actor;
    } catch (e) {
      this._fail(`VRM resident "${opts.id}": ${errorText(e)}`);
      return null;
    }
  }

  _release() {
    this.instances = Math.max(0, this.instances - 1);
    this.state = { ...this.state, instances: this.instances };
  }

  dispose() {
    if (this.disposed) return;
    this.disposed = true;
    this.residentModels.clear();
    this.seq += 1;
    this.instances = 0;
    for (const template of [this.defaultTemplate, this.hostTemplate]) {
      if (!template) continue;
      try { VRMUtils.deepDispose(template.vrm.scene); } catch (e) { this.warn(`deepDispose: ${errorText(e)}`); }
    }
    this.defaultTemplate = null;
    this.hostTemplate = null;
    this.cache.clear();
  }
}
