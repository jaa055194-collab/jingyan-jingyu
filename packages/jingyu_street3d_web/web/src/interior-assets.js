// W6 real-asset ownership and in-flight de-duplication for the interior renderer.
// Pure module (no three.js / DOM): it works on any node graph that exposes `geometry`,
// `material`, `traverse` and `dispose()`, so the node tests can cover it with plain objects.
// interior-build.js feeds it the real GLB scenes.

// Texture slots of a MeshStandard/Physical material that own a GPU texture.
export const TEXTURE_SLOTS = Object.freeze([
  'map', 'alphaMap', 'aoMap', 'bumpMap', 'displacementMap', 'emissiveMap', 'envMap', 'lightMap',
  'metalnessMap', 'normalMap', 'roughnessMap',
]);

/** Adds every geometry, material and material texture of `root` to the sets in `out`.
 * Any node that carries a geometry or a material counts, not only meshes (a GLB may also hold
 * sprites, lines or points whose materials own textures). */
export function collectResources(root, out) {
  if (!root || typeof root.traverse !== 'function') return out;
  root.traverse((node) => {
    if (!node) return;
    if (node.geometry) out.geometries.add(node.geometry);
    const materials = Array.isArray(node.material) ? node.material : (node.material ? [node.material] : []);
    for (const m of materials) {
      if (!m) continue;
      out.materials.add(m);
      for (const slot of TEXTURE_SLOTS) if (m[slot]) out.textures.add(m[slot]);
    }
  });
  return out;
}

/**
 * Disposes what `root` owns and nothing else: a geometry, material or texture that another
 * attached root still references stays alive until its last owner goes. Every resource is
 * disposed at most once per call (a material shared by many meshes is not disposed twice).
 */
export function disposeOwned(root, stillAttachedRoots = []) {
  if (!root) return { geometries: 0, materials: 0, textures: 0 };
  const live = { geometries: new Set(), materials: new Set(), textures: new Set() };
  for (const other of stillAttachedRoots) if (other && other !== root) collectResources(other, live);
  const own = collectResources(root, { geometries: new Set(), materials: new Set(), textures: new Set() });
  let geometries = 0;
  let materials = 0;
  let textures = 0;
  for (const g of own.geometries) if (!live.geometries.has(g)) { g.dispose?.(); geometries += 1; }
  for (const t of own.textures) if (!live.textures.has(t)) { t.dispose?.(); textures += 1; }
  for (const m of own.materials) if (!live.materials.has(m)) { m.dispose?.(); materials += 1; }
  return { geometries, materials, textures };
}

/**
 * One in-flight request per resource URL. A second caller for the same URL joins the same
 * promise (no second read/decode/upload); each entry removes only itself when it settles.
 */
export function createInflightOnce(load) {
  const inflight = new Map();
  return {
    once(url) {
      const existing = inflight.get(url);
      if (existing) return existing;
      const started = Promise.resolve().then(() => load(url));
      let tracked;
      tracked = started.finally(() => { if (inflight.get(url) === tracked) inflight.delete(url); });
      inflight.set(url, tracked);
      return tracked;
    },
    get size() { return inflight.size; },
    clear() { inflight.clear(); },
  };
}
