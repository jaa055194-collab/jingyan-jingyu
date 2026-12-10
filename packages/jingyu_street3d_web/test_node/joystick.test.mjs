import assert from 'node:assert/strict';
import test from 'node:test';
import * as J from '../web/src/joystick.js';

test('stickVector is idle inside the dead zone and at the centre', () => {
  assert.deepEqual(J.stickVector(0, 0), { x: 0, y: 0, active: false, magnitude: 0 });
  assert.deepEqual(J.stickVector(5, -5, 56), { x: 0, y: 0, active: false, magnitude: 0 });
  assert.equal(J.stickVector(NaN, 1).active, false);
});

test('stickVector grows from the dead zone to 1 at the rim and never beyond', () => {
  const half = J.stickVector(0, -J.STICK_RADIUS_PX * (J.DEAD_ZONE + (1 - J.DEAD_ZONE) / 2));
  assert.equal(half.active, true);
  assert.ok(Math.abs(half.magnitude - 0.5) < 1e-9);
  assert.ok(Math.abs(half.y + 0.5) < 1e-9);
  const rim = J.stickVector(0, -J.STICK_RADIUS_PX);
  assert.ok(Math.abs(rim.magnitude - 1) < 1e-9);
  const beyond = J.stickVector(0, -J.STICK_RADIUS_PX * 3);
  assert.ok(Math.abs(beyond.magnitude - 1) < 1e-9);
  assert.ok(Math.abs(Math.hypot(beyond.x, beyond.y) - 1) < 1e-9);
});

test('stickVector keeps the pointer direction', () => {
  const v = J.stickVector(40, 0, 56);
  assert.ok(v.x > 0 && Math.abs(v.y) < 1e-12);
  const d = J.stickVector(-30, 30, 56);
  assert.ok(d.x < 0 && d.y > 0 && Math.abs(d.x + d.y) < 1e-9);
});

test('moveVector maps screen up to away from the camera for every azimuth', () => {
  for (const az of [0, 0.7, Math.PI / 2, Math.PI, -Math.PI / 2]) {
    const up = J.moveVector({ x: 0, y: -1, active: true, magnitude: 1 }, az);
    assert.ok(Math.abs(up.x + Math.sin(az)) < 1e-9 && Math.abs(up.z + Math.cos(az)) < 1e-9, `az ${az}`);
    const right = J.moveVector({ x: 1, y: 0, active: true, magnitude: 1 }, az);
    assert.ok(Math.abs(right.x - Math.cos(az)) < 1e-9 && Math.abs(right.z + Math.sin(az)) < 1e-9, `az ${az}`);
  }
});

test('moveVector is zero for an idle stick and scales with the magnitude', () => {
  assert.deepEqual(J.moveVector({ x: 0, y: 0, active: false, magnitude: 0 }, 1), { x: 0, z: 0 });
  assert.deepEqual(J.moveVector(null, 1), { x: 0, z: 0 });
  const half = J.moveVector({ x: 0, y: -0.5, active: true, magnitude: 0.5 }, 0);
  assert.ok(Math.abs(Math.hypot(half.x, half.z) - 0.5) < 1e-9);
});
