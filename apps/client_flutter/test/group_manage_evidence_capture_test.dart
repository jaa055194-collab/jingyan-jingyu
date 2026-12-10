import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/group_tools/group_settings_screen.dart';
import 'package:client_flutter/net/group_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Headless Before/After for the group-management entry. Opt-in via the same
/// --dart-define switches as the existing capture harness; ordinary `flutter test`
/// runs skip it and play no audio or device IO.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');
const _boundary = Key('group-manage-capture-boundary');

Future<void> _fonts() async {
  final cjk = File(_cjk).readAsBytesSync();
  final icons = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto', 'CaptureCJK']) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(cjk))))
        .load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(icons))))
      .load();
}

ThemeData _theme() {
  final theme = buildAppTheme(Brightness.light);
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: 'CaptureCJK'),
  );
}

Future<void> _capture(WidgetTester tester, String name) async {
  // Fixed pumps avoid pumpAndSettle hanging on the sheet's entrance ticker in
  // headless capture under load; the widget tests still assert settled behavior.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundary),
  );
  final image = await boundary.toImage(pixelRatio: 1);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  final dir = Directory(_directory);
  if (!dir.existsSync()) dir.createSync(recursive: true);
  File('${dir.path}/$_mode-$name.png').writeAsBytesSync(
    data!.buffer.asUint8List(),
  );
}

Future<void> _pump(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  await tester.pumpWidget(
    MaterialApp(
      theme: _theme(),
      home: Scaffold(body: RepaintBoundary(key: _boundary, child: child)),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty || _directory.isEmpty || _cjk.isEmpty || _icons.isEmpty) {
    test('group-manage evidence capture (opt-in)', () {}, skip: true);
    return;
  }

  setUpAll(_fonts);

  testWidgets('group settings Before/After', (tester) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    if (_mode == 'before') {
      await _pump(
        tester,
        const GroupSettingsScreen(
          conversationId: 'conv-1',
          currentAccountId: 'alice',
        ),
      );
      await _capture(tester, 'settings-unbound');
      return;
    }

    await _pump(
      tester,
      GroupSettingsScreen(
        conversationId: 'conv-1',
        currentAccountId: 'alice',
        listMembers: (_) async => const [
          GroupMember(accountId: 'alice', isOwner: true, joinedAt: 10),
          GroupMember(accountId: 'bob', isOwner: false, joinedAt: 20),
        ],
        readAnnouncement: (_) async => '本周五 19:00 例行站会',
        saveAnnouncement: (_, _) async {},
        transferOwner: (_, _) async {},
        removeMember: (_, _) async {},
        leaveGroup: (_) async {},
        sessionCurrent: () => true,
      ),
    );
    await _capture(tester, 'settings-owner');
    // The hub entrance itself is covered by group_settings_screen_test; capturing
    // the animated sheet can stall headless rasterization under load.
  });
}
