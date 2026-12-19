// R3/G5: schedule generations fence a stale occurrence.
//
// P1-05 already claims a due occurrence against the LIVE schedule row inside
// the admission transaction. The queue path must make the same distinction:
// a run that had to wait behind the busy slot belongs to the generation it was
// claimed under, so an owner disable/re-arm (鏀规湡) or an explicit reschedule
// must fail that old occurrence closed instead of starting a new model call.
//
// `markFired` advancing to the next occurrence is NOT a generation change:
// an untouched queued run (including an exhausted one-off) must still start.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_schedules.dart';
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
  late List<_ControlledSession> sessions;
  late List<AgentBroker> brokers;
  late List<Future<dynamic>> owned;

  final now = DateTime.utc(2026, 12, 19, 12);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-schedule-gen-');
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
    brokers = [];
    owned = [];
  });

  tearDown(() async {
    for (final broker in brokers) {
      try {
        await broker.close();
      } catch (_) {}
    }
    for (final session in sessions) {
      session.forceRelease();
    }
    for (final future in owned) {
      try {
        await future.timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    await database.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  AgentBroker makeBroker() {
    final broker = AgentBroker(
      database: database,
      cipher: cipher,
      clock: clock,
      policyStore: policies,
      messages: messages,
      sessionFactory: (launch) async {
        final session = _ControlledSession(launch);
        sessions.add(session);
        return session;
      },
      approvalTtl: const Duration(minutes: 1),
      fallback: (message, notice) async =>
          fail('scheduled runs have no fallback'),
      schedules: schedules,
    );
    brokers.add(broker);
    return broker;
  }

  Future<AgentSchedule> enabledSchedule(
    AgentScheduleRecurrence recurrence, {
    DateTime? dueAt,
  }) async {
    final created = await schedules.create(
      ownerId: 'owner',
      draft: AgentScheduleDraft(
        ai: AiId.parse('agent-ai'),
        prompt: 'summarise the owner unread messages',
        dueAt: dueAt ?? now,
        recurrence: recurrence,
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

  Future<AgentRunView> view(AgentBroker broker, String id) async =>
      (await broker.runState(id: id, ownerId: 'owner')).value;

  Future<void> waitStatus(
    AgentBroker broker,
    String id,
    AgentRunStatus status,
  ) => waitFor(() async {
    final result = await broker.runState(id: id, ownerId: 'owner');
    return result.isOk && result.value.status == status;
  }, reason: '$id to become ${status.wire}');

  Future<void> occupySlot(AgentBroker broker) async {
    final busy = await enabledSchedule(AgentScheduleRecurrence.daily);
    // The admission future completes only when the run finishes, so it is
    // owned (awaited in tearDown) rather than awaited here.
    owned.add(broker.admitScheduled(busy, busy.runFor(busy.dueAt)));
    await waitFor(
      () async => sessions.length == 1,
      reason: 'the recurring schedule to occupy the slot',
    );
  }

  test(
    'a queued occurrence re-armed while waiting fails closed, only the new slot runs',
    () async {
      final broker = makeBroker();
      await occupySlot(broker);

      final queued = await enabledSchedule(AgentScheduleRecurrence.daily);
      final occurrence = queued.dueAt;
      final admission = await broker.admitScheduled(
        queued,
        queued.runFor(occurrence),
      );
      expect(admission.state, AgentScheduledLaunchState.queued);
      final runId = admission.runId!;
      // The scheduler consumes the claimed slot exactly as it does today.
      expect(
        await schedules.markFired(
          id: queued.id,
          occurrence: occurrence,
          nextDue: occurrence.add(const Duration(days: 1)),
          generation: queued.generation,
        ),
        isTrue,
      );

      // 鎺掗槦涓敼鏈? the owner switches the schedule off and re-arms it later.
      await schedules.setEnabled(
        ownerId: 'owner',
        id: queued.id,
        enabled: false,
      );
      clock.advance(const Duration(minutes: 5));
      final rearmed = await schedules.setEnabled(
        ownerId: 'owner',
        id: queued.id,
        enabled: true,
      );
      expect(rearmed.isOk, isTrue);
      expect(rearmed.value.dueAt.isAfter(occurrence), isTrue);

      sessions.first.release.complete();
      await waitStatus(broker, runId, AgentRunStatus.failed);
      expect((await view(broker, runId)).errorCode, 'schedule_rescheduled');
      expect(
        sessions,
        hasLength(1),
        reason: 'the old occurrence must never start a new model call',
      );

      final after = (await schedules.read(
        ownerId: 'owner',
        id: queued.id,
      )).value;
      expect(after.lastRunId, runId);
      expect(after.lastStatus, 'failed');
      final audits = await database.query(
        "SELECT meta FROM audit_log WHERE action='agent.schedule.failed' "
        'AND target_id=?',
        [queued.id],
      );
      expect(audits, hasLength(1));
      final meta =
          jsonDecode(audits.single['meta'] as String) as Map<String, Object?>;
      expect(meta['runId'], runId);
      expect(meta['errorCode'], 'schedule_rescheduled');
      expect(audits.single['meta'], isNot(contains('summarise')));

      // The new generation is the only one that can start, exactly once.
      // A started admission waits for its session, so own the future and
      // release the session before reading its run id.
      final nextFuture = broker.admitScheduled(
        rearmed.value,
        rearmed.value.runFor(rearmed.value.dueAt),
      );
      owned.add(nextFuture);
      await waitFor(
        () async => sessions.length == 2,
        reason: 'the re-armed occurrence to start',
      );
      expect(
        sessions[1].launch.sourceMessageId,
        'scheduled:${queued.id}:${rearmed.value.dueAt.millisecondsSinceEpoch}',
      );
      sessions[1].release.complete();
      final next = await nextFuture;
      expect(next.state, AgentScheduledLaunchState.started);
      await waitStatus(broker, next.runId!, AgentRunStatus.completed);
      final rows = await database.query(
        "SELECT source_message_id FROM agent_runs WHERE schedule_id=? "
        'ORDER BY created_at, id',
        [queued.id],
      );
      expect(rows, hasLength(2));
    },
  );

  test(
    're-arming an exhausted one-off fences its still-queued old occurrence',
    () async {
      final broker = makeBroker();
      await occupySlot(broker);

      final once = await enabledSchedule(AgentScheduleRecurrence.once);
      final occurrence = once.dueAt;
      final admission = await broker.admitScheduled(
        once,
        once.runFor(occurrence),
      );
      expect(admission.state, AgentScheduledLaunchState.queued);
      final runId = admission.runId!;
      // The one-off is exhausted by its own consumption, not by the owner.
      expect(
        await schedules.markFired(
          id: once.id,
          occurrence: occurrence,
          nextDue: null,
        ),
        isTrue,
      );
      final exhausted = (await schedules.read(
        ownerId: 'owner',
        id: once.id,
      )).value;
      expect(exhausted.enabled, isFalse);
      expect(exhausted.consumed(occurrence), isTrue);

      // Re-arming is a NEW owner generation; the consumed slot stays fenced.
      clock.advance(const Duration(minutes: 5));
      final rearmed = await schedules.setEnabled(
        ownerId: 'owner',
        id: once.id,
        enabled: true,
      );
      expect(rearmed.value.enabled, isTrue);

      sessions.first.release.complete();
      await waitStatus(broker, runId, AgentRunStatus.failed);
      expect((await view(broker, runId)).errorCode, 'schedule_rescheduled');
      expect(sessions, hasLength(1), reason: 'no replay of the consumed slot');

      final nextFuture = broker.admitScheduled(
        rearmed.value,
        rearmed.value.runFor(rearmed.value.dueAt),
      );
      owned.add(nextFuture);
      await waitFor(() async => sessions.length == 2, reason: 'new one-off');
      sessions[1].release.complete();
      final next = await nextFuture;
      expect(next.state, AgentScheduledLaunchState.started);
      await waitStatus(broker, next.runId!, AgentRunStatus.completed);
    },
  );

  test(
    'the explicit reschedule route fences a queued old occurrence without changing enabled',
    () async {
      final broker = makeBroker();
      await occupySlot(broker);

      final queued = await enabledSchedule(AgentScheduleRecurrence.daily);
      final occurrence = queued.dueAt;
      final admission = await broker.admitScheduled(
        queued,
        queued.runFor(occurrence),
      );
      expect(admission.state, AgentScheduledLaunchState.queued);
      final runId = admission.runId!;
      expect(
        await schedules.markFired(
          id: queued.id,
          occurrence: occurrence,
          nextDue: occurrence.add(const Duration(days: 1)),
          generation: queued.generation,
        ),
        isTrue,
      );

      // Same instant: no-op (no generation bump), old occurrence stays valid.
      // `markFired` already moved the slot to the next day, so the live due
      // instant is the one an identical reschedule must target.
      final live = (await schedules.read(
        ownerId: 'owner',
        id: queued.id,
      )).value;
      expect(live.dueAt.isAfter(occurrence), isTrue);
      final same = await schedules.reschedule(
        ownerId: 'owner',
        id: queued.id,
        dueAt: live.dueAt,
      );
      expect(same.value.generation, live.generation);
      expect(same.value.generation, queued.generation);
      expect(
        await database.query(
          "SELECT * FROM audit_log WHERE action='agent.schedule.rescheduled'",
        ),
        isEmpty,
      );

      // A real 改期: enabled is preserved, the generation advances.
      final movedAt = now.add(const Duration(hours: 6));
      final moved = await schedules.reschedule(
        ownerId: 'owner',
        id: queued.id,
        dueAt: movedAt,
      );
      expect(moved.value.dueAt, movedAt);
      expect(moved.value.enabled, queued.enabled);
      expect(moved.value.generation, queued.generation + 1);

      sessions.first.release.complete();
      await waitStatus(broker, runId, AgentRunStatus.failed);
      expect((await view(broker, runId)).errorCode, 'schedule_rescheduled');
      expect(sessions, hasLength(1));
      final audits = await database.query(
        "SELECT meta FROM audit_log WHERE action='agent.schedule.rescheduled'",
      );
      expect(audits, hasLength(1));
      final meta =
          jsonDecode(audits.single['meta'] as String) as Map<String, Object?>;
      expect(meta['generation'], moved.value.generation);
      expect(audits.single['meta'], isNot(contains('summarise')));

      // The moved instant is not due yet; the fenced old slot cannot start.
      expect(
        (await schedules.due(now: now)).value.map((s) => s.id),
        isNot(contains(queued.id)),
      );
    },
  );

  test('owner intent is the only generation source', () async {
    final created = (await schedules.create(
      ownerId: 'owner',
      draft: AgentScheduleDraft(
        ai: AiId.parse('agent-ai'),
        prompt: 'generation test',
        dueAt: now,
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
    )).value;
    expect(created.generation, 1);
    expect(created.toJson().containsKey('generation'), isFalse);

    final enabled = await schedules.setEnabled(
      ownerId: 'owner',
      id: created.id,
      enabled: true,
    );
    expect(enabled.value.generation, 2);
    final still = await schedules.setEnabled(
      ownerId: 'owner',
      id: created.id,
      enabled: true,
    );
    expect(still.value.generation, 2, reason: 'idempotent enable is a no-op');
    final delivered = await schedules.setDelivery(
      ownerId: 'owner',
      id: created.id,
      deliverToChat: true,
    );
    expect(delivered.value.generation, 2);
    expect(
      await schedules.markFired(
        id: created.id,
        occurrence: enabled.value.dueAt,
        nextDue: enabled.value.dueAt.add(const Duration(days: 1)),
        generation: 2,
      ),
      isTrue,
    );
    expect(
      (await schedules.read(ownerId: 'owner', id: created.id)).value.generation,
      2,
      reason: 'slot advancement never bumps generation',
    );
    // A stale scheduler advance cannot move the re-armed/new slot.
    final afterFire = (await schedules.read(
      ownerId: 'owner',
      id: created.id,
    )).value;
    await schedules.setEnabled(
      ownerId: 'owner',
      id: created.id,
      enabled: false,
    );
    final rearmed = await schedules.setEnabled(
      ownerId: 'owner',
      id: created.id,
      enabled: true,
    );
    expect(rearmed.value.generation, 4);
    expect(rearmed.value.dueAt, afterFire.dueAt);
    expect(
      await schedules.markFired(
        id: created.id,
        occurrence: rearmed.value.dueAt,
        nextDue: rearmed.value.dueAt.add(const Duration(days: 1)),
        generation: 2,
      ),
      isFalse,
      reason: 'old generation advance never moves the new generation slot',
    );
    final afterFence = (await schedules.read(
      ownerId: 'owner',
      id: created.id,
    )).value;
    expect(afterFence.enabled, isTrue);
    expect(afterFence.dueAt, rearmed.value.dueAt);
  });

  test(
    '1319 backfills queued scheduled runs to their live schedule generation',
    () async {
      final legacy = await SqliteDatabase.open(
        '${directory.path}/legacy.sqlite',
        migrations: [
          ...allMigrations,
          ...accountsMigrations,
          ...messagesMigrations,
          ...agentMigrations,
          aiIdentityMigration,
        ],
      );
      await legacy.execute(
        "INSERT INTO account VALUES ('legacy-owner', 'Owner', 'human', 0, 0, 'hash', 0, 0)",
      );
      await legacy.execute(
        "INSERT INTO account VALUES ('legacy-ai-account', 'AI', 'ai', 0, 0, NULL, 0, 0)",
      );
      await legacy.execute(
        "INSERT INTO ai_profile VALUES ('legacy-ai', 'legacy-ai-account')",
      );
      final legacyCipher = AesGcmColumnCipher(
        List<int>.generate(32, (index) => 255 - index),
      );
      // The 1319 columns do not exist yet, so writes use the legacy SQL shapes.
      final scheduleId = 'sch_legacy';
      await legacy.execute(
        'INSERT INTO agent_schedules(id,owner_id,ai_id,schema_version,prompt,'
        'due_at,recurrence,enabled,deliver_to_chat,allowed_tool_ids,budget_caps,'
        'created_at,updated_at) VALUES(?,?,?,1,?,?,?,0,0,?,?,?,?)',
        [
          scheduleId,
          'legacy-owner',
          'legacy-ai',
          legacyCipher.encrypt(
            'legacy queued',
            aad: 'agent_schedule:$scheduleId',
          ),
          now.toIso8601String(),
          'daily',
          '[]',
          '{"maxSteps":3,"maxToolCalls":3,"maxDurationSeconds":30,'
              '"maxTokens":4096,"maxCostMicros":100000}',
          now.toIso8601String(),
          now.toIso8601String(),
        ],
      );
      await legacy.execute('UPDATE agent_schedules SET enabled=1 WHERE id=?', [
        scheduleId,
      ]);
      await legacy.execute(
        "INSERT INTO agent_runs(id,owner_id,ai_id,ai_account_id,conversation_id,"
        'source_message_id,status,policy_revision,tools_executed,created_at,'
        'updated_at,queue_seq,origin,schedule_id) '
        "VALUES('legacy-run','legacy-owner','legacy-ai','legacy-ai-account',"
        "'scheduled:$scheduleId',?,'queued',0,0,?,?,1,'scheduled',?)",
        [
          'scheduled:$scheduleId:${now.millisecondsSinceEpoch}',
          now.toIso8601String(),
          now.toIso8601String(),
          scheduleId,
        ],
      );
      await legacy.close();
      legacyCipher.dispose();

      final upgraded = await SqliteDatabase.open(
        '${directory.path}/legacy.sqlite',
        migrations: [
          ...allMigrations,
          ...accountsMigrations,
          ...messagesMigrations,
          ...agentMigrations,
          aiIdentityMigration,
          agentScheduleGenerationMigration,
        ],
      );
      addTearDown(upgraded.close);
      final scheduleRow = (await upgraded.query(
        'SELECT generation FROM agent_schedules WHERE id=?',
        [scheduleId],
      )).single;
      expect(scheduleRow['generation'], 1);
      final runRow = (await upgraded.query(
        'SELECT schedule_generation FROM agent_runs WHERE id=?',
        ['legacy-run'],
      )).single;
      expect(
        runRow['schedule_generation'],
        1,
        reason: 'legacy queued rows inherit the live schedule generation',
      );
    },
  );

  test(
    'a disable/re-enable at the same instant fences the scanned admission generation',
    () async {
      final broker = makeBroker();
      final schedule = await enabledSchedule(AgentScheduleRecurrence.daily);
      // Frozen clock: re-arming an already-due schedule lands on the SAME due
      // instant, so due_at/enabled alone cannot tell the generations apart.
      expect(schedule.dueAt, now);
      await schedules.setEnabled(
        ownerId: 'owner',
        id: schedule.id,
        enabled: false,
      );
      final rearmed = await schedules.setEnabled(
        ownerId: 'owner',
        id: schedule.id,
        enabled: true,
      );
      expect(rearmed.value.dueAt, schedule.dueAt);
      expect(rearmed.value.enabled, isTrue);

      final admission = await broker.admitScheduled(
        schedule,
        schedule.runFor(schedule.dueAt),
      );
      expect(admission.state, AgentScheduledLaunchState.skipped);
      expect(admission.errorCode, 'schedule_rescheduled');
      expect(admission.claimed, isFalse);
      expect(sessions, isEmpty, reason: 'a stale generation never starts');
      expect(await database.query('SELECT id FROM agent_runs'), isEmpty);

      // The current generation is admitted normally afterwards.
      final freshFuture = broker.admitScheduled(
        rearmed.value,
        rearmed.value.runFor(rearmed.value.dueAt),
      );
      owned.add(freshFuture);
      await waitFor(() async => sessions.length == 1, reason: 'fresh run');
      sessions.single.release.complete();
      final fresh = await freshFuture;
      expect(fresh.state, AgentScheduledLaunchState.started);
      await waitStatus(broker, fresh.runId!, AgentRunStatus.completed);
    },
  );
}

final class _ControlledSession implements AgentRunSession {
  _ControlledSession(this.launch);

  final AgentRunLaunch launch;
  final Completer<void> release = Completer<void>();

  @override
  Future<AgentRunOutcome> run() async {
    await release.future;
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
