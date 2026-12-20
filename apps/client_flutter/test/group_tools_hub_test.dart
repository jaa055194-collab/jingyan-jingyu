import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/group_tools/group_ai_settings_screen.dart';
import 'package:client_flutter/features/group_tools/group_polls_screen.dart';
import 'package:client_flutter/features/group_tools/group_tools_hub.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// A recording connection double: the hub builds the collab API from it, so
/// the available path is testable without a socket or timers.
class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://127.0.0.1:9'), 'token');

  final requests = <String>[];
  Map<String, Object?> body = const {'items': <Object?>[]};
  Map<String, Object?> groupAiSettings = const {
    'dailyCap': 10,
    'maxPerRound': 1,
    'minIntervalSeconds': 30,
    'autonomousInterjection': false,
    'interjectionGapSeconds': 600,
    'hosting': false,
  };

  /// R3/M4 `GET .../ai-stats` body in the strict host shape (the caller here is
  /// not the model ledger principal, so the cost block is hidden).
  Map<String, Object?> groupAiStats = const {
    'dailyCap': 10,
    'usedToday': 2,
    'remainingToday': 8,
    'budgetDay': '2026-11-13',
    'perAi': [
      {
        'accountId': 'ai-1',
        'usedToday': 2,
        'muted': false,
        'effectiveIntervalSeconds': 30,
        'nextAllowedAt': null,
      },
    ],
    'cost': {'visible': false},
  };

  /// False simulates an older host without the R3/M4 status route (404).
  bool statsAvailable = true;

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    requests.add(
      'GET $path?${query.entries.map((entry) => '${entry.key}=${entry.value}').join('&')}',
    );
    return body;
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    requests.add('$method $path');
    if (method == 'GET' && path == '/api/v1/conversations/conv-1/ai-settings') {
      return Map<String, Object?>.of(groupAiSettings);
    }
    if (method == 'GET' && path == '/api/v1/conversations/conv-1/ai-stats') {
      if (!statsAvailable) {
        throw const HostRequestException(
          Failure(FailureCode.notFound, 'not found'),
        );
      }
      return Map<String, Object?>.of(groupAiStats);
    }
    throw StateError('unexpected request: $method $path');
  }
}

/// Only the session surface is overridden; everything else is the real
/// runtime type so `openGroupTools` sees a genuine `ClientRuntime`.
class _HubRuntime extends ClientRuntime {
  _HubRuntime(this._fakeConnection) {
    connection = _fakeConnection;
  }

  final _FakeConnection _fakeConnection;
  bool signedIn = true;
  bool lockedNow = false;
  bool onlineNow = true;
  List<ShellConversation> fixtureConversations = const [];

  @override
  List<ShellConversation> get conversations => fixtureConversations;
  @override
  String? get connectedAccountId => signedIn ? 'alice' : null;
  @override
  bool get locked => lockedNow;
  @override
  bool get online => onlineNow;
}

class _Harness extends StatelessWidget {
  const _Harness({required this.model, this.conversationId = 'conv-1'});

  final ShellViewModel model;
  final String conversationId;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: FilledButton(
        key: const Key('open-group-tools'),
        onPressed: () => openGroupTools(context, model, conversationId),
        child: const Text('群工具'),
      ),
    ),
  );
}

Future<void> pumpHarness(
  WidgetTester tester,
  ShellViewModel model, {
  String conversationId = 'conv-1',
}) async {
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: _Harness(model: model, conversationId: conversationId),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('sheet lists all six entries with contract keys', (tester) async {
    final opened = <GroupToolKind>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: GroupToolsHubSheet(
            conversationId: 'conv-1',
            onOpen: opened.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-tools-title')), findsOneWidget);
    expect(find.text('群工具'), findsOneWidget);
    for (final entry in GroupToolsHubSheet.entries) {
      expect(find.byKey(Key(entry.key)), findsOneWidget, reason: entry.key);
    }
    expect(find.byKey(const Key('group-tools-unavailable')), findsNothing);
    for (final kind in GroupToolKind.values) {
      await tester.tap(
        find.byKey(
          Key(GroupToolsHubSheet.entries.firstWhere((e) => e.kind == kind).key),
        ),
      );
      await tester.pump();
    }
    expect(opened, GroupToolKind.values);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unavailable sheet is honest and every entry is disabled', (
    tester,
  ) async {
    final opened = <GroupToolKind>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: GroupToolsHubSheet(
            conversationId: 'conv-1',
            onOpen: opened.add,
            unavailableMessage: '宿主未连接，群工具需要在线使用。',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-tools-unavailable')), findsOneWidget);
    expect(find.textContaining('宿主未连接'), findsOneWidget);
    for (final entry in GroupToolsHubSheet.entries) {
      final tile = tester.widget<ListTile>(find.byKey(Key(entry.key)));
      expect(tile.enabled, isFalse, reason: entry.key);
      expect(tile.onTap, isNull, reason: entry.key);
      await tester.tap(find.byKey(Key(entry.key)), warnIfMissed: false);
      await tester.pump();
    }
    final groupAi = tester.widget<ListTile>(
      find.byKey(const Key('group-settings-ai')),
    );
    expect(groupAi.enabled, isFalse);
    expect(groupAi.onTap, isNull);
    expect(opened, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('group settings exposes the group AI entry to members', (
    tester,
  ) async {
    var opened = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: GroupToolsHubSheet(
            conversationId: 'conv-1',
            onOpen: (_) {},
            onOpenGroupAi: () => opened++,
            groupAiEditable: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-settings-title')), findsOneWidget);
    expect(find.text('群设置'), findsOneWidget);
    expect(find.byKey(const Key('group-settings-ai')), findsOneWidget);
    expect(find.text('群 AI 配置'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('group-settings-ai')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('group-settings-ai')));
    await tester.pumpAndSettle();
    expect(opened, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('non-runtime model opens an honest unavailable sheet', (
    tester,
  ) async {
    final model = TestShellModel()
      ..connectedAccountId = 'alice'
      ..online = true;
    await pumpHarness(tester, model);
    await tester.tap(find.byKey(const Key('open-group-tools')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-tools-unavailable')), findsOneWidget);
    expect(find.textContaining('需要连接宿主账户'), findsOneWidget);
    expect(find.byType(GroupPollsScreen), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'fresh runtime without a session opens an honest unavailable sheet',
    (tester) async {
      final runtime = ClientRuntime();
      await pumpHarness(tester, runtime);
      await tester.tap(find.byKey(const Key('open-group-tools')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group-tools-unavailable')), findsOneWidget);
      expect(find.textContaining('请先登录宿主账户'), findsOneWidget);
      expect(find.byType(GroupPollsScreen), findsNothing);
    },
  );

  testWidgets('locked runtime opens an honest unavailable sheet', (
    tester,
  ) async {
    final runtime = _HubRuntime(_FakeConnection())..lockedNow = true;
    await pumpHarness(tester, runtime);
    await tester.tap(find.byKey(const Key('open-group-tools')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-tools-unavailable')), findsOneWidget);
    expect(find.textContaining('应用已锁定'), findsOneWidget);
  });

  testWidgets('offline runtime opens an honest unavailable sheet', (
    tester,
  ) async {
    final runtime = _HubRuntime(_FakeConnection())..onlineNow = false;
    await pumpHarness(tester, runtime);
    await tester.tap(find.byKey(const Key('open-group-tools')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-tools-unavailable')), findsOneWidget);
    expect(find.textContaining('宿主未连接'), findsOneWidget);
  });

  testWidgets('available hub pushes the polls page wired to the host API', (
    tester,
  ) async {
    final connection = _FakeConnection();
    final runtime = _HubRuntime(connection);
    await pumpHarness(tester, runtime);
    await tester.tap(find.byKey(const Key('open-group-tools')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-tools-unavailable')), findsNothing);
    await tester.tap(find.byKey(const Key('group-tools-polls')));
    await tester.pumpAndSettle();
    expect(find.byType(GroupPollsScreen), findsOneWidget);
    expect(find.byKey(const Key('polls-empty')), findsOneWidget);
    expect(
      connection.requests.single,
      'GET /api/v1/conversations/conv-1/polls?limit=20',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('owner opens group AI settings from the group settings section', (
    tester,
  ) async {
    final connection = _FakeConnection();
    final runtime = _HubRuntime(connection)
      ..fixtureConversations = const [
        ShellConversation(
          id: 'conv-1',
          title: '群聊',
          kind: 'group',
          ownerAccountId: 'alice',
        ),
      ];
    await pumpHarness(tester, runtime);
    await tester.tap(find.byKey(const Key('open-group-tools')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('group-settings-ai')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('group-settings-ai')));
    await tester.pumpAndSettle();

    expect(find.byType(GroupAiSettingsScreen), findsOneWidget);
    expect(find.byKey(const Key('group-ai-daily-cap')), findsOneWidget);
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('group-ai-daily-cap')))
          .enabled,
      isTrue,
    );
    // R3/M4: the hub wires the status read too, so opening the page issues both
    // host reads (the screen starts the status read before awaiting settings;
    // the order is not part of the contract, so both are asserted by presence).
    expect(
      connection.requests,
      containsAll(<String>[
        'GET /api/v1/conversations/conv-1/ai-settings',
        'GET /api/v1/conversations/conv-1/ai-stats',
      ]),
    );
    expect(connection.requests, hasLength(2));
    // The strict parser accepted the host body: real numbers, hidden cost.
    expect(find.byKey(const Key('group-ai-status')), findsOneWidget);
    expect(find.text('今日成功发言：2 条 / 每日上限 10 条'), findsOneWidget);
    expect(find.text('今日剩余名额：8 条'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-member-ai-1')), findsOneWidget);
    expect(find.text('费用明细仅模型账本主体可见'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-status-error')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an old host without ai-stats shows 宿主不支持 and still edits', (
    tester,
  ) async {
    final connection = _FakeConnection()..statsAvailable = false;
    final runtime = _HubRuntime(connection)
      ..fixtureConversations = const [
        ShellConversation(
          id: 'conv-1',
          title: '群聊',
          kind: 'group',
          ownerAccountId: 'alice',
        ),
      ];
    await pumpHarness(tester, runtime);
    await tester.tap(find.byKey(const Key('open-group-tools')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('group-settings-ai')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('group-settings-ai')));
    await tester.pumpAndSettle();

    expect(
      connection.requests,
      containsAll(<String>[
        'GET /api/v1/conversations/conv-1/ai-settings',
        'GET /api/v1/conversations/conv-1/ai-stats',
      ]),
    );
    // Honest unsupported state: no fabricated numbers, no cost section, and
    // the settings form stays readable and editable.
    expect(find.text('宿主不支持群 AI 状态查询'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-stats-used')), findsNothing);
    expect(find.byKey(const Key('group-ai-cost')), findsNothing);
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('group-ai-daily-cap')))
          .enabled,
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('locking after the pushed page opened hides its content', (
    tester,
  ) async {
    final runtime = _HubRuntime(_FakeConnection());
    await pumpHarness(tester, runtime);
    await tester.tap(find.byKey(const Key('open-group-tools')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('group-tools-polls')));
    await tester.pumpAndSettle();
    expect(find.byType(GroupPollsScreen), findsOneWidget);
    runtime.lockedNow = true;
    runtime.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('polls-session-invalidated')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
