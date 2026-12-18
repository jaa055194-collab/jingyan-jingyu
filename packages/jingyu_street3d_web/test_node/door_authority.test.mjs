import assert from 'node:assert/strict';
import test from 'node:test';
import { createDoorAuthority, resolveDoorAuthority } from '../web/src/door-authority.js';

test('an open/closed object becomes the authoritative target and remembers its revision', () => {
  const authority = createDoorAuthority();
  assert.deepEqual(resolveDoorAuthority(authority, { doorId: 'study', state: 'open', revision: 4 }),
    { apply: true, target: true, denial: false, pendingClose: false, stale: false });
  assert.equal(authority.targets.get('study'), true);
  assert.equal(authority.revisions.get('study'), 4);
  assert.deepEqual(resolveDoorAuthority(authority, { doorId: 'study', state: 'closed', revision: 5 }).target, false);
});

test('a denied optimistic open restores the last authoritative closed target', () => {
  const authority = createDoorAuthority();
  resolveDoorAuthority(authority, { doorId: 'study', state: 'closed', revision: 2 });
  const denied = resolveDoorAuthority(authority, { doorId: 'study', state: 'locked', reason: 'door_locked', revision: 2 });
  assert.deepEqual(denied, { apply: true, target: false, denial: true, pendingClose: false, stale: false });
  assert.equal(authority.targets.get('study'), false);
});

test('a denied optimistic close restores the last authoritative open target', () => {
  const authority = createDoorAuthority();
  resolveDoorAuthority(authority, { doorId: 'study', state: 'open', revision: 7 });
  const denied = resolveDoorAuthority(authority, { doorId: 'study', state: 'locked' });
  assert.equal(denied.apply, true);
  assert.equal(denied.target, true);
  assert.equal(denied.denial, true);
  assert.equal(authority.targets.get('study'), true);
});

test('an unknown door denied before any object stays closed', () => {
  const authority = createDoorAuthority();
  assert.equal(resolveDoorAuthority(authority, { doorId: 'entry', state: 'locked' }).target, false);
});

test('a stale revision never changes the panel or the remembered target', () => {
  const authority = createDoorAuthority();
  resolveDoorAuthority(authority, { doorId: 'study', state: 'open', revision: 9 });
  const stale = resolveDoorAuthority(authority, { doorId: 'study', state: 'closed', revision: 8 });
  assert.deepEqual(stale, { apply: false, target: null, denial: false, pendingClose: false, stale: true });
  assert.equal(authority.targets.get('study'), true);
  assert.equal(authority.revisions.get('study'), 9);
  // Equal revisions are accepted (same object version may be echoed by HTTP and the stream).
  assert.equal(resolveDoorAuthority(authority, { doorId: 'study', state: 'open', revision: 9 }).apply, true);
});

test('pendingClose keeps the authoritative open target and is reported separately', () => {
  const authority = createDoorAuthority();
  const pending = resolveDoorAuthority(authority, { doorId: 'ldk_corridor', state: 'open', revision: 3, pendingClose: true });
  assert.deepEqual(pending, { apply: true, target: true, denial: false, pendingClose: true, stale: false });
  assert.equal(authority.targets.get('ldk_corridor'), true);
});

test('malformed input is ignored without touching state', () => {
  const authority = createDoorAuthority();
  assert.equal(resolveDoorAuthority(authority, null).apply, false);
  assert.equal(resolveDoorAuthority(null, { doorId: 'x', state: 'open' }).apply, false);
  assert.equal(authority.targets.size, 0);
});
