// W-10 Before/After evidence for user-imported Live2D model consent.
// After capture renders the real `Live2DModelUsageDialog` widget at the same
// 412x915 light viewport/theme as the before capture of the import panel on
// main (where "保留此模型" persisted immediately without confirmation).
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/world/live2d_import_panel.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../test/live2d_fake_store.dart';
import '../test/live2d_native_fake.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture Live2D import usage confirmation', (tester) async {
    const output = String.fromEnvironment('CAPTURE_OUT');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    const dialogStage = bool.fromEnvironment('CAPTURE_DIALOG');
    if (output.isEmpty) return;
    expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
    expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
    for (final (family, font) in [
      ('Ahem', cjk),
      ('Roboto', cjk),
      ('MaterialIcons', icons),
    ]) {
      final data = File(font).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(data)))).load();
    }
    addTearDown(() => tester.view.resetPhysicalSize());
    addTearDown(() => tester.view.resetDevicePixelRatio());
    addTearDown(
      () => tester.platformDispatcher.clearTextScaleFactorTestValue(),
    );
    tester.platformDispatcher.textScaleFactorTestValue = 1;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);

    final boundary = GlobalKey();
    Widget wrap(Widget child) => RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(Brightness.light),
        builder: (context, content) => DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: 'Roboto'),
          child: content ?? const SizedBox.shrink(),
        ),
        home: Scaffold(body: SafeArea(child: child)),
      ),
    );

    if (dialogStage) {
      await tester.pumpWidget(
        wrap(const Center(child: Live2DModelUsageDialog())),
      );
    } else {
      final platformViews = FakeLive2DPlatformViews();
      addTearDown(platformViews.dispose);
      final store = FakeLive2DFileStore();
      const directory =
          '/data/user/0/jingyu/cache/live2d-preview/live2d-preview-1';
      await tester.pumpWidget(
        wrap(
          ListView(
            children: [
              Live2DImportPanel(
                open: () async => Live2DImportSession(
                  () async {},
                  previewDirectory: directory,
                  displayName: '示例模型',
                  readFiles: () async => const {'model.model3.json': <int>[1]},
                ),
                openStore: () async => store,
              ),
            ],
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('live2d-select-zip')));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await platformViews.last.boot();
      await platformViews.last.ready();
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final paint =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final bytes = (await tester.runAsync(() async {
      final image = await paint.toImage();
      try {
        return await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
    }))!;
    final file = File(
      '$output/live2d-import-${dialogStage ? 'after' : 'before'}-412x915-light.png',
    );
    file.writeAsBytesSync(
      bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
    );
    // ignore: avoid_print
    print('CAPTURE_PNG ${file.uri.pathSegments.last}');
  });
}