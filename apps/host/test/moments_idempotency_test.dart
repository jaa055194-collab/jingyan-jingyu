/// 朋友圈离线发布幂等键（`clientMomentId`）宿主测试。
///
/// 覆盖 CONTRACT-v1 §A1：同作者同 key 只一行、不同作者各自成行、缺 key 保持
/// 旧行为、非法 key 拒绝、并发只成功一行、旧库迁移后可写可读。全部使用合成
/// 数据与临时 SQLite，不访问网络、不产生任何声音。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/moments/moments_migration.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const migrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...socialMigrations,
  friendshipMigration,
  momentsMigration,
  momentsIdempotencyMigration,
  momentsImageMigration,
];

/// 只到 Migration 310 的旧库迁移集合（升级测试用）。
const migrationsBeforeIdempotency = [
  ...allMigrations,
  ...accountsMigrations,
  ...socialMigrations,
  friendshipMigration,
  momentsMigration,
];

List<Map<String, Object?>> rowsOf(Map<String, Object?> feed) => [
  for (final row in feed['moments']! as List)
    (row as Map).cast<String, Object?>(),
];

Future<void> seedAccount(
  SqliteDatabase db,
  String id, {
  required String kind,
  String? operator,
}) async {
  await db.execute(
    'INSERT INTO account '
    '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
    'VALUES (?,?,?,0,0,?,0,0)',
    [id, id.toUpperCase(), kind, kind == 'ai' ? null : 'hash'],
  );
  if (operator != null) {
    await db.execute(
      'INSERT INTO ai_operator(ai_id,operator_id) VALUES (?,?)',
      [id, operator],
    );
  }
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  var nextId = 0;

  MomentService service() => MomentService(
    database: db,
    cipher: cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    newId: () => 'fixture${++nextId}',
  );

  Future<Result<Map<String, Object?>>> publish(
    String author,
    String text, {
    String visibility = 'all',
    List<String> topics = const [],
    String? clientMomentId,
  }) => service().publish(
    authorAccountId: author,
    text: text,
    visibility: visibility,
    topics: topics,
    clientMomentId: clientMomentId,
  );

  Future<Map<String, Object?>> publishOk(
    String author,
    String text, {
    String visibility = 'all',
    List<String> topics = const [],
    String? clientMomentId,
  }) async {
    final result = await publish(
      author,
      text,
      visibility: visibility,
      topics: topics,
      clientMomentId: clientMomentId,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  setUp(() async {
    nextId = 0;
    directory = await Directory.systemTemp.createTemp('moments-idempotency-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: migrations,
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 1));
    clock = FakeClock(DateTime.utc(2026, 11, 20, 8));
    for (final name in ['a', 'b', 'c']) {
      await seedAccount(db, name, kind: 'human');
    }
    await seedAccount(db, 'ai_a', kind: 'ai', operator: 'a');
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  group('publish idempotency', () {
    test(
      'same author and key returns the existing fourteen-field row once',
      () async {
        final first = await publishOk(
          'a',
          '离线发布的正文',
          clientMomentId: 'm1-0001',
        );
        final second = await publishOk(
          'a',
          '离线发布的正文',
          clientMomentId: 'm1-0001',
        );
        expect(second, first, reason: 'duplicate must echo the stored row');
        expect(second.keys, hasLength(14));
        expect(second['id'], first['id']);
        expect(second['seq'], 1);
        expect(second['text'], '离线发布的正文');

        expect(await db.query('SELECT id FROM moments'), hasLength(1));
        final audits = await db.query(
          'SELECT action FROM audit_log ORDER BY id',
        );
        expect(audits.map((row) => row['action']), ['moment.publish']);
        // A duplicate consumes no sequence number.
        expect(
          (await db.query(
            "SELECT next_seq FROM moment_seq WHERE id = 'moment'",
          )).single['next_seq'],
          2,
        );
      },
    );

    test('duplicate echo reflects current likes and comments', () async {
      final first = await publishOk('a', '有互动的动态', clientMomentId: 'm2-0001');
      final momentId = first['id']! as String;
      await service().like(actorAccountId: 'b', momentId: momentId);
      await service().addComment(
        actorAccountId: 'b',
        momentId: momentId,
        text: '评论',
      );
      final duplicate = await publishOk(
        'a',
        '有互动的动态',
        clientMomentId: 'm2-0001',
      );
      expect(duplicate['id'], momentId);
      expect(duplicate['likeCount'], 1);
      expect(duplicate['commentCount'], 1);
      expect(duplicate['likedByMe'], isFalse);
      expect(await db.query('SELECT id FROM moments'), hasLength(1));
      final audits = await db.query('SELECT action FROM audit_log ORDER BY id');
      expect(audits.map((row) => row['action']), [
        'moment.publish',
        'moment.like',
        'moment.comment.add',
      ]);
    });

    test('different authors may reuse the same key independently', () async {
      final byA = await publishOk('a', 'A 的动态', clientMomentId: 'shared-key');
      final byB = await publishOk('b', 'B 的动态', clientMomentId: 'shared-key');
      expect(byA['id'], isNot(byB['id']));
      expect(byA['seq'], 1);
      expect(byB['seq'], 2);
      expect(await db.query('SELECT id FROM moments'), hasLength(2));
      expect(
        (await db.query(
          'SELECT action FROM audit_log',
        )).map((row) => row['action']),
        ['moment.publish', 'moment.publish'],
      );
    });

    test('missing or null key keeps the legacy behaviour', () async {
      final first = await publishOk('a', '旧行为一');
      final second = await publishOk('a', '旧行为一');
      expect(first['id'], isNot(second['id']));
      expect((first['seq'], second['seq']), (1, 2));
      final explicitNull = await publish('a', '旧行为二', clientMomentId: null);
      expect(explicitNull.isOk, isTrue);
      expect(await db.query('SELECT id FROM moments'), hasLength(3));
    });

    test(
      'invalid keys are rejected before any row, sequence or audit',
      () async {
        for (final key in [
          '',
          'x' * 65,
          'bad!id',
          'space key',
          '带中文的键',
          'a/b',
        ]) {
          final result = await publish('a', 'x', clientMomentId: key);
          expect(
            result.failureOrNull?.code,
            FailureCode.invalidArgument,
            reason: 'key $key',
          );
        }
        expect(await db.query('SELECT id FROM moments'), isEmpty);
        expect(await db.query('SELECT id FROM audit_log'), isEmpty);
        expect(
          (await db.query(
            "SELECT next_seq FROM moment_seq WHERE id = 'moment'",
          )).single['next_seq'],
          1,
        );
      },
    );

    test('AI authors stay fail-closed even with a valid key', () async {
      final result = await publish('ai_a', 'x', clientMomentId: 'ai-key');
      expect(result.failureOrNull?.code, FailureCode.forbidden);
      expect(await db.query('SELECT id FROM moments'), isEmpty);
      expect(await db.query('SELECT id FROM audit_log'), isEmpty);
    });

    test('topics travel with the stored row and the duplicate echo', () async {
      await publishOk(
        'a',
        '带话题的动态',
        clientMomentId: 'topic-key',
        topics: [' 旅行 ', '日常'],
      );
      final duplicate = await publishOk(
        'a',
        '带话题的动态',
        clientMomentId: 'topic-key',
        topics: ['旅行', '日常'],
      );
      expect(duplicate['topics'], ['旅行', '日常']);
      // Topics are stored encrypted even for idempotent rows.
      final stored = await db.query('SELECT topic FROM moment_topics');
      expect(jsonEncodeRows(stored), isNot(contains('旅行')));
    });

    test('concurrent duplicate publishes converge on one row', () async {
      final results = await Future.wait([
        publish('a', '并发正文', clientMomentId: 'race-key'),
        publish('a', '并发正文', clientMomentId: 'race-key'),
        publish('a', '并发正文', clientMomentId: 'race-key'),
      ]);
      expect(results.every((result) => result.isOk), isTrue);
      final ids = results.map((result) => result.value['id']).toSet();
      expect(ids, hasLength(1));
      expect(await db.query('SELECT id FROM moments'), hasLength(1));
      expect(
        (await db.query(
          'SELECT action FROM audit_log',
        )).map((row) => row['action']),
        ['moment.publish'],
      );
    });

    test(
      'the unique index itself rejects a second row with the same key',
      () async {
        final id = 'fixture-direct';
        final now = clock.now().millisecondsSinceEpoch;
        await db.execute(
          'INSERT INTO moments '
          '(id, author_account_id, visibility, body, seq, created_at, client_moment_id) '
          'VALUES (?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            'a',
            'all',
            cipher.encrypt('x', aad: 'moments:body:a:$id'),
            100,
            now,
            'direct-key',
          ],
        );
        await expectLater(
          db.execute(
            'INSERT INTO moments '
            '(id, author_account_id, visibility, body, seq, created_at, client_moment_id) '
            'VALUES (?, ?, ?, ?, ?, ?, ?)',
            [
              'fixture-direct-2',
              'a',
              'all',
              cipher.encrypt('x', aad: 'moments:body:a:fixture-direct-2'),
              101,
              now,
              'direct-key',
            ],
          ),
          throwsException,
        );
        expect(await db.query('SELECT id FROM moments'), hasLength(1));
      },
    );
  });

  group('migration 311 upgrade', () {
    test(
      'an old database gains the key column and stays readable/writable',
      () async {
        final upgradeDirectory = await Directory.systemTemp.createTemp(
          'moments-idempotency-upgrade-',
        );
        addTearDown(() => upgradeDirectory.delete(recursive: true));
        final path = '${upgradeDirectory.path}/host.sqlite';
        final crypto = AesGcmColumnCipher(
          List<int>.generate(32, (index) => index + 1),
        );
        addTearDown(crypto.dispose);
        final oldClock = FakeClock(DateTime.utc(2026, 11, 19, 8));

        var oldDb = await SqliteDatabase.open(
          path,
          migrations: migrationsBeforeIdempotency,
        );
        try {
          await seedAccount(oldDb, 'a', kind: 'human');
          await oldDb.execute(
            'INSERT INTO moments '
            '(id, author_account_id, visibility, body, seq, created_at) '
            'VALUES (?, ?, ?, ?, ?, ?)',
            [
              'legacy1',
              'a',
              'all',
              crypto.encrypt('旧动态', aad: 'moments:body:a:legacy1'),
              1,
              oldClock.now().millisecondsSinceEpoch,
            ],
          );
          await oldDb.execute(
            "UPDATE moment_seq SET next_seq = 2 WHERE id = 'moment'",
          );
        } finally {
          await oldDb.close();
        }

        final upgraded = await SqliteDatabase.open(
          path,
          migrations: migrations,
        );
        try {
          final schema = await upgraded.query(
            'SELECT version FROM schema_migrations WHERE version = 311',
          );
          expect(schema, hasLength(1));
          final columns = await upgraded.query('PRAGMA table_info(moments)');
          expect(
            columns.map((row) => row['name']),
            contains('client_moment_id'),
          );
          final upgradedService = MomentService(
            database: upgraded,
            cipher: crypto,
            clock: oldClock,
            writeAudit: SqliteAuditLog.recordInTransaction,
            newId: () => 'upgraded1',
          );
          final legacy = await upgradedService.feed(viewerAccountId: 'a');
          expect(rowsOf(legacy.value).single['text'], '旧动态');
          expect(rowsOf(legacy.value).single['id'], 'legacy1');

          final first = await upgradedService.publish(
            authorAccountId: 'a',
            text: '升级后发布',
            visibility: 'all',
            clientMomentId: 'upgrade-key',
          );
          expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
          final duplicate = await upgradedService.publish(
            authorAccountId: 'a',
            text: '升级后发布',
            visibility: 'all',
            clientMomentId: 'upgrade-key',
          );
          expect(duplicate.value, first.value);
          expect(await upgraded.query('SELECT id FROM moments'), hasLength(2));
          // The legacy row has a NULL key and does not collide with the new row.
          expect(
            rowsOf((await upgradedService.feed(viewerAccountId: 'a')).value),
            hasLength(2),
          );
        } finally {
          await upgraded.close();
        }
      },
    );
  });
}

/// 只用于断言密文不含明文话题。
String jsonEncodeRows(List<Map<String, Object?>> rows) =>
    rows.map((row) => row.values.join('|')).join('\n');
