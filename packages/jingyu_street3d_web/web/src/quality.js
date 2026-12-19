// Quality tiers and the adaptive render scale. Pure functions, so the node tests can cover them
// without a browser; stage.js and main.js use them for the renderer's pixel ratio and shadows.
// W6: one explicit profile table is the single source of truth for a quality tier. The host only
// picks low/mid/high; the page interprets the tier and reports the effective values in stats.
// `anisotropy` is the W6 candidate cap for the PR2 experiment and is not applied to textures yet:
// PR1 keeps the existing texture sampling parameters.

export const QUALITIES = Object.freeze(['low', 'mid', 'high']);
export const RENDER_SCALES = Object.freeze([1, 0.85, 0.7, 0.6]);
export const QUALITY_PROFILE_VERSION = 1;

// Values follow the R3/W6 quality table (quality first: every tier keeps the real interior GLBs,
// antialias, the same residents and actions; only pixel ratio and shadow-map size change).
export const QUALITY_PROFILES = Object.freeze({
  low: Object.freeze({ quality: 'low', pixelRatioCap: 1, shadowMapSize: 1024, anisotropy: 1 }),
  mid: Object.freeze({ quality: 'mid', pixelRatioCap: 1.5, shadowMapSize: 2048, anisotropy: 2 }),
  high: Object.freeze({ quality: 'high', pixelRatioCap: 2, shadowMapSize: 2048, anisotropy: 4 }),
});

/** Unknown values fall back to the previous default tier. */
export function normalizeQuality(value) {
  return QUALITIES.includes(value) ? value : 'high';
}

/** The explicit profile for a tier; unknown tiers use the high profile. */
export function qualityProfile(quality) {
  return QUALITY_PROFILES[normalizeQuality(quality)];
}

/** Device pixel ratio for a tier: the tier's cap, never above the device. */
export function pixelRatioFor(quality, devicePixelRatio) {
  const dpr = Math.max(1, Number(devicePixelRatio) || 1);
  return Math.min(dpr, qualityProfile(quality).pixelRatioCap);
}

/** Shadow-map edge in pixels for a tier. */
export function shadowMapSizeFor(quality) {
  return qualityProfile(quality).shadowMapSize;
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
 * W6 hosts send adaptiveResolution=false, so this only serves old hosts that omit the flag.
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
