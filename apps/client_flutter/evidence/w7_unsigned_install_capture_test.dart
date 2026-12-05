// W-7 Before/After evidence: unsigned local package install sheet.
// Renders the real Flutter widget at a fixed viewport/theme; the enclosing PR
// identifies which revision is the "before" capture (main without the W-7
// acknowledgement checkbox) and "after" (this branch with it).
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_inspected_install_sheet.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../test/plugin_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture unsigned install sheet', (tester) async {
    const output = String.fromEnvironment('CAPTURE_OUT');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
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

    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    final built = buildTestPluginPackage();
    final prepared = await rig.controller.production.inspectLocal(built.bytes);

    final boundary = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(Brightness.light),
        home: RepaintBoundary(
          key: boundary,
          child: Scaffold(
            body: SafeArea(
              child: InspectedPluginInstallSheet(
                controller: rig.controller,
                prepared: prepared,
              ),
            ),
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
    final file = File(
      '$output/plugin-unsigned-install-412x915-light.png',
    );
    file.writeAsBytesSync(
      bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
    );
    // ignore: avoid_print
    print('CAPTURE_PNG ${file.uri.pathSegments.last}');
  });
}
