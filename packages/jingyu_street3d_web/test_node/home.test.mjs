import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { validateHome } from '../web/src/protocol.js';
import { buildHome, homeCameraView } from '../web/src/home.js';

const resident = (residentId, extra = {}) => ({
  residentId,
  spaceId: 'alice',
  x: 0,
  y: 0,
  z: -2,
  motion: 'idle',
  role: 'self',
  ...extra,
});

const space = (extra = {}) => ({
  spaceId: 'alice',
  version: 2,
  style: 'modern',
  mainColor: '#4F8FBF',
  label: '我的家',
  relation: 'self',
  rooms: [
    {
      roomId: 'living',
      name: '客厅',
      furniture: [
        { itemId: 'sofa', assetId: 'preset:sofa', x: 0, y: 0, z: 0, rotation: 90 },
        { itemId: 'table', assetId: 'preset:table', x: 1.5, y: 2, z: 0, rotation: 0 },
      ],
    },
    {
      roomId: 'study',
      name: '书房',
      furniture: [
        { itemId: 'desk', assetId: 'preset:desk', x: 4, y: 0, z: 0, rotation: 180 },
      ],
    },
  ],
  ...extra,
});

function furnitureOf(home) {
  const items = [];
  home.group.traverse((object) => {
    if (object.userData.kind === 'furniture') items.push(object);
  });
  return items;
}

describe('offline own-home payload', () => {
  test('keeps full room/furniture data and only self plus own AI residents', () => {
    const result = validateHome({
      space: space(),
      residents: [
        resident('alice'),
        resident('ai1', { role: 'own_ai', label: '小鲸' }),
        resident('bob', { role: 'friend', label: '阿青' }),
        resident('ai2', { spaceId: 'bob', role: 'own_ai' }),
      ],
      localDefault: true,
      roomId: 'study',
    });

    assert.deepEqual(result.errors, []);
    assert.equal(result.home.space.spaceId, 'alice');
    assert.equal(result.home.space.rooms.length, 2);
    assert.equal(result.home.space.rooms[0].furniture[0].assetId, 'preset:sofa');
    assert.deepEqual(result.home.residents.map((r) => r.residentId), ['alice', 'ai1']);
    assert.equal(result.home.localDefault, true);
    assert.equal(result.home.roomId, 'study');
  });

  test('keeps host-valid Unicode room/item IDs and drops unbridgeable controls', () => {
    const result = validateHome({
      space: space({
        rooms: [
          {
            roomId: '客厅 一',
            name: '客厅',
            furniture: [
              { itemId: '沙发-一', assetId: 'preset:sofa', x: 0, y: 0, z: 0, rotation: 0 },
            ],
          },
          { roomId: 'bad\u0001', name: '坏房间', furniture: [] },
        ],
      }),
      residents: [],
      roomId: '客厅 一',
    });

    assert.equal(result.home.space.rooms.length, 1);
    assert.equal(result.home.space.rooms[0].roomId, '客厅 一');
    assert.equal(result.home.space.rooms[0].furniture[0].itemId, '沙发-一');
    assert.equal(result.home.roomId, '客厅 一');
  });

  test('refuses a non-self space and rejects malformed furniture coordinates', () => {
    const denied = validateHome({ space: space({ relation: 'friend' }), residents: [] });
    assert.equal(denied.home, null);
    assert.match(denied.errors.join('\n'), /self/);

    const bad = validateHome({
      space: space({
        rooms: [{
          roomId: 'living',
          name: '客厅',
          furniture: [{ itemId: 'bad', assetId: 'x', x: NaN, y: 0, z: 0, rotation: 0 }],
        }],
      }),
      residents: [],
    });
    assert.equal(bad.home.space.rooms[0].furniture.length, 0);
    assert.match(bad.errors.join('\n'), /x.*finite/);
  });

  test('v1.7 restores optional door objects and rejects malformed or repeated doors', () => {
    const restored = validateHome({
      space: space(),
      residents: [],
      doors: [
        { doorId: 'entry', state: 'open', revision: 7 },
        { doorId: 'study', state: 'closed', revision: 2, pendingClose: false },
      ],
    });
    assert.deepEqual(restored.errors, []);
    assert.deepEqual(restored.home.doors, [
      { doorId: 'entry', state: 'open', revision: 7 },
      { doorId: 'study', state: 'closed', revision: 2, pendingClose: false },
    ]);
    assert.deepEqual(validateHome({ space: space(), residents: [] }).home.doors, []);

    const malformed = validateHome({
      space: space(),
      residents: [],
      doors: [{ doorId: 'entry', state: 'open', revision: -1 }],
    });
    assert.equal(malformed.home.doors.length, 0);
    assert.match(malformed.errors.join('\n'), /home\.doors\[0\].*revision/);

    const repeated = validateHome({
      space: space(),
      residents: [],
      doors: [{ doorId: 'entry', state: 'open' }, { doorId: 'entry', state: 'closed' }],
    });
    assert.equal(repeated.home.doors.length, 1);
    assert.match(repeated.errors.join('\n'), /repeats an earlier door/);
  });
});

describe('real three.js own-home interior', () => {
  test('builds floor, walls and actual furniture meshes from the selected room', () => {
    const validated = validateHome({ space: space(), residents: [] }).home;
    const home = buildHome(validated.space, { roomId: 'living' });
    try {
      assert.equal(home.group.userData.kind, 'home');
      assert.equal(home.group.userData.spaceId, 'alice');
      assert.equal(home.room.roomId, 'living');
      assert.ok(home.group.getObjectByName('home-floor').isMesh);
      assert.ok(home.group.getObjectByName('home-ceiling').isMesh);
      assert.ok(home.group.getObjectByName('home-back-wall').isMesh);
      assert.ok(home.group.getObjectByName('home-left-wall').isMesh);
      assert.ok(home.group.getObjectByName('home-right-wall').isMesh);
      const items = furnitureOf(home);
      assert.deepEqual(items.map((item) => item.userData.itemId), ['sofa', 'table']);
      assert.ok(items.every((item) => item.isMesh && item.geometry.type === 'BoxGeometry'));
      assert.equal(items[0].userData.assetId, 'preset:sofa');
      assert.notEqual(items[0].position.y, 0, 'furniture has height above the floor');

      assert.equal(home.setRoom('study'), true);
      assert.equal(home.room.name, '书房');
      assert.deepEqual(furnitureOf(home).map((item) => item.userData.itemId), ['desk']);
      assert.equal(home.setRoom('missing'), false);
      assert.equal(home.room.roomId, 'study');
    } finally {
      home.dispose();
    }
  });

  test('camera starts inside the room looking at its furniture, not at an exterior', () => {
    const view = homeCameraView({ aspect: 0.6 });
    assert.equal(view.target.y, 1.1);
    assert.ok(view.radius >= 4 && view.radius <= 6);
    assert.ok(view.elev > 0 && view.elev < 0.4);
  });
});
