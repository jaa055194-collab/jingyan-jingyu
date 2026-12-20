import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import * as P from '../web/src/protocol.js';

const space = { spaceId: 'alice', version: 1, style: 'modern', relation: 'self', rooms: [{ roomId: 'ldk', name: '客厅', furniture: [] }] };
const objects = [
  { objectId: 'light:ldk:ceiling', kind: 'light', roomId: 'ldk', revision: 1, state: 'off' },
  { objectId: 'furn:chair', kind: 'seat', roomId: 'ldk', revision: 2, state: 'occupied', occupiedBySelf: true, x: 0.9, z: -5.7, yaw: 0.2 },
  { objectId: 'furn:plant', kind: 'item', roomId: 'ldk', revision: 3, state: 'held', heldBySelf: true, x: 2, z: -7.2 },
];

describe('W5 protocol v1.9', () => {
  test('hello advertises interact and hello-ack explicitly gates interactions', () => {
    assert.equal(P.PROTOCOL_VERSION, '1.9');
    assert.ok(P.helloPayload().caps.includes('interact'));
    assert.equal(P.validateHelloAck({ v: '1.9' }).config.interactions, false);
    assert.equal(P.validateHelloAck({ v: '1.9', config: { interactions: true } }).config.interactions, true);
    const bad = P.validateHelloAck({ v: '1.9', config: { interactions: 'yes' } });
    assert.equal(bad.config.interactions, false);
    assert.deepEqual(bad.errors, ['hello-ack.config.interactions must be a boolean']);
  });

  test('interact builder keeps the frozen field names and bounded target', () => {
    assert.deepEqual(P.interactPayload({ requestId: 'r1', action: 'item.place', objectId: 'furn:plant', target: { x: -2.5, z: -5, yaw: 0.4 }, expectedObjectRevision: 3, layoutVersion: 7 }), {
      requestId: 'r1', action: 'item.place', objectId: 'furn:plant', target: { x: -2.5, z: -5, yaw: 0.4 }, expectedObjectRevision: 3, layoutVersion: 7,
    });
    assert.deepEqual(P.interactPayload({ requestId: 'r2', action: 'light.toggle', objectId: 'light:ldk:ceiling' }), { requestId: 'r2', action: 'light.toggle', objectId: 'light:ldk:ceiling' });
    assert.equal('target' in P.interactPayload({ requestId: 'r3', action: 'item.place', objectId: 'furn:plant', target: { x: NaN, z: 1 } }), false);
  });

  test('home restores objects, safePoint, layoutVersion and generation atomically', () => {
    const checked = P.validateHome({ space, residents: [], objects, safePoint: { x: 0.5, z: 0.2, yaw: 0, roomId: 'ldk', cellId: 'ldk' }, layoutVersion: 7, generation: 9 });
    assert.deepEqual(checked.errors, []);
    assert.deepEqual(checked.home.objects, objects);
    assert.deepEqual(checked.home.safePoint, { x: 0.5, z: 0.2, yaw: 0, roomId: 'ldk', cellId: 'ldk' });
    assert.equal(checked.home.layoutVersion, 7);
    assert.equal(checked.home.generation, 9);
    assert.deepEqual(P.validateHome({ space, residents: [] }).home.objects, []);
  });

  test('object-state and interact-state validators preserve receipt landing and reject malformed states', () => {
    const full = P.validateObjectStateMessage({ objects, layoutVersion: 7, generation: 9 });
    assert.deepEqual(full.errors, []);
    assert.deepEqual(full.objects, objects);
    const done = P.validateInteractState({ requestId: 'r1', commandId: 'c1', action: 'seat.sit', objectId: 'furn:chair', status: 'completed', state: 'occupied', objectRevision: 3, claimId: 'claim-1', landing: { roomId: 'ldk', x: 0.9, z: -5.7, yaw: 0.2 }, layoutVersion: 7 });
    assert.deepEqual(done.errors, []);
    assert.equal(done.receipt.landing.x, 0.9);
    assert.equal(P.validateInteractState({ commandId: 'c2', action: 'seat.sit', objectId: 'furn:chair', status: 'accepted', objectRevision: 3, layoutVersion: 7 }).receipt, null);
    assert.equal(P.validateObjectStateMessage({ objects: [{ ...objects[0], state: 'occupied' }], layoutVersion: 7, generation: 9 }).objects.length, 0);
  });

  test('a carried movable seat is a valid object state and a seat place receipt accepts available', () => {
    const heldSeat = {
      objectId: 'furn:chair', kind: 'seat', roomId: 'ldk', revision: 3, state: 'held', heldBySelf: true,
      x: 0.9, z: -5.7, yaw: 0.2,
    };
    const checked = P.validateObjectState(heldSeat);
    assert.deepEqual(checked.errors, []);
    assert.equal(checked.object.state, 'held');
    assert.equal(checked.object.heldBySelf, true);
    assert.deepEqual(P.validateObjectStateMessage({ objects: [heldSeat], layoutVersion: 7, generation: 9 }).errors, []);
    const placed = P.validateInteractState({
      commandId: 'c-seat-place', action: 'item.place', objectId: 'furn:chair', status: 'completed', state: 'available',
      objectRevision: 4, layoutVersion: 7, landing: { roomId: 'ldk', x: -2, z: -4, yaw: 0.4 },
    });
    assert.deepEqual(placed.errors, []);
    assert.equal(placed.receipt.state, 'available');
  });

  test('the v1.9 spec includes every frozen message and fixes the hello-ack example typo', () => {
    const spec = readFileSync(new URL('../PROTOCOL.md', import.meta.url), 'utf8');
    assert.ok(spec.includes('桥接协议 v1.9'));
    assert.ok(spec.includes('{v:"1.9", config:'));
    for (const value of ['`interact`', '`interact-state`', '`object-state`', '`seat_occupied`', '`host_restart`', 'locked` 是持久权威状态']) assert.ok(spec.includes(value), value);
    assert.ok(spec.includes('`available|occupied|held`'));
    assert.ok(spec.includes('不是宿主进程 `epoch` 字符串'));
    assert.ok(spec.includes('`controlGen` 是页面本地控制代次'));
  });
});
