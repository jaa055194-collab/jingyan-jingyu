// 插件界面 Before 证据：在基线 1e04097（main 树）上渲染现有设置页。
//
// 这个文件刻意只依赖基线已存在的 SettingsScreen / TestShellModel / app_theme，
// 因此它同时能在基线工作树与本分支编译。用法：
//   flutter test --no-pub evidence/plugin_ui_before_capture_test.dart \
//     --dart-define=CAPTURE_OUT=<abs dir> \
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';

import '../test/ui_test.dart' show TestShellModel;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture baseline settings page', (tester) async {
    const output = String.fromEnvironment('CAPTURE_OUT');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (output.isEmpty) {
      // Plain `flutter test` runs report a skip rather than failing.
      return;
    }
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

    final boundary = GlobalKey();
    for (final entry in const <String, Size>{
      '412x915': Size(412, 915),
      '1280x800': Size(1280, 800),
    }.entries) {
      for (final brightness in const [Brightness.light, Brightness.dark]) {
        tester.view.physicalSize = entry.value;
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildAppTheme(brightness),
            home: RepaintBoundary(
              key: boundary,
              child: Scaffold(
                body: SettingsScreen(model: TestShellModel(), onBack: () {}),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final paint =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final bytes = (await tester.runAsync(() async {
          final image = await paint.toImage();
          try {
            return await image.toByteData(format: ui.ImageByteFormat.png);
          } finally {
            image.dispose();
          }
        }))!;
        final theme = brightness == Brightness.light ? 'light' : 'dark';
        final name = 'before-settings-${entry.key}-$theme.png';
        File('$output/$name').writeAsBytesSync(
          bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
        );
        // ignore: avoid_print
        print('CAPTURE_PNG $name');
      }
    }
  });
}
