// The local player: a capsule that walks on the ground plane and is pushed out of axis-aligned
// boxes (villas) and kept inside the street rectangle. Pure module: no DOM, no three.js.

export const PLAYER_RADIUS = 0.3;
export const WALK_SPEED = 2.2; // metres per second at full stick
export const CORRECTION_SNAP = 0.75; // metres; larger host corrections teleport

export function createPlayer(x = 0, z = 0) {
  return { x, z, yaw: 0, moving: false, blocked: false };
}

// Heading of a ground direction; yaw 0 faces +Z, matching the residents' facing convention.
export function headingOf(dx, dz) {
  return Math.atan2(dx, dz);
}

/** Closest point on an axis-aligned box to (x, z). */
function closestOnBox(box, x, z) {
  return {
    x: Math.min(box.maxX, Math.max(box.minX, x)),
    z: Math.min(box.maxZ, Math.max(box.minZ, z)),
  };
}

/**
 * Moves the player by `move` (world metres per second, any length) over `dt` seconds.
 * world: { minX, maxX, minZ, maxZ, boxes: [{ minX, maxX, minZ, maxZ }] }.
 * Returns the same object, updated: position, yaw, moving and blocked flags.
 */
export function stepPlayer(player, move, dt, world, { radius = PLAYER_RADIUS, speed = WALK_SPEED } = {}) {
  const len = Math.hypot(move?.x ?? 0, move?.z ?? 0);
  const step = Math.max(0, Number(dt) || 0) * speed;
  player.moving = len > 1e-4 && step > 0;
  player.blocked = false;
  if (!player.moving) return player;
  const nx = player.x + (move.x / len) * Math.min(1, len) * step;
  const nz = player.z + (move.z / len) * Math.min(1, len) * step;
  player.yaw = headingOf(move.x, move.z);
  let x = nx;
  let z = nz;
  for (const box of world?.boxes ?? []) {
    const c = closestOnBox(box, x, z);
    const dx = x - c.x;
    const dz = z - c.z;
    const d = Math.hypot(dx, dz);
    if (d >= radius) continue;
    player.blocked = true;
    if (d > 1e-6) {
      x = c.x + (dx / d) * radius;
      z = c.z + (dz / d) * radius;
      continue;
    }
    // The centre is inside the box: leave through the nearest side.
    const toMinX = x - box.minX;
    const toMaxX = box.maxX - x;
    const toMinZ = z - box.minZ;
    const toMaxZ = box.maxZ - z;
    const m = Math.min(toMinX, toMaxX, toMinZ, toMaxZ);
    if (m === toMinX) x = box.minX - radius;
    else if (m === toMaxX) x = box.maxX + radius;
    else if (m === toMinZ) z = box.minZ - radius;
    else z = box.maxZ + radius;
  }
  if (world) {
    const cx = Math.min(world.maxX - radius, Math.max(world.minX + radius, x));
    const cz = Math.min(world.maxZ - radius, Math.max(world.minZ + radius, z));
    if (cx !== x || cz !== z) player.blocked = true;
    x = cx;
    z = cz;
  }
  player.x = x;
  player.z = z;
  return player;
}

/**
 * Applies a host-authoritative position to the local player: small errors blend in, large ones
 * (or a sequence gap) snap. Returns the correction distance in metres.
 */
export function correctPlayer(player, target, { snap = CORRECTION_SNAP, blend = 0.35 } = {}) {
  const dx = target.x - player.x;
  const dz = target.z - player.z;
  const d = Math.hypot(dx, dz);
  if (!Number.isFinite(d)) return 0;
  if (d >= snap) {
    player.x = target.x;
    player.z = target.z;
  } else if (d > 1e-4) {
    player.x += dx * blend;
    player.z += dz * blend;
  }
  if (Number.isFinite(target.yaw)) player.yaw = target.yaw;
  return d;
}
