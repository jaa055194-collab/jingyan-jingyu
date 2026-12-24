/// 客户端「记忆与陪伴」访问层测试：严格解析宿主回执、错误映射与离线缓存回退。
///
/// 使用受控 HostConnection，不访问真实网络、不产生任何声音/设备资源。
library;

import 'dart:convert';

import 'package:client_flutter/data/companion_cache.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:crypto/crypto.dart' as crypto;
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
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) => request('GET', path);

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
      {
        'label': '在一起的第一天',
        'date': '11-29',
        'calendar': 'gregorian',
        'leapMonth': false,
      },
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
    {
      'kind': 'three_days_before',
      'dueAt': '2026-12-02T01:00:00.000Z',
      'deliveredAt': null,
    },
    {
      'kind': 'same_day',
      'dueAt': '2026-12-05T01:00:00.000Z',
      'deliveredAt': null,
    },
  ],
};

/// 约定详情：给第 [index] 条提醒位点带上 `scheduleGeneration`（[scheduleGeneration]
/// 传什么就下发什么，便于验证合法值与协议错误）。
Map<String, Object?> _commitmentJsonWithReminderGeneration({
  required int index,
  required Object? scheduleGeneration,
}) {
  final json = _commitmentJson();
  final reminders = (json['reminders']! as List).cast<Map<String, Object?>>();
  json['reminders'] = <Map<String, Object?>>[
    for (var i = 0; i < reminders.length; i++)
      if (i == index)
        <String, Object?>{
          ...reminders[i],
          'scheduleGeneration': scheduleGeneration,
        }
      else
        reminders[i],
  ];
  return json;
}

void main() {
  late _FixtureConnection connection;
  late CompanionApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = CompanionApi(connection);
  });

  test(
    'about-me parses the host projection and submits full-profile writes',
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
    },
  );

  test(
    'history and rollback parse revisions without exposing snapshots',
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
    },
  );

  test(
    'diary keeps private content out of the client and parses generation',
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
            'attachmentId': null,
            'generationId': null,
            'generated': false,
            'generatedLabel': null,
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
            'attachmentId': null,
            'generationId': null,
            'generated': false,
            'generatedLabel': null,
            'createdAt': '2026-11-30T15:40:00.000Z',
          },
          'duplicate': false,
          'shareOfferId': 'offer-2',
        };
      };
      final result = await api.generateDiary('ai-1', utcOffsetMinutes: 480);
      expect(result.duplicate, isFalse);
      expect(result.shareOfferId, 'offer-2');
    },
  );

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
          'attachmentId': null,
          'generationId': null,
          'generated': false,
          'generatedLabel': null,
          'createdAt': '2026-11-29T15:40:00.000Z',
        },
      ],
    };
    expect(() => api.diary('ai-1'), throwsFormatException);
  });

  test(
    'visible diary parses illustration metadata and fetches verified bytes',
    () async {
      final bytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y5q2gAAAABJRU5ErkJggg==',
      );
      connection.getter = (path) {
        if (path.endsWith('/diary')) {
          return {
            'items': [
              {
                'id': 'diary-1',
                'day': '2026-12-07',
                'status': 'written',
                'written': true,
                'visible': true,
                'content': '今天的日记',
                'skippedReason': null,
                'shareOfferId': null,
                'sharePending': false,
                'attachmentId': 'attachment-1',
                'generationId': 'generation-1',
                'generated': true,
                'generatedLabel': '生成',
                'createdAt': '2026-12-07T15:40:00.000Z',
              },
            ],
          };
        }
        return {
          'mime': 'image/png',
          'size': bytes.length,
          'sha256': crypto.sha256.convert(bytes).toString(),
          'dataBase64': base64Encode(bytes),
        };
      };
      final entry = (await api.diary('ai-1')).single;
      expect(entry.attachmentId, 'attachment-1');
      expect(entry.generationId, 'generation-1');
      expect(entry.generated, isTrue);
      expect(entry.generatedLabel, '生成');
      final image = await api.readDiaryIllustration(
        'ai-1',
        entry.generationId!,
      );
      expect(image.bytes, bytes);
      expect(
        connection.requests.last.$2,
        '/api/v1/ai-profiles/ai-1/image-generations/generation-1/attachment',
      );
    },
  );

  test('diary missing illustration keys is rejected', () async {
    connection.getter = (_) => {
      'items': [
        {
          'id': 'diary-1',
          'day': '2026-12-07',
          'status': 'written',
          'written': true,
          'visible': true,
          'content': '今天的日记',
          'skippedReason': null,
          'shareOfferId': null,
          'sharePending': false,
          'createdAt': '2026-12-07T15:40:00.000Z',
        },
      ],
    };
    await expectLater(api.diary('ai-1'), throwsFormatException);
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

  test('commitments, due reminders and acknowledgements parse strictly', () async {
    connection.getter = (path) {
      if (path == '/api/v1/ai-profiles/ai-1/commitments') {
        return {
          'items': [_commitmentJson()],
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
            'overdueSeconds': 120,
          },
        ],
      };
    };
    final commitments = await api.commitments('ai-1');
    expect(commitments.single.reminders.length, 2);
    expect(commitments.single.status, 'confirmed');
    // 旧宿主不在约定详情里下发排期代次：提醒位点保持 null（字段缺失）。
    expect(
      commitments.single.reminders.every(
        (reminder) => reminder.scheduleGeneration == null,
      ),
      isTrue,
    );
    final due = await api.dueReminders('ai-1');
    expect(due.single.kind, 'same_day');
    expect(due.single.overdueSeconds, 120);
    // 旧宿主不下发排期代次：保持 null，回执沿用空对象。
    expect(due.single.scheduleGeneration, isNull);

    connection.writer = (method, path) {
      expect(method, 'POST');
      expect(
        path,
        '/api/v1/ai-profiles/ai-1/commitments/commitment-1/reminders/same_day',
      );
      return {'acknowledged': true};
    };
    final legacyAck = await api.acknowledgeReminder(
      'ai-1',
      'commitment-1',
      'same_day',
    );
    expect(legacyAck.acknowledged, isTrue);
    expect(legacyAck.stale, isFalse);
    expect(legacyAck.currentScheduleGeneration, isNull);
    expect(connection.requests.last.$3, isEmpty);
  });

  test(
    'reminder acknowledgement echoes the displayed schedule generation',
    () async {
      connection.getter = (path) {
        if (path == '/api/v1/ai-profiles/ai-1/commitments') {
          return {
            'items': [
              _commitmentJsonWithReminderGeneration(
                index: 1,
                scheduleGeneration: 3,
              ),
            ],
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
              'overdueSeconds': 120,
              'scheduleGeneration': 3,
            },
          ],
        };
      };
      final commitments = await api.commitments('ai-1');
      expect(commitments.single.reminders[0].scheduleGeneration, isNull);
      expect(commitments.single.reminders[1].scheduleGeneration, 3);
      final due = await api.dueReminders('ai-1');
      expect(due.single.scheduleGeneration, 3);

      connection.writer = (method, path) => {
        'acknowledged': false,
        'commitmentId': 'commitment-1',
        'kind': 'same_day',
        'scheduleGeneration': 3,
        'currentScheduleGeneration': 4,
        'staleSchedule': true,
      };
      // 旧代次回执：宿主保持新提醒待展示，客户端不抛错、不做本地确认。
      final stale = await api.acknowledgeReminder(
        'ai-1',
        'commitment-1',
        'same_day',
        scheduleGeneration: due.single.scheduleGeneration,
      );
      expect(stale.acknowledged, isFalse);
      expect(stale.staleSchedule, isTrue);
      expect(stale.scheduleGenerationRequired, isFalse);
      expect(stale.stale, isTrue);
      expect(stale.currentScheduleGeneration, 4);
      expect(connection.requests.last.$3, {'scheduleGeneration': 3});

      // 重试用户仍看到的那条提醒：请求仍带原代次，不用响应里的当前代次自动补发。
      final retry = await api.acknowledgeReminder(
        'ai-1',
        'commitment-1',
        'same_day',
        scheduleGeneration: due.single.scheduleGeneration,
      );
      expect(retry.staleSchedule, isTrue);
      expect(connection.requests.last.$3, {'scheduleGeneration': 3});

      // 重新加载后用户点的是当前代次的提醒：带当前代次才确认成功。
      connection.writer = (method, path) => {
        'acknowledged': true,
        'commitmentId': 'commitment-1',
        'kind': 'same_day',
        'scheduleGeneration': 4,
        'currentScheduleGeneration': 4,
        'staleSchedule': false,
      };
      final current = await api.acknowledgeReminder(
        'ai-1',
        'commitment-1',
        'same_day',
        scheduleGeneration: 4,
      );
      expect(current.acknowledged, isTrue);
      expect(current.stale, isFalse);
      expect(connection.requests.last.$3, {'scheduleGeneration': 4});
    },
  );

  test('a generation-less acknowledgement on a rescheduled commitment '
      'reports the required flag', () async {
    connection.writer = (method, path) => {
      'acknowledged': false,
      'commitmentId': 'commitment-1',
      'kind': 'same_day',
      'scheduleGeneration': null,
      'currentScheduleGeneration': 2,
      'staleSchedule': false,
      'scheduleGenerationRequired': true,
    };
    final result = await api.acknowledgeReminder(
      'ai-1',
      'commitment-1',
      'same_day',
    );
    expect(result.acknowledged, isFalse);
    expect(result.scheduleGenerationRequired, isTrue);
    expect(result.stale, isTrue);
    expect(connection.requests.last.$3, isEmpty);
  });

  test('due reminders reject a malformed schedule generation', () async {
    connection.getter = (path) => {
      'items': [
        {
          'commitmentId': 'commitment-1',
          'kind': 'same_day',
          'title': '一起看晚场电影',
          'startsAt': '2026-12-05T02:00:00.000Z',
          'dueAt': '2026-12-05T01:00:00.000Z',
          'overdueSeconds': 120,
          'scheduleGeneration': 0,
        },
      ],
    };
    await expectLater(
      api.dueReminders('ai-1'),
      throwsA(isA<FormatException>()),
    );
  });

  test('commitment reminders reject a malformed schedule generation', () async {
    connection.getter = (path) => {
      'items': [
        _commitmentJsonWithReminderGeneration(
          index: 0,
          scheduleGeneration: '3',
        ),
      ],
    };
    await expectLater(api.commitments('ai-1'), throwsA(isA<FormatException>()));
  });

  test('reminder acknowledgement rejects malformed verdict flags', () async {
    connection.writer = (method, path) => {
      'acknowledged': false,
      'staleSchedule': 'yes',
    };
    await expectLater(
      api.acknowledgeReminder('ai-1', 'commitment-1', 'same_day'),
      throwsA(isA<FormatException>()),
    );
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
          'metadata': {
            'proposalId': 'proposal-1',
            'fields': ['addressTerm'],
          },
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

  test(
    'inbox parses image approval metadata for its preview and decision',
    () async {
      connection.getter = (_) => {
        'items': [
          {
            'itemId': 'image_approval:approval-1',
            'type': 'image_approval',
            'title': '她想给今天的日记配一张图',
            'aiAccountId': 'ai-1',
            'detail': null,
            'expiresAt': '2026-12-29T02:00:00.000Z',
            'createdAt': '2026-12-07T02:00:00.000Z',
            'metadata': {
              'generationId': 'generation-1',
              'scene': 'diary_illustration',
              'targetKind': 'diary',
              'targetId': 'diary-1',
              'attachmentId': 'attachment-1',
            },
          },
        ],
        'counts': {'image_approval': 1},
      };
      final inbox = await api.inbox('ai-1');
      final item = inbox.items.single;
      expect(item.type, InboxItemType.imageApproval);
      expect(item.imageGenerationId, 'generation-1');
      expect(item.imageTargetKind, 'diary');
      expect(item.imageTargetId, 'diary-1');
      expect(item.imageAttachmentId, 'attachment-1');
      expect(inbox.counts[InboxItemType.imageApproval], 1);
    },
  );

  test('image approval without a generation id is rejected', () async {
    connection.getter = (_) => {
      'items': [
        {
          'itemId': 'image_approval:approval-1',
          'type': 'image_approval',
          'title': '她想给今天的日记配一张图',
          'createdAt': '2026-12-07T02:00:00.000Z',
          'metadata': {'scene': 'diary_illustration'},
        },
      ],
      'counts': {'image_approval': 1},
    };
    await expectLater(api.inbox('ai-1'), throwsFormatException);
  });

  test(
    'offline reads fall back to the last successful host response',
    () async {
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
    },
  );
}
