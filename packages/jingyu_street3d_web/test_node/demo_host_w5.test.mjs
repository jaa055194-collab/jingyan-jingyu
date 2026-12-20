import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { createDemoHost, createW5State, reduceW5Interact } from '../web/src/demo-host.js';
import { validateInteractState, validateObjectStateMessage } from '../web/src/protocol.js';

const req = (action, objectId, extra = {}) => ({ requestId: 'r1', action, objectId, expectedObjectRevision: 1, layoutVersion: 1, ...extra });

describe('pure W5 synthetic authority', () => {
  test('initial scene has a controllable light, available/occupied seats, a movable plant and safePoint', () => {
    const state = createW5State();
    assert.equal(state.layoutVersion, 1);
    assert.ok(state.safePoint && state.objects.some((o) => o.kind === 'light' && o.state === 'off'));
    assert.ok(state.objects.some((o) => o.kind === 'seat' && o.state === 'available'));
    assert.ok(state.objects.some((o) => o.kind === 'seat' && o.state === 'occupied'));
    assert.ok(state.objects.some((o) => o.kind === 'item' && o.state === 'placed'));
  });

  test('light and seat completion advance revision and return a host landing', () => {
    const initial = createW5State();
    const lit = reduceW5Interact(initial, req('light.toggle', 'light:ldk:ceiling'));
    assert.equal(lit.receipt.status, 'completed');
    assert.equal(lit.receipt.state, 'on');
    assert.equal(lit.receipt.objectRevision, 2);
    const seated = reduceW5Interact(lit.state, req('seat.sit', 'furn:LivingArmchair'));
    assert.equal(seated.receipt.status, 'completed');
    assert.equal(seated.receipt.state, 'occupied');
    assert.equal(seated.receipt.landing.roomId, 'ldk');
    assert.equal(seated.state.objects.find((o) => o.objectId === 'furn:LivingArmchair').occupiedBySelf, true);
  });

  test('occupied seat and stale revision are rejected without changing object state', () => {
    const initial = createW5State();
    const occupied = reduceW5Interact(initial, req('seat.sit', 'furn:DineChairS0', { expectedObjectRevision: 2 }));
    assert.equal(occupied.receipt.status, 'rejected');
    assert.equal(occupied.receipt.reason, 'seat_occupied');
    assert.equal(occupied.state, initial);
    const stale = reduceW5Interact(initial, req('light.toggle', 'light:ldk:ceiling', { expectedObjectRevision: 0 }));
    assert.equal(stale.receipt.reason, 'stale_object_revision');
    assert.equal(stale.state, initial);
  });

  test('pick never places early; invalid and valid place targets have deterministic outcomes', () => {
    const initial = createW5State({ actor: { x: 2, z: -6.4, roomId: 'ldk' } });
    const picked = reduceW5Interact(initial, req('item.pick', 'furn:PlantLivingNE'));
    assert.equal(picked.receipt.status, 'completed');
    assert.equal(picked.state.objects.find((o) => o.objectId === 'furn:PlantLivingNE').heldBySelf, true);
    const nearTable = { ...picked.state, actor: { x: 0, z: -2.2, roomId: 'ldk' } };
    const invalid = reduceW5Interact(nearTable, req('item.place', 'furn:PlantLivingNE', { expectedObjectRevision: 2, target: { x: -0.5, z: -2, yaw: 0 } }));
    assert.equal(invalid.receipt.status, 'rejected');
    assert.equal(invalid.receipt.reason, 'furniture_collision');
    assert.equal(invalid.state, nearTable);
    const nearValid = { ...picked.state, actor: { x: -2.2, z: -4.2, roomId: 'ldk' } };
    const valid = reduceW5Interact(nearValid, req('item.place', 'furn:PlantLivingNE', { expectedObjectRevision: 2, target: { x: -2.5, z: -5, yaw: 0.3 } }));
    assert.equal(valid.receipt.status, 'completed');
    assert.deepEqual(valid.receipt.landing, { roomId: 'ldk', x: -2.5, z: -5, yaw: 0.3 });
    const plant = valid.state.objects.find((o) => o.objectId === 'furn:PlantLivingNE');
    assert.deepEqual([plant.state, plant.heldBySelf, plant.x, plant.z], ['placed', false, -2.5, -5]);
  });

  test('busy seat and restart release local claims and restore held items safely', () => {
    const initial = createW5State({ busy: ['furn:LivingArmchair'] });
    const busy = reduceW5Interact(initial, req('seat.sit', 'furn:LivingArmchair'));
    assert.equal(busy.receipt.reason, 'object_in_use');
    const held = reduceW5Interact(createW5State(), req('item.pick', 'furn:PlantLivingNE')).state;
    const restarted = createW5State({ previous: held, restart: true });
    assert.equal(restarted.generation, held.generation + 1);
    assert.ok(restarted.objects.every((o) => !o.occupiedBySelf && !o.heldBySelf));
    assert.equal(restarted.objects.find((o) => o.objectId === 'furn:PlantLivingNE').state, 'placed');
  });
});

describe('createDemoHost W5 bridge', () => {
  function setup() {
    const queue = [];
    const got = [];
    const host = createDemoHost({ home: true, w5: true, deliver: (fn) => queue.push(fn), every: () => 1, cancel: () => {} });
    host.onmessage = (event) => got.push(JSON.parse(event.data));
    const flush = () => { while (queue.length) queue.shift()(); };
    host.postMessage(JSON.stringify({ v: 1, type: 'hello', payload: {} }));
    flush();
    return { host, got, flush };
  }

  test('W5 mode advertises interactions and sends a valid atomic home without affecting ordinary demo', () => {
    const { host, got, flush } = setup();
    assert.equal(got[0].payload.config.interactions, true);
    const home = got.find((m) => m.type === 'home').payload;
    assert.ok(home.objects.length >= 4);
    assert.equal(home.generation, 1);
    host.postMessage(JSON.stringify({ v: 1, type: 'interact', payload: req('light.toggle', 'light:ldk:ceiling') }));
    flush();
    const receipt = got.filter((m) => m.type === 'interact-state').at(-1);
    const objectState = got.filter((m) => m.type === 'object-state').at(-1);
    assert.equal(receipt.payload.status, 'completed');
    assert.equal(receipt.payload.commandId, 'w5-command-r1');
    assert.deepEqual(validateInteractState(receipt.payload).errors, []);
    assert.deepEqual(validateObjectStateMessage(objectState.payload).errors, []);
    assert.equal(objectState.payload.objects.find((o) => o.objectId === 'light:ldk:ceiling').state, 'on');
  });

  test('host controls simulate occupied/busy and restart emits a new-generation home', () => {
    const { host, got, flush } = setup();
    host.w5Occupy('furn:LivingArmchair');
    host.w5Busy('furn:LivingArmchair', true);
    flush();
    host.postMessage(JSON.stringify({ v: 1, type: 'interact', payload: req('seat.sit', 'furn:LivingArmchair', { expectedObjectRevision: 2 }) }));
    flush();
    assert.equal(got.filter((m) => m.type === 'interact-state').at(-1).payload.reason, 'seat_occupied');
    host.w5Restart();
    flush();
    const home = got.filter((m) => m.type === 'home').at(-1).payload;
    assert.equal(home.generation, 2);
    assert.ok(home.objects.every((o) => !o.occupiedBySelf && !o.heldBySelf));
  });
});
