// Authoritative door targets and object versions for the page (R3/W3, v1.9 W5). Pure module:
// no DOM and no three.js, so node --test covers rollback, lock authority and stale ordering.
//
// v1.9: `locked` is a persistent authoritative state, not merely a denial hint. It forces the
// closed target and marks the door locked; only a newer `open`/`closed` revision unlocks it.
// Revisions are per door and monotonic, so an older HTTP/stream echo cannot overwrite a newer object.

export function createDoorAuthority() {
  return { targets: new Map(), revisions: new Map(), locked: new Map() };
}

/**
 * Resolves one validated host door object.
 * Returns { apply, target, denial, pendingClose, stale, locked }:
 *  * apply=false: a stale revision, leave the current panel untouched;
 *  * target: the open/closed target the page must show (locked always closes);
 *  * denial: a locked hint; pendingClose: host keeps the door open for an occupant;
 *  * locked: persistent lock flag (v1.9), cleared only by a newer open/closed object.
 */
export function resolveDoorAuthority(authority, door) {
  if (!authority || !door || typeof door.doorId !== 'string') {
    return { apply: false, target: null, denial: false, pendingClose: false, stale: false, locked: false };
  }
  const revision = Number.isInteger(door.revision) ? door.revision : null;
  const previous = authority.revisions.get(door.doorId);
  if (revision !== null && previous !== undefined && revision < previous) {
    return { apply: false, target: null, denial: false, pendingClose: false, stale: true, locked: false };
  }
  if (revision !== null) authority.revisions.set(door.doorId, revision);
  if (door.state === 'locked') {
    authority.targets.set(door.doorId, false);
    authority.locked.set(door.doorId, true);
    return { apply: true, target: false, denial: true, pendingClose: false, stale: false, locked: true };
  }
  const target = door.state === 'open';
  authority.targets.set(door.doorId, target);
  authority.locked.set(door.doorId, false);
  return { apply: true, target, denial: false, pendingClose: door.pendingClose === true, stale: false, locked: false };
}
