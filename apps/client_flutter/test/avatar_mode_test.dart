import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:client_flutter/features/world/avatar_mode.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('avatar-mode-test-');
  });

  tearDown(() async {
    try {
      await temp.delete(recursive: true);
    } on FileSystemException {
      // Best effort on Windows.
    }
  });

  AvatarModeController controller() =>
      AvatarModeController(storeDirectory: () async => temp.path);

  test('defaults to VRM and has nothing stored', () async {
    final c = controller();
    expect(c.mode, AvatarMode.vrm);
    await c.load();
    expect(c.mode, AvatarMode.vrm);
    expect(c.loaded, isTrue);
  });

  test('setMode persists and load reads it back', () async {
    final c = controller();
    await c.setMode(AvatarMode.live2d);
    expect(c.mode, AvatarMode.live2d);
    expect(
      File('${temp.path}${Platform.pathSeparator}avatar_mode.json').existsSync(),
      isTrue,
    );
    final reopened = controller();
    await reopened.load();
    expect(reopened.mode, AvatarMode.live2d);
  });

  test('an unreadable preference keeps the default', () async {
    await File('${temp.path}${Platform.pathSeparator}avatar_mode.json')
        .writeAsString('not json');
    final c = controller();
    await c.load();
    expect(c.mode, AvatarMode.vrm);
  });

  test('an unknown mode value keeps the default', () async {
    await File('${temp.path}${Platform.pathSeparator}avatar_mode.json')
        .writeAsString('{"schemaVersion":1,"mode":"other"}');
    final c = controller();
    await c.load();
    expect(c.mode, AvatarMode.vrm);
  });

  test('setMode notifies listeners and does not rewrite the same value', () async {
    final c = controller();
    var notified = 0;
    c.addListener(() => notified++);
    await c.setMode(AvatarMode.vrm);
    expect(notified, 0);
    await c.setMode(AvatarMode.live2d);
    expect(notified, 1);
  });

  test('without a store directory the controller stays in memory', () async {
    final c = AvatarModeController();
    await c.load();
    await c.setMode(AvatarMode.live2d);
    expect(c.mode, AvatarMode.live2d);
  });
}
