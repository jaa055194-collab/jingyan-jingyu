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

test('walk speed matches the host walk authority default (2.0 m/s)', () => {
  assert.equal(P.WALK_SPEED, 2.0);
});

test('rememberPending keeps bounded sorted predictions and ignores bad input', () => {
  const pending = [];
  P.rememberPending(pending, { seq: 3, x: 3, z: 0 }, 3);
  P.rememberPending(pending, { seq: 1, x: 1, z: 0 }, 3);
  P.rememberPending(pending, { seq: 2, x: 2, z: 0 }, 3);
  assert.deepEqual(pending.map((p) => p.seq), [1, 2, 3]);
  P.rememberPending(pending, { seq: 4, x: 4, z: 0 }, 3);
  assert.deepEqual(pending.map((p) => p.seq), [2, 3, 4]);
  P.rememberPending(pending, { seq: -1, x: 0, z: 0 }, 3);
  P.rememberPending(pending, { seq: 5, x: NaN, z: 0 }, 3);
  assert.deepEqual(pending.map((p) => p.seq), [2, 3, 4]);
});

test('reconcilePlayer preserves later unacknowledged motion when a pre-tick correction arrives', () => {
  const p = P.createPlayer(1, 0);
  const pending = [];
  // Input seq 1 sent when the player had predicted 1 m; it kept walking to 1.4 m while the
  // host's response for seq 1 carried a pre-tick position of 0.8 m.
  P.rememberPending(pending, { seq: 1, x: 1, z: 0 });
  p.x = 1.4;
  const r = P.reconcilePlayer(p, { seq: 1, x: 0.8, z: 0 }, pending);
  assert.equal(r.matched, true);
  assert.equal(r.snapped, false);
  // Error -0.2 m blended 35% into the current 1.4 m, never rewound to 0.8 m.
  assert.ok(Math.abs(p.x - (1.4 - 0.2 * 0.35)) < 1e-9, `x=${p.x}`);
  assert.deepEqual(pending, []);
});

test('reconcilePlayer snaps a large correction and drops acknowledged pending inputs', () => {
  const p = P.createPlayer(5, 0);
  const pending = [];
  P.rememberPending(pending, { seq: 1, x: 1, z: 0 });
  P.rememberPending(pending, { seq: 2, x: 2, z: 0 });
  P.rememberPending(pending, { seq: 3, x: 3, z: 0 });
  const r = P.reconcilePlayer(p, { seq: 2, x: 8, z: -1, yaw: 0.5 }, pending);
  assert.equal(r.matched, true);
  assert.equal(r.snapped, true);
  assert.deepEqual({ x: p.x, z: p.z, yaw: p.yaw }, { x: 8, z: -1, yaw: 0.5 });
  assert.deepEqual(pending.map((e) => e.seq), [3]);
});

test('reconcilePlayer applies an unsolicited host correction directly', () => {
  const p = P.createPlayer(1, 1);
  const pending = [{ seq: 2, x: 2, z: 1 }];
  const r = P.reconcilePlayer(p, { seq: 9, x: 1.1, z: 1 }, pending);
  assert.equal(r.matched, false);
  assert.equal(pending.length, 1, 'unrelated pending inputs survive');
  assert.ok(p.x > 1 && p.x < 1.1);
  const bad = P.reconcilePlayer(p, { seq: 10, x: Infinity, z: 0 }, pending);
  assert.equal(bad.distance, 0);
  assert.deepEqual({ x: p.x, z: p.z }, { x: p.x, z: p.z });
});

test('a matched correction with no positional error still applies the authoritative yaw', () => {
  const p = P.createPlayer(2, 2);
  const pending = [];
  P.rememberPending(pending, { seq: 4, x: 2, z: 2 });
  const r = P.reconcilePlayer(p, { seq: 4, x: 2, z: 2, yaw: 1.25 }, pending);
  assert.equal(r.matched, true);
  assert.equal(r.distance, 0);
  assert.equal(p.yaw, 1.25);
  assert.deepEqual({ x: p.x, z: p.z }, { x: 2, z: 2 });
});
