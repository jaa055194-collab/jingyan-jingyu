// Ray casting helpers shared by camera occlusion avoidance and tap picking (R3/W3).
// Pure module: plain {x,y,z} / box objects, no DOM and no three.js, so node --test drives it.
//
// Boxes are axis-aligned in the local scene frame: {minX, maxX, minY, maxY, minZ, maxZ}.
// A target for pickNearest is one of:
//   { id, kind, box: Box, ... }          axis-aligned box
//   { id, kind, sphere: {x,y,z,r}, ... } sphere
// Ties go to the earlier target in the list (stable for deterministic tests).

/** Ray direction helpers keep every caller on unit vectors. */
export function normalize3(x, y, z) {
  const len = Math.hypot(x, y, z);
  if (!Number.isFinite(len) || len < 1e-12) return { x: 0, y: 0, z: 1 };
  return { x: x / len, y: y / len, z: z / len };
}

/**
 * Distance along a unit ray to the first hit of an axis-aligned box, or null.
 * A ray starting inside the box returns 0. `maxDistance` bounds the search.
 */
export function rayBoxDistance(origin, dir, box, maxDistance = Infinity) {
  if (!origin || !dir || !box) return null;
  let tmin = 0;
  let tmax = maxDistance;
  for (const axis of ['x', 'y', 'z']) {
    const o = origin[axis];
    const d = dir[axis];
    const lo = box[`min${axis.toUpperCase()}`];
    const hi = box[`max${axis.toUpperCase()}`];
    if (![o, d, lo, hi].every(Number.isFinite)) return null;
    if (Math.abs(d) < 1e-12) {
      if (o < lo || o > hi) return null;
      continue;
    }
    let t1 = (lo - o) / d;
    let t2 = (hi - o) / d;
    if (t1 > t2) [t1, t2] = [t2, t1];
    tmin = Math.max(tmin, t1);
    tmax = Math.min(tmax, t2);
    if (tmin > tmax) return null;
  }
  return tmin <= maxDistance ? tmin : null;
}

/** Distance along a unit ray to the first hit of a sphere, or null. Inside returns 0. */
export function raySphereDistance(origin, dir, sphere, maxDistance = Infinity) {
  if (!origin || !dir || !sphere) return null;
  const r = Number(sphere.r);
  if (!Number.isFinite(r) || r <= 0) return null;
  const ox = origin.x - sphere.x;
  const oy = origin.y - sphere.y;
  const oz = origin.z - sphere.z;
  if (![ox, oy, oz, dir.x, dir.y, dir.z].every(Number.isFinite)) return null;
  const b = ox * dir.x + oy * dir.y + oz * dir.z;
  const c = ox * ox + oy * oy + oz * oz - r * r;
  const disc = b * b - c;
  if (disc < 0) return null;
  const root = Math.sqrt(disc);
  const near = -b - root;
  const far = -b + root;
  const t = near >= 0 ? near : far >= 0 ? 0 : null;
  return t !== null && t <= maxDistance ? t : null;
}

/** Distance where the ray first enters any box in `occluders`, or Infinity when clear. */
export function nearestOccluder(origin, dir, occluders = [], maxDistance = Infinity) {
  let best = Infinity;
  for (const box of occluders) {
    const t = rayBoxDistance(origin, dir, box, Math.min(maxDistance, best));
    if (t !== null && t < best) best = t;
  }
  return best;
}

function targetDistance(origin, dir, target, maxDistance) {
  if (target?.box) return rayBoxDistance(origin, dir, target.box, maxDistance);
  if (target?.sphere) return raySphereDistance(origin, dir, target.sphere, maxDistance);
  return null;
}

/**
 * Nearest pickable target along a ray. `occluders` are opaque non-interactive boxes (walls,
 * large furniture): a target behind one is not returned. Targets at the same distance keep the
 * earlier list entry. Returns { target, distance, point } or null; `point` is on the ray.
 */
export function pickNearest(origin, dir, targets = [], { maxDistance = Infinity, occluders = [] } = {}) {
  const d = normalize3(dir?.x ?? 0, dir?.y ?? 0, dir?.z ?? 1);
  const limit = Math.min(maxDistance, nearestOccluder(origin, d, occluders, maxDistance));
  let best = null;
  let bestDistance = limit;
  for (const target of targets) {
    const t = targetDistance(origin, d, target, bestDistance);
    if (t === null || t > bestDistance) continue;
    // Strictly nearer only: ties keep the earlier target, and the occluder blocks a target at
    // or behind its surface.
    if (best !== null && t >= bestDistance) continue;
    if (t >= limit && best === null) continue;
    best = target;
    bestDistance = t;
  }
  if (!best) return null;
  return {
    target: best,
    distance: bestDistance,
    point: { x: origin.x + d.x * bestDistance, y: origin.y + d.y * bestDistance, z: origin.z + d.z * bestDistance },
  };
}
