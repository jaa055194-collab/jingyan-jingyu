import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Real-widget capture of the per-AI switch center for the P3 write
/// capability-bit work. The harness imports only APIs that already exist at
/// the base head (e58ba7c), so the byte-identical file produces the Before
/// captures on the clean base and the After captures once the client speaks
/// the `caps=additive-write` projection.
///
/// Run from apps/client_flutter:
///
/// ```powershell
/// flutter test --no-pub evidence/agent-p3-switches/switch_center_p3_capture_test.dart `
///   --dart-define=CAPTURE_MODE=before `
///   --dart-define=CAPTURE_DIR=evidence/agent-p3-switches `
///   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
///   --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
/// ```
///
/// The same command with `CAPTURE_MODE=after` runs against the implemented
/// branch. The fixture is a P3 host: it answers the plain GET with the 12-key
/// v1 document, `?caps=additive` with the 21-key document and
/// `?caps=additive-write` with the 24-key document, all derived from one
/// stored policy. The base client never sends the write opt-in, so both runs
/// share one scenario: profile ai-1 / 小鲸, 390x844, DPR 1, light theme,
/// master + private chat enabled, the conversation/message read families and
/// the message/schedule write families armed in the stored policy.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

/// The nine additive P2 read families projected by `caps=additive`.
const _additiveKeys = [
  'appReadConversations',
  'appReadMessages',
  'appReadGroups',
  'appReadProfile',
  'appReadSearch',
  'appReadFavorites',
  'appReadSchedule',
  'appReadMoments',
  'appReadPersona',
];

/// The three P3 write families projected only by `caps=additive-write`.
const _writeKeys = ['appWriteMessage', 'appWriteSchedule', 'appWriteMoment'];

Map<String, Object?> _budgets() => const {
  'maxSteps': 8,
  'maxToolCalls': 8,
  'maxTokens': 32768,
  'maxCostMicros': 1000000,
  'maxDurationSeconds': 600,
  'dailyTokens': 100000,
  'dailyCostMicros': 5000000,
  'toolCountCap': 16,
};

/// One stored policy: the write bits live in the encrypted payload even when
/// the projection the client asked for cannot carry them.
Map<String, Object?> _policyFixture({required bool enabled}) => {
  'version': 1,
  'revision': enabled ? 2 : 1,
  'enabled': enabled,
  'scenarios': {
    'privateChat': enabled,
    'groupChat': false,
    'voice': false,
    'proactive': false,
    'schedule': false,
  },
  'capabilities': {
    'planning': false,
    'subagents': false,
    'skills': false,
    'memoryRead': false,
    'memoryWrite': false,
    'fileRead': false,
    'fileWrite': false,
    'shell': true,
    'web': false,
    'appRead': false,
    'appWrite': false,
    'externalMcp': false,
    'appReadConversations': enabled,
    'appReadMessages': enabled,
    'appReadGroups': false,
    'appReadProfile': false,
    'appReadSearch': false,
    'appReadFavorites': false,
    'appReadSchedule': false,
    'appReadMoments': false,
    'appReadPersona': false,
    'appWriteMessage': enabled,
    'appWriteSchedule': enabled,
    'appWriteMoment': false,
  },
  'toolGrants': const {'bash': 'ask'},
  'budgets': _budgets(),
};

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

class _Fixture extends HostConnection {
  _Fixture() : super(Uri.parse('http://fixture.invalid'), 'capture');
  bool enabled = false;

  @override
  Future<Map<String, Object?>> requestBoundedObject(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    required int maxResponseBytes,
    required int expectedStatus,
    HostReadCancellation? cancellation,
  }) async {
    expect(method, 'GET');
    expect(path, '/api/v1/ai-profiles/ai-1/agent-policy');
    final doc = _policyFixture(enabled: enabled);
    final caps = doc['capabilities']! as Map;
    final capsQuery = query?['caps'];
    switch (capsQuery) {
      case 'additive-write':
        expect(query, {'caps': 'additive-write'});
      case 'additive':
        expect(query, {'caps': 'additive'});
        caps.removeWhere((key, _) => _writeKeys.contains(key));
      case null:
        caps.removeWhere(
          (key, _) => _additiveKeys.contains(key) || _writeKeys.contains(key),
        );
      default:
        fail('unexpected caps query: $query');
    }
    expect(
      caps,
      hasLength(switch (capsQuery) {
        'additive-write' => 24,
        'additive' => 21,
        _ => 12,
      }),
      reason: 'the fixture must answer the exact projection the client asked',
    );
    return doc;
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
      return await image.toByteData(format: ui.ImageByteFormat.png);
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

  testWidgets('captures default-off and enabled switch-center surfaces', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final connection = _Fixture();
    late GlobalKey boundary;
    addTearDown(() => connection.client.close(force: true));
    final api = AgentApiClient(connection);

    Future<void> show(bool enabled) async {
      connection.enabled = enabled;
      boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(),
            home: AgentSwitchCenterScreen(
              api: api,
              profiles: const [AgentAiOption(id: 'ai-1', label: '小鲸')],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final master = tester.widget<SwitchListTile>(
        find.byKey(const Key('agent-master-switch')),
      );
      expect(master.onChanged, isNotNull);
      expect(master.value, enabled);
      return _capture(
        tester,
        boundary,
        'switch-center-${enabled ? 'on' : 'off'}.png',
      );
    }

    await show(false);
    await show(true);

    // Same enabled policy, scrolled so the end of the capability group (the
    // permanently-off subagents row) is visible; the P2 read families and the
    // P3 write families sit directly above it once the client knows those
    // projections.
    await tester.scrollUntilVisible(
      find.byKey(const Key('agent-parallel-subagents')),
      240,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(
      tester.element(find.byKey(const Key('agent-parallel-subagents'))),
      alignment: 1,
    );
    await _capture(tester, boundary, 'switch-center-write.png');
    expect(tester.takeException(), isNull);
  });
}
