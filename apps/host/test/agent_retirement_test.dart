@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

Future<void> _copyDirectory(Directory source, Directory target) async {
  await target.create(recursive: true);
  await for (final entity in source.list(recursive: true, followLinks: false)) {
    final relative = entity.path.substring(source.path.length + 1);
    final destination = '${target.path}${Platform.pathSeparator}$relative';
    if (entity is Directory) {
      await Directory(destination).create(recursive: true);
    } else if (entity is File) {
      await File(destination).parent.create(recursive: true);
      await entity.copy(destination);
    }
  }
}

Future<void> _seedFrozenQueue(Database database) async {
  final rows = [
    ('run-running', 'running', 1),
    ('run-queued', 'queued', 2),
    ('run-awaiting', 'awaiting_approval', 3),
  ];
  for (final (id, status, queueSeq) in rows) {
    await database.execute(
      'INSERT INTO agent_runs(id,owner_id,ai_id,ai_account_id,conversation_id,'
      'source_message_id,status,policy_revision,tools_executed,created_at,'
      'updated_at,queue_seq) VALUES(?,?,?,?,?,?,?,1,0,?,?,?)',
      [
        id,
        'owner',
        'profile',
        'ai',
        'direct',
        'source-$id',
        status,
        '2026-12-26T00:00:00.000Z',
        '2026-12-26T00:00:00.000Z',
        queueSeq,
      ],
    );
  }
  await database.execute(
    'INSERT INTO agent_approvals(id,run_id,tool_call_id,tool_name,tier,'
    'arguments_summary,status,created_at,expires_at) '
    "VALUES('approval-old','run-awaiting','call-old','save_file','write',"
    "'sealed','pending','2026-12-26T00:00:00.000Z','2026-12-26T01:00:00.000Z')",
  );
}

Future<List<Map<String, Object?>>> _queueRows(Database database) =>
    database.query('SELECT id,status,queue_seq,updated_at FROM agent_runs ORDER BY id');

Future<int> _count(Database database, String table) async =>
    (await database.query('SELECT COUNT(*) AS n FROM $table')).single['n']! as int;

void main() {
  late Directory directory;
  late Directory restoredDirectory;
  Host? activeHost;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-retirement-');
    restoredDirectory = await Directory.systemTemp.createTemp('agent-restore-');
  });

  tearDown(() async {
    await activeHost?.shutdown();
    activeHost = null;
    if (await directory.exists()) await directory.delete(recursive: true);
    if (await restoredDirectory.exists()) {
      await restoredDirectory.delete(recursive: true);
    }
  });

  test('repeated boot and old backup restore never claim execute or bill again', () async {
    var host = await buildHost(config: HostConfig(dataDir: directory.path));
    activeHost = host;
    var database = host.registry.services.get<Database>();
    await database.execute(
      "INSERT INTO account VALUES('owner','Owner','human',0,0,'hash',0,0)",
    );
    await _seedFrozenQueue(database);
    final setupLease = AgentExecutionLease(database: database);
    await setupLease.claimExecution(
      ownerId: 'owner',
      aiId: 'profile',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'old-device',
      expectedGeneration: 1,
    );
    await setupLease.beginOperation(
      ownerId: 'owner',
      aiId: 'profile',
      operationKey: 'owner|profile|direct|turn-old|answer',
      kind: 'writeback',
      holderGeneration: 1,
      sideEffect: true,
      state: 'executing',
    );
    final before = await _queueRows(database);
    final messageCount = await _count(database, 'messages');
    final usageCount = await _count(database, 'usage_ledger');
    await host.shutdown();
    activeHost = null;
    await _copyDirectory(directory, restoredDirectory);

    host = await buildHost(config: HostConfig(dataDir: directory.path));
    activeHost = host;
    database = host.registry.services.get<Database>();
    expect(await _queueRows(database), before);
    expect(
      (await database.query('SELECT status FROM agent_approvals')).single['status'],
      'pending',
    );
    final compatibility = await host.pipeline.handle(
      HostRequest(method: 'GET', path: Routes.hostCompatibility),
    );
    expect(compatibility.status, 200);
    final metadata = compatibility.json! as Map<String, Object?>;
    expect(metadata['agentExecution'], 'retired');
    expect(metadata['modules'], containsAll(['owner_files', 'agent_history', 'agent_execution']));
    expect(metadata['modules'], isNot(contains('agent')));
    final oldClient = Pipeline(
      router: host.registry.router,
      authenticate: (_) async =>
          const Principal(accountId: 'owner', deviceId: 'device'),
    );
    for (final call in [
      ('POST', '/api/v1/agent-runs/run-running/cancel'),
      ('POST', '/api/v1/agent-runs/run-awaiting/approvals/approval-old'),
      ('GET', '/api/v1/agent-runs/run-running/events'),
      ('PUT', '/api/v1/ai-profiles/profile/agent-policy'),
      ('POST', '/api/v1/agent-schedules'),
      ('POST', '/api/v1/agent-schedules/sch-old/enabled'),
    ]) {
      final removed = await oldClient.handle(
        HostRequest(
          method: call.$1,
          path: call.$2,
          body: const {'enabled': true},
        ),
      );
      expect(removed.status, 410, reason: '${call.$2}: ${removed.json}');
      expect(removed.json, {'error': 'host_agent_retired'});
    }
    await host.shutdown();
    activeHost = null;

    host = await buildHost(config: HostConfig(dataDir: restoredDirectory.path));
    activeHost = host;
    database = host.registry.services.get<Database>();
    expect(await _queueRows(database), before);
    expect(await _count(database, 'messages'), messageCount);
    expect(await _count(database, 'usage_ledger'), usageCount);
    final restoredLease = host.registry.services.get<AgentExecutionLease>();
    final receipt = await restoredLease.recordLateReceipt(
      'owner|profile|direct|turn-old|answer',
      holderGeneration: 1,
      evidence: {'outcome': 'succeeded'},
    );
    expect(receipt.state, 'executing');
    expect(receipt.evidence.last['kind'], 'late_receipt');
    expect(await _queueRows(database), before);
    expect(await _count(database, 'messages'), messageCount);
    expect(await _count(database, 'usage_ledger'), usageCount);
  });

  test('owner files remain ordinary writable business after retirement', () async {
    final host = await buildHost(config: HostConfig(dataDir: directory.path));
    activeHost = host;
    final database = host.registry.services.get<Database>();
    await database.execute(
      "INSERT INTO account VALUES('owner','Owner','human',0,0,'hash',0,0)",
    );
    final service = host.registry.services.get<AgentOwnerFileService>();
    final saved = await service.save(
      ownerId: 'owner',
      runId: 'ordinary-business',
      idempotencyKey: 'ordinary-file-1',
      name: 'ordinary.txt',
      mime: 'text/plain',
      content: utf8.encode('ordinary owner file'),
    );
    expect(saved.isOk, isTrue, reason: '${saved.failureOrNull}');
    final read = await service.read(
      ownerId: 'owner',
      attachmentId: saved.value.attachmentId,
    );
    expect(read.isOk, isTrue, reason: '${read.failureOrNull}');
    expect(utf8.decode(read.value.bytes), 'ordinary owner file');
  });
}
