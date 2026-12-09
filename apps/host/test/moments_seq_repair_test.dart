import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/moments/moments_migration.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

/// 回归：外部重建的数据库可能丢失 `moment_seq` 唯一计数器行（按账号裁剪的
/// 重建脚本跳过了所有 `moment_*` 表），而 `schema_migrations` 仍记录 310 已
/// 应用，原始种子 INSERT 不会重跑。此后每次发布都在 `_nextSeq` 抛
/// `StateError`（500），客户端离线队列永远无法排空（“N 条动态待联网同步”）。
const baseMigrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  ...socialMigrations,
  friendshipMigration,
  momentsMigration,
  momentsIdempotencyMigration,
  momentsImageMigration,
];

/// 与生产 `defaultMigrationPlan()` 等效的修复后列表。
const repairedMigrations = [...baseMigrations, momentsSeqRepairMigration];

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

  Future<void> seedAccount(String id) => db.execute(
    'INSERT INTO account '
    '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
    "VALUES (?,?,'human',0,0,'hash',0,0)",
    [id, id.toUpperCase()],
  );

  setUp(() async {
    nextId = 0;
    directory = await Directory.systemTemp.createTemp('moments-seq-repair-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: baseMigrations,
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 1));
    clock = FakeClock(DateTime.utc(2026, 12, 9, 16));
    await seedAccount('a');
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<Map<String, Object?>> publish({String? clientMomentId}) async {
    final result = await service().publish(
      authorAccountId: 'a',
      text: '正文',
      visibility: 'friends',
      clientMomentId: clientMomentId,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<Object?> counter() async => (await db.query(
    "SELECT next_seq FROM moment_seq WHERE id = 'moment'",
  )).single['next_seq'];

  test('publish self-heals a missing counter row (regression: StateError)', () async {
    await db.execute("DELETE FROM moment_seq WHERE id = 'moment'");
    final moment = await publish();
    expect(moment['seq'], 1);
    expect(await counter(), 2);
  });

  test('self-heal keeps seq monotonic when moments already exist', () async {
    await publish();
    await publish();
    await db.execute("DELETE FROM moment_seq WHERE id = 'moment'");
    final moment = await publish();
    expect(moment['seq'], 3);
    final feed = await service().feed(viewerAccountId: 'a');
    expect(feed.isOk, isTrue, reason: '${feed.failureOrNull}');
    expect(feed.value['moments']! as List, hasLength(3));
  });

  test('idempotent replay still deduplicates after self-heal', () async {
    await db.execute("DELETE FROM moment_seq WHERE id = 'moment'");
    final first = await publish(clientMomentId: 'offline-1');
    final replay = await publish(clientMomentId: 'offline-1');
    expect(replay['id'], first['id']);
    expect(replay['seq'], 1);
    expect(await counter(), 2);
    expect(await db.query('SELECT id FROM moments'), hasLength(1));
  });

  test('repair migration re-seeds the missing counter on open', () async {
    await publish();
    await db.execute("DELETE FROM moment_seq WHERE id = 'moment'");
    await db.close();
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: repairedMigrations,
    );
    expect(await counter(), 2);
    final moment = await publish();
    expect(moment['seq'], 2);
  });

  test('repair migration preserves an existing counter ahead of max(seq)', () async {
    await publish();
    await db.execute("UPDATE moment_seq SET next_seq = 5 WHERE id = 'moment'");
    await db.close();
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: repairedMigrations,
    );
    expect(await counter(), 5);
  });
}