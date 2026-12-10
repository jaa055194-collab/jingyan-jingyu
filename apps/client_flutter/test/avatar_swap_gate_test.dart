// FR-39 hot-swap gate unit tests (pure Dart, no platform channels, no audio).
import 'package:client_flutter/features/world/avatar_swap_gate.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Ping extends ChangeNotifier {
  void ping() => notifyListeners();
}

AvatarPlaybackSource _source(
  bool Function() state,
  _Ping changes,
) => AvatarPlaybackSource(
  stateOf: () {
    final busy = state();
    return busy
        ? const AvatarPlaybackState(playing: true)
        : const AvatarPlaybackState.idle();
  },
  changes: changes,
);

void main() {
  group('decideAvatarSwap', () {
    test('no playback source keeps the pre-FR-39 first-frame behaviour', () {
      expect(decideAvatarSwap(null), AvatarSwapDecision.applyNow);
    });

    test('idle audio is the 口型≈0 point and applies now', () {
      expect(
        decideAvatarSwap(const AvatarPlaybackState.idle()),
        AvatarSwapDecision.applyNow,
      );
      expect(const AvatarPlaybackState.idle().mouthQuiet, isTrue);
      expect(const AvatarPlaybackState.idle().sentenceIndex, isNull);
      expect(const AvatarPlaybackState.idle().mouthOpenApprox, isNull);
    });

    test('playing defers; the client has no sentence/amplitude reading', () {
      const playing = AvatarPlaybackState(playing: true);
      expect(decideAvatarSwap(playing), AvatarSwapDecision.deferUntilQuiet);
      expect(playing.mouthQuiet, isFalse);
      // The chain cannot report these; the gate never invents them.
      expect(playing.sentenceIndex, isNull);
      expect(playing.mouthOpenApprox, isNull);
    });

    test('preparing an attempt (loading) also defers', () {
      const loading = AvatarPlaybackState(playing: false, loading: true);
      expect(decideAvatarSwap(loading), AvatarSwapDecision.deferUntilQuiet);
      // Mouth is quiet while loading, but a swap started now could land
      // mid-speech, which is exactly what FR-39 forbids.
      expect(loading.mouthQuiet, isTrue);
      expect(loading.idle, isFalse);
    });
  });

  group('AvatarSwapGate', () {
    test('applies immediately when quiet and reports no pending state', () {
      final ping = _Ping();
      addTearDown(ping.dispose);
      var applied = 0;
      final gate = AvatarSwapGate(_source(() => false, ping));
      expect(gate.submit(() => applied++), isTrue);
      expect(applied, 1);
      expect(gate.hasPending, isFalse);
    });

    test('defers while playing and releases once at the quiet point', () {
      final ping = _Ping();
      addTearDown(ping.dispose);
      var busy = true;
      var applied = 0;
      final gate = AvatarSwapGate(_source(() => busy, ping));

      expect(gate.submit(() => applied++), isFalse);
      expect(applied, 0);
      expect(gate.hasPending, isTrue);

      // Still busy: nothing runs.
      expect(gate.flush(), isFalse);
      expect(applied, 0);

      busy = false;
      expect(gate.flush(), isTrue);
      expect(applied, 1);
      expect(gate.hasPending, isFalse);

      // A second flush is a no-op (never double-applies).
      expect(gate.flush(), isFalse);
      expect(applied, 1);
    });

    test('a newer deferred swap replaces the older one', () {
      final ping = _Ping();
      addTearDown(ping.dispose);
      var busy = true;
      final applied = <String>[];
      final gate = AvatarSwapGate(_source(() => busy, ping));

      gate.submit(() => applied.add('first'));
      gate.submit(() => applied.add('second'));
      busy = false;
      gate.flush();

      expect(applied, ['second']);
    });

    test('waitForQuiet resolves true at the quiet point', () async {
      final ping = _Ping();
      addTearDown(ping.dispose);
      var busy = true;
      final gate = AvatarSwapGate(_source(() => busy, ping));

      final waiting = gate.waitForQuiet();
      var resolved = false;
      waiting.then((_) => resolved = true);
      await Future<void>.delayed(Duration.zero);
      expect(resolved, isFalse);

      busy = false;
      expect(gate.flush(), isTrue);
      expect(await waiting, isTrue);
    });

    test('waitForQuiet resolves immediately without a source', () async {
      final gate = AvatarSwapGate(null);
      expect(await gate.waitForQuiet(), isTrue);
    });

    test('cancel fails a wait and drops a pending swap (widget disposed)', () async {
      final ping = _Ping();
      addTearDown(ping.dispose);
      var busy = true;
      var applied = 0;
      final gate = AvatarSwapGate(_source(() => busy, ping));

      gate.submit(() => applied++);
      final waiting = gate.waitForQuiet();
      gate.cancel();

      expect(await waiting, isFalse);
      busy = false;
      expect(gate.flush(), isFalse);
      expect(applied, 0);
      expect(gate.hasPending, isFalse);
    });

    test('a throwing probe is treated as no source, never as blocked', () {
      final ping = _Ping();
      addTearDown(ping.dispose);
      final gate = AvatarSwapGate(
        AvatarPlaybackSource(
          stateOf: () => throw StateError('broken probe'),
          changes: ping,
        ),
      );
      var applied = 0;
      expect(gate.submit(() => applied++), isTrue);
      expect(applied, 1);
    });
  });
}
