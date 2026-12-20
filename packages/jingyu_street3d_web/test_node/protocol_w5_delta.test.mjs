import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import * as P from '../web/src/protocol.js';
import { createDemoHost, createW5State, reduceW5Interact } from '../web/src/demo-host.js';

const friendSpace = {
  spaceId: 'friend-home', version: 4, style: 'modern', relation: 'friend',
  rooms: [{ roomId: 'ldk', name: '客厅', furniture: [] }],
};
const resident = (extra = {}) => ({ residentId: 'host-ai', spaceId: 'friend-home', x: 0, y: 0, z: 0, motion: 'idle', role: 'own_ai', ...extra });

describe('W5 GPT delta: authorized visitor home and control generations', () => {
  test('home accepts an authorized visitor payload and keeps viewer/host/allowed/epoch', () => {
    const checked = P.validateHome({
      space: friendSpace, residents: [resident(), resident({ residentId: 'viewer', role: 'visitor' })],
      viewerId: 'viewer', hostSpaceId: 'friend-home', allowedInteractions: ['door', 'light', 'seat'],
      generation: 7, epoch: 3, controlGen: 9, roomId: 'ldk',
    });
    assert.deepEqual(checked.errors, []);
    assert.deepEqual([checked.home.viewerId, checked.home.hostSpaceId, checked.home.epoch, checked.home.controlGen, checked.home.visitor],
      ['viewer', 'friend-home', 3, 9, true]);
    assert.deepEqual(checked.home.allowedInteractions, ['door', 'light', 'seat']);
    assert.deepEqual(checked.home.residents.map((r) => r.residentId), ['host-ai', 'viewer']);
  });

  test('visitor home rejects an unauthorized target, item scope or mismatched host space', () => {
    for (const payload of [
      { space: friendSpace, residents: [], viewerId: 'viewer', hostSpaceId: 'other-home', allowedInteractions: ['door'] },
      { space: friendSpace, residents: [], viewerId: 'viewer', hostSpaceId: 'friend-home', allowedInteractions: ['door', 'light', 'seat', 'item'] },
      { space: friendSpace, residents: [], hostSpaceId: 'friend-home', allowedInteractions: ['door'] },
      { space: friendSpace, residents: [], viewerId: 'viewer', hostSpaceId: 'friend-home' },
    ]) {
      assert.equal(P.validateHome(payload).home, null, JSON.stringify(payload));
    }
    // The old own-home gate remains: a friend payload without authorization is still refused.
    assert.equal(P.validateHome({ space: friendSpace, residents: [] }).home, null);
  });

  test('interact and receipt carry slotId, generation and controlGen without changing old fields', () => {
    assert.deepEqual(P.interactPayload({ requestId: 'r1', action: 'seat.sit', objectId: 'furn:StudyChair', slotId: '0', generation: 7, controlGen: 9 }), {
      requestId: 'r1', action: 'seat.sit', objectId: 'furn:StudyChair', slotId: '0', generation: 7, controlGen: 9,
    });
    const checked = P.validateInteractState({
      requestId: 'r1', commandId: 'c1', action: 'seat.sit', objectId: 'furn:StudyChair', slotId: '0', status: 'completed',
      state: 'occupied', objectRevision: 2, layoutVersion: 1, generation: 7, controlGen: 9,
    });
    assert.deepEqual(checked.errors, []);
    assert.deepEqual([checked.receipt.slotId, checked.receipt.generation, checked.receipt.controlGen], ['0', 7, 9]);
    for (const bad of [{ generation: -1 }, { controlGen: 1.5 }, { slotId: 'x'.repeat(65) }]) {
      assert.equal(P.validateInteractState({ commandId: 'c1', action: 'seat.sit', objectId: 'furn:StudyChair', status: 'completed', objectRevision: 2, layoutVersion: 1, ...bad }).receipt, null, JSON.stringify(bad));
    }
  });

  test('object-state preserves an optional seat slot id', () => {
    const object = { objectId: 'furn:StudyChair', kind: 'seat', roomId: 'study', revision: 1, state: 'available', slotId: '0' };
    assert.equal(P.validateObjectState(object).object.slotId, '0');
    assert.match(P.validateObjectState({ ...object, slotId: 'bad slot' }).errors.join('|'), /slotId/);
  });
});

describe('W5 synthetic visitor authority', () => {
  test('visitor objects allow light/seat but reject pick/place with forbidden', () => {
    const state = createW5State({ visitor: true });
    assert.deepEqual(state.allowedInteractions, ['door', 'light', 'seat']);
    assert.equal(reduceW5Interact(state, { requestId: 'r1', action: 'light.toggle', objectId: 'light:ldk:ceiling', expectedObjectRevision: 1, layoutVersion: 1 }).receipt.status, 'completed');
    assert.equal(reduceW5Interact(state, { requestId: 'r2', action: 'seat.sit', objectId: 'furn:LivingArmchair', expectedObjectRevision: 1, layoutVersion: 1 }).receipt.status, 'completed');
    const pick = reduceW5Interact(state, { requestId: 'r3', action: 'item.pick', objectId: 'furn:PlantLivingNE', expectedObjectRevision: 1, layoutVersion: 1 });
    assert.deepEqual([pick.receipt.status, pick.receipt.reason], ['rejected', 'forbidden']);
    assert.equal(pick.state, state);
  });

  test('visitor home advertises viewer/host scopes and the new foyer safe point', () => {
    const queue = [];
    const got = [];
    const host = createDemoHost({ home: true, w5: true, visitor: true, deliver: (fn) => queue.push(fn), every: () => 1, cancel: () => {} });
    host.onmessage = (event) => got.push(JSON.parse(event.data));
    host.postMessage(JSON.stringify({ v: 1, type: 'hello', payload: {} }));
    while (queue.length) queue.shift()();
    const home = got.find((m) => m.type === 'home').payload;
    assert.deepEqual([home.viewerId, home.hostSpaceId, home.allowedInteractions, home.safePoint.roomId, home.safePoint.x, home.safePoint.z],
      ['demo-viewer', 'demo-home-3', ['door', 'light', 'seat'], 'foyer', 10.5, -6]);
    assert.equal(home.space.relation, 'friend');
  });
});
