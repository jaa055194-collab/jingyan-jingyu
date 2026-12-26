/// R3/G8 S4 resource comparison probe.
/// Same synthetic data and workload is run on baseline and retired revisions:
///   host startup + 200 seeded messages, 35 s idle (old Agent scheduler window),
///   200 chat reads (50 rows each) + 20 appends, 50 G7 lease reads + 10 handovers.
/// Metrics: wall latency P50/P95/P99 for chat reads, CPU seconds (Windows),
/// RSS, SQLite/WAL bytes, Agent run/schedule rows, module list, G7 lease traffic.
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

Future<double?> cpuSeconds() async {
  try {
    final result = await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      '(Get-Process -Id $pid).CPU',
    ]);
    return double.tryParse(result.stdout.toString().trim());
  } catch (_) {
    return null;
  }
}

int fileBytes(String path) {
  final file = File(path);
  return file.existsSync() ? file.lengthSync() : 0;
}

Future<Map<String, Object?>> phaseMetrics(
  String dbPath, {
  required double? cpuBefore,
  required int rssBefore,
  required int dbBytesBefore,
  required int walBytesBefore,
  required int agentRunsBefore,
  required int schedulesBefore,
  required double? cpuAfter,
  required int rssAfter,
  required int dbBytesAfter,
  required int walBytesAfter,
  required int agentRunsAfter,
  required int schedulesAfter,
}) async => {
  'cpuSecondsBefore': cpuBefore,
  'cpuSecondsAfter': cpuAfter,
  'cpuSecondsDelta': cpuBefore == null || cpuAfter == null
      ? null
      : cpuAfter - cpuBefore,
  'rssBytesBefore': rssBefore,
  'rssBytesAfter': rssAfter,
  'rssBytesDelta': rssAfter - rssBefore,
  'dbBytesBefore': dbBytesBefore,
  'dbBytesAfter': dbBytesAfter,
  'dbBytesDelta': dbBytesAfter - dbBytesBefore,
  'walBytesBefore': walBytesBefore,
  'walBytesAfter': walBytesAfter,
  'walBytesDelta': walBytesAfter - walBytesBefore,
  'agentRunsBefore': agentRunsBefore,
  'agentRunsAfter': agentRunsAfter,
  'agentSchedulesBefore': schedulesBefore,
  'agentSchedulesAfter': schedulesAfter,
};

Future<int> count(Database db, String table) async =>
    (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']! as int;

Future<void> main(List<String> args) async {
  final label = args.isNotEmpty ? args[0] : 'run';
  final outFile = args.length > 1 ? args[1] : '';
  final idleSeconds = args.length > 2 ? int.tryParse(args[2]) ?? 35 : 35;
  final dataDir = await Directory.systemTemp.createTemp('g8-resource-probe-');
  final dbPath = '${dataDir.path}/host.sqlite';
  final walPath = '$dbPath-wal';
  final clock = const SystemClock();
  final stopwatch = Stopwatch()..start();
  final host = await buildHost(
    config: HostConfig(dataDir: dataDir.path, hostVersion: '0.1.0'),
    clock: clock,
  );
  try {
    final db = host.registry.services.get<Database>();
    final cipher = host.registry.services.get<ColumnCipher>();
    await db.execute(
      "INSERT INTO account (id, display_name, kind, is_admin, disabled, password_hash, failed_passwords, locked_until) VALUES (?,?,'human',0,0,'hash',0,0)",
      ['probe-owner', 'probe-owner'],
    );
    final messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    final conversations = ConversationService(
      database: db,
      clock: clock,
      headSeq: messages.headSeqInTransaction,
      accountExists: (tx, id) async =>
          (await tx.query('SELECT id FROM account WHERE id = ? AND disabled = 0', [id])).isNotEmpty,
    );
    final created = await conversations.createGroup(
      ownerAccountId: 'probe-owner',
      name: 'g8 resource probe',
    );
    if (created.isErr) throw StateError('createGroup failed');
    final conversationId = created.value.id;
    for (var i = 0; i < 200; i++) {
      final appended = await messages.append(
        conversationId: conversationId,
        senderId: 'probe-owner',
        clientMsgId: 'probe-seed-$i',
        kind: MessageKind.text,
        body: {'text': 'synthetic probe message $i'},
      );
      if (appended.isErr) throw StateError('seed append failed');
    }
    final modulesResponse = await host.pipeline.handle(
      HostRequest(method: 'GET', path: Routes.hostCompatibility),
    );
    final moduleNames = ((modulesResponse.json! as Map)['modules'] as List).cast<String>();

    // Phase 1: 35 s idle. Baseline's 30 s Agent scheduler can tick in this window.
    final idle = Stopwatch()..start();
    final cpu0 = await cpuSeconds();
    final rss0 = ProcessInfo.currentRss;
    final db0 = fileBytes(dbPath), wal0 = fileBytes(walPath);
    final runs0 = await count(db, 'agent_runs');
    final schedules0 = await count(db, 'agent_schedules');
    await Future<void>.delayed(Duration(seconds: idleSeconds));
    final idleMetrics = await phaseMetrics(
      dbPath,
      cpuBefore: cpu0,
      rssBefore: rss0,
      dbBytesBefore: db0,
      walBytesBefore: wal0,
      agentRunsBefore: runs0,
      schedulesBefore: schedules0,
      cpuAfter: await cpuSeconds(),
      rssAfter: ProcessInfo.currentRss,
      dbBytesAfter: fileBytes(dbPath),
      walBytesAfter: fileBytes(walPath),
      agentRunsAfter: await count(db, 'agent_runs'),
      schedulesAfter: await count(db, 'agent_schedules'),
    );
    idleMetrics['wallSeconds'] = idle.elapsedMilliseconds / 1000.0;

    // Phase 2: chat reads and writes. This measures the production message-store
    // sync read path, not a real network round trip (no auth handshake).
    final latencies = <int>[];
    final chatCpu0 = await cpuSeconds();
    final chatRss0 = ProcessInfo.currentRss;
    final chatDb0 = fileBytes(dbPath), chatWal0 = fileBytes(walPath);
    final chatRuns0 = await count(db, 'agent_runs');
    final chatSchedules0 = await count(db, 'agent_schedules');
    for (var i = 0; i < 200; i++) {
      final sw = Stopwatch()..start();
      final page = await messages.since(conversationId: conversationId, afterSeq: 0, limit: 50);
      sw.stop();
      if (page.isErr) throw StateError('chat read failed');
      latencies.add(sw.elapsedMicroseconds);
    }
    for (var i = 0; i < 20; i++) {
      final appended = await messages.append(
        conversationId: conversationId,
        senderId: 'probe-owner',
        clientMsgId: 'probe-write-$i',
        kind: MessageKind.text,
        body: {'text': 'synthetic probe write $i'},
      );
      if (appended.isErr) throw StateError('write append failed');
    }
    latencies.sort();
    int percentile(int p) => latencies[(latencies.length * p ~/ 100).clamp(0, latencies.length - 1)];
    final chatMetrics = await phaseMetrics(
      dbPath,
      cpuBefore: chatCpu0,
      rssBefore: chatRss0,
      dbBytesBefore: chatDb0,
      walBytesBefore: chatWal0,
      agentRunsBefore: chatRuns0,
      schedulesBefore: chatSchedules0,
      cpuAfter: await cpuSeconds(),
      rssAfter: ProcessInfo.currentRss,
      dbBytesAfter: fileBytes(dbPath),
      walBytesAfter: fileBytes(walPath),
      agentRunsAfter: await count(db, 'agent_runs'),
      schedulesAfter: await count(db, 'agent_schedules'),
    );
    chatMetrics['reads'] = 200;
    chatMetrics['rowsPerRead'] = 50;
    chatMetrics['writes'] = 20;
    chatMetrics['readLatencyMicrosP50'] = percentile(50);
    chatMetrics['readLatencyMicrosP95'] = percentile(95);
    chatMetrics['readLatencyMicrosP99'] = percentile(99);
    chatMetrics['readLatencyMsP50'] = percentile(50) / 1000.0;
    chatMetrics['readLatencyMsP95'] = percentile(95) / 1000.0;
    chatMetrics['readLatencyMsP99'] = percentile(99) / 1000.0;

    // Phase 3: G7 lease traffic counted separately from retired Agent execution.
    final lease = AgentExecutionLease(database: db);
    var leaseReads = 0;
    for (var i = 0; i < 50; i++) {
      await lease.read('probe-owner', 'probe-ai');
      leaseReads++;
    }
    var handovers = 0;
    for (var i = 0; i < 10; i++) {
      final owner = 'probe-owner-$i', ai = 'probe-ai-$i';
      await lease.claimExecution(
        ownerId: owner,
        aiId: ai,
        holderKind: AgentExecutionHolderKind.remoteHost,
        holderId: 'probe-holder',
        expectedGeneration: 1,
      );
      await lease.beginHandover(ownerId: owner, aiId: ai, holderId: 'probe-holder', expectedGeneration: 1);
      await lease.reconcileHandover(ownerId: owner, aiId: ai, holderId: 'probe-holder', expectedGeneration: 1);
      await lease.switchExecution(
        ownerId: owner,
        aiId: ai,
        fromHolderId: 'probe-holder',
        expectedGeneration: 1,
        toHolderKind: AgentExecutionHolderKind.device,
        toHolderId: 'probe-device',
      );
      await lease.releaseExecution(ownerId: owner, aiId: ai, holderId: 'probe-device', expectedGeneration: 2);
      handovers++;
    }
    final leaseMetrics = {
      'leaseReads': leaseReads,
      'fullHandovers': handovers,
      'leaseOperationCalls': leaseReads + handovers * 5,
      'leaseRows': await count(db, 'agent_execution_leases'),
      'handoverEventRows': await count(db, 'agent_execution_handover_events'),
    };

    final report = <String, Object?>{
      'label': label,
      'seedMessages': 200,
      'moduleNames': moduleNames,
      'idle': idleMetrics,
      'chat': chatMetrics,
      'g7LeaseTraffic': leaseMetrics,
      'agentPeriodicHttpRequests': 0,
      'note': 'Probe uses production services directly (no auth handshake/network loop). Idle 35 s spans the old Agent 30 s scheduler window; Agent periodic HTTP requests are 0 by construction. Old client 5 s polling is measured separately by g8_client_poll_probe_test. Chat P95 is production SqliteMessageStore.since latency, not an HTTP round trip.',
      'totalWallSeconds': stopwatch.elapsedMilliseconds / 1000.0,
    };
    final encoded = const JsonEncoder.withIndent('  ').convert(report);
    if (outFile.isNotEmpty) await File(outFile).writeAsString(encoded);
    stdout.writeln(encoded);
  } finally {
    await host.shutdown();
    if (await dataDir.exists()) await dataDir.delete(recursive: true);
  }
}
