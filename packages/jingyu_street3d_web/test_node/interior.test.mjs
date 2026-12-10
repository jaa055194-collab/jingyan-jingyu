// node --test for web/src/interior.js (room cells, doors, collision, passage) and the bundled
// interior manifest. Pure module: no DOM / three.js. The procedural renderer (interior-build.js)
// and the page wiring are covered by the headless Edge evidence in scripts/vrm-check.mjs.
import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, statSync } from 'node:fs';
import * as I from '../web/src/interior.js';
import { createPlayer, stepPlayer } from '../web/src/player.js';

const bundled = JSON.parse(readFileSync(new URL('../web/assets/interior/manifest.json', import.meta.url), 'utf8'));

// A tiny two-room synthetic interior for controlled collision / passage assertions.
// room A x[0,4] z[0,4]; room B x[4,8] z[0,4]; door on x=4 (leaf extends +z from z=1.5) width 1.
const mini = {
  wallHeight: 3, doorHeight: 2.1,
  rooms: [
    { id: 'a', minX: 0, maxX: 4, minZ: 0, maxZ: 4, floor: 'wood' },
    { id: 'b', minX: 4, maxX: 8, minZ: 0, maxZ: 4, floor: 'wood' },
  ],
  doors: [
    { id: 'ab', connects: ['a', 'b'], hinge: { x: 4, z: 1.5 }, dir: { x: 0, z: 1 }, width: 1, openDeg: 90 },
  ],
  furniture: [
    { id: 'table', asset: 't', room: 'a', minX: 1, maxX: 2, minZ: 1, maxZ: 2, height: 0.8 },
  ],
};

describe('interior.js: manifest validation', () => {
  test('the bundled manifest is valid and matches the Blender room/door ids', () => {
    const v = I.validateManifest(bundled);
    assert.deepEqual(v.errors, []);
    assert.ok(v.manifest);
    assert.equal(v.manifest.rooms.length, 12);
    assert.ok(v.manifest.rooms.some((r) => r.id === 'ldk'));
    assert.ok(v.manifest.doors.some((d) => d.id === 'entry'));
    assert.ok(v.manifest.doors.some((d) => d.id === 'ldk_corridor'));
    assert.ok(v.manifest.furniture.length > 20);
  });

  test('the bundled real-asset manifest covers every cell within the interior budget', () => {
    const v = I.validateManifest(bundled);
    assert.ok(v.manifest.assets, 'manifest.assets is present');
    assert.ok(v.manifest.assets.shell, 'shell GLB is referenced');
    assert.equal(Object.keys(v.manifest.assets.cells).length, v.manifest.rooms.length);
    const webRoot = new URL('../web/', import.meta.url);
    const budget = { cell: 12 * 1024 * 1024, total: 35 * 1024 * 1024 };
    let total = statSync(new URL(v.manifest.assets.shell, webRoot)).size;
    for (const [id, url] of Object.entries(v.manifest.assets.cells)) {
      const size = statSync(new URL(url, webRoot)).size;
      assert.ok(size <= budget.cell, `${id}: ${(size / 1048576).toFixed(2)} MB exceeds the 12 MB cell budget`);
      total += size;
    }
    assert.ok(total <= budget.total, `total ${(total / 1048576).toFixed(2)} MB exceeds the 35 MB budget`);
    // Every hinged door names a leaf node in the exported shell; arches (openDeg null) do not.
    for (const door of v.manifest.doors) {
      if (door.openDeg === null) assert.equal(door.leafNode, undefined, `${door.id} arch has no leaf`);
      else assert.ok(door.leafNode, `${door.id} names its shell leaf node`);
    }
  });

  test('rejects non-objects, empty rooms and doors referencing unknown rooms', () => {
    assert.equal(I.validateManifest(null).manifest, null);
    assert.equal(I.validateManifest({ rooms: [], doors: [] }).manifest, null);
    const bad = I.validateManifest({ rooms: mini.rooms, doors: [{ ...mini.doors[0], connects: ['a', 'nope'] }] });
    assert.equal(bad.manifest, null);
    assert.ok(bad.errors.some((e) => e.includes('unknown room')));
  });
});

describe('interior.js: doors', () => {
  test('door states start closed (arches open), toggle and ease over ~0.6 s', () => {
    const m = I.validateManifest(mini).manifest;
    const states = I.createDoorStates(m);
    assert.equal(I.isDoorOpen(states, 'ab'), false);
    assert.equal(I.toggleDoor(states, 'ab'), true);
    assert.equal(states.get('ab').target, 1);
    let busy = false;
    for (let i = 0; i < 60; i++) busy = I.stepDoors(states, 1 / 30) || busy;
    assert.equal(I.isDoorOpen(states, 'ab'), true);
    assert.equal(states.get('ab').open, 1);
    assert.ok(I.doorAngleRad(states.get('ab')) > 1);
    // closing again
    I.setDoorTarget(states, 'ab', false);
    for (let i = 0; i < 60; i++) I.stepDoors(states, 1 / 30);
    assert.equal(I.isDoorOpen(states, 'ab'), false);
  });

  test('arch doors (openDeg null) are always open and cannot be toggled', () => {
    const m = I.validateManifest({ ...mini, doors: [{ ...mini.doors[0], openDeg: null }] }).manifest;
    const states = I.createDoorStates(m);
    assert.equal(I.isDoorOpen(states, 'ab'), true);
    assert.equal(I.toggleDoor(states, 'ab'), false);
  });

  test('closed door contributes a collision box; open door does not', () => {
    const m = I.validateManifest(mini).manifest;
    const states = I.createDoorStates(m);
    const closed = I.doorCollisionBox(m, m.doors[0], states);
    assert.ok(closed);
    assert.ok(closed.minX <= 4 && closed.maxX >= 4);
    I.setDoorTarget(states, 'ab', true);
    for (let i = 0; i < 60; i++) I.stepDoors(states, 1 / 30);
    assert.equal(I.doorCollisionBox(m, m.doors[0], states), null);
  });
});

describe('interior.js: walls, cells and collision', () => {
  test('wall segments leave a gap at the doorway', () => {
    const m = I.validateManifest(mini).manifest;
    const segs = I.wallSegments(m, m.rooms[0], 'maxX');
    // east wall of room A split by the door span z[1.5,2.5]
    assert.equal(segs.length, 2);
    assert.ok(segs.some((s) => s.maxZ <= 1.5 + 1e-6));
    assert.ok(segs.some((s) => s.minZ >= 2.5 - 1e-6));
  });

  test('loadedCells = current + door neighbours', () => {
    const m = I.validateManifest(mini).manifest;
    assert.deepEqual(I.loadedCells(m, 'a').sort(), ['a', 'b']);
    const single = I.validateManifest({ ...mini, doors: [] }).manifest;
    assert.deepEqual(I.loadedCells(single, 'a'), ['a']);
  });

  test('interiorWorld bounds are the union of loaded cells and include furniture + closed door', () => {
    const m = I.validateManifest(mini).manifest;
    const states = I.createDoorStates(m);
    const world = I.interiorWorld(m, states, ['a', 'b']);
    assert.equal(world.minX, 0); assert.equal(world.maxX, 8);
    assert.equal(world.minZ, 0); assert.equal(world.maxZ, 4);
    assert.ok(world.boxes.some((b) => b.minX === 1 && b.maxX === 2)); // table
    assert.ok(world.boxes.some((b) => (b.maxX - b.minX) < 0.2 && b.minZ <= 1.5 && b.maxZ >= 2.5)); // closed door
  });

  test('a closed door blocks the player; opening it lets them pass and change room', () => {
    const m = I.validateManifest(mini).manifest;
    const states = I.createDoorStates(m);
    const world = I.interiorWorld(m, states, ['a', 'b']);
    const p = createPlayer(3.4, 2);
    // walk +x into the closed door: should be stopped near x=4 minus radius
    for (let i = 0; i < 60; i++) stepPlayer(p, { x: 1, z: 0 }, 1 / 30, world);
    assert.ok(p.x < 4, `blocked at ${p.x}`);
    assert.equal(I.roomAt(m, p.x, p.z), 'a');
    // open the door and walk through
    I.setDoorTarget(states, 'ab', true);
    for (let i = 0; i < 60; i++) I.stepDoors(states, 1 / 30);
    const worldOpen = I.interiorWorld(m, states, ['a', 'b']);
    for (let i = 0; i < 120; i++) stepPlayer(p, { x: 1, z: 0 }, 1 / 30, worldOpen);
    assert.ok(p.x > 4.2, `passed to ${p.x}`);
    assert.equal(I.roomAt(m, p.x, p.z), 'b');
    const door = I.passageDoor(m, states, 'a', 'b');
    assert.equal(door.id, 'ab');
  });

  test('furniture blocks the player', () => {
    const m = I.validateManifest(mini).manifest;
    const states = I.createDoorStates(m);
    const world = I.interiorWorld(m, states, ['a']);
    const p = createPlayer(0.6, 1.5);
    for (let i = 0; i < 60; i++) stepPlayer(p, { x: 1, z: 0 }, 1 / 30, world);
    assert.ok(p.x < 1, `stopped by table at ${p.x}`);
  });

  test('spawnInside lands just inside the target room', () => {
    const m = I.validateManifest(mini).manifest;
    const s = I.spawnInside(m, m.doors[0], 'b');
    assert.equal(I.roomAt(m, s.x, s.z), 'b');
    assert.ok(s.x > 4);
  });
});
