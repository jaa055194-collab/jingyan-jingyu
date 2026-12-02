/// 客户端「记忆与陪伴」访问层测试：严格解析宿主回执、错误映射与离线缓存回退。
///
/// 使用受控 HostConnection，不访问真实网络、不产生任何声音/设备资源。
library;

import 'package:client_flutter/data/companion_cache.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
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
  Map<String, Object?> Function(String method, String path)? writer;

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
    final result = writer?.call(method, path);
    if (result == null) throw StateError('unexpected $method $path');
    return result;
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    throw StateError('unexpected list $method $path');
  }
}

Map<String, Object?> _aboutMeJson({int revision = 2}) => {
  'revision': revision,
  'updatedAt': '2026-11-29T02:00:00.000Z',
  'profile': {
    'addressTerm': '小宝',
    'birthday': '06-15',
    'likes': '热牛奶',
    'taboos': '不要说教',
    'routine': '晚睡',
    'importantDays': [
      {'label': '在一起的第一天', 'date': '11-29', 'calendar': 'gregorian', 'leapMonth': false},
    ],
    'timezoneOffsetMinutes': 480,
  },
};

Map<String, Object?> _commitmentJson({String status = 'confirmed'}) => {
  'id': 'commitment-1',
  'status': status,
  'title': '一起看晚场电影',
  'detail': '她选的片子',
  'quote': null,
  'startsAt': '2026-12-05T02:00:00.000Z',
  'endsAt': null,
  'utcOffsetMinutes': 480,
  'evidenceLevel': 'user_stated',
  'source': 'owner_manual',
  'confidence': 100,
  'decidedAt': '2026-11-29T02:00:00.000Z',
  'completedAt': null,
  'candidateExpiresAt': null,
  'createdAt': '2026-11-29T02:00:00.000Z',
  'reminders': [
    {'kind': 'three_days_before', 'dueAt': '2026-12-02T01:00:00.000Z', 'deliveredAt': null},
    {'kind': 'same_day', 'dueAt': '2026-12-05T01:00:00.000Z', 'deliveredAt': null},
  ],
};

void main() {
  late _FixtureConnection connection;
  late CompanionApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = CompanionApi(connection);
  });

  test('about-me parses the host projection and submits full-profile writes',
      () async {
    connection.getter = (path) => _aboutMeJson();
    final snapshot = await api.aboutMe('ai-1');
    expect(snapshot.revision, 2);
    expect(snapshot.profile.addressTerm, '小宝');
    expect(snapshot.profile.importantDays.single.calendar, 'gregorian');

    connection.writer = (method, path) {
      expect(method, 'PUT');
      expect(path, '/api/v1/ai-profiles/ai-1/about-me');
      return _aboutMeJson(revision: 3);
    };
    final saved = await api.saveAboutMe(
      'ai-1',
      profile: const AboutMeProfile(addressTerm: '宝贝'),
      expectedRevision: 2,
    );
    expect(saved.revision, 3);
    final body = connection.requests.last.$3!;
    expect((body['profile']! as Map)['addressTerm'], '宝贝');
    expect(body['expectedRevision'], 2);
  });

  test('history and rollback parse revisions without exposing snapshots',
      () async {
    connection.getter = (path) => {
      'items': [
        {
          'id': 'history-1',
          'revision': 2,
          'actor': 'owner',
          'fields': ['likes', 'taboos'],
          'reason': '本人修改',
          'createdAt': '2026-11-29T02:00:00.000Z',
        },
      ],
    };
    final history = await api.aboutMeHistory('ai-1');
    expect(history.single.revision, 2);
    expect(history.single.fields, contains('taboos'));

    connection.writer = (method, path) {
      expect(method, 'POST');
      expect(path, '/api/v1/ai-profiles/ai-1/about-me/rollback');
      return _aboutMeJson(revision: 3);
    };
    final rolled = await api.rollbackAboutMe('ai-1', revision: 2);
    expect(rolled.revision, 3);
  });

  test('diary keeps private content out of the client and parses generation',
      () async {
    connection.getter = (path) => {
      'items': [
        {
          'id': 'diary-1',
          'day': '2026-11-29',
          'status': 'written',
          'written': true,
          'visible': false,
          'content': null,
          'skippedReason': null,
          'shareOfferId': 'offer-1',
          'sharePending': true,
          'createdAt': '2026-11-29T15:40:00.000Z',
        },
      ],
    };
    final entries = await api.diary('ai-1');
    expect(entries.single.visible, isFalse);
    expect(entries.single.content, isNull);

    connection.writer = (method, path) {
      expect(method, 'POST');
      expect(path, '/api/v1/ai-profiles/ai-1/diary/generate');
      return {
        'entry': {
          'id': 'diary-2',
          'day': '2026-11-30',
          'status': 'written',
          'written': true,
          'visible': false,
          'content': null,
          'skippedReason': null,
          'shareOfferId': null,
          'sharePending': true,
          'createdAt': '2026-11-30T15:40:00.000Z',
        },
        'duplicate': false,
        'shareOfferId': 'offer-2',
      };
    };
    final result = await api.generateDiary('ai-1', utcOffsetMinutes: 480);
    expect(result.duplicate, isFalse);
    expect(result.shareOfferId, 'offer-2');
  });

  test('a diary payload that leaks private content is rejected', () async {
    connection.getter = (path) => {
      'items': [
        {
          'id': 'diary-1',
          'day': '2026-11-29',
          'status': 'written',
          'written': true,
          'visible': false,
          'content': '不应该出现的正文',
          'skippedReason': null,
          'shareOfferId': null,
          'sharePending': false,
          'createdAt': '2026-11-29T15:40:00.000Z',
        },
      ],
    };
    expect(() => api.diary('ai-1'), throwsFormatException);
  });

  test('modelUnavailable generation maps to HostRequestException', () async {
    connection.writer = (method, path) => throw const HostRequestException(
      Failure(FailureCode.modelUnavailable, '需要模型'),
    );
    await expectLater(
      api.generateDiary('ai-1', utcOffsetMinutes: 480),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.modelUnavailable,
        ),
      ),
    );
  });

  test('commitments, due reminders and acknowledgements parse strictly',
      () async {
    connection.getter = (path) {
      if (path == '/api/v1/ai-profiles/ai-1/commitments') {
        return {'items': [_commitmentJson()]};
      }
      return {
        'items': [
          {
            'commitmentId': 'commitment-1',
            'kind': 'same_day',
            'title': '一起看晚场电影',
            'startsAt': '2026-12-05T02:00:00.000Z',
            'dueAt': '2026-12-05T01:00:00.000Z',
            'overdueSeconds': 120,
          },
        ],
      };
    };
    final commitments = await api.commitments('ai-1');
    expect(commitments.single.reminders.length, 2);
    expect(commitments.single.status, 'confirmed');
    final due = await api.dueReminders('ai-1');
    expect(due.single.kind, 'same_day');
    expect(due.single.overdueSeconds, 120);

    connection.writer = (method, path) {
      expect(method, 'POST');
      expect(
        path,
        '/api/v1/ai-profiles/ai-1/commitments/commitment-1/reminders/same_day',
      );
      return {'acknowledged': true};
    };
    expect(await api.acknowledgeReminder('ai-1', 'commitment-1', 'same_day'), isTrue);
  });

  test('inbox parses counts and decision responses', () async {
    connection.getter = (path) => {
      'items': [
        {
          'itemId': 'about_me:proposal-1',
          'type': 'about_me',
          'title': '她想更新「关于我」档案',
          'aiAccountId': 'ai-1',
          'detail': '她注意到你更喜欢被这样叫',
          'expiresAt': '2026-12-29T02:00:00.000Z',
          'createdAt': '2026-11-29T02:00:00.000Z',
          'metadata': {'proposalId': 'proposal-1', 'fields': ['addressTerm']},
        },
      ],
      'counts': {'about_me': 1, 'diary_share': 0, 'commitment_candidate': 0},
    };
    final inbox = await api.inbox('ai-1');
    expect(inbox.total, 1);
    expect(inbox.items.single.type, InboxItemType.aboutMe);
    expect(inbox.counts[InboxItemType.aboutMe], 1);

    connection.writer = (method, path) {
      expect(method, 'POST');
      expect(
        path,
        '/api/v1/ai-profiles/ai-1/proposal-inbox/about_me%3Aproposal-1',
      );
      return {'status': 'approved', 'applied': true};
    };
    await api.decideInbox('ai-1', 'about_me:proposal-1', decision: 'approve');
  });

  test('offline reads fall back to the last successful host response', () async {
    final persistence = _MemoryPersistence();
    final cache = CompanionCache(persistence);
    connection.getter = (path) => _aboutMeJson();
    final online = CompanionApi(connection, cache: cache);
    final first = await online.aboutMe('ai-1');
    expect(first.revision, 2);
    expect(online.fromCache, isFalse);
    expect(persistence.snapshot, isNotEmpty);

    connection.failUnavailable = true;
    final offline = CompanionApi(connection, cache: cache);
    final fallback = await offline.aboutMe('ai-1');
    expect(fallback.revision, 2);
    expect(offline.fromCache, isTrue);
    expect(offline.cachedAt, isNotNull);

    // Without a cache entry the unavailable failure surfaces honestly.
    final noCache = CompanionApi(connection);
    await expectLater(
      noCache.aboutMe('other-ai'),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.unavailable,
        ),
      ),
    );
  });
}