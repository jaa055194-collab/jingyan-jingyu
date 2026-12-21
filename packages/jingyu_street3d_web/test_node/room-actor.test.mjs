import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
import { validatePresence } from '../web/src/protocol.js';
import { ResidentModels } from '../web/src/resident-models.js';

// Run the page's production handlers without starting WebGL or a browser.
const page = readFileSync(new URL('../web/src/main.js', import.meta.url), 'utf8');
function handler(name) {
  const start = page.indexOf('function ' + name + '(');
  assert.ok(start >= 0, name);
  return page.slice(start, page.indexOf('\n}', start) + 2);
}

test('stationary room actor swaps, releases and rejects late grants', async () => {
  const actors = new Map();
  const pending = [];
  const released = [];
  const slots = new ResidentModels(id => scene.rebuildHomeActor(id), value => released.push(value));
  const scene = {
    validateHome: home => ({ home, errors: [] }),
    clearHome() { slots.clear(); actors.clear(); scene.homeResidentSignature = ''; },
    resetHomeMilestones() {}, markMilestone() {}, startPerfSegment() {}, noteActionApplied() {},
    setStreetVisible() {}, interiorManifest: null, flags: {}, frameHome() {}, updateHint() {},
    buildHome: () => ({ group: { add() {} } }), stage: { scene: { add() {} } },
    addHomeActors() { scene.applyHomeResidents(scene.homeSnapshot.residents); },
    homeActors: actors, homeSnapshot: null, sceneMode: 'home', homeResidentSignature: '',
    home: { group: { add() {} } }, interior: null, counts: {}, config: { maxResidents: 8 },
    validatePresence, reportErrors(errors) { assert.deepEqual(errors, []); }, requestRender() {},
    vrmRuntime: { residentModels: slots, loadRoomModel: () => new Promise(resolve => pending.push(resolve)) },
    createResidentActor({ id, role }) {
      return { group: { userData: {} }, model: slots.template(id, role) ?? 'default',
        update(position) { this.position = position; }, dispose() { this.disposed = true; } };
    },
  };
  const names = ['onHome', 'placeHomeResident', 'rebuildHomeActor', 'syncRoomModels', 'applyHomeResidents', 'onHomePresence'];
  runInNewContext(names.map(handler).join('\n'), scene);
  const alice = { residentId: 'alice', spaceId: 'room', role: 'friend', x: 1, y: 0, z: 2 };
  const bob = { ...alice, residentId: 'bob' };
  const ref = { ownerId: 'alice', assetId: 'm', sha256: 'a'.repeat(64) };
  const send = model => scene.onHomePresence({ t: 1, residents: [{ ...alice, publicVrm: model }, bob] });
  const enter = () => scene.onHome({ visitor: true, space: { spaceId: 'room' }, residents: [alice, bob] });
  enter();
  const bystander = actors.get('bob');
  const original = actors.get('alice');
  assert.equal(original.model, 'default');
  send(ref);
  pending.shift()('custom');
  await new Promise(resolve => setImmediate(resolve));
  const custom = actors.get('alice');
  assert.equal(original.disposed, true);
  assert.equal(custom.model, 'custom');
  assert.equal(custom.position.x, 1);
  assert.equal(custom.position.z, 2);
  send(null);
  assert.equal(custom.disposed, true);
  assert.equal(actors.get('alice').model, 'default');
  send(ref);
  send(null);
  pending.shift()('late');
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(actors.get('alice').model, 'default');
  assert.equal(actors.get('bob'), bystander);
  assert.deepEqual(released, ['custom', 'late']);
  enter();
  send(ref);
  pending.shift()('restored');
  await new Promise(resolve => setImmediate(resolve));
  const restored = actors.get('alice');
  assert.equal(restored.model, 'restored');
  send({ ...ref, sha256: 'b'.repeat(64) });
  assert.equal(restored.disposed, true);
  assert.equal(actors.get('alice').model, 'default');
  pending.shift()('next');
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(actors.get('alice').model, 'next');
});
