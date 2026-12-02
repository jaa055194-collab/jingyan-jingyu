import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/features/world/world_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Reusable Phase-5 (persona v2.1) Before/After capture driver.
///
/// It must compile and run on both the baseline tree (58bf0fd) and the
/// candidate tree. It therefore only imports production widgets that exist in
/// the baseline and drives them through the same real navigation:
///
/// * Settings opens through the shell's real `设置` tooltip.
/// * The AI run-configuration page opens through the real Settings entry
///   `open-ai-config-write` and resolves the profile through the same
///   `/api/v1/ai-profiles/register` fixture transport the existing persona
///   import evidence uses.
/// * The World page opens through the real bottom navigation `世界`.
///
/// No new Phase-5 UI is referenced here: new panels are captured by a separate
/// After-only driver, while these three scenes stay pixel-comparable.
///
/// Defines:
/// * `CAPTURE_DIR` — absolute output directory.
/// * `CAPTURE_PHASE` — `before` or `after`, used in the output file names.
/// * `CAPTURE_CJK_FONT` — SimHei TTF path (test engine has no CJK fallback).
/// * `CAPTURE_ICON_FONT` — Flutter MaterialIcons OTF path.
const _register = '/api/v1/ai-profiles/register';

/// 合成人格卡：p0/p1/p2 + v2。After 树会用它渲染已加载的人格卡 v2 区域；
/// 基线树没有 v2 卡，不会请求这条路由（Before 行为不变）。
Map<String, Object?> _personaCard() => {
  'aiId': 'fixture-profile',
  'version': 3,
  'locked': false,
  'layers': {
    'p0': {'name': '示例角色', 'role': '示例用途'},
    'p1': {'style': '示例表达风格'},
    'p2': {'mood': '示例情绪'},
    'v2': {
      'version': 2,
      'voice': {
        'samples': [
          for (var i = 1; i <= 5; i++)
            {'user': '你今天怎么样$i', 'ai': '还行，刚看完书$i'},
        ],
        'habits': ['句尾偶尔带“嗯”', '喜欢用短句'],
        'avoid': ['不说“作为 AI”'],
      },
      'life': {
        'routine': '早上八点起床，晚上十一点睡',
        'hobbies': [
          {'name': '养多肉', 'unit': '株'},
        ],
        'places': ['街角长椅'],
        'small_things': ['楼下的猫又来了'],
      },
      'proactive': {
        'closeness': 3,
        'remember_when': ['你说要考试的时候'],
      },
      'reply': {'policy': 'judge', 'force_after_skips': true},
    },
  },
};

class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final calls = <(String, String)>[];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method, path));
    if (method == 'POST' && path == _register) {
      expect(body, {'accountId': 'fixture-ai'});
      return {
        'accountId': 'fixture-ai',
        'ownerAccountId': 'fixture-owner',
        'profileId': 'fixture-profile',
      };
    }
    if (method == 'GET' &&
        path == '/api/v1/ai-profiles/fixture-profile/persona') {
      return _personaCard();
    }
    throw StateError('Unexpected fixture request: $method $path');
  }
}

class _FixtureRuntime extends ClientRuntime {
  _FixtureRuntime({_FixtureConnection? host}) {
    if (host != null) connection = host;
  }

  @override
  bool get ready => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => true;
  @override
  bool get locked => false;
  @override
  String? get connectedAccountId => 'fixture-owner';
  @override
  ThemeMode get themeMode => ThemeMode.light;
  @override
  double get fontScale => 1;
  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(
      accountId: 'fixture-ai',
      displayName: '示例 AI',
      disabled: false,
    ),
  ];
}

Future<void> _loadFonts() async {
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT is required');
  expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT is required');
  final cjkBytes = File(cjk).readAsBytesSync();
  final iconBytes = File(icons).readAsBytesSync();
  // The test engine uses Ahem as its fallback and the Android Material theme
  // can also ask for Roboto explicitly; give both the same CJK face.
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

String _out(String dir, String phase, String name) =>
    '$dir/$phase/$name.png';

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String path,
) async {
  expect(tester.takeException(), isNull);
  final painter =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final pixels = await painter.toImage();
    try {
      expect((pixels.width, pixels.height), (390, 844));
      return await pixels.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      pixels.dispose();
    }
  });
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(
    png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
  );
}

/// Puts [key]'s top edge [topOffset] logical pixels below the scrollable's top
/// edge, so both revisions show the same anchor even if rows above changed.
Future<void> _anchor(
  WidgetTester tester,
  Finder scrollable,
  Finder key, {
  double topOffset = 40,
}) async {
  final position = tester.state<ScrollableState>(scrollable).position;
  final target =
      position.pixels +
      tester.getTopLeft(key).dy -
      tester.getTopLeft(scrollable).dy -
      topOffset;
  position.jumpTo(
    target.clamp(position.minScrollExtent, position.maxScrollExtent),
  );
  await tester.pumpAndSettle();
}

void _mobileViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const dir = String.fromEnvironment('CAPTURE_DIR');
  const phase = String.fromEnvironment('CAPTURE_PHASE');

  setUpAll(_loadFonts);

  testWidgets('Settings: top of page and AI run-configuration entry', (
    tester,
  ) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR is required');
    expect(phase, isIn(['before', 'after']));
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    _mobileViewport(tester);

    final runtime = _FixtureRuntime();
    addTearDown(runtime.dispose);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(key: boundary, child: WhaleChatApp(model: runtime)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);
    expect(find.text('设置'), findsWidgets);
    await _capture(tester, boundary, _out(dir, phase, 'settings-top'));

    final scroll = find.byType(Scrollable).first;
    if (phase == 'after') {
      // The AI run-configuration entries moved to the pushed developer page.
      final developer = find.byKey(const Key('open-developer-settings'));
      await tester.scrollUntilVisible(developer, 300, scrollable: scroll);
      await tester.pumpAndSettle();
      await tester.tap(developer);
      await tester.pumpAndSettle();
    }
    final pageScroll = find.byType(Scrollable).first;
    final entry = find.byKey(const Key('open-ai-config-write'));
    await tester.scrollUntilVisible(entry, 300, scrollable: pageScroll);
    await tester.pumpAndSettle();
    await _anchor(tester, pageScroll, entry);
    expect(entry.hitTestable(), findsOneWidget);
    await _capture(tester, boundary, _out(dir, phase, 'settings-ai-entry'));
  });

  testWidgets('AI run configuration: persona-card area', (tester) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR is required');
    expect(phase, isIn(['before', 'after']));
    _mobileViewport(tester);

    final host = _FixtureConnection();
    final runtime = _FixtureRuntime(host: host);
    addTearDown(runtime.dispose);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(key: boundary, child: WhaleChatApp(model: runtime)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();

    final settingsScroll = find.byType(Scrollable).first;
    if (phase == 'after') {
      // The AI run-configuration entries moved to the pushed developer page.
      final developer = find.byKey(const Key('open-developer-settings'));
      await tester.scrollUntilVisible(developer, 300, scrollable: settingsScroll);
      await tester.pumpAndSettle();
      await tester.tap(developer);
      await tester.pumpAndSettle();
    }
    final entry = find.byKey(const Key('open-ai-config-write'));
    await tester.scrollUntilVisible(
      entry,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.byType(AiConfigEditor), findsOneWidget);
    expect(find.text('AI 运行配置'), findsWidgets);
    // Only the existing resolve POST is answered; any other host call throws.
    expect(
      host.calls.where((call) => call.$1 == 'POST' && call.$2 != _register),
      isEmpty,
    );
    final scroll = find.byType(Scrollable).first;
    final personaHelp = find.byKey(const Key('help-persona'));
    await tester.scrollUntilVisible(personaHelp, 240, scrollable: scroll);
    await tester.pumpAndSettle();
    await _anchor(tester, scroll, personaHelp);
    expect(personaHelp.hitTestable(), findsOneWidget);
    await _capture(
      tester,
      boundary,
      _out(dir, phase, 'ai-config-persona'),
    );
  });

  testWidgets('World: top of page and 3D street entry', (tester) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR is required');
    expect(phase, isIn(['before', 'after']));
    _mobileViewport(tester);

    final runtime = _FixtureRuntime();
    addTearDown(runtime.dispose);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(key: boundary, child: WhaleChatApp(model: runtime)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('世界'));
    await tester.pumpAndSettle();
    expect(find.byType(WorldScreen), findsOneWidget);
    expect(find.text('世界与形象').hitTestable(), findsOneWidget);
    await _capture(tester, boundary, _out(dir, phase, 'world-top'));

    final scroll = find.byType(Scrollable).first;
    final streetTitle = find.text('3D 街区');
    await tester.scrollUntilVisible(streetTitle, 260, scrollable: scroll);
    await tester.pumpAndSettle();
    await _anchor(tester, scroll, streetTitle, topOffset: 140);
    expect(find.byKey(const Key('world-open-street3d')).hitTestable(),
        findsOneWidget);
    await _capture(tester, boundary, _out(dir, phase, 'world-street-entry'));
  });
}