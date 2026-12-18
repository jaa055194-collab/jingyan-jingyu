import assert from 'node:assert/strict';
import test from 'node:test';
import {
  clampOrbitRadius, orbitDirection, orbitPosition, pointInBox, resolveFollowCamera, segmentClear,
} from '../web/src/camera-occlusion.js';

const near = (a, b, eps = 1e-6) => Math.abs(a - b) <= eps;

test('orbitPosition and orbitDirection agree at az 0 (+Z) and az PI/2 (+X)', () => {
  const p = orbitPosition({ x: 1, y: 2, z: 3 }, 0, 0.5, 4);
  const d = orbitDirection(0, 0.5);
  assert.ok(near(p.x, 1 + d.x * 4) && near(p.y, 2 + d.y * 4) && near(p.z, 3 + d.z * 4));
  assert.ok(d.x === 0 && d.z > 0);
  const q = orbitDirection(Math.PI / 2, 0);
  assert.ok(near(q.x, 1, 1e-12) && near(q.z, 0, 1e-12) && near(q.y, 0, 1e-12));
});

test('a clear orbit keeps the requested radius untouched', () => {
  const view = resolveFollowCamera({
    target: { x: 0, y: 1, z: 0 }, az: 0, elev: 0.5, radius: 8,
    obstacles: [{ minX: 5, maxX: 6, minY: 0, maxY: 4, minZ: 0, maxZ: 2 }], // beside the sight line
  });
  assert.equal(view.occluded, false);
  assert.equal(view.radius, 8);
  assert.ok(near(view.position.z, Math.cos(0.5) * 8));
});

test('a tall blocker pulls the camera in front of it along the same ray', () => {
  const wall = { minX: -3, maxX: 3, minY: 0, maxY: 12, minZ: 3, maxZ: 4 };
  const view = resolveFollowCamera({
    target: { x: 0, y: 1, z: 0 }, az: 0, elev: 0.4, radius: 10, obstacles: [wall], clearance: 0.35,
  });
  assert.equal(view.occluded, true);
  assert.ok(view.radius < 10, `camera moved in from the requested radius, got ${view.radius}`);
  assert.ok(segmentClear({ x: 0, y: 1, z: 0 }, view.position, [wall]), 'camera line of sight must be clear');
  assert.ok(view.position.z < wall.minZ);
  // The requested radius is preserved so the view reopens once the blocker is gone.
  assert.equal(view.desiredRadius, 10);
  assert.equal(view.az, 0);
  const open = resolveFollowCamera({ target: { x: 0, y: 1, z: 0 }, az: 0, elev: 0.4, radius: 10, obstacles: [] });
  assert.equal(open.radius, 10);
});

test('a low blocker is looked over by raising the elevation before zooming in', () => {
  const sofa = { minX: -2, maxX: 2, minY: 0, maxY: 2.0, minZ: 2, maxZ: 3 };
  const low = resolveFollowCamera({ target: { x: 0, y: 1.1, z: 0 }, az: 0, elev: 0.35, radius: 7, obstacles: [sofa] });
  assert.equal(low.occluded, false);
  assert.ok(low.radius >= 7 - 1e-9, `full radius expected, got ${low.radius}`);
  assert.ok(low.elev > 0.35);
  assert.ok(segmentClear({ x: 0, y: 1.1, z: 0 }, low.position, [sofa]));
});

test('room bounds keep the camera inside the padded room and under the ceiling', () => {
  const room = { minX: 0, maxX: 8, minZ: 0, maxZ: 6, minY: 0, maxY: 3 };
  for (const az of [0, 0.7, Math.PI / 2, Math.PI, -Math.PI / 2, -0.4]) {
    const view = resolveFollowCamera({
      target: { x: 4, y: 1.1, z: 3 }, az, elev: 0.45, radius: 9, bounds: room, padding: 0.25, obstacles: [],
    });
    const p = view.position;
    assert.ok(p.x >= room.minX + 0.25 - 1e-6 && p.x <= room.maxX - 0.25 + 1e-6, `x ${p.x} az ${az}`);
    assert.ok(p.z >= room.minZ + 0.25 - 1e-6 && p.z <= room.maxZ - 0.25 + 1e-6, `z ${p.z} az ${az}`);
    assert.ok(p.y <= room.maxY - 0.25 + 1e-6, `y ${p.y} az ${az}`);
    assert.ok(view.radius <= 9 + 1e-9);
    assert.equal(view.occluded, false);
  }
});

test('clampOrbitRadius uses only the room edges on the orbit ray', () => {
  // Looking along +Z from z=3 in a room ending at z=6 with padding .25: 2.75 m available.
  const r = clampOrbitRadius({ x: 0, y: 1, z: 3 }, orbitDirection(0, 0), 10, { minX: -5, maxX: 5, minZ: 0, maxZ: 6 }, 0.25);
  assert.ok(near(r, 2.75));
});

test('furniture between the target and the camera is avoided by raising or pulling in', () => {
  const wardrobe = { minX: 2.7, maxX: 3.5, minY: 0, maxY: 2.4, minZ: 2.2, maxZ: 4.0 };
  const view = resolveFollowCamera({
    target: { x: 2, y: 1.1, z: 3 }, az: Math.PI / 2, elev: 0.3, radius: 5,
    bounds: { minX: 0, maxX: 5, minZ: 0, maxZ: 6, minY: 0, maxY: 3 }, padding: 0.2,
    obstacles: [wardrobe],
  });
  assert.ok(segmentClear({ x: 2, y: 1.1, z: 3 }, view.position, [wardrobe]));
  if (view.occluded) assert.ok(view.position.x < wardrobe.minX);
  else assert.ok(view.elev > 0.3, 'an unobstructed view must have raised over the wardrobe');
});

test('an obstacle containing the target is ignored so a wall-hugging player stays visible', () => {
  const box = { minX: -1, maxX: 1, minY: 0, maxY: 3, minZ: -1, maxZ: 1 };
  const view = resolveFollowCamera({
    target: { x: 0.9, y: 1.1, z: 0.9 }, az: 0, elev: 0.4, radius: 5, obstacles: [box],
  });
  assert.equal(view.occluded, false);
  assert.equal(view.radius, 5);
  assert.equal(pointInBox({ x: 0.9, y: 1.1, z: 0.9 }, box), true);
});

test('a tight room with an obstacle never puts the camera behind the blocker', () => {
  const wall = { minX: 2.2, maxX: 2.6, minY: 0, maxY: 2.9, minZ: 1.0, maxZ: 5 };
  const view = resolveFollowCamera({
    target: { x: 1.8, y: 1.1, z: 3 }, az: Math.PI / 2, elev: 0.3, radius: 4,
    bounds: { minX: 0, maxX: 4, minZ: 0, maxZ: 6, minY: 0, maxY: 3 }, padding: 0.2, obstacles: [wall],
  });
  assert.ok(view.position.x < wall.minX, `camera x ${view.position.x}`);
  assert.ok(segmentClear({ x: 1.8, y: 1.1, z: 3 }, view.position, [wall]));
});
