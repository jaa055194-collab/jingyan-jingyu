/// R3/E2 T1 阻断故事（离开侧）：真实 SQLite 文件库 + 固定时钟。
///
/// T1 动作：A 离开并清理（冻结 → 撤销 → 清理 → 回执）；B 的待发排期消息随后
/// 正常投递一次。
///
/// T1 断言（离开侧归属 e2-departure；T2/T3 恢复侧由 e2-restore 覆盖）：
/// * 回执字段：cleaned 实际处理计数、pending（共享附件保留 + 备份待轮转）、
///   failed 为空、备份保留状态与轮转到期日、诚实口径；
/// * A 无设备/refresh token、账号不可登录（无有效凭证）；
/// * 共享附件（仍被 B/群的有效引用引用）保留：行 + blob + 引用 active；
/// * 独占附件与 blob 删除；
/// * A 的离开不影响 B 的排期/数据；B 的消息恰好投递一次且留有投递回执证据；
/// * 证据外发箱（1333 触发器，同事务）含 A 的删除墓碑/水位、`account_departed`、
///   撤权事件，以及 B 的 `delivery_receipt`；
/// * 重复 depart 返回已存回执，不重复清理/审计/证据。
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/backup_migrations.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/departure_job_store.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

List<Migration> _t1Migrations() {
  final plan = defaultMigrationPlan();
  final versions = <int>{for (final migration in plan) migration.version};
  return <Migration>[
    ...plan,
    for (final migration in backupMigrations)
      if (!versions.contains(migration.version)) migration,
  ];
}

void main() {
  late Directory dir;
  late Directory mediaDir;
  late SqliteDatabase db;
  late SqliteAuditLog audit;
  late DateTime now;

  Future<int> count(String table, [String? where, List<Object?> args = const []]) async {
    final rows = await db.query(
      'SELECT COUNT(*) AS c FROM $table${where == null ? '' : ' WHERE $where'}',
      args,
    );
    return (rows.single['c']! as num).toInt();
  }

  Future<List<Map<String, Object?>>> evidence(String kind) async {
    final rows = await db.query(
      'SELECT payload_json FROM evidence_outbox WHERE kind = ? ORDER BY seq',
      [kind],
    );
    return <Map<String, Object?>>[
      for (final row in rows)
        (jsonDecode(row['payload_json']! as String) as Map)
            .cast<String, Object?>(),
    ];
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-e2-t1-');
    mediaDir = Directory('${dir.path}/media')..createSync(recursive: true);
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: _t1Migrations(),
    );
    audit = SqliteAuditLog(db);
    now = DateTime.utc(2026, 12, 24, 10);
    final nowMs = now.millisecondsSinceEpoch;
    final nowIso = now.toIso8601String();

    Future<void> account(
      String id, {
      bool admin = false,
      String kind = 'human',
    }) => db.execute(
      'INSERT INTO account (id, display_name, kind, is_admin, disabled, '
      'password_hash, failed_passwords, locked_until) VALUES (?, ?, ?, ?, 0, ?, 0, 0)',
      [id, 'name-$id', kind, admin ? 1 : 0, kind == 'human' ? 'hash-$id' : null],
    );
    await account('admin', admin: true);
    await account('u-a');
    await account('u-b');
    await account('ai-a', kind: 'ai');
    await account('ai-b', kind: 'ai');
    await db.execute(
      "INSERT INTO ai_profile (id, account_id) VALUES ('prof-a', 'ai-a')",
    );
    await db.execute(
      "INSERT INTO ai_profile (id, account_id) VALUES ('prof-b', 'ai-b')",
    );
    await db.execute(
      "INSERT INTO ai_operator (ai_id, operator_id) VALUES ('ai-a', 'u-a')",
    );
    await db.execute(
      "INSERT INTO ai_operator (ai_id, operator_id) VALUES ('ai-b', 'u-b')",
    );

    Future<void> device(
      String id,
      String accountId,
      String accessHash,
      String refreshHash,
    ) async {
      await db.execute(
        'INSERT INTO device (id, account_id, device_name, access_hash, '
        'access_expires, last_used_at) VALUES (?, ?, ?, ?, ?, 0)',
        [id, accountId, 'dev-$id', accessHash, nowMs + 3600000],
      );
      await db.execute(
        'INSERT INTO refresh_token (device_id, token_hash, expires_at) '
        'VALUES (?, ?, ?)',
        [id, refreshHash, nowMs + 86400000],
      );
    }

    await device('d-a', 'u-a', 'hash-a', 'rhash-a');
    await device('d-b', 'u-b', 'hash-b', 'rhash-b');

    await db.execute(
      "INSERT INTO social_conversations (id, owner_account_id, name, "
      "history_visibility, created_at) VALUES ('g1', 'admin', 'group', 'all', 0)",
    );
    for (final member in ['admin', 'u-a', 'u-b']) {
      await db.execute(
        'INSERT INTO social_members (conversation_id, account_id, joined_at, '
        'first_visible_seq) VALUES (?, ?, 0, 1)',
        ['g1', member],
      );
    }
    await db.execute(
      'INSERT INTO messages (message_id, conversation_id, seq, sender_id, '
      "client_msg_id, kind, body, sent_at) VALUES ('m-a1', 'g1', 1, 'u-a', "
      "'c-m-a1', 'text', 'sealed-a-body', ?)",
      [nowIso],
    );
    await db.execute(
      'INSERT INTO messages (message_id, conversation_id, seq, sender_id, '
      "client_msg_id, kind, body, sent_at) VALUES ('m-b1', 'g1', 2, 'u-b', "
      "'c-m-b1', 'text', 'sealed-b-body', ?)",
      [nowIso],
    );
    await db.execute(
      "INSERT INTO message_heads (conversation_id, seq) VALUES ('g1', 2)",
    );

    await File('${mediaDir.path}/a-exclusive.bin').writeAsString('A-EXCLUSIVE');
    await File('${mediaDir.path}/shared-by-b.bin').writeAsString('SHARED-FOR-B');
    Future<void> attachment(String id, String owner, String relPath) => db.execute(
      'INSERT INTO attachments (id, owner_account_id, conversation_id, kind, mime, '
      "size, sha256, rel_path, extraction_status, created_at) VALUES (?, ?, 'g1', "
      "'image', 'image/png', 3, 'sha', ?, 'done', ?)",
      [id, owner, relPath, nowIso],
    );
    await attachment('att-exclusive', 'u-a', 'a-exclusive.bin');
    // A 上传、被群文件（B 仍可用）引用的共享对象。
    await attachment('att-shared', 'u-a', 'shared-by-b.bin');
    Future<void> ref(
      String id,
      String sourceKind,
      String sourceId,
      String attachmentId,
    ) => db.execute(
      'INSERT INTO content_refs (ref_id, source_kind, source_id, slot, '
      'attachment_id, scope_id, source_seq, revision, state, created_at, '
      "updated_at) VALUES (?, ?, ?, '0', ?, 'g1', NULL, 1, 'active', ?, ?)",
      [id, sourceKind, sourceId, attachmentId, nowIso, nowIso],
    );
    await ref('r-exclusive', 'message', 'm-a1', 'att-exclusive');
    await ref('r-shared', 'group_file', 'gf-b', 'att-shared');

    await db.execute(
      'INSERT INTO encrypted_memory (id, owning_operator_id, ai_profile_id, '
      'source_account_id, about_account_id, scope_key, tier, status, evidence, '
      'encrypted_body, created_at) VALUES '
      "('mem-a', 'u-a', 'prof-a', 'u-a', 'u-a', 'chat', 't1', 'active', "
      "'userStated', 'sealed-memory', ?)",
      [nowIso],
    );
    await db.execute(
      'INSERT INTO memory_source_messages (memory_id, source_message_id) '
      "VALUES ('mem-a', 'm-a1')",
    );
    await db.execute(
      'INSERT INTO moments (id, author_account_id, visibility, body, seq, '
      "created_at) VALUES ('mo-a', 'u-a', 'all', 'sealed-moment', 1, 1)",
    );
    await db.execute(
      'INSERT INTO providers (owner_id, id, name, base_url, encrypted_key, '
      "key_mask, enabled, capabilities) VALUES ('u-a', 'prov-a', 'Provider', "
      "'https://example.invalid/v1', 'sealed', 'sk-***', 1, '[]')",
    );
    await db.execute(
      'INSERT INTO usage_ledger (owner_id, ai_id, request_id, budget_day, '
      'offset_minutes, layer, capability, input_tokens, output_tokens, '
      'total_tokens, source_usage_unknown) VALUES '
      "('u-a', 'prof-a', 'req-a', '2026-12-24', 480, 'default', 'chat', '1', "
      "'2', '3', 0)",
    );

    Future<void> slot({
      required String id,
      required String owner,
      required String profile,
      required String channel,
      required int planSlot,
      required String state,
      required int leaseGeneration,
      String? executor,
      int? leaseUntil,
    }) => db.execute(
      'INSERT INTO proactive_slots (slot_id, owner_id, ai_profile_id, channel, '
      'plan_id, local_day, plan_slot, nominal_at, due_at, valid_until, '
      'plan_revision, state, executor, lease_generation, lease_until, '
      'attempt_count, quota_reserved, quota_scopes, created_at, updated_at) '
      "VALUES (?, ?, ?, ?, ?, '2026-12-24', ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, 0, "
      "'', ?, ?)",
      [
        id,
        owner,
        profile,
        channel,
        'plan-$id',
        planSlot,
        nowMs,
        nowMs + 60000,
        nowMs + 3600000,
        state,
        executor,
        leaseGeneration,
        leaseUntil,
        state == 'claimed' ? 1 : 0,
        nowMs,
        nowMs,
      ],
    );
    // A 在途的认领（离开时被冻结）。
    await slot(
      id: 'slot-a',
      owner: 'u-a',
      profile: 'prof-a',
      channel: 'rule_greeting',
      planSlot: 61,
      state: 'claimed',
      leaseGeneration: 4,
      executor: 'host',
      leaseUntil: nowMs + 300000,
    );
    // B 待发的排期消息（未到期、未投递）。
    await slot(
      id: 'slot-b',
      owner: 'u-b',
      profile: 'prof-b',
      channel: 'model_proactive',
      planSlot: 62,
      state: 'scheduled',
      leaseGeneration: 2,
    );
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  test('T1：A 离开并清理，B 的排期消息恰好投递一次；回执/授权/共享附件/证据', () async {
    final service = DepartureService(
      store: SqliteDepartureStore(database: db, mediaDir: mediaDir.path),
      clock: FakeClock(now),
      audit: audit,
    );

    final result = await service.depart(
      accountId: 'u-a',
      aiDisposition: AiDisposition.delete,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    final receipt = result.value;

    // --- 回执字段 -----------------------------------------------------------
    expect(receipt.accountId, 'u-a');
    expect(receipt.receiptId, 'departure-u-a');
    expect(receipt.generatedAt, now);
    expect(receipt.departedAt, now);
    expect(receipt.backupRotationDueAt, now.add(const Duration(days: 30)));
    expect(receipt.retentionState, BackupRetentionState.pendingRotation);
    expect(receipt.retention['state'], 'pendingRotation');
    expect(receipt.retention['retentionDays'], 30);
    expect(receipt.notice.contains('轮转后清除'), isTrue);
    expect(receipt.failed, isEmpty);
    expect(receipt.objectCounts['messages'], 1);
    expect(receipt.objectCounts['devices'], 1);
    expect(
      receipt.objectCounts['attachments'],
      1,
      reason: '只统计真实删除的独占附件，共享附件列入 pending',
    );
    expect(receipt.objectCounts['memories'], 1);
    expect(receipt.objectCounts['aiAccounts'], 1);
    expect(receipt.momentsAnonymized, 1);
    expect(receipt.cleaned['frozen'], containsPair('taskClaimsFrozen', 1));
    expect(receipt.cleaned['revoked'], {
      'accountDisabled': 1,
      'devicesRevoked': 1,
      'refreshTokensRevoked': 1,
      'executionGrantsRevoked': 0,
    });
    expect(receipt.cleaned['blobs'], {
      'total': 1,
      'deleted': 1,
      'alreadyAbsent': 0,
      'failed': 0,
      'notAttempted': 0,
    });
    final sharedPending = receipt.pending.singleWhere(
      (item) => item['kind'] == 'attachment',
    );
    expect(sharedPending['id'], 'att-shared');
    expect(sharedPending['reason'], 'sharedActiveReference');
    final backupPending = receipt.pending.singleWhere(
      (item) => item['kind'] == 'backup',
    );
    expect(backupPending['reason'], 'pendingRotation');
    expect(
      backupPending['rotationDueAt'],
      now.add(const Duration(days: 30)).toIso8601String(),
    );
    expect(jsonEncode(receipt.toJson()), isNot(contains('sealed-a-body')));
    expect(jsonEncode(receipt.toJson()), isNot(contains('A-EXCLUSIVE')));

    // --- A 无令牌/不可登录 ---------------------------------------------------
    expect(await count('account', "id = 'u-a'"), 0);
    expect(await count('device', "account_id = 'u-a'"), 0);
    expect(await count('refresh_token', "device_id = 'd-a'"), 0);
    expect(
      await count(
        'device',
        "access_hash = 'hash-a' AND access_expires > ?",
        [now.millisecondsSinceEpoch],
      ),
      0,
      reason: 'A 的 access token 不再匹配任何有效设备',
    );
    expect(await count('account', "id = 'ai-a'"), 0);
    expect(await count('ai_profile', "id = 'prof-a'"), 0);
    expect(await count('messages', "sender_id = 'u-a'"), 0);
    expect(await count('encrypted_memory', "id = 'mem-a'"), 0);
    expect(await count('moments', "id = 'mo-a'"), 0);
    expect(await count('providers', "owner_id = 'u-a'"), 0);
    expect(await count('usage_ledger', "owner_id = 'u-a'"), 0);
    expect(await count('attachments', "id = 'att-exclusive'"), 0);
    expect(await File('${mediaDir.path}/a-exclusive.bin').exists(), isFalse);
    expect(
      await count('content_refs', "ref_id = 'r-exclusive' AND state = 'deleted'"),
      1,
    );

    // --- 共享附件保留 -------------------------------------------------------
    expect(await count('attachments', "id = 'att-shared'"), 1);
    expect(await File('${mediaDir.path}/shared-by-b.bin').exists(), isTrue);
    expect(
      await count('content_refs', "ref_id = 'r-shared' AND state = 'active'"),
      1,
    );

    // --- A 的离开不触碰 B ----------------------------------------------------
    expect(await count('account', "id = 'u-b'"), 1);
    expect(await count('device', "id = 'd-b'"), 1);
    expect(await count('refresh_token', "device_id = 'd-b'"), 1);
    expect(await count('messages', "sender_id = 'u-b'"), 1);
    expect(
      await count(
        'proactive_slots',
        "slot_id = 'slot-b' AND state = 'scheduled' AND lease_generation = 2 "
        'AND executor IS NULL',
      ),
      1,
    );
    expect(
      await count('proactive_slots', "slot_id = 'slot-a'"),
      0,
      reason: 'A 的在途槽位先冻结（cleaned.frozen 计数）后随清理真实删除',
    );
    expect(await count('proactive_attempts', "slot_id = 'slot-a'"), 0);

    // --- B 的排期消息随后投递一次 -------------------------------------------
    final delivered = await db.transaction((tx) async {
      final committed = await tx.execute(
        "UPDATE proactive_slots SET state = 'committed', executor = NULL, "
        "lease_until = NULL, updated_at = ? WHERE slot_id = 'slot-b' "
        "AND state = 'scheduled' AND lease_generation = 2",
        [now.millisecondsSinceEpoch],
      );
      await tx.execute(
        'INSERT INTO messages (message_id, conversation_id, seq, sender_id, '
        "client_msg_id, kind, body, sent_at) VALUES ('m-b-proactive', 'g1', 3, "
        "'ai-b', 'proactive-slot-b', 'text', 'sealed-proactive-body', ?)",
        [now.toIso8601String()],
      );
      await tx.execute(
        "UPDATE message_heads SET seq = 3 WHERE conversation_id = 'g1'",
      );
      await tx.execute(
        'INSERT INTO proactive_receipts (slot_id, owner_id, ai_profile_id, '
        'channel, local_day, plan_slot, client_msg_id, message_id, state, '
        "created_at) VALUES ('slot-b', 'u-b', 'prof-b', 'model_proactive', "
        "'2026-12-24', 62, 'proactive-slot-b', 'm-b-proactive', 'sent', ?)",
        [now.millisecondsSinceEpoch],
      );
      return committed;
    });
    expect(delivered, 1);
    expect(
      await count('messages', "message_id = 'm-b-proactive'"),
      1,
      reason: 'B 恰好一条可见投递消息',
    );
    expect(
      await count(
        'proactive_receipts',
        "slot_id = 'slot-b' AND state = 'sent'",
      ),
      1,
    );
    // 第二次投递被唯一索引拒绝（不会重复投递）。
    await expectLater(
      db.execute(
        'INSERT INTO proactive_receipts (slot_id, owner_id, ai_profile_id, '
        'channel, local_day, plan_slot, client_msg_id, message_id, state, '
        "created_at) VALUES ('slot-b', 'u-b', 'prof-b', 'model_proactive', "
        "'2026-12-24', 62, 'proactive-slot-b-dup', 'm-b-proactive', 'sent', ?)",
        [now.millisecondsSinceEpoch],
      ),
      throwsA(anything),
    );
    expect(
      await count('messages', "message_id = 'm-b-proactive'"),
      1,
    );

    // --- 证据外发箱 ---------------------------------------------------------
    final departed = await evidence('account_departed');
    expect(departed, hasLength(2), reason: '回执 + 台账各一条 account_departed');
    expect(
      departed.map((entry) => entry['account_id']),
      everyElement('u-a'),
    );
    expect(await evidence('account_disabled'), hasLength(1));
    expect(
      (await evidence('device_revoked')).map((entry) => entry['account_id']),
      contains('u-a'),
    );
    expect(
      (await evidence('refresh_token_revoked')).map((entry) => entry['device_id']),
      contains('d-a'),
    );
    final messageTombstones = await evidence('message_tombstone');
    expect(
      messageTombstones.map((entry) => entry['item_id']),
      contains('m-a1'),
      reason: 'A 被删消息的墓碑',
    );
    expect(
      (await evidence('memory_tombstone')).map((entry) => entry['item_id']),
      contains('mem-a'),
    );
    expect(await evidence('owner_watermark'), isNotEmpty);
    final delivery = await evidence('delivery_receipt');
    expect(delivery, hasLength(1));
    expect(delivery.single['kind'], 'proactive');
    expect(delivery.single['slot_id'], 'slot-b');
    expect(delivery.single['owner_id'], 'u-b');
    expect(delivery.single['message_id'], 'm-b-proactive');

    // --- 离开台账/回执/作业 -------------------------------------------------
    final reader = SqliteDepartureJobStore(database: db);
    final ledger = await reader.readDepartureLedger();
    expect(ledger, hasLength(1));
    expect(ledger.single['account_id'], 'u-a');
    expect(ledger.single['state'], 'done');
    expect(ledger.single['departed_at'], now.toIso8601String());
    final receipts = await reader.readDeletionReceipts();
    expect(receipts, hasLength(1));
    expect(receipts.single['retention_state'], 'pendingRotation');
    expect((await reader.readDepartureJobs()).single['state'], 'done');
    expect(
      await count(
        'audit_log',
        "action = 'account.departure' AND target_id = 'u-a'",
      ),
      1,
    );

    // --- 重复 depart：返回已存回执，无二次清理/证据/审计 ---------------------
    final outboxBefore = await count('evidence_outbox');
    final again = await service.depart(
      accountId: 'u-a',
      aiDisposition: AiDisposition.delete,
    );
    expect(again.isOk, isTrue);
    expect(again.value.toJson(), receipt.toJson());
    expect(await count('evidence_outbox'), outboxBefore);
    expect(await evidence('account_departed'), hasLength(2));
    expect(await evidence('delivery_receipt'), hasLength(1));
    expect(
      await count(
        'audit_log',
        "action = 'account.departure' AND target_id = 'u-a'",
      ),
      1,
    );
    // B 的投递结果与 A 的离开回执互不干扰。
    expect(await count('messages', "message_id = 'm-b-proactive'"), 1);
    expect(await count('messages', "sender_id = 'u-b'"), 1);
  });
}
