import assert from 'node:assert/strict';
import test from 'node:test';
import { createInputController } from '../web/src/controls.js';

// 100 px wide stick centred at (100, 100): local x/y in 0..100, viewport origin 50,50.
const RECT = { left: 50, top: 50, width: 100, height: 100 };
const onStick = (x, y) => ({ pointerId: 1, x, y, onStick: true, rect: RECT });
const onCanvas = (pointerId, x = 0, y = 0) => ({ pointerId, x, y, onStick: false, rect: RECT });

function make() {
  const events = [];
  const input = createInputController({ onChange: (stick, reason) => events.push({ stick, reason }) });
  return { input, events };
}

test('a sole pointer on the stick moves the character and reporting tracks the knob', () => {
  const { input, events } = make();
  assert.equal(input.pointerDown(onStick(100, 20)), true);
  assert.equal(input.activePointerId, 1);
  assert.equal(input.stick.active, true);
  assert.ok(input.stick.magnitude > 0.7);
  assert.ok(input.knob.x === 0 && input.knob.y < 0);
  input.pointerMove({ pointerId: 1, x: 130, y: 100, rect: RECT });
  assert.equal(input.stick.active, true);
  assert.ok(input.stick.x > 0.5);
  assert.equal(input.pointerUp({ pointerId: 1 }), true);
  assert.equal(input.stick.active, false);
  assert.deepEqual(input.knob, { x: 0, y: 0 });
  assert.ok(events.some((e) => e.reason === 'release'));
});

test('a pointer that lands off the stick never moves the character', () => {
  const { input } = make();
  assert.equal(input.pointerDown(onCanvas(7, 10, 10)), false);
  assert.equal(input.activePointerId, null);
  assert.equal(input.stick.active, false);
  assert.equal(input.pointerUp({ pointerId: 7 }), false);
});

test('a second simultaneous pointer clears input with multitouch and locks until every pointer lifts', () => {
  const { input, events } = make();
  input.pointerDown(onStick(100, 10));
  assert.equal(input.stick.active, true);
  // Any second finger anywhere (e.g. on the camera canvas) cancels the walk.
  assert.equal(input.pointerDown(onCanvas(2, 300, 300)), false);
  assert.equal(input.stick.active, false);
  assert.equal(input.activePointerId, null);
  assert.ok(events.some((e) => e.reason === 'multitouch'));
  // The original finger keeps moving: it must not drive the stick again.
  assert.equal(input.pointerMove({ pointerId: 1, x: 150, y: 50, rect: RECT }), false);
  assert.equal(input.stick.active, false);
  // Lifting one finger still leaves the other down: still locked, no walking.
  input.pointerUp({ pointerId: 2 });
  assert.equal(input.stick.active, false);
  assert.equal(input.pointerDown(onStick(100, 20)), false);
  assert.equal(input.stick.active, false);
  // Lift everything, then a fresh touch works.
  input.pointerUp({ pointerId: 1 });
  assert.equal(input.pointerDown(onStick(100, 20)), true);
  assert.equal(input.stick.active, true);
});

test('the matching pointer id alone releases the stick; stray pointer ups are ignored', () => {
  const { input } = make();
  input.pointerDown(onStick(100, 20));
  assert.equal(input.pointerUp({ pointerId: 99 }), false);
  assert.equal(input.stick.active, true);
  assert.equal(input.pointerUp({ pointerId: 1, cancel: true }), true);
  assert.equal(input.stick.active, false);
});

test('blur / page hide suspends input and drops all tracked pointers', () => {
  const { input, events } = make();
  input.pointerDown(onStick(100, 20));
  input.suspend('blur');
  assert.equal(input.stick.active, false);
  assert.equal(input.pointerCount, 0);
  assert.ok(events.some((e) => e.reason === 'blur'));
  // A move from the old pointer after focus returns cannot restart walking.
  assert.equal(input.pointerMove({ pointerId: 1, x: 140, y: 100, rect: RECT }), false);
  assert.equal(input.stick.active, false);
  // After the blur the next fresh touch starts a new walk.
  assert.equal(input.pointerDown(onStick(100, 20)), true);
  assert.equal(input.stick.active, true);
});

test('room switches clear input and do not resume from a still-held pointer', () => {
  const { input, events } = make();
  input.pointerDown(onStick(100, 20));
  input.clear('room_switch');
  assert.equal(input.stick.active, false);
  assert.deepEqual(input.knob, { x: 0, y: 0 });
  assert.ok(events.some((e) => e.reason === 'room_switch'));
  assert.equal(input.pointerMove({ pointerId: 1, x: 150, y: 20, rect: RECT }), false);
  assert.equal(input.stick.active, false);
  input.pointerUp({ pointerId: 1 });
  assert.equal(input.pointerDown(onStick(100, 20)), true);
});

test('lost pointer capture clears the matching active pointer exactly once', () => {
  const { input, events } = make();
  input.pointerDown(onStick(100, 20));
  assert.equal(input.lostCapture({ pointerId: 42 }), false);
  assert.equal(input.stick.active, true);
  assert.equal(input.lostCapture({ pointerId: 1 }), true);
  assert.equal(input.stick.active, false);
  assert.ok(events.some((e) => e.reason === 'lostcapture'));
  assert.equal(input.lostCapture({ pointerId: 1 }), false);
});

test('disabling the controls clears movement and rejects new walking', () => {
  const { input, events } = make();
  input.pointerDown(onStick(100, 20));
  input.setEnabled(false);
  assert.equal(input.stick.active, false);
  assert.ok(events.some((e) => e.reason === 'disabled'));
  assert.equal(input.pointerDown(onStick(100, 20)), false);
  input.setEnabled(true);
  assert.equal(input.pointerDown(onStick(100, 20)), true);
  assert.equal(input.stick.active, true);
});

test('an idle centre touch reports no movement and does not emit a fake move', () => {
  const { input, events } = make();
  input.pointerDown(onStick(100, 100));
  assert.equal(input.stick.active, false);
  assert.equal(input.activePointerId, 1);
  const before = events.length;
  input.pointerMove({ pointerId: 1, x: 100, y: 100, rect: RECT });
  assert.equal(input.stick.active, false);
  // The pointer still owns the stick, so dragging away from the centre starts walking.
  input.pointerMove({ pointerId: 1, x: 100, y: 40, rect: RECT });
  assert.equal(input.stick.active, true);
  assert.ok(events.length > before);
});
