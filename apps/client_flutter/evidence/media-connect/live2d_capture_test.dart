import 'dart:io';

import 'package:archive/archive.dart';
import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/world/live2d_import_panel.dart';
import 'package:client_flutter/features/world/live2d_local_import.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/live2d_fake_store.dart';

final class _Picker extends NativePlatform {
  _Picker(this.directory, this.selection);

  final String directory;
  final Map<Object?, Object?> selection;

  @override
  Future<T?> invoke<T>(String method, [Map<String, Object?>? arguments]) async {
    return switch (method) {
      'getLive2DPreviewDirectory' => directory as T,
      'pickLive2DZip' => selection as T,
      _ => throw StateError('Unexpected platform operation: $method'),
    };
  }
}

Uint8List _syntheticMmdZip() {
  final archive = Archive()
    ..addFile(
      ArchiveFile(
        'mmd/model.pmx',
        8,
        Uint8List.fromList([0x50, 0x4d, 0x58, 0x20, 0, 0, 0, 0]),
      ),
    )
    ..addFile(
      ArchiveFile(
        'mmd/texture.png',
        4,
        Uint8List.fromList([0x89, 0x50, 0x4e, 0x47]),
      ),
    )
    ..addFile(
      ArchiveFile('readme.txt', 9, Uint8List.fromList('synthetic'.codeUnits)),
    );
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}

Future<void> _loadFonts() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (font.existsSync()) {
    final bytes = font.readAsBytesSync();
    for (final family in ['Ahem', 'Roboto']) {
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
  }
  final icons = File(
    '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (icons.existsSync()) {
    await (FontLoader(
          'MaterialIcons',
        )..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync()))))
        .load();
  }
}

void main() {
  const capture = bool.fromEnvironment('LIVE2D_FORMAT_CAPTURE');
  const phase = String.fromEnvironment(
    'LIVE2D_FORMAT_PHASE',
    defaultValue: 'before',
  );
  late Directory parent;
  late File source;
  Live2DImportFailure? importFailure;
  setUpAll(() async {
    parent = await Directory.systemTemp.createTemp('jingyu-live2d-capture-');
    source = File.fromUri(parent.uri.resolve('synthetic-mmd.zip'));
    await source.writeAsBytes(_syntheticMmdZip());
    final picker = _Picker(parent.path, {
      'path': source.path,
      'name': 'synthetic-mmd.zip',
      'temporary': false,
    });
    try {
      final session = await openLocalLive2DZip(platform: picker);
      if (session != null) await session.close();
    } on Live2DImportFailure catch (error) {
      importFailure = error;
    }
    expect(importFailure, isNotNull);
    expect(await source.exists(), isTrue);
  });
  tearDownAll(() => parent.delete(recursive: true));

  testWidgets('Live2D MMD import diagnosis $phase 412x915 light', (
    tester,
  ) async {
    await _loadFonts();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = FakeLive2DFileStore();
    const imageKey = Key('live2d-format-capture');
    await tester.pumpWidget(
      RepaintBoundary(
        key: imageKey,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: Scaffold(
            appBar: AppBar(title: const Text('世界与形象')),
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Live2DImportPanel(
                open: () async => throw importFailure!,
                openStore: () async => store,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('live2d-select-zip')));
    await tester.pumpAndSettle();
    if (phase == 'before') {
      expect(find.text('模型包格式有误，或超出本机预览限制。'), findsOneWidget);
    } else {
      expect(find.textContaining('MMD（MikuMikuDance）'), findsOneWidget);
      expect(find.textContaining('本应用不支持 MMD'), findsOneWidget);
    }
    expect(store.importedFiles, isEmpty);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile('$phase-live2d-mmd-import-412x915-light.png'),
    );
  }, skip: !capture || (phase != 'before' && phase != 'after'));
}
