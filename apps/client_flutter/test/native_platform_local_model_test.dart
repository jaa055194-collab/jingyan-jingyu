import 'dart:io';

import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(NativePlatform.channel, null);
  });

  test('reads a native no-backup model directory and its free bytes', () async {
    // Break caught: silently substituting a backup-eligible or relative path.
    final root = Directory.systemTemp.absolute.path;
    messenger.setMockMethodCallHandler(NativePlatform.channel, (call) async {
      return switch (call.method) {
        'getLocalModelDirectory' => root,
        'getLocalModelFreeSpace' => 123456789,
        _ => throw PlatformException(code: 'unknown'),
      };
    });
    final platform = NativePlatform();

    final directory = await platform.localModelDirectory();
    expect(directory.path, root);
    expect(await platform.localModelFreeSpace(directory), 123456789);
  });

  test('rejects malformed native storage metadata', () async {
    // Break caught: trusting negative free bytes or a relative native path.
    messenger.setMockMethodCallHandler(NativePlatform.channel, (call) async {
      return switch (call.method) {
        'getLocalModelDirectory' => 'relative/models',
        'getLocalModelFreeSpace' => -1,
        _ => throw PlatformException(code: 'unknown'),
      };
    });
    final platform = NativePlatform();

    await expectLater(platform.localModelDirectory(), throwsFormatException);
    await expectLater(
      platform.localModelFreeSpace(Directory.systemTemp),
      throwsFormatException,
    );
  });
}
