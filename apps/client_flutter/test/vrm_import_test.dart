import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:client_flutter/features/world/vrm_import.dart';
import 'package:client_flutter/features/world/vrm_kept_models.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

/// A minimal GLB 2.0 with a VRM 1.0 extension and no images.
Uint8List validVrm() {
  final json = jsonEncode({
    'asset': {'version': '2.0'},
    'extensions': {
      'VRMC_vrm': {
        'specVersion': '1.0',
        'meta': {'name': 'Test avatar'},
        'humanoid': {
          'humanBones': {
            'hips': {'node': 0},
            'head': {'node': 1},
          },
        },
      },
    },
  });
  final jsonBytes = utf8.encode(json);
  final padding = (4 - jsonBytes.length % 4) % 4;
  final chunk = <int>[...jsonBytes, ...List<int>.filled(padding, 0x20)];
  final out = <int>[0x67, 0x6c, 0x54, 0x46];
  void u32(int value) => out.addAll([
    value & 0xff,
    (value >> 8) & 0xff,
    (value >> 16) & 0xff,
    (value >> 24) & 0xff,
  ]);

  u32(2);
  u32(12 + 8 + chunk.length);
  u32(chunk.length);
  out.addAll([0x4a, 0x53, 0x4f, 0x4e]);
  out.addAll(chunk);
  return Uint8List.fromList(out);
}

class _FakeNative extends NativePlatform {
  _FakeNative(this.response);

  final Object? response;

  @override
  Future<T?> invoke<T>(String method, [Map<String, Object?>? arguments]) async {
    if (method == 'pickVrmFile') return response as T?;
    if (method == 'extractLive2DRar') return response as T?;
    throw PlatformException(code: 'unexpected', message: method);
  }
}

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('vrm-import-test-');
  });

  tearDown(() async {
    try {
      await temp.delete(recursive: true);
    } on FileSystemException {
      // Best effort on Windows.
    }
  });

  test('vrmDisplayName trims the extension and falls back', () {
    expect(vrmDisplayName('  avatar.vrm  '), 'avatar');
    expect(vrmDisplayName('a.b.glb'), 'a.b');
    expect(vrmDisplayName('.vrm'), '.vrm');
    expect(vrmDisplayName('   '), '未命名模型');
    expect(vrmDisplayName(null), '未命名模型');
  });

  test('openLocalVrm validates a picked file and deletes the copy', () async {
    final file = File('${temp.path}${Platform.pathSeparator}picked.vrm')
      ..writeAsBytesSync(validVrm());
    final native = _FakeNative({
      'path': file.path,
      'temporary': true,
      'name': 'avatar.vrm',
    });

    final candidate = await openLocalVrm(platform: native);

    expect(candidate, isNotNull);
    expect(candidate!.modelId, hasLength(64));
    expect(candidate.displayName, 'avatar');
    expect(candidate.validation.spec, VrmSpec.vrm1);
    expect(candidate.summary, contains('VRM 1.0'));
    expect(file.existsSync(), isFalse, reason: 'the native copy is removed');
  });

  test('openLocalVrm rejects a file that is not a VRM', () async {
    final file = File('${temp.path}${Platform.pathSeparator}picked.vrm')
      ..writeAsBytesSync(Uint8List.fromList(List<int>.filled(40, 0x41)));
    final native = _FakeNative({
      'path': file.path,
      'temporary': true,
      'name': 'avatar.vrm',
    });

    await expectLater(
      openLocalVrm(platform: native),
      throwsA(
        isA<VrmImportFailure>().having(
          (failure) => failure.message,
          'message',
          contains('VRM/GLB'),
        ),
      ),
    );
  });

  test('openLocalVrm returns null when the picker is cancelled', () async {
    final native = _FakeNative(null);
    expect(await openLocalVrm(platform: native), isNull);
  });

  test('keepVrmCandidate stores the model and refuses a duplicate', () async {
    final store = await VrmFileStore.open(
      '${temp.path}${Platform.pathSeparator}store',
    );
    final file = File('${temp.path}${Platform.pathSeparator}picked.vrm')
      ..writeAsBytesSync(validVrm());
    final candidate = await openLocalVrm(
      platform: _FakeNative({
        'path': file.path,
        'temporary': true,
        'name': 'avatar.vrm',
      }),
    );

    final entry = await keepVrmCandidate(store, candidate!);
    expect(store.models.single.id, entry.id);
    expect(File(store.modelFile(entry.id)).existsSync(), isTrue);

    // Each import consumes the native copy, so write it again for the next pick.
    file.writeAsBytesSync(validVrm());
    final second = await openLocalVrm(
      platform: _FakeNative({
        'path': file.path,
        'temporary': true,
        'name': 'avatar.vrm',
      }),
    );
    await expectLater(
      keepVrmCandidate(store, second!),
      throwsA(isA<StateError>()),
    );
    // The first import consumed the native copy; write it again for the replace.
    file.writeAsBytesSync(validVrm());
    final third = await openLocalVrm(
      platform: _FakeNative({
        'path': file.path,
        'temporary': true,
        'name': 'avatar.vrm',
      }),
    );
    await keepVrmCandidate(store, third!, replace: true);
    expect(store.models.length, 1);
  });
}
