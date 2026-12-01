// Shared B2 Before/After driver; only APIs already present in the baseline are used.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_details_screen.dart';

import '../test/plugin_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('capture identical configurable plugin details baseline and B2', (
    tester,
  ) async {
    const output = String.fromEnvironment('CAPTURE_OUT');
    const prefix = String.fromEnvironment('CAPTURE_PREFIX');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (output.isEmpty) return;
    for (final (family, path) in [
      ('Ahem', cjk),
      ('Roboto', cjk),
      ('MaterialIcons', icons),
    ]) {
      final data = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(data)))).load();
    }
    final rig = PluginTestRig(memory: true, runtimeSupported: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await rig.install(
      buildPluginPackage(
        manifest: <String, Object?>{
          'id': 'jingyu.demo.config',
          'name': '便签面板',
          'version': '1.2.0',
          'apiVersion': 1,
          'type': 'bundle',
          'platforms': const ['android', 'windows'],
          'plugins': <Object?>[
            <String, Object?>{
              'id': 'jingyu.demo.config.main',
              'runtime': 'webview',
              'entry': 'index.html',
              'slots': const ['settings.section', 'page.plugin'],
              'permissions': const ['storage', 'ui.slot', 'config'],
              'configSchema': 'config.schema.json',
            },
          ],
        },
        files: <String, List<int>>{
          'index.html': utf8.encode('<html><body>demo</body></html>'),
          'config.schema.json': utf8.encode(
            jsonEncode(<String, Object?>{
              'type': 'object',
              'required': const ['greeting'],
              'properties': <String, Object?>{
                'greeting': <String, Object?>{
                  'type': 'string',
                  'title': '问候语',
                  'default': '你好',
                  'minLength': 1,
                },
                'limit': <String, Object?>{
                  'type': 'integer',
                  'title': '次数',
                  'default': 1,
                  'minimum': 0,
                  'maximum': 3,
                },
                'mode': <String, Object?>{
                  'type': 'string',
                  'title': '模式',
                  'default': 'quiet',
                  'enum': const ['quiet', 'loud'],
                },
                'enabled': <String, Object?>{
                  'type': 'boolean',
                  'title': '启用问候',
                  'default': true,
                },
              },
            }),
          ),
        },
      ),
    );

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(() => tester.view.resetPhysicalSize());
    addTearDown(() => tester.view.resetDevicePixelRatio());
    final boundary = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(Brightness.light),
        home: RepaintBoundary(
          key: boundary,
          child: PluginDetailsScreen(
            controller: rig.controller,
            bundleId: 'jingyu.demo.config',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.drag(
      find.byKey(const Key('plugin-details-list')),
      const Offset(0, -1500),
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
    final file = File('$output/$prefix-details-actions-412x915-light.png');
    file.createSync(recursive: true);
    file.writeAsBytesSync(
      bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
    );
    // ignore: avoid_print
    print('CAPTURE_PNG ${file.path}');
  });
}
