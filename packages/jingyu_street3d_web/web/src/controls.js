// Pointer ownership for the on-screen walking stick (R3/W3). Pure state machine: no DOM, no
// three.js, so node --test drives it directly.
//
// Rules:
//  * The stick only ever produces a movement vector for the character; it never touches the camera.
//  * A pointer can drive the stick only when it is the sole pointer down and landed on the stick.
//  * Any additional simultaneous pointer clears the input ("multitouch"). The stick stays idle
//    until every pointer is lifted; a still-held finger cannot resume walking by itself.
//  * blur / page hide / lost capture / room switch clear the input explicitly with a reason.
//  * A second pointerDown never overwrites the active pointer id: releases always match the
//    pointer that started the movement.
import { stickVector } from './joystick.js';

const KNOB_INSET_PX = 22;

function idleStick() {
  return { x: 0, y: 0, active: false, magnitude: 0 };
}

const idleKnob = () => ({ x: 0, y: 0 });

/**
 * Creates the input controller. `onChange(stick, reason)` fires whenever the movement vector may
 * have changed; the caller copies it into the frame loop and moves the knob.
 */
export function createInputController({ onChange = () => {} } = {}) {
  let stick = idleStick();
  let knob = idleKnob();
  let activeId = null;
  let enabled = true;
  let multi = false;
  // Every pointer currently down anywhere on the page, whether or not it started on the stick.
  const down = new Map();

  const emit = (reason) => onChange({ ...stick }, reason);

  function reset() {
    activeId = null;
    stick = idleStick();
    knob = idleKnob();
  }

  function clear(reason) {
    const hadInput = activeId !== null || stick.active || stick.x !== 0 || stick.y !== 0;
    reset();
    if (hadInput) emit(reason);
  }

  function updateFrom(x, y, rect) {
    const radius = Math.max(1, rect.width / 2);
    const cx = rect.left + rect.width / 2;
    const cy = rect.top + rect.height / 2;
    const dx = x - cx;
    const dy = y - cy;
    stick = stickVector(dx, dy, radius);
    const len = Math.hypot(dx, dy) || 1;
    const reach = Math.min(1, len / radius) * Math.max(0, radius - KNOB_INSET_PX);
    knob = { x: (dx / len) * reach, y: (dy / len) * reach };
    emit('move');
  }

  return {
    get stick() {
      return { ...stick };
    },
    get knob() {
      return { ...knob };
    },
    get activePointerId() {
      return activeId;
    },
    get pointerCount() {
      return down.size;
    },
    get enabled() {
      return enabled;
    },

    /**
     * A pointer went down somewhere on the page. Only a sole pointer on the stick starts a walk;
     * any pointer landing while another is down cancels the input and locks it until all lift.
     * Returns true when this pointer now drives the stick.
     */
    pointerDown({ pointerId, x = 0, y = 0, onStick = false, rect = null }) {
      if (!enabled || down.has(pointerId)) return false;
      down.set(pointerId, { onStick: !!onStick });
      if (down.size > 1) {
        multi = true;
        clear('multitouch');
        return false;
      }
      if (!onStick || !rect) return false;
      activeId = pointerId;
      updateFrom(x, y, rect);
      return true;
    },

    /** Only the pointer that owns the stick moves it; other pointers are ignored. */
    pointerMove({ pointerId, x = 0, y = 0, rect = null }) {
      if (pointerId !== activeId || multi || !rect || !enabled) return false;
      updateFrom(x, y, rect);
      return true;
    },

    /** Releases a pointer; the matching active pointer always clears movement. */
    pointerUp({ pointerId, cancel = false }) {
      const known = down.get(pointerId);
      down.delete(pointerId);
      if (down.size === 0) multi = false;
      if (pointerId !== activeId) return false;
      clear(cancel ? 'pointercancel' : 'release');
      return true;
    },

    /** Explicit clear, e.g. room switch or camera takeover. Keeps held pointers tracked. */
    clear(reason = 'cleared') {
      clear(reason);
    },

    /** Pointer capture vanished without a pointerup (an OS interruption, a modal, etc.). */
    lostCapture({ pointerId }) {
      let hit = false;
      for (const id of [...down.keys()]) {
        if (id === pointerId) down.delete(id);
      }
      if (down.size === 0) multi = false;
      if (pointerId === activeId) {
        clear('lostcapture');
        hit = true;
      }
      return hit;
    },

    /** Window blur / page hide / visibility loss: drop every pointer and release the stick. */
    suspend(reason = 'blur') {
      down.clear();
      multi = false;
      clear(reason);
    },

    /** Turning controls off (home exit, pause, no local player) always releases the stick. */
    setEnabled(next) {
      enabled = !!next;
      if (!enabled) {
        down.clear();
        multi = false;
        clear('disabled');
      }
    },
  };
}
