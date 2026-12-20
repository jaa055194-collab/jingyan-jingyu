import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import {
  FIXED_ACTIONS, actionPrecondition, advanceAction, beginAction, cancelAction,
  createActionState, settleAction,
} from '../web/src/fixed-actions.js';

const request = (action, objectId, requestId = 'r1') => ({ requestId, action, objectId });
const receipt = (action, objectId, extra = {}) => ({
  requestId: 'r1', commandId: `cmd-${action}`, action, objectId,
  status: 'completed', objectRevision: 2, layoutVersion: 1, ...extra,
});

describe('fixed action table and preconditions', () => {
  test('the five host actions have bounded programmatic stages and no clip dependency', () => {
    assert.deepEqual(Object.keys(FIXED_ACTIONS), ['light.toggle', 'seat.sit', 'seat.stand', 'item.pick', 'item.place']);
    for (const [name, def] of Object.entries(FIXED_ACTIONS)) {
      assert.ok(def.stages.length > 0, name);
      assert.ok(def.stages.every((stage) => stage.durationMs > 0 && typeof stage.pose === 'string'), name);
      assert.equal(def.animationClip, null, `${name} must not pretend a VRMA/clip exists`);
      assert.equal(def.authoritative, true);
    }
  });

  test('preconditions reject sitting while holding and placing without the held object', () => {
    const standing = createActionState();
    assert.equal(actionPrecondition(standing, request('seat.sit', 'furn:chair')), null);
    const holding = createActionState({ heldObjectId: 'furn:plant' });
    assert.equal(actionPrecondition(holding, request('seat.sit', 'furn:chair')), 'object_in_use');
    assert.equal(actionPrecondition(holding, request('item.place', 'furn:other')), 'not_holding');
    assert.equal(actionPrecondition(holding, request('item.place', 'furn:plant')), null);
    assert.equal(actionPrecondition(standing, request('seat.stand', 'furn:chair')), 'not_seated');
  });
});

describe('one authoritative action at a time', () => {
  test('a sit request stays standing and does not claim the seat before its receipt', () => {
    const initial = createActionState();
    const started = beginAction(initial, request('seat.sit', 'furn:chair'), 100);
    assert.equal(started.ok, true);
    assert.equal(started.state.pending.requestId, 'r1');
    assert.equal(started.state.pose, 'idle');
    assert.equal(started.state.seatedObjectId, null);
    assert.equal(beginAction(started.state, request('light.toggle', 'light:ldk:ceiling', 'r2'), 110).reason, 'object_in_use');
  });

  test('only a matching completed receipt lands the actor on the authoritative seat', () => {
    const pending = beginAction(createActionState(), request('seat.sit', 'furn:chair'), 100).state;
    const late = settleAction(pending, receipt('seat.sit', 'furn:chair', { requestId: 'old' }), 150);
    assert.equal(late.applied, false);
    assert.equal(late.state, pending);
    const done = settleAction(pending, receipt('seat.sit', 'furn:chair', {
      state: 'occupied', landing: { roomId: 'ldk', x: 0.9, z: -5.7, yaw: 1.2 }, claimId: 'claim-1',
    }), 180);
    assert.equal(done.applied, true);
    assert.equal(done.state.pending, null);
    assert.equal(done.state.pose, 'sit');
    assert.equal(done.state.seatedObjectId, 'furn:chair');
    assert.deepEqual(done.state.landing, { roomId: 'ldk', x: 0.9, z: -5.7, yaw: 1.2 });
    assert.equal(advanceAction(done.state, 1000).pose, 'sit');
  });

  test('seat_occupied rejection recovers to standing and never enters sit', () => {
    const pending = beginAction(createActionState(), request('seat.sit', 'furn:chair'), 0).state;
    const rejected = settleAction(pending, receipt('seat.sit', 'furn:chair', {
      status: 'rejected', reason: 'seat_occupied', state: 'occupied',
    }), 120);
    assert.equal(rejected.applied, true);
    assert.equal(rejected.state.pending, null);
    assert.equal(rejected.state.pose, 'idle');
    assert.equal(rejected.state.seatedObjectId, null);
    assert.equal(rejected.state.lastReceipt.reason, 'seat_occupied');
    assert.equal(advanceAction(rejected.state, 500).phase, 'stable');
  });

  test('stand completion uses the host landing and returns to idle', () => {
    const seated = createActionState({ seatedObjectId: 'furn:chair' });
    const pending = beginAction(seated, request('seat.stand', 'furn:chair'), 0).state;
    assert.equal(pending.pose, 'sit');
    const done = settleAction(pending, receipt('seat.stand', 'furn:chair', {
      state: 'available', landing: { roomId: 'ldk', x: 0.8, z: -4.6, yaw: 0 },
    }), 100);
    assert.equal(done.state.seatedObjectId, null);
    assert.equal(done.state.pose, 'idle');
    assert.equal(done.state.landing.x, 0.8);
  });
});

describe('pick/place presentation never moves an item optimistically', () => {
  test('pick completion enters carry and place completion releases to idle', () => {
    const pendingPick = beginAction(createActionState(), request('item.pick', 'furn:plant'), 0).state;
    assert.equal(pendingPick.pose, 'reach');
    assert.equal(pendingPick.heldObjectId, null);
    const carried = settleAction(pendingPick, receipt('item.pick', 'furn:plant', { state: 'held' }), 150).state;
    assert.equal(carried.pose, 'carry');
    assert.equal(carried.heldObjectId, 'furn:plant');
    assert.equal(advanceAction(carried, 1000).pose, 'carry');

    const pendingPlace = beginAction(carried, request('item.place', 'furn:plant', 'r2'), 1200).state;
    assert.equal(pendingPlace.pose, 'carry');
    const placed = settleAction(pendingPlace, receipt('item.place', 'furn:plant', {
      requestId: 'r2', state: 'placed', landing: { roomId: 'ldk', x: -2.5, z: -5, yaw: 0.4 },
    }), 1350).state;
    assert.equal(placed.heldObjectId, null);
    assert.equal(placed.pose, 'release');
    assert.equal(advanceAction(placed, 1700).pose, 'idle');
  });

  test('a rejected place cancels the motion back to carry without clearing authority', () => {
    const held = createActionState({ heldObjectId: 'furn:plant' });
    const pending = beginAction(held, request('item.place', 'furn:plant'), 0).state;
    const rejected = settleAction(pending, receipt('item.place', 'furn:plant', {
      status: 'rejected', reason: 'furniture_collision', state: 'held',
    }), 100).state;
    assert.equal(rejected.heldObjectId, 'furn:plant');
    assert.equal(rejected.pose, 'carry');
    assert.equal(rejected.lastReceipt.reason, 'furniture_collision');
  });
});

describe('freeze, recovery and timeout', () => {
  test('pause cancels pending without inventing a release; a fresh home clears old context', () => {
    const held = createActionState({ heldObjectId: 'furn:plant' });
    const pending = beginAction(held, request('item.place', 'furn:plant'), 0).state;
    const paused = cancelAction(pending, 'pause');
    assert.equal(paused.pending, null);
    assert.equal(paused.heldObjectId, 'furn:plant');
    assert.equal(paused.lastReceipt.reason, 'pause');
    const fresh = cancelAction(paused, 'reload', { clearContext: true });
    assert.equal(fresh.heldObjectId, null);
    assert.equal(fresh.seatedObjectId, null);
    assert.equal(fresh.pose, 'idle');
  });

  test('an unanswered request expires to a recovering state instead of pending forever', () => {
    const pending = beginAction(createActionState(), request('light.toggle', 'light:ldk:ceiling'), 100).state;
    assert.equal(advanceAction(pending, 5000).pending.requestId, 'r1');
    const expired = advanceAction(pending, 10101);
    assert.equal(expired.pending, null);
    assert.equal(expired.lastReceipt.reason, 'timeout');
    assert.equal(expired.pose, 'idle');
  });
});
