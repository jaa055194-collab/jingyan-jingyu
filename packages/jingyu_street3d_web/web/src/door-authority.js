// Authoritative door targets and object versions for the page (R3/W3). Pure module: no DOM and
// no three.js, so node --test covers denial rollback and stale-version ordering directly.
//
// The page animates a door optimistically when the player interacts. Only an `open`/`closed`
// host object changes the remembered authoritative target; a `locked` denial restores that target
// instead of leaving the optimistic panel/collision in place. Revisions are per door and
// monotonic, so an older HTTP/stream echo can never overwrite a newer object.

export function createDoorAuthority() {
  return { targets: new Map(), revisions: new Map() };
}

/**
 * Resolves one validated host door object.
 * Returns { apply, target, denial, pendingClose, stale }:
 *  * apply=false: a stale revision, leave the current panel untouched;
 *  * target: the open/closed target the page must show (including rollback on denial);
 *  * denial: `locked` hint only; pendingClose: host keeps the door open for an occupant.
 */
export function resolveDoorAuthority(authority, door) {
  if (!authority || !door || typeof door.doorId !== 'string') {
    return { apply: false, target: null, denial: false, pendingClose: false, stale: false };
  }
  const revision = Number.isInteger(door.revision) ? door.revision : null;
  const previous = authority.revisions.get(door.doorId);
  if (revision !== null && previous !== undefined && revision < previous) {
    return { apply: false, target: null, denial: false, pendingClose: false, stale: true };
  }
  if (revision !== null) authority.revisions.set(door.doorId, revision);
  if (door.state === 'locked') {
    return {
      apply: true,
      target: authority.targets.get(door.doorId) ?? false,
      denial: true,
      pendingClose: false,
      stale: false,
    };
  }
  const target = door.state === 'open';
  authority.targets.set(door.doorId, target);
  return { apply: true, target, denial: false, pendingClose: door.pendingClose === true, stale: false };
}
