import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/settings/developer_settings_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../../test/ui_test.dart' show TestShellModel;

/// R3/W6 Before capture: the real SettingsScreen at 390x844 light theme on the
/// baseline revision (no 3D quality entry). It uses only APIs that exist on the
/// baseline, so it runs unchanged on a pristine baseline worktree.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

Future<void> _loadFonts() async {
  final cjkBytes = await File(_cjk).readAsBytes();
  final iconBytes = await File(_icons).readAsBytes();
  for (final family in ['Ahem', 'Roboto', 'CaptureCJK']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

ThemeData _theme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'CaptureCJK'),
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  await _settle(tester);
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      expect((image.width, image.height), (390.0, 844.0));
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      return data;
    } finally {
      image.dispose();
    }
  });
  final file = File('$_directory/$_mode/$name');
  await tester.runAsync(() async {
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(
      png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
  });
  debugPrint('capture $_mode/$name bytes=${png!.lengthInBytes}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty ||
      _directory.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync()) {
    test(
      'W6 evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }

  setUpAll(_loadFonts);

  testWidgets('captures the baseline Settings viewport at the same scroll', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: Scaffold(
            body: SettingsScreen(model: TestShellModel(), onBack: () {}),
          ),
        ),
      ),
    );
    await _settle(tester);
    // Same fixed drag offset as the After capture so the viewport matches.
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -640));
    await _settle(tester);
    await _capture(tester, boundary, 'settings-3d-quality.png');

    // Developer settings at the top of the page (baseline has no 3D perf entry).
    final devBoundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: devBoundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: Scaffold(
            body: DeveloperSettingsScreen(model: TestShellModel()),
          ),
        ),
      ),
    );
    await _settle(tester);
    await _capture(tester, devBoundary, 'developer-3d-perf.png');
    expect(tester.takeException(), isNull);
  });
}
