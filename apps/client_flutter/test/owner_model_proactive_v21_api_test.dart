import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _ai = 'profile-a';
const _settingsPath = '/api/v1/ai-profiles/profile-a/owner-model-proactive';
const _historyPath =
    '/api/v1/ai-profiles/profile-a/owner-model-proactive/history';
const _revertPath = '/api/v1/ai-profiles/profile-a/owner-model-proactive/revert';

Map<String, Object?> settingsJson({
  int revision = 0,
  bool enabled = false,
  int localMinute = 540,
  int? offsetMinutes,
  int quietStartMinute = 1380,
  int quietEndMinute = 480,
  int intervalMinutes = 1440,
  bool globalBlocked = false,
  int globalRevision = 0,
  String? socialLevel = 'L3',
  int? chatRevision = 1,
  bool budgetReady = true,
  String? lastSentAt,
  String? actor,
  String? changedAt,
  String? reason,
}) => {
  'revision': revision,
  'enabled': enabled,
  'localMinute': localMinute,
  'offsetMinutes': offsetMinutes,
  'quietStartMinute': quietStartMinute,
  'quietEndMinute': quietEndMinute,
  'intervalMinutes': intervalMinutes,
  'globalBlocked': globalBlocked,
  'globalRevision': globalRevision,
  'socialLevel': socialLevel,
  'chatRevision': chatRevision,
  'budgetReady': budgetReady,
  'lastSentAt': lastSentAt,
  'actor': actor,
  'changedAt': changedAt,
  'reason': reason,
};

Map<String, Object?> historyRow({
  int revision = 1,
  String actor = 'self',
  String changedAt = '2026-11-30T02:00:00.000Z',
  String reason = '她觉得自己最近话太少，调早了时间',
  Map<String, Object?> before = const {
    'enabled': true,
    'localMinute': 600,
    'quietStartMinute': 1380,
    'quietEndMinute': 480,
    'intervalMinutes': 1440,
  },
  Map<String, Object?> after = const {
    'enabled': true,
    'localMinute': 540,
    'quietStartMinute': 1380,
    'quietEndMinute': 480,
    'intervalMinutes': 120,
  },
}) => {
  'revision': revision,
  'actor': actor,
  'changedAt': changedAt,
  'reason': reason,
  'before': before,
  'after': after,
};

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://proactive.invalid'), 'synthetic');

  final calls = <(String method, String path, Map<String, Object?>? body)>[];
  Map<String, Object?> response = settingsJson();

  /// Queued responses, consumed in order before falling back to [response].
  /// Lets one test script a write receipt followed by a fresh read.
  final responses = <Map<String, Object?>>[];
  int status = 200;

  Never _throwHttp(int code) => throw HostRequestException(
    Failure(
      switch (code) {
        400 => FailureCode.invalidArgument,
        401 => FailureCode.unauthenticated,
        403 => FailureCode.forbidden,
        404 => FailureCode.notFound,
        409 => FailureCode.conflict,
        _ => FailureCode.unavailable,
      },
      'synthetic',
    ),
  );

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method, path, body));
    expect(retryAuthentication, isFalse);
    if (status != 200) _throwHttp(status);
    if (responses.isNotEmpty) return responses.removeAt(0);
    return response;
  }
}

void main() {
  late _FakeConnection host;
  late OwnerModelProactiveApi api;
  setUp(() {
    host = _FakeConnection();
    api = OwnerModelProactiveApi(host);
  });
  tearDown(() async {
    await host.close();
  });

  test('settings accepts optional actor, changedAt and reason from v2.1 host',
      () async {
    host.response = settingsJson(
      revision: 4,
      actor: 'self',
      changedAt: '2026-11-30T02:00:00.000Z',
      reason: '她改早了每日时间',
    );
    final result = await api.readSettings(_ai);
    final state = (result as ProactiveSettingsLoaded).state;
    expect(state.actor, ProactiveActor.self);
    expect(state.changedAt!.toIso8601String(), '2026-11-30T02:00:00.000Z');
    expect(state.reason, '她改早了每日时间');
    expect(host.calls.single.$2, _settingsPath);
  });

  test('old host settings without source fields still parse', () async {
    host.response = settingsJson(revision: 1, enabled: false);
    final result = await api.readSettings(_ai);
    final state = (result as ProactiveSettingsLoaded).state;
    expect(state.actor, isNull);
    expect(state.changedAt, isNull);
    expect(state.reason, isNull);
  });

  test('malformed optional source fields fail closed', () async {
    for (final invalid in [
      settingsJson(actor: 'someone', changedAt: '2026-11-30T02:00:00.000Z'),
      settingsJson(actor: 'self'),
      settingsJson(actor: 'self', changedAt: 'not-a-date'),
      settingsJson(
        actor: 'self',
        changedAt: '2026-11-30T02:00:00.000Z',
        reason: List.filled(2001, 'x').join(),
      ),
    ]) {
      host.response = invalid;
      expect(await api.readSettings(_ai), isA<ProactiveUnavailable>());
    }
  });

  test('history lists actor, time, reason and before/after snapshots', () async {
    host.response = {
      'items': [
        historyRow(),
        historyRow(revision: 2, actor: 'owner', reason: '主人调回每天一次'),
      ],
    };
    final result = await api.readHistory(_ai, limit: 10);
    expect(result, isA<ProactiveHistoryLoaded>());
    final page = (result as ProactiveHistoryLoaded).page;
    expect(page.items, hasLength(2));
    expect(page.items.first.actor, ProactiveActor.self);
    expect(page.items.first.reason, contains('话太少'));
    expect(page.items.first.before['localMinute'], 600);
    expect(page.items.first.after['localMinute'], 540);
    expect(page.items.last.actor, ProactiveActor.owner);
    expect(host.calls.single.$1, 'GET');
    expect(host.calls.single.$2, _historyPath);
    expect(host.calls.single.$3, isNull);
  });

  test('malformed history pages fail closed', () async {
    for (final invalid in <Map<String, Object?>>[
      {},
      {'items': 'no'},
      {
        'items': [historyRow()..remove('reason')],
      },
      {
        'items': [historyRow(actor: 'robot')],
      },
      {
        'items': [historyRow(changedAt: 'yesterday')],
      },
      {
        'items': [historyRow(revision: 0)],
      },
      {
        'items': [historyRow()..['before'] = 'not-a-map'],
      },
    ]) {
      host.response = invalid;
      expect(await api.readHistory(_ai), isA<ProactiveUnavailable>());
    }
  });

  test('revert validates the receipt then returns the fresh settings',
      () async {
    // The host revert receipt is a history-style record with only the
    // schedule fields; the full view comes from the follow-up GET.
    host.responses
      ..add({
        'revision': 5,
        'localMinute': 540,
        'offsetMinutes': null,
        'quietStartMinute': 1380,
        'quietEndMinute': 480,
        'intervalMinutes': 1440,
        'dailyLimit': 3,
        'actor': 'owner',
        'changedAt': '2026-11-30T03:00:00.000Z',
        'reason': '一键改回',
      })
      ..add(
        settingsJson(
          revision: 5,
          actor: 'owner',
          changedAt: '2026-11-30T03:00:00.000Z',
          reason: '一键改回',
        ),
      );
    final current = OwnerModelProactiveSettings.fromJson(
      _ai,
      settingsJson(revision: 4),
    );
    final result = await api.revert(_ai, current: current, targetRevision: 2);
    expect(result, isA<ProactiveSettingsReverted>());
    expect((result as ProactiveSettingsReverted).state.revision, 5);
    expect(host.calls, hasLength(2));
    expect(host.calls[0].$1, 'POST');
    expect(host.calls[0].$2, _revertPath);
    expect(host.calls[0].$3, {
      'targetRevision': 2,
      'expectedRevision': 4,
    });
    expect(host.calls[1].$1, 'GET');
    expect(host.calls[1].$2, _settingsPath);
  });

  test('revert preflight and conflict mapping', () async {
    final current = OwnerModelProactiveSettings.fromJson(
      _ai,
      settingsJson(revision: 4),
    );
    for (final target in [0, 4, 9]) {
      final result = await api.revert(_ai, current: current, targetRevision: target);
      expect((result as ProactiveUnavailable).problem, ProactiveProblem.refused);
    }
    expect(host.calls, isEmpty);

    host.status = 409;
    final conflict = await api.revert(_ai, current: current, targetRevision: 2);
    expect((conflict as ProactiveUnavailable).problem, ProactiveProblem.conflict);
  });

  test('revert receipt must advance the revision', () async {
    final current = OwnerModelProactiveSettings.fromJson(
      _ai,
      settingsJson(revision: 4),
    );
    host.response = settingsJson(revision: 4);
    final result = await api.revert(_ai, current: current, targetRevision: 2);
    expect((result as ProactiveUnavailable).problem, ProactiveProblem.unknown);
  });
}
