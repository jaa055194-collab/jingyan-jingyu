import assert from 'node:assert/strict';
import test from 'node:test';
import {
  MIN_SAMPLES_FOR_LOW1, createWindowMeter, nearestRank, summarizeIntervalsUs, windowPayload,
} from '../web/src/stats.js';

test('W6 vector: 990×33,333 µs + 9×50,000 µs + 1×500,000 µs', () => {
  const intervals = [
    ...Array(990).fill(33333),
    ...Array(9).fill(50000),
    500000,
  ];
  const s = summarizeIntervalsUs(intervals);
  assert.equal(s.intervalCount, 1000);
  assert.equal(s.fps, 29.455);
  assert.equal(s.p99Ms, 33.333);
  assert.equal(s.p50Ms, 33.333);
  assert.equal(s.p95Ms, 33.333);
  assert.equal(s.worstMs, 500);
  assert.equal(s.slow1MeanMs, 95);
  assert.equal(s.low1Fps, 10.526);
  assert.equal(s.low1Unavailable, null);
  assert.equal(s.sumMs, 33949.67);
});

test('nearest-rank percentiles use ceil(p×N) from 1', () => {
  assert.equal(nearestRank([10, 20, 30, 40], 0.5), 20);
  assert.equal(nearestRank([10, 20, 30, 40], 0.51), 30);
  assert.equal(nearestRank([10, 20, 30, 40], 0.95), 40);
  assert.equal(nearestRank([10, 20, 30, 40], 0.99), 40);
  assert.equal(nearestRank([], 0.5), null);
  // p99 of 1000 samples is the 990th (1-based) = index 989.
  const sorted = Array.from({ length: 1000 }, (_, i) => i + 1);
  assert.equal(nearestRank(sorted, 0.99), 990);
});

test('1% low is withheld below 100 intervals but slow1MeanMs is still reported', () => {
  const small = summarizeIntervalsUs(Array(30).fill(33333));
  assert.equal(small.intervalCount, 30);
  assert.equal(small.fps, 30);
  assert.equal(small.slow1MeanMs, 33.333);
  assert.equal(small.low1Fps, null);
  assert.equal(small.low1Unavailable, 'sample_below_100');
  const exact = summarizeIntervalsUs(Array(MIN_SAMPLES_FOR_LOW1).fill(40000));
  assert.equal(exact.low1Fps, 25);
  assert.equal(exact.low1Unavailable, null);
});

test('an empty or junk-only sample reports null metrics, never zeros', () => {
  for (const sample of [[], [0, -5, NaN, Infinity, null, 20_000_000]]) {
    const s = summarizeIntervalsUs(sample);
    assert.equal(s.intervalCount, 0);
    assert.equal(s.fps, null);
    assert.equal(s.p99Ms, null);
    assert.equal(s.low1Fps, null);
    assert.equal(s.low1Unavailable, 'no_frames');
    assert.equal(s.sumMs, 0);
  }
  // A mixed sample keeps only valid values.
  const mixed = summarizeIntervalsUs([0, NaN, 33333, -1, 34200, 20_000_000]);
  assert.equal(mixed.intervalCount, 2);
  assert.equal(mixed.p50Ms, 33.333);
});

test('window meter keeps real hitches, drops nothing under the cap, and keeps the boundary interval', () => {
  const meter = createWindowMeter({ maxIntervals: 4 });
  meter.mark(100); // baseline
  meter.mark(133.4); // 33.4 ms
  meter.mark(167.4); // 34 ms
  meter.mark(667.4); // 500 ms hitch — kept
  meter.mark(700.8); // 33.4 ms
  const first = meter.take();
  assert.deepEqual(first.intervalsUs, [33400, 34000, 500000, 33400]);
  assert.equal(first.intervalCount, 4);
  assert.equal(first.dropped, 0);
  // Next window starts with the interval crossing the window boundary.
  meter.mark(734.2);
  meter.mark(767.6);
  const second = meter.take();
  assert.deepEqual(second.intervalsUs, [33400, 33400]);
  // Over the cap counts dropped samples instead of growing.
  meter.mark(800);
  meter.mark(834);
  meter.mark(868);
  meter.mark(902);
  meter.mark(936);
  meter.mark(970);
  const third = meter.take();
  assert.equal(third.intervalCount, 4);
  assert.equal(third.dropped, 2);
  assert.equal(meter.size, 0);
});

test('window meter reset starts a new segment; release frees the buffer', () => {
  const meter = createWindowMeter();
  meter.mark(1000);
  meter.mark(1033.33);
  meter.reset(null);
  meter.mark(2000);
  assert.equal(meter.take().intervalCount, 0);
  meter.mark(2033.33);
  assert.equal(meter.take().intervalCount, 1);
  meter.release();
  meter.mark(3000);
  meter.mark(3033.33);
  assert.equal(meter.size, 1);
  meter.reset(5000);
  meter.mark(5033.33);
  assert.equal(meter.take().intervalCount, 1);
});

test('window payload carries raw intervals, frames and duration for recomputation', () => {
  const intervals = [33333, 33400, 33200];
  const payload = windowPayload(intervals, 1, 99.6, {
    windowSeq: 3, segment: 2, frames: 30, durationMs: 1000,
  });
  assert.equal(payload.windowSeq, 3);
  assert.equal(payload.segment, 2);
  assert.equal(payload.frames, 30);
  assert.equal(payload.durationMs, 1000);
  assert.equal(payload.elapsedMs, 99.6);
  assert.equal(payload.dropped, 1);
  assert.deepEqual(payload.intervalsUs, [33333, 33400, 33200]);
  assert.equal(payload.low1Fps, null);
  assert.equal(payload.fps, 30.02);
});

test('window payload does not alias the meter array', () => {
  const intervals = [33333, 33400];
  const payload = windowPayload(intervals, 0, 33.4);
  intervals.push(1);
  assert.equal(payload.intervalsUs.length, 2);
});
