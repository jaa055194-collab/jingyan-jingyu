// Local VRM viewer. It renders either the bundled default VRM (Seed-san by
// VirtualCast, Inc., VRM Public License 1.0, creditNotation=required) or
// exactly one stored model file handed over by the native host (?model=...).
// It never fetches outside this viewer origin, never creates an audio context
// and never plays sound.
import * as THREE from './vendor/three.module.js';
import { GLTFLoader } from './vendor/loaders/GLTFLoader.js';
import { VRMLoaderPlugin, VRMUtils } from './vendor/three-vrm.module.js';

const canvas = document.getElementById('vrm-canvas');
const params = new URLSearchParams(window.location.search);
const state = { ready: false, error: null, model: 'default', frames: 0 };
window.__vrmState = state;

// The host passes a same-origin path (/vrm/model/<token>/model.vrm). Anything
// else (absolute URL, scheme, traversal) falls back to the bundled asset.
function modelUrl() {
  const raw = params.get('model');
  if (!raw) return './default.glb';
  if (!raw.startsWith('/') || raw.includes('://') || raw.includes('..')) {
    return './default.glb';
  }
  return raw;
}

function post(event) {
  try {
    if (window.VrmBridge && typeof window.VrmBridge.postMessage === 'function') {
      window.VrmBridge.postMessage(JSON.stringify(event));
    }
  } catch (_) {
    // A missing bridge only means the page is being previewed outside the app.
  }
}

let renderer = null;
let disposed = false;
let vrm = null;
let scene = null;
let camera = null;
let modelSource = null;
let last = performance.now();

function fail(error) {
  state.error = error instanceof Error ? error.message : String(error);
  document.body.dataset.vrmError = state.error;
  if (window.console && window.console.error) window.console.error('[VRM] ' + state.error);
  post({ event: 'error', code: 'load_failed', message: state.error });
}

function resize() {
  if (!renderer) return;
  const width = Math.max(1, canvas.clientWidth || canvas.width || 1);
  const height = Math.max(1, canvas.clientHeight || canvas.height || 1);
  // Draw at the device pixel ratio (capped at 2); three.js defaults to 1, which upscales and blurs.
  renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
  renderer.setSize(width, height, false);
  if (camera) {
    const halfWidth = 1.2 * width / height;
    camera.left = -halfWidth;
    camera.right = halfWidth;
    camera.top = 1.2;
    camera.bottom = -1.2;
    camera.updateProjectionMatrix();
  }
}

function frame(now) {
  if (disposed) return;
  const delta = Math.min(0.1, Math.max(0, (now - last) / 1000));
  last = now;
  if (vrm) vrm.update(delta);
  if (renderer && scene && camera) {
    renderer.render(scene, camera);
    state.frames += 1;
    if (state.frames === 1) {
      // ready means a real frame reached the GPU, not just a parsed model.
      state.ready = true;
      state.model = modelSource;
      document.body.dataset.vrmReady = 'true';
      post({ event: 'ready', model: modelSource });
    }
  }
}

async function load() {
  const url = modelUrl();
  modelSource = url;
  const response = await fetch(url, { cache: 'no-store', redirect: 'error' });
  if (!response.ok) throw new Error('VRM HTTP ' + response.status);
  const bytes = await response.arrayBuffer();
  if (bytes.byteLength < 20) throw new Error('VRM file is empty');
  const header = new DataView(bytes);
  if (header.getUint32(0, true) !== 0x46546c67 || header.getUint32(4, true) !== 2 ||
      header.getUint32(8, true) !== bytes.byteLength) {
    throw new Error('not a complete GLB 2.0');
  }
  const manager = new THREE.LoadingManager().setURLModifier((url) => {
    // Same policy as street3d_web/web/src/vrm-model.js: only in-memory embedded images (blob:/data:).
    if (/^(blob:|data:)/i.test(String(url))) return url;
    throw new Error('external VRM resources are not allowed');
  });
  const loader = new GLTFLoader(manager).register((parser) => new VRMLoaderPlugin(parser));
  const gltf = await loader.parseAsync(bytes, '');
  const loaded = gltf.userData.vrm;
  if (!loaded || !loaded.humanoid) throw new Error('not a VRM 1.0 humanoid');
  vrm = loaded;
  VRMUtils.removeUnnecessaryJoints(vrm.scene);

  renderer = new THREE.WebGLRenderer({ canvas, alpha: true, antialias: true });
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  renderer.setClearColor(0x000000, 0);
  scene = new THREE.Scene();
  scene.add(vrm.scene);
  const ambient = new THREE.AmbientLight(0xffffff, 1.2);
  scene.add(ambient);
  camera = new THREE.OrthographicCamera(-1.2, 1.2, 1.2, -1.2, 0.1, 10);
  camera.position.set(0, 1.12, 4);
  camera.lookAt(0, 1.05, 0);
  resize();
  vrm.update(0);
  renderer.setAnimationLoop(frame);
}

window.addEventListener('resize', resize);
window.addEventListener('pagehide', () => {
  disposed = true;
  if (renderer) renderer.setAnimationLoop(null);
  if (vrm) {
    try { VRMUtils.deepDispose(vrm.scene); } catch (_) {}
    vrm = null;
  }
  if (renderer) {
    renderer.dispose();
    renderer.forceContextLoss();
    renderer = null;
  }
});

load().catch(fail);
