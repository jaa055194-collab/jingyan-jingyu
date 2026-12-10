import assert from 'node:assert/strict';
import test from 'node:test';
import * as P from '../web/src/player.js';

const WORLD = { minX: -10, maxX: 10, minZ: -10, maxZ: 10, boxes: [{ minX: 2, maxX: 6, minZ: -2, maxZ: 2 }] };
const OPEN = { minX: -10, maxX: 10, minZ: -10, maxZ: 10, boxes: [] };

test('an idle stick leaves the player where it is', () => {
  const p = P.createPlayer(1, 2);
  P.stepPlayer(p, { x: 0, z: 0 }, 0.5, WORLD);
  assert.deepEqual({ x: p.x, z: p.z, moving: p.moving }, { x: 1, z: 2, moving: false });
});

test('walking covers speed times time and turns the player to the heading', () => {
  const p = P.createPlayer(0, 0);
  P.stepPlayer(p, { x: 1, z: 0 }, 1, OPEN);
  assert.ok(Math.abs(p.x - P.WALK_SPEED) < 1e-9 && Math.abs(p.z) < 1e-9);
  assert.equal(p.moving, true);
  assert.ok(Math.abs(p.yaw - Math.PI / 2) < 1e-9);
  assert.equal(P.headingOf(0, 1), 0);
});

test('a shorter stick vector walks slower', () => {
  const p = P.createPlayer(0, 0);
  P.stepPlayer(p, { x: 0, z: 0.5 }, 1, OPEN);
  assert.ok(Math.abs(p.z - P.WALK_SPEED / 2) < 1e-9);
});

test('a villa box pushes the player out and reports blocked', () => {
  const p = P.createPlayer(1, 0);
  P.stepPlayer(p, { x: 1, z: 0 }, 1, WORLD); // would reach x = 3.2, inside the box
  assert.equal(p.blocked, true);
  assert.ok(p.x <= 2 - P.PLAYER_RADIUS + 1e-9);
  assert.ok(Math.abs(p.z) < 1e-9);
});

test('a player inside a box leaves through the nearest side', () => {
  const p = P.createPlayer(2.1, 0);
  P.stepPlayer(p, { x: 0, z: 0.01 }, 0.1, WORLD);
  assert.equal(p.blocked, true);
  assert.ok(Math.abs(p.x - (2 - P.PLAYER_RADIUS)) < 1e-6);
});

test('the street rectangle keeps the player inside', () => {
  const p = P.createPlayer(9.9, 0);
  P.stepPlayer(p, { x: 1, z: 0 }, 1, WORLD);
  assert.equal(p.blocked, true);
  assert.ok(p.x <= 10 - P.PLAYER_RADIUS + 1e-9);
});

test('correctPlayer blends small errors and snaps large ones', () => {
  const p = P.createPlayer(0, 0);
  const d = P.correctPlayer(p, { x: 0.2, z: 0 });
  assert.ok(Math.abs(d - 0.2) < 1e-9);
  assert.ok(p.x > 0 && p.x < 0.2);
  const q = P.createPlayer(0, 0);
  P.correctPlayer(q, { x: 3, z: -4, yaw: 1 });
  assert.deepEqual({ x: q.x, z: q.z, yaw: q.yaw }, { x: 3, z: -4, yaw: 1 });
  const r = P.createPlayer(1, 1);
  assert.equal(P.correctPlayer(r, { x: NaN, z: 0 }), 0);
  assert.deepEqual({ x: r.x, z: r.z }, { x: 1, z: 1 });
});
