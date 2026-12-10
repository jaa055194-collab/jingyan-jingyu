import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_config_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_test_support.dart';

Future<void> _loadFont() async {
  final candidates = [
    '${Platform.environment['WINDIR']}/Fonts/msyh.ttc',
    '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc',
  ];
  final bytes = candidates
      .map(File.new)
      .where((file) => file.existsSync())
      .map((file) => file.readAsBytesSync())
      .firstOrNull;
  if (bytes == null) return;
  final iconFont = File(
    '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (iconFont.existsSync()) {
    await (FontLoader('MaterialIcons')
          ..addFont(Future.value(ByteData.sublistView(iconFont.readAsBytesSync()))))
        .load();
  }
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

void main() {
  const capture = bool.fromEnvironment('WORK_MODES_CONFIG_CAPTURE');
  const golden = String.fromEnvironment(
    'WORK_MODES_CONFIG_GOLDEN',
    defaultValue: 'before-config-390x844-light.png',
  );
  testWidgets('work-modes config 390x844 light', (tester) async {
    await _loadFont();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await rig.install(
      buildPluginPackage(
        manifest: {
          'id': 'jingyu.work_modes',
          'name': '模式与文档',
          'version': '1.0.0',
          'apiVersion': 1,
          'type': 'bundle',
          'platforms': ['android'],
          'plugins': [
            {
              'id': 'jingyu.work_modes.main',
              'runtime': 'webview',
              'entry': 'index.html',
              'configSchema': 'config.schema.json',
            },
          ],
        },
        files: {
          'index.html': utf8.encode('<html></html>'),
          'config.schema.json': utf8.encode(
            jsonEncode({
              'type': 'object',
              'properties': {
                'workPrompt': {
                  'type': 'string',
                  'title': '工作模式技能',
                  'default': '工作技能：先澄清交付物',
                },
                'developmentPrompt': {
                  'type': 'string',
                  'title': '开发模式技能',
                  'default': '开发技能：先读后改',
                },
              },
            }),
          ),
        },
      ),
    );
    const imageKey = Key('work-modes-config-capture');
    await tester.pumpWidget(
      RepaintBoundary(
        key: imageKey,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: PluginConfigScreen(
            controller: rig.controller,
            bundleId: 'jingyu.work_modes',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile('../evidence/work-modes/$golden'),
    );
  }, skip: !capture);
}
