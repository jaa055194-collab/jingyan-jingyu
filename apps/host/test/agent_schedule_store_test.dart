// P4-t1: durable scheduled-run storage.
//
// Covers the product decision at the storage boundary: a schedule is born
// DISABLED, only read-tier tool ids may be stored, budget caps can only tighten
// the policy budgets, reads are owner-scoped, and the stored prompt is
// encrypted at rest.
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_schedules.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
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
  late InMemoryAuditLog audit;
  late SqliteAgentScheduleStore store;

  final now = DateTime.utc(2026, 12, 11, 12);

  AgentScheduleDraft draft({
    String aiId = 'agent-ai',
    String prompt = 'summarise my unread messages',
    DateTime? dueAt,
    AgentScheduleRecurrence recurrence = AgentScheduleRecurrence.daily,
    List<String> tools = const ['list_conversations', 'read_messages'],
    AgentScheduleCaps? caps,
    bool deliverToChat = false,
  }) => AgentScheduleDraft(
    ai: AiId.parse(aiId),
    prompt: prompt,
    dueAt: dueAt ?? now,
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
    deliverToChat: deliverToChat,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-schedule-');
    database = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...agentMigrations,
        agentScheduleGenerationMigration,
        aiIdentityMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(now);
    audit = InMemoryAuditLog(clock: clock);
    store = SqliteAgentScheduleStore(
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
    await database.execute(
      "INSERT INTO account VALUES ('other-owner', 'Other', 'human', 0, 0, 'hash', 0, 0)",
    );
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  test('migration 1305 stores a schedule DISABLED with an encrypted prompt', () async {
    final created = await store.create(ownerId: 'owner', draft: draft());
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    final schedule = created.value;
    expect(schedule.enabled, isFalse, reason: 'default off');
    expect(schedule.ownerId, 'owner');
    expect(schedule.aiId, 'agent-ai');
    expect(schedule.aiAccountId, 'ai-account');
    expect(schedule.prompt, 'summarise my unread messages');

    final row = (await database.query(
      'SELECT * FROM agent_schedules WHERE id=?',
      [schedule.id],
    )).single;
    expect(row['enabled'], 0);
    // The prompt is owner text: never plaintext at rest.
    expect(row.toString(), isNot(contains('summarise my unread messages')));
    expect(row['allowed_tool_ids'], contains('list_conversations'));
    expect(row['budget_caps'], contains('maxToolCalls'));

    // The creation audit row is body-free.
    final createdAudit = (await database.query(
      "SELECT action, meta FROM audit_log WHERE action='agent.schedule.created'",
    )).single;
    final meta = createdAudit['meta'] as String;
    expect(meta, contains('"promptChars":${schedule.prompt.runes.length}'));
    expect(meta, isNot(contains('summarise my unread messages')));
    expect(meta, contains('"enabled":false'));
  });

  test('a disabled schedule is never due; enabling is the explicit opt-in', () async {
    final schedule = (await store.create(ownerId: 'owner', draft: draft())).value;
    expect((await store.due(now: now)).value, isEmpty);

    final enabled = await store.setEnabled(
      ownerId: 'owner',
      id: schedule.id,
      enabled: true,
    );
    expect(enabled.isOk, isTrue);
    expect(enabled.value.enabled, isTrue);
    final due = await store.due(now: now);
    expect(due.value.map((value) => value.id), [schedule.id]);

    await store.setEnabled(ownerId: 'owner', id: schedule.id, enabled: false);
    expect((await store.due(now: now)).value, isEmpty);
  });

  test('only read-tier tool ids can be stored in a schedule', () async {
    // A write, an exec and an external-MCP surface are all rejected at parse.
    for (final tool in [
      'bash',
      'write',
      'edit',
      'send_message',
      'publish_moment',
      'write_memory',
      'mcp',
      'web_search',
    ]) {
      expect(
        () => AgentScheduleDraft.parse({
          'aiId': 'agent-ai',
          'prompt': 'read only',
          'dueAt': now.toIso8601String(),
          'recurrence': 'daily',
          'allowedToolIds': [tool],
          'budgetCaps': draft().caps.toJson(),
        }, now: now),
        throwsFormatException,
        reason: '$tool must never be schedulable',
      );
    }
    // The read tier itself parses, and a scheduled run built from it allows
    // only those ids.
    final parsed = AgentScheduleDraft.parse({
      'aiId': 'agent-ai',
      'prompt': 'read only',
      'dueAt': now.toIso8601String(),
      'recurrence': 'daily',
      'allowedToolIds': ['read', 'list_conversations'],
      'budgetCaps': draft().caps.toJson(),
    }, now: now);
    final run = AgentScheduledRun(
      scheduleId: 'sch_x',
      occurrenceAt: now,
      // A corrupted/hostile allowlist is filtered at construction.
      allowedToolIds: [...parsed.allowedToolIds, 'bash', 'write', 'mcp'],
      caps: parsed.caps,
    );
    expect(run.allowedToolIds, {'read', 'list_conversations'});
    expect(run.allows('read'), isTrue);
    expect(run.allows('list_conversations'), isTrue);
    for (final forbidden in ['bash', 'write', 'edit', 'mcp', 'task']) {
      expect(run.allows(forbidden), isFalse, reason: forbidden);
    }
    expect(run.occurrenceSourceId, 'scheduled:sch_x:${now.millisecondsSinceEpoch}');
  });

  test('budget caps can only tighten the live policy budgets', () {
    const caps = AgentScheduleCaps(
      maxSteps: 2,
      maxToolCalls: 100,
      maxDurationSeconds: 30,
      maxTokens: 1000,
      maxCostMicros: 5000,
    );
    final live = AgentBudgets.defaults();
    final capped = caps.clampBudgets(live);
    expect(capped.maxSteps, 2);
    expect(capped.maxToolCalls, live.maxToolCalls, reason: 'cap is a maximum');
    expect(capped.maxDurationSeconds, 30);
    expect(capped.maxTokens, 1000);
    expect(capped.maxCostMicros, 5000);
    // Daily and tool-count budgets are policy-wide, not per-run.
    expect(capped.dailyTokens, live.dailyTokens);
    expect(capped.toolCountCap, live.toolCountCap);
    // An out-of-range cap is rejected, not clamped silently.
    expect(
      () => AgentScheduleCaps.parse({
        'maxSteps': 0,
        'maxToolCalls': 1,
        'maxDurationSeconds': 1,
        'maxTokens': 1,
        'maxCostMicros': 1,
      }),
      throwsFormatException,
    );
    expect(
      () => AgentScheduleCaps.parse({
        'maxSteps': 1,
        'maxToolCalls': 1,
        'maxDurationSeconds': 1,
        'maxTokens': 1,
      }),
      throwsFormatException,
    );
  });

  test('reads and mutations are owner scoped', () async {
    final schedule = (await store.create(ownerId: 'owner', draft: draft())).value;
    expect((await store.list(ownerId: 'other-owner')).value, isEmpty);
    expect((await store.list(ownerId: 'owner')).value.single.id, schedule.id);
    expect(
      (await store.read(ownerId: 'other-owner', id: schedule.id)).isErr,
      isTrue,
    );
    expect(
      (await store.setEnabled(
        ownerId: 'other-owner',
        id: schedule.id,
        enabled: true,
      )).isErr,
      isTrue,
    );
    expect((await store.delete(ownerId: 'other-owner', id: schedule.id)).isErr, isTrue);
    expect(
      (await database.query('SELECT enabled FROM agent_schedules')).single['enabled'],
      0,
    );
    // A foreign AI identity cannot be scheduled at all.
    final foreign = await store.create(
      ownerId: 'other-owner',
      draft: draft(),
    );
    expect(foreign.isErr, isTrue);
    expect(foreign.failureOrNull!.code, FailureCode.notFound);
  });

  test('markFired CAS advances the slot once and disables a one-shot', () async {
    final schedule = (await store.create(
      ownerId: 'owner',
      draft: draft(recurrence: AgentScheduleRecurrence.once),
    )).value;
    await store.setEnabled(ownerId: 'owner', id: schedule.id, enabled: true);
    final occurrence = schedule.dueAt;
    expect(
      await store.markFired(
        id: schedule.id,
        occurrence: occurrence,
        nextDue: null,
      ),
      isTrue,
    );
    // A second tick cannot re-advance the same occurrence.
    expect(
      await store.markFired(
        id: schedule.id,
        occurrence: occurrence,
        nextDue: null,
      ),
      isFalse,
    );
    final after = (await store.read(ownerId: 'owner', id: schedule.id)).value;
    expect(after.enabled, isFalse, reason: 'a one-shot auto-disables');
    expect((await store.due(now: now)).value, isEmpty);

    // Re-arming an overdue schedule starts a fresh occurrence, never a replay
    // of the fired slot.
    clock.advance(const Duration(minutes: 5));
    final rearmed = await store.setEnabled(
      ownerId: 'owner',
      id: schedule.id,
      enabled: true,
    );
    expect(rearmed.value.dueAt.isAfter(occurrence), isTrue);
  });

  test('declareRun and markOutcome keep the visible last status', () async {
    final schedule = (await store.create(ownerId: 'owner', draft: draft())).value;
    expect(await store.declareRun(id: schedule.id, runId: 'run-1', status: 'running'), isTrue);
    expect(await store.markOutcome(id: schedule.id, runId: 'run-1', status: 'failed'), isTrue);
    final read = (await store.read(ownerId: 'owner', id: schedule.id)).value;
    expect(read.lastRunId, 'run-1');
    expect(read.lastStatus, 'failed');
    expect(read.toJson()['lastStatus'], 'failed');
    // A stale run id never overwrites the pointer.
    expect(await store.markOutcome(id: schedule.id, runId: 'run-0', status: 'completed'), isFalse);
  });

  test('delivery is default OFF, owner scoped, audited and guarded', () async {
    final created = (await store.create(ownerId: 'owner', draft: draft())).value;
    // Default off: the answer stays encrypted on the run row.
    expect(created.deliverToChat, isFalse);
    expect(created.toJson()['deliverToChat'], isFalse);
    expect(created.lastDeliveryStatus, isNull);
    expect(created.toJson().containsKey('lastDeliveryStatus'), isFalse);

    // Arming is its own explicit, audited owner action (a durable audit row).
    final armed = await store.setDelivery(
      ownerId: 'owner',
      id: created.id,
      deliverToChat: true,
    );
    expect(armed.value.deliverToChat, isTrue);
    expect(armed.value.toJson()['deliverToChat'], isTrue);
    Future<List<Object?>> deliveryAudits() async => [
      for (final row in await database.query(
        "SELECT action FROM audit_log WHERE action LIKE 'agent.schedule.delivery%' "
        'ORDER BY action',
      ))
        row['action'],
    ];
    expect(await deliveryAudits(), ['agent.schedule.delivery_on']);
    // Re-arming to the same value is a no-op: no second audit row.
    await store.setDelivery(ownerId: 'owner', id: created.id, deliverToChat: true);
    expect(await deliveryAudits(), ['agent.schedule.delivery_on']);
    // Disarming records the opposite row, body-free.
    await store.setDelivery(ownerId: 'owner', id: created.id, deliverToChat: false);
    expect(await deliveryAudits(), [
      'agent.schedule.delivery_off',
      'agent.schedule.delivery_on',
    ]);
    final auditMeta = await database.query(
      "SELECT meta FROM audit_log WHERE action='agent.schedule.delivery_off'",
    );
    expect(auditMeta.single['meta'], '{"deliverToChat":false}');
    // A foreign owner can neither read nor toggle it.
    final foreign = await store.setDelivery(
      ownerId: 'other-owner',
      id: created.id,
      deliverToChat: false,
    );
    expect(foreign.isErr, isTrue);
    expect(foreign.failureOrNull!.code, FailureCode.notFound);

    // The delivery outcome is recorded on the schedule row, guarded on the run.
    expect(
      await store.declareRun(id: created.id, runId: 'run-1', status: 'completed'),
      isTrue,
    );
    expect(
      await store.markDelivery(id: created.id, runId: 'run-1', status: 'delivered'),
      isTrue,
    );
    expect(
      await store.markDelivery(id: created.id, runId: 'run-0', status: 'failed'),
      isFalse,
      reason: 'a stale run id never rewrites the visible outcome',
    );
    final after = (await store.read(ownerId: 'owner', id: created.id)).value;
    expect(after.lastDeliveryStatus, 'delivered');
    expect(after.toJson()['lastDeliveryStatus'], 'delivered');
  });

  test('a consumed one-off is not an owner-disabled schedule', () async {
    final once = (await store.create(
      ownerId: 'owner',
      draft: draft(recurrence: AgentScheduleRecurrence.once),
    )).value;
    await store.setEnabled(ownerId: 'owner', id: once.id, enabled: true);
    final occurrence = (await store.read(ownerId: 'owner', id: once.id)).value.dueAt;
    expect(occurrence.isAfter(now) || occurrence.isAtSameMomentAs(now), isTrue);

    // Firing the only occurrence consumes it and exhausts the schedule.
    expect(
      await store.markFired(id: once.id, occurrence: occurrence, nextDue: null),
      isTrue,
    );
    final exhausted = (await store.read(ownerId: 'owner', id: once.id)).value;
    expect(exhausted.enabled, isFalse, reason: 'a one-shot auto-disables');
    expect(exhausted.consumedOccurrenceAt, occurrence);
    expect(exhausted.consumed(occurrence), isTrue);
    expect(exhausted.toJson()['consumedAt'], occurrence.toUtc().toIso8601String());
    // Only THAT occurrence is consumed; a new one is not.
    expect(exhausted.consumed(occurrence.add(const Duration(days: 1))), isFalse);

    // A recurring schedule records no consumed occurrence.
    final daily = (await store.create(ownerId: 'owner', draft: draft())).value;
    await store.setEnabled(ownerId: 'owner', id: daily.id, enabled: true);
    final dailyDue = (await store.read(ownerId: 'owner', id: daily.id)).value.dueAt;
    expect(
      await store.markFired(
        id: daily.id,
        occurrence: dailyDue,
        nextDue: dailyDue.add(const Duration(days: 1)),
      ),
      isTrue,
    );
    final advanced = (await store.read(ownerId: 'owner', id: daily.id)).value;
    expect(advanced.enabled, isTrue);
    expect(advanced.consumedOccurrenceAt, isNull);

    // The owner switching it off is a DIFFERENT state: disabled, not consumed.
    await store.setEnabled(ownerId: 'owner', id: daily.id, enabled: false);
    final off = (await store.read(ownerId: 'owner', id: daily.id)).value;
    expect(off.enabled, isFalse);
    expect(off.consumedOccurrenceAt, isNull);
    expect(off.consumed(off.dueAt), isFalse);
  });
}
