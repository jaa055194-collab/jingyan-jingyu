// 插件界面 After 证据：真实 Flutter widget 渲染（非 mockup）。
//
// 用法：
//   flutter test --no-pub evidence/plugin_ui_capture_test.dart \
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
import 'package:client_flutter/features/plugins/plugin_center_screen.dart';
import 'package:client_flutter/features/plugins/plugin_install_sheet.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';

import '../test/plugin_test_support.dart';
import '../test/ui_test.dart' show TestShellModel;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture plugin UI after screens', (tester) async {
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

    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await rig.install(
      buildTestPluginPackage(
        bundleId: 'jingyu.demo.notes',
        name: '便签面板',
        version: '1.2.0',
        permissions: const ['storage', 'ui.slot'],
        slots: const ['settings.section', 'chat.sidebar'],
      ),
    );
    final weather = buildTestPluginPackage(
      bundleId: 'jingyu.demo.weather',
      name: '天气贴纸',
      version: '0.9.0',
      permissions: const ['chat.read'],
    );
    await rig.install(weather);
    await rig.controller.setEnabled('jingyu.demo.weather', false);
    await rig.controller.addToMarket(
      buildTestPluginPackage(
        bundleId: 'jingyu.demo.notes',
        name: '便签面板',
        version: '1.3.0',
        permissions: const ['storage', 'ui.slot', 'chat.send'],
      ).bytes,
      description: '便签面板下一版本，新增发送消息权限。',
      publisher: '本机开发',
    );
    await rig.controller.addToMarket(
      buildTestPluginPackage(
        bundleId: 'jingyu.demo.music',
        name: '音乐盒',
        version: '2.0.0',
        permissions: const ['storage', 'notify'],
      ).bytes,
      description: '本地音乐收藏与通知。',
      publisher: '本机开发',
    );

    final boundary = GlobalKey();

    Future<void> capture(
      String name,
      Size size,
      Brightness brightness,
      Widget child,
    ) async {
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(brightness),
          home: RepaintBoundary(
            key: boundary,
            child: Scaffold(body: SafeArea(child: child)),
          ),
        ),
      );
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
      final theme = brightness == Brightness.light ? 'light' : 'dark';
      final file = File('$output/$name-$theme.png');
      file.writeAsBytesSync(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
      // ignore: avoid_print
      print('CAPTURE_PNG ${file.uri.pathSegments.last}');
    }

    for (final entry in const <String, Size>{
      '412x915': Size(412, 915),
      '1280x800': Size(1280, 800),
    }.entries) {
      for (final brightness in const [Brightness.light, Brightness.dark]) {
        await capture(
          'after-settings-${entry.key}',
          entry.value,
          brightness,
          SettingsScreen(
            model: TestShellModel(),
            onBack: () {},
            plugins: rig.controller,
          ),
        );
      }
    }

    final previewPackage = buildTestPluginPackage(
      bundleId: 'jingyu.demo.notes',
      name: '便签面板',
      version: '1.4.0',
      permissions: const ['storage', 'ui.slot', 'chat.send', 'notify'],
    );
    for (final entry in const <String, Size>{
      '412x915': Size(412, 915),
      '1280x800': Size(1280, 800),
    }.entries) {
      await capture(
        'after-plugin-center-installed-${entry.key}',
        entry.value,
        Brightness.light,
        PluginCenterScreen(
          key: ValueKey('center-installed-${entry.key}'),
          controller: rig.controller,
        ),
      );
      await capture(
        'after-plugin-market-${entry.key}',
        entry.value,
        Brightness.light,
        PluginCenterScreen(
          key: ValueKey('center-market-${entry.key}'),
          controller: rig.controller,
          initialTab: PluginCenterTab.market,
        ),
      );
      await capture(
        'after-plugin-install-preview-${entry.key}',
        entry.value,
        Brightness.light,
        PluginInstallSheet(
          controller: rig.controller,
          package: pickedPackage(previewPackage),
          preview: rig.controller.preview(previewPackage.bytes),
        ),
      );
    }
  });
}
