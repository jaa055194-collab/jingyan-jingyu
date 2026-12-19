// P1-05: a due occurrence is claimed against the LIVE schedule row, in the same
// transaction that writes its run row.
//
// The scheduler reads a batch of due schedules and then awaits them one by one,
// so the snapshot it scanned can be stale by the time the next occurrence is
// admitted: an earlier (long) run in the same batch gives the owner time to
// disable or re-arm a schedule. The claim must therefore compare the schedule
// id, `enabled` and the due instant observed for this batch, and a lost claim
// must never start a model call or write a run row.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_scheduler.dart';
import 'package:jingyu_host/src/agent/agent_schedules.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late _PolicyStore policies;
  late SqliteAgentScheduleStore schedules;
  late InMemoryAuditLog audit;
  late AgentBroker broker;
  late List<_Session> sessions;
  late int modelCalls;

  final now = DateTime.utc(2026, 12, 13, 12);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-scheduled-claim-');
    database = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...agentMigrations,
        agentScheduleGenerationMigration,
        aiIdentityMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(now);
    messages = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    schedules = SqliteAgentScheduleStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    await database.execute(
      "INSERT INTO account VALUES ('owner', 'Owner', 'human', 0, 0, 'hash', 0, 0)",
    );
    await database.execute(
      "INSERT INTO account VALUES ('ai-account', 'AI', 'ai', 0, 0, NULL, 0, 0)",
    );
    await database.execute(
      "INSERT INTO ai_operator VALUES ('ai-account', 'owner')",
    );
    await database.execute(
      "INSERT INTO ai_profile VALUES ('agent-ai', 'ai-account')",
    );
    policies = _PolicyStore(
      AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
      ),
    );
    sessions = [];
    modelCalls = 0;
    audit = InMemoryAuditLog(clock: clock);
    broker = AgentBroker(
      database: database,
      cipher: cipher,
      clock: clock,
      policyStore: policies,
      messages: messages,
      sessionFactory: (launch) async {
        modelCalls++;
        // Only the first run blocks: it holds the single slot while the batch
        // waits, which is the window in which the owner disables the next one.
        final session = _Session(launch, block: modelCalls == 1);
        sessions.add(session);
        return session;
      },
      approvalTtl: const Duration(minutes: 1),
      fallback: (message, notice) async =>
          fail('scheduled runs have no fallback'),
      schedules: schedules,
    );
  });

  tearDown(() async {
    await broker.close();
    for (final session in sessions) {
      session.forceRelease();
    }
    await database.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  AgentScheduler scheduler() => AgentScheduler(
    schedules: schedules,
    fire: broker.admitScheduled,
    clock: clock,
    audit: audit,
  );

  Future<AgentSchedule> armedSchedule({
    required String prompt,
    required DateTime dueAt,
  }) async {
    final created = await schedules.create(
      ownerId: 'owner',
      draft: AgentScheduleDraft(
        ai: AiId.parse('agent-ai'),
        prompt: prompt,
        dueAt: dueAt,
        recurrence: AgentScheduleRecurrence.daily,
        allowedToolIds: const ['list_conversations'],
        caps: const AgentScheduleCaps(
          maxSteps: 3,
          maxToolCalls: 3,
          maxDurationSeconds: 30,
          maxTokens: 4096,
          maxCostMicros: 100000,
        ),
      ),
    );
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    final armed = await schedules.setEnabled(
      ownerId: 'owner',
      id: created.value.id,
      enabled: true,
    );
    expect(armed.isOk, isTrue, reason: '${armed.failureOrNull}');
    return armed.value;
  }

  Future<void> waitFor(
    Future<bool> Function() condition, {
    required String reason,
  }) async {
    for (var attempt = 0; attempt < 800; attempt++) {
      if (await condition()) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    throw StateError('Timed out waiting for $reason');
  }

  Future<List<Map<String, Object?>>> runsOf(String scheduleId) =>
      database.query(
        "SELECT * FROM agent_runs WHERE schedule_id=? ORDER BY created_at, id",
        [scheduleId],
      );

  test(
    'a schedule disabled while the batch waits is skipped and never calls the model',
    () async {
      // A and B are due in the same pass; A sorts first (earlier due instant)
      // and holds the single run slot while the batch is being worked through.
      // Both are armed slightly in the future so their due instants survive
      // `setEnabled`, then the clock moves past both of them.
      final a = await armedSchedule(
        prompt: 'first due occurrence',
        dueAt: now.add(const Duration(minutes: 1)),
      );
      final b = await armedSchedule(
        prompt: 'second due occurrence',
        dueAt: now.add(const Duration(minutes: 2)),
      );
      clock.advance(const Duration(minutes: 5));

      final tickFuture = scheduler().tick();
      await waitFor(
        () async => sessions.length == 1,
        reason: 'the first schedule to occupy the slot',
      );
      expect(modelCalls, 1);

      // The owner disables B while A is still running: B is already in the
      // scanned batch, so the admission itself has to notice.
      final disabled = await schedules.setEnabled(
        ownerId: 'owner',
        id: b.id,
        enabled: false,
      );
      expect(disabled.isOk, isTrue, reason: '${disabled.failureOrNull}');

      sessions.single.release.complete();
      final tick = await tickFuture;

      expect(
        modelCalls,
        1,
        reason: 'a disabled occurrence must not call the model',
      );
      expect(sessions, hasLength(1));
      expect(tick.started, 1);
      expect(tick.skipped, 1);
      expect(tick.total, 2);
      expect(await runsOf(b.id), isEmpty, reason: 'nothing was claimed for B');
      expect((await runsOf(a.id)).single['status'], 'completed');

      // The slot is not advanced by the skip: B keeps its disabled state and
      // its due instant, and no run/status was invented for it.
      final afterB = (await schedules.read(ownerId: 'owner', id: b.id)).value;
      expect(afterB.enabled, isFalse);
      expect(afterB.dueAt, b.dueAt);
      expect(afterB.lastRunId, isNull);
      expect(afterB.lastStatus, isNull);

      // The skip is visible on the durable audit surface, body-free.
      final audits = audit.entries
          .where(
            (entry) =>
                entry.action == 'agent.schedule.skipped' &&
                entry.targetId == b.id,
          )
          .toList();
      expect(audits, hasLength(1));
      final meta = audits.single.meta;
      expect(meta['errorCode'], 'schedule_disabled');
      expect(meta['occurrenceAt'], b.dueAt.toUtc().toIso8601String());
      expect(jsonEncode(meta), isNot(contains('due occurrence')));
    },
  );

  test(
    're-arming the skipped schedule runs only the new time slot, exactly once',
    () async {
      final a = await armedSchedule(
        prompt: 'first due occurrence',
        dueAt: now.add(const Duration(minutes: 1)),
      );
      final b = await armedSchedule(
        prompt: 'second due occurrence',
        dueAt: now.add(const Duration(minutes: 2)),
      );
      final staleOccurrence = b.dueAt;
      clock.advance(const Duration(minutes: 5));

      final tickFuture = scheduler().tick();
      await waitFor(
        () async => sessions.length == 1,
        reason: 'the first schedule to occupy the slot',
      );
      // The owner switches B off, then re-arms it a few minutes later: the
      // schedule store moves due_at to the re-arm instant.
      await schedules.setEnabled(ownerId: 'owner', id: b.id, enabled: false);
      clock.advance(const Duration(minutes: 5));
      final rearmed = await schedules.setEnabled(
        ownerId: 'owner',
        id: b.id,
        enabled: true,
      );
      expect(rearmed.isOk, isTrue);
      final freshOccurrence = rearmed.value.dueAt;
      expect(
        freshOccurrence.isAfter(staleOccurrence),
        isTrue,
        reason: 're-arming an overdue schedule arms the current instant',
      );

      sessions.single.release.complete();
      final firstTick = await tickFuture;
      expect(firstTick.skipped, 1);
      expect(modelCalls, 1, reason: 'the stale occurrence must not run');

      // The new slot is the only one that runs, and it runs once.
      final second = await scheduler().tick();
      expect(second.started, 1);
      expect(modelCalls, 2);
      final rows = await runsOf(b.id);
      expect(rows, hasLength(1));
      expect(
        rows.single['source_message_id'],
        'scheduled:${b.id}:${freshOccurrence.millisecondsSinceEpoch}',
      );
      expect(
        rows.single['source_message_id'],
        isNot('scheduled:${b.id}:${staleOccurrence.millisecondsSinceEpoch}'),
      );
      expect((await runsOf(a.id)), hasLength(1));
    },
  );
}

final class _Session implements AgentRunSession {
  _Session(this.launch, {required this.block});

  final AgentRunLaunch launch;
  final bool block;
  final Completer<void> release = Completer<void>();
  late AgentRunHooks hooks;

  @override
  Future<AgentRunOutcome> run() async {
    if (block) await release.future;
    return AgentRunOutcome.completed('answer-${launch.id}');
  }

  @override
  void cancel() => forceRelease();

  void forceRelease() {
    if (!release.isCompleted) release.complete();
  }
}

final class _PolicyStore implements AgentPolicyStore {
  _PolicyStore(this.policy);
  AgentPolicy policy;

  @override
  Future<Result<AgentPolicy>> read({
    required String ownerId,
    required AiId ai,
  }) async => Ok(policy);

  @override
  Future<Result<AgentPolicy>> write({
    required String ownerId,
    required AiId ai,
    required int expectedRevision,
    required AgentPolicy policy,
  }) async {
    this.policy = policy.withRevision(expectedRevision + 1);
    return Ok(this.policy);
  }
}
