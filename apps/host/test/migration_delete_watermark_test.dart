import 'dart:io';

import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/migration/delete_watermark_replay.dart';
import 'package:jingyu_host/src/messages/message_seq_deletions.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('wm-replay-');
  });

  tearDown(() async {
    if (directory.existsSync()) directory.deleteSync(recursive: true);
  });

  test('replay removes tombstoned rows from a restored snapshot', () async {
    final livePath = '${directory.path}/live.sqlite';
    final live = await SqliteDatabase.open(
      livePath,
      migrations: defaultMigrationPlan(),
    );
    await live.execute(
      "INSERT INTO account(id,display_name,kind,is_admin,disabled,"
      "password_hash,failed_passwords,locked_until) "
      "VALUES('wm-owner','wm-owner','human',0,0,'hash',0,0)",
    );
    await DeleteWatermarkStore(database: live).recordDeletion(
      ownerId: 'wm-owner',
      scopeKey: 'wm-conv',
      kind: DeleteWatermarkKind.message,
      itemId: 'm-3',
      sequence: 9,
    );
    await live.close();

    final restoredPath = '${directory.path}/restored.sqlite';
    final restored = await SqliteDatabase.open(
      restoredPath,
      migrations: defaultMigrationPlan(),
    );
    await restored.execute(
      "INSERT INTO account(id,display_name,kind,is_admin,disabled,"
      "password_hash,failed_passwords,locked_until) "
      "VALUES('wm-owner','wm-owner','human',0,0,'hash',0,0)",
    );
    await restored.execute(
      'INSERT INTO social_conversations(id, owner_account_id, name, '
      "history_visibility, created_at) VALUES('wm-conv','wm-owner','wm','joined',1)",
    );
    for (final (id, seq) in [('m-1', 3), ('m-3', 9)]) {
      await restored.execute(
        'INSERT INTO messages(message_id, conversation_id, seq, sender_id, '
        "client_msg_id, kind, body, sent_at) "
        "VALUES(?,'wm-conv',?,'wm-owner',?,'text','sealed','2026-12-14')",
        [id, seq, 'c-$id'],
      );
    }
    await restored.execute(
      'INSERT INTO message_search_tokens(message_id, conversation_id, token_hmac) '
      "VALUES('m-3','wm-conv','hmac')",
    );
    await restored.close();

    final result = await replayLiveDeleteWatermarks(
      liveDatabasePath: livePath,
      restoredDatabasePath: restoredPath,
    );
    expect(result.tombstones, 1);
    expect(result.removedRows, greaterThanOrEqualTo(2));

    final reopened = await SqliteDatabase.open(
      restoredPath,
      migrations: const <Migration>[],
    );
    final rows = await reopened.query(
      'SELECT message_id FROM messages ORDER BY message_id',
    );
    expect(rows.map((row) => row['message_id']), ['m-1']);
    expect(
      await reopened.query('SELECT * FROM message_search_tokens'),
      isEmpty,
    );
    await reopened.close();
  });

  test(
    'replay carries sequence deletion markers into a restored snapshot',
    () async {
      final livePath = '${directory.path}/live-seq.sqlite';
      final live = await SqliteDatabase.open(
        livePath,
        migrations: defaultMigrationPlan(),
      );
      await live.execute(
        "INSERT INTO account(id,display_name,kind,is_admin,disabled,"
        "password_hash,failed_passwords,locked_until) "
        "VALUES('wm-owner','wm-owner','human',0,0,'hash',0,0)",
      );
      await live.transaction(
        (tx) => SqliteMessageDeletionLog.recordInTx(
          tx,
          conversationId: 'wm-conv',
          seqs: const [3],
          deletedAt: DateTime.utc(2026, 12, 14),
        ),
      );
      await DeleteWatermarkStore(database: live).recordDeletion(
        ownerId: 'wm-owner',
        scopeKey: 'wm-conv',
        kind: DeleteWatermarkKind.message,
        itemId: 'm-3',
        sequence: 9,
      );
      await live.close();

      final restoredPath = '${directory.path}/restored-seq.sqlite';
      final restored = await SqliteDatabase.open(
        restoredPath,
        migrations: defaultMigrationPlan(),
      );
      await restored.close();

      final result = await replayLiveDeleteWatermarks(
        liveDatabasePath: livePath,
        restoredDatabasePath: restoredPath,
      );
      expect(result.watermarks, 1);

      final reopened = await SqliteDatabase.open(
        restoredPath,
        migrations: const <Migration>[],
      );
      final markers = await reopened.query(
        'SELECT conversation_id, seq FROM message_seq_deletions',
      );
      expect(markers.single['conversation_id'], 'wm-conv');
      expect(markers.single['seq'], 3);
      await reopened.close();
    },
  );

  test('a live host without watermark tables has nothing to replay', () async {
    final livePath = '${directory.path}/legacy-live.sqlite';
    final live = await SqliteDatabase.open(
      livePath,
      migrations: const <Migration>[],
    );
    await live.execute('CREATE TABLE legacy (id TEXT PRIMARY KEY)');
    await live.close();
    final restoredPath = '${directory.path}/restored.sqlite';
    final restored = await SqliteDatabase.open(
      restoredPath,
      migrations: defaultMigrationPlan(),
    );
    await restored.close();

    // 回归：live 无水位表 = 没有需要重放的水位，不得挡住合法的 drill/import。
    final result = await replayLiveDeleteWatermarks(
      liveDatabasePath: livePath,
      restoredDatabasePath: restoredPath,
    );
    expect(result.watermarks, 0);
    expect(result.tombstones, 0);
    expect(result.removedRows, 0);
  });

  test('a snapshot without watermark tables still gets the deletions', () async {
    final livePath = '${directory.path}/live.sqlite';
    final live = await SqliteDatabase.open(
      livePath,
      migrations: defaultMigrationPlan(),
    );
    await live.execute(
      "INSERT INTO account(id,display_name,kind,is_admin,disabled,"
      "password_hash,failed_passwords,locked_until) "
      "VALUES('wm-owner','wm-owner','human',0,0,'hash',0,0)",
    );
    await DeleteWatermarkStore(database: live).recordDeletion(
      ownerId: 'wm-owner',
      scopeKey: 'wm-conv',
      kind: DeleteWatermarkKind.message,
      itemId: 'm-3',
      sequence: 9,
    );
    await live.close();

    // An old package without migration 636: the watermark bookkeeping cannot be
    // written, but the deleted rows must still disappear.
    final restoredPath = '${directory.path}/restored-legacy.sqlite';
    final restored = await SqliteDatabase.open(
      restoredPath,
      migrations: const <Migration>[],
    );
    await restored.execute(
      'CREATE TABLE messages (message_id TEXT PRIMARY KEY)',
    );
    for (final id in ['m-1', 'm-3']) {
      await restored.execute('INSERT INTO messages(message_id) VALUES(?)', [
        id,
      ]);
    }
    await restored.close();

    final result = await replayLiveDeleteWatermarks(
      liveDatabasePath: livePath,
      restoredDatabasePath: restoredPath,
    );
    expect(result.tombstones, 1);
    expect(result.removedRows, greaterThanOrEqualTo(1));

    final reopened = await SqliteDatabase.open(
      restoredPath,
      migrations: const <Migration>[],
    );
    final rows = await reopened.query(
      'SELECT message_id FROM messages ORDER BY message_id',
    );
    expect(rows.map((row) => row['message_id']), ['m-1']);
    await reopened.close();
  });
}
