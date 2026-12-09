import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:client_flutter/features/world/live2d_import_panel.dart';
import 'package:client_flutter/features/world/live2d_local_import.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter_test/flutter_test.dart';

// Regression for the format diagnosis a user sees when a selected ZIP is not a
// Live2D package. Every fixture is synthesized here from a few stub bytes; no
// real model package or private file is used or copied.

Uint8List _zip(Map<String, List<int>> files) {
  final archive = Archive();
  files.forEach((name, bytes) {
    archive.addFile(ArchiveFile(name, bytes.length, Uint8List.fromList(bytes)));
  });
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}

// A minimal MMD-style bundle: PMX model, mixed textures, readme; no manifest.
Uint8List _mmdZip() => _zip({
  'mmd/model.pmx': [0x50, 0x4D, 0x58, 0x20, 0, 0, 0, 0],
  'mmd/tex.png': [0x89, 0x50, 0x4E, 0x47],
  'mmd/tex.bmp': [0x42, 0x4D],
  'mmd/tex.tga': [0, 0, 2],
  'readme.txt': [0x68, 0x69],
});

// A Live2D package that lost its manifest: MOC3 stub and a texture remain.
Uint8List _brokenLive2DZip() => _zip({
  'model/avatar.moc3': [
    0x4D, 0x4F, 0x43, 0x33, 5, 0, 0, 0, // MOC3, version 5
    ...List<int>.filled(32, 0),
  ],
  'model/tex0.png': [0x89, 0x50, 0x4E, 0x47],
});

void main() {
  late Directory parent;

  setUp(() async {
    parent = await Directory.systemTemp.createTemp('jingyu live2d format #%-');
    addTearDown(() => parent.delete(recursive: true));
  });

  Future<String> writeZip(String name, Uint8List bytes) async {
    final file = File.fromUri(parent.uri.resolve(name));
    await file.writeAsBytes(bytes);
    return file.path;
  }

  test(
    'an MMD package is named as MMD, not as a generic format error',
    () async {
      final path = await writeZip('mmd.zip', _mmdZip());
      await expectLater(
        openLocalLive2DZip(
          platform: _Picker(parent.path, {'path': path, 'temporary': false}),
        ),
        throwsA(
          isA<Live2DImportFailure>().having(
            (error) => error.message,
            'message',
            allOf(contains('MMD'), contains('Live2D'), isNot(contains(path))),
          ),
        ),
      );
      // Nothing was staged and the selected source stays untouched.
      expect(await parent.list().toList(), hasLength(1));
    },
  );

  test(
    'a manifest-less package with .moc3 is named incomplete, not MMD',
    () async {
      final path = await writeZip('broken.zip', _brokenLive2DZip());
      await expectLater(
        openLocalLive2DZip(
          platform: _Picker(parent.path, {'path': path, 'temporary': false}),
        ),
        throwsA(
          isA<Live2DImportFailure>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('.moc3'),
              contains('损坏'),
              isNot(contains('MMD')),
              isNot(contains(path)),
            ),
          ),
        ),
      );
      expect(await parent.list().toList(), hasLength(1));
    },
  );

  test('other format failures keep the generic message', () async {
    final path = await writeZip('garbage.zip', Uint8List.fromList([1, 2, 3]));
    await expectLater(
      openLocalLive2DZip(
        platform: _Picker(parent.path, {'path': path, 'temporary': false}),
      ),
      throwsA(
        isA<Live2DImportFailure>().having(
          (error) => error.message,
          'message',
          '模型包格式有误，或超出本机预览限制。',
        ),
      ),
    );
    expect(await parent.list().toList(), hasLength(1));
  });
}

final class _Picker extends NativePlatform {
  _Picker(this.directory, this.selection);

  final String directory;
  final Map<Object?, Object?> selection;

  @override
  Future<T?> invoke<T>(String method, [Map<String, Object?>? arguments]) async {
    return switch (method) {
      'getLive2DPreviewDirectory' => directory as T,
      'pickLive2DZip' => selection as T,
      _ => throw StateError('Unexpected platform operation'),
    };
  }
}
