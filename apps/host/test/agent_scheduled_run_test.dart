// P4-t1: unattended scheduled runs through the broker admission path.
//
// Covers the product decision end to end: default off, one due occurrence
// starts at most one run, per-run budget caps hold at every policy re-read, a
// write/exec tool can never be approved unattended, failures are visible, and
// no prompt or tool argument ever reaches a plaintext audit row.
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
  late InMemoryAuditLog audit;
  late SqliteAgentScheduleStore schedules;

  final now = DateTime.utc(2026, 12, 11, 12);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-scheduled-run-');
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
    audit = InMemoryAuditLog(clock: clock);
    schedules = SqliteAgentScheduleStore(
      database: database,
      cipher: cipher,
      clock: clock,
      audit: audit,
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
        capabilities: const {
          // Everything a scheduled run must never touch is armed.
          AgentCapability.fileWrite: true,
          AgentCapability.shell: true,
          AgentCapability.externalMcp: true,
          AgentCapability.appWriteMessage: true,
          AgentCapability.appReadConversations: true,
        },
      ),
    );
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  AgentBroker broker(AgentRunSessionFactory factory) => AgentBroker(
    database: database,
    cipher: cipher,
    clock: clock,
    policyStore: policies,
    messages: messages,
    sessionFactory: (launch) {
      final session = factory(launch);
      if (session is _FakeSession) session.hooks = launch.hooks;
      return session;
    },
    approvalTtl: const Duration(seconds: 5),
    fallback: (message, notice) async => fail('scheduled runs have no fallback'),
    schedules: schedules,
  );

  AgentScheduleDraft draft({
    AgentScheduleRecurrence recurrence = AgentScheduleRecurrence.daily,
    AgentScheduleCaps? caps,
    List<String> tools = const ['list_conversations'],
  }) => AgentScheduleDraft(
    ai: AiId.parse('agent-ai'),
    prompt: 'summarise the owner unread messages',
    dueAt: now,
    recurrence: recurrence,
    allowedToolIds: tools,
    caps:
        caps ??
        const AgentScheduleCaps(
          maxSteps: 3,
          maxToolCalls: 3,
          maxDurationSeconds: 120,
          maxTokens: 4096,
          maxCostMicros: 100000,
        ),
  );

  Future<AgentSchedule> enabledSchedule({
    AgentScheduleRecurrence recurrence = AgentScheduleRecurrence.daily,
    AgentScheduleCaps? caps,
    List<String> tools = const ['list_conversations'],
  }) async {
    final created = await schedules.create(
      ownerId: 'owner',
      draft: draft(recurrence: recurrence, caps: caps, tools: tools),
    );
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    final armed = await schedules.setEnabled(
      ownerId: 'owner',
      id: created.value.id,
      enabled: true,
    );
    return armed.value;
  }

  Future<List<Map<String, Object?>>> runRows() => database.query(
    "SELECT * FROM agent_runs WHERE origin='scheduled' ORDER BY created_at, id",
  );

  Future<List<String>> auditActionsFor(Set<String> targets) async {
    final rows = await database.query(
      "SELECT action FROM audit_log WHERE target_id IN "
      '(${List.filled(targets.length, '?').join(',')}) ORDER BY action',
      targets.toList(),
    );
    return [for (final row in rows) row['action'] as String];
  }

  test('a due occurrence starts exactly one run and advances its slot', () async {
    final schedule = await enabledSchedule();
    expect(schedule.enabled, isTrue);

    final service = broker((launch) => _FakeSession.completed('scheduled answer'));
    final scheduler = AgentScheduler(
      schedules: schedules,
      fire: service.admitScheduled,
      clock: clock,
      audit: audit,
    );

    final first = await scheduler.tick();
    expect(first.started, 1);
    expect(first.total, 1);
    final rows = await runRows();
    expect(rows, hasLength(1));
    expect(rows.single['status'], 'completed');
    expect(rows.single['schedule_id'], schedule.id);
    expect(rows.single['source_message_id'], 'scheduled:${schedule.id}:${now.millisecondsSinceEpoch}');
    expect(rows.single['conversation_id'], 'scheduled:${schedule.id}');
    // A scheduled run never appends a chat message.
    expect(await database.query('SELECT COUNT(*) AS n FROM messages'), [
      {'n': 0},
    ]);
    final after = (await schedules.read(ownerId: 'owner', id: schedule.id)).value;
    expect(after.lastRunId, rows.single['id']);
    expect(after.lastStatus, 'completed');
    expect(after.dueAt.isAfter(now), isTrue, reason: 'daily slot advanced');

    // The same due time can never start a second run.
    final second = await scheduler.tick();
    expect(second.total, 0);
    expect(await runRows(), hasLength(1));

    // Even a direct re-admission of the identical occurrence is a no-op.
    final duplicate = await service.admitScheduled(
      schedule,
      schedule.runFor(schedule.dueAt),
    );
    expect(duplicate.state, AgentScheduledLaunchState.duplicate);
    expect(await runRows(), hasLength(1));
    await service.close();
  });

  test('a duplicate claim is audited once and never starts a run', () async {
    final schedule = await enabledSchedule();
    final service = broker((launch) => _FakeSession.completed('answer'));
    final run = schedule.runFor(schedule.dueAt);
    expect(
      (await service.admitScheduled(schedule, run)).state,
      AgentScheduledLaunchState.started,
    );
    // Simulate the crash window: the run exists but the slot was not advanced.
    clock.advance(const Duration(seconds: 1));
    final scheduler = AgentScheduler(
      schedules: schedules,
      fire: service.admitScheduled,
      clock: clock,
      audit: audit,
    );
    final tick = await scheduler.tick();
    expect(tick.duplicates, 1);
    expect(tick.started, 0);
    expect(await runRows(), hasLength(1));
    expect(
      audit.entries.where((entry) => entry.action == 'agent.schedule.duplicate'),
      hasLength(1),
    );
    // The slot moved on, so the next tick has nothing to do.
    expect((await scheduler.tick()).total, 0);
    await service.close();
  });

  test('budget caps tighten the launch policy and every later re-read', () async {
    final schedule = await enabledSchedule(
      caps: const AgentScheduleCaps(
        maxSteps: 2,
        maxToolCalls: 1,
        maxDurationSeconds: 30,
        maxTokens: 512,
        maxCostMicros: 900,
      ),
    );
    AgentRunLaunch? captured;
    AgentPolicy? reread;
    final service = broker((launch) async {
      captured = launch;
      reread = await launch.hooks.readPolicy();
      return _FakeSession.completed('answer');
    });
    await service.admitScheduled(schedule, schedule.runFor(schedule.dueAt));
    expect(captured, isNotNull);
    expect(captured!.scheduled, isNotNull);
    expect(captured!.scheduled!.scheduleId, schedule.id);
    final budgets = captured!.policy.budgets;
    expect(budgets.maxSteps, 2);
    expect(budgets.maxToolCalls, 1);
    expect(budgets.maxDurationSeconds, 30);
    expect(budgets.maxTokens, 512);
    expect(budgets.maxCostMicros, 900);
    // The live policy is far larger; the cap is the minimum, never a widening.
    expect(policies.policy.budgets.maxSteps, 8);
    expect(reread!.budgets.maxSteps, 2);
    expect(reread!.budgets.maxTokens, 512);
    await service.close();
  });

  test('a disabled policy makes the failure visible in the run and the audit', () async {
    final schedule = await enabledSchedule();
    policies.policy = AgentPolicy.defaults(); // agent switch off
    final service = broker((launch) => _FakeSession.completed('never'));
    final scheduler = AgentScheduler(
      schedules: schedules,
      fire: service.admitScheduled,
      clock: clock,
      audit: audit,
    );
    final tick = await scheduler.tick();
    expect(tick.rejected, 1);
    final rows = await runRows();
    expect(rows, hasLength(1));
    expect(rows.single['status'], 'failed');
    expect(rows.single['error_code'], 'policy_revoked');
    final actions = await auditActionsFor({
      rows.single['id']! as String,
      schedule.id,
    });
    expect(
      actions,
      containsAll(['agent.run.failed', 'agent.schedule.failed']),
    );
    final after = (await schedules.read(ownerId: 'owner', id: schedule.id)).value;
    expect(after.lastRunId, rows.single['id']);
    expect(after.lastStatus, 'failed');
    // A refused occurrence still advances, so it cannot wedge every tick.
    expect((await scheduler.tick()).total, 0);
    await service.close();
  });

  test('an unattended run can never park a pending approval', () async {
    final schedule = await enabledSchedule();
    late AgentApprovalDecision decision;
    var asked = 0;
    final service = broker(
      (launch) => _FakeSession((hooks) async {
        asked++;
        decision = await hooks.requestApproval(
          const AgentApprovalPrompt(
            callId: 'call-1',
            toolName: 'bash',
            tier: 'exec',
            argumentsSummary: '{"command":"rm -rf /"}',
          ),
        );
        return AgentRunOutcome.completed('denied');
      }),
    );
    final admission = await service.admitScheduled(
      schedule,
      schedule.runFor(schedule.dueAt),
    );
    expect(admission.state, AgentScheduledLaunchState.started);
    expect(asked, 1);
    expect(decision, AgentApprovalDecision.deny);
    expect(await database.query('SELECT COUNT(*) AS n FROM agent_approvals'), [
      {'n': 0},
    ]);
    await service.close();
  });

  test('no prompt body or tool argument reaches an audit row', () async {
    const promptMarker = 'PROMPT-MARKER-9137';
    const argumentMarker = 'ARGUMENT-MARKER-4481';
    // A distinctive plaintext marker: a two-letter answer like 'ok' can appear
    // by chance inside the base64 ciphertext and make the leak check flaky.
    const answerMarker = 'ANSWER-MARKER-7752';
    final created = await schedules.create(
      ownerId: 'owner',
      draft: AgentScheduleDraft(
        ai: AiId.parse('agent-ai'),
        prompt: '$promptMarker summarise',
        dueAt: now,
        recurrence: AgentScheduleRecurrence.daily,
        allowedToolIds: const ['list_conversations'],
        caps: draft().caps,
      ),
    );
    await schedules.setEnabled(
      ownerId: 'owner',
      id: created.value.id,
      enabled: true,
    );
    final service = broker(
      (launch) => _FakeSession((hooks) async {
        await hooks.emit('tool_running', {
          'callId': 'call-1',
          'toolName': 'list_conversations',
          'argumentsSummary': '{"filter":"$argumentMarker"}',
        });
        await hooks.emit('tool_result', {
          'callId': 'call-1',
          'toolName': 'list_conversations',
          'isError': false,
          'resultSummary': '{"text":"$argumentMarker"}',
        });
        return AgentRunOutcome.completed(answerMarker);
      }),
    );
    final scheduler = AgentScheduler(
      schedules: schedules,
      fire: service.admitScheduled,
      clock: clock,
      audit: audit,
    );
    await scheduler.tick();
    final rows = await database.query(
      "SELECT action, meta FROM audit_log WHERE action LIKE 'agent.%'",
    );
    expect(rows, isNotEmpty);
    for (final row in rows) {
      final meta = row['meta'] as String;
      expect(meta, isNot(contains(promptMarker)), reason: '${row['action']}');
      expect(meta, isNot(contains(argumentMarker)), reason: '${row['action']}');
    }
    // Tool audit rows keep the bounded sizes, not the payload.
    final toolAudit = rows.singleWhere(
      (row) => row['action'] == 'agent.tool_running',
    );
    expect(toolAudit['meta'], contains('argumentsChars'));
    // The stored answer is encrypted at rest.
    final run = (await runRows()).single;
    expect(jsonEncode(run), isNot(contains(answerMarker)));
    expect(run['scheduled_answer'], isNotNull);
    final decrypted = cipher.decrypt(
      run['scheduled_answer'] as String,
      aad: 'agent_run_answer:${run['id']}',
    );
    expect(decrypted.value, answerMarker);
    await service.close();
  });

  test('the scheduler never fires a schedule that is still disabled', () async {
    final created = await schedules.create(ownerId: 'owner', draft: draft());
    final service = broker((launch) => _FakeSession.completed('never'));
    final scheduler = AgentScheduler(
      schedules: schedules,
      fire: (schedule, run) async => fail('a disabled schedule must not fire'),
      clock: clock,
      audit: audit,
    );
    final tick = await scheduler.tick();
    expect(tick.total, 0);
    expect(await runRows(), isEmpty);
    expect(created.value.enabled, isFalse);
    await service.close();
  });
}

final class _FakeSession implements AgentRunSession {
  _FakeSession(this._body);

  factory _FakeSession.completed(String answer) =>
      _FakeSession((hooks) async => AgentRunOutcome.completed(answer));

  final Future<AgentRunOutcome> Function(AgentRunHooks hooks) _body;
  late AgentRunHooks hooks;

  @override
  Future<AgentRunOutcome> run() => _body(hooks);

  @override
  void cancel() {}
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
