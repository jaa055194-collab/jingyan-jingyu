// Before/After evidence for the v3 plugin and motion finish pass.
//
// Renders the real PluginConfigScreen and PluginRemoteMarketPane with the
// production theme and in-memory plugin state. The same file runs against
// main (Before) and the finishing branch (After). CAPTURE_OUT is required;
// without it every run is skipped.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_config_screen.dart';
import 'package:client_flutter/features/plugins/plugin_remote_market_pane.dart';
import 'package:client_flutter/ui/jy_interaction.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/plugin_test_support.dart';

const _captureKey = Key('ui-v3-motion-finish-capture');

class _BlockingManagerStore extends InMemoryPluginManagerStore {
  Completer<void>? _pending;

  void holdNextSave() => _pending = Completer<void>();

  void releaseSave() {
    _pending?.complete();
    _pending = null;
  }

  @override
  Future<void> save(PluginManagerState state) async {
    final pending = _pending;
    if (pending != null) await pending.future;
    await super.save(state);
  }
}

BuiltPluginPackage _configPackage() => buildPluginPackage(
  manifest: <String, Object?>{
    'id': 'jingyu.demo.motion',
    'name': '动效演示',
    'version': '1.0.0',
    'apiVersion': 1,
    'type': 'bundle',
    'platforms': const ['android', 'windows'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.motion.main',
        'runtime': 'webview',
        'entry': 'index.html',
        'permissions': const <String>['config'],
        'configSchema': 'config.schema.json',
      },
    ],
  },
  files: <String, List<int>>{
    'index.html': utf8.encode('<html></html>'),
    'config.schema.json': utf8.encode(
      jsonEncode(<String, Object?>{
        'type': 'object',
        'properties': <String, Object?>{
          'enabled': <String, Object?>{
            'type': 'boolean',
            'title': '启用演示',
            'default': true,
          },
        },
      }),
    ),
  },
);

Future<void> _fonts() async {
  final cjk = File('C:/Windows/Fonts/msyh.ttc').readAsBytesSync();
  for (final family in const ['Roboto', 'Ahem', 'FlutterTest']) {
    await (FontLoader(
      family,
    )..addFont(Future<ByteData>.value(ByteData.sublistView(cjk)))).load();
  }
  final icons = File(
    '${Platform.environment['LOCALAPPDATA']}/Programs/Flutter/flutter/'
    'bin/cache/artifacts/material_fonts/materialicons-regular.otf',
  ).readAsBytesSync();
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future<ByteData>.value(ByteData.sublistView(icons)))).load();
}

Future<void> _write(
  WidgetTester tester,
  String output,
  String name,
  Size size,
  Brightness brightness,
  Widget child, {
  Future<void> Function()? beforeShot,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  await tester.pumpWidget(
    RepaintBoundary(
      key: _captureKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(brightness),
        home: child,
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (beforeShot != null) await beforeShot();
  expect(tester.takeException(), isNull);
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_captureKey),
  );
  final bytes = await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  final theme = brightness == Brightness.light ? 'light' : 'dark';
  final file = File(
    '$output${Platform.pathSeparator}$name-${size.width.toInt()}x'
    '${size.height.toInt()}-$theme.png',
  )..parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes!.buffer.asUint8List());
  debugPrint('CAPTURE_PNG ${file.path}');
}

Future<void> _configSaving(
  WidgetTester tester,
  String output,
  Size size,
  Brightness brightness,
) async {
  final store = _BlockingManagerStore();
  final rig = PluginTestRig(memory: true, managerStore: store);
  await rig.initialize();
  await rig.install(_configPackage());
  store.holdNextSave();
  try {
    await _write(
      tester,
      output,
      'config-saving-reduced',
      size,
      brightness,
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: PluginConfigScreen(
          controller: rig.controller,
          bundleId: 'jingyu.demo.motion',
        ),
      ),
      beforeShot: () async {
        await tester.ensureVisible(
          find.byKey(const Key('plugin-config-enabled')),
        );
        await tester.tap(find.byKey(const Key('plugin-config-enabled')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('plugin-config-save')));
        await tester.pump();
        expect(find.text('正在保存'), findsOneWidget);
      },
    );
  } finally {
    store.releaseSave();
    await tester.pumpAndSettle();
    rig.dispose();
  }
}

Future<void> _remoteExpanding(
  WidgetTester tester,
  String output,
  Size size,
  Brightness brightness,
) async {
  final rig = PluginTestRig(memory: true);
  await rig.initialize();
  try {
    await _write(
      tester,
      output,
      'remote-expanding',
      size,
      brightness,
      Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: PluginRemoteMarketPane(controller: rig.controller),
        ),
      ),
      beforeShot: () async {
        await tester.tap(find.byTooltip('展开远程索引'));
        await tester.pump();
        final expand = find.byType(JyExpand);
        if (expand.evaluate().isNotEmpty) {
          expect(tester.widget<JyExpand>(expand).expanded, isTrue);
          await tester.pump(const Duration(milliseconds: 120));
          final opacity = tester.widget<Opacity>(
            find.descendant(of: expand, matching: find.byType(Opacity)),
          );
          expect(opacity.opacity, greaterThan(0.5));
        } else {
          await tester.pump(const Duration(milliseconds: 120));
        }
      },
    );
  } finally {
    await tester.pumpAndSettle();
    rig.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final output = (Platform.environment['CAPTURE_OUT'] ?? '').trim();
  if (output.isEmpty) {
    test('capture is off (set CAPTURE_OUT)', () {}, skip: true);
    return;
  }
  testWidgets('capture motion finish states', (tester) async {
    await _fonts();
    addTearDown(tester.view.reset);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final brightness in Brightness.values) {
      await _configSaving(tester, output, const Size(390, 844), brightness);
      await _remoteExpanding(tester, output, const Size(390, 844), brightness);
    }
  });
}
