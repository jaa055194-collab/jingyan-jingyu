/// [OfflineMomentsRepository] 单元测试：加密 section 缓存、离线 feed、发布/删除
/// 队列、幂等 flush、上限与坏数据容忍/失败关闭。
///
/// 使用内存 [ClientPersistence] fake（写入时做一次 JSON 往返，等价于真实
/// vault 的 JSON 快照）与脚本化 `MomentsApi` fake，不访问网络、不启动音频。
library;

import 'dart:convert';

import 'package:client_flutter/features/moments/moments_offline.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';

class _MemoryPersistence implements ClientPersistence {
  String? encoded;

  @override
  Future<Map<String, Object?>?> read() async {
    final raw = encoded;
    if (raw == null) return null;
    return (jsonDecode(raw) as Map).cast<String, Object?>();
  }

  @override
  Future<void> write(Map<String, Object?> value) async {
    encoded = jsonEncode(value);
  }
}

class _CreateCall {
  const _CreateCall({
    required this.text,
    required this.visibility,
    required this.topics,
    required this.clientMomentId,
  });

  final String text;
  final MomentVisibility visibility;
  final List<String> topics;
  final String? clientMomentId;
}

class _FakeMomentsApi extends MomentsApi {
  _FakeMomentsApi()
    : super(HostConnection(Uri.parse('http://fixture.invalid'), 'fixture'));

  MomentFeed listFeed = const MomentFeed(
    moments: <Moment>[],
    hasMore: false,
    nextAfterSeq: null,
  );
  final List<Object?> listFailures = <Object?>[];
  final List<_CreateCall> createCalls = <_CreateCall>[];
  final List<Object?> createFailures = <Object?>[];
  final List<String> deleteCalls = <String>[];
  final List<Object?> deleteFailures = <Object?>[];
  Moment? nextCreated;

  @override
  Future<MomentFeed> list({
    int? afterSeq,
    int limit = 20,
    String? topic,
  }) async {
    if (listFailures.isNotEmpty) throw listFailures.removeAt(0)!;
    return listFeed;
  }

  @override
  Future<Moment> create({
    required String text,
    required MomentVisibility visibility,
    List<String> topics = const [],
    String? clientMomentId,
  }) async {
    createCalls.add(
      _CreateCall(
        text: text,
        visibility: visibility,
        topics: topics,
        clientMomentId: clientMomentId,
      ),
    );
    if (createFailures.isNotEmpty) throw createFailures.removeAt(0)!;
    final explicit = nextCreated;
    if (explicit != null) {
      nextCreated = null;
      return explicit;
    }
    return moment(
      id: 'server-${createCalls.length}',
      text: text,
      visibility: visibility,
      topics: topics,
      seq: createCalls.length,
    );
  }

  @override
  Future<void> delete(String momentId) async {
    deleteCalls.add(momentId);
    if (deleteFailures.isNotEmpty) throw deleteFailures.removeAt(0)!;
  }

  @override
  Future<MomentLikeState> like(String momentId) async =>
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '离线'),
      );

  @override
  Future<MomentLikeState> unlike(String momentId) async =>
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '离线'),
      );

  @override
  Future<List<MomentComment>> listComments(String momentId) async =>
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '离线'),
      );

  @override
  Future<MomentComment> addComment(String momentId, String text) async =>
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '离线'),
      );

  @override
  Future<void> deleteComment(String momentId, String commentId) async =>
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '离线'),
      );
}

Moment moment({
  String id = 'server-1',
  String authorId = 'owner',
  String authorName = '我',
  MomentVisibility visibility = MomentVisibility.friends,
  String text = '正文',
  List<String> topics = const [],
  int seq = 1,
  DateTime? createdAt,
  int likeCount = 0,
  int commentCount = 0,
  bool likedByMe = false,
}) => Moment(
  id: id,
  authorId: authorId,
  authorName: authorName,
  visibility: visibility,
  text: text,
  topics: topics,
  seq: seq,
  createdAt: createdAt ?? DateTime.utc(2026, 11, 20, 8),
  likeCount: likeCount,
  commentCount: commentCount,
  likedByMe: likedByMe,
);

MomentFeed feed(List<Moment> moments) =>
    MomentFeed(moments: moments, hasMore: false, nextAfterSeq: null);

HostRequestException unavailable() =>
    const HostRequestException(Failure(FailureCode.unavailable, '宿主暂不可用'));

Map<String, Object?> _encodedSection(_MemoryPersistence storage) {
  final snapshot = (jsonDecode(storage.encoded!) as Map).cast<String, Object?>();
  return (snapshot[offlineMomentsSection] as Map).cast<String, Object?>();
}

String _sectionJson(Map<String, Object?> section) =>
    jsonEncode({offlineMomentsSection: section});

List<Map<String, Object?>> _encodedList(
  _MemoryPersistence storage,
  String key,
) => [
  for (final item in (_encodedSection(storage)[key] as List?) ?? const [])
    (item as Map).cast<String, Object?>(),
];

void main() {
  late _MemoryPersistence storage;
  late _FakeMomentsApi api;
  var online = true;

  OfflineMomentsRepository repository() => OfflineMomentsRepository(
    storage: storage,
    ownerId: 'owner',
    api: () => api,
    isOnline: () => online,
    ownerDisplayName: '我',
  );

  setUp(() {
    storage = _MemoryPersistence();
    api = _FakeMomentsApi();
    online = true;
  });

  group('online feed caching', () {
    test('only own rows are cached and never a friend id or text', () async {
      api.listFeed = feed([
        moment(id: 'mine-1', text: '自己的动态', seq: 2),
        moment(
          id: 'peer-1',
          authorId: 'peer',
          authorName: '好友',
          text: '好友的秘密',
          seq: 1,
        ),
      ]);
      final repo = repository();
      final result = await repo.loadFeed();
      expect(result.moments.map((row) => row.id), ['mine-1', 'peer-1']);
      expect(repo.offline, isFalse);
      expect(repo.cachedAt, isNotNull);

      final encoded = storage.encoded!;
      expect(encoded, contains('自己的动态'));
      expect(encoded, isNot(contains('好友的秘密')));
      expect(encoded, isNot(contains('peer-1')));
      expect(encoded, isNot(contains('peer')));

      final cached = _encodedList(storage, 'moments');
      expect(cached, hasLength(1));
      expect(cached.single['authorId'], 'owner');
      expect(cached.single['serverId'], 'mine-1');
      expect(cached.single['pending'], isFalse);
      expect(_encodedSection(storage)['version'], offlineMomentsVersion);
    });

    test('a restarted repository reads the same cache offline', () async {
      api.listFeed = feed([moment(id: 'mine-1', text: '重启后可见', seq: 7)]);
      await repository().loadFeed();

      online = false;
      final restarted = repository();
      final cached = await restarted.loadFeed();
      expect(restarted.offline, isTrue);
      expect(restarted.cachedAt, isNotNull);
      expect(cached.moments, hasLength(1));
      expect(cached.moments.single.id, 'mine-1');
      expect(cached.moments.single.text, '重启后可见');
      expect(cached.hasMore, isFalse);
      expect(cached.nextAfterSeq, isNull);
    });

    test('transient list failure falls back to cache and marks offline', () async {
      api.listFeed = feed([moment(id: 'mine-1', text: '缓存正文')]);
      await repository().loadFeed();
      api.listFailures.add(unavailable());
      final repo = repository();
      final cached = await repo.loadFeed();
      expect(repo.offline, isTrue);
      expect(cached.moments.single.text, '缓存正文');
    });

    test('auth and malformed failures are never disguised as offline', () async {
      api.listFeed = feed([moment(id: 'mine-1')]);
      final repo = repository();
      await repo.loadFeed();
      api.listFailures.add(
        const HostRequestException(
          Failure(FailureCode.unauthenticated, '登录状态变化'),
        ),
      );
      await expectLater(repo.loadFeed(), throwsA(isA<HostRequestException>()));
      expect(repo.offline, isFalse);
      api.listFailures.add(const FormatException('响应无效'));
      await expectLater(repo.loadFeed(), throwsFormatException);
    });

    test('offline paging returns an empty page', () async {
      api.listFeed = feed([moment(id: 'mine-1')]);
      await repository().loadFeed();
      online = false;
      final page = await repository().loadFeed(afterSeq: 5);
      expect(page.moments, isEmpty);
      expect(page.hasMore, isFalse);
      expect(page.nextAfterSeq, isNull);
    });
  });

  group('offline publishing', () {
    test('queues a pending local row and exposes it in the offline feed', () async {
      online = false;
      final repo = repository();
      final created = await repo.create(
        text: '离线发布的动态',
        visibility: MomentVisibility.friends,
        topics: [' 旅行 '],
      );
      expect(created.id, startsWith('m'));
      expect(created.authorId, 'owner');
      expect(created.text, '离线发布的动态');
      expect(created.topics, ['旅行']);
      expect(created.seq, greaterThan(0));
      expect(repo.pendingCount, 1);
      expect(repo.isPending(created.id), isTrue);

      final section = _encodedSection(storage);
      final queue = _encodedList(storage, 'queue');
      expect(queue, hasLength(1));
      expect(queue.single['op'], 'publish');
      expect(queue.single['clientId'], created.id);
      expect(
        (queue.single['payload']! as Map)['text'],
        '离线发布的动态',
      );
      expect(section['cachedAt'], isNull);

      final feedRows = await repo.loadFeed();
      expect(repo.offline, isTrue);
      expect(feedRows.moments.map((row) => row.id), [created.id]);
      expect(feedRows.moments.single.text, '离线发布的动态');
      expect(feedRows.hasMore, isFalse);
    });

    test('transient online create is queued and replayed with the same key', () async {
      api.createFailures.add(unavailable());
      final repo = repository();
      final created = await repo.create(
        text: '先失败后同步',
        visibility: MomentVisibility.all,
      );
      expect(repo.pendingCount, 1);
      expect(api.createCalls.single.clientMomentId, created.id);

      // Still transient: flush stops, keeps the row and the same idempotency key.
      api.createFailures.add(unavailable());
      await repo.flush();
      expect(repo.pendingCount, 1);
      expect(api.createCalls, hasLength(2));
      expect(api.createCalls.last.clientMomentId, created.id);
      final firstAttempts = _encodedList(storage, 'queue').single['attempts'];
      expect(firstAttempts, 1);

      // Host recovers: one POST, pending row replaced by the server receipt.
      api.nextCreated = moment(
        id: 'server-1',
        text: '先失败后同步',
        visibility: MomentVisibility.all,
        seq: 9,
      );
      await repo.flush();
      expect(repo.pendingCount, 0);
      expect(api.createCalls, hasLength(3));
      expect(api.createCalls.last.clientMomentId, created.id);
      expect(repo.isPending(created.id), isFalse);

      // A second flush is a no-op: no duplicate POST.
      await repo.flush();
      expect(api.createCalls, hasLength(3));
      expect(_encodedList(storage, 'queue'), isEmpty);

      online = false;
      final restarted = repository();
      final cached = await restarted.loadFeed();
      expect(cached.moments.single.id, 'server-1');
      expect(cached.moments.single.seq, 9);
    });

    test('permanent create failure is surfaced and never queued', () async {
      api.createFailures.add(
        const HostRequestException(
          Failure(FailureCode.invalidArgument, '旧宿主不接受新字段'),
        ),
      );
      final repo = repository();
      await expectLater(
        repo.create(text: '不该入队', visibility: MomentVisibility.all),
        throwsA(isA<HostRequestException>()),
      );
      expect(repo.pendingCount, 0);
      expect(storage.encoded, isNull);
    });

    test('flush marks permanent failures, keeps the row, and continues', () async {
      online = false;
      final first = await repository().create(
        text: '会永久失败的',
        visibility: MomentVisibility.all,
      );
      final second = await repository().create(
        text: '会成功的',
        visibility: MomentVisibility.all,
      );
      expect(first.id, isNot(second.id));
      online = true;
      final repo = repository();
      api.createFailures.add(
        const HostRequestException(
          Failure(FailureCode.invalidArgument, '旧宿主'),
        ),
      );
      final succeeded = moment(id: 'server-ok', text: '会成功的', seq: 2);
      api.nextCreated = succeeded;
      await repo.flush();
      expect(repo.pendingCount, 1);
      expect(repo.failedCount, 1);
      expect(repo.isPending(first.id), isTrue);
      expect(repo.isPending(second.id), isFalse);
      expect(api.createCalls.map((call) => call.clientMomentId), [
        first.id,
        second.id,
      ]);

      // A later flush retries the failed row with the same key.
      api.nextCreated = moment(id: 'server-late', text: '会永久失败的', seq: 3);
      await repo.flush();
      expect(repo.pendingCount, 0);
      expect(repo.failedCount, 0);
      expect(api.createCalls.last.clientMomentId, first.id);
      expect(api.createCalls.last.text, '会永久失败的');
    });

    test('queue has a hard cap of 100 and fails honestly', () async {
      online = false;
      final repo = repository();
      for (var index = 0; index < offlineMomentsMaxPending; index++) {
        await repo.create(text: '离线 $index', visibility: MomentVisibility.all);
      }
      expect(repo.pendingCount, offlineMomentsMaxPending);
      await expectLater(
        repo.create(text: '第 101 条', visibility: MomentVisibility.all),
        throwsFormatException,
      );
      expect(repo.pendingCount, offlineMomentsMaxPending);
      expect(
        _encodedList(storage, 'queue'),
        hasLength(offlineMomentsMaxPending),
      );
    });
  });

  group('offline deletion', () {
    test('deleting a pending row removes it and its queued publish', () async {
      online = false;
      final repo = repository();
      final created = await repo.create(
        text: '还没发出的动态',
        visibility: MomentVisibility.all,
      );
      await repo.deleteMoment(created.id);
      expect(repo.pendingCount, 0);
      expect(repo.isPending(created.id), isFalse);
      final feedRows = await repo.loadFeed();
      expect(feedRows.moments, isEmpty);
      expect(_encodedList(storage, 'queue'), isEmpty);
    });

    test('offline delete of a synced row is queued and replay is idempotent', () async {
      api.listFeed = feed([moment(id: 'mine-1', text: '要删除的动态')]);
      await repository().loadFeed();
      online = false;
      final repo = repository();
      await repo.deleteMoment('mine-1');
      expect(repo.pendingCount, 1);
      expect(repo.isPending('mine-1'), isTrue);
      final queue = _encodedList(storage, 'queue');
      expect(queue.single['op'], 'delete');
      expect(queue.single['targetId'], 'mine-1');

      // The host no longer has the row: 404 counts as success.
      online = true;
      api.deleteFailures.add(
        const HostRequestException(Failure(FailureCode.notFound, '不存在')),
      );
      await repo.flush();
      expect(repo.pendingCount, 0);
      expect(api.deleteCalls, ['mine-1']);
      await repo.flush();
      expect(api.deleteCalls, hasLength(1));

      online = false;
      final restarted = repository();
      expect((await restarted.loadFeed()).moments, isEmpty);
    });

    test('online delete of a synced row goes straight to the host', () async {
      api.listFeed = feed([moment(id: 'mine-1', text: '在线删除')]);
      await repository().loadFeed();
      final repo = repository();
      await repo.deleteMoment('mine-1');
      expect(api.deleteCalls, ['mine-1']);
      expect(repo.pendingCount, 0);
      online = false;
      final restarted = repository();
      expect((await restarted.loadFeed()).moments, isEmpty);
    });

    test('offline delete of an unknown row fails honestly', () async {
      online = false;
      final repo = repository();
      await expectLater(
        repo.deleteMoment('unknown-1'),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.unavailable,
          ),
        ),
      );
      expect(repo.pendingCount, 0);
    });
  });

  group('bounds and corrupted snapshots', () {
    test('cached own moments keep at most 200 rows, dropping the oldest', () async {
      api.listFeed = feed([
        for (var index = 1; index <= 210; index++)
          moment(id: 'mine-$index', text: '动态 $index', seq: index),
      ]);
      final repo = repository();
      await repo.loadFeed();
      final cached = _encodedList(storage, 'moments');
      expect(cached, hasLength(offlineMomentsMaxCached));
      expect(cached.first['serverId'], 'mine-11');
      expect(cached.last['serverId'], 'mine-210');

      online = false;
      final rows = (await repository().loadFeed()).moments;
      expect(rows, hasLength(20));
      expect(rows.first.seq, 210);
    });

    test('bad cache rows are tolerated without losing valid ones', () async {
      storage.encoded = _sectionJson({
        'version': 1,
        'at': '2026-11-20T08:00:00.000Z',
        'cachedAt': '2026-11-20T08:00:00.000Z',
        'moments': <Object?>[
          42,
          'not-a-row',
          {
            'localId': 'mine-1',
            'serverId': 'mine-1',
            'authorId': 'owner',
            'authorName': '我',
            'visibility': 'friends',
            'text': '坏行之后的好行',
            'topics': <String>[],
            'seq': 3,
            'createdAt': '2026-11-20T08:00:00.000Z',
            'pending': false,
          },
          {
            // Someone else's row must be dropped even if it parses.
            'localId': 'peer-1',
            'serverId': 'peer-1',
            'authorId': 'peer',
            'authorName': '好友',
            'visibility': 'all',
            'text': '好友的秘密',
            'topics': <String>[],
            'seq': 4,
            'createdAt': '2026-11-20T08:00:00.000Z',
            'pending': false,
          },
        ],
        'queue': <Object?>[],
      });
      online = false;
      final repo = repository();
      final rows = await repo.loadFeed();
      expect(rows.moments.map((row) => row.text), ['坏行之后的好行']);
      expect(repo.pendingCount, 0);
    });

    test('unknown section version is treated as an empty cache', () async {
      storage.encoded = _sectionJson({
        'version': 99,
        'moments': [
          {
            'localId': 'mine-1',
            'serverId': 'mine-1',
            'authorId': 'owner',
            'authorName': '我',
            'visibility': 'all',
            'text': '未来格式',
            'topics': <String>[],
            'seq': 1,
            'createdAt': '2026-11-20T08:00:00.000Z',
            'pending': false,
          },
        ],
        'queue': <Object?>[],
      });
      online = false;
      final repo = repository();
      expect((await repo.loadFeed()).moments, isEmpty);
    });

    test('a corrupt queue fails closed but the cache stays viewable', () async {
      final validMoment = {
        'localId': 'mine-1',
        'serverId': 'mine-1',
        'authorId': 'owner',
        'authorName': '我',
        'visibility': 'all',
        'text': '缓存还能看',
        'topics': <String>[],
        'seq': 1,
        'createdAt': '2026-11-20T08:00:00.000Z',
        'pending': false,
      };
      storage.encoded = _sectionJson({
        'version': 1,
        'at': '2026-11-20T08:00:00.000Z',
        'cachedAt': '2026-11-20T08:00:00.000Z',
        'moments': [validMoment],
        'queue': 'garbage',
      });
      online = false;
      final repo = repository();
      final rows = await repo.loadFeed();
      expect(rows.moments.single.text, '缓存还能看');
      expect(repo.pendingCount, 0);
      await expectLater(repo.flush(), throwsFormatException);
      await expectLater(
        repo.create(text: '不能覆盖坏队列', visibility: MomentVisibility.all),
        throwsFormatException,
      );
      // The corrupt queue field is preserved verbatim, never overwritten.
      final section = _encodedSection(storage);
      expect(section['queue'], 'garbage');
      expect(section['moments'], hasLength(1));
      expect((section['moments'] as List).single, validMoment);
    });

    test('a queue row that cannot be decoded fails closed', () async {
      storage.encoded = _sectionJson({
        'version': 1,
        'moments': <Object?>[],
        'queue': [
          {'clientId': 'm1-1', 'op': 'publish', 'payload': 'nope'},
        ],
      });
      final repo = repository();
      await expectLater(repo.flush(), throwsFormatException);
      expect(repo.pendingCount, 0);
    });
  });

  group('offline read-only operations', () {
    test('like, unlike, comments are unavailable without the host', () async {
      online = false;
      final repo = repository();
      for (final action in <Future<Object?> Function()>[
        () => repo.like('mine-1'),
        () => repo.unlike('mine-1'),
        () => repo.listComments('mine-1'),
        () => repo.addComment('mine-1', '离线评论'),
        () => repo.deleteComment('mine-1', 'comment-1'),
      ]) {
        await expectLater(
          action(),
          throwsA(
            isA<HostRequestException>().having(
              (error) => error.failure.code,
              'code',
              FailureCode.unavailable,
            ),
          ),
        );
      }
      expect(api.createCalls, isEmpty);
      expect(storage.encoded, isNull);
    });
  });
}