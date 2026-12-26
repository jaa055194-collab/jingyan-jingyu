/// R3/G8 old-Agent data inventory / freeze verification probe.
///   inventory: seed a synthetic legacy Agent fixture and dump counts + digests
///   verify   : seed the same fixture, then boot the default host twice and
///              prove no old run/schedule/approval/usage row changes.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

const _tables = <String>[
  'agent_runs',
  'agent_run_events',
  'agent_approvals',
  'agent_schedules',
  'agent_policies',
  'agent_model_usage',
  'usage_ledger',
  'owner_files',
];

Future<String> digest(Database db, String table) async {
  final rows = await db.query('SELECT * FROM $table ORDER BY rowid');
  return sha256.convert(utf8.encode(jsonEncode(rows))).toString();
}

Future<Map<String, Object?>> snapshot(Database db) async {
  final counts = <String, int>{};
  final digests = <String, String>{};
  for (final table in _tables) {
    counts[table] =
        (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']! as int;
    digests[table] = await digest(db, table);
  }
  final statuses = await db.query(
    "SELECT status, COUNT(*) AS n FROM agent_runs GROUP BY status ORDER BY status",
  );
  return {
    'counts': counts,
    'digests': digests,
    'agentRunStatuses': {for (final row in statuses) row['status'] as String: row['n']},
  };
}

Future<void> seed(Database db, ColumnCipher cipher, String dataDir) async {
  const now = '2026-12-25T00:00:00.000Z';
  await db.execute(
    "INSERT INTO account (id, display_name, kind, is_admin, disabled, password_hash, failed_passwords, locked_until) VALUES ('inv-owner','inv-owner','human',0,0,'hash',0,0)",
  );
  await db.execute(
    "INSERT INTO account (id, display_name, kind, is_admin, disabled, password_hash, failed_passwords, locked_until) VALUES ('inv-ai','inv-ai','ai',0,0,NULL,0,0)",
  );
  await db.execute('INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)', ['inv-ai', 'inv-owner']);
  await db.execute('INSERT INTO ai_profile (id, account_id) VALUES (?, ?)', ['inv-profile', 'inv-ai']);
  await db.execute(
    "INSERT INTO agent_policies(owner_id, ai_id, revision, schema_version, payload, updated_at) VALUES (?,?,?,?,?,?)",
    ['inv-owner', 'inv-profile', 3, 1, '{"schemaVersion":1}', now],
  );
  final statuses = ['running', 'queued', 'awaiting_approval', 'completed'];
  for (var i = 0; i < statuses.length; i++) {
    final id = 'inv-run-$i';
    await db.execute(
      '''INSERT INTO agent_runs(id, owner_id, ai_id, ai_account_id, conversation_id,
 source_message_id, status, policy_revision, tools_executed, created_at, updated_at)
 VALUES (?,?,?,?,?,?,?,?,?,?,?)''',
      [
        id,
        'inv-owner',
        'inv-profile',
        'inv-ai',
        'inv-conversation',
        'inv-source-$i',
        statuses[i],
        3,
        i,
        now,
        now,
      ],
    );
    await db.execute(
      'INSERT INTO agent_run_events(run_id, seq, type, at, payload) VALUES (?,?,?,?,?)',
      [id, 1, 'run_started', now, '{"schema":1}'],
    );
  }
  await db.execute(
    '''INSERT INTO agent_approvals(id, run_id, tool_call_id, tool_name, tier,
 arguments_summary, status, created_at, expires_at)
 VALUES (?,?,?,?,?,?,?,?,?)''',
    ['inv-approval', 'inv-run-2', 'inv-call', 'write', 'write', 'path=probe.txt', 'pending', now, '2026-12-26T00:00:00.000Z'],
  );
  await db.execute(
    '''INSERT INTO agent_schedules(id, owner_id, ai_id, schema_version, prompt, due_at,
 recurrence, enabled, allowed_tool_ids, budget_caps, created_at, updated_at)
 VALUES (?,?,?,?,?,?,?,?,?,?,?,?)''',
    ['inv-schedule', 'inv-owner', 'inv-profile', 1, 'legacy probe', '2026-12-26T00:00:00.000Z', 'daily', 1, '["read"]', '{}', now, now],
  );
  await db.execute(
    '''INSERT INTO agent_model_usage(owner_id, ai_id, request_id, run_id, budget_day,
 cost_micros, created_at) VALUES (?,?,?,?,?,?,?)''',
    ['inv-owner', 'inv-profile', 'inv-request', 'inv-run-0', '2026-12-25', 7, now],
  );
  await db.execute(
    '''INSERT INTO usage_ledger(owner_id, ai_id, request_id, budget_day, offset_minutes,
 layer, capability, input_tokens, output_tokens, total_tokens, source_usage_unknown)
 VALUES (?,?,?,?,?,?,?,?,?,?,?)''',
    ['inv-owner', 'inv-profile', 'inv-agent-settled', '2026-12-25', 480, 'agent', 'chat', '10', '20', '30', 0],
  );
  await db.execute(
    '''INSERT INTO usage_ledger(owner_id, ai_id, request_id, budget_day, offset_minutes,
 layer, capability, input_tokens, output_tokens, total_tokens, source_usage_unknown)
 VALUES (?,?,?,?,?,?,?,?,?,?,?)''',
    ['inv-owner', 'inv-profile', 'inv-agent-pending', '2026-12-25', 480, 'agent', 'chat', null, null, null, 1],
  );
  final attachments = AttachmentService(
    database: db,
    cipher: cipher,
    mediaDir: '$dataDir/media',
    clock: const SystemClock(),
  );
  final bytes = utf8.encode('legacy owner file');
  final init = await attachments.initiateUpload(
    ownerAccountId: 'inv-owner',
    mime: 'text/plain',
    size: bytes.length,
    kind: 'text',
  );
  if (init.isErr) throw StateError('attachment initiate failed');
  final uploadId = init.value['uploadId'] as String;
  final chunk = await attachments.uploadChunk(
    ownerAccountId: 'inv-owner',
    uploadId: uploadId,
    index: 0,
    bytes: bytes,
  );
  if (chunk.isErr) throw StateError('attachment chunk failed');
  final done = await attachments.completeUpload(ownerAccountId: 'inv-owner', uploadId: uploadId);
  if (done.isErr) throw StateError('attachment complete failed');
  await db.execute(
    '''INSERT INTO owner_files(owner_id, attachment_id, run_id, idempotency_key,
 name, mime, size, created_at) VALUES (?,?,?,?,?,?,?,?)''',
    ['inv-owner', done.value['id'], 'inv-run-0', 'inv-owner-file', 'probe.txt', 'text/plain', bytes.length, now],
  );
}

Future<void> main(List<String> args) async {
  final mode = args.isEmpty ? 'inventory' : args[0];
  final outFile = args.length > 1 ? args[1] : '';
  final dataDir = await Directory.systemTemp.createTemp('g8-inventory-');
  final dbPath = '${dataDir.path}/host.sqlite';
  final db = await SqliteDatabase.open(dbPath, migrations: defaultMigrationPlan());
  final cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
  try {
    await seed(db, cipher, dataDir.path);
    final before = await snapshot(db);
    var boot = const <String, Object?>{};
    if (mode == 'verify') {
      await db.close();
      final first = await buildHost(config: HostConfig(dataDir: dataDir.path));
      final compatibility = await first.pipeline.handle(
        HostRequest(method: 'GET', path: Routes.hostCompatibility),
      );
      await first.shutdown();
      final second = await buildHost(config: HostConfig(dataDir: dataDir.path));
      await second.shutdown();
      final reopened = await SqliteDatabase.open(dbPath, migrations: defaultMigrationPlan());
      final after = await snapshot(reopened);
      final same = jsonEncode(before) == jsonEncode(after);
      final running = (after['agentRunStatuses'] as Map)['running'] ?? 0;
      final queued = (after['agentRunStatuses'] as Map)['queued'] ?? 0;
      final pending = (after['agentRunStatuses'] as Map)['awaiting_approval'] ?? 0;
      boot = {
        'bootedTwice': true,
        'snapshotUnchanged': same,
        'agentRunsAfterBoot': (after['counts'] as Map)['agent_runs'],
        'runningAfterBoot': running,
        'queuedAfterBoot': queued,
        'pendingApprovalAfterBoot': pending,
        'hostCompatibility': compatibility.json,
      };
      await reopened.close();
    }
    final report = <String, Object?>{
      'mode': mode,
      'fixture': 'synthetic legacy Agent rows: 4 runs (running/queued/awaiting_approval/completed), 1 pending approval, 1 enabled schedule, 1 policy, 1 model usage row, 2 agent ledger rows (settled + pending reservation), 1 owner file',
      'before': before,
      'boot': boot,
      'note': 'Tables and rows are never dropped or rewritten; verify mode proves two boots leave every count/digest unchanged and create no new running/queued/pending row.',
    };
    final encoded = const JsonEncoder.withIndent('  ').convert(report);
    if (outFile.isNotEmpty) await File(outFile).writeAsString(encoded);
    stdout.writeln(encoded);
  } finally {
    cipher.dispose();
    try {
      await db.close();
    } catch (_) {}
    if (await dataDir.exists()) await dataDir.delete(recursive: true);
  }
}
