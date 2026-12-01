// B2 After-only supplementary capture of the new generated form.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_config_screen.dart';

import '../test/plugin_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('capture generated plugin config form', (tester) async {
    const output = String.fromEnvironment('CAPTURE_OUT');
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
    final rig = PluginTestRig(memory: true);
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
              'permissions': const ['config'],
              'configSchema': 'config.schema.json',
            },
          ],
        },
        files: <String, List<int>>{
          'index.html': utf8.encode('<html></html>'),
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
    final boundary = GlobalKey();
    addTearDown(() => tester.view.resetPhysicalSize());
    addTearDown(() => tester.view.resetDevicePixelRatio());
    tester.view.devicePixelRatio = 1;
    for (final (size, brightness) in const [
      (Size(412, 915), Brightness.light),
      (Size(1280, 800), Brightness.dark),
    ]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(brightness),
          home: RepaintBoundary(
            key: boundary,
            child: PluginConfigScreen(
              controller: rig.controller,
              bundleId: 'jingyu.demo.config',
            ),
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
      final name =
          'after-config-form-${size.width.toInt()}x${size.height.toInt()}-${brightness.name}.png';
      final file = File('$output/$name')..createSync(recursive: true);
      file.writeAsBytesSync(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
      // ignore: avoid_print
      print('CAPTURE_PNG ${file.path}');
    }
  });
}
