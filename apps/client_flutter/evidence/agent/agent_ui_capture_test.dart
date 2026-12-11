// Opt-in real Flutter capture, following the proactive capture harness. It
// rasterizes the real widgets with the supplied Windows CJK + MaterialIcons
// fonts; an ordinary `flutter test` run skips this evidence tool.
//
// Example:
// flutter test --no-pub evidence/agent/agent_ui_capture_test.dart \
//   --dart-define=CAPTURE_MODE=settings-before \
//   --dart-define=CAPTURE_DIR=evidence/agent \
//   --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
//   --dart-define=CAPTURE_ICON_FONT=FLUTTER_ROOT/bin/cache/artifacts/material_fonts/materialicons-regular.otf
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:client_flutter/features/plugins/agent_tool_confirmation_dialog.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/plugin_test_support.dart';
import '../../test/ui_test.dart' show TestShellModel;

const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');
const _captureFontFamily = 'CaptureCJK';
const _boundary = Key('agent-evidence-boundary');

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto', _captureFontFamily]) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

ThemeData _captureTheme() {
  final theme = buildAppTheme(Brightness.light);
  final dialog = theme.dialogTheme;
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: _captureFontFamily),
    // buildAppTheme pins dialog title/content styles separately from textTheme;
    // give the capture-only dialog theme the same readable CJK family.
    dialogTheme: dialog.copyWith(
      titleTextStyle: dialog.titleTextStyle?.copyWith(
        fontFamily: _captureFontFamily,
      ),
      contentTextStyle: dialog.contentTextStyle?.copyWith(
        fontFamily: _captureFontFamily,
      ),
    ),
  );
}

Future<void> _capture(WidgetTester tester) async {
  await tester.pumpAndSettle();
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundary),
  );
  // Real rasterization and PNG encoding happen outside the fake-async zone.
  final data = await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1.0);
    return image.toByteData(format: ui.ImageByteFormat.png);
  });
  final dir = Directory(_directory);
  if (!dir.existsSync()) dir.createSync(recursive: true);
  File('${dir.path}/$_mode.png').writeAsBytesSync(data!.buffer.asUint8List());
}

/// Put the boundary above MaterialApp so pushed dialogs are inside the captured
/// bitmap instead of being clipped away by the home-route boundary.
Widget _captureApp(Widget body) => RepaintBoundary(
  key: _boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _captureTheme(),
    home: Scaffold(body: body),
  ),
);

final class _EvidenceChatPort extends AndroidPrivateAiChatPort {
  @override
  String get aiName => '鲸鲸';

  @override
  bool get isCurrent => true;

  @override
  bool get busy => false;

  @override
  bool get online => false;

  @override
  bool get initialized => true;

  @override
  String? get model => 'demo-chat';

  @override
  String? get endpoint => 'https://provider.example/v1/chat/completions';

  @override
  String? get personaName => '鲸鲸 (P0)';

  @override
  String? get personaText => 'P1：温和';

  @override
  int? get personaVersion => 1;

  @override
  String? get notice => null;

  @override
  bool get keyConfigured => true;

  @override
  bool get syncEnabled => false;

  @override
  List<PrivateAiExchange> get exchanges => const [
    (user: '上海天气如何？', assistant: '', seq: null),
  ];

  @override
  Future<bool> loadHostProfile() async => false;

  @override
  Future<bool> configure({
    required String endpoint,
    required String model,
    String? apiKey,
  }) async => false;

  @override
  Future<bool> send(String text) async => false;

  @override
  Future<void> setSyncEnabled(bool enabled) async {}

  @override
  Future<void> sync() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty || _directory.isEmpty || _cjk.isEmpty || _icons.isEmpty) {
    test('agent UI evidence capture (opt-in)', () {}, skip: true);
    return;
  }

  setUpAll(_loadFonts);

  testWidgets('capture settings', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Future<void> pumpSettings(PluginController? plugins) async {
      await tester.pumpWidget(
        _captureApp(
          SettingsScreen(
            model: TestShellModel(),
            onBack: () {},
            plugins: plugins,
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Build and show the same plugin section in both captures.
      await tester.scrollUntilVisible(
        find.byKey(const Key('open-plugin-center')),
        300,
      );
      await tester.pumpAndSettle();
      final switchTile = find.byKey(const Key('settings-agent-capability'));
      if (switchTile.evaluate().isNotEmpty) {
        await tester.scrollUntilVisible(switchTile, 300);
        await tester.pumpAndSettle();
      }
    }

    if (_mode != 'settings-before' && _mode != 'settings-after') return;
    // Both images use the same real controller/fixture. For the baseline image
    // only, settings_screen.dart is temporarily restored to c156089 by the
    // capture command; all other files remain the new implementation.
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await pumpSettings(rig.controller);
    if (_mode == 'settings-before') {
      expect(find.text('Agent 能力'), findsNothing);
    } else {
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const Key('settings-agent-capability')),
            )
            .value,
        isFalse,
      );
    }
    await _capture(tester);
  });

  testWidgets('capture chat and tool confirmation', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _captureApp(AndroidPrivateAiScreen(chat: _EvidenceChatPort())),
    );
    await tester.pumpAndSettle();
    if (_mode != 'tool-confirmation-before-chat' &&
        _mode != 'tool-confirmation-after-dialog') {
      return;
    }
    if (_mode == 'tool-confirmation-before-chat') {
      await _capture(tester);
      return;
    }

    final context = tester.element(find.byType(AndroidPrivateAiScreen));
    final pending = showAgentToolConfirmation(context, 'mcp__demo__weather');
    await tester.pumpAndSettle();
    expect(find.byType(AgentToolConfirmationDialog), findsOneWidget);
    await _capture(tester);
    await tester.tap(find.byKey(const Key('agent-tool-confirm-deny')));
    await tester.pumpAndSettle();
    expect(await pending, isFalse);
  });
}
