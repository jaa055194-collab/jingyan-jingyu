// Captures the read-only backup quota/lifecycle screen in its honest unbound
// state with the real app theme. Runs only when CAPTURE_PATH is set.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/lifecycle/backup_quota_screen.dart';

void main() {
  testWidgets('capture the backup quota unbound state', (tester) async {
    const output = String.fromEnvironment('CAPTURE_PATH');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(output, isNotEmpty);
    for (final family in ['Ahem', 'Roboto', 'FlutterTest']) {
      final bytes = File(font).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    final iconBytes = File(icons).readAsBytesSync();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();

    tester.view.physicalSize = const Size(1280, 960);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(Brightness.light),
          home: const BackupQuotaScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('配额与生命周期状态'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));

    final painter =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final png = await tester.runAsync(() async {
      final pixels = await painter.toImage();
      try {
        return await pixels.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        pixels.dispose();
      }
    });
    File(output).writeAsBytesSync(
      png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
