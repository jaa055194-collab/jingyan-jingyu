import assert from 'node:assert/strict';
import test from 'node:test';
import {
  nearestOccluder, normalize3, pickNearest, rayBoxDistance, raySphereDistance,
} from '../web/src/picking.js';

const ORIGIN = { x: 0, y: 0, z: 0 };
const FORWARD = { x: 0, y: 0, z: 1 };
const box = (minX, maxX, minY, maxY, minZ, maxZ) => ({ minX, maxX, minY, maxY, minZ, maxZ });

test('normalize3 returns a unit vector and tolerates zero input', () => {
  const n = normalize3(3, 0, 4);
  assert.ok(Math.abs(n.x - 0.6) < 1e-12 && Math.abs(n.z - 0.8) < 1e-12);
  assert.deepEqual(normalize3(0, 0, 0), { x: 0, y: 0, z: 1 });
  assert.deepEqual(normalize3(NaN, 0, 0), { x: 0, y: 0, z: 1 });
});

test('rayBoxDistance hits the near face, honours maxDistance and misses cleanly', () => {
  const b = box(-1, 1, -1, 1, 5, 7);
  assert.equal(rayBoxDistance(ORIGIN, FORWARD, b), 5);
  assert.equal(rayBoxDistance(ORIGIN, FORWARD, b, 4.9), null);
  assert.equal(rayBoxDistance(ORIGIN, FORWARD, b, 5), 5);
  assert.equal(rayBoxDistance(ORIGIN, { x: 0, y: 1, z: 0 }, b), null);
  // Parallel to a plane outside the slab: miss.
  assert.equal(rayBoxDistance({ x: 2, y: 0, z: 0 }, FORWARD, b), null);
  // Origin inside the box returns 0.
  assert.equal(rayBoxDistance({ x: 0, y: 0, z: 6 }, FORWARD, b), 0);
  // Behind the ray: miss.
  assert.equal(rayBoxDistance(ORIGIN, { x: 0, y: 0, z: -1 }, b), null);
});

test('raySphereDistance hits near/far and misses', () => {
  const s = { x: 0, y: 0, z: 6, r: 2 };
  assert.equal(raySphereDistance(ORIGIN, FORWARD, s), 4);
  assert.equal(raySphereDistance(ORIGIN, FORWARD, s, 3.9), null);
  assert.equal(raySphereDistance(ORIGIN, { x: 0, y: 3, z: 0 }, s), null);
  assert.equal(raySphereDistance({ x: 0, y: 0, z: 5 }, FORWARD, s), 0);
  assert.equal(raySphereDistance(ORIGIN, FORWARD, { x: 0, y: 0, z: 6, r: 0 }), null);
});

test('pickNearest returns the closest target regardless of list order', () => {
  const targets = [
    { id: 'far', kind: 'villa', box: box(-1, 1, -1, 1, 10, 12) },
    { id: 'near', kind: 'door', box: box(-1, 1, -1, 1, 3, 3.4) },
    { id: 'sphere', kind: 'resident', sphere: { x: 0, y: 0, z: 6, r: 0.8 } },
  ];
  const hit = pickNearest(ORIGIN, FORWARD, targets);
  assert.equal(hit.target.id, 'near');
  assert.ok(Math.abs(hit.distance - 3) < 1e-12);
  assert.ok(Math.abs(hit.point.z - 3) < 1e-12);
});

test('pickNearest keeps the earlier target on exact ties', () => {
  const a = { id: 'a', kind: 'door', box: box(-1, 1, -1, 1, 4, 4.2) };
  const b = { id: 'b', kind: 'furniture', box: box(-1, 1, -1, 1, 4, 4.2) };
  assert.equal(pickNearest(ORIGIN, FORWARD, [a, b]).target.id, 'a');
  assert.equal(pickNearest(ORIGIN, FORWARD, [b, a]).target.id, 'b');
});

test('occluders hide targets behind them and block ties at their surface', () => {
  const door = { id: 'door', kind: 'door', box: box(-1, 1, -1, 1, 2.9, 3) };
  const wall = box(-2, 2, -2, 2, 2.5, 2.7);
  assert.equal(pickNearest(ORIGIN, FORWARD, [door], { occluders: [wall] }), null);
  // A target in front of the wall is still pickable.
  const near = { id: 'lamp', kind: 'furniture', box: box(-0.5, 0.5, -0.5, 0.5, 1, 1.2) };
  assert.equal(pickNearest(ORIGIN, FORWARD, [door, near], { occluders: [wall] }).target.id, 'lamp');
  assert.equal(nearestOccluder(ORIGIN, FORWARD, [wall]), 2.5);
  assert.equal(nearestOccluder(ORIGIN, FORWARD, []), Infinity);
});

test('ground or empty-space rays hit nothing', () => {
  const villas = [{ id: 'villa', kind: 'villa', box: box(-4.5, 4.5, 0.5, 6.5, 0, 7) }];
  // A ray aimed down in front of the villa: no hit.
  const down = normalize3(0, -1, 0.2);
  assert.equal(pickNearest({ x: 0, y: 10, z: -10 }, down, villas, { maxDistance: 30 }), null);
  assert.equal(pickNearest(ORIGIN, FORWARD, [], {}), null);
});

test('maxDistance bounds the pick', () => {
  const targets = [{ id: 'far', kind: 'villa', box: box(-1, 1, -1, 1, 20, 22) }];
  assert.equal(pickNearest(ORIGIN, FORWARD, targets, { maxDistance: 19 }), null);
  assert.equal(pickNearest(ORIGIN, FORWARD, targets, { maxDistance: 21 }).target.id, 'far');
});
