import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import {
  actionForObject, applyInteraction, createObjectStore, getObject, lightVisualProfile, listObjects,
  objectFlags, objectVisualSpec, playerVisualVisible, preflightPlacement, reasonText, replaceObjects, restoreSafePoint,
} from '../web/src/objects.js';

const light = (extra = {}) => ({ objectId: 'light:ldk:ceiling', kind: 'light', roomId: 'ldk', revision: 1, state: 'off', ...extra });
const seat = (extra = {}) => ({ objectId: 'furn:chair', kind: 'seat', roomId: 'ldk', revision: 1, state: 'available', x: 0.9, z: -5.7, yaw: 0, ...extra });
const plant = (extra = {}) => ({ objectId: 'furn:plant', kind: 'item', roomId: 'ldk', revision: 1, state: 'placed', x: 2, z: -7.2, yaw: 0, ...extra });
const snapshot = (objects, extra = {}) => ({ objects, layoutVersion: 3, generation: 7, ...extra });

describe('authoritative object snapshots', () => {
  test('a full snapshot replaces objects and exposes mine/occupied/heldBySelf flags', () => {
    const initial = createObjectStore();
    const applied = replaceObjects(initial, snapshot([light(), seat({ state: 'occupied', occupiedBySelf: true }), plant({ state: 'held', heldBySelf: true })]));
    assert.equal(applied.applied, true);
    assert.equal(listObjects(applied.store).length, 3);
    assert.deepEqual(objectFlags(getObject(applied.store, 'furn:chair')), { mine: true, occupied: true, heldBySelf: false });
    assert.deepEqual(objectFlags(getObject(applied.store, 'furn:plant')), { mine: true, occupied: false, heldBySelf: true });
    const replaced = replaceObjects(applied.store, snapshot([light({ state: 'on', revision: 2 })]));
    assert.deepEqual(listObjects(replaced.store).map((o) => o.objectId), ['light:ldk:ceiling']);
  });

  test('older generations and layouts never rewind the current snapshot', () => {
    const current = replaceObjects(createObjectStore(), snapshot([light({ state: 'on', revision: 4 })])).store;
    for (const stale of [snapshot([light()], { generation: 6 }), snapshot([light()], { layoutVersion: 2 })]) {
      const result = replaceObjects(current, stale);
      assert.equal(result.applied, false);
      assert.equal(result.store, current);
      assert.equal(getObject(current, light().objectId).state, 'on');
    }
  });

  test('a stale per-object revision cannot rewind an entry inside a newer full snapshot', () => {
    const current = replaceObjects(createObjectStore(), snapshot([light({ state: 'on', revision: 5 }), seat()])).store;
    const result = replaceObjects(current, snapshot([light({ state: 'off', revision: 4 })]));
    assert.equal(result.applied, true);
    assert.equal(getObject(result.store, light().objectId).state, 'on');
    assert.equal(getObject(result.store, light().objectId).revision, 5);
    assert.deepEqual(listObjects(result.store).map((o) => o.objectId), [light().objectId]);
    assert.equal(result.staleObjects, 1);
  });

  test('a newer generation drops every old-generation object even with a smaller revision', () => {
    const current = replaceObjects(createObjectStore(), snapshot([light({ revision: 50 })])).store;
    const recovered = replaceObjects(current, snapshot([seat({ revision: 1 })], { generation: 8 })).store;
    assert.deepEqual(listObjects(recovered).map((o) => o.objectId), ['furn:chair']);
    assert.equal(recovered.generation, 8);
  });
});

describe('interaction receipts and action selection', () => {
  test('only completed receipts mutate one object; rejection leaves its authoritative state', () => {
    const store = replaceObjects(createObjectStore(), snapshot([seat(), plant()])).store;
    const rejected = applyInteraction(store, { action: 'seat.sit', objectId: 'furn:chair', status: 'rejected', reason: 'seat_occupied', objectRevision: 2, layoutVersion: 3 });
    assert.equal(rejected.applied, false);
    assert.equal(getObject(rejected.store, 'furn:chair').state, 'available');
    const done = applyInteraction(store, { action: 'seat.sit', objectId: 'furn:chair', status: 'completed', state: 'occupied', objectRevision: 2, layoutVersion: 3 });
    assert.equal(done.applied, true);
    assert.equal(getObject(done.store, 'furn:chair').occupiedBySelf, true);
    assert.equal(getObject(done.store, 'furn:chair').state, 'occupied');
  });

  test('place success applies only the host landing; stale receipts are ignored', () => {
    const store = replaceObjects(createObjectStore(), snapshot([plant({ state: 'held', heldBySelf: true, revision: 2 })])).store;
    const stale = applyInteraction(store, { action: 'item.place', objectId: 'furn:plant', status: 'completed', state: 'placed', objectRevision: 1, layoutVersion: 3, landing: { roomId: 'ldk', x: 0, z: 0 } });
    assert.equal(stale.applied, false);
    const done = applyInteraction(store, { action: 'item.place', objectId: 'furn:plant', status: 'completed', state: 'placed', objectRevision: 3, layoutVersion: 3, landing: { roomId: 'ldk', x: -2.5, z: -5, yaw: 0.4 } });
    const object = getObject(done.store, 'furn:plant');
    assert.deepEqual([object.state, object.heldBySelf, object.x, object.z, object.yaw], ['placed', false, -2.5, -5, 0.4]);
  });

  test('a carried movable seat can be placed and returns to the seat available state', () => {
    const store = replaceObjects(createObjectStore(), snapshot([seat({ state: 'available', revision: 2 })])).store;
    const picked = applyInteraction(store, {
      action: 'item.pick', objectId: 'furn:chair', status: 'completed', state: 'held', objectRevision: 3, layoutVersion: 3,
    });
    assert.equal(picked.applied, true);
    assert.deepEqual([getObject(picked.store, 'furn:chair').state, getObject(picked.store, 'furn:chair').heldBySelf], ['held', true]);
    const placed = applyInteraction(picked.store, {
      action: 'item.place', objectId: 'furn:chair', status: 'completed', state: 'available', objectRevision: 4, layoutVersion: 3,
      landing: { roomId: 'ldk', x: -2, z: -4, yaw: 0.4 },
    });
    assert.equal(placed.applied, true);
    const object = getObject(placed.store, 'furn:chair');
    assert.deepEqual([object.state, object.heldBySelf, object.x, object.z, object.yaw], ['available', false, -2, -4, 0.4]);
  });

  test('action labels derive from authority instead of optimistic local intent', () => {
    assert.equal(actionForObject(light(), {}), 'light.toggle');
    assert.equal(actionForObject(seat(), {}), 'seat.sit');
    assert.equal(actionForObject(seat({ state: 'held', heldBySelf: true }), {}), 'item.place');
    assert.equal(actionForObject(seat({ state: 'held', heldBySelf: true }), { heldObjectId: 'furn:chair' }), 'item.place');
    assert.equal(actionForObject(seat({ state: 'held' }), {}), null, 'a seat held by someone else is never seated or placed');
    assert.equal(actionForObject(seat({ state: 'held', heldBySelf: true }), { allowedInteractions: ['door', 'light', 'seat'] }), null, 'visitors cannot place a held seat');
    assert.equal(actionForObject(seat({ state: 'held', heldBySelf: true }), { heldObjectId: 'furn:plant' }), null, 'another held object blocks placing this seat');
    assert.equal(actionForObject(seat({ state: 'occupied', occupiedBySelf: true }), { seatedObjectId: 'furn:chair' }), 'seat.stand');
    assert.equal(actionForObject(seat({ state: 'occupied', occupiedBySelf: true }), {}), null, 'a remote claim is not resumed without local context');
    assert.equal(actionForObject(seat({ state: 'occupied' }), {}), 'seat.sit', 'contention is decided by the host');
    assert.equal(actionForObject(seat({ state: 'occupied' }), { allowedInteractions: ['door', 'light'] }), null);
    assert.equal(actionForObject(plant(), {}), 'item.pick');
    assert.equal(actionForObject(plant({ state: 'held', heldBySelf: true }), { heldObjectId: 'furn:plant' }), 'item.place');
    assert.equal(actionForObject(plant({ state: 'held', heldBySelf: true }), {}), null);
    assert.equal(actionForObject(plant(), { heldObjectId: 'furn:other' }), null);
    assert.equal(actionForObject(plant(), { allowedInteractions: ['door', 'light', 'seat'] }), null, 'visitors cannot pick or place');
    assert.equal(actionForObject(light(), { allowedInteractions: ['door', 'light', 'seat'] }), 'light.toggle');
    assert.equal(actionForObject(seat(), { allowedInteractions: ['door', 'light', 'seat'] }), 'seat.sit');
    assert.equal(reasonText('seat_occupied'), '这个座位刚有人坐下');
    assert.equal(reasonText('furniture_collision'), '这里放不下');
  });
});

describe('placement preflight and safe-point restoration', () => {
  const room = { id: 'ldk', minX: -3, maxX: 3, minZ: -3, maxZ: 3 };
  const actor = { roomId: 'ldk', x: 0, z: 0 };
  const item = { objectId: 'furn:plant', roomId: 'ldk', halfX: 0.25, halfZ: 0.25 };
  const call = (target, extra = {}) => preflightPlacement({ target, actor, room, item, ...extra });

  test('precheck follows stable collision reason ordering and never approves a far target', () => {
    assert.equal(call({ x: 1, z: 1 }).ok, true);
    assert.equal(call({ x: 2, z: 0 }).reason, 'too_far');
    assert.equal(call({ x: 1, z: 1 }, { actor: { ...actor, roomId: 'study' } }).reason, 'wrong_room');
    assert.equal(call({ x: 0, z: 1.1 }, { room: { ...room, maxZ: 1.2 } }).reason, 'out_of_room');
    assert.equal(call({ x: 0, z: 1 }, { doorZones: [{ minX: -1, maxX: 1, minZ: 0.5, maxZ: 1.5 }] }).reason, 'door_zone_blocked');
    assert.equal(call({ x: 0, z: 1 }, {
      furniture: [{ id: 'table', minX: -1, maxX: 1, minZ: 0.5, maxZ: 1.5 }],
      objects: [{ objectId: 'furn:other', roomId: 'ldk', state: 'placed', x: 0, z: 1, halfX: 0.3, halfZ: 0.3 }],
    }).reason, 'furniture_collision');
    assert.equal(call({ x: 0, z: 1 }, {
      objects: [{ objectId: 'furn:other', roomId: 'ldk', state: 'placed', x: 0, z: 1, halfX: 0.3, halfZ: 0.3 }],
    }).reason, 'object_overlap');
    assert.equal(call(null).reason, 'no_landing');
  });

  test('safePoint uses finite host coordinates and yaw, never malformed persisted input', () => {
    assert.deepEqual(restoreSafePoint({ x: 1, z: -2, yaw: 0.5, roomId: 'ldk' }, { x: 9, z: 9 }), { x: 1, z: -2, yaw: 0.5, roomId: 'ldk' });
    assert.deepEqual(restoreSafePoint({ x: NaN, z: 2 }, { x: 9, z: 9 }), { x: 9, z: 9 });
    assert.equal(restoreSafePoint(null, null), null);
  });

  test('visual specs reuse manifest footprints and light profiles are bounded by quality', () => {
    const manifest = { furniture: [{ id: 'PlantLivingNE', asset: 'potted_plant_01', room: 'ldk', minX: 1.7, maxX: 2.3, minZ: -7.5, maxZ: -6.9, height: 1.35 }] };
    const spec = objectVisualSpec({ objectId: 'furn:PlantLivingNE', kind: 'item', roomId: 'ldk', x: 2, z: -7.2 }, manifest);
    assert.deepEqual([spec.furnitureId, spec.asset, spec.halfX, spec.halfZ, spec.height, spec.moved], ['PlantLivingNE', 'potted_plant_01', 0.3, 0.3, 1.35, false]);
    const moved = objectVisualSpec({ objectId: 'furn:PlantLivingNE', kind: 'item', roomId: 'ldk', x: -2.5, z: -5 }, manifest);
    assert.equal(moved.moved, true);
    assert.deepEqual([moved.x, moved.z], [-2.5, -5]);
    const light = lightVisualProfile('high', true);
    assert.ok(light.intensity > 0 && light.emissive > 1);
    assert.equal(lightVisualProfile('high', false).intensity, 0);
    assert.ok(lightVisualProfile('low', true).intensity < lightVisualProfile('mid', true).intensity);
    assert.ok(lightVisualProfile('mid', true).intensity < light.intensity);
  });

  test('a VRM refresh keeps the local player visible inside an interior', () => {
    assert.equal(playerVisualVisible('street', false), true);
    assert.equal(playerVisualVisible('home', true), true);
    assert.equal(playerVisualVisible('home', false), false);
    assert.equal(playerVisualVisible('street', true), true);
  });
});
