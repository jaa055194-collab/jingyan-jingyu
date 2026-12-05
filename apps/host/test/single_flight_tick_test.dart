import 'dart:async';

import 'package:jingyu_host/src/runtime/single_flight_tick.dart';
import 'package:test/test.dart';

void main() {
  group('SingleFlightTick', () {
    test(
      'overlapping ticks share one run and never execute concurrently',
      () async {
        final tick = SingleFlightTick('test.overlap');
        final started = Completer<void>();
        final release = Completer<void>();
        var runs = 0;

        Future<void> action() async {
          runs++;
          started.complete();
          await release.future;
        }

        final first = tick.run(action);
        await started.future;
        final second = tick.run(action);
        final third = tick.run(action);

        expect(identical(first, second), isTrue);
        expect(identical(second, third), isTrue);
        expect(tick.isRunning, isTrue);
        expect(runs, 1);

        release.complete();
        await Future.wait<void>([first, second, third]);

        expect(tick.isRunning, isFalse);
        expect(tick.failures, 0);
        expect(runs, 1);
      },
    );

    test('a later tick runs after the previous tick settles', () async {
      final tick = SingleFlightTick('test.serial');
      var runs = 0;

      await tick.run(() async {
        runs++;
      });
      await tick.run(() async {
        runs++;
      });

      expect(runs, 2);
    });

    test(
      'a failed tick is swallowed, counted, and retried next time',
      () async {
        final tick = SingleFlightTick('test.failure');
        var runs = 0;

        await tick.run(() async {
          runs++;
          throw StateError('delivery unavailable');
        });

        expect(tick.failures, 1);
        expect(tick.isRunning, isFalse);

        await tick.run(() async {
          runs++;
        });

        expect(tick.failures, 1);
        expect(runs, 2);
      },
    );

    test('a synchronous exception releases the in-flight state', () async {
      final tick = SingleFlightTick('test.sync_failure');
      var runs = 0;

      await tick.run(() {
        runs++;
        throw StateError('synchronous failure');
      });

      expect(tick.failures, 1);
      expect(tick.isRunning, isFalse);

      await tick.run(() async {
        runs++;
      });

      expect(runs, 2);
    });
  });
}
