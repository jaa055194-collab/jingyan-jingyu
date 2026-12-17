// R3/W1: the interior manifest is generated from one versioned Blender-frame source and
// validated against the coordinate, door, anchor and reachability contract.
import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import * as I from '../web/src/interior.js';
import {
  BLENDER_TO_GLTF_MAP,
  EXPECTED_INTERIOR_COUNTS,
  blenderPlanarToGltf,
  blenderToGltf,
  buildInteriorManifest,
  buildRouteGraph,
  gltfToBlender,
  validateInteriorSource,
} from '../scripts/lib/interior-manifest.mjs';

const source = JSON.parse(readFileSync(new URL('../web/assets/interior/source.json', import.meta.url), 'utf8'));
const bundled = JSON.parse(readFileSync(new URL('../web/assets/interior/manifest.json', import.meta.url), 'utf8'));

describe('interior manifest: single Blender-frame source', () => {
  test('source declares the coordinate contract and the 12/9/4/56 inventory', () => {
    assert.equal(source.coordinateSystem.map, BLENDER_TO_GLTF_MAP);
    assert.deepEqual(validateInteriorSource(source), []);
    assert.equal(source.rooms.length, EXPECTED_INTERIOR_COUNTS.rooms);
    assert.equal(source.openings.filter((o) => o.kind === 'door').length, EXPECTED_INTERIOR_COUNTS.hingedDoors);
    assert.equal(source.openings.filter((o) => o.kind === 'arch').length, EXPECTED_INTERIOR_COUNTS.arches);
    assert.equal(source.furniture.length, EXPECTED_INTERIOR_COUNTS.furniture);
    assert.equal(source.furniture.length, 56);
  });

  test('coordinate mapping (x,y,z)->(x,z,-y) round-trips key points exactly', () => {
    const points = [
      { x: 0, y: 0, z: 0 },
      { x: 1.25, y: 2.5, z: 3.75 },
      { x: -12.5, y: -8, z: 2.1 },
      { x: 12.5, y: 8, z: 0 },
    ];
    for (const p of points) {
      const g = blenderToGltf(p);
      assert.deepEqual(g, { x: p.x, y: p.z, z: p.y === 0 ? 0 : -p.y });
      const back = gltfToBlender(g);
      assert.ok(Math.abs(back.x - p.x) < 1e-12);
      assert.ok(Math.abs(back.y - p.y) < 1e-12);
      assert.ok(Math.abs(back.z - p.z) < 1e-12);
    }
    assert.deepEqual(blenderPlanarToGltf({ x: 2, y: 3 }), { x: 2, z: -3 });
  });

  test('generated bundled manifest is byte-for-byte the checked-in output', () => {
    const generated = buildInteriorManifest(source);
    assert.equal(`${JSON.stringify(generated, null, 1)}\n`, readFileSync(new URL('../web/assets/interior/manifest.json', import.meta.url), 'utf8'));
    assert.deepEqual(generated, bundled);
    assert.equal(generated.version, 3);
    assert.equal(generated.coordinateSystem.map, BLENDER_TO_GLTF_MAP);
  });

  test('vendored Blender exports reproduce the source inventory and door-angle overrides', () => {
    const rawAnchors = JSON.parse(readFileSync(new URL('../web/assets/interior/source/anchors.json', import.meta.url), 'utf8'));
    const rawPlacement = JSON.parse(readFileSync(new URL('../web/assets/interior/source/placement_report.json', import.meta.url), 'utf8'));
    assert.equal(rawAnchors.rooms.length, source.rooms.length);
    for (const [i, r] of rawAnchors.rooms.entries()) {
      const s = source.rooms[i];
      assert.equal(s.id, r.id);
      assert.deepEqual([s.minX, s.maxX, s.minY, s.maxY], [r.bounds_m.x[0], r.bounds_m.x[1], r.bounds_m.y[0], r.bounds_m.y[1]]);
    }
    assert.equal(rawAnchors.doors.length, source.openings.length);
    const overrides = new Map(source.provenance.doorAngleOverrides.map((o) => [o.door, o.to]));
    for (const [i, d] of rawAnchors.doors.entries()) {
      const s = source.openings[i];
      assert.equal(s.id, d.id);
      assert.deepEqual(s.connects, d.connects);
      assert.equal(s.width, d.width);
      if (d.open_deg === null) assert.equal(s.kind, 'arch');
      else {
        assert.equal(s.kind, 'door');
        assert.equal(s.openDeg, overrides.get(d.id) ?? d.open_deg, `${d.id} openDeg`);
      }
    }
    const derived = [];
    for (const p of rawPlacement) {
      const [minX, minY, minZ] = p.min;
      const [maxX, maxY, maxZ] = p.max;
      const height = maxZ - minZ;
      const area = (maxX - minX) * (maxY - minY);
      if (height < 0.3 || minZ > 1.2 || area < 0.04) continue;
      const cx = (minX + maxX) / 2;
      const cy = (minY + maxY) / 2;
      const room = source.rooms.find((r) => cx >= r.minX && cx <= r.maxX && cy >= r.minY && cy <= r.maxY);
      if (!room) continue;
      derived.push({ id: p.name, asset: p.asset, room: room.id, minX, maxX, minY, maxY, height });
    }
    assert.equal(derived.length, 56);
    assert.deepEqual(derived, source.furniture);
    const hash = (rel) => createHash('sha256').update(readFileSync(new URL(`../web/assets/interior/${rel}`, import.meta.url))).digest('hex');
    for (const item of Object.values(source.provenance.blenderExports)) {
      assert.equal(hash(item.path), item.sha256, item.path);
    }
    assert.equal(hash(source.provenance.licenseRecord.path), source.provenance.licenseRecord.sha256);
  });

  test('CC0 record covers the source library and every manifest furniture asset', () => {
    const ledger = JSON.parse(readFileSync(new URL('../web/assets/interior/source/polyhaven.json', import.meta.url), 'utf8'));
    assert.equal(ledger.license, 'CC0-1.0');
    assert.equal(ledger.assets.length, 43);
    const counts = ledger.assets.reduce((acc, a) => ({ ...acc, [a.type]: (acc[a.type] ?? 0) + 1 }), {});
    assert.deepEqual(counts, { model: 33, texture: 9, hdri: 1 });
    const ids = new Set();
    for (const a of ledger.assets) {
      assert.ok(a.id && a.name && a.authors?.length && a.source_page?.startsWith('https://polyhaven.com/a/'));
      assert.equal(a.license, 'CC0-1.0');
      assert.equal(a.license_url, 'https://creativecommons.org/publicdomain/zero/1.0/');
      assert.ok(!JSON.stringify(a).includes('D:\\'));
      ids.add(`${a.type}:${a.id}`);
    }
    for (const f of bundled.furniture) assert.ok(ids.has(`model:${f.asset}`), `missing CC0 record for ${f.asset}`);
    assert.equal(bundled.license.assetLicense, 'CC0-1.0');
    assert.equal(bundled.license.sourceUrl, 'https://polyhaven.com');
    assert.equal(bundled.license.attributionRequired, false);
    assert.equal(bundled.provenance.doorAngleOverrides.length, 3);
    assert.equal(source.coordinateSystem.map, '(x,y,z)->(x,z,-y)');
  });

  test('host Dart snapshot is byte-identical to the generated manifest', () => {
    const check = spawnSync(process.execPath, [
      new URL('../scripts/emit-host-interior-manifest.mjs', import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, '$1'),
      '--check',
    ], { encoding: 'utf8' });
    assert.equal(check.status, 0, `${check.stdout}\n${check.stderr}`);
  });

  test('source validation rejects duplicates, unknown rooms and malformed doors', () => {
    const cases = [
      [{ ...source, rooms: [...source.rooms, source.rooms[0]] }, /duplicate room/],
      [{ ...source, openings: [...source.openings, source.openings[0]] }, /duplicate opening/],
      [{ ...source, openings: source.openings.map((o, i) => (i === 0 ? { ...o, connects: [o.connects[0], 'attic'] } : o)) }, /unknown room/],
      [{ ...source, openings: source.openings.map((o, i) => (i === 0 ? { ...o, dir: { x: 1, y: 1 } } : o)) }, /unit axis/],
      [{ ...source, openings: source.openings.map((o, i) => (i === 0 ? { ...o, width: 0 } : o)) }, /width/],
      [{ ...source, openings: source.openings.map((o, i) => (i === 0 ? { ...o, openDeg: 0 } : o)) }, /openDeg/],
      [{ ...source, furniture: [...source.furniture, source.furniture[0]] }, /duplicate furniture/],
      [{ ...source, furniture: source.furniture.map((f, i) => (i === 0 ? { ...f, room: 'attic' } : f)) }, /unknown room/],
      [{ ...source, furniture: source.furniture.map((f, i) => (i === 0 ? { ...f, maxX: f.minX - 1 } : f)) }, /footprint/],
    ];
    for (const [candidate, pattern] of cases) {
      const errors = validateInteriorSource(candidate);
      assert.ok(errors.some((e) => pattern.test(e)), `expected ${pattern} in ${JSON.stringify(errors)}`);
      assert.throws(() => buildInteriorManifest(candidate), pattern);
    }
  });
});

describe('interior manifest: doors, anchors and reachability', () => {
  test('nine hinged doors and four arches match the 13 openings; hinges lie on their room edges', () => {
    const doors = source.openings.filter((o) => o.kind === 'door');
    const arches = source.openings.filter((o) => o.kind === 'arch');
    assert.equal(doors.length, 9);
    assert.equal(arches.length, 4);
    for (const o of source.openings) {
      if (o.kind === 'door') {
        assert.ok(Number.isFinite(o.openDeg) && o.openDeg !== 0 && Math.abs(o.openDeg) <= 90, `${o.id} has a usable swing angle`);
      }
      const d = bundled.doors.find((x) => x.id === o.id);
      assert.ok(d, o.id);
      const centerX = o.hinge.x + o.dir.x * o.width / 2;
      const centerZ = -o.hinge.y + (-o.dir.y) * o.width / 2;
      const span = I.doorSpan(d);
      assert.ok(Math.abs((span.lo + span.hi) / 2 - (span.alongX ? centerX : centerZ)) < 1e-9, `${o.id} span centre`);
      assert.ok(Math.abs(I.doorLine(d) - (span.alongX ? centerZ : centerX)) < 1e-9, `${o.id} door line`);
      assert.equal(d.connects.length, 2);
      if (o.kind === 'door') assert.ok(d.leafNode, `${o.id} has a leaf node`);
      else assert.equal(d.leafNode, undefined);
    }
  });

  test('every anchor is inside its room, clear of furniture, and door anchors are on the correct side', () => {
    const v = I.validateManifest(bundled);
    assert.deepEqual(v.errors, []);
    assert.ok(v.manifest.anchors, 'validated manifest keeps anchors');
    const { anchors } = v.manifest;
    const rooms = new Map(bundled.rooms.map((r) => [r.id, r]));
    const free = (x, z, room) => x >= room.minX + 0.39 && x <= room.maxX - 0.39
      && z >= room.minZ + 0.39 && z <= room.maxZ - 0.39
      && !bundled.furniture.some((f) => f.room === room.id
        && x > f.minX - 0.29 && x < f.maxX + 0.29 && z > f.minZ - 0.29 && z < f.maxZ + 0.29);
    for (const [roomId, p] of Object.entries(anchors.rooms)) {
      assert.ok(free(p.x, p.z, rooms.get(roomId)), `room anchor ${roomId}`);
    }
    assert.equal(anchors.rooms[anchors.entry.roomId] && free(anchors.entry.x, anchors.entry.z, rooms.get(anchors.entry.roomId)), true);
    assert.equal(Object.keys(anchors.doors).length, 13);
    for (const door of bundled.doors) {
      const a = anchors.doors[door.id];
      assert.ok(a, door.id);
      const span = I.doorSpan(door);
      const c = span.alongX ? a.center.x : a.center.z;
      const line = span.alongX ? a.center.z : a.center.x;
      assert.ok(Math.abs(c - (span.lo + span.hi) / 2) < 1e-9, `${door.id} anchor centre`);
      assert.ok(Math.abs(line - I.doorLine(door)) < 1e-9, `${door.id} anchor line`);
      for (const roomId of door.connects) {
        if (roomId === 'outside') continue;
        const p = a.sides[roomId];
        assert.ok(p, `${door.id}/${roomId}`);
        assert.ok(free(p.x, p.z, rooms.get(roomId)), `door anchor ${door.id}/${roomId}`);
      }
    }
  });

  test('the entry anchor reaches all 12 rooms and every room pair has a valid door journey', () => {
    const graph = buildRouteGraph(bundled);
    assert.equal(graph.roomIds.length, 12);
    assert.equal(graph.doorIds.length, 13);
    const entryNode = graph.anchorNode('entry');
    assert.ok(entryNode);
    for (const roomId of graph.roomIds) {
      const route = graph.route(entryNode, graph.anchorNode(`room:${roomId}`));
      assert.ok(route, `entry reaches ${roomId}`);
      assert.ok(route.length >= 2);
    }
    let pairCount = 0;
    for (const from of graph.roomIds) {
      for (const to of graph.roomIds) {
        if (from === to) continue;
        pairCount += 1;
        const route = graph.route(graph.anchorNode(`room:${from}`), graph.anchorNode(`room:${to}`));
        assert.ok(route, `${from} -> ${to}`);
        assert.equal(route[0], graph.anchorNode(`room:${from}`));
        assert.equal(route.at(-1), graph.anchorNode(`room:${to}`));
        for (let i = 0; i + 1 < route.length; i += 1) {
          assert.ok(graph.adjacency.get(route[i]).includes(route[i + 1]), `${from}->${to} edge ${route[i]} -> ${route[i + 1]}`);
        }
      }
    }
    assert.equal(pairCount, 132);
  });

  test('each of the nine hinged doors is traversable in both directions', () => {
    const graph = buildRouteGraph(bundled);
    for (const door of bundled.doors.filter((d) => d.openDeg !== null)) {
      for (const roomId of door.connects) {
        if (roomId === 'outside') continue;
        const from = graph.anchorNode(`door:${door.id}:${roomId}`);
        assert.ok(graph.route(graph.anchorNode('entry'), from), `entry reaches ${door.id}/${roomId}`);
        const other = door.connects.find((c) => c !== roomId && c !== 'outside');
        if (other === undefined) continue; // outside entry door: reached through the entry anchor
        const to = graph.anchorNode(`door:${door.id}:${other}`);
        assert.ok(graph.route(from, to), `${door.id} ${roomId}->${other}`);
        const within = graph.route(graph.anchorNode(`room:${roomId}`), graph.anchorNode(`room:${other}`));
        assert.ok(within && within.includes(from) && within.includes(to), `${door.id} used by room journey`);
      }
    }
  });

  test('runtime validator rejects malformed door, room and anchor records instead of dropping them', () => {
    const base = JSON.parse(JSON.stringify(bundled));
    const mutate = (fn) => { const copy = JSON.parse(JSON.stringify(base)); fn(copy); return I.validateManifest(copy); };
    let v = mutate((m) => { m.doors[0].dir = { x: 1, z: 1 }; });
    assert.equal(v.manifest, null);
    assert.ok(v.errors.some((e) => /unit axis/.test(e)));
    v = mutate((m) => { m.rooms[1].maxX = m.rooms[1].minX; });
    assert.equal(v.manifest, null);
    assert.ok(v.errors.some((e) => /room/.test(e)));
    v = mutate((m) => { m.doors[0].connects = ['foyer', 'attic']; });
    assert.equal(v.manifest, null);
    assert.ok(v.errors.some((e) => /unknown room/.test(e)));
    v = mutate((m) => { m.anchors.rooms.ldk = { x: -8, z: -3.5 }; m.anchors.rooms.ldk = { x: -13, z: -3.5 }; });
    assert.equal(v.manifest, null);
    assert.ok(v.errors.some((e) => /anchor/.test(e)));
    v = mutate((m) => { m.rooms.push({ ...m.rooms[0] }); });
    assert.equal(v.manifest, null);
    assert.ok(v.errors.some((e) => /duplicate room/.test(e)));
  });
});
