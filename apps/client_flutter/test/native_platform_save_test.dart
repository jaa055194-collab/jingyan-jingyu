import 'dart:convert';

import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('jingyu/platform');
  final bytes = utf8.encode('{"ownerAccountId":"owner"}');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('save sends bytes and returns only display metadata', () async {
    var calls = 0;
    String? seenName;
    List<int>? seenBytes;
    int? seenMax;
    String? seenMime;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'saveBackupFile');
          calls++;
          final args = (call.arguments as Map).cast<String, Object?>();
          seenName = args['suggestedName'] as String?;
          seenBytes = args['bytes'] as List<int>?;
          seenMax = args['maxBytes'] as int?;
          seenMime = args['mime'] as String?;
          return {'name': 'jingyu-backup.json', 'bytes': bytes.length};
        });

    final saved = await NativePlatform().saveBackupFile(
      suggestedName: 'jingyu-backup.json',
      bytes: bytes,
    );

    expect(saved?.name, 'jingyu-backup.json');
    expect(saved?.bytes, bytes.length);
    expect(calls, 1);
    expect(seenName, 'jingyu-backup.json');
    expect(seenBytes, bytes);
    expect(seenMax, NativePlatform.maxBackupFileBytes);
    // Backup callers keep their historical JSON destination type.
    expect(seenMime, 'application/json');
  });

  test('image save sends the png mime and returns display metadata', () async {
    var calls = 0;
    String? seenMime;
    List<int>? seenBytes;
    final png = Uint8List.fromList(const [
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
      0x01,
      0x02,
      0x03,
    ]);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'saveBackupFile');
          calls++;
          final args = (call.arguments as Map).cast<String, Object?>();
          expect(args['suggestedName'], '鲸言鲸语-分享图.png');
          expect(args['maxBytes'], NativePlatform.maxBackupFileBytes);
          seenBytes = args['bytes'] as List<int>?;
          seenMime = args['mime'] as String?;
          return {'name': '鲸言鲸语-分享图.png', 'bytes': png.length};
        });

    final saved = await NativePlatform().saveImageFile(
      suggestedName: '鲸言鲸语-分享图.png',
      bytes: png,
    );

    expect(saved?.name, '鲸言鲸语-分享图.png');
    expect(saved?.bytes, png.length);
    expect(calls, 1);
    expect(seenBytes, png);
    expect(seenMime, 'image/png');
  });

  test('save cancellation returns null and does not retry', () async {
    var calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls++;
          return null;
        });

    expect(
      await NativePlatform().saveBackupFile(
        suggestedName: 'jingyu-backup.json',
        bytes: bytes,
      ),
      isNull,
    );
    expect(calls, 1);
  });

  test('malformed or lying platform result is a safe format failure', () async {
    final platform = NativePlatform();
    for (final result in <Object?>[
      {'path': r'C:\private\export.json', 'name': '..\\evil', 'bytes': 1},
      {'name': 'export.json', 'bytes': bytes.length + 1},
      {'name': 'good.json'},
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => result);
      await expectLater(
        platform.saveBackupFile(
          suggestedName: 'jingyu-backup.json',
          bytes: bytes,
        ),
        throwsFormatException,
      );
    }
  });

  test('oversize, empty and path-like inputs fail before invoking', () async {
    var calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls++;
          return {'name': 'jingyu-backup.json', 'bytes': bytes.length};
        });
    final platform = NativePlatform();

    await expectLater(
      platform.saveBackupFile(
        suggestedName: 'jingyu-backup.json',
        bytes: List<int>.filled(NativePlatform.maxBackupFileBytes + 1, 1),
      ),
      throwsArgumentError,
    );
    await expectLater(
      platform.saveBackupFile(
        suggestedName: 'jingyu-backup.json',
        bytes: const [],
      ),
      throwsArgumentError,
    );
    await expectLater(
      platform.saveBackupFile(
        suggestedName: r'..\private\export.json',
        bytes: bytes,
      ),
      throwsArgumentError,
    );
    expect(calls, 0);
  });

  test(
    'image save validates size and name before invoking the platform',
    () async {
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls++;
            return {'name': 'x.png', 'bytes': 1};
          });
      final platform = NativePlatform();
      final png = Uint8List.fromList(const [0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);

      await expectLater(
        platform.saveImageFile(suggestedName: '鲸言鲸语-分享图.png', bytes: const []),
        throwsArgumentError,
      );
      await expectLater(
        platform.saveImageFile(
          suggestedName: '鲸言鲸语-分享图.png',
          bytes: List<int>.filled(NativePlatform.maxBackupFileBytes + 1, 1),
        ),
        throwsArgumentError,
      );
      await expectLater(
        platform.saveImageFile(suggestedName: r'..\private\x.png', bytes: png),
        throwsArgumentError,
      );
      expect(calls, 0);
    },
  );

  test('an invalid image save result is a safe format failure', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => {'name': 'x.png', 'bytes': 999},
        );
    await expectLater(
      NativePlatform().saveImageFile(
        suggestedName: '鲸言鲸语-分享图.png',
        bytes: Uint8List.fromList(const [0x89, 0x50, 0x4E, 0x47, 1, 2, 3]),
      ),
      throwsFormatException,
    );
  });

  test('R3/E1 zip save uses the zip mime and the account package budget', () async {
    final zip = Uint8List.fromList(const [0x50, 0x4B, 0x03, 0x04]);
    String? seenName;
    String? seenMime;
    int? seenMax;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'saveBackupFile');
          final args = (call.arguments as Map).cast<String, Object?>();
          seenName = args['suggestedName'] as String?;
          seenMime = args['mime'] as String?;
          seenMax = args['maxBytes'] as int?;
          return {
            'name': args['suggestedName'],
            'bytes': zip.length,
          };
        });

    final saved = await NativePlatform().saveBackupFile(
      suggestedName: 'jingyu-account-package-2026-12-24.zip',
      bytes: zip,
      mime: 'application/zip',
    );

    expect(saved?.name, 'jingyu-account-package-2026-12-24.zip');
    expect(saved?.bytes, zip.length);
    expect(seenName, 'jingyu-account-package-2026-12-24.zip');
    expect(seenMime, 'application/zip');
    expect(seenMax, NativePlatform.maxAccountPackageBytes);
    expect(NativePlatform.maxAccountPackageBytes, 768 * 1024 * 1024);
    // The legacy JSON destination keeps its own, much smaller bound.
    expect(NativePlatform.maxBackupFileBytes, 4 * 1024 * 1024);
  });
}
