import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../../test/plugin_test_support.dart';
import '../../test/ui_test.dart' show TestShellModel;

/// Evidence harness for the P1 Agent skeleton switch gate.
///
/// It uses only APIs that already exist on the baseline revision, so the same
/// file can run on a pristine checkout to produce the `before` images. The
/// light app theme, viewport, conversation, messages and switch states are
/// fixed; the `after` tree uses the same states, so any visual difference
/// comes from the feature under review, not the scenario.
///
/// Run from `apps/client_flutter`:
///   flutter test --no-pub evidence/agent-skeleton/baseline_ui_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_DIR=evidence/agent-skeleton \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

final class _CaptureModel extends TestShellModel {
  _CaptureModel() {
    ready = true;
    onboarded = true;
    chatEntered = true;
    busy = false;
    locked = false;
    online = true;
    error = null;
    splashVideoSeen = true;
    selectedConversationId = 'direct-ai';
    conversations = const [ShellConversation(id: 'direct-ai', title: '小鲸')];
    messages = const [
      ShellMessage(id: 'user-1', text: '帮我整理今天的安排', outgoing: true),
      ShellMessage(id: 'ai-1', text: '好的，我先看一下你的日历。'),
    ];
    connectedAccountId = 'alice';
  }

  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: 'ai-1', displayName: '小鲸', disabled: false),
  ];
  @override
  Object? get ownAiSessionContext => 'capture-session';
}

PluginController _plugins() {
  return PluginController(
    manager: PluginManager(
      store: InMemoryPluginManagerStore(),
      platform: 'android',
    ),
    market: PrivatePluginMarket(
      store: InMemoryPrivatePluginMarketStore(),
      platform: 'android',
    ),
    packages: InMemoryMarketPackageRepository(),
    platform: 'android',
  );
}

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
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: base.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: 'CaptureCJK',
      ),
      contentTextStyle: base.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: 'CaptureCJK',
      ),
    ),
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  await _settle(tester);
  debugPrint('capture $_mode/$name: capture settled');
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    debugPrint('capture $_mode/$name: toImage');
    final image = await render.toImage();
    debugPrint('capture $_mode/$name: image ${image.width}x${image.height}');
    try {
      expect((image.width, image.height), (390.0, 844.0));
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      debugPrint('capture $_mode/$name: byteData ${data?.lengthInBytes}');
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
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }

  setUpAll(_loadFonts);

  testWidgets('captures the agent-off and agent-on baseline states', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final plugins = _plugins();
    addTearDown(plugins.dispose);
    await tester.runAsync(plugins.initialize);
    debugPrint('capture $_mode: plugins initialized');
    await _settle(tester);

    final model = _CaptureModel();
    final chatBoundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: chatBoundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: plugins,
              builder: (context, _) =>
                  ChatPane(model: model, plugins: plugins, onBack: () {}),
            ),
          ),
        ),
      ),
    );
    debugPrint('capture $_mode: chat pumped');
    await _settle(tester);
    debugPrint('capture $_mode: chat settled');
    await _capture(tester, chatBoundary, 'chat-agent-off.png');

    await tester.runAsync(() => plugins.setAgentEnabled(true));
    await _settle(tester);
    await _capture(tester, chatBoundary, 'chat-agent-on.png');

    final settingsBoundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: settingsBoundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: plugins,
              builder: (context, _) =>
                  SettingsScreen(model: model, onBack: () {}, plugins: plugins),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-agent-capability')),
      280,
      scrollable: find.byType(Scrollable).first,
    );
    await _settle(tester);
    await _capture(tester, settingsBoundary, 'settings-agent-on.png');

    await tester.runAsync(() => plugins.setAgentEnabled(false));
    await _settle(tester);
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-agent-capability')),
      280,
      scrollable: find.byType(Scrollable).first,
    );
    await _settle(tester);
    await _capture(tester, settingsBoundary, 'settings-agent-off.png');

    expect(tester.takeException(), isNull);
  });
}
