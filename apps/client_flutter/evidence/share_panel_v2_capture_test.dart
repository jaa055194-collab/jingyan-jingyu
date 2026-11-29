// Captures the staged-share panel on the real shell with a fake model.
// Runs only when CAPTURE_PATH is set; a plain `flutter test` reports one skipped
// test because the expectation fails before pumping.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';

import '../test/ui_test.dart' show TestShellModel;

class _ShareModel extends TestShellModel {
  static final Object _token = Object();

  @override
  bool get authenticated => true;
  @override
  bool get locked => false;
  @override
  bool get busy => false;
  @override
  bool get online => true;
  @override
  String? get connectedAccountId => 'account-a';
  @override
  ShellIncomingShare? get incomingSharedText => const ShellIncomingShare(
    text: '下次读书会讨论《海边的房间》。分享文本只做三行预览，不会自动发送给任何会话。',
  );
  @override
  String? get incomingShareNotice => '附件未导入，以下仅为文本。';
  @override
  Object? get shareInteractionContext => _token;
}

void main() {
  testWidgets('capture the staged-share panel', (tester) async {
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

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: WhaleChatApp(model: _ShareModel()),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('incoming-shared-text-panel')),
      findsOneWidget,
    );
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
