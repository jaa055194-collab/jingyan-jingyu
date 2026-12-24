/// R3/E2 FR-64：持久化离开作业 / 清理 / 回执的直接 SQLite 测试。
///
/// 覆盖：
/// * 离开顺序：预检 → 冻结认领 → 撤销授权/设备令牌 → 清理 → blob → 回执；
/// * 真实逐表清理 + 共享附件按有效引用保留 + 独占 blob 删除；
/// * 回执字段（cleaned/pending/failed 原因、备份保留状态与轮转到期日、诚实口径）；
/// * 重复离开幂等：返回已存回执、不重复清理/审计/证据；
/// * 步骤边界中断（quiescing/revoking/purging/blobs/receipting）后 resume 恰好完成一次；
/// * blob 删除失败逐项报告、resume 重试并刷新回执（同 receiptId、不重复证据）；
/// * 预检拒绝（管理员带 AI）发生在冻结/撤销之前，零副作用；
/// * 无 1333 迁移的旧/缩减 schema 退化路径仍可完成离开（兼容既有测试）。
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/backup_migrations.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/departure_job.dart';
import 'package:jingyu_host/src/lifecycle/departure_job_store.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

/// 默认宿主迁移计划 + 1333（尚未登记进计划时补上；已登记则去重）。
List<Migration> e2DepartureMigrations() {
  final plan = defaultMigrationPlan();
  final versions = <int>{for (final migration in plan) migration.version};
  return <Migration>[
    ...plan,
    for (final migration in backupMigrations)
      if (!versions.contains(migration.version)) migration,
  ];
}

class _Ctx {
  _Ctx({
    required this.dir,
    required this.db,
    required this.mediaDir,
    required this.now,
  });

  final Directory dir;
  final SqliteDatabase db;
  final Directory mediaDir;
  final DateTime now;

  SqliteDepartureStore get store =>
      SqliteDepartureStore(database: db, mediaDir: mediaDir.path);
  SqliteAuditLog get audit => SqliteAuditLog(db);

  Future<int> count(String table, [String? where, List<Object?> args = const []]) async {
    final rows = await db.query(
      'SELECT COUNT(*) AS c FROM $table${where == null ? '' : ' WHERE $where'}',
      args,
    );
    return (rows.single['c']! as num).toInt();
  }

  Future<List<Map<String, Object?>>> rows(
    String sql, [
    List<Object?> args = const [],
  ]) => db.query(sql, args);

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
}

Future<_Ctx> _openFixture({bool claims = true}) async {
  final dir = await Directory.systemTemp.createTemp('jingyu-e2-departure-');
  final mediaDir = Directory('${dir.path}/media')..createSync(recursive: true);
  final db = await SqliteDatabase.open(
    '${dir.path}/host.sqlite',
    migrations: e2DepartureMigrations(),
  );
  final ctx = _Ctx(
    dir: dir,
    db: db,
    mediaDir: mediaDir,
    now: DateTime.utc(2026, 12, 24, 10),
  );
  await _seed(ctx, claims: claims);
  return ctx;
}

Future<void> _seed(_Ctx c, {bool claims = true}) async {
  final db = c.db;
  final nowMs = c.now.millisecondsSinceEpoch;
  final nowIso = c.now.toIso8601String();

  Future<void> account(String id, {bool admin = false, String kind = 'human'}) =>
      db.execute(
        'INSERT INTO account (id, display_name, kind, is_admin, disabled, '
        'password_hash, failed_passwords, locked_until) '
        'VALUES (?, ?, ?, ?, 0, ?, 0, 0)',
        [
          id,
          'name-$id',
          kind,
          admin ? 1 : 0,
          kind == 'human' ? 'hash-$id' : null,
        ],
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
  final messages = <(String, int, String)>[
    ('m-a1', 1, 'u-a'),
    ('m-a2', 2, 'u-a'),
    ('m-b1', 3, 'u-b'),
    ('m-admin', 4, 'admin'),
  ];
  for (final message in messages) {
    await db.execute(
      'INSERT INTO messages (message_id, conversation_id, seq, sender_id, '
      "client_msg_id, kind, body, sent_at) VALUES (?, 'g1', ?, ?, ?, 'text', "
      "'sealed-message-body', ?)",
      [message.$1, message.$2, message.$3, 'c-${message.$1}', nowIso],
    );
  }
  await db.execute(
    "INSERT INTO message_heads (conversation_id, seq) VALUES ('g1', 4)",
  );

  await File('${c.mediaDir.path}/a-exclusive.bin').writeAsString(
    'EXCLUSIVE-BLOB-CONTENT',
  );
  await File('${c.mediaDir.path}/shared.bin').writeAsString(
    'SHARED-BLOB-CONTENT',
  );
  await File('${c.mediaDir.path}/b-own.bin').writeAsString('B-BLOB-CONTENT');

  Future<void> attachment(
    String id,
    String owner,
    String relPath,
  ) => db.execute(
    'INSERT INTO attachments (id, owner_account_id, conversation_id, kind, mime, '
    "size, sha256, rel_path, extraction_status, created_at) VALUES (?, ?, 'g1', "
    "'image', 'image/png', 3, 'sha', ?, 'done', ?)",
    [id, owner, relPath, nowIso],
  );
  await attachment('att-excl', 'u-a', 'a-exclusive.bin');
  await attachment('att-shared', 'u-a', 'shared.bin');
  await attachment('att-b', 'u-b', 'b-own.bin');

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
  // A 的消息附件引用（A 离开时其消息被删 → 引用失效、独占对象删除）。
  await ref('r-excl-msg', 'message', 'm-a1', 'att-excl');
  // 群文件对 A 上传对象的有效引用（B/群仍可用 → 共享对象保留、不删字节）。
  await ref('r-shared-gf', 'group_file', 'gf-1', 'att-shared');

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
    'INSERT INTO model_bindings (owner_id, ai_profile_id, capability, '
    "provider_id, model) VALUES ('u-a', 'prof-a', 'chat', 'prov-a', 'model-x')",
  );
  await db.execute(
    'INSERT INTO usage_ledger (owner_id, ai_id, request_id, budget_day, '
    'offset_minutes, layer, capability, input_tokens, output_tokens, '
    'total_tokens, source_usage_unknown) VALUES '
    "('u-a', 'prof-a', 'req-a', '2026-12-24', 480, 'default', 'chat', '1', "
    "'2', '3', 0)",
  );
  await db.execute(
    'INSERT INTO life_state (owner_id, ai_profile_id, last_heartbeat_at, '
    'last_activity_at, activity, location, energy, mood, presence, focus) '
    "VALUES ('u-a', 'prof-a', ?, ?, 'reading', 'home', 50, 'calm', "
    "'available', 50)",
    [nowIso, nowIso],
  );
  if (!claims) return;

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
    "'' , ?, ?)",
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
  await slot(
    id: 'slot-a-scheduled',
    owner: 'u-a',
    profile: 'prof-a',
    channel: 'rule_greeting',
    planSlot: 60,
    state: 'scheduled',
    leaseGeneration: 3,
  );
  await slot(
    id: 'slot-a-claimed',
    owner: 'u-a',
    profile: 'prof-a',
    channel: 'model_proactive',
    planSlot: 61,
    state: 'claimed',
    leaseGeneration: 5,
    executor: 'host',
    leaseUntil: nowMs + 300000,
  );
  await slot(
    id: 'slot-b-scheduled',
    owner: 'u-b',
    profile: 'prof-b',
    channel: 'rule_greeting',
    planSlot: 62,
    state: 'scheduled',
    leaseGeneration: 2,
  );
  await db.execute(
    'INSERT INTO proactive_attempts (slot_id, attempt_no, lease_generation, '
    'request_id, started_at, call_issued, outcome, usage_state) VALUES '
    "('slot-a-claimed', 1, 5, 'req-claim-a', ?, 1, 'pending', 'none')",
    [nowMs],
  );
  await db.execute(
    'INSERT INTO agent_schedules (id, owner_id, ai_id, schema_version, prompt, '
    'due_at, recurrence, enabled, allowed_tool_ids, budget_caps, last_run_id, '
    'last_status, last_fired_at, created_at, updated_at) VALUES '
    "('sched-a', 'u-a', 'prof-a', 1, 'sealed-prompt', ?, 'once', 1, '[]', "
    "'{}', NULL, NULL, NULL, ?, ?)",
    [nowIso, nowIso, nowIso],
  );
  await db.execute(
    'INSERT INTO agent_schedules (id, owner_id, ai_id, schema_version, prompt, '
    'due_at, recurrence, enabled, allowed_tool_ids, budget_caps, last_run_id, '
    'last_status, last_fired_at, created_at, updated_at) VALUES '
    "('sched-b', 'u-b', 'prof-b', 1, 'sealed-prompt', ?, 'once', 1, '[]', "
    "'{}', NULL, NULL, NULL, ?, ?)",
    [nowIso, nowIso, nowIso],
  );

  Future<void> run(
    String id,
    String owner,
    String profile,
    String aiAccount,
    String status, {
    String? completedAt,
  }) => db.execute(
    'INSERT INTO agent_runs (id, owner_id, ai_id, ai_account_id, '
    'conversation_id, source_message_id, status, policy_revision, '
    'tools_executed, error_code, final_message_id, created_at, updated_at, '
    "completed_at) VALUES (?, ?, ?, ?, 'g1', ?, ?, 1, 0, NULL, NULL, ?, ?, ?)",
    [
      id,
      owner,
      profile,
      aiAccount,
      'src-$id',
      status,
      nowIso,
      nowIso,
      completedAt,
    ],
  );
  await run('run-a-queued', 'u-a', 'prof-a', 'ai-a', 'queued');
  await run('run-a-running', 'u-a', 'prof-a', 'ai-a', 'running');
  await run('run-a-awaiting', 'u-a', 'prof-a', 'ai-a', 'awaiting_approval');
  await run('run-a-done', 'u-a', 'prof-a', 'ai-a', 'completed', completedAt: nowIso);
  await run('run-b', 'u-b', 'prof-b', 'ai-b', 'running');

  Future<void> approval(String id, String runId) => db.execute(
    'INSERT INTO agent_approvals (id, run_id, tool_call_id, tool_name, tier, '
    'arguments_summary, status, decision, created_at, expires_at, resolved_at) '
    "VALUES (?, ?, ?, 'tool', 'write', 'summary', 'pending', NULL, ?, ?, NULL)",
    [id, runId, 'tc-$id', nowIso, nowMs + 600000],
  );
  await approval('ap-a', 'run-a-running');
  await approval('ap-b', 'run-b');

  // B1 执行授权 + 持久长任务（在途执行资格 / 待执行任务）。
  await db.execute(
    'INSERT INTO execution_grants (scope_key, owner_account_id, ai_id, '
    "grant_version, revoked_at, updated_at) VALUES "
    "('grant-a', 'u-a', NULL, 1, NULL, ?), ('grant-b', 'u-b', NULL, 1, NULL, ?)",
    [nowIso, nowIso],
  );
  Future<void> durableTask(
    String id,
    String owner,
    String grant,
    String status,
  ) => db.execute(
    'INSERT INTO durable_tasks (business_id, owner_account_id, ai_id, '
    'target_kind, target_id, executor_id, input_digest, grant_scope, '
    'grant_version, status, progress_json, receipt_id, receipt_json, '
    'result_digest, last_error_code, created_at, updated_at, completed_at) '
    "VALUES (?, ?, NULL, 'export', ?, 'exec', 'digest', ?, 1, ?, '{}', "
    "?, ?, ?, NULL, ?, ?, ?)",
    [
      id,
      owner,
      'target-$id',
      grant,
      status,
      status == 'completed' ? 'receipt-$id' : null,
      status == 'completed' ? '{}' : null,
      status == 'completed' ? 'result-$id' : null,
      nowIso,
      nowIso,
      status == 'completed' ? nowIso : null,
    ],
  );
  await durableTask('task-a-pending', 'u-a', 'grant-a', 'pending');
  await durableTask('task-a-running', 'u-a', 'grant-a', 'running');
  await durableTask('task-a-done', 'u-a', 'grant-a', 'completed');
  await durableTask('task-b-running', 'u-b', 'grant-b', 'running');
}

Future<_Ctx> _fresh() async {
  final ctx = await _openFixture();
  addTearDown(() async {
    await ctx.db.close();
    await ctx.dir.delete(recursive: true);
  });
  return ctx;
}

DepartureService _service(
  _Ctx c, {
  Future<void> Function(DepartureJobStep step)? onBeforeStep,
}) {
  final clock = FakeClock(c.now);
  final job = DepartureJob(
    store: c.store,
    clock: clock,
    audit: c.audit,
    onBeforeStep: onBeforeStep,
  );
  return DepartureService(store: c.store, clock: clock, audit: c.audit, job: job);
}

Future<DepartureReceipt> _departOk(
  DepartureService service,
  String accountId, {
  AiDisposition disposition = AiDisposition.delete,
}) async {
  final result = await service.depart(
    accountId: accountId,
    aiDisposition: disposition,
  );
  expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  return result.value;
}

void main() {
  late _Ctx c;

  setUp(() async {
    c = await _fresh();
  });

  group('离开顺序与真实清理', () {
    test('预检→冻结→撤销→清理→blob→回执：每步边界状态可核对，晚到投递被拒', () async {
      final observed = <String, Map<String, Object?>>{};
      Future<Map<String, Object?>> snapshot() async {
        final account = await c.rows(
          "SELECT disabled FROM account WHERE id = 'u-a'",
        );
        final device = await c.rows(
          "SELECT access_expires FROM device WHERE id = 'd-a'",
        );
        final slot = await c.rows(
          "SELECT state, lease_generation, executor FROM proactive_slots "
          "WHERE slot_id = 'slot-a-scheduled'",
        );
        final sched = await c.rows(
          "SELECT enabled, generation FROM agent_schedules WHERE id = 'sched-a'",
        );
        final run = await c.rows(
          "SELECT status FROM agent_runs WHERE id = 'run-a-running'",
        );
        final durableTask = await c.rows(
          "SELECT status FROM durable_tasks WHERE business_id = 'task-a-running'",
        );
        final durableDone = await c.rows(
          "SELECT status FROM durable_tasks WHERE business_id = 'task-a-done'",
        );
        final grant = await c.rows(
          "SELECT revoked_at FROM execution_grants WHERE scope_key = 'grant-a'",
        );
        final job = await SqliteDepartureJobStore(database: c.db).read('u-a');
        return <String, Object?>{
          'aDisabled': account.isEmpty ? null : account.single['disabled'],
          'aDeviceExpires': device.isEmpty ? null : device.single['access_expires'],
          'aRefreshTokens': await c.count('refresh_token', "device_id = 'd-a'"),
          'aMessages': await c.count('messages', "sender_id = 'u-a'"),
          'aSlotState': slot.isEmpty ? null : slot.single['state'],
          'aSlotLeaseGeneration':
              slot.isEmpty ? null : slot.single['lease_generation'],
          'aSlotExecutor': slot.isEmpty ? null : slot.single['executor'],
          'aSchedEnabled': sched.isEmpty ? null : sched.single['enabled'],
          'aSchedGeneration': sched.isEmpty ? null : sched.single['generation'],
          'aRunStatus': run.isEmpty ? null : run.single['status'],
          'aDurableTask': durableTask.isEmpty
              ? null
              : durableTask.single['status'],
          'aDurableDoneTask': durableDone.isEmpty
              ? null
              : durableDone.single['status'],
          'aGrantRevokedAt': grant.isEmpty ? null : grant.single['revoked_at'],
          'exclusiveBlob': await File(
            '${c.mediaDir.path}/a-exclusive.bin',
          ).exists(),
          'exclusiveAttachment': await c.count(
            'attachments',
            "id = 'att-excl'",
          ),
          'jobState': job?.state,
          'receiptRows': await c.count(
            'deletion_receipts',
            "account_id = 'u-a'",
          ),
          'ledgerRows': await c.count('departure_ledger', "account_id = 'u-a'"),
          'auditRows': await c.count(
            'audit_log',
            "action = 'account.departure' AND target_id = 'u-a'",
          ),
        };
      }

      final service = _service(
        c,
        onBeforeStep: (step) async {
          observed[step.name] = await snapshot();
          if (step == DepartureJobStep.purging) {
            // 撤销之后、清理之前：晚到的调度认领必须失败（槽位已 terminal，
            // 旧租约代次失效），设备 access token 已过期、refresh token 已删。
            final lateClaim = await c.db.execute(
              "UPDATE proactive_slots SET state = 'claimed', executor = 'late', "
              "lease_generation = lease_generation WHERE slot_id = "
              "'slot-a-scheduled' AND state = 'scheduled'",
            );
            expect(lateClaim, 0, reason: '冻结后不得再认领新任务');
            final usableDevices = await c.count(
              'device',
              "access_hash = 'hash-a' AND access_expires > ?",
              [c.now.millisecondsSinceEpoch],
            );
            expect(usableDevices, 0, reason: '撤销后旧 access token 不可用');
          }
        },
      );

      final receipt = await _departOk(service, 'u-a');

      final beforePreflight = observed['preflight']!;
      expect(beforePreflight['aDisabled'], 0);
      expect(beforePreflight['aRefreshTokens'], 1);
      expect(beforePreflight['aMessages'], 2);
      expect(beforePreflight['aSlotState'], 'scheduled');
      expect(beforePreflight['aSlotLeaseGeneration'], 3);
      expect(beforePreflight['aSchedEnabled'], 1);
      expect(beforePreflight['aSchedGeneration'], 1);
      expect(beforePreflight['aRunStatus'], 'running');
      expect(beforePreflight['aDurableTask'], 'running');
      expect(beforePreflight['aDurableDoneTask'], 'completed');
      expect(beforePreflight['aGrantRevokedAt'], isNull);
      expect(beforePreflight['exclusiveBlob'], isTrue);
      expect(beforePreflight['exclusiveAttachment'], 1);
      expect(beforePreflight['jobState'], isNull);
      expect(beforePreflight['receiptRows'], 0);
      expect(beforePreflight['ledgerRows'], 0);
      expect(beforePreflight['auditRows'], 0);

      // 预检在事务内回滚：进入 quiescing 前业务状态与预检前完全一致；此时已
      // 通过预检并建立作业行（state='cleaning'，尚未冻结）。
      expect(observed['quiescing'], {
        ...beforePreflight,
        'jobState': 'cleaning',
      });

      // 冻结已提交、撤销尚未：认领冻结/调度停用/运行取消，但账号仍可用。
      final beforeRevoke = observed['revoking']!;
      expect(beforeRevoke['aSlotState'], 'terminal');
      expect(beforeRevoke['aSlotLeaseGeneration'], 4);
      expect(beforeRevoke['aSlotExecutor'], isNull);
      expect(beforeRevoke['aSchedEnabled'], 0);
      expect(beforeRevoke['aSchedGeneration'], 2);
      expect(beforeRevoke['aRunStatus'], 'cancelled');
      expect(
        beforeRevoke['aDurableTask'],
        'cancelled',
        reason: '在途持久任务在冻结阶段取消',
      );
      expect(
        beforeRevoke['aDurableDoneTask'],
        'completed',
        reason: '终态持久任务不被改写',
      );
      expect(
        beforeRevoke['aGrantRevokedAt'],
        isNull,
        reason: '执行授权在撤销阶段才失效',
      );
      expect(beforeRevoke['aDisabled'], 0);
      expect(beforeRevoke['aRefreshTokens'], 1);
      expect(beforeRevoke['aMessages'], 2);
      expect(beforeRevoke['exclusiveBlob'], isTrue);
      expect(beforeRevoke['jobState'], 'frozen');

      // 撤销已提交、清理尚未：账号停用、refresh token 删除、设备 token 失效，
      // 但设备行与业务数据仍保留（由 purge 真实删除并计数）。
      final beforePurge = observed['purging']!;
      expect(beforePurge['aDisabled'], 1);
      expect(beforePurge['aDeviceExpires'], 0);
      expect(beforePurge['aRefreshTokens'], 0);
      expect(beforePurge['aMessages'], 2);
      expect(beforePurge['exclusiveAttachment'], 1);
      expect(beforePurge['exclusiveBlob'], isTrue);
      expect(
        beforePurge['aGrantRevokedAt'],
        isNotNull,
        reason: '在途执行资格（B1 执行授权）在撤销阶段已失效',
      );
      expect(beforePurge['jobState'], 'frozen');
      expect(beforePurge['receiptRows'], 0);
      expect(beforePurge['ledgerRows'], 0);

      // 清理已提交、blob 尚未删：账号/数据行已真实删除，blob 留给 blobs 步骤。
      final beforeBlobs = observed['blobs']!;
      expect(beforeBlobs['aDisabled'], isNull, reason: '账号行已真实删除');
      expect(beforeBlobs['aDeviceExpires'], isNull);
      expect(beforeBlobs['aMessages'], 0);
      expect(beforeBlobs['exclusiveAttachment'], 0);
      expect(beforeBlobs['aDurableTask'], isNull, reason: 'A 的持久任务已删除');
      expect(beforeBlobs['aGrantRevokedAt'], isNull, reason: 'A 的执行授权已删除');
      expect(beforeBlobs['exclusiveBlob'], isTrue);
      expect(beforeBlobs['jobState'], 'cleaning');
      expect(beforeBlobs['receiptRows'], 0);
      expect(beforeBlobs['ledgerRows'], 0);

      // blob 已删、回执尚未落盘。
      final beforeReceipt = observed['receipting']!;
      expect(beforeReceipt['exclusiveBlob'], isFalse);
      expect(beforeReceipt['jobState'], 'cleaning');
      expect(beforeReceipt['receiptRows'], 0);
      expect(beforeReceipt['ledgerRows'], 0);
      expect(beforeReceipt['auditRows'], 0);

      // 完成后：回执/台账/作业/审计/证据齐备。
      final finalSnap = await snapshot();
      expect(finalSnap['exclusiveBlob'], isFalse);
      expect(finalSnap['jobState'], 'done');
      expect(finalSnap['receiptRows'], 1);
      expect(finalSnap['ledgerRows'], 1);
      expect(finalSnap['auditRows'], 1);
      expect(await c.evidence('account_departed'), hasLength(2));
      expect(receipt.pending, isNotEmpty);
    });

    test('真实清理：A 数据/AI/令牌/独占附件删除，共享附件与 B 数据保留，回执字段如实', () async {
      // 自动装配：DepartureService 检测到 SqliteDepartureStore 即委托持久化作业。
      final service = DepartureService(
        store: c.store,
        clock: FakeClock(c.now),
        audit: c.audit,
      );
      final receipt = await _departOk(service, 'u-a');

      // --- 回执身份/时间/口径 -------------------------------------------------
      expect(receipt.accountId, 'u-a');
      expect(receipt.receiptId, 'departure-u-a');
      expect(receipt.generatedAt, c.now);
      expect(receipt.departedAt, c.now);
      expect(
        receipt.backupRotationDueAt,
        c.now.add(const Duration(days: 30)),
      );
      expect(receipt.aiDisposition, AiDisposition.delete);
      expect(receipt.notice, DepartureService.honestNotice);
      expect(receipt.notice.contains('轮转后清除'), isTrue);
      expect(receipt.notice.contains('瞬间'), isFalse);
      expect(receipt.retentionState, BackupRetentionState.pendingRotation);
      expect(receipt.retention['state'], 'pendingRotation');
      expect(receipt.retention['retentionDays'], 30);
      expect(
        receipt.retention['rotationDueAt'],
        c.now.add(const Duration(days: 30)).toIso8601String(),
      );

      // --- 实际处理计数（cleaned） -------------------------------------------
      expect(receipt.objectCounts['messages'], 2);
      expect(receipt.objectCounts['devices'], 1);
      expect(receipt.objectCounts['attachments'], 1, reason: '只计真实删除的独占附件');
      expect(receipt.objectCounts['memories'], 1);
      expect(receipt.objectCounts['aiAccounts'], 1);
      expect(receipt.objectCounts['providerConfigs'], 1);
      expect(receipt.objectCounts['modelBindings'], 1);
      expect(receipt.objectCounts['usageRecords'], 1);
      expect(receipt.objectCounts['lifeStates'], 1);
      expect(receipt.objectCounts['groupsOwned'], isNull);
      expect(receipt.momentsAnonymized, 1);
      expect(
        receipt.totalObjects,
        receipt.objectCounts.values.fold<int>(0, (sum, value) => sum + value),
      );
      expect(receipt.cleaned['counts'], receipt.objectCounts);
      expect(receipt.cleaned['momentsAnonymized'], 1);
      expect(receipt.cleaned['frozen'], {
        'taskClaimsFrozen': 2,
        'inFlightAttemptsRevoked': 1,
        'schedulesDisabled': 1,
        'runsCancelled': 3,
        'approvalsExpired': 1,
        'durableTasksCancelled': 2,
      });
      expect(receipt.cleaned['revoked'], {
        'accountDisabled': 1,
        'devicesRevoked': 1,
        'refreshTokensRevoked': 1,
        'executionGrantsRevoked': 1,
      });
      expect(receipt.cleaned['blobs'], {
        'total': 1,
        'deleted': 1,
        'alreadyAbsent': 0,
        'failed': 0,
        'notAttempted': 0,
      });
      expect(receipt.cleaned['retainedSharedCount'], 1);
      expect(receipt.cleaned['purgedAt'], c.now.toIso8601String());

      // --- 未决项（pending）与失败项（failed） --------------------------------
      expect(receipt.failed, isEmpty);
      expect(receipt.pending, hasLength(2));
      final sharedPending = receipt.pending.singleWhere(
        (item) => item['kind'] == 'attachment',
      );
      expect(sharedPending['id'], 'att-shared');
      expect(sharedPending['relPath'], 'shared.bin');
      expect(sharedPending['reason'], 'sharedActiveReference');
      expect(sharedPending['activeRefs'], 1);
      expect(sharedPending['action'], 'retained');
      final backupPending = receipt.pending.singleWhere(
        (item) => item['kind'] == 'backup',
      );
      expect(backupPending['id'], 'backups');
      expect(backupPending['reason'], 'pendingRotation');
      expect(
        backupPending['rotationDueAt'],
        c.now.add(const Duration(days: 30)).toIso8601String(),
      );
      expect(backupPending['retentionDays'], 30);

      // --- 回执不含正文字段/内容 ----------------------------------------------
      final json = receipt.toJson();
      final encoded = jsonEncode(json);
      expect(json.containsKey('body'), isFalse);
      expect(json.containsKey('text'), isFalse);
      expect(encoded.contains('sealed-message-body'), isFalse);
      expect(encoded.contains('EXCLUSIVE-BLOB-CONTENT'), isFalse);
      expect(encoded.contains('SHARED-BLOB-CONTENT'), isFalse);
      expect(encoded.contains('sealed-memory'), isFalse);
      expect(encoded.contains('hash-a'), isFalse);
      expect(encoded.contains('rhash-a'), isFalse);

      // --- 数据库：A 的账号/令牌/AI/业务数据全部真实删除 ----------------------
      Future<void> expectZero(String table, String where, List<Object?> args) async {
        expect(
          await c.count(table, where, args),
          0,
          reason: '$table 应无残留行',
        );
      }

      await expectZero('account', "id = 'u-a'", const []);
      await expectZero('account', "id = 'ai-a'", const []);
      await expectZero('ai_profile', "id = 'prof-a'", const []);
      await expectZero('ai_operator', "operator_id = 'u-a'", const []);
      await expectZero('device', "id = 'd-a'", const []);
      await expectZero('refresh_token', "device_id = 'd-a'", const []);
      await expectZero('messages', "sender_id = 'u-a'", const []);
      await expectZero('attachments', "id = 'att-excl'", const []);
      await expectZero('encrypted_memory', "id = 'mem-a'", const []);
      await expectZero('moments', "id = 'mo-a'", const []);
      await expectZero('providers', "owner_id = 'u-a'", const []);
      await expectZero('model_bindings', "owner_id = 'u-a'", const []);
      await expectZero('usage_ledger', "owner_id = 'u-a'", const []);
      await expectZero('life_state', "owner_id = 'u-a'", const []);
      await expectZero('social_members', "account_id = 'u-a'", const []);

      // 独占 blob 已删；共享 blob 与 B 的 blob 保留。
      expect(await File('${c.mediaDir.path}/a-exclusive.bin').exists(), isFalse);
      expect(await File('${c.mediaDir.path}/shared.bin').exists(), isTrue);
      expect(await File('${c.mediaDir.path}/b-own.bin').exists(), isTrue);

      // 共享附件保留、引用仍 active；独占附件引用标记 deleted。
      expect(await c.count('attachments', "id = 'att-shared'"), 1);
      expect(
        await c.count(
          'content_refs',
          "ref_id = 'r-shared-gf' AND state = 'active'",
        ),
        1,
      );
      expect(await c.count('attachments', "id = 'att-b'"), 1);
      expect(
        await c.count(
          'content_refs',
          "ref_id = 'r-excl-msg' AND state = 'deleted'",
        ),
        1,
        reason: '独占附件引用标记 deleted，附件行与 blob 已删',
      );

      // --- B 的数据/调度/设备不受影响 -----------------------------------------
      expect(await c.count('account', "id = 'u-b'"), 1);
      expect(await c.count('messages', "sender_id = 'u-b'"), 1);
      expect(await c.count('device', "id = 'd-b' AND access_expires > ?", [
        c.now.millisecondsSinceEpoch,
      ]), 1);
      expect(await c.count('refresh_token', "device_id = 'd-b'"), 1);
      expect(await c.count('ai_operator', "ai_id = 'ai-b'"), 1);
      expect(
        await c.count(
          'proactive_slots',
          "slot_id = 'slot-b-scheduled' AND state = 'scheduled' "
          'AND lease_generation = 2',
        ),
        1,
      );
      expect(
        await c.count(
          'agent_schedules',
          "id = 'sched-b' AND enabled = 1 AND generation = 1",
        ),
        1,
      );
      expect(
        await c.count(
          'agent_runs',
          "id = 'run-b' AND status = 'running'",
        ),
        1,
      );
      expect(
        await c.count(
          'agent_approvals',
          "id = 'ap-b' AND status = 'pending'",
        ),
        1,
      );

      // --- A 的认领/调度/运行：冻结后由清理真实删除（计数见 cleaned.frozen）----
      expect(await c.count('proactive_slots', "owner_id = 'u-a'"), 0);
      expect(await c.count('proactive_attempts', "slot_id = 'slot-a-claimed'"), 0);
      expect(await c.count('agent_schedules', "owner_id = 'u-a'"), 0);
      expect(await c.count('agent_runs', "owner_id = 'u-a'"), 0);
      expect(await c.count('agent_approvals', "id = 'ap-a'"), 0);
      expect(await c.count('ai_profile', "id = 'prof-a'"), 0);
      // B1：A 的持久任务/事件/执行授权全部真实删除；B 的保留。
      expect(await c.count('durable_tasks', "owner_account_id = 'u-a'"), 0);
      expect(await c.count('durable_task_events', "owner_account_id = 'u-a'"), 0);
      expect(await c.count('execution_grants', "owner_account_id = 'u-a'"), 0);
      expect(
        await c.count(
          'durable_tasks',
          "business_id = 'task-b-running' AND status = 'running'",
        ),
        1,
      );
      expect(
        await c.count(
          'execution_grants',
          "scope_key = 'grant-b' AND revoked_at IS NULL",
        ),
        1,
      );

      // --- 离开台账/删除回执/离开作业 -----------------------------------------
      final jobRow = await SqliteDepartureJobStore(database: c.db).read('u-a');
      expect(jobRow, isNotNull);
      expect(jobRow!.state, 'done');
      expect(jobRow.aiDisposition, 'delete');
      expect(jobRow.retentionState, 'pendingRotation');
      expect(jobRow.failureReason, isNull);
      expect(jobRow.receiptJson, isNotNull);
      expect(jobRow.receiptJson, isNot(contains('sealed-message-body')));
      expect(jobRow.cleaned['counts'], receipt.objectCounts);
      expect(jobRow.pending, receipt.pending);
      expect(jobRow.failed, isEmpty);

      final ledger = await c.rows(
        "SELECT * FROM departure_ledger WHERE account_id = 'u-a'",
      );
      expect(ledger, hasLength(1));
      expect(ledger.single['state'], 'done');
      expect(ledger.single['departed_at'], c.now.toIso8601String());
      expect(
        ledger.single['rotation_due_at'],
        c.now.add(const Duration(days: 30)).toIso8601String(),
      );
      expect(jsonDecode(ledger.single['object_counts']! as String), receipt.objectCounts);
      expect(ledger.single['moments_to_anonymize'], 1);
      final progress = jsonDecode(ledger.single['progress_json']! as String) as Map;
      expect((progress['steps'] as Map)['quiescing'], 'done');
      expect((progress['steps'] as Map)['receipting'], 'done');

      final receipts = await c.rows(
        "SELECT * FROM deletion_receipts WHERE account_id = 'u-a'",
      );
      expect(receipts, hasLength(1));
      expect(receipts.single['id'], 'departure-u-a');
      expect(receipts.single['generated_at'], c.now.toIso8601String());
      expect(receipts.single['ai_disposition'], 'delete');
      expect(receipts.single['retention_state'], 'pendingRotation');
      expect(
        receipts.single['backup_rotation_due_at'],
        c.now.add(const Duration(days: 30)).toIso8601String(),
      );
      expect(
        jsonDecode(receipts.single['pending_cleanup_json']! as String),
        receipt.pending,
      );
      expect(jsonDecode(receipts.single['failed_json']! as String), isEmpty);

      // --- 审计恰好一次且只含元数据 -------------------------------------------
      final auditRows = await c.rows(
        "SELECT meta FROM audit_log WHERE action = 'account.departure' "
        "AND target_id = 'u-a'",
      );
      expect(auditRows, hasLength(1));
      final meta = jsonDecode(auditRows.single['meta']! as String) as Map;
      expect(meta['totalObjects'], receipt.totalObjects);
      expect(meta['aiDisposition'], 'delete');
      expect(meta['retentionState'], 'pendingRotation');
      expect(meta['pendingCount'], 2);
      expect(meta['failedCount'], 0);
      expect(auditRows.single['meta'], isNot(contains('sealed-message-body')));

      // --- 证据外发箱（同事务触发器） -----------------------------------------
      final departed = await c.evidence('account_departed');
      expect(departed, hasLength(2));
      expect(
        departed.where((entry) => entry['source'] == 'receipt').single['receipt_id'],
        'departure-u-a',
      );
      expect(
        departed.where((entry) => entry['source'] == 'ledger').single['state'],
        'done',
      );
      expect(await c.evidence('account_disabled'), hasLength(1));
      expect(await c.evidence('device_revoked'), hasLength(1));
      expect(
        (await c.evidence('refresh_token_revoked'))
            .map((entry) => entry['device_id']),
        contains('d-a'),
      );
      expect(await c.evidence('message_tombstone'), isNotEmpty);
      expect(await c.evidence('memory_tombstone'), isNotEmpty);
      expect(await c.evidence('owner_watermark'), isNotEmpty);
      expect(await c.evidence('seq_deletion'), isNotEmpty);

      // --- 作业状态可读（管理端/验收） ----------------------------------------
      final status = await service.jobStatus('u-a');
      expect(status, isNotNull);
      expect(status!.state, 'done');
      expect(status.receipt?.receiptId, 'departure-u-a');
      expect(status.receipt?.objectCounts, receipt.objectCounts);
      expect(status.toJson()['retentionState'], 'pendingRotation');
    });

    test('共享附件按有效引用保留，独占附件删除；回执 cleaned 不虚报共享为已删', () async {
      final service = _service(c);
      final receipt = await _departOk(service, 'u-a');
      expect(receipt.objectCounts['attachments'], 1);
      expect(receipt.pending.where((item) => item['kind'] == 'attachment'), hasLength(1));
      expect(receipt.failed, isEmpty);
      // 只有一条 blob 被处理（独占），共享 blob 未列入。
      expect(receipt.cleaned['blobs'], containsPair('total', 1));
      expect(await File('${c.mediaDir.path}/shared.bin').exists(), isTrue);
      expect(await File('${c.mediaDir.path}/a-exclusive.bin').exists(), isFalse);
    });
  });

  group('幂等与重复离开', () {
    test('重复 depart 返回已存回执：不重复清理/审计/证据', () async {
      final service = _service(c);
      final first = await _departOk(service, 'u-a');
      final evidenceBefore = await c.rows(
        'SELECT kind, seq FROM evidence_outbox ORDER BY seq',
      );
      final second = await _departOk(service, 'u-a');
      final third = await _departOk(service, 'u-a');

      for (final again in [second, third]) {
        expect(again.receiptId, first.receiptId);
        expect(again.generatedAt, first.generatedAt);
        expect(again.departedAt, first.departedAt);
        expect(again.backupRotationDueAt, first.backupRotationDueAt);
        expect(again.objectCounts, first.objectCounts);
        expect(again.momentsAnonymized, first.momentsAnonymized);
        expect(again.cleaned, first.cleaned);
        expect(again.pending, first.pending);
        expect(again.failed, first.failed);
        expect(again.retentionState, first.retentionState);
        expect(again.toJson(), first.toJson());
      }
      // 无第二次清理：回执仍是首次真实计数（不是零计数），证据/审计/台账不增。
      expect(second.objectCounts['messages'], 2);
      expect(await c.count('deletion_receipts', "account_id = 'u-a'"), 1);
      expect(await c.count('departure_ledger', "account_id = 'u-a'"), 1);
      expect(
        await c.count(
          'audit_log',
          "action = 'account.departure' AND target_id = 'u-a'",
        ),
        1,
      );
      expect(await c.evidence('account_departed'), hasLength(2));
      expect(await c.evidence('device_revoked'), hasLength(1));
      final evidenceAfter = await c.rows(
        'SELECT kind, seq FROM evidence_outbox ORDER BY seq',
      );
      expect(evidenceAfter, evidenceBefore, reason: '重复离开不追加证据');
      expect(await c.evidence('owner_watermark'), isNotEmpty);
    });

    test('resume 已完成且无失败项：no-op 返回同一回执，不追加证据/审计', () async {
      final service = _service(c);
      final first = await _departOk(service, 'u-a');
      final outboxBefore = await c.rows(
        'SELECT COUNT(*) AS c FROM evidence_outbox',
      );
      final resumed = await service.resumeDeparture('u-a');
      expect(resumed.isOk, isTrue);
      expect(resumed.value.toJson(), first.toJson());
      expect(
        await c.count('audit_log', "action = 'account.departure'"),
        1,
      );
      final outboxAfter = await c.rows(
        'SELECT COUNT(*) AS c FROM evidence_outbox',
      );
      expect(outboxAfter.single['c'], outboxBefore.single['c']);
      expect(await c.count('deletion_receipts', "account_id = 'u-a'"), 1);
    });

    test('resume 无作业返回 notFound；空账号标识返回 invalidArgument', () async {
      final service = _service(c);
      final missing = await service.resumeDeparture('u-a');
      expect(missing.isErr, isTrue);
      expect(missing.failureOrNull!.code, FailureCode.notFound);
      final blank = await service.depart(
        accountId: '  ',
        aiDisposition: AiDisposition.delete,
      );
      expect(blank.failureOrNull!.code, FailureCode.invalidArgument);
      final blankResume = await service.resumeDeparture('  ');
      expect(blankResume.failureOrNull!.code, FailureCode.invalidArgument);
      expect(await service.jobStatus('u-a'), isNull);
      expect(await service.jobStatus('  '), isNull);
    });
  });

  group('中断恢复（步骤边界故障注入）', () {
    for (final step in const [
      DepartureJobStep.quiescing,
      DepartureJobStep.revoking,
      DepartureJobStep.purging,
      DepartureJobStep.blobs,
      DepartureJobStep.receipting,
    ]) {
      test('在 ${step.name} 前中断：失败无回执，resume 恰好完成一次且计数不丢', () async {
        var inject = true;
        final service = _service(
          c,
          onBeforeStep: (current) async {
            if (inject && current == step) {
              throw StateError('injected-crash-before-${step.name}');
            }
          },
        );

        final failed = await service.depart(
          accountId: 'u-a',
          aiDisposition: AiDisposition.delete,
        );
        expect(failed.isErr, isTrue);
        expect(failed.failureOrNull!.code, FailureCode.internal);
        final jobAfterCrash =
            await SqliteDepartureJobStore(database: c.db).read('u-a');
        expect(jobAfterCrash, isNotNull);
        expect(jobAfterCrash!.state, 'failed');
        expect(jobAfterCrash.failureReason, 'internal_error:StateError');
        expect(jobAfterCrash.isDone, isFalse);
        expect(await c.count('deletion_receipts', "account_id = 'u-a'"), 0);
        expect(await c.count('departure_ledger', "account_id = 'u-a'"), 0);
        expect(
          await c.count(
            'audit_log',
            "action = 'account.departure' AND target_id = 'u-a'",
          ),
          0,
        );

        // 恢复：仅继续缺失步骤。
        inject = false;
        final resumed = await service.resumeDeparture('u-a');
        expect(resumed.isOk, isTrue, reason: '${resumed.failureOrNull}');
        final receipt = resumed.value;
        expect(receipt.objectCounts['messages'], 2, reason: '计数不得丢失为零');
        expect(receipt.objectCounts['devices'], 1);
        expect(receipt.objectCounts['attachments'], 1);
        expect(receipt.momentsAnonymized, 1);
        expect(receipt.cleaned['blobs'], containsPair('deleted', 1));
        expect(receipt.cleaned['frozen'], containsPair('taskClaimsFrozen', 2));
        expect(receipt.cleaned['revoked'], containsPair('devicesRevoked', 1));
        expect(receipt.pending.where((item) => item['kind'] == 'backup'), hasLength(1));
        expect(receipt.failed, isEmpty);
        expect(await c.count('messages', "sender_id = 'u-a'"), 0);
        expect(await c.count('account', "id = 'u-a'"), 0);
        expect(await File('${c.mediaDir.path}/a-exclusive.bin').exists(), isFalse);
        expect(await File('${c.mediaDir.path}/shared.bin').exists(), isTrue);
        expect(await c.count('deletion_receipts', "account_id = 'u-a'"), 1);
        expect(await c.count('departure_ledger', "account_id = 'u-a'"), 1);
        expect(
          await c.count(
            'audit_log',
            "action = 'account.departure' AND target_id = 'u-a'",
          ),
          1,
        );
        expect(await c.evidence('account_departed'), hasLength(2));
        final doneJob =
            await SqliteDepartureJobStore(database: c.db).read('u-a');
        expect(doneJob!.state, 'done');
        expect(doneJob.failureReason, isNull);
        expect(doneJob.receiptJson, isNotNull);

        // 再次 resume：no-op（同一回执、无新证据/审计/回执行）。
        final outboxBefore = await c.rows(
          'SELECT COUNT(*) AS c FROM evidence_outbox',
        );
        final again = await service.resumeDeparture('u-a');
        expect(again.isOk, isTrue);
        expect(again.value.toJson(), receipt.toJson());
        expect(await c.count('deletion_receipts', "account_id = 'u-a'"), 1);
        expect(
          await c.count(
            'audit_log',
            "action = 'account.departure' AND target_id = 'u-a'",
          ),
          1,
        );
        expect(await c.evidence('account_departed'), hasLength(2));
        final outboxAfter = await c.rows(
          'SELECT COUNT(*) AS c FROM evidence_outbox',
        );
        expect(outboxAfter.single['c'], outboxBefore.single['c']);
      });
    }

    test('预检前中断：不建作业行、零副作用；重新 depart 正常完成', () async {
      var inject = true;
      final service = _service(
        c,
        onBeforeStep: (step) async {
          if (inject && step == DepartureJobStep.preflight) {
            throw StateError('injected-crash-before-preflight');
          }
        },
      );
      final failed = await service.depart(
        accountId: 'u-a',
        aiDisposition: AiDisposition.delete,
      );
      expect(failed.isErr, isTrue);
      expect(failed.failureOrNull!.code, FailureCode.internal);
      expect(await SqliteDepartureJobStore(database: c.db).read('u-a'), isNull);
      expect(await c.count('account', "id = 'u-a' AND disabled = 0"), 1);
      expect(await c.count('refresh_token', "device_id = 'd-a'"), 1);
      expect(await c.count('messages', "sender_id = 'u-a'"), 2);
      expect(
        await c.count(
          'proactive_slots',
          "slot_id = 'slot-a-scheduled' AND state = 'scheduled'",
        ),
        1,
      );
      expect(await c.count('deletion_receipts', "account_id = 'u-a'"), 0);
      expect(await c.count('departure_ledger', "account_id = 'u-a'"), 0);
      expect(
        await c.count('audit_log', "action = 'account.departure'"),
        0,
      );
      // 重新 depart（非 resume：没有作业行可恢复）。
      inject = false;
      final retried = await _departOk(service, 'u-a');
      expect(retried.objectCounts['messages'], 2);
      expect(retried.cleaned['frozen'], containsPair('runsCancelled', 3));
    });

    test('失败后再次 depart 会从缺失步骤续跑，随后重复 depart 返回同一回执', () async {
      var inject = true;
      final service = _service(
        c,
        onBeforeStep: (step) async {
          if (inject && step == DepartureJobStep.purging) {
            throw StateError('injected-crash-before-purging');
          }
        },
      );
      final failed = await service.depart(
        accountId: 'u-a',
        aiDisposition: AiDisposition.delete,
      );
      expect(failed.isErr, isTrue);
      inject = false;
      final resumed = await _departOk(service, 'u-a');
      expect(resumed.objectCounts['messages'], 2);
      expect(resumed.cleaned['frozen'], containsPair('taskClaimsFrozen', 2));
      expect(resumed.cleaned['revoked'], containsPair('devicesRevoked', 1));
      expect(await c.evidence('account_departed'), hasLength(2));
      final again = await _departOk(service, 'u-a');
      expect(again.toJson(), resumed.toJson());
      expect(await c.evidence('account_departed'), hasLength(2));
      expect(
        await c.count(
          'audit_log',
          "action = 'account.departure' AND target_id = 'u-a'",
        ),
        1,
      );
    });
  });

  group('blob 删除失败与重试', () {
    test('blob 删除失败如实进 failed/pending；resume 重试成功后刷新回执，不重复清理/证据', () async {
      // 把独占 blob 路径做成目录（含子文件）→ 不是普通文件，删除失败但可恢复。
      final blobPath = '${c.mediaDir.path}/a-exclusive.bin';
      await File(blobPath).delete();
      await Directory(blobPath).create();
      await File('$blobPath/blocker.txt').writeAsString('blocker');

      final service = _service(c);
      final receipt = await _departOk(service, 'u-a');
      expect(receipt.failed, hasLength(1));
      final failedBlob = receipt.failed.single;
      expect(failedBlob['kind'], 'blob');
      expect(failedBlob['id'], 'att-excl');
      expect(failedBlob['relPath'], 'a-exclusive.bin');
      expect(failedBlob['reason'], 'notARegularFile');
      final pendingBlob = receipt.pending.singleWhere(
        (item) => item['kind'] == 'blob',
      );
      expect(pendingBlob['id'], 'att-excl');
      expect(pendingBlob['reason'], 'blobDeleteFailedAwaitingRetry');
      expect(pendingBlob['detail'], 'notARegularFile');
      expect(pendingBlob['action'], 'retry');
      expect(receipt.cleaned['blobs'], {
        'total': 1,
        'deleted': 0,
        'alreadyAbsent': 0,
        'failed': 1,
        'notAttempted': 0,
      });
      // 数据库清理已提交，作业仍算完成（回执如实记录失败项）。
      expect(await c.count('account', "id = 'u-a'"), 0);
      expect(await c.count('attachments', "id = 'att-excl'"), 0);
      final doneJob = await SqliteDepartureJobStore(database: c.db).read('u-a');
      expect(doneJob!.state, 'done');
      expect(doneJob.failed, hasLength(1));
      final receipts = await c.rows(
        "SELECT failed_json FROM deletion_receipts WHERE account_id = 'u-a'",
      );
      expect(jsonDecode(receipts.single['failed_json']! as String), hasLength(1));

      // 障碍仍在：resume 重试未改变结果 → 返回已存回执（同 receiptId/时间）。
      final stillBlocked = await service.resumeDeparture('u-a');
      expect(stillBlocked.isOk, isTrue);
      expect(stillBlocked.value.failed, hasLength(1));
      expect(stillBlocked.value.receiptId, 'departure-u-a');
      expect(await c.evidence('account_departed'), hasLength(2));

      // 障碍移除后再 resume：重试成功，刷新回执（同 receiptId/时间），失败项清空。
      await Directory(blobPath).delete(recursive: true);
      final refreshed = await service.resumeDeparture('u-a');
      expect(refreshed.isOk, isTrue);
      final fixed = refreshed.value;
      expect(fixed.receiptId, receipt.receiptId);
      expect(fixed.generatedAt, receipt.generatedAt);
      expect(fixed.departedAt, receipt.departedAt);
      expect(fixed.backupRotationDueAt, receipt.backupRotationDueAt);
      expect(fixed.failed, isEmpty);
      expect(fixed.pending.where((item) => item['kind'] == 'blob'), isEmpty);
      expect(fixed.cleaned['blobs'], {
        'total': 1,
        'deleted': 0,
        'alreadyAbsent': 1,
        'failed': 0,
        'notAttempted': 0,
      });
      // 不重复清理/审计/证据；回执行仍一条且已更新。
      expect(await c.count('deletion_receipts', "account_id = 'u-a'"), 1);
      expect(await c.count('departure_ledger', "account_id = 'u-a'"), 1);
      expect(
        await c.count(
          'audit_log',
          "action = 'account.departure' AND target_id = 'u-a'",
        ),
        1,
      );
      expect(await c.evidence('account_departed'), hasLength(2));
      final finalJob = await SqliteDepartureJobStore(database: c.db).read('u-a');
      expect(finalJob!.state, 'done');
      expect(finalJob.failed, isEmpty);
      // 再次 resume 为 no-op。
      final noop = await service.resumeDeparture('u-a');
      expect(noop.isOk, isTrue);
      expect(noop.value.toJson(), fixed.toJson());
    });

    test('未装配 mediaDir：blob 标记未尝试（pending），不虚报删除/失败', () async {
      final store = SqliteDepartureStore(database: c.db);
      final service = DepartureService(
        store: store,
        clock: FakeClock(c.now),
        audit: c.audit,
      );
      final receipt = await _departOk(service, 'u-a');
      expect(receipt.failed, isEmpty);
      final pendingBlob = receipt.pending.singleWhere(
        (item) => item['kind'] == 'blob',
      );
      expect(pendingBlob['reason'], 'blobDeleteNotAttempted');
      expect(pendingBlob['detail'], 'mediaDirectoryUnconfigured');
      expect(receipt.cleaned['blobs'], {
        'total': 1,
        'deleted': 0,
        'alreadyAbsent': 0,
        'failed': 0,
        'notAttempted': 1,
      });
      expect(await File('${c.mediaDir.path}/a-exclusive.bin').exists(), isTrue);
      final retried = await service.resumeDeparture('u-a');
      expect(retried.isOk, isTrue);
      expect(retried.value.failed, isEmpty);
    });
  });

  group('预检拒绝零副作用', () {
    test('管理员带 AI 且 transfer：409 拒绝且不冻结/不撤销/不写回执/不建作业', () async {
      // 把 admin 变成带 AI 的管理员（唯一管理员）。
      await c.db.execute(
        "INSERT INTO account (id, display_name, kind, is_admin, disabled, "
        "password_hash, failed_passwords, locked_until) VALUES "
        "('ai-admin', 'admin-ai', 'ai', 0, 0, NULL, 0, 0)",
      );
      await c.db.execute(
        "INSERT INTO ai_profile (id, account_id) VALUES ('prof-admin', 'ai-admin')",
      );
      await c.db.execute(
        "INSERT INTO ai_operator (ai_id, operator_id) VALUES ('ai-admin', 'admin')",
      );
      await c.db.execute(
        "INSERT INTO device (id, account_id, device_name, access_hash, "
        "access_expires, last_used_at) VALUES ('d-admin', 'admin', 'dev', "
        "'hash-admin', ?, 0)",
        [c.now.millisecondsSinceEpoch + 3600000],
      );
      await c.db.execute(
        "INSERT INTO refresh_token (device_id, token_hash, expires_at) "
        "VALUES ('d-admin', 'rhash-admin', ?)",
        [c.now.millisecondsSinceEpoch + 86400000],
      );

      final service = _service(c);
      final result = await service.depart(
        accountId: 'admin',
        aiDisposition: AiDisposition.transfer,
      );
      expect(result.isErr, isTrue);
      expect(result.failureOrNull!.code, FailureCode.conflict);
      // 零副作用：账号仍启用、设备/令牌仍有效、无作业/回执/台账/审计/证据。
      expect(await c.count('account', "id = 'admin' AND disabled = 0"), 1);
      expect(await c.count('refresh_token', "device_id = 'd-admin'"), 1);
      expect(
        await c.count(
          'device',
          "id = 'd-admin' AND access_hash = 'hash-admin' "
          'AND access_expires > ?',
          [c.now.millisecondsSinceEpoch],
        ),
        1,
      );
      expect(await SqliteDepartureJobStore(database: c.db).read('admin'), isNull);
      expect(await service.jobStatus('admin'), isNull);
      expect(await c.count('deletion_receipts', "account_id = 'admin'"), 0);
      expect(await c.count('departure_ledger', "account_id = 'admin'"), 0);
      expect(await c.count('audit_log', "action = 'account.departure'"), 0);
      expect(await c.evidence('account_departed'), isEmpty);
      expect(await c.evidence('account_disabled'), isEmpty);
      expect(await c.count('ai_operator', "ai_id = 'ai-admin'"), 1);
    });

    test('persona 不可变历史阻塞 delete：拒绝且不冻结/不撤销、无回执', () async {
      final nowIso = c.now.toIso8601String();
      await c.db.execute(
        'INSERT INTO persona_cards (ai_profile_id, owner_id, version, locked, '
        "encrypted_card) VALUES ('prof-a', 'u-a', 1, 0, 'sealed-card')",
      );
      await c.db.execute(
        'INSERT INTO persona_history (id, owner_id, ai_profile_id, version, '
        'kind, actor_id, at, locked_before, locked_after, reverts_change_id, '
        'encrypted_before, encrypted_after, encrypted_diff, encrypted_reason, '
        "encrypted_evidence) VALUES ('ph-1', 'u-a', 'prof-a', 1, "
        "'initialize', 'u-a', ?, NULL, 0, NULL, 'sealed', 'sealed', 'sealed', "
        "'sealed', 'sealed')",
        [nowIso],
      );
      final service = _service(c);
      final result = await service.depart(
        accountId: 'u-a',
        aiDisposition: AiDisposition.delete,
      );
      expect(result.isErr, isTrue);
      expect(result.failureOrNull!.code, FailureCode.conflict);
      expect(await c.count('account', "id = 'u-a' AND disabled = 0"), 1);
      expect(await c.count('refresh_token', "device_id = 'd-a'"), 1);
      expect(await c.count('messages', "sender_id = 'u-a'"), 2);
      expect(await SqliteDepartureJobStore(database: c.db).read('u-a'), isNull);
      expect(await c.count('deletion_receipts', "account_id = 'u-a'"), 0);
      expect(await c.count('departure_ledger', "account_id = 'u-a'"), 0);
      expect(await c.count('audit_log', "action = 'account.departure'"), 0);
    });
  });

  group('回放/核对读取器', () {
    test('readDepartureEvidence 暴露离开台账/回执/作业；旧库缺列也安全返回', () async {
      final service = _service(c);
      final receipt = await _departOk(service, 'u-a');
      final reader = SqliteDepartureJobStore(database: c.db);
      final evidence = await reader.readDepartureEvidence();
      final ledger = (evidence['departureLedger']! as List).cast<Map<String, Object?>>();
      expect(ledger, hasLength(1));
      expect(ledger.single['account_id'], 'u-a');
      expect(ledger.single['state'], 'done');
      expect(ledger.single['departed_at'], c.now.toIso8601String());
      expect(
        ledger.single['rotation_due_at'],
        c.now.add(const Duration(days: 30)).toIso8601String(),
      );
      final receipts =
          (evidence['deletionReceipts']! as List).cast<Map<String, Object?>>();
      expect(receipts, hasLength(1));
      expect(receipts.single['id'], 'departure-u-a');
      expect(receipts.single['retention_state'], 'pendingRotation');
      expect(receipts.single['pending_cleanup_json'], isNotNull);
      expect(receipts.single['failed_json'], isNotNull);
      final jobs =
          (evidence['departureJobs']! as List).cast<Map<String, Object?>>();
      expect(jobs, hasLength(1));
      expect(jobs.single['account_id'], 'u-a');
      expect(jobs.single['state'], 'done');
      final stored = await reader.readStoredReceipt('u-a');
      expect(stored, isNotNull);
      expect(stored!['receiptId'], receipt.receiptId);
      expect(stored['pending'], receipt.pending);
      expect(await reader.readStoredReceipt('u-b'), isNull);
    });
  });

  group('无 1333 迁移（旧/缩减 schema）退化路径', () {
    test('仍先预检再冻结/撤销/清理并返回回执；不写作业/回执/台账，读取器安全返回', () async {
      final dir = await Directory.systemTemp.createTemp(
        'jingyu-e2-departure-legacy-',
      );
      final mediaDir = Directory('${dir.path}/media')..createSync(recursive: true);
      final db = await SqliteDatabase.open(
        '${dir.path}/host.sqlite',
        migrations: <Migration>[
          for (final migration in defaultMigrationPlan())
            if (migration.version != 1333) migration,
        ],
      );
      addTearDown(() async {
        await db.close();
        await dir.delete(recursive: true);
      });
      final ctx = _Ctx(
        dir: dir,
        db: db,
        mediaDir: mediaDir,
        now: DateTime.utc(2026, 12, 24, 10),
      );
      await _seed(ctx);
      final service = DepartureService(
        store: ctx.store,
        clock: FakeClock(ctx.now),
        audit: ctx.audit,
      );

      final receipt = await _departOk(service, 'u-a');
      expect(receipt.objectCounts['messages'], 2);
      expect(receipt.objectCounts['devices'], 1);
      expect(receipt.cleaned['blobs'], containsPair('deleted', 1));
      expect(receipt.cleaned['frozen'], containsPair('taskClaimsFrozen', 2));
      expect(receipt.cleaned['revoked'], containsPair('devicesRevoked', 1));
      expect(receipt.retentionState, BackupRetentionState.pendingRotation);
      expect(await ctx.count('account', "id = 'u-a'"), 0);
      expect(await ctx.count('messages', "sender_id = 'u-a'"), 0);
      expect(await File('${mediaDir.path}/a-exclusive.bin').exists(), isFalse);
      expect(await File('${mediaDir.path}/shared.bin').exists(), isTrue);
      expect(await ctx.count('attachments', "id = 'att-shared'"), 1);
      expect(await service.jobStatus('u-a'), isNull);
      expect(await ctx.count('deletion_receipts', "account_id = 'u-a'"), 0);
      expect(await ctx.count('departure_ledger', "account_id = 'u-a'"), 0);
      expect(await ctx.count('audit_log', "action = 'account.departure'"), 1);
      final reader = SqliteDepartureJobStore(database: db);
      expect(await reader.readDepartureLedger(), isEmpty);
      expect(await reader.readDeletionReceipts(), isEmpty);
      expect(await reader.readDepartureJobs(), isEmpty);
      expect(await reader.read('u-a'), isNull);
      // resume 在无作业 schema 下无持久作业可恢复。
      final resumed = await service.resumeDeparture('u-a');
      expect(resumed.failureOrNull?.code, FailureCode.notFound);
    });
  });
}
