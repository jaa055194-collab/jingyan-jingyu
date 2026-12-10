// Quality tiers and the adaptive render scale. Pure functions, so the node tests can cover them
// without a browser; stage.js and main.js use them for the renderer's pixel ratio.

export const QUALITIES = Object.freeze(['low', 'mid', 'high']);
export const RENDER_SCALES = Object.freeze([1, 0.85, 0.7, 0.6]);

/** Unknown values fall back to the previous default tier. */
export function normalizeQuality(value) {
  return QUALITIES.includes(value) ? value : 'high';
}

/** Device pixel ratio for a tier: low 1, mid up to 1.5, high up to 2; never above the device. */
export function pixelRatioFor(quality, devicePixelRatio) {
  const dpr = Math.max(1, Number(devicePixelRatio) || 1);
  const q = normalizeQuality(quality);
  if (q === 'low') return 1;
  if (q === 'mid') return Math.min(dpr, 1.5);
  return Math.min(dpr, 2);
}

export function clampRenderScale(scale) {
  const s = Number(scale);
  if (!Number.isFinite(s)) return 1;
  const floor = RENDER_SCALES[RENDER_SCALES.length - 1];
  return Math.min(1, Math.max(floor, s));
}

/** One rung down (direction < 0) or up the render-scale ladder. */
export function stepRenderScale(scale, direction) {
  const s = clampRenderScale(scale);
  let i = RENDER_SCALES.findIndex((r) => Math.abs(r - s) < 0.001);
  if (i < 0) i = direction < 0 ? 0 : RENDER_SCALES.length - 1;
  const next = Math.min(RENDER_SCALES.length - 1, Math.max(0, i + (direction < 0 ? 1 : -1)));
  return RENDER_SCALES[next];
}

/**
 * Adaptive render scale from the average interval between consecutive frames.
 * Slow windows (below about 25 fps) step the scale down; sustained fast windows step it back up.
 * Returns the next { scale, slow, fast } state; nothing happens without a usable average.
 */
export function adaptRenderScale(state, avgFrameMs, { slowMs = 40, fastMs = 35, slowWindows = 3, fastWindows = 6 } = {}) {
  const next = { scale: clampRenderScale(state?.scale ?? 1), slow: state?.slow ?? 0, fast: state?.fast ?? 0 };
  if (!Number.isFinite(avgFrameMs) || avgFrameMs <= 0) return next;
  if (avgFrameMs > slowMs) {
    next.slow += 1;
    next.fast = 0;
    if (next.slow >= slowWindows) {
      next.scale = stepRenderScale(next.scale, -1);
      next.slow = 0;
    }
    return next;
  }
  if (avgFrameMs < fastMs) {
    next.fast += 1;
    next.slow = 0;
    if (next.fast >= fastWindows) {
      next.scale = stepRenderScale(next.scale, 1);
      next.fast = 0;
    }
    return next;
  }
  next.slow = 0;
  next.fast = 0;
  return next;
}
