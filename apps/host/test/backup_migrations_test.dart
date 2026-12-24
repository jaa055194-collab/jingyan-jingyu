@Timeout(Duration(minutes: 10))

/// E2 迁移 1333 与证据触发器测试（D18 旧库兼容 + 证据外发箱）。
library;

import 'dart:convert';

import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

import 'backup_test_support.dart';

Future<Map<String, Object?>> _outboxRow(
  BackupTestFixture fixture,
  String kind, {
  int? index = 0,
}) async {
  final rows = await fixture.database.query(
    'SELECT seq, kind, payload_json, created_at FROM evidence_outbox '
    'WHERE kind = ? ORDER BY seq',
    [kind],
  );
  expect(rows, isNotEmpty, reason: 'expected evidence_outbox row of kind $kind');
  final row = rows[index ?? 0];
  return {
    'seq': row['seq'],
    'kind': row['kind'],
    'created_at': row['created_at'],
    'payload': (jsonDecode(row['payload_json']! as String) as Map)
        .cast<String, Object?>(),
  };
}

Future<int> _outboxCount(BackupTestFixture fixture, String kind) async {
  final rows = await fixture.database.query(
    'SELECT COUNT(*) AS c FROM evidence_outbox WHERE kind = ?',
    [kind],
  );
  return (rows.single['c']! as num).toInt();
}

void main() {
  group('migration 1333', () {
    late BackupTestFixture fixture;
    setUp(() async => fixture = await createBackupFixture());
    tearDown(() async => fixture.dispose());

    test('applies on the real migration set with all E2 tables, columns and triggers', () async {
      final versions = await fixture.database.query(
        'SELECT version FROM schema_migrations WHERE version = 1333',
      );
      expect(versions, hasLength(1));

      for (final table in [
        'backup_snapshots',
        'backup_rotations',
        'backup_drill_runs',
        'evidence_outbox',
        'evidence_checkpoint',
        'delivery_tombstones',
        'departure_jobs',
      ]) {
        final rows = await fixture.database.query(
          "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
          [table],
        );
        expect(rows, hasLength(1), reason: 'table $table');
      }

      Future<Set<String>> columns(String table) async => {
        for (final row in await fixture.database.query('PRAGMA table_info($table)'))
          row['name']! as String,
      };

      final ledgerColumns = await columns('departure_ledger');
      expect(
        ledgerColumns,
        containsAll(['departed_at', 'rotation_due_at', 'state', 'progress_json']),
      );
      final receiptColumns = await columns('deletion_receipts');
      expect(
        receiptColumns,
        containsAll([
          'pending_cleanup_json',
          'failed_json',
          'retention_state',
        ]),
      );
      final snapshotColumns = await columns('backup_snapshots');
      expect(
        snapshotColumns,
        containsAll([
          'id',
          'created_at',
          'db_sha256',
          'tar_sha256',
          'age_sha256',
          'manifest_json',
          'target',
          'evidence_seq',
          'state',
          'failure_reason',
          'remote_verified',
          'path',
          'rotated_at',
        ]),
      );
      final jobColumns = await columns('departure_jobs');
      expect(
        jobColumns,
        containsAll([
          'account_id',
          'ai_disposition',
          'state',
          'cleaned_json',
          'pending_json',
          'failed_json',
          'retention_state',
          'receipt_json',
          'failure_reason',
          'created_at',
          'updated_at',
        ]),
      );

      final checkpoint = await fixture.database.query(
        'SELECT synced_seq FROM evidence_checkpoint WHERE id = 1',
      );
      expect(checkpoint.single['synced_seq'], 0);

      final triggers = await fixture.database.query(
        "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'e2_evidence_%' ORDER BY name",
      );
      expect(
        {for (final row in triggers) row['name']! as String},
        {
          'e2_evidence_account_departed_ledger',
          'e2_evidence_account_departed_receipt',
          'e2_evidence_account_disabled',
          'e2_evidence_device_revoked',
          'e2_evidence_delivery_receipt_proactive',
          'e2_evidence_delivery_receipt_writeback',
          'e2_evidence_owner_tombstone',
          'e2_evidence_owner_watermark_insert',
          'e2_evidence_owner_watermark_update',
          'e2_evidence_refresh_token_revoked',
          'e2_evidence_seq_deletion',
        },
      );
    });

    test('D18: an old database without 1333 upgrades additively and backfills departure columns', () async {
      final root = await fixture.root.createTemp('d18-');
      final oldPath = '${root.path}/host.sqlite';
      // 旧库：默认计划里 1333 之前的全部迁移（不含 E2 备份/证据表）。
      final legacyPlan = defaultMigrationPlan()
          .where((migration) => migration.version < 1333)
          .toList();
      final old = await SqliteDatabase.open(
        oldPath,
        migrations: legacyPlan,
      );
      await old.execute(
        'INSERT INTO account (id, display_name, kind, is_admin, disabled, '
        "password_hash, failed_passwords, locked_until) VALUES ('old-acc', 'Old', 'human', 0, 0, 'x', 0, 0)",
      );
      await old.execute(
        'INSERT INTO deletion_receipts (id, account_id, generated_at, object_counts, '
        "backup_rotation_due_at, ai_disposition) VALUES ('r-old', 'old-acc', "
        "'2026-11-01T00:00:00.000000Z', '{\"messages\":2}', '2026-12-01T00:00:00.000000Z', 'delete')",
      );
      await old.execute(
        'INSERT INTO departure_ledger (account_id, object_counts, moments_to_anonymize) '
        "VALUES ('old-acc', '{\"messages\":2}', 0)",
      );
      await old.close();

      final upgraded = await SqliteDatabase.open(
        oldPath,
        migrations: backupTestMigrations(),
      );
      try {
        final versions = await upgraded.query(
          'SELECT 1 FROM schema_migrations WHERE version = 1333',
        );
        expect(versions, hasLength(1));
        final ledger = await upgraded.query(
          'SELECT * FROM departure_ledger WHERE account_id = ?',
          ['old-acc'],
        );
        expect(ledger.single['object_counts'], '{"messages":2}');
        expect(ledger.single['departed_at'], '2026-11-01T00:00:00.000000Z');
        expect(ledger.single['rotation_due_at'], '2026-12-01T00:00:00.000000Z');
        expect(ledger.single['state'], 'done');
        expect(ledger.single['progress_json'], '{}');
        final receipt = await upgraded.query(
          'SELECT * FROM deletion_receipts WHERE id = ?',
          ['r-old'],
        );
        expect(receipt.single['pending_cleanup_json'], '{}');
        expect(receipt.single['failed_json'], '{}');
        expect(receipt.single['retention_state'], 'pendingRotation');
        // 旧库回填不产生证据行（没有发生新的删除/离开动作）。
        final outbox = await upgraded.query(
          'SELECT COUNT(*) AS c FROM evidence_outbox',
        );
        expect(outbox.single['c'], 0);
      } finally {
        await upgraded.close();
      }
    });
  });

  group('evidence-capture triggers', () {
    late BackupTestFixture fixture;
    setUp(() async {
      fixture = await createBackupFixture();
      await seedAccount(fixture, id: 'acc-a');
      await seedAccount(fixture, id: 'acc-b');
    });
    tearDown(() async => fixture.dispose());

    test('owner watermarks, tombstones and seq deletions mirror into evidence_outbox', () async {
      await fixture.database.execute(
        'INSERT INTO owner_delete_watermarks (owner_id, scope_key, kind, sequence, updated_at) '
        "VALUES ('acc-a', 'scope-1', 'message', 7, 1700000000000)",
      );
      final watermark = await _outboxRow(fixture, 'owner_watermark');
      expect(watermark['payload'], {
        'owner_id': 'acc-a',
        'scope_key': 'scope-1',
        'kind': 'message',
        'sequence': 7,
        'updated_at': 1700000000000,
      });
      expect(watermark['created_at'], isA<int>());
      expect(watermark['created_at'] as int, greaterThan(0));

      await fixture.database.execute(
        'INSERT INTO owner_delete_tombstones (owner_id, kind, item_id, scope_key, deleted_at) '
        "VALUES ('acc-a', 'message', 'm-1', 'scope-1', 1700000000001)",
      );
      await fixture.database.execute(
        'INSERT INTO owner_delete_tombstones (owner_id, kind, item_id, scope_key, deleted_at) '
        "VALUES ('acc-a', 'memory', 'mem-1', 'scope-1', 1700000000002)",
      );
      await fixture.database.execute(
        'INSERT INTO owner_delete_tombstones (owner_id, kind, item_id, scope_key, deleted_at) '
        "VALUES ('acc-a', 'owner', 'acc-a', 'scope-1', 1700000000003)",
      );
      expect((await _outboxRow(fixture, 'message_tombstone'))['payload'], {
        'owner_id': 'acc-a',
        'kind': 'message',
        'item_id': 'm-1',
        'scope_key': 'scope-1',
        'deleted_at': 1700000000001,
      });
      expect((await _outboxRow(fixture, 'memory_tombstone'))['payload'], {
        'owner_id': 'acc-a',
        'kind': 'memory',
        'item_id': 'mem-1',
        'scope_key': 'scope-1',
        'deleted_at': 1700000000002,
      });
      expect((await _outboxRow(fixture, 'owner_tombstone'))['payload'], {
        'owner_id': 'acc-a',
        'kind': 'owner',
        'item_id': 'acc-a',
        'scope_key': 'scope-1',
        'deleted_at': 1700000000003,
      });

      await fixture.database.execute(
        'INSERT INTO message_seq_deletions (conversation_id, seq, deleted_at) '
        "VALUES ('conv-1', 5, 1700000000004)",
      );
      expect((await _outboxRow(fixture, 'seq_deletion'))['payload'], {
        'conversation_id': 'conv-1',
        'seq': 5,
        'deleted_at': 1700000000004,
      });
    });

    test('account disable, device revoke and refresh token revoke are captured', () async {
      await seedDevice(fixture, accountId: 'acc-a', deviceId: 'dev-1');
      await fixture.database.execute(
        "UPDATE account SET disabled = 1 WHERE id = 'acc-a'",
      );
      expect((await _outboxRow(fixture, 'account_disabled'))['payload'], {
        'account_id': 'acc-a',
      });
      // 重复写 disabled=1 不产生新证据。
      final before = await _outboxCount(fixture, 'account_disabled');
      await fixture.database.execute(
        "UPDATE account SET disabled = 1 WHERE id = 'acc-a'",
      );
      expect(await _outboxCount(fixture, 'account_disabled'), before);

      await fixture.database.execute(
        "DELETE FROM device WHERE id = 'dev-1'",
      );
      expect((await _outboxRow(fixture, 'device_revoked'))['payload'], {
        'device_id': 'dev-1',
        'account_id': 'acc-a',
      });
      final tokenRows = await fixture.database.query(
        'SELECT device_id FROM refresh_token WHERE device_id = ?',
        ['dev-1'],
      );
      expect(tokenRows, isEmpty);
      expect((await _outboxRow(fixture, 'refresh_token_revoked'))['payload'], {
        'device_id': 'dev-1',
      });
    });

    test('proactive delivery receipt is captured with full slot/receipt fields', () async {
      await seedAiProfile(fixture, profileId: 'ai-1', aiAccountId: 'ai-acc-1');
      await seedProactiveSlot(
        fixture,
        slotId: 'slot-1',
        ownerId: 'acc-b',
        aiProfileId: 'ai-1',
        nominalAt: 1796000000000,
        dueAt: 1796000060000,
        validUntil: 1796003600000,
      );
      await seedProactiveReceipt(
        fixture,
        slotId: 'slot-1',
        ownerId: 'acc-b',
        aiProfileId: 'ai-1',
        clientMsgId: 'client-1',
        messageId: 'msg-1',
      );
      final row = await _outboxRow(fixture, 'delivery_receipt');
      expect(row['payload'], {
        'kind': 'proactive',
        'slot_id': 'slot-1',
        'owner_id': 'acc-b',
        'ai_profile_id': 'ai-1',
        'channel': 'rule_greeting',
        'local_day': '2026-12-04',
        'plan_slot': 60,
        'client_msg_id': 'client-1',
        'message_id': 'msg-1',
        'state': 'sent',
        'reason': null,
        'created_at': 1796000000000,
        'plan_id': 'plan-2026-12-04',
        'nominal_at': 1796000000000,
        'due_at': 1796000060000,
        'valid_until': 1796003600000,
        'plan_revision': 0,
      });
    });

    test('non-sent proactive receipts are not captured as delivery evidence', () async {
      await seedAiProfile(fixture, profileId: 'ai-1', aiAccountId: 'ai-acc-1');
      await seedProactiveSlot(
        fixture,
        slotId: 'slot-2',
        ownerId: 'acc-b',
        aiProfileId: 'ai-1',
      );
      await seedProactiveReceipt(
        fixture,
        slotId: 'slot-2',
        ownerId: 'acc-b',
        aiProfileId: 'ai-1',
        state: 'expired',
        messageId: null,
      );
      expect(await _outboxCount(fixture, 'delivery_receipt'), 0);
    });

    test('agent writeback receipt is captured with all NOT NULL columns', () async {
      await seedWritebackReceipt(fixture, operationKey: 'op-9');
      final payload = (await _outboxRow(fixture, 'delivery_receipt'))['payload']
          as Map<String, Object?>;
      expect(payload['kind'], 'agent_writeback');
      expect(payload['operation_key'], 'op-9');
      expect(payload['owner_id'], 'owner-1');
      expect(payload['ai_id'], 'ai-1');
      expect(payload['conversation_id'], 'conv-1');
      expect(payload['turn_key'], 'turn-1');
      expect(payload['part'], 'answer');
      expect(payload['stable_source_id'], 'src-1');
      expect(payload['session_id'], 'session-1');
      expect(payload['session_generation'], 1);
      expect(payload['auth_generation'], 0);
      expect(payload['digest'], sha256Hex(utf8.encode('op-9')));
      expect(payload['message_id'], 'msg-wb-1');
      expect(payload['message_seq'], 1);
      expect(payload['artifact_id'], isNull);
      expect(payload['artifact_version'], isNull);
      expect(payload['attachment_id'], isNull);
      expect(payload['created_at'], isA<String>());
    });

    test('departure receipt insert and ledger departure update emit account_departed evidence', () async {
      final departedAt = DateTime.utc(2026, 11, 1, 12);
      final dueAt = departedAt.add(const Duration(days: 30));
      await fixture.database.execute(
        'INSERT INTO deletion_receipts (id, account_id, generated_at, object_counts, '
        'backup_rotation_due_at, ai_disposition, pending_cleanup_json, failed_json, '
        'retention_state) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          'receipt-acc-a',
          'acc-a',
          departedAt.toIso8601String(),
          '{"messages":3}',
          dueAt.toIso8601String(),
          'delete',
          '{"shared":1}',
          '{"blobs":0}',
          'pendingRotation',
        ],
      );
      final receiptRow = await _outboxRow(fixture, 'account_departed');
      expect(receiptRow['payload'], {
        'account_id': 'acc-a',
        'receipt_id': 'receipt-acc-a',
        'departed_at': departedAt.toIso8601String(),
        'generated_at': departedAt.toIso8601String(),
        'ai_disposition': 'delete',
        'rotation_due_at': dueAt.toIso8601String(),
        'object_counts': '{"messages":3}',
        'retention_state': 'pendingRotation',
        'pending_cleanup_json': '{"shared":1}',
        'failed_json': '{"blobs":0}',
        'source': 'receipt',
      });

      await fixture.database.execute(
        'INSERT INTO departure_ledger (account_id, object_counts, moments_to_anonymize) '
        "VALUES ('acc-a', '{\"messages\":3}', 0)",
      );
      await fixture.database.execute(
        'UPDATE departure_ledger SET departed_at = ?, rotation_due_at = ?, state = ? '
        'WHERE account_id = ?',
        [
          departedAt.toIso8601String(),
          dueAt.toIso8601String(),
          'done',
          'acc-a',
        ],
      );
      final rows = await fixture.database.query(
        "SELECT payload_json FROM evidence_outbox WHERE kind = 'account_departed' ORDER BY seq",
      );
      expect(rows, hasLength(2));
      final ledgerPayload =
          (jsonDecode(rows.last['payload_json']! as String) as Map)
              .cast<String, Object?>();
      expect(ledgerPayload, {
        'account_id': 'acc-a',
        'departed_at': departedAt.toIso8601String(),
        'state': 'done',
        'rotation_due_at': dueAt.toIso8601String(),
        'source': 'ledger',
      });

      // 无变化的 UPDATE（rotation 幂等补写 state='done'）不产生新证据。
      await fixture.database.execute(
        "UPDATE departure_ledger SET state = 'done' WHERE account_id = 'acc-a' AND state <> 'done'",
      );
      expect(await _outboxCount(fixture, 'account_departed'), 2);
    });
  });
}
