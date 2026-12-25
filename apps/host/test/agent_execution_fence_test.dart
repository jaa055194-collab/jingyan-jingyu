// R3/G7 PR2 — execution-lease fence on scheduled claims.
//
// When an execution lease is provisioned for (owner, ai), the broker's claim
// re-checks holder + generation in the same transaction that writes the run
// row: a frozen lease, or a lease held by the other side, means the occurrence
// is skipped with zero run rows and zero model calls. An unprovisioned lease
// keeps the pre-PR2 behaviour (covered by agent_scheduled_claim_test.dart).
import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_execution_lease.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_scheduler.dart';
import 'package:jingyu_host/src/agent/agent_schedules.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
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
  late AgentExecutionLease lease;
  late AgentBroker broker;
  late int modelCalls;

  final now = DateTime.utc(2026, 12, 13, 12);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-exec-fence-');
    database = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: defaultMigrationPlan(),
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
    modelCalls = 0;
    audit = InMemoryAuditLog(clock: clock);
    lease = AgentExecutionLease(
      database: database,
      clock: () => clock.now().millisecondsSinceEpoch,
    );
    broker = AgentBroker(
      database: database,
      cipher: cipher,
      clock: clock,
      policyStore: policies,
      messages: messages,
      sessionFactory: (launch) async {
        modelCalls++;
        return _Session(launch);
      },
      approvalTtl: const Duration(minutes: 1),
      fallback: (message, notice) async =>
          fail('scheduled runs have no fallback'),
      schedules: schedules,
      executionLease: lease,
    );
  });

  tearDown(() async {
    await broker.close();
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

  Future<void> armDueSchedule() async {
    final created = await schedules.create(
      ownerId: 'owner',
      draft: AgentScheduleDraft(
        ai: AiId.parse('agent-ai'),
        prompt: 'due occurrence under a provisioned lease',
        dueAt: now.add(const Duration(minutes: 1)),
        recurrence: AgentScheduleRecurrence.once,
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
    clock.advance(const Duration(minutes: 5));
  }

  Future<int> runCount() async {
    final rows = await database.query(
      "SELECT COUNT(*) AS n FROM agent_runs WHERE origin='scheduled'",
    );
    return rows.single['n'] as int;
  }

  test('a frozen lease skips the occurrence with zero writes and zero model calls', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.remoteHost,
      holderId: 'builtin-dsh',
      expectedGeneration: 1,
    );
    await lease.beginHandover(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderId: 'builtin-dsh',
      expectedGeneration: 1,
    );
    await armDueSchedule();

    final tick = await scheduler().tick();
    expect(tick.skipped, 1);
    expect(modelCalls, 0);
    expect(await runCount(), 0);
  });

  test('a lease held by the other side skips the claim', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    await armDueSchedule();

    final tick = await scheduler().tick();
    expect(tick.skipped, 1);
    expect(modelCalls, 0);
    expect(await runCount(), 0);
  });

  test('an active lease held by builtin-dsh admits the occurrence', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.remoteHost,
      holderId: 'builtin-dsh',
      expectedGeneration: 1,
    );
    await armDueSchedule();

    final tick = await scheduler().tick();
    expect(tick.started, 1);
    expect(modelCalls, 1);
    expect(await runCount(), 1);
  });
}

final class _Session implements AgentRunSession {
  _Session(this.launch);

  final AgentRunLaunch launch;
  late AgentRunHooks hooks;

  @override
  Future<AgentRunOutcome> run() async =>
      AgentRunOutcome.completed('answer-${launch.id}');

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
