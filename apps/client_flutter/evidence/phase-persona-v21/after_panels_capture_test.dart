import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/life/life_screen.dart';
import 'package:client_flutter/features/model_center/local_model_settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

/// After-only Phase-5 captures for surfaces that do not exist on the baseline
/// tree (v2.1 new panels/pages). Every capture is the production
/// `WhaleChatApp` + `ClientRuntime` + real Settings/AI-config/life routes with
/// only the synthetic host transport injected: 390x844, DPR 1, light theme,
/// text scale 1, the same fixture owner/AI/profile ids.
///
/// Defines: `CAPTURE_DIR` (absolute output root), `CAPTURE_CJK_FONT`,
/// `CAPTURE_ICON_FONT`.
const _profile = 'fixture-profile';
const _owner = 'fixture-owner';
const _ai = 'fixture-ai';

String _route(String template) => template.replaceFirst('{aiId}', _profile);

class _MemoryPersistence implements ClientPersistence {
  Map<String, Object?>? snapshot;

  @override
  Future<Map<String, Object?>?> read() async => snapshot;

  @override
  Future<void> write(Map<String, Object?> value) async {
    snapshot = value;
  }
}

Map<String, Object?> get _personaJson => {
  'aiId': _profile,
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

Map<String, Object?> get _replyPolicyJson => {
  'policy': 'judge',
  'forceAfterSkips': true,
  'revision': 1,
  'skippedSinceReply': 2,
};

Map<String, Object?> get _skippedJson => {
  'items': [
    {
      'id': 1,
      'at': '2026-11-30T00:30:00.000Z',
      'conversationId': 'fixture-conv',
      'senderAccountId': _owner,
      'reason': '你在忙，先不打扰',
      'policy': 'judge',
    },
  ],
  'total': 1,
};

Map<String, Object?> get _proactiveJson => {
  'revision': 3,
  'enabled': true,
  'localMinute': 480,
  'offsetMinutes': 480,
  'quietStartMinute': 1320,
  'quietEndMinute': 420,
  'intervalMinutes': 180,
  'globalBlocked': false,
  'globalRevision': 1,
  'socialLevel': 'L3',
  'chatRevision': 2,
  'budgetReady': true,
  'lastSentAt': null,
  'actor': 'self',
  'changedAt': '2026-11-30T01:00:00.000Z',
  'reason': '她把间隔改成了 180 分钟',
};

Map<String, Object?> get _proactiveHistoryJson => {
  'items': [
    {
      'revision': 3,
      'actor': 'self',
      'changedAt': '2026-11-30T01:00:00.000Z',
      'reason': '她把间隔改成了 180 分钟',
      'before': {'intervalMinutes': 1440},
      'after': {'intervalMinutes': 180},
    },
  ],
};

Map<String, Object?> get _lifeJson => {
  'aiId': _profile,
  'state': {
    'activity': 'reading',
    'activityLabel': '看书',
    'location': 'neighborhood',
    'locationLabel': '街区',
    'energy': 66,
    'mood': 'calm',
    'moodLabel': '平静',
    'presence': 'available',
    'presenceLabel': '在线',
    'focus': 70,
  },
  'place': {'kind': 'street', 'spaceId': 'street', 'label': '街区'},
  'activityId': 'act-1',
  'activities': <Object?>[],
  'recent': [
    {'id': 'act-1', 'kind': 'activity', 'at': '2026-11-30T01:00:00.000Z'},
  ],
  'policy': {
    'heartbeatSeconds': 60,
    'offlinePausesLife': true,
    'offlineWritesOneGap': true,
  },
};

Map<String, Object?> get _lifePlanJson => {
  'day': '2026-11-30',
  'generatedAt': '2026-11-29T23:00:00.000Z',
  'items': [
    {
      'start': '08:00',
      'end': '08:30',
      'activity': 'waking',
      'place': 'home',
      'note': '慢慢醒过来',
    },
    {
      'start': '09:00',
      'end': '10:30',
      'activity': 'reading',
      'place': 'neighborhood',
      'note': '在街角的长椅',
    },
  ],
  'smallThings': ['楼下的猫又来了', '快递到了'],
  'hobbies': [
    {'name': '养多肉', 'unit': '株', 'progress': 6},
  ],
  'followups': [
    {
      'id': 'follow-1',
      'what': '问问考试结果',
      'dueAt': '2026-12-01T02:00:00.000Z',
    },
  ],
};

Map<String, Object?> get _localModelStatusJson => {
  'backend': 'local',
  'configured': true,
  'installed': true,
  'model': 'qwen2.5-0.6b',
  'displayName': '本机小模型',
  'endpointMasked': '127.0.0.1:11434/v1',
  'lastChangedAt': '2026-11-30T02:00:00.000Z',
  'lastChangedBy': '主人',
};

class _AfterConnection extends HostConnection {
  _AfterConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final calls = <(String, String)>[];

  Map<String, Object?> _respond(
    String method,
    String path,
    Map<String, Object?>? body,
  ) {
    calls.add((method, path));
    if (method == 'POST' && path == Routes.aiProfileRegister) {
      expect(body, {'accountId': _ai});
      return {'accountId': _ai, 'ownerAccountId': _owner, 'profileId': _profile};
    }
    if (method == 'GET' && path == '/api/v1/ai-profiles/$_profile') {
      return {'profileId': _profile, 'accountId': _ai, 'ownerAccountId': _owner};
    }
    if (path == _route(Routes.aiPersona)) return _personaJson;
    if (path == _route(Routes.aiReplyPolicy)) return _replyPolicyJson;
    if (path == _route(Routes.aiSkippedMessages)) return _skippedJson;
    if (path == _route(Routes.aiOwnerModelProactive)) return _proactiveJson;
    if (path == _route(Routes.aiOwnerModelProactiveHistory)) {
      return _proactiveHistoryJson;
    }
    if (path == _route(Routes.aiLife)) return _lifeJson;
    if (path == _route(Routes.aiLifePlan)) return _lifePlanJson;
    if (path == Routes.modelProviderLocalStatus) return _localModelStatusJson;
    throw StateError('unexpected fixture request: $method $path');
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => _respond(method, path, body);

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async => _respond('GET', path, null);

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async => _respond('GET', path, null);
}

class _AfterRuntime extends ClientRuntime {
  _AfterRuntime(_AfterConnection host) : _storage = _MemoryPersistence() {
    connection = host;
    storage = _storage;
  }

  final ClientPersistence _storage;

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
  String? get connectedAccountId => _owner;
  @override
  ThemeMode get themeMode => ThemeMode.light;
  @override
  double get fontScale => 1;
  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: _ai, displayName: '示例 AI', disabled: false),
  ];
}

Future<void> _loadFonts() async {
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT is required');
  expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT is required');
  final cjkBytes = File(cjk).readAsBytesSync();
  final iconBytes = File(icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

void _mobileViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

Future<GlobalKey> _pumpApp(WidgetTester tester, _AfterConnection host) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  _mobileViewport(tester);
  final runtime = _AfterRuntime(host);
  addTearDown(runtime.dispose);
  final boundary = GlobalKey();
  await tester.pumpWidget(
    RepaintBoundary(key: boundary, child: WhaleChatApp(model: runtime)),
  );
  await tester.pumpAndSettle();
  return boundary;
}

Future<void> _openSettings(WidgetTester tester) async {
  await tester.tap(find.byTooltip('设置'));
  await tester.pumpAndSettle();
  // The model/AI-configuration entries now live on the pushed developer page.
  final developer = find.byKey(const Key('open-developer-settings'));
  await _scrollTo(tester, find.byType(Scrollable).first, developer);
  await tester.tap(developer);
  await tester.pumpAndSettle();
}

Future<void> _scrollTo(
  WidgetTester tester,
  Finder scrollable,
  Finder target,
) async {
  await tester.scrollUntilVisible(target, 280, scrollable: scrollable);
  await tester.pumpAndSettle();
}

Future<void> _openEditor(WidgetTester tester) async {
  await _openSettings(tester);
  final scroll = find.byType(Scrollable).first;
  final entry = find.byKey(const Key('open-ai-config-write'));
  await _scrollTo(tester, scroll, entry);
  await tester.tap(entry);
  await tester.pumpAndSettle();
}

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const dir = String.fromEnvironment('CAPTURE_DIR');
  setUpAll(_loadFonts);

  Future<GlobalKey> pump(WidgetTester tester) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR is required');
    final host = _AfterConnection();
    addTearDown(host.close);
    return _pumpApp(tester, host);
  }

  testWidgets('After: local model settings entry and page', (tester) async {
    final boundary = await pump(tester);
    await _openSettings(tester);
    final scroll = find.byType(Scrollable).first;
    final entry = find.byKey(const Key('open-local-model'));
    await _scrollTo(tester, scroll, entry);
    expect(entry.hitTestable(), findsOneWidget);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(LocalModelSettingsScreen), findsOneWidget);
    expect(find.textContaining('当前后端'), findsOneWidget);
    await _capture(tester, boundary, '$dir/after/local-model-settings.png');
  });

  testWidgets('After: reply policy card and skipped messages', (tester) async {
    final boundary = await pump(tester);
    await _openEditor(tester);
    final scroll = find.byType(Scrollable).first;
    final card = find.byKey(const Key('reply-policy-card'));
    await _scrollTo(tester, scroll, card);
    final read = find.byKey(const Key('reply-policy-read'));
    await _scrollTo(tester, scroll, read);
    await tester.tap(read);
    await tester.pumpAndSettle();
    expect(find.textContaining('每句都回'), findsWidgets);
    await _anchor(tester, scroll, card, topOffset: 70);
    await _capture(tester, boundary, '$dir/after/ai-config-reply-policy.png');

    final skipped = find.byKey(const Key('reply-policy-skipped'));
    await _scrollTo(tester, scroll, skipped);
    await tester.tap(skipped);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('skipped-messages-clear')), findsOneWidget);
    expect(find.textContaining('来源：$_owner'), findsWidgets);
    expect(find.textContaining('理由：你在忙'), findsWidgets);
    await _capture(tester, boundary, '$dir/after/skipped-messages.png');
  });

  testWidgets('After: persona card v2 section', (tester) async {
    final boundary = await pump(tester);
    await _openEditor(tester);
    final scroll = find.byType(Scrollable).first;
    final card = find.byKey(const Key('persona-v2-card'));
    await _scrollTo(tester, scroll, card);
    await _anchor(tester, scroll, card, topOffset: 70);
    expect(find.byKey(const Key('persona-v2-read')), findsOneWidget);
    await _capture(tester, boundary, '$dir/after/ai-config-persona-v2.png');
  });

  testWidgets('After: proactive message card and history', (tester) async {
    final boundary = await pump(tester);
    await _openEditor(tester);
    final scroll = find.byType(Scrollable).first;
    final card = find.byKey(const Key('owner-model-proactive-card'));
    await _scrollTo(tester, scroll, card);
    final read = find.byKey(const Key('owner-model-proactive-read'));
    await _scrollTo(tester, scroll, read);
    await tester.tap(read);
    await tester.pumpAndSettle();
    await _anchor(tester, scroll, card, topOffset: 70);
    expect(find.textContaining('她自己'), findsWidgets);
    await _capture(tester, boundary, '$dir/after/ai-config-proactive.png');

    final history = find.byKey(
      const Key('owner-model-proactive-history-read'),
    );
    await _scrollTo(tester, scroll, history);
    await tester.tap(history);
    await tester.pumpAndSettle();
    final stop = find.byKey(const Key('owner-model-proactive-global-stop'));
    await _scrollTo(tester, scroll, stop);
    await _anchor(tester, scroll, stop, topOffset: 520);
    await _capture(
      tester,
      boundary,
      '$dir/after/ai-config-proactive-history.png',
    );
  });

  testWidgets('After: her life page opened from the AI config editor', (
    tester,
  ) async {
    final boundary = await pump(tester);
    await _openEditor(tester);
    final scroll = find.byType(Scrollable).first;
    final entry = find.byKey(const Key('open-ai-life'));
    await _scrollTo(tester, scroll, entry);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(LifeScreen), findsOneWidget);
    expect(find.byKey(const Key('life-now')), findsOneWidget);
    await _capture(tester, boundary, '$dir/after/ai-life-now.png');

    final plan = find.byKey(const Key('life-plan'));
    final lifeScroll = find.byType(Scrollable).first;
    await _scrollTo(tester, lifeScroll, plan);
    await _anchor(tester, lifeScroll, plan, topOffset: 110);
    await _capture(tester, boundary, '$dir/after/ai-life-plan.png');
  });
}