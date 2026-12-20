import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/scheduled.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

/// R3/M3 独立宿主验收（verify-m3 自带，不改既有测试）。
///
/// 直接驱动 `ScheduledMessageService` + 真实 SQLite 文件库，断言用**独立的
/// 内存 oracle**（自己排序、自己解 cursor）复算，而不是复用宿主实现：
/// 51 条待发里「第 51 条」远期行的分页可达性、关库重开后 cursor 仍稳定、
/// 取消后越过原定时刻不投递、旧无 status 列表确实截断、同微秒并列按 id 续页。
const _conversation = 'conv-m3';
const _sender = 'alice';
const _farFutureId = 'm3-far-future';
final _farFutureAt = DateTime.utc(2090, 12, 31, 9);

String _pendingId(int i) => 'm3-pending-${i.toString().padLeft(2, '0')}';
String _deliveredId(int i) => 'm3-delivered-${i.toString().padLeft(2, '0')}';
String _cancelledId(int i) => 'm3-cancelled-${i.toString().padLeft(2, '0')}';

class _Seed {
  _Seed(this.id, this.at, this.status, {int? us, this.nullDue = false})
    : orderKey = nullDue ? 0 : (us ?? at.toUtc().microsecondsSinceEpoch);

  final String id;
  final DateTime at;
  final String status;

  /// `deliver_at_us` 写库值；null 表示写 NULL（宿主按 COALESCE(…,0) 排序）。
  final bool nullDue;

  /// 独立 oracle 的排序键，等价于 `COALESCE(deliver_at_us, 0)`。
  final int orderKey;

  int? get storedUs =>
      nullDue ? null : at.toUtc().microsecondsSinceEpoch;
}

void main() {
  late Directory directory;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteDatabase db;
  final seeds = <_Seed>[];

  Future<SqliteDatabase> openDatabase() => SqliteDatabase.open(
    '${directory.path}/host.sqlite',
    migrations: [
      ...allMigrations,
      ...accountsMigrations,
      ...messagesMigrations,
      ...socialMigrations,
      friendshipMigration,
      privateConversationMigration,
    ],
  );

  ScheduledMessageService serviceFor(Database database) =>
      ScheduledMessageService(
        database: database,
        cipher: cipher,
        store: SqliteMessageStore(
          database: database,
          cipher: cipher,
          clock: clock,
        ),
        historyAccess: (tx, account, conversation, {required requirePost}) async => 1,
        clock: clock,
      );

  Future<void> writeSeeds(Database database) async {
    for (final row in seeds) {
      final body = cipher.encrypt(
        jsonEncode({'text': 'm3 ${row.id}'}),
        aad: 'scheduled_messages:body:${row.id}',
      );
      await database.execute(
        '''INSERT INTO scheduled_messages(id, conversation_id, sender_id, kind, body, deliver_at, deliver_at_us, status, created_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          row.id,
          _conversation,
          _sender,
          'text',
          body,
          row.at.toUtc().toIso8601String(),
          row.storedUs,
          row.status,
          clock.now().toUtc().toIso8601String(),
        ],
      );
    }
  }

  List<String> idsOf(Map<String, Object?> body) => [
    for (final row in body['scheduledMessages'] as List)
      (row as Map<String, Object?>)['id'] as String,
  ];

  /// 独立 oracle：按 `(COALESCE(deliver_at_us,0), id)` 升序，套用 cursor 之后取 limit 条。
  List<String> oraclePage({
    required String status,
    required int limit,
    (int, String)? after,
  }) {
    final matching = seeds.where((row) => row.status == status).toList()
      ..sort((a, b) {
        final byDue = a.orderKey.compareTo(b.orderKey);
        return byDue != 0 ? byDue : a.id.compareTo(b.id);
      });
    return [
      for (final row in matching)
        if (after == null ||
            row.orderKey > after.$1 ||
            (row.orderKey == after.$1 && row.id.compareTo(after.$2) > 0))
          row.id,
    ].take(limit).toList();
  }

  /// 独立解码宿主 cursor（base64url `{"v":1,"s":status,"u":微秒,"i":id}`）。
  (int, String) decodeCursor(String raw, String status) {
    final decoded = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(raw))),
    ) as Map<String, Object?>;
    expect(decoded['v'], 1);
    expect(decoded['s'], status);
    return (decoded['u'] as int, decoded['i'] as String);
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('m3-verify-');
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 20, 14));
    seeds.clear();
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  group('51 pending + 50 terminal on a real file database', () {
    setUp(() async {
      // 先入库远期的第 51 条，再入库 50 条更早到期的待发送与 50 条终态。
      seeds.add(_Seed(_farFutureId, _farFutureAt, 'pending'));
      for (var i = 0; i < 50; i++) {
        seeds.add(
          _Seed(
            _pendingId(i),
            DateTime.utc(2090, 6, 15, 1).add(Duration(minutes: i)),
            'pending',
          ),
        );
      }
      for (var i = 0; i < 25; i++) {
        seeds.add(
          _Seed(
            _deliveredId(i),
            DateTime.utc(2090, 5, 1, 1).add(Duration(minutes: i)),
            'delivered',
          ),
        );
        seeds.add(
          _Seed(
            _cancelledId(i),
            DateTime.utc(2090, 5, 1, 1, 25).add(Duration(minutes: i)),
            'cancelled',
          ),
        );
      }
      db = await openDatabase();
      await writeSeeds(db);
    });

    test('pending pages match the independent oracle and page 2 is the 51st', () async {
      final service = serviceFor(db);
      final first = await service.readOwn(
        conversationId: _conversation,
        senderId: _sender,
        status: 'pending',
        limit: 50,
      );
      expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
      final page1 = first.value;
      expect(idsOf(page1), oraclePage(status: 'pending', limit: 50));
      expect(idsOf(page1), hasLength(50));
      expect(idsOf(page1), isNot(contains(_farFutureId)));
      expect(page1['hasMore'], isTrue);
      final cursor = page1['nextCursor'] as String;

      final second = await service.readOwn(
        conversationId: _conversation,
        senderId: _sender,
        status: 'pending',
        limit: 50,
        cursor: cursor,
      );
      expect(second.isOk, isTrue, reason: '${second.failureOrNull}');
      final page2 = second.value;
      expect(
        idsOf(page2),
        oraclePage(
          status: 'pending',
          limit: 50,
          after: decodeCursor(cursor, 'pending'),
        ),
      );
      expect(idsOf(page2), [_farFutureId]);
      expect(page2['hasMore'], isFalse);
      expect(page2.containsKey('nextCursor'), isFalse);
    });

    test('the cursor still resolves after closing and reopening the file', () async {
      final first = await serviceFor(db).readOwn(
        conversationId: _conversation,
        senderId: _sender,
        status: 'pending',
        limit: 50,
      );
      final cursor = first.value['nextCursor'] as String;
      await db.close();
      db = await openDatabase();

      final reopened = serviceFor(db);
      final second = await reopened.readOwn(
        conversationId: _conversation,
        senderId: _sender,
        status: 'pending',
        limit: 50,
        cursor: cursor,
      );
      expect(second.isOk, isTrue, reason: '${second.failureOrNull}');
      expect(idsOf(second.value), [_farFutureId]);

      final single = await reopened.readOwn(
        conversationId: _conversation,
        senderId: _sender,
        scheduledId: _farFutureId,
      );
      expect(single.isOk, isTrue);
      expect((single.value['scheduledMessages'] as List).single['status'], 'pending');
    });

    test('cancelling the 51st keeps it out of pending and never delivers it', () async {
      final service = serviceFor(db);
      final cancelled = await service.cancel(
        conversationId: _conversation,
        scheduledId: _farFutureId,
        senderId: _sender,
      );
      expect(cancelled.isOk, isTrue, reason: '${cancelled.failureOrNull}');

      final single = await service.readOwn(
        conversationId: _conversation,
        senderId: _sender,
        scheduledId: _farFutureId,
      );
      expect((single.value['scheduledMessages'] as List).single['status'], 'cancelled');

      final pending = await service.readOwn(
        conversationId: _conversation,
        senderId: _sender,
        status: 'pending',
        limit: 50,
      );
      expect(idsOf(pending.value), isNot(contains(_farFutureId)));
      expect(pending.value['hasMore'], isFalse);

      final cancelledPage = await service.readOwn(
        conversationId: _conversation,
        senderId: _sender,
        status: 'cancelled',
        limit: 50,
      );
      expect(idsOf(cancelledPage.value), contains(_farFutureId));
      expect(idsOf(cancelledPage.value), hasLength(26));

      // 越过第 51 条的原定时刻：它已取消，绝不投递；其余 50 条早已过期也不补发。
      final delivered = await service.deliverDue(
        now: _farFutureAt.add(const Duration(minutes: 1)),
      );
      expect(delivered, 0);
      final rows = await db.query(
        'SELECT status FROM scheduled_messages WHERE id = ?',
        [_farFutureId],
      );
      expect(rows.single['status'], 'cancelled');
      final messages = await db.query('SELECT COUNT(*) AS n FROM messages');
      expect(messages.single['n'], 0);
      final expired = await db.query(
        "SELECT COUNT(*) AS n FROM scheduled_messages WHERE status = 'expired'",
      );
      expect(expired.single['n'], 50);

      // 再取消一次：宿主按 not pending 拒绝。
      final again = await service.cancel(
        conversationId: _conversation,
        scheduledId: _farFutureId,
        senderId: _sender,
      );
      expect(again.isErr, isTrue);
      expect(again.failureOrNull!.code, FailureCode.invalidArgument);
    });

    test('the unfiltered legacy view truncates the far-future 51st', () async {
      final legacy = await serviceFor(db).readOwn(
        conversationId: _conversation,
        senderId: _sender,
      );
      expect(legacy.isOk, isTrue, reason: '${legacy.failureOrNull}');
      final ids = idsOf(legacy.value);
      expect(ids, hasLength(50));
      expect(ids, isNot(contains(_farFutureId)));
      expect(legacy.value['hasMore'], isTrue);
      // 待发送按到期升序在前。
      expect(ids.take(3), [_pendingId(0), _pendingId(1), _pendingId(2)]);
    });

    test('terminal filters return only their own rows', () async {
      final service = serviceFor(db);
      for (final (status, prefix) in [
        ('delivered', _deliveredId),
        ('cancelled', _cancelledId),
      ]) {
        final page = await service.readOwn(
          conversationId: _conversation,
          senderId: _sender,
          status: status,
          limit: 50,
        );
        expect(page.isOk, isTrue, reason: '${page.failureOrNull}');
        expect(idsOf(page.value), [
          for (var i = 0; i < 25; i++) prefix(i),
        ]);
        expect(page.value['hasMore'], isFalse);
      }
    });
  });

  group('same-instant and NULL due rows', () {
    setUp(() async {
      final at = DateTime.utc(2090, 7, 1, 2);
      seeds.add(_Seed('m3-same-b', at, 'pending'));
      seeds.add(_Seed('m3-same-a', at, 'pending'));
      seeds.add(_Seed('m3-same-c', at, 'pending'));
      seeds.add(_Seed('m3-null-due', at, 'pending', nullDue: true));
      db = await openDatabase();
      await writeSeeds(db);
    });

    test('pages follow (due, id) with a NULL due column sorting first', () async {
      final service = serviceFor(db);
      final seen = <String>[];
      String? cursor;
      for (var guard = 0; guard < 10; guard++) {
        final page = await service.readOwn(
          conversationId: _conversation,
          senderId: _sender,
          status: 'pending',
          limit: 1,
          cursor: cursor,
        );
        expect(page.isOk, isTrue, reason: '${page.failureOrNull}');
        final body = page.value;
        expect(
          idsOf(body),
          oraclePage(
            status: 'pending',
            limit: 1,
            after: cursor == null ? null : decodeCursor(cursor, 'pending'),
          ),
        );
        seen.addAll(idsOf(body));
        if (body['hasMore'] == false) break;
        cursor = body['nextCursor'] as String;
      }
      expect(seen, ['m3-null-due', 'm3-same-a', 'm3-same-b', 'm3-same-c']);
      expect(seen.toSet(), hasLength(4));
    });
  });
}
