/// 客户端「她的生活」页面测试：真实宿主回执、加载/空/失败/离线缓存态、
/// 按需补细节一次，以及绝不编造。
library;

import 'package:client_flutter/data/companion_cache.dart';
import 'package:client_flutter/features/life/life_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/life_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

class _MemoryPersistence implements ClientPersistence {
  Map<String, Object?>? snapshot;

  @override
  Future<Map<String, Object?>?> read() async => snapshot;

  @override
  Future<void> write(Map<String, Object?> value) async {
    snapshot = value;
  }
}

class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final List<(String, String, Map<String, Object?>? body)> requests = [];
  bool failUnavailable = false;
  Map<String, Object?> Function(String method, String path)? handler;
  Object? handlerError;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    requests.add((method, path, body));
    if (failUnavailable) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
    final error = handlerError;
    if (error != null) throw error;
    final result = handler?.call(method, path);
    if (result == null) throw StateError('unexpected $method $path');
    return result;
  }
}

Map<String, Object?> _state({
  String presence = 'available',
  String presenceLabel = '在线',
}) => {
  'activity': 'reading',
  'activityLabel': '看书',
  'location': 'neighborhood',
  'locationLabel': '街区',
  'energy': 66,
  'mood': 'calm',
  'moodLabel': '平静',
  'presence': presence,
  'presenceLabel': presenceLabel,
  'focus': 70,
};

Map<String, Object?> _lifeJson({String? activityId = 'act-1'}) => {
  'aiId': 'ai-1',
  'state': _state(),
  'place': {'kind': 'street', 'spaceId': 'street', 'label': '街区'},
  'activityId': activityId,
  'activities': <Object?>[],
  'recent': [
    {
      'id': 'act-1',
      'kind': 'activity',
      'at': '2026-11-30T01:00:00.000Z',
    },
  ],
  'policy': {
    'heartbeatSeconds': 60,
    'offlinePausesLife': true,
    'offlineWritesOneGap': true,
  },
};

Map<String, Object?> _planJson({bool empty = false}) => {
  'day': '2026-11-30',
  'generatedAt': '2026-11-29T23:00:00.000Z',
  'items': empty
      ? <Object?>[]
      : [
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
  'smallThings': empty ? <Object?>[] : ['楼下的猫又来了', '快递到了'],
  'hobbies': empty
      ? <Object?>[]
      : [
          {'name': '养多肉', 'unit': '株', 'progress': 6},
        ],
  'followups': empty
      ? <Object?>[]
      : [
          {
            'id': 'follow-1',
            'what': '问问考试结果',
            'dueAt': '2026-12-01T02:00:00.000Z',
          },
        ],
};

void main() {
  late _FixtureConnection connection;
  late LifeApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = LifeApi(connection);
    connection.handler = (method, path) {
      if (method == 'GET' && path == '/api/v1/ai-profiles/ai-1/life/plan') {
        return _planJson();
      }
      if (method == 'GET' && path == '/api/v1/ai-profiles/ai-1/life') {
        return _lifeJson();
      }
      throw StateError('unexpected $method $path');
    };
  });

  Future<void> pump(
    WidgetTester tester,
    LifeScreen screen, {
    bool settle = true,
  }) async {
    await tester.pumpWidget(MaterialApp(home: screen));
    if (settle) await tester.pumpAndSettle();
  }

  LifeScreen build({LifeApi? withApi, String? aiId = 'ai-1'}) => LifeScreen(
    api: withApi ?? api,
    aiProfileId: aiId,
    aiDisplayName: '小鲸',
    now: () => DateTime(2026, 11, 30, 9, 15),
  );

  testWidgets('shows her current state, place, schedule, small things, hobbies and follow-ups', (
    tester,
  ) async {
    await pump(tester, build());

    expect(find.text('她的生活 · 小鲸'), findsOneWidget);
    expect(find.byKey(const Key('life-presence')), findsOneWidget);
    expect(find.text('在线'), findsOneWidget);
    expect(find.text('在街区'), findsOneWidget);
    expect(find.text('正在：看书'), findsOneWidget);
    expect(find.textContaining('心情 平静'), findsOneWidget);

    expect(find.byKey(const Key('life-plan-item-0')), findsOneWidget);
    expect(find.text('08:00–08:30'), findsOneWidget);
    expect(find.text('慢慢醒过来'), findsOneWidget);
    expect(find.byKey(const Key('life-plan-item-1')), findsOneWidget);
    // 09:15 falls inside 09:00–10:30, so exactly one row is marked as now.
    expect(find.byKey(const Key('life-plan-now')), findsOneWidget);

    expect(find.text('楼下的猫又来了'), findsOneWidget);
    expect(find.text('快递到了'), findsOneWidget);
    await tester.drag(find.byType(ListView), const Offset(0, -700));
    await tester.pumpAndSettle();
    expect(find.text('养多肉'), findsOneWidget);
    expect(find.text('6 株'), findsOneWidget);
    await tester.drag(find.byType(ListView), const Offset(0, -700));
    await tester.pumpAndSettle();
    expect(find.text('问问考试结果'), findsOneWidget);
    expect(find.text('明天'), findsOneWidget);
  });

  testWidgets('shows the loading state, then the content', (tester) async {
    await pump(tester, build(), settle: false);
    expect(find.byKey(const Key('life-loading')), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('life-loading')), findsNothing);
    expect(find.byKey(const Key('life-now')), findsOneWidget);
  });

  testWidgets('without a host connection it stays honestly unbound', (tester) async {
    await pump(tester, const LifeScreen());
    expect(find.byKey(const Key('life-unbound')), findsOneWidget);
    expect(find.byKey(const Key('life-now')), findsNothing);
  });

  testWidgets('a host that cannot be reached says her life is paused, not invented', (
    tester,
  ) async {
    connection.failUnavailable = true;
    await pump(tester, build());
    expect(find.text('离线时她暂停'), findsOneWidget);
    expect(find.byKey(const Key('life-retry')), findsOneWidget);
    expect(find.byKey(const Key('life-now')), findsNothing);
    expect(find.textContaining('不会编造'), findsOneWidget);
  });

  testWidgets('a failed host read offers a retry and never shows guesses', (tester) async {
    connection.handlerError = const HostRequestException(
      Failure(FailureCode.internal, 'bad response'),
    );
    await pump(tester, build());
    expect(find.text('读取她的生活失败'), findsOneWidget);
    await tester.tap(find.byKey(const Key('life-retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('life-failed')), findsOneWidget);
  });

  testWidgets('an unavailable refresh falls back to the labelled read-only cache', (
    tester,
  ) async {
    final cached = LifeApi(connection, cache: CompanionCache(_MemoryPersistence()));
    await pump(tester, build(withApi: cached));
    expect(find.byKey(const Key('life-offline-banner')), findsNothing);
    expect(find.byKey(const Key('life-now')), findsOneWidget);

    connection.failUnavailable = true;
    await tester.tap(find.byKey(const Key('life-refresh')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('life-offline-banner')), findsOneWidget);
    expect(
      find.textContaining('只读。宿主离线时她的生活暂停'),
      findsOneWidget,
    );
    expect(find.textContaining('宿主离线时她的生活暂停'), findsOneWidget);
    expect(find.byKey(const Key('life-now')), findsOneWidget);
    expect(find.text('正在：看书'), findsOneWidget);
    // Cached data is read-only: the detail request is disabled.
    final detail = tester.widget<OutlinedButton>(
      find.byKey(const Key('life-detail')),
    );
    expect(detail.onPressed, isNull);
  });

  testWidgets('a failed plan read does not hide her current state', (tester) async {
    connection.handler = (method, path) {
      if (path.endsWith('/life/plan')) {
        throw const HostRequestException(
          Failure(FailureCode.internal, 'bad plan'),
        );
      }
      return _lifeJson();
    };
    await pump(tester, build());
    expect(find.text('正在：看书'), findsOneWidget);
    expect(find.byKey(const Key('life-plan-failed')), findsOneWidget);
    expect(find.byKey(const Key('life-plan-retry')), findsOneWidget);
    expect(find.byKey(const Key('life-plan-item-0')), findsNothing);
  });

  testWidgets('empty sections say so instead of inventing content', (tester) async {
    connection.handler = (method, path) {
      if (path.endsWith('/life/plan')) return _planJson(empty: true);
      return _lifeJson();
    };
    await pump(tester, build());
    expect(find.byKey(const Key('life-plan-empty')), findsOneWidget);
    await tester.drag(find.byType(ListView), const Offset(0, -900));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('life-small-things-empty')), findsOneWidget);
    expect(find.byKey(const Key('life-hobbies-empty')), findsOneWidget);
    await tester.drag(find.byType(ListView), const Offset(0, -900));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('life-followups-empty')), findsOneWidget);
  });

  testWidgets('the detail button asks the host once and shows the stored text', (
    tester,
  ) async {
    connection.handler = (method, path) {
      if (method == 'GET' && path.endsWith('/life/plan')) return _planJson();
      if (method == 'GET' && path.endsWith('/life')) return _lifeJson();
      if (method == 'POST' && path.endsWith('/life/detail')) {
        expect(connection.requests.last.$3, {'activityId': 'act-1'});
        return {
          'activityId': 'act-1',
          'detail': '她坐在街角的长椅上，膝盖上摊着一本旧书。',
        };
      }
      throw StateError('unexpected $method $path');
    };
    await pump(tester, build());
    await tester.ensureVisible(find.byKey(const Key('life-detail')));
    await tester.tap(find.byKey(const Key('life-detail')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('life-detail-text')), findsOneWidget);
    expect(find.textContaining('一本旧书'), findsOneWidget);
    expect(find.byKey(const Key('life-detail')), findsNothing);
  });

  testWidgets('without an activity id no detail is offered', (tester) async {
    connection.handler = (method, path) {
      if (method == 'GET' && path.endsWith('/life/plan')) return _planJson();
      return _lifeJson(activityId: null);
    };
    await pump(tester, build());
    expect(find.byKey(const Key('life-detail')), findsNothing);
    expect(find.byKey(const Key('life-now')), findsOneWidget);
  });

  testWidgets('a session change clears previously loaded life data', (tester) async {
    final session = ValueNotifier<Object?>(Object());
    await tester.pumpWidget(
      MaterialApp(
        home: LifeScreen(
          api: api,
          aiProfileId: 'ai-1',
          aiDisplayName: '小鲸',
          sessionContext: () => session.value,
          sessionChanges: session,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('life-now')), findsOneWidget);

    session.value = Object();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('life-session-changed')), findsOneWidget);
    expect(find.byKey(const Key('life-now')), findsNothing);
  });

  testWidgets('a malformed host projection is a failure, not a fake state', (tester) async {
    connection.handler = (method, path) {
      if (method == 'GET' && path.endsWith('/life/plan')) return _planJson();
      return {
        ..._lifeJson(),
        'place': {'kind': 'moon'},
      };
    };
    await pump(tester, build());
    expect(find.text('读取她的生活失败'), findsOneWidget);
  });
}