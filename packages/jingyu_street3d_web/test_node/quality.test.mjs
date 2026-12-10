import assert from 'node:assert/strict';
import test from 'node:test';
import * as Q from '../web/src/quality.js';

test('normalizeQuality keeps the three tiers and falls back to high', () => {
  for (const q of ['low', 'mid', 'high']) assert.equal(Q.normalizeQuality(q), q);
  for (const bad of ['ultra', '', null, undefined, 3]) assert.equal(Q.normalizeQuality(bad), 'high');
});

test('pixelRatioFor caps each tier and never exceeds the device ratio', () => {
  assert.equal(Q.pixelRatioFor('low', 3), 1);
  assert.equal(Q.pixelRatioFor('mid', 3), 1.5);
  assert.equal(Q.pixelRatioFor('high', 3), 2);
  assert.equal(Q.pixelRatioFor('high', 1.25), 1.25);
  assert.equal(Q.pixelRatioFor('mid', 1), 1);
  assert.equal(Q.pixelRatioFor('nonsense', 2.75), 2);
  assert.equal(Q.pixelRatioFor('high', 0), 1);
  assert.equal(Q.pixelRatioFor('high', undefined), 1);
});

test('clampRenderScale keeps the scale inside the ladder', () => {
  assert.equal(Q.clampRenderScale(1), 1);
  assert.equal(Q.clampRenderScale(0.6), 0.6);
  assert.equal(Q.clampRenderScale(0.1), 0.6);
  assert.equal(Q.clampRenderScale(2), 1);
  assert.equal(Q.clampRenderScale('x'), 1);
});

test('stepRenderScale walks the ladder and stops at both ends', () => {
  assert.equal(Q.stepRenderScale(1, -1), 0.85);
  assert.equal(Q.stepRenderScale(0.85, -1), 0.7);
  assert.equal(Q.stepRenderScale(0.7, -1), 0.6);
  assert.equal(Q.stepRenderScale(0.6, -1), 0.6);
  assert.equal(Q.stepRenderScale(0.6, 1), 0.7);
  assert.equal(Q.stepRenderScale(1, 1), 1);
  assert.equal(Q.stepRenderScale(0.8, -1), 0.85);
});

test('adaptRenderScale steps down after slow windows and back up after fast ones', () => {
  let s = { scale: 1, slow: 0, fast: 0 };
  s = Q.adaptRenderScale(s, 55);
  s = Q.adaptRenderScale(s, 55);
  assert.equal(s.scale, 1);
  s = Q.adaptRenderScale(s, 55);
  assert.equal(s.scale, 0.85);
  assert.equal(s.slow, 0);
  for (let i = 0; i < 6; i += 1) s = Q.adaptRenderScale(s, 20);
  assert.equal(s.scale, 1);
  assert.equal(s.fast, 0);
});

test('adaptRenderScale ignores unusable averages and resets counters in the middle band', () => {
  let s = { scale: 0.85, slow: 2, fast: 4 };
  assert.deepEqual(Q.adaptRenderScale(s, 0), s);
  assert.deepEqual(Q.adaptRenderScale(s, NaN), s);
  s = Q.adaptRenderScale(s, 37);
  assert.deepEqual(s, { scale: 0.85, slow: 0, fast: 0 });
  assert.deepEqual(Q.adaptRenderScale(undefined, 37), { scale: 1, slow: 0, fast: 0 });
});
