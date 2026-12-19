// W6 performance statistics: pure helpers shared by the page and the node tests.
//
// Definitions (R3/W6, aligned with the review):
//  - A frame interval is the wall-clock time between two consecutive successful WebGL submits
//    (after stage.render() returned). Real hitches (>250 ms) are kept; quiet periods are ended by
//    the caller (window reset on pause/hidden/context loss/reload/quality change).
//  - active fps = 1000 * N / sum(intervals in ms), where N is the number of valid intervals.
//  - P50/P95/P99 use the nearest-rank method: the ceil(p * N)-th smallest interval (1-based).
//  - 1% low fps = 1000 / mean of the slowest ceil(0.01 * N) intervals. It is only reported when the
//    sample has at least 100 intervals; smaller samples carry slow1MeanMs and low1Fps: null with
//    low1Unavailable: 'sample_below_100'.
// Intervals are kept as integer microseconds so an archived raw sample recomputes the same values.

export const MIN_SAMPLES_FOR_LOW1 = 100;
export const MAX_INTERVALS_PER_WINDOW = 600;
const MAX_VALID_INTERVAL_US = 10_000_000;

function round(value, digits) {
  if (value === null || value === undefined || !Number.isFinite(value)) return null;
  const f = 10 ** digits;
  return Math.round(value * f) / f;
}

/** Nearest-rank percentile of an ascending array; p in (0, 1]. */
export function nearestRank(sorted, p) {
  if (!sorted.length) return null;
  const rank = Math.max(1, Math.ceil(p * sorted.length));
  return sorted[Math.min(sorted.length - 1, rank - 1)];
}

/**
 * Summarizes raw frame-interval samples in integer microseconds.
 * Returns null fields (never NaN/0 stand-ins) when there is nothing to report.
 */
export function summarizeIntervalsUs(intervalsUs, { minSamplesForLow1 = MIN_SAMPLES_FOR_LOW1 } = {}) {
  const clean = [];
  for (const value of intervalsUs ?? []) {
    if (typeof value === 'number' && Number.isFinite(value) && value > 0 && value <= MAX_VALID_INTERVAL_US) clean.push(value);
  }
  const n = clean.length;
  if (n === 0) {
    return {
      intervalCount: 0, sumMs: 0, fps: null,
      p50Ms: null, p95Ms: null, p99Ms: null, worstMs: null, meanMs: null,
      slow1MeanMs: null, low1Fps: null, low1Unavailable: 'no_frames',
    };
  }
  const sorted = clean.slice().sort((a, b) => a - b);
  let sumUs = 0;
  for (const value of sorted) sumUs += value;
  const slowCount = Math.max(1, Math.ceil(0.01 * n));
  let slowUs = 0;
  for (let i = n - slowCount; i < n; i += 1) slowUs += sorted[i];
  const slow1MeanMs = slowUs / slowCount / 1000;
  const enoughForLow1 = n >= minSamplesForLow1;
  return {
    intervalCount: n,
    sumMs: round(sumUs / 1000, 3),
    fps: round((n * 1e6) / sumUs, 3),
    p50Ms: round(nearestRank(sorted, 0.5) / 1000, 3),
    p95Ms: round(nearestRank(sorted, 0.95) / 1000, 3),
    p99Ms: round(nearestRank(sorted, 0.99) / 1000, 3),
    worstMs: round(sorted[n - 1] / 1000, 3),
    meanMs: round(sumUs / n / 1000, 3),
    slow1MeanMs: round(slow1MeanMs, 3),
    low1Fps: enoughForLow1 ? round(1000 / slow1MeanMs, 3) : null,
    low1Unavailable: enoughForLow1 ? null : 'sample_below_100',
  };
}

/**
 * Collects the raw intervals between consecutive successful renders inside one stats window.
 * Preallocates the backing array; `mark(nowMs)` is O(1) and only runs while stats are enabled.
 * `take()` returns the window sample and starts a new interval list while keeping the last
 * timestamp, so the interval crossing a window boundary is not lost.
 */
export function createWindowMeter({ maxIntervals = MAX_INTERVALS_PER_WINDOW } = {}) {
  const raw = new Array(maxIntervals);
  let length = 0;
  let dropped = 0;
  let last = null;
  let base = null;
  return {
    /** Starts a new measurement segment (drops the boundary interval). */
    reset(nowMs = null) {
      length = 0;
      dropped = 0;
      last = nowMs;
      base = nowMs;
    },
    /** Records a successful render at `nowMs` (performance.now()). */
    mark(nowMs) {
      if (last !== null) {
        const deltaUs = Math.round((nowMs - last) * 1000);
        if (deltaUs > 0 && deltaUs <= MAX_VALID_INTERVAL_US) {
          if (length < maxIntervals) raw[length++] = deltaUs;
          else dropped += 1;
        }
      }
      last = nowMs;
    },
    /** Returns the intervals since the last take/clear and resets the list. */
    take() {
      const intervalsUs = raw.slice(0, length);
      length = 0;
      const out = { intervalsUs, dropped, intervalCount: intervalsUs.length };
      dropped = 0;
      return out;
    },
    /** Drops the recorded intervals when stats are turned off (frees references). */
    release() {
      length = 0;
      dropped = 0;
      last = null;
      base = null;
    },
    get size() { return length; },
    get droppedCount() { return dropped; },
  };
}

/**
 * Builds the stats payload's optional `window` block from raw intervals and elapsed time.
 * `frames` is the exact number of drawn frames in the window and `durationMs` its actual
 * wall-clock length; 1000 * sum(frames) / sum(durationMs) over running windows is the 30 fps
 * acceptance ratio used by tool/perf. The interval summary below it is stutter diagnostics.
 */
export function windowPayload(intervalsUs, dropped, elapsedMs, extra = {}) {
  const summary = summarizeIntervalsUs(intervalsUs);
  return {
    ...summary,
    dropped: dropped ?? 0,
    elapsedMs: round(Number(elapsedMs) || 0, 1),
    intervalsUs: Array.isArray(intervalsUs) ? intervalsUs.slice() : [],
    ...extra,
  };
}
