import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/agent_schedules_screen.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/companion/visibility_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/own_ai_api.dart';
import 'package:client_flutter/net/owner_visibility_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Read-only evidence connection for the P6 pages.
class _EvidenceConnection extends HostConnection {
  _EvidenceConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method != 'GET') throw StateError('evidence capture does not write');
    if (path.contains('/visibility/health')) {
      return {
        'available': true,
        'tokenAccounting': 'unavailable',
        'window': 'last_20_messages',
        'recentMessages': 4,
        'recentBytes': 2048,
        'gates': [
          {
            'id': 'direct_chat',
            'state': 'granted',
            'reason': 'grant_enabled',
            'disableHint': 'AI 配置 → 私聊授权',
          },
          {
            'id': 'history_context',
            'state': 'granted',
            'reason': 'default_on',
            'disableHint': 'AI 配置 → 近期历史',
          },
          {
            'id': 'auto_memory',
            'state': 'granted',
            'reason': 'enabled',
            'disableHint': 'AI 配置 → 高级配置 → 自动记忆',
          },
          {
            'id': 'recall',
            'state': 'granted',
            'reason': 'enabled',
            'disableHint': 'AI 设置 → 召回授权',
          },
        ],
        'unanswered': {
          'available': true,
          'items': [
            {
              'sourceKind': 'owner_rule_greeting',
              'itemId': 'g-1',
              'deliveredCount': 2,
              'unansweredStreak': 2,
              'paused': true,
              'pauseReason': 'two_unanswered',
              'lastDeliveredAt': '2026-01-01T00:00:00.000Z',
              'lastResponseAt': null,
            },
          ],
          'pendingItems': 1,
          'pausedItems': 1,
        },
      };
    }
    if (path.contains('/visibility')) {
      return {
        'available': true,
        'switches': [
          {
            'id': 'direct_chat',
            'state': 'granted',
            'reason': 'grant_enabled',
            'disableHint': 'AI 配置 → 私聊授权',
          },
          {
            'id': 'history_context',
            'state': 'granted',
            'reason': 'default_on',
            'disableHint': 'AI 配置 → 近期历史',
          },
          {
            'id': 'about_me_context',
            'state': 'granted',
            'reason': 'default_on',
            'disableHint': 'AI 配置 → 关于我',
          },
          {
            'id': 'auto_memory',
            'state': 'granted',
            'reason': 'enabled',
            'disableHint': 'AI 配置 → 高级配置 → 自动记忆',
          },
          {
            'id': 'semantic_ranking',
            'state': 'denied',
            'reason': 'default_off',
            'disableHint': 'AI 配置 → 高级配置 → 语义排序',
          },
          {
            'id': 'recall',
            'state': 'granted',
            'reason': 'enabled',
            'disableHint': 'AI 设置 → 召回授权',
          },
          {
            'id': 'summaries',
            'state': 'granted',
            'reason': 'enabled',
            'disableHint': '摘要设置（owner-summaries/settings）',
          },
          {
            'id': 'image_vision',
            'state': 'denied',
            'reason': 'default_off',
            'disableHint': '设置 → 允许 AI 读取附件',
          },
        ],
      };
    }
    return {
      'schedules': [
        {
          'scheduleId': 's-1',
          'aiId': 'ai-1',
          'prompt': '每天早上提醒我喝水',
          'dueAt': '2026-01-02T08:00:00.000Z',
          'recurrence': 'daily',
          'enabled': true,
          'deliverToChat': false,
          'allowedToolIds': const <String>[],
          'budgetCaps': const <String, Object?>{},
          'lastStatus': 'succeeded',
        },
        {
          'scheduleId': 's-2',
          'aiId': 'ai-1',
          'prompt': '每周整理本周约定',
          'dueAt': '2026-01-05T09:00:00.000Z',
          'recurrence': 'weekly',
          'enabled': false,
          'deliverToChat': false,
          'allowedToolIds': const <String>[],
          'budgetCaps': const <String, Object?>{},
          'lastStatus': null,
        },
      ],
    };
  }
}

Future<void> _loadFont() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return;
  final iconFont = File(
    '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (iconFont.existsSync()) {
    await (FontLoader('MaterialIcons')..addFont(
          Future.value(ByteData.sublistView(iconFont.readAsBytesSync())),
        ))
        .load();
  }
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(font.readAsBytesSync()))))
        .load();
  }
}

ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: base.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
      contentTextStyle: base.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
    ),
  );
}

Future<void> _pump(WidgetTester tester, Widget home) async {
  await _loadFont();
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('p6-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: home,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  const capture = bool.fromEnvironment('P6_CAPTURE');

  testWidgets('companion home with the visibility and schedules entries',
      (tester) async {
    final connection = _EvidenceConnection();
    addTearDown(connection.close);
    await _pump(
      tester,
      CompanionHomeScreen(
        api: CompanionApi(connection),
        loadOwnedAi: () async => const [
          OwnedAiAccount(accountId: 'ai-1', displayName: '小鲸', disabled: false),
        ],
      ),
    );
    expect(find.byKey(const Key('open-visibility')), findsOneWidget);
    expect(find.byKey(const Key('open-agent-schedules')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('p6-evidence')),
      matchesGoldenFile('../evidence/p6-visibility/after/companion-home-entry.png'),
    );
  }, skip: !capture);

  testWidgets('visibility and health page', (tester) async {
    final connection = _EvidenceConnection();
    addTearDown(connection.close);
    await _pump(
      tester,
      VisibilityScreen(
        api: OwnerVisibilityApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
    );
    expect(find.byKey(const Key('visibility-body')), findsOneWidget);
    // R3/T3：待回应仅信息展示，不暗示未回自动停发。
    expect(find.textContaining('待回应计数：1 条（仅信息，不影响计划与停发）'), findsOneWidget);
    expect(find.textContaining('历史/手动暂停 1 条'), findsOneWidget);
    expect(find.textContaining('已按条暂停'), findsNothing);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('p6-evidence')),
      matchesGoldenFile('../evidence/p6-visibility/after/visibility.png'),
    );
  }, skip: !capture);

  testWidgets('agent schedules page', (tester) async {
    final connection = _EvidenceConnection();
    addTearDown(connection.close);
    await _pump(
      tester,
      AgentSchedulesScreen(
        api: AgentSchedulesApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
    );
    expect(find.byKey(const Key('agent-schedules-body')), findsOneWidget);
    expect(find.textContaining('定时投递按各自计划执行'), findsOneWidget);
    expect(find.textContaining('未回复计数'), findsNothing);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('p6-evidence')),
      matchesGoldenFile('../evidence/p6-visibility/after/agent-schedules.png'),
    );
  }, skip: !capture);
}
