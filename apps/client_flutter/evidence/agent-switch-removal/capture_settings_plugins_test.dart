import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/plugin_test_support.dart';
import '../../test/ui_test.dart' show TestShellModel;

/// Real-render evidence for removing Settings' legacy 「Agent 能力」 switch.
///
/// Run from `apps/client_flutter` with CAPTURE_STAGE, CAPTURE_DIR, CAPTURE_CJK_FONT,
/// and CAPTURE_ICON_FONT. CAPTURE_NAME selects the PNG filename. The scenario,
/// 390x844 viewport, light theme, scroll position and fonts are identical for
/// both stages.
const _stage = String.fromEnvironment('CAPTURE_STAGE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _name = String.fromEnvironment(
  'CAPTURE_NAME',
  defaultValue: 'settings-plugins.png',
);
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
    connectedAccountId = 'alice';
  }

  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: 'ai-1', displayName: '小鲸', disabled: false),
  ];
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

Future<void> _capture(WidgetTester tester, GlobalKey boundary) async {
  await _settle(tester);
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage(pixelRatio: 1);
    try {
      expect((image.width, image.height), (390, 844));
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  final file = File('$_directory/$_stage/$_name');
  await tester.runAsync(() async {
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(png!.buffer.asUint8List());
  });
  debugPrint(
    'captured stage=$_stage file=${file.path} bytes=${png!.lengthInBytes}',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_stage.isEmpty ||
      _directory.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync()) {
    test(
      'evidence capture requires CAPTURE_* dart-defines',
      () {},
      skip: 'evidence capture only',
    );
    return;
  }

  setUpAll(_loadFonts);

  testWidgets('captures Settings 插件 section in the fixed scenario', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final plugins = PluginController(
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
    addTearDown(plugins.dispose);
    await tester.runAsync(plugins.initialize);
    expect(plugins.agentEnabled, isFalse);

    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: Scaffold(
            body: SettingsScreen(
              model: _CaptureModel(),
              onBack: () {},
              plugins: plugins,
            ),
          ),
        ),
      ),
    );
    await _settle(tester);

    final header = find.text('插件');
    await tester.scrollUntilVisible(
      header,
      280,
      scrollable: find.byType(Scrollable).first,
    );
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    for (var i = 0; i < 4; i++) {
      await _settle(tester);
      position.jumpTo(position.pixels + tester.getTopLeft(header).dy - 260);
    }
    await _settle(tester);
    expect(tester.getTopLeft(header).dy, closeTo(260, 0.5));
    expect(find.byKey(const Key('open-plugin-center')), findsOneWidget);
    expect(find.byKey(const Key('open-plugin-market')), findsOneWidget);

    await _capture(tester, boundary);
    expect(tester.takeException(), isNull);
  });
}
