// P4-t1 fix: a scheduled run that has to QUEUE behind a busy slot.
//
// Two behaviours are pinned here, because they are exactly the two ways a
// queued scheduled run could disappear without a trace:
//
// * a one-off (`once`) schedule consumes its only occurrence the moment it is
//   fired, which disables the schedule. That is EXHAUSTION, not the owner
//   switching it off: its queued run must still start when the slot frees.
// * every queue-failure path must record the schedule outcome (`last_status`
//   stops being `queued`) and one `agent.schedule.failed` audit row, not just a
//   run-level failure.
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

  final now = DateTime.utc(2026, 12, 12, 12);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-scheduled-queue-');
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
        session.hooks = launch.hooks;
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
    AgentScheduleRecurrence recurrence,
  ) async {
    final created = await schedules.create(
      ownerId: 'owner',
      draft: AgentScheduleDraft(
        ai: AiId.parse('agent-ai'),
        prompt: 'summarise the owner unread messages',
        dueAt: now,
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

  test('a queued one-off still runs when the slot frees', () async {
    final busy = await enabledSchedule(AgentScheduleRecurrence.daily);
    final once = await enabledSchedule(AgentScheduleRecurrence.once);
    final onceOccurrence = once.dueAt;
    final broker = makeBroker();

    // The single run slot is already taken by the recurring schedule.
    final occupying = broker.admitScheduled(busy, busy.runFor(busy.dueAt));
    owned.add(occupying);
    await waitFor(
      () async => sessions.length == 1,
      reason: 'the slot to be taken by the recurring schedule',
    );

    // The one-off occurrence therefore has to queue ...
    final admission = await broker.admitScheduled(
      once,
      once.runFor(onceOccurrence),
    );
    expect(admission.state, AgentScheduledLaunchState.queued);
    final onceRunId = admission.runId!;
    expect((await view(broker, onceRunId)).status, AgentRunStatus.queued);

    // ... and the scheduler then consumes (and disables) its only occurrence,
    // exactly as `markFired` does after a successful admission.
    expect(
      await schedules.markFired(
        id: once.id,
        occurrence: onceOccurrence,
        nextDue: null,
      ),
      isTrue,
    );
    final exhausted = (await schedules.read(
      ownerId: 'owner',
      id: once.id,
    )).value;
    expect(exhausted.enabled, isFalse, reason: 'a one-off auto-disables');
    expect(exhausted.consumedOccurrenceAt, onceOccurrence);
    expect(exhausted.lastStatus, 'queued');

    // The slot frees: the exhausted one-off must still start.
    sessions.first.release.complete();
    await waitFor(
      () async => sessions.length == 2,
      reason: 'the queued one-off to start once the slot frees',
    );
    final launch = sessions[1].launch;
    expect(launch.scheduled, isNotNull);
    expect(launch.scheduled!.scheduleId, once.id);
    expect(
      launch.sourceMessageId,
      'scheduled:${once.id}:${onceOccurrence.millisecondsSinceEpoch}',
    );
    sessions[1].release.complete();
    await waitStatus(broker, onceRunId, AgentRunStatus.completed);

    final after = (await schedules.read(ownerId: 'owner', id: once.id)).value;
    expect(after.lastRunId, onceRunId);
    expect(after.lastStatus, 'completed');
    expect(after.enabled, isFalse, reason: 'still exhausted, never re-armed');
  });

  test('a queue failure records the schedule outcome and one audit row', () async {
    final busy = await enabledSchedule(AgentScheduleRecurrence.daily);
    final queued = await enabledSchedule(AgentScheduleRecurrence.daily);
    final occurrence = queued.dueAt;
    final broker = makeBroker();

    final occupying = broker.admitScheduled(busy, busy.runFor(busy.dueAt));
    owned.add(occupying);
    await waitFor(
      () async => sessions.length == 1,
      reason: 'the slot to be taken',
    );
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
      ),
      isTrue,
    );

    // The owner switches the schedule off while its run still waits.
    await schedules.setEnabled(ownerId: 'owner', id: queued.id, enabled: false);

    sessions.first.release.complete();
    await waitStatus(broker, runId, AgentRunStatus.failed);
    final failed = await view(broker, runId);
    expect(failed.errorCode, 'schedule_disabled');
    expect(sessions, hasLength(1), reason: 'a refused queued run never starts');

    // The schedule no longer looks like it is still waiting.
    final after = (await schedules.read(ownerId: 'owner', id: queued.id)).value;
    expect(after.lastStatus, 'failed');
    expect(after.lastRunId, runId);

    // Exactly one schedule audit row for this failure, body-free.
    final rows = await database.query(
      "SELECT action, meta FROM audit_log WHERE action='agent.schedule.failed' "
      'AND target_id=?',
      [queued.id],
    );
    expect(rows, hasLength(1));
    final meta =
        jsonDecode(rows.single['meta'] as String) as Map<String, Object?>;
    expect(meta['runId'], runId);
    expect(meta['errorCode'], 'schedule_disabled');
    expect(meta['status'], 'failed');
    expect(rows.single['meta'], isNot(contains('summarise')));
    // The run-level failure surface is unchanged.
    expect(
      await database.query(
        "SELECT id FROM audit_log WHERE action='agent.run.failed' AND target_id=?",
        [runId],
      ),
      hasLength(1),
    );
    final events = (await broker.events(id: runId, ownerId: 'owner')).value;
    expect(events.map((event) => event.type), contains('run_failed'));
    expect(events.last.payload['errorCode'], 'schedule_disabled');
  });

  test(
    'a queued run whose schedule vanished fails visibly on both surfaces',
    () async {
      final busy = await enabledSchedule(AgentScheduleRecurrence.daily);
      final queued = await enabledSchedule(AgentScheduleRecurrence.daily);
      final occurrence = queued.dueAt;
      final broker = makeBroker();

      final occupying = broker.admitScheduled(busy, busy.runFor(busy.dueAt));
      owned.add(occupying);
      await waitFor(
        () async => sessions.length == 1,
        reason: 'the slot to be taken',
      );
      final admission = await broker.admitScheduled(
        queued,
        queued.runFor(occurrence),
      );
      expect(admission.state, AgentScheduledLaunchState.queued);
      final runId = admission.runId!;
      await schedules.markFired(
        id: queued.id,
        occurrence: occurrence,
        nextDue: occurrence.add(const Duration(days: 1)),
      );
      // The owner deletes the schedule while its run waits.
      expect(
        await schedules.delete(ownerId: 'owner', id: queued.id),
        isNotNull,
      );

      sessions.first.release.complete();
      await waitStatus(broker, runId, AgentRunStatus.failed);
      expect((await view(broker, runId)).errorCode, 'schedule_unavailable');
      // The schedule row is gone, but the failure is still on the durable audit.
      final rows = await database.query(
        "SELECT meta FROM audit_log WHERE action='agent.schedule.failed' "
        'AND target_id=?',
        [queued.id],
      );
      expect(rows, hasLength(1));
      final meta =
          jsonDecode(rows.single['meta'] as String) as Map<String, Object?>;
      expect(meta['runId'], runId);
      expect(meta['errorCode'], 'schedule_unavailable');
    },
  );
}

final class _ControlledSession implements AgentRunSession {
  _ControlledSession(this.launch);

  final AgentRunLaunch launch;
  final Completer<void> release = Completer<void>();
  late AgentRunHooks hooks;
  int cancelCalls = 0;

  @override
  Future<AgentRunOutcome> run() async {
    await release.future;
    return AgentRunOutcome.completed('answer-${launch.id}');
  }

  @override
  void cancel() {
    cancelCalls++;
    forceRelease();
  }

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
