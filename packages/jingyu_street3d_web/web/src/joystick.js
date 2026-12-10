// Virtual joystick maths (PROTOCOL.md section 4, v1.4). Pure module: no DOM, no three.js, so the
// node tests cover it. Screen axes: x to the right, y downwards, in CSS pixels from the stick centre.

export const STICK_RADIUS_PX = 56;
export const DEAD_ZONE = 0.18;

/**
 * Pointer offset from the stick centre -> a movement vector of length 0..1.
 * Inside the dead zone the stick is idle; beyond it the length grows linearly to 1 at the rim.
 */
export function stickVector(dx, dy, radius = STICK_RADIUS_PX, deadZone = DEAD_ZONE) {
  const r = Math.max(1, Number(radius) || STICK_RADIUS_PX);
  const len = Math.hypot(dx, dy);
  if (!Number.isFinite(len) || len < 1e-6) return { x: 0, y: 0, active: false, magnitude: 0 };
  const reach = Math.min(1, len / r);
  if (reach <= deadZone) return { x: 0, y: 0, active: false, magnitude: 0 };
  const magnitude = (reach - deadZone) / (1 - deadZone);
  const k = magnitude / len;
  return { x: dx * k, y: dy * k, active: true, magnitude };
}

/**
 * Stick vector -> a world direction on the ground for a camera at orbit azimuth `az`
 * (camera.js orbitPosition: az 0 puts the camera on the +Z side of its target).
 * Screen up walks away from the camera, screen right walks to the camera's right.
 */
export function moveVector(stick, az) {
  if (!stick || !stick.active) return { x: 0, z: 0 };
  const fx = -Math.sin(az);
  const fz = -Math.cos(az);
  const rx = Math.cos(az);
  const rz = -Math.sin(az);
  const forward = -stick.y;
  const x = rx * stick.x + fx * forward;
  const z = rz * stick.x + fz * forward;
  const len = Math.hypot(x, z);
  if (len < 1e-6) return { x: 0, z: 0 };
  const m = Math.min(1, stick.magnitude ?? len);
  return { x: (x / len) * m, z: (z / len) * m };
}
