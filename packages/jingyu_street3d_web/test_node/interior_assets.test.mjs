import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { TEXTURE_SLOTS, collectResources, createInflightOnce, disposeOwned } from '../web/src/interior-assets.js';

function res(name) {
  const r = { name, disposed: 0 };
  r.dispose = () => { r.disposed += 1; };
  return r;
}

function mesh(geometry, material) {
  return { isMesh: true, geometry, material };
}

function root(nodes) {
  return { isMesh: false, traverse(fn) { for (const n of nodes) fn(n); } };
}

describe('interior-assets.js: ownership', () => {
  test('disposes geometry, materials and every texture slot exactly once', () => {
    const geometry = res('geometry');
    const material = res('material');
    const map = res('map');
    const normalMap = res('normalMap');
    const roughnessMap = res('roughnessMap');
    const sharedMaterial = res('sharedMaterial');
    const arrayGeometry = res('arrayGeometry');
    const first = res('first');
    const second = res('second');
    const textured = { dispose: material.dispose, map, normalMap, roughnessMap };
    const spriteMaterial = res('spriteMaterial');
    const spriteMap = res('spriteMap');
    const scene = root([
      { isMesh: false },
      mesh(geometry, textured),
      mesh(geometry, textured),
      mesh(arrayGeometry, [first, second]),
      mesh(null, sharedMaterial),
      // A GLB may hold sprites/lines/points too: their materials own textures as well.
      { isSprite: true, material: { dispose: spriteMaterial.dispose, map: spriteMap } },
    ]);
    const result = disposeOwned(scene);
    assert.equal(geometry.disposed, 1);
    assert.equal(material.disposed, 1);
    assert.equal(map.disposed, 1);
    assert.equal(normalMap.disposed, 1);
    assert.equal(roughnessMap.disposed, 1);
    assert.equal(arrayGeometry.disposed, 1);
    assert.equal(first.disposed, 1);
    assert.equal(second.disposed, 1);
    assert.equal(sharedMaterial.disposed, 1);
    assert.equal(spriteMaterial.disposed, 1);
    assert.equal(spriteMap.disposed, 1);
    assert.deepEqual(result, { geometries: 2, materials: 5, textures: 4 });
    assert.deepEqual([...TEXTURE_SLOTS].sort(), [
      'alphaMap', 'aoMap', 'bumpMap', 'displacementMap', 'emissiveMap', 'envMap', 'lightMap', 'map',
      'metalnessMap', 'normalMap', 'roughnessMap',
    ].sort());
  });

  test('a resource another attached root still references stays alive until its last owner goes', () => {
    const sharedTexture = res('sharedTexture');
    const shellGeometry = res('shellGeometry');
    const shellMaterial = res('shellMaterial');
    const cellGeometry = res('cellGeometry');
    const cellMaterial = res('cellMaterial');
    const shell = root([mesh(shellGeometry, { ...shellMaterial, dispose: shellMaterial.dispose, map: sharedTexture })]);
    const cell = root([mesh(cellGeometry, { ...cellMaterial, dispose: cellMaterial.dispose, map: sharedTexture })]);
    // Disposing the cell while the shell is attached must not free the shared texture.
    disposeOwned(cell, [shell]);
    assert.equal(cellGeometry.disposed, 1);
    assert.equal(cellMaterial.disposed, 1);
    assert.equal(sharedTexture.disposed, 0);
    assert.equal(shellGeometry.disposed, 0);
    assert.equal(shellMaterial.disposed, 0);
    // The last owner frees it.
    disposeOwned(shell, []);
    assert.equal(sharedTexture.disposed, 1);
    assert.equal(shellGeometry.disposed, 1);
    assert.equal(shellMaterial.disposed, 1);
  });

  test('never disposes what an attached root owns and ignores empty roots', () => {
    const geometry = res('geometry');
    const material = res('material');
    const attached = root([mesh(geometry, { ...material, dispose: material.dispose })]);
    assert.deepEqual(collectResources(attached, { geometries: new Set(), materials: new Set(), textures: new Set() }).geometries.size, 1);
    disposeOwned(root([mesh(res('other'), res('otherMaterial'))]), [attached]);
    assert.equal(geometry.disposed, 0);
    assert.equal(material.disposed, 0);
    assert.deepEqual(disposeOwned(null), { geometries: 0, materials: 0, textures: 0 });
    assert.deepEqual(disposeOwned({}, []), { geometries: 0, materials: 0, textures: 0 });
  });
});

describe('interior-assets.js: in-flight de-duplication', () => {
  test('concurrent requests for one URL load once and share the result', async () => {
    let calls = 0;
    let release;
    const gate = new Promise((r) => { release = r; });
    const inflight = createInflightOnce(async (url) => { calls += 1; await gate; return { url }; });
    const first = inflight.once('cells/foyer.glb');
    const second = inflight.once('cells/foyer.glb');
    assert.equal(inflight.size, 1);
    release();
    const [a, b] = await Promise.all([first, second]);
    assert.equal(calls, 1);
    assert.equal(a, b);
    assert.equal(inflight.size, 0);
    // After it settles a later request loads again (a new session, not a cache).
    await inflight.once('cells/foyer.glb');
    assert.equal(calls, 2);
  });

  test('a rejection is shared and removes only its own entry', async () => {
    const seen = [];
    const inflight = createInflightOnce(async (url) => {
      seen.push(url);
      if (url === 'cells/bad.glb') throw new Error('timeout');
      return { url };
    });
    const first = inflight.once('cells/bad.glb');
    const second = inflight.once('cells/bad.glb');
    const other = inflight.once('cells/good.glb');
    assert.equal(inflight.size, 2);
    await assert.rejects(first, /timeout/);
    await assert.rejects(second, /timeout/);
    assert.deepEqual(await other, { url: 'cells/good.glb' });
    assert.deepEqual(seen, ['cells/bad.glb', 'cells/good.glb']);
    assert.equal(inflight.size, 0);
    inflight.clear();
  });

  test('clear() drops pending entries without resolving them', async () => {
    let resolveLoad;
    const inflight = createInflightOnce(() => new Promise((r) => { resolveLoad = r; }));
    const pending = inflight.once('cells/foyer.glb');
    await Promise.resolve();
    assert.equal(inflight.size, 1);
    inflight.clear();
    assert.equal(inflight.size, 0);
    resolveLoad({ url: 'cells/foyer.glb' });
    assert.deepEqual(await pending, { url: 'cells/foyer.glb' });
    assert.equal(inflight.size, 0);
  });
});
