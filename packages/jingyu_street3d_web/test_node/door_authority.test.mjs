import assert from 'node:assert/strict';
import test from 'node:test';
import { createDoorAuthority, resolveDoorAuthority } from '../web/src/door-authority.js';

test('an open/closed object becomes the authoritative target and remembers its revision', () => {
  const authority = createDoorAuthority();
  assert.deepEqual(resolveDoorAuthority(authority, { doorId: 'study', state: 'open', revision: 4 }),
    { apply: true, target: true, denial: false, pendingClose: false, stale: false, locked: false });
  assert.equal(authority.targets.get('study'), true);
  assert.equal(authority.revisions.get('study'), 4);
  assert.deepEqual(resolveDoorAuthority(authority, { doorId: 'study', state: 'closed', revision: 5 }).target, false);
});

test('v1.9 locked is a persistent authoritative closed state, not an optimistic-open rollback', () => {
  const authority = createDoorAuthority();
  resolveDoorAuthority(authority, { doorId: 'study', state: 'closed', revision: 2 });
  const locked = resolveDoorAuthority(authority, { doorId: 'study', state: 'locked', reason: 'owner_only', revision: 3 });
  assert.deepEqual(locked, { apply: true, target: false, denial: true, pendingClose: false, stale: false, locked: true });
  assert.equal(authority.targets.get('study'), false);
  assert.equal(authority.locked.get('study'), true);
  // An old open target cannot survive a lock; only a newer open/closed revision unlocks.
  const reopened = resolveDoorAuthority(authority, { doorId: 'study', state: 'open', revision: 4 });
  assert.equal(reopened.target, true);
  assert.equal(reopened.locked, false);
  assert.equal(authority.locked.get('study'), false);
});

test('a locked open door becomes closed and is marked locked even before any known target', () => {
  const authority = createDoorAuthority();
  resolveDoorAuthority(authority, { doorId: 'study', state: 'open', revision: 7 });
  const locked = resolveDoorAuthority(authority, { doorId: 'study', state: 'locked', revision: 8 });
  assert.equal(locked.apply, true);
  assert.equal(locked.target, false);
  assert.equal(locked.denial, true);
  assert.equal(locked.locked, true);
  assert.equal(authority.targets.get('study'), false);
});

test('an unknown door denied before any object stays closed', () => {
  const authority = createDoorAuthority();
  const locked = resolveDoorAuthority(authority, { doorId: 'entry', state: 'locked' });
  assert.equal(locked.target, false);
  assert.equal(locked.locked, true);
});

test('a stale revision never changes the panel or the remembered target', () => {
  const authority = createDoorAuthority();
  resolveDoorAuthority(authority, { doorId: 'study', state: 'open', revision: 9 });
  const stale = resolveDoorAuthority(authority, { doorId: 'study', state: 'closed', revision: 8 });
  assert.deepEqual(stale, { apply: false, target: null, denial: false, pendingClose: false, stale: true, locked: false });
  assert.equal(authority.targets.get('study'), true);
  assert.equal(authority.revisions.get('study'), 9);
  // Equal revisions are accepted (same object version may be echoed by HTTP and the stream).
  assert.equal(resolveDoorAuthority(authority, { doorId: 'study', state: 'open', revision: 9 }).apply, true);
});

test('pendingClose keeps the authoritative open target and is reported separately', () => {
  const authority = createDoorAuthority();
  const pending = resolveDoorAuthority(authority, { doorId: 'ldk_corridor', state: 'open', revision: 3, pendingClose: true });
  assert.deepEqual(pending, { apply: true, target: true, denial: false, pendingClose: true, stale: false, locked: false });
  assert.equal(authority.targets.get('ldk_corridor'), true);
});

test('malformed input is ignored without touching state', () => {
  const authority = createDoorAuthority();
  assert.equal(resolveDoorAuthority(authority, null).apply, false);
  assert.equal(resolveDoorAuthority(null, { doorId: 'x', state: 'open' }).apply, false);
  assert.equal(authority.targets.size, 0);
  assert.equal(authority.locked.size, 0);
});
