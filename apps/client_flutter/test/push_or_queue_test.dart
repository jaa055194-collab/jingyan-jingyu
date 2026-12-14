import 'package:client_flutter/app/android_private_ai_chat_controller.dart';
import 'package:flutter_test/flutter_test.dart';

/// `pushOrQueueAfterFailure` keeps the ordinary sync semantics: a failed push
/// is rethrown unchanged, and a local queue problem can never replace it.
void main() {
  test('a successful push never touches the queue', () async {
    var enqueued = 0;
    final seq = await pushOrQueueAfterFailure(
      () async => 7,
      () async => enqueued++,
    );
    expect(seq, 7);
    expect(enqueued, 0);
  });

  test('a failed push is queued and rethrown unchanged', () async {
    final original = StateError('host unavailable');
    var enqueued = 0;
    await expectLater(
      pushOrQueueAfterFailure(
        () async => throw original,
        () async => enqueued++,
      ),
      throwsA(same(original)),
    );
    expect(enqueued, 1);
  });

  test('a queue failure never replaces the push failure', () async {
    final original = StateError('host unavailable');
    var enqueued = 0;
    await expectLater(
      pushOrQueueAfterFailure(
        () async => throw original,
        () async {
          enqueued++;
          throw StateError('keystore write failed');
        },
      ),
      throwsA(same(original)),
    );
    expect(enqueued, 1);
  });

  test('the original stack trace survives a queue failure', () async {
    final original = StateError('host unavailable');
    try {
      await pushOrQueueAfterFailure(
        () async => throw original,
        () async => throw StateError('keystore write failed'),
      );
      fail('the push failure must be rethrown');
    } catch (error, stack) {
      expect(error, same(original));
      expect(stack.toString(), isNot(contains('keystore')));
    }
  });
}
