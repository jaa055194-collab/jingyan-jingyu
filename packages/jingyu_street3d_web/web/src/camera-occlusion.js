// Third-person camera framing that stays out of walls, furniture and buildings (R3/W3).
// Pure module: no DOM and no three.js so node --test covers the geometry directly.
//
// The follow camera wants an orbit position around its target. Obstacles and room bounds may
// block the segment from the target to that position. We first try a few slightly higher
// elevations (looking over low furniture and hedges keeps the framing wide), then pull the
// camera in along the same ray just in front of the blocker. The requested radius is never
// mutated by the caller's state, so the view opens back up as soon as the blocking object is
// left behind.
import { rayBoxDistance, nearestOccluder } from './picking.js';

export const DEFAULT_MIN_RADIUS = 2.2;
export const DEFAULT_CLEARANCE = 0.35;
export const DEFAULT_CAMERA_PADDING = 0.28;

/** Camera position on a sphere around target: az 0 puts the camera on the +Z side. */
export function orbitPosition(target, az, elev, radius) {
  const flat = Math.cos(elev) * radius;
  return {
    x: target.x + Math.sin(az) * flat,
    y: target.y + Math.sin(elev) * radius,
    z: target.z + Math.cos(az) * flat,
  };
}

/** Unit direction from target to camera for an orbit angle. */
export function orbitDirection(az, elev) {
  const flat = Math.cos(elev);
  return { x: Math.sin(az) * flat, y: Math.sin(elev), z: Math.cos(az) * flat };
}

/** Whether a point lies inside a box (with optional slack). */
export function pointInBox(point, box, slack = 0) {
  return point.x >= box.minX - slack && point.x <= box.maxX + slack
    && point.y >= box.minY - slack && point.y <= box.maxY + slack
    && point.z >= box.minZ - slack && point.z <= box.maxZ + slack;
}

function box3d(value) {
  return {
    minX: value.minX, maxX: value.maxX,
    minY: value.minY ?? 0, maxY: value.maxY ?? 3,
    minZ: value.minZ, maxZ: value.maxZ,
  };
}

/**
 * Largest orbit radius at which the camera stays inside `bounds` shrunk by `padding`.
 * `bounds` may omit minY/maxY; the room ceiling is respected when maxY is given.
 */
export function clampOrbitRadius(target, dir, radius, bounds, padding = DEFAULT_CAMERA_PADDING) {
  if (!bounds) return radius;
  let limit = radius;
  const axes = [
    ['x', 'minX', 'maxX'],
    ['y', 'minY', 'maxY'],
    ['z', 'minZ', 'maxZ'],
  ];
  for (const [axis, loKey, hiKey] of axes) {
    const lo = bounds[loKey];
    const hi = bounds[hiKey];
    if (!Number.isFinite(lo) || !Number.isFinite(hi)) continue;
    const d = dir[axis];
    if (Math.abs(d) < 1e-9) continue;
    // Axis-aligned room boxes: padding cannot shrink the room past its middle.
    const mid = (lo + hi) / 2;
    const pad = Math.min(padding, Math.max(0, (hi - lo) / 2 - 0.02));
    const a = lo + pad;
    const b = hi - pad;
    if (a > mid || b < mid || target[axis] < a || target[axis] > b) {
      // Target is outside the padded box (e.g. standing right at a wall): use the unpadded box.
      const raw = d > 0 ? (hi - target[axis]) / d : (lo - target[axis]) / d;
      limit = Math.min(limit, Math.max(0, raw));
      continue;
    }
    const reach = d > 0 ? (b - target[axis]) / d : (a - target[axis]) / d;
    limit = Math.min(limit, Math.max(0, reach));
  }
  return Math.max(0, limit);
}

/**
 * Resolves the actual follow-camera position for a desired orbit.
 *
 * @param {object} args
 * @param {{x:number,y:number,z:number}} args.target look-at point (player head/body).
 * @param {number} args.az orbit azimuth; 0 places the camera on +Z.
 * @param {number} args.elev desired elevation in radians.
 * @param {number} args.radius desired distance; never modified by occlusion.
 * @param {{minX:number,maxX:number,minZ:number,maxZ:number,minY?:number,maxY?:number}|null} [args.bounds]
 * @param {Array} [args.obstacles] 3D axis-aligned boxes {minX,maxX,minY,maxY,minZ,maxZ}.
 * @param {number} [args.padding] room wall padding.
 * @param {number} [args.clearance] gap kept in front of an obstacle.
 * @param {number} [args.minRadius] preferred minimum radius when pulling in for occlusion.
 * @returns {{position:{x:number,y:number,z:number}, radius:number, elev:number, az:number,
 *            occluded:boolean, clamped:boolean, desiredRadius:number}}
 */
export function resolveFollowCamera({
  target,
  az,
  elev,
  radius,
  bounds = null,
  obstacles = [],
  padding = DEFAULT_CAMERA_PADDING,
  clearance = DEFAULT_CLEARANCE,
  minRadius = DEFAULT_MIN_RADIUS,
}) {
  const boxes = obstacles.map(box3d).filter((box) =>
    Number.isFinite(box.minX) && Number.isFinite(box.maxX) && Number.isFinite(box.minZ) && Number.isFinite(box.maxZ));
  const normalizedElev = Math.max(0.08, Math.min(1.45, Number.isFinite(elev) ? elev : 0.4));
  const desired = Math.max(0.2, Number.isFinite(radius) ? radius : DEFAULT_MIN_RADIUS);
  // Try the asked elevation, then progressively steeper views to look over low blockers.
  const elevations = [normalizedElev];
  for (const bump of [0.18, 0.36, 0.56, 0.8]) {
    const next = Math.min(1.45, normalizedElev + bump);
    if (!elevations.some((e) => Math.abs(e - next) < 1e-4)) elevations.push(next);
  }

  const candidates = elevations.map((el) => {
    const dir = orbitDirection(az, el);
    const boundRadius = clampOrbitRadius(target, dir, desired, bounds, padding);
    // Never let a blocker at the target's own position (e.g. the player leaning on a sofa) count.
    const active = boxes.filter((box) => !pointInBox(target, box, 0.05));
    const hit = nearestOccluder(target, dir, active, boundRadius);
    let effectiveRadius = boundRadius;
    let occluded = false;
    if (hit < boundRadius) {
      occluded = true;
      effectiveRadius = hit - clearance;
      if (effectiveRadius < 0.35) effectiveRadius = 0.35;
      // A close blocker at a low angle is usually better handled by a steeper candidate; keep the
      // raw value as a last resort so the camera never clips into the blocker.
    }
    return {
      elev: el,
      radius: effectiveRadius,
      boundRadius,
      occluded,
      hit,
      position: orbitPosition(target, az, el, effectiveRadius),
    };
  });

  // 1) A candidate with the full requested radius and no hit at all.
  const full = candidates.find((c) => !c.occluded && c.boundRadius >= desired - 1e-6);
  let chosen = full;
  // 2) A room clamped but unoccluded candidate with the widest view.
  if (!chosen) {
    const clear = candidates.filter((c) => !c.occluded).sort((a, b) => b.boundRadius - a.boundRadius);
    if (clear.length > 0) chosen = clear[0];
  }
  // 3) Everything is occluded or clamped: prefer the widest actual radius; ties go to the
  //    steeper view (which usually clears the blocker on the next target move).
  if (!chosen) {
    const sorted = [...candidates].sort((a, b) =>
      b.radius - a.radius > 0.05 ? b.radius - a.radius : b.elev - a.elev);
    chosen = sorted[0];
  }
  // Keep the minimum preferred radius only when it does not put the camera in front of a blocker.
  if (chosen.occluded && chosen.radius < minRadius) {
    const steeper = candidates.find((c) => !c.occluded);
    if (steeper) chosen = steeper;
  }
  return {
    position: chosen.position,
    radius: chosen.radius,
    elev: chosen.elev,
    az,
    occluded: chosen.occluded,
    clamped: chosen.boundRadius < desired - 1e-6,
    desiredRadius: desired,
  };
}

/** Whether the straight segment between two points is clear of every box. */
export function segmentClear(from, to, boxes = []) {
  const dx = to.x - from.x;
  const dy = to.y - from.y;
  const dz = to.z - from.z;
  const length = Math.hypot(dx, dy, dz);
  if (length < 1e-9) return true;
  const dir = { x: dx / length, y: dy / length, z: dz / length };
  for (const raw of boxes) {
    const box = box3d(raw);
    if (pointInBox(from, box, 0.02) || pointInBox(to, box, 0.02)) continue;
    const t = rayBoxDistance(from, dir, box, length);
    if (t !== null && t < length - 1e-6) return false;
  }
  return true;
}
