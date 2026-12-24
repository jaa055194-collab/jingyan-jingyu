/// 客户端「记忆与陪伴」页面测试：状态诚实、真实宿主回执、显式写操作。
library;

import 'dart:async';

import 'package:client_flutter/features/companion/about_me_screen.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/companion/diary_screen.dart';
import 'package:client_flutter/features/companion/proposal_inbox_screen.dart';
import 'package:client_flutter/features/companion/schedule_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/own_ai_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Map<String, Object?> Function(String path)? getter;
  Map<String, Object?> Function(String method, String path)? writer;
  Future<Map<String, Object?>> Function(String method, String path)?
  asyncWriter;
  final List<(String, String)> requests = [];
  final List<(String, String, Map<String, Object?>?)> writes = [];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    requests.add((method, path));
    if (method != 'GET') writes.add((method, path, body));
    if (method == 'GET') {
      final json = getter?.call(path);
      if (json == null) throw StateError('unexpected GET $path');
      return json;
    }
    final asyncWriter = this.asyncWriter;
    final json = asyncWriter != null
        ? await asyncWriter(method, path)
        : writer?.call(method, path);
    if (json == null) throw StateError('unexpected $method $path');
    return json;
  }
}

Map<String, Object?> _aboutMeJson({String address = '小宝'}) => {
  'revision': 1,
  'updatedAt': '2026-11-29T02:00:00.000Z',
  'profile': {
    'addressTerm': address,
    'birthday': '06-15',
    'likes': '热牛奶',
    'taboos': '不要说教',
    'routine': '晚睡',
    'importantDays': <Object?>[],
    'timezoneOffsetMinutes': 480,
  },
};

Map<String, Object?> _diaryPrivate() => {
  'id': 'diary-1',
  'day': '2026-11-29',
  'status': 'written',
  'written': true,
  'visible': false,
  'content': null,
  'skippedReason': null,
  'shareOfferId': 'offer-1',
  'sharePending': true,
  'attachmentId': null,
  'generationId': null,
  'generated': false,
  'generatedLabel': null,
  'createdAt': '2026-11-29T15:40:00.000Z',
};

Map<String, Object?> _commitment({
  String status = 'confirmed',
  String id = 'commitment-1',
}) => {
  'id': id,
  'status': status,
  'title': status == 'candidate' ? '周六下午整理房间' : '一起看晚场电影',
  'detail': null,
  'quote': status == 'candidate' ? '周末一起收拾吧' : null,
  'startsAt': '2026-12-05T02:00:00.000Z',
  'endsAt': null,
  'utcOffsetMinutes': 480,
  'evidenceLevel': status == 'candidate' ? 'model_claim' : 'user_stated',
  'source': status == 'candidate' ? 'model_extract' : 'owner_manual',
  'confidence': status == 'candidate' ? 55 : 100,
  'decidedAt': null,
  'completedAt': null,
  'candidateExpiresAt': null,
  'createdAt': '2026-11-29T02:00:00.000Z',
  'reminders': <Object?>[],
};

void main() {
  late _FixtureConnection connection;
  late CompanionApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = CompanionApi(connection);
  });

  Future<void> pump(WidgetTester tester, Widget screen) async {
    await tester.pumpWidget(MaterialApp(home: screen));
    await tester.pumpAndSettle();
  }

  testWidgets('home lists the companion surfaces for the selected AI', (
    tester,
  ) async {
    await pump(
      tester,
      CompanionHomeScreen(
        api: api,
        loadOwnedAi: () async => const [
          OwnedAiAccount(accountId: 'ai-1', displayName: '小鲸', disabled: false),
        ],
      ),
    );
    expect(find.text('记忆与陪伴'), findsOneWidget);
    expect(find.byKey(const Key('companion-ai-selector')), findsOneWidget);
    expect(find.byKey(const Key('open-about-me')), findsOneWidget);
    expect(find.byKey(const Key('open-memory-library')), findsOneWidget);
    expect(find.byKey(const Key('open-owner-meme')), findsOneWidget);
    for (final key in const [
      'open-visibility',
      'open-agent-schedules',
      'open-diary',
      'open-schedule',
      'open-history-backfill',
      'open-proposal-inbox',
    ]) {
      await tester.scrollUntilVisible(
        find.byKey(Key(key)),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(Key(key)), findsOneWidget);
    }
    await tester.drag(find.byType(ListView), const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.textContaining('日记正文由 B0 预算模型生成'), findsOneWidget);
    expect(find.textContaining('尚未接入：模型抽取约定'), findsOneWidget);
    // No injected route: the gaps note stays text-only.
    expect(find.byKey(const Key('companion-open-model-access')), findsNothing);
  });

  testWidgets('home gaps offer the guarded model-access route when injected', (
    tester,
  ) async {
    var opened = 0;
    await pump(
      tester,
      CompanionHomeScreen(
        api: api,
        loadOwnedAi: () async => const [
          OwnedAiAccount(accountId: 'ai-1', displayName: '小鲸', disabled: false),
        ],
        onOpenModelAccess: () => opened++,
      ),
    );
    final button = find.byKey(const Key('companion-open-model-access'));
    await tester.scrollUntilVisible(
      button,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('去配置模型与预算'), findsOneWidget);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(opened, 1);
  });

  testWidgets('home without a host keeps an honest unbound state', (
    tester,
  ) async {
    await pump(tester, const CompanionHomeScreen());
    expect(find.byKey(const Key('companion-unbound')), findsOneWidget);
    expect(find.textContaining('需要接入宿主连接'), findsOneWidget);
    expect(find.byKey(const Key('open-about-me')), findsNothing);
  });

  testWidgets('about-me renders the host profile, empty state and fields', (
    tester,
  ) async {
    connection.getter = (path) => _aboutMeJson();
    await pump(
      tester,
      AboutMeScreen(api: api, aiAccountId: 'ai-1', aiDisplayName: '小鲸'),
    );
    expect(find.text('关于我 · 小鲸'), findsOneWidget);
    expect(find.textContaining('修订 1'), findsOneWidget);
    expect(find.byKey(const Key('about-me-field-称呼')), findsOneWidget);
    expect(find.text('小宝'), findsOneWidget);
    expect(find.byKey(const Key('about-me-history')), findsOneWidget);
  });

  testWidgets('about-me empty profile offers the explicit editor', (
    tester,
  ) async {
    connection.getter = (path) => {
      'revision': 0,
      'updatedAt': null,
      'profile': {
        'addressTerm': null,
        'birthday': null,
        'likes': null,
        'taboos': null,
        'routine': null,
        'importantDays': <Object?>[],
        'timezoneOffsetMinutes': 480,
      },
    };
    await pump(tester, AboutMeScreen(api: api, aiAccountId: 'ai-1'));
    expect(find.byKey(const Key('about-me-empty')), findsOneWidget);
    await tester.tap(find.byKey(const Key('about-me-empty-create')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('about-me-address-term')), findsOneWidget);
    expect(find.byKey(const Key('about-me-birthday')), findsOneWidget);
    expect(find.byKey(const Key('about-me-save')), findsOneWidget);
  });

  testWidgets('diary never renders private content and reports model gaps', (
    tester,
  ) async {
    connection.getter = (path) => {
      'items': [_diaryPrivate()],
    };
    connection.writer = (method, path) => throw const HostRequestException(
      Failure(FailureCode.modelUnavailable, 'B0 模型不可用'),
    );
    await pump(
      tester,
      DiaryScreen(api: api, aiAccountId: 'ai-1', aiDisplayName: '小鲸'),
    );
    expect(find.text('她的日记 · 小鲸'), findsOneWidget);
    expect(find.byKey(const Key('diary-private-2026-11-29')), findsOneWidget);
    expect(find.textContaining('只对她自己可见'), findsOneWidget);
    expect(find.textContaining('不应该'), findsNothing);
    await tester.tap(find.byKey(const Key('diary-generate')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('diary-notice')), findsOneWidget);
    expect(find.textContaining('B0 预算层'), findsOneWidget);
    expect(find.textContaining('不会用模板伪造'), findsOneWidget);
  });

  testWidgets('diary modelUnavailable notice offers the model-access route '
      'only when injected', (tester) async {
    connection.getter = (path) => {'items': <Object?>[]};
    connection.writer = (method, path) => throw const HostRequestException(
      Failure(FailureCode.modelUnavailable, 'B0 模型不可用'),
    );
    var opened = 0;
    await pump(
      tester,
      DiaryScreen(
        api: api,
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
        onOpenModelAccess: () => opened++,
      ),
    );
    await tester.tap(find.byKey(const Key('diary-generate')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('diary-notice')), findsOneWidget);
    expect(find.textContaining('不会用模板伪造'), findsOneWidget);
    final button = find.byKey(const Key('diary-open-model-access'));
    expect(button, findsOneWidget);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(opened, 1);
  });

  testWidgets('diary modelUnavailable notice without a callback keeps its '
      'honest text and adds no button', (tester) async {
    connection.getter = (path) => {'items': <Object?>[]};
    connection.writer = (method, path) => throw const HostRequestException(
      Failure(FailureCode.modelUnavailable, 'B0 模型不可用'),
    );
    await pump(
      tester,
      DiaryScreen(api: api, aiAccountId: 'ai-1', aiDisplayName: '小鲸'),
    );
    await tester.tap(find.byKey(const Key('diary-generate')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('diary-notice')), findsOneWidget);
    expect(find.textContaining('不会用模板伪造'), findsOneWidget);
    expect(find.byKey(const Key('diary-open-model-access')), findsNothing);
    expect(find.text('去配置模型与预算'), findsNothing);
  });

  testWidgets('schedule confirms candidates through the inbox and creates '
      'its own commitments', (tester) async {
    connection.getter = (path) {
      if (path.endsWith('/commitments')) {
        return {
          'items': [
            _commitment(status: 'candidate', id: 'candidate-1'),
            _commitment(),
          ],
        };
      }
      return {'items': <Object?>[]};
    };
    connection.writer = (method, path) {
      if (method == 'POST' &&
          path.endsWith(
            '/proposal-inbox/'
            'commitment_candidate%3Acandidate-1',
          )) {
        return {
          'commitment': _commitment(status: 'confirmed', id: 'candidate-1'),
        };
      }
      throw StateError('unexpected $method $path');
    };
    await pump(
      tester,
      ScheduleScreen(api: api, aiAccountId: 'ai-1', aiDisplayName: '小鲸'),
    );
    expect(find.byKey(const Key('candidate-candidate-1')), findsOneWidget);
    expect(find.byKey(const Key('commitment-commitment-1')), findsOneWidget);
    await tester.tap(find.byKey(const Key('candidate-confirm-candidate-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('schedule-notice')), findsOneWidget);
    expect(find.textContaining('已确认约定'), findsOneWidget);
    expect(
      connection.requests,
      contains((
        'POST',
        '/api/v1/ai-profiles/ai-1/proposal-inbox/commitment_candidate%3Acandidate-1',
      )),
    );
  });

  testWidgets('schedule shows due reminders with an explicit acknowledgement', (
    tester,
  ) async {
    connection.getter = (path) {
      if (path.endsWith('/commitments')) {
        return {
          'items': [_commitment()],
        };
      }
      return {
        'items': [
          {
            'commitmentId': 'commitment-1',
            'kind': 'same_day',
            'title': '一起看晚场电影',
            'startsAt': '2026-12-05T02:00:00.000Z',
            'dueAt': '2026-12-05T01:00:00.000Z',
            'overdueSeconds': 60,
          },
        ],
      };
    };
    connection.writer = (method, path) {
      expect(method, 'POST');
      expect(
        path,
        '/api/v1/ai-profiles/ai-1/commitments/commitment-1/reminders/same_day',
      );
      return {'acknowledged': true};
    };
    await pump(tester, ScheduleScreen(api: api, aiAccountId: 'ai-1'));
    expect(
      find.byKey(const Key('due-reminder-commitment-1-same_day')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('due-ack-commitment-1-same_day')));
    await tester.pumpAndSettle();
    expect(
      connection.requests,
      contains((
        'POST',
        '/api/v1/ai-profiles/ai-1/commitments/commitment-1/reminders/same_day',
      )),
    );
    // 旧宿主未下发代次：请求体保持旧格式，不多发 scheduleGeneration 键。
    expect(connection.writes.single.$3, isEmpty);
  });

  testWidgets('schedule acknowledgement echoes the displayed schedule '
      'generation', (tester) async {
    connection.getter = (path) {
      if (path.endsWith('/commitments')) {
        return {
          'items': [_commitment()],
        };
      }
      return {
        'items': [
          {
            'commitmentId': 'commitment-1',
            'kind': 'same_day',
            'title': '一起看晚场电影',
            'startsAt': '2026-12-05T02:00:00.000Z',
            'dueAt': '2026-12-05T01:00:00.000Z',
            'overdueSeconds': 60,
            'scheduleGeneration': 2,
          },
        ],
      };
    };
    connection.writer = (method, path) => {
      'acknowledged': true,
      'commitmentId': 'commitment-1',
      'kind': 'same_day',
      'scheduleGeneration': 2,
      'currentScheduleGeneration': 2,
      'staleSchedule': false,
    };
    await pump(tester, ScheduleScreen(api: api, aiAccountId: 'ai-1'));
    await tester.tap(find.byKey(const Key('due-ack-commitment-1-same_day')));
    await tester.pumpAndSettle();
    expect(connection.writes.single.$3, {'scheduleGeneration': 2});
  });

  testWidgets('stale reminder acknowledgement reloads instead of dismissing '
      'locally', (tester) async {
    connection.getter = (path) {
      if (path.endsWith('/commitments')) {
        return {
          'items': [_commitment()],
        };
      }
      return {
        'items': [
          {
            'commitmentId': 'commitment-1',
            'kind': 'same_day',
            'title': '一起看晚场电影',
            'startsAt': '2026-12-05T02:00:00.000Z',
            'dueAt': '2026-12-05T01:00:00.000Z',
            'overdueSeconds': 60,
            'scheduleGeneration': 1,
          },
        ],
      };
    };
    connection.writer = (method, path) => {
      'acknowledged': false,
      'commitmentId': 'commitment-1',
      'kind': 'same_day',
      'scheduleGeneration': 1,
      'currentScheduleGeneration': 2,
      'staleSchedule': true,
    };
    await pump(tester, ScheduleScreen(api: api, aiAccountId: 'ai-1'));
    await tester.tap(find.byKey(const Key('due-ack-commitment-1-same_day')));
    await tester.pumpAndSettle();
    // 回执仍携带用户实际看到那条提醒的代次，不改填 currentScheduleGeneration。
    expect(connection.writes.single.$3, {'scheduleGeneration': 1});
    // 旧代次回执不在本地消化：重新拉取提醒，宿主说仍待展示就继续展示。
    expect(
      connection.requests
          .where(
            (request) =>
                request.$1 == 'GET' &&
                request.$2.endsWith('/commitments/reminders'),
          )
          .length,
      2,
    );
    expect(
      find.byKey(const Key('due-reminder-commitment-1-same_day')),
      findsOneWidget,
    );
  });

  testWidgets('rescheduled A→B→A: a timed-out first-generation acknowledgement '
      'retries with the same generation and only the third confirms', (
    tester,
  ) async {
    var servedGeneration = 1;
    var attempts = 0;
    connection.getter = (path) {
      if (path.endsWith('/commitments')) {
        return {
          'items': [_commitment()],
        };
      }
      if (servedGeneration == 0) return {'items': <Object?>[]};
      return {
        'items': [
          {
            'commitmentId': 'commitment-1',
            'kind': 'same_day',
            'title': '一起看晚场电影（第 $servedGeneration 代）',
            'startsAt': '2026-12-05T02:00:00.000Z',
            'dueAt': '2026-12-05T01:00:00.000Z',
            'overdueSeconds': 60,
            'scheduleGeneration': servedGeneration,
          },
        ],
      };
    };
    connection.writer = (method, path) {
      attempts++;
      if (attempts == 1) {
        // 第一代请求超时：客户端不本地消化，也不改写代次。
        throw const HostRequestException(
          Failure(FailureCode.unavailable, '宿主暂不可用'),
        );
      }
      if (attempts == 2) {
        // 改期 A→B→A 后第三代已到期：第一代回执零写入，第三代仍待展示。
        servedGeneration = 3;
        return {
          'acknowledged': false,
          'commitmentId': 'commitment-1',
          'kind': 'same_day',
          'scheduleGeneration': 1,
          'currentScheduleGeneration': 3,
          'staleSchedule': true,
        };
      }
      servedGeneration = 0;
      return {
        'acknowledged': true,
        'commitmentId': 'commitment-1',
        'kind': 'same_day',
        'scheduleGeneration': 3,
        'currentScheduleGeneration': 3,
        'staleSchedule': false,
      };
    };
    await pump(tester, ScheduleScreen(api: api, aiAccountId: 'ai-1'));
    expect(find.text('一起看晚场电影（第 1 代）'), findsOneWidget);

    await tester.tap(find.byKey(const Key('due-ack-commitment-1-same_day')));
    await tester.pumpAndSettle();
    expect(find.textContaining('提醒回执失败'), findsOneWidget);
    expect(connection.writes.single.$3, {'scheduleGeneration': 1});
    // 超时不等于已确认：第一代提醒仍在。
    expect(find.text('一起看晚场电影（第 1 代）'), findsOneWidget);

    await tester.tap(find.byKey(const Key('due-ack-commitment-1-same_day')));
    await tester.pumpAndSettle();
    // 重试仍带第一代，不用响应里的 currentScheduleGeneration 自动补发。
    expect(connection.writes[1].$3, {'scheduleGeneration': 1});
    // 旧代次回执不在本地消化：第三代提醒仍可见。
    expect(find.text('一起看晚场电影（第 3 代）'), findsOneWidget);

    await tester.tap(find.byKey(const Key('due-ack-commitment-1-same_day')));
    await tester.pumpAndSettle();
    expect(connection.writes[2].$3, {'scheduleGeneration': 3});
    expect(
      find.byKey(const Key('due-reminder-commitment-1-same_day')),
      findsNothing,
    );
  });

  testWidgets('a late reminder acknowledgement after a session change is '
      'discarded', (tester) async {
    final ack = Completer<Map<String, Object?>>();
    connection.getter = (path) {
      if (path.endsWith('/commitments')) {
        return {
          'items': [_commitment()],
        };
      }
      return {
        'items': [
          {
            'commitmentId': 'commitment-1',
            'kind': 'same_day',
            'title': '一起看晚场电影',
            'startsAt': '2026-12-05T02:00:00.000Z',
            'dueAt': '2026-12-05T01:00:00.000Z',
            'overdueSeconds': 60,
            'scheduleGeneration': 2,
          },
        ],
      };
    };
    connection.asyncWriter = (method, path) => ack.future;
    final sessionChanges = ChangeNotifier();
    Object session = Object();
    await pump(
      tester,
      ScheduleScreen(
        api: api,
        aiAccountId: 'ai-1',
        sessionContext: () => session,
        sessionChanges: sessionChanges,
      ),
    );
    int reminderReads() => connection.requests
        .where(
          (request) =>
              request.$1 == 'GET' &&
              request.$2.endsWith('/commitments/reminders'),
        )
        .length;

    await tester.tap(find.byKey(const Key('due-ack-commitment-1-same_day')));
    await tester.pump();
    await tester.pump();
    expect(connection.writes.length, 1);
    expect(connection.writes.single.$3, {'scheduleGeneration': 2});
    expect(reminderReads(), 1);

    // 切号：页面清除日程数据。
    session = Object();
    sessionChanges.notifyListeners();
    await tester.pump();
    expect(find.byKey(const Key('schedule-session-invalid')), findsOneWidget);

    // 迟到的回执结果到达：丢弃，不重载、不写回已清除的页面。
    ack.complete({
      'acknowledged': true,
      'commitmentId': 'commitment-1',
      'kind': 'same_day',
      'scheduleGeneration': 2,
      'currentScheduleGeneration': 2,
      'staleSchedule': false,
    });
    await tester.pumpAndSettle();
    expect(reminderReads(), 1);
    expect(connection.writes.length, 1);
    expect(find.byKey(const Key('schedule-session-invalid')), findsOneWidget);
  });

  testWidgets('inbox lists pending proposals and decides them explicitly', (
    tester,
  ) async {
    connection.getter = (path) => {
      'items': [
        {
          'itemId': 'diary_share:offer-1',
          'type': 'diary_share',
          'title': '她想让你看她写的日记',
          'aiAccountId': 'ai-1',
          'detail': '2026-11-29',
          'expiresAt': '2026-12-06T02:00:00.000Z',
          'createdAt': '2026-11-29T02:00:00.000Z',
          'metadata': {'offerId': 'offer-1', 'day': '2026-11-29'},
        },
      ],
      'counts': {'about_me': 0, 'diary_share': 1, 'commitment_candidate': 0},
    };
    connection.writer = (method, path) {
      expect(method, 'POST');
      expect(
        path,
        '/api/v1/ai-profiles/ai-1/proposal-inbox/diary_share%3Aoffer-1',
      );
      return {'status': 'approved', 'applied': true};
    };
    await pump(
      tester,
      ProposalInboxScreen(api: api, aiAccountId: 'ai-1', aiDisplayName: '小鲸'),
    );
    expect(find.text('提议收件箱 · 小鲸'), findsOneWidget);
    expect(find.byKey(const Key('inbox-counts')), findsOneWidget);
    expect(find.textContaining('待决 1 项'), findsOneWidget);
    expect(
      find.byKey(const Key('inbox-item-diary_share:offer-1')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const Key('inbox-approve-diary_share:offer-1')),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('已同意'), findsOneWidget);
    expect(
      connection.requests,
      contains((
        'POST',
        '/api/v1/ai-profiles/ai-1/proposal-inbox/diary_share%3Aoffer-1',
      )),
    );
  });

  testWidgets('screens show an honest error state and never auto-retry', (
    tester,
  ) async {
    connection.getter = (path) => throw const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
    await pump(tester, AboutMeScreen(api: api, aiAccountId: 'ai-1'));
    expect(find.byKey(const Key('about-me-failed')), findsOneWidget);
    expect(find.byKey(const Key('about-me-retry')), findsOneWidget);
    expect(
      connection.requests
          .where((entry) => entry.$2.endsWith('/about-me'))
          .length,
      1,
    );
    expect(
      connection.requests.length,
      2,
      reason: 'one profile read and one about-me-context read, no auto-retry',
    );
  });
}
