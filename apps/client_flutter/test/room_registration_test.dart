import 'dart:async';
import 'package:client_flutter/features/world/room_registration.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('exhausted native registration clears access without publishing', () async {
    var attempts = 0;
    var cleared = false;
    await RoomRegistration().replace(
      register: () async { attempts++; throw StateError('transport'); },
      publish: () => fail('published before registration'),
      retryDelay: Duration.zero,
      onExhausted: () async { cleared = true; },
    );
    expect(attempts, 3);
    expect(cleared, isTrue);
  });
  test('roomFiles waits for registration and drops revoked completions', () async {
    final gate = RoomRegistration();
    final native = Completer<void>();
    final shown = <String>[];
    final pending = gate.replace(register: () => native.future, publish: () => shown.add('old'));
    expect(shown, isEmpty);
    gate.invalidate();
    native.complete();
    await pending;
    expect(shown, isEmpty);
  });

  test('roomFiles retries failure and ignores the superseded version', () async {
    final gate = RoomRegistration();
    final old = Completer<void>();
    final shown = <String>[];
    final pending = gate.replace(register: () => old.future, publish: () => shown.add('old'));
    var attempts = 0;
    await gate.replace(register: () async {
      if (++attempts == 1) throw StateError('native unavailable');
    }, retryDelay: Duration.zero, publish: () => shown.add('new'));
    old.complete();
    await pending;
    expect(attempts, 2);
    expect(shown, ['new']);
  });
}
