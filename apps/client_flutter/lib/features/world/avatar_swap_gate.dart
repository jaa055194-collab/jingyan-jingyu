// FR-39 hot-swap gate: decide *when* an avatar hot-swap may become visible.
//
// What the client can actually report (verified against the existing playback
// chain: `ClientRuntime.playVoiceMessage` → native `playVoiceMessage` →
// `_finishNativeVoice`; `ShellVoicePlayback{messageId, phase}`):
//   * whether the app's single audio slot is busy for one read-aloud attempt
//     (phase loading/playing);
//   * NOT a per-sentence index or text boundary — the host synthesises the whole
//     reply into one audio blob and the native player reports only completion;
//   * NOT a lip-sync amplitude — there is no viseme/mouth signal back to Dart.
//
// This module therefore does not invent those values. It exposes the one real
// signal (busy/idle) plus nullable placeholders that stay null until a real
// source exists, and decides:
//   * no playback source  → apply now (the #310 "replace after first frame" path,
//     which never touches audio);
//   * idle (mouth≈0)      → apply now;
//   * busy                → defer until the attempt ends. With no sentence or
//     amplitude reading, "playback finished" is the only safe visible point.
import 'dart:async';

import 'package:flutter/foundation.dart';

/// A read-only snapshot of what the playback chain can report right now.
///
/// [sentenceIndex] and [mouthOpenApprox] are null when the chain has no such
/// signal; they must never be filled with guesses.
@immutable
class AvatarPlaybackState {
  const AvatarPlaybackState({
    required this.playing,
    this.loading = false,
    this.sentenceIndex,
    this.mouthOpenApprox,
  });

  /// Nothing is being spoken and no attempt is being prepared.
  const AvatarPlaybackState.idle()
    : playing = false,
      loading = false,
      sentenceIndex = null,
      mouthOpenApprox = null;

  /// True while one read-aloud attempt is audible.
  final bool playing;

  /// True while an attempt is being fetched/prepared (no audio yet, but a
  /// visible swap started now could land mid-speech, so it is also deferred).
  final bool loading;

  /// Current sentence index, or null when the chain cannot report boundaries.
  final int? sentenceIndex;

  /// Lip-sync amplitude in 0..1, or null when no lip-sync signal exists.
  final double? mouthOpenApprox;

  /// Whether the playback chain is idle (no audio, no pending attempt).
  bool get idle => !playing && !loading;

  /// The 口型≈0 approximation this client can honestly make: an idle audio slot
  /// means no mouth movement. While audio plays there is no amplitude reading,
  /// so it is deliberately not treated as quiet.
  bool get mouthQuiet => !playing;

  @override
  bool operator ==(Object other) =>
      other is AvatarPlaybackState &&
      other.playing == playing &&
      other.loading == loading &&
      other.sentenceIndex == sentenceIndex &&
      other.mouthOpenApprox == mouthOpenApprox;

  @override
  int get hashCode =>
      Object.hash(playing, loading, sentenceIndex, mouthOpenApprox);

  @override
  String toString() =>
      'AvatarPlaybackState(playing: $playing, loading: $loading, '
      'sentenceIndex: $sentenceIndex, mouthOpenApprox: $mouthOpenApprox)';
}

/// Whether a hot-swap may become visible now, or must wait for a quiet point.
enum AvatarSwapDecision { applyNow, deferUntilQuiet }

/// The whole policy, as one pure function.
///
/// A null state means there is no playback source at all: keep the pre-existing
/// "#310 first-frame replacement" behaviour rather than blocking swaps forever.
AvatarSwapDecision decideAvatarSwap(AvatarPlaybackState? state) {
  if (state == null) return AvatarSwapDecision.applyNow;
  if (state.idle) return AvatarSwapDecision.applyNow;
  // Audible or still preparing: the only safe point is the end of the attempt.
  // (If a future source reports `sentenceIndex` or a near-zero
  // `mouthOpenApprox`, it should extend this function with that check.)
  return AvatarSwapDecision.deferUntilQuiet;
}

/// Reads one fresh state from the app's playback chain.
typedef AvatarPlaybackProbe = AvatarPlaybackState? Function();

/// A read-only link to the app's playback chain.
///
/// [changes] must fire on every phase change (the shell view model is a
/// [ChangeNotifier]). It is only listened to; the gate never stops, starts or
/// reconfigures audio.
final class AvatarPlaybackSource {
  const AvatarPlaybackSource({required this.stateOf, required this.changes});

  final AvatarPlaybackProbe stateOf;
  final Listenable changes;
}

/// Queues at most one hot-swap requested at an unsafe moment and releases it at
/// the next quiet observation. Pure logic: no timers, no audio calls.
final class AvatarSwapGate {
  AvatarSwapGate(this.source);

  final AvatarPlaybackSource? source;

  VoidCallback? _pending;
  final List<Completer<bool>> _waiters = <Completer<bool>>[];

  /// Whether a swap is waiting for a quiet point.
  bool get hasPending => _pending != null || _waiters.isNotEmpty;

  /// Runs [action] now when the playback chain allows it and returns true.
  /// Otherwise stores it (replacing any older pending swap) and returns false.
  bool submit(VoidCallback action) {
    if (decideAvatarSwap(_state()) == AvatarSwapDecision.applyNow) {
      _pending = null;
      action();
      return true;
    }
    _pending = action;
    return false;
  }

  /// Completes with true at the next quiet observation; false when cancelled
  /// (for example the card is disposed). Resolves immediately when there is no
  /// playback source or it is already quiet, so the #310 path is unchanged.
  Future<bool> waitForQuiet() {
    if (decideAvatarSwap(_state()) == AvatarSwapDecision.applyNow) {
      return Future<bool>.value(true);
    }
    final waiter = Completer<bool>();
    _waiters.add(waiter);
    return waiter.future;
  }

  /// Releases waiters and the pending swap when the chain is quiet now.
  /// Returns true when at least one waiter was released or the swap ran.
  bool flush() {
    if (decideAvatarSwap(_state()) != AvatarSwapDecision.applyNow) {
      return false;
    }
    final waiters = List<Completer<bool>>.of(_waiters);
    _waiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete(true);
    }
    final VoidCallback? action = _pending;
    if (action != null) {
      _pending = null;
      action();
    }
    return waiters.isNotEmpty || action != null;
  }

  /// Drops a pending swap and fails waiters (for example when the widget goes
  /// away, so a staged preload is never swapped in later).
  void cancel() {
    _pending = null;
    final waiters = List<Completer<bool>>.of(_waiters);
    _waiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete(false);
    }
  }

  AvatarPlaybackState? _state() {
    final AvatarPlaybackSource? source = this.source;
    if (source == null) return null;
    try {
      return source.stateOf();
    } on Object {
      // A broken probe must not block the UI: treat it as "no source".
      return null;
    }
  }
}
