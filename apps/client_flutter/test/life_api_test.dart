/// 客户端「她的生活」访问层测试：严格解析宿主回执、错误映射与离线缓存回退。
///
/// 使用受控 HostConnection，不访问真实网络、不产生任何声音/设备资源。
library;

import 'package:client_flutter/data/companion_cache.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/life_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';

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
  Map<String, Object?> Function(String path)? getter;
  Map<String, Object?> Function(String method, String path, Map<String, Object?>? body)?
  writer;

  void _check() {
    if (failUnavailable) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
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
    requests.add((method, path, body));
    _check();
    if (method == 'GET') {
      final result = getter?.call(path);
      if (result == null) throw StateError('unexpected GET $path');
      return result;
    }
    final result = writer?.call(method, path, body);
    if (result == null) throw StateError('unexpected $method $path');
    return result;
  }
}

Map<String, Object?> _state({
  String activity = 'reading',
  String location = 'neighborhood',
  String presence = 'available',
  int energy = 66,
}) => {
  'activity': activity,
  'activityLabel': '看书',
  'location': location,
  'locationLabel': '街区',
  'energy': energy,
  'mood': 'calm',
  'moodLabel': '平静',
  'presence': presence,
  'presenceLabel': '在线',
  'focus': 70,
};

Map<String, Object?> _activityItem({String id = 'act-1'}) => {
  'id': id,
  'start': '09:00',
  'end': '10:30',
  'activity': 'reading',
  'place': 'street',
  'note': '在街角的长椅',
};

Map<String, Object?> _lifeJson({
  bool legacy = false,
  String presence = 'available',
  Map<String, Object?>? state,
}) => {
  'aiId': 'ai-1',
  'state': state ?? _state(presence: presence),
  if (!legacy) 'place': {'kind': 'street'},
  if (!legacy) 'activities': [_activityItem()],
  'recent': [
    {
      'id': 'act-1',
      'kind': 'activity',
      'at': '2026-11-30T01:00:00.000Z',
      if (!legacy) 'state': _state(),
    },
    {
      'id': 'gap-1',
      'kind': 'gap',
      'at': '2026-11-29T22:00:00.000Z',
      'gapStart': '2026-11-29T21:00:00.000Z',
    },
  ],
  'policy': {
    'heartbeatSeconds': 60,
    'offlinePausesLife': true,
    'offlineWritesOneGap': true,
  },
};

Map<String, Object?> _planJson() => {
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
      'place': 'street',
      'note': null,
    },
  ],
  'smallThings': [
    {
      'id': 'small-1',
      'text': '楼下的猫又来了',
      'at': '2026-11-30T00:30:00.000Z',
    },
    '快递到了',
  ],
  'hobbies': [
    {'name': '养多肉', 'unit': '株', 'progress': 6},
    {'name': '读小说', 'unit': '章', 'progress': 12},
  ],
  'followups': [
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
  });

  test('life parses the extended projection and keeps the legacy fields', () async {
    connection.getter = (path) => _lifeJson();
    final snapshot = await api.read('ai-1');

    expect(snapshot.aiId, 'ai-1');
    expect(snapshot.state!.activity, 'reading');
    expect(snapshot.state!.activityLabel, '看书');
    expect(snapshot.state!.presence, LifePresence.available);
    expect(snapshot.state!.presenceLabel, '在线');
    expect(snapshot.state!.energy, 66);
    expect(snapshot.state!.focus, 70);
    expect(snapshot.place!.kind, LifePlaceKind.street);
    expect(snapshot.place!.spaceId, isNull);
    expect(snapshot.activities.single.activity, 'reading');
    expect(snapshot.activities.single.place, LifePlaceKind.street);
    expect(snapshot.activities.single.startLabel, '09:00');
    expect(snapshot.activities.single.endLabel, '10:30');
    // No activityId in this projection: no detail can be requested, and the
    // client never guesses one from the heartbeat log.
    expect(snapshot.activityId, isNull);
    expect(snapshot.recent.first.kind, 'activity');
    expect(snapshot.recent.last.gapStart, isNotNull);
    expect(snapshot.policy!.offlinePausesLife, isTrue);
    expect(connection.requests.single.$2, '/api/v1/ai-profiles/ai-1/life');
  });

  test('life keeps working with the legacy response without place and activities', () async {
    connection.getter = (path) => _lifeJson(legacy: true);
    final snapshot = await api.read('ai-1');
    expect(snapshot.place, isNull);
    expect(snapshot.activities, isEmpty);
    expect(snapshot.activityId, isNull);
  });

  test('life exposes an explicit activityId and rejects it when malformed', () async {
    connection.getter = (path) => {..._lifeJson(), 'activityId': 'act-9'};
    expect((await api.read('ai-1')).activityId, 'act-9');

    connection.getter = (path) => {..._lifeJson(), 'activityId': 9};
    await expectLater(api.read('ai-1'), throwsFormatException);
  });

  test('life rejects unknown states, places and out-of-range values', () async {
    connection.getter = (path) => _lifeJson(presence: 'sleeping');
    await expectLater(api.read('ai-1'), throwsFormatException);

    connection.getter = (path) => _lifeJson(state: _state(energy: 101));
    await expectLater(api.read('ai-1'), throwsFormatException);

    connection.getter = (path) => {
      ..._lifeJson(),
      'place': {'kind': 'moon'},
    };
    await expectLater(api.read('ai-1'), throwsFormatException);

    connection.getter = (path) => {..._lifeJson(), 'place': {'spaceId': 'alice'}};
    await expectLater(api.read('ai-1'), throwsFormatException);
  });

  test('life rejects a projection for another AI', () async {
    connection.getter = (path) => {..._lifeJson(), 'aiId': 'ai-2'};
    await expectLater(api.read('ai-1'), throwsFormatException);
  });

  test('plan parses the schedule, small things, hobbies and follow-ups', () async {
    connection.getter = (path) => _planJson();
    final plan = await api.readPlan('ai-1');

    expect(plan.day, '2026-11-30');
    expect(plan.generatedAt, isNotNull);
    expect(plan.items, hasLength(2));
    expect(plan.items.first.startLabel, '08:00');
    expect(plan.items.first.endMinutes, 8 * 60 + 30);
    expect(plan.items.first.activity, 'waking');
    expect(plan.items.first.place, LifePlaceKind.home);
    expect(plan.items.last.note, isNull);
    expect([for (final thing in plan.smallThings) thing.text], [
      '楼下的猫又来了',
      '快递到了',
    ]);
    expect(plan.hobbies.first.name, '养多肉');
    expect(plan.hobbies.first.progress, 6);
    expect(plan.followups.single.what, '问问考试结果');
    expect(plan.followups.single.dueAt.toUtc(), DateTime.utc(2026, 12, 1, 2));
    expect(connection.requests.single.$2, '/api/v1/ai-profiles/ai-1/life/plan');
  });

  test('plan accepts 24:00 as the end of the day and rejects loose times', () async {
    connection.getter = (path) => {
      ..._planJson(),
      'items': [
        {
          'start': '23:00',
          'end': '24:00',
          'activity': 'sleeping',
          'place': 'home',
          'note': '',
        },
      ],
    };
    final plan = await api.readPlan('ai-1');
    expect(plan.items.single.startMinutes, 23 * 60);
    expect(plan.items.single.endMinutes, 1440);
    expect(plan.items.single.endLabel, '24:00');
    expect(plan.items.single.note, isNull);

    connection.getter = (path) => {
      ..._planJson(),
      'items': [
        {
          'start': '8:00',
          'end': '08:30',
          'activity': 'waking',
          'place': 'home',
          'note': null,
        },
      ],
    };
    await expectLater(api.readPlan('ai-1'), throwsFormatException);

    connection.getter = (path) => {
      ..._planJson(),
      'items': [
        {
          'start': '2026-11-30T08:00:00.000+08:00',
          'end': '2026-11-30T08:30:00.000+08:00',
          'activity': 'waking',
          'place': 'home',
          'note': null,
        },
      ],
    };
    await expectLater(api.readPlan('ai-1'), throwsFormatException);
  });

  test('plan rejects invalid hobbies, follow-ups and activity names', () async {
    connection.getter = (path) => {
      ..._planJson(),
      'hobbies': [
        {'name': '养多肉', 'unit': '株', 'progress': -1},
      ],
    };
    await expectLater(api.readPlan('ai-1'), throwsFormatException);

    connection.getter = (path) => {
      ..._planJson(),
      'followups': [
        {'id': 'f-1', 'what': '问问考试结果'},
      ],
    };
    await expectLater(api.readPlan('ai-1'), throwsFormatException);

    connection.getter = (path) => {
      ..._planJson(),
      'items': [
        {
          'start': '08:00',
          'end': '08:30',
          'activity': '',
          'place': 'home',
          'note': null,
        },
      ],
    };
    await expectLater(api.readPlan('ai-1'), throwsFormatException);
  });

  test('detail is an explicit POST and echoes the activity id', () async {
    connection.writer = (method, path, body) {
      expect(method, 'POST');
      expect(path, '/api/v1/ai-profiles/ai-1/life/detail');
      expect(body, {'activityId': 'act-1'});
      return {
        'activityId': 'act-1',
        'detail': '她坐在街角的长椅上，膝盖上摊着一本旧书。',
      };
    };
    final detail = await api.detail('ai-1', 'act-1');
    expect(detail.activityId, 'act-1');
    expect(detail.detail, contains('旧书'));
  });

  test('detail rejects a mismatched activity id and empty text', () async {
    connection.writer = (method, path, body) => {
      'activityId': 'act-2',
      'detail': '别人的细节',
    };
    await expectLater(api.detail('ai-1', 'act-1'), throwsFormatException);

    connection.writer = (method, path, body) => {
      'activityId': 'act-1',
      'detail': '   ',
    };
    await expectLater(api.detail('ai-1', 'act-1'), throwsFormatException);
  });

  test('unreachable reads fall back to the last successful cached response', () async {
    final persistence = _MemoryPersistence();
    final cached = LifeApi(connection, cache: CompanionCache(persistence));
    connection.getter = (path) => _lifeJson();
    final fresh = await cached.read('ai-1');
    expect(cached.fromCache, isFalse);
    expect(fresh.place!.kind, LifePlaceKind.street);

    connection.failUnavailable = true;
    final offline = await cached.read('ai-1');
    expect(cached.fromCache, isTrue);
    expect(cached.cachedAt, isNotNull);
    expect(offline.state!.activityLabel, '看书');
    expect(offline.place!.kind, LifePlaceKind.street);

    connection.getter = (path) => _planJson();
    connection.failUnavailable = false;
    await cached.readPlan('ai-1');
    connection.failUnavailable = true;
    final offlinePlan = await cached.readPlan('ai-1');
    expect(cached.fromCache, isTrue);
    expect(offlinePlan.items, hasLength(2));
  });

  test('unreachable reads without a cache keep the unavailable failure', () async {
    connection.failUnavailable = true;
    await expectLater(
      api.read('ai-1'),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.unavailable,
        ),
      ),
    );
  });

  test('a malformed success is not replaced by old cache', () async {
    final persistence = _MemoryPersistence();
    final cached = LifeApi(connection, cache: CompanionCache(persistence));
    connection.getter = (path) => _lifeJson();
    await cached.read('ai-1');

    connection.getter = (path) => {..._lifeJson(), 'place': {'kind': 'moon'}};
    await expectLater(cached.read('ai-1'), throwsFormatException);
    expect(cached.fromCache, isFalse);
  });

  test('invalid AI ids never reach the host', () async {
    await expectLater(api.read('not an id'), throwsFormatException);
    await expectLater(api.readPlan(''), throwsFormatException);
    await expectLater(api.detail('ai-1', ''), throwsFormatException);
    expect(connection.requests, isEmpty);
  });
}