// Real three.js interior for the signed-in account's cached own home.
// The exterior scene is hidden by main.js while this group is active. Furniture
// uses local primitive meshes (no network or asset loader) and retains each
// itemId/assetId/placement from WorldSpaceLayout for later asset substitution.
import * as THREE from '../vendor/three.module.js';

const ROOM_HALF = 4.5;
const ROOM_HEIGHT = 3.2;
const STYLES = Object.freeze({
  seaside: { wall: 0xf4f0e6, floor: 0xd9cdb4, trim: 0xfdfcf8, main: 0x4f8fbf },
  forest: { wall: 0xc9b69e, floor: 0x8b5e3c, trim: 0x5a3b26, main: 0x5f7f45 },
  modern: { wall: 0xeceae5, floor: 0xb9b5ad, trim: 0x7f6652, main: 0x3f4b57 },
  cyber: { wall: 0x262a35, floor: 0x1c1f27, trim: 0x11131a, main: 0x8a5cff },
  chinese_courtyard: { wall: 0xebe3d2, floor: 0xb9a98c, trim: 0x4a4f55, main: 0xb23a2e },
});

const clamp = (value, min, max) => Math.min(max, Math.max(min, value));

function colorOf(space, palette) {
  return typeof space.mainColor === 'string' && /^#[0-9a-f]{6}$/i.test(space.mainColor)
    ? Number.parseInt(space.mainColor.slice(1), 16)
    : palette.main;
}

function dimensionsFor(assetId) {
  const id = assetId.toLowerCase();
  if (/bed|床|舱/.test(id)) return [2.2, 0.65, 1.75];
  if (/sofa|沙发|chair|椅/.test(id)) return [2.0, 0.85, 0.9];
  if (/table|desk|桌|茶几|条案|console|控制台/.test(id)) return [1.6, 0.78, 0.85];
  if (/shelf|cabinet|柜|架|screen|屏/.test(id)) return [1.25, 1.75, 0.48];
  return [1.0, 1.0, 1.0];
}

// The built-in generator defines furniture x/y on the floor and z as elevation.
// Rebase each room independently so its cached items fit the 9 x 9 m interior.
function placementFor(item, origin) {
  return {
    x: clamp(item.x - origin.x - 1.5, -3.4, 3.4),
    z: clamp(item.y - origin.y - 1.0, -2.8, 3.2),
    elevation: clamp(item.z, 0, 1.5),
  };
}

export function homeCameraView({ aspect = 1 } = {}) {
  return {
    target: { x: 0, y: 1.1, z: 0.7 },
    radius: aspect < 1 ? 5.2 : 4.8,
    az: Math.PI,
    elev: 0.16,
    // Portrait needs a wider vertical FOV to keep both sides of the room visible.
    fov: aspect < 1 ? 72 : 58,
  };
}

export function buildHome(space, { theme = 'light', roomId = null } = {}) {
  const palette = STYLES[space.style] ?? STYLES.modern;
  const main = colorOf(space, palette);
  const group = new THREE.Group();
  group.name = `home:${space.spaceId}`;
  group.userData = { kind: 'home', spaceId: space.spaceId };
  const geometry = new THREE.BoxGeometry(1, 1, 1);
  const materials = [];
  const material = (color, extra = {}) => {
    const value = new THREE.MeshStandardMaterial({ color, roughness: 0.86, metalness: 0, ...extra });
    materials.push(value);
    return value;
  };
  const wall = material(palette.wall);
  const floor = material(palette.floor);
  const trim = material(palette.trim);
  const accent = material(main, space.style === 'cyber' ? { emissive: main, emissiveIntensity: 0.5 } : {});
  const wood = material(space.style === 'cyber' ? 0x343a4b : 0x805d42);
  const soft = material(space.style === 'seaside' ? 0x8bb8c9 : 0x9b8e80);

  function box(parent, name, mat, x, y, z, sx, sy, sz, kind = 'architecture') {
    const mesh = new THREE.Mesh(geometry, mat);
    mesh.name = name;
    mesh.position.set(x, y, z);
    mesh.scale.set(sx, sy, sz);
    mesh.castShadow = kind === 'furniture';
    mesh.receiveShadow = true;
    mesh.userData = { kind };
    parent.add(mesh);
    return mesh;
  }

  let roomGroup = null;
  let current = null;
  const rooms = space.rooms.length > 0
    ? space.rooms
    : [{ roomId: 'room', name: '空房间', furniture: [] }];

  function setRoom(nextId) {
    const next = rooms.find((candidate) => candidate.roomId === nextId);
    if (!next) return false;
    if (roomGroup) group.remove(roomGroup);
    roomGroup = new THREE.Group();
    roomGroup.name = `home-room:${next.roomId}`;
    roomGroup.userData = { kind: 'room', roomId: next.roomId };
    group.add(roomGroup);
    current = next;

    box(roomGroup, 'home-floor', floor, 0, -0.08, 0, 9, 0.16, 9);
    box(roomGroup, 'home-ceiling', wall, 0, ROOM_HEIGHT + 0.06, 0, 9, 0.12, 9);
    box(roomGroup, 'home-back-wall', wall, 0, ROOM_HEIGHT / 2, ROOM_HALF, 9, ROOM_HEIGHT, 0.15);
    box(roomGroup, 'home-left-wall', wall, -ROOM_HALF, ROOM_HEIGHT / 2, 0, 0.15, ROOM_HEIGHT, 9);
    box(roomGroup, 'home-right-wall', wall, ROOM_HALF, ROOM_HEIGHT / 2, 0, 0.15, ROOM_HEIGHT, 9);
    box(roomGroup, 'home-back-trim', accent, 0, 0.12, ROOM_HALF - 0.1, 9, 0.16, 0.08);
    // A window and door frame give the interior depth even in an unfurnished room.
    box(roomGroup, 'home-window', soft, -1.8, 1.85, ROOM_HALF - 0.09, 2.0, 1.25, 0.05);
    box(roomGroup, 'home-door-frame', trim, 2.9, 1.15, ROOM_HALF - 0.1, 1.25, 2.3, 0.08);

    const origin = {
      x: next.furniture.length > 0 ? Math.min(...next.furniture.map((item) => item.x)) : 0,
      y: next.furniture.length > 0 ? Math.min(...next.furniture.map((item) => item.y)) : 0,
    };
    next.furniture.forEach((item, index) => {
      const p = placementFor(item, origin);
      const [width, height, depth] = dimensionsFor(item.assetId);
      const mesh = box(
        roomGroup,
        `home-furniture:${item.itemId}`,
        index % 3 === 0 ? accent : index % 3 === 1 ? soft : wood,
        p.x,
        p.elevation + height / 2,
        p.z,
        width,
        height,
        depth,
        'furniture',
      );
      mesh.rotation.y = THREE.MathUtils.degToRad(item.rotation);
      mesh.userData = {
        kind: 'furniture',
        itemId: item.itemId,
        assetId: item.assetId,
        placement: { ...p, rotation: item.rotation },
      };
    });
    return true;
  }

  const home = {
    group,
    get room() { return current; },
    get rooms() { return rooms; },
    setRoom,
    setTheme(mode) {
      const dark = mode === 'dark';
      accent.emissiveIntensity = space.style === 'cyber' ? (dark ? 1.4 : 0.5) : 0;
      wall.color.setHex(dark ? 0x3a414c : palette.wall);
    },
    dispose() {
      group.removeFromParent();
      geometry.dispose();
      for (const mat of materials) mat.dispose();
      group.clear();
    },
  };
  setRoom(rooms.some((room) => room.roomId === roomId) ? roomId : rooms[0].roomId);
  home.setTheme(theme);
  return home;
}
