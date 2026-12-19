// P4-t2: delivering a scheduled run's answer into the owner's OWN private chat.
//
// The product decision is structural and pinned here:
//
// * the toggle is per schedule and DEFAULT OFF, so an unarmed schedule appends
//   nothing anywhere;
// * an armed schedule appends the bounded answer into the owner's own direct
//   conversation with exactly that AI, through the same encrypted message store
//   every chat reply uses;
// * a group or another account can never receive it: the target is resolved
//   from the owner's own enabled consent grant, which is bound to a canonical
//   `direct_conversations` pair and to that AI account;
// * one delivery attempt leaves exactly one body-free audit row, and a failed
//   delivery is visible on the run row, the schedule row and the audit.
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_scheduled_delivery.dart';
import 'package:jingyu_host/src/agent/agent_schedules.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/composition/agent_scheduled_delivery_sqlite.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/message_append_port.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

final class _RecordingFollowUps implements MessageFollowUps<Tx> {
  final List<({String message, String origin, int revision})> calls = [];

  @override
  Future<EnqueueReceipt> enqueueInTransaction(
    Tx tx,
    String message,
    String origin,
    int revision,
  ) async {
    calls.add((message: message, origin: origin, revision: revision));
    return const EnqueueReceipt(indexAck: true, eventAck: false);
  }
}

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late _PolicyStore policies;
  late SqliteAgentScheduleStore schedules;
  late InMemoryAuditLog audit;
  late List<AgentBroker> brokers;

  final now = DateTime.utc(2026, 12, 13, 9);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-delivery-');
    database = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
        ownerAiDirectMigration,
        aiIdentityMigration,
        ...agentMigrations,
        agentScheduleGenerationMigration,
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
    // The owner's own canonical direct conversation with this AI, plus the
    // explicit consent grant that makes it usable.
    await database.execute(
      "INSERT INTO direct_conversations VALUES ('direct', 'ai-account', 'owner', 0)",
    );
    await database.execute(
      "INSERT INTO owner_ai_direct_grants VALUES "
      "('owner','agent-ai','ai-account','direct',1,1,0)",
    );
    policies = _PolicyStore(
      AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
      ),
    );
    brokers = [];
  });

  tearDown(() async {
    for (final broker in brokers) {
      try {
        await broker.close();
      } catch (_) {}
    }
    await database.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  AgentBroker broker({String answer = 'scheduled answer'}) {
    final service = AgentBroker(
      database: database,
      cipher: cipher,
      clock: clock,
      policyStore: policies,
      messages: messages,
      sessionFactory: (launch) async => _FakeSession(answer),
      approvalTtl: const Duration(minutes: 1),
      fallback: (message, notice) async =>
          fail('scheduled runs have no fallback'),
      schedules: schedules,
      // Exactly the wiring the host composer does: the cross-module SQLite
      // adapter is injected as the broker's delivery port.
      delivery: SqliteAgentScheduledDelivery(
        database: database,
        messages: messages,
        clock: clock,
      ),
    );
    brokers.add(service);
    return service;
  }

  Future<AgentSchedule> schedule({bool deliverToChat = false}) async {
    final created = await schedules.create(
      ownerId: 'owner',
      draft: AgentScheduleDraft(
        ai: AiId.parse('agent-ai'),
        prompt: 'summarise the owner unread messages',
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
        deliverToChat: deliverToChat,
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

  Future<Map<String, Object?>> runRow(String runId) async =>
      (await database.query('SELECT * FROM agent_runs WHERE id=?', [
        runId,
      ])).single;

  Future<List<Map<String, Object?>>> deliveryAudits() => database.query(
    "SELECT * FROM audit_log WHERE action LIKE 'agent.schedule.deliver%' "
    'ORDER BY action',
  );

  test(
    'delivery is OFF by default: the answer only lands on the run row',
    () async {
      final created = await schedule();
      expect(created.deliverToChat, isFalse);

      final service = broker();
      final admission = await service.admitScheduled(
        created,
        created.runFor(created.dueAt),
      );
      expect(admission.state, AgentScheduledLaunchState.started);

      final run = await runRow(admission.runId!);
      expect(run['status'], 'completed');
      expect(run['scheduled_answer'], isNotNull);
      expect(run['scheduled_delivery_status'], isNull);
      expect(await database.query('SELECT * FROM messages'), isEmpty);
      expect(await deliveryAudits(), isEmpty);

      final after = (await schedules.read(
        ownerId: 'owner',
        id: created.id,
      )).value;
      expect(after.lastDeliveryStatus, isNull);
      expect(after.toJson().containsKey('lastDeliveryStatus'), isFalse);

      // The run view exposes the delivery surface without inventing one.
      final view = (await service.runState(
        id: admission.runId!,
        ownerId: 'owner',
      )).value;
      expect(view.deliveryStatus, isNull);
      expect(view.deliveryErrorCode, isNull);
    },
  );

  test(
    'an armed schedule delivers into the owner own chat exactly once',
    () async {
      final created = await schedule(deliverToChat: true);
      expect(created.deliverToChat, isTrue);

      final service = broker(answer: 'scheduled answer');
      final admission = await service.admitScheduled(
        created,
        created.runFor(created.dueAt),
      );
      expect(admission.state, AgentScheduledLaunchState.started);
      final runId = admission.runId!;

      // The answer is appended to the owner's own direct conversation, sent by
      // the AI account, with the run's deterministic idempotency key.
      final rows = await database.query('SELECT * FROM messages');
      expect(rows, hasLength(1));
      final message = rows.single;
      expect(message['conversation_id'], 'direct');
      expect(message['sender_id'], 'ai-account');
      expect(message['client_msg_id'], agentDeliveryClientMsgId(runId));
      expect(message['kind'], 'text');
      final body =
          jsonDecode(
                cipher
                    .decrypt(
                      message['body'] as String,
                      aad: 'messages:body:${message['message_id']}',
                    )
                    .value,
              )
              as Map<String, Object?>;
      expect(body['text'], 'scheduled answer');
      expect(body['source'], 'scheduled');

      // The run row points at the delivered message and records the outcome.
      final run = await runRow(runId);
      expect(run['status'], 'completed');
      expect(run['scheduled_delivery_status'], agentDeliveryDelivered);
      expect(run['scheduled_delivery_error'], isNull);
      expect(run['final_message_id'], message['message_id']);
      // The schedule row is the schedule-level surface.
      final after = (await schedules.read(
        ownerId: 'owner',
        id: created.id,
      )).value;
      expect(after.lastDeliveryStatus, agentDeliveryDelivered);
      expect(after.lastStatus, 'completed');

      // Exactly one audit row per delivery attempt, and it carries no body.
      final audits = await deliveryAudits();
      expect(audits, hasLength(1));
      expect(audits.single['action'], 'agent.schedule.delivered');
      expect(audits.single['target_kind'], 'agent_schedule');
      expect(audits.single['target_id'], created.id);
      final meta =
          jsonDecode(audits.single['meta'] as String) as Map<String, Object?>;
      expect(meta['runId'], runId);
      expect(meta['status'], agentDeliveryDelivered);
      expect(meta['messageId'], message['message_id']);
      expect(meta['answerChars'], 'scheduled answer'.runes.length);
      expect(audits.single['meta'], isNot(contains('scheduled answer')));
      expect(audits.single['meta'], isNot(contains('summarise')));

      // The run view projects the same outcome.
      final view = (await service.runState(id: runId, ownerId: 'owner')).value;
      expect(view.deliveryStatus, agentDeliveryDelivered);
      expect(view.deliveryErrorCode, isNull);
      expect(view.finalMessageId, message['message_id']);
    },
  );

  test(
    'scheduled Agent delivery registers the agent origin in the append transaction',
    () async {
      final followUps = _RecordingFollowUps();
      messages.followUps = followUps;
      final created = await schedule(deliverToChat: true);
      final service = broker(answer: 'scheduled answer');
      final admission = await service.admitScheduled(
        created,
        created.runFor(created.dueAt),
      );
      expect(admission.state, AgentScheduledLaunchState.started);
      final message = (await database.query('SELECT * FROM messages')).single;
      expect(followUps.calls, hasLength(1));
      expect(followUps.calls.single.message, message['message_id']);
      expect(followUps.calls.single.origin, MessageOrigin.agent);
      expect(followUps.calls.single.revision, 0);
    },
  );

  test(
    'a failed delivery is visible on the run, the schedule and the audit',
    () async {
      // The owner revoked consent (the canonical conversation stays).
      await database.execute('DELETE FROM owner_ai_direct_grants');
      final created = await schedule(deliverToChat: true);

      final service = broker(answer: 'scheduled answer');
      final admission = await service.admitScheduled(
        created,
        created.runFor(created.dueAt),
      );
      final runId = admission.runId!;

      // The run itself still completed; only its delivery failed.
      final run = await runRow(runId);
      expect(run['status'], 'completed');
      expect(run['scheduled_answer'], isNotNull);
      expect(run['scheduled_delivery_status'], agentDeliveryFailed);
      expect(run['scheduled_delivery_error'], 'private_chat_unavailable');
      expect(run['final_message_id'], isNull);
      expect(await database.query('SELECT * FROM messages'), isEmpty);

      final after = (await schedules.read(
        ownerId: 'owner',
        id: created.id,
      )).value;
      expect(after.lastDeliveryStatus, agentDeliveryFailed);

      final audits = await deliveryAudits();
      expect(audits, hasLength(1));
      expect(audits.single['action'], 'agent.schedule.delivery_failed');
      expect(audits.single['target_id'], created.id);
      final meta =
          jsonDecode(audits.single['meta'] as String) as Map<String, Object?>;
      expect(meta['runId'], runId);
      expect(meta['status'], agentDeliveryFailed);
      expect(meta['errorCode'], 'private_chat_unavailable');
      expect(audits.single['meta'], isNot(contains('scheduled answer')));

      final view = (await service.runState(id: runId, ownerId: 'owner')).value;
      expect(view.deliveryStatus, agentDeliveryFailed);
      expect(view.deliveryErrorCode, 'private_chat_unavailable');
    },
  );

  test('a group and another account can never receive the answer', () async {
    // A group exists between the owner and the AI, and another owner has a
    // canonical conversation with their own AI.
    await database.execute(
      "INSERT INTO social_conversations VALUES "
      "('group-1','owner','Team','all',0)",
    );
    await database.execute(
      "INSERT INTO social_members VALUES ('group-1','owner',0,1)",
    );
    await database.execute(
      "INSERT INTO social_members VALUES ('group-1','ai-account',0,1)",
    );
    await database.execute(
      "INSERT INTO account VALUES ('owner-b', 'Owner B', 'human', 0, 0, 'hash', 0, 0)",
    );
    await database.execute(
      "INSERT INTO account VALUES ('ai-account-b', 'AI B', 'ai', 0, 0, NULL, 0, 0)",
    );
    await database.execute(
      "INSERT INTO direct_conversations VALUES ('conv-b', 'ai-account-b', 'owner-b', 0)",
    );
    // Tampered grant: it names the owner and the owner's AI, but the only
    // conversation bound to it belongs to ANOTHER owner.
    await database.execute('DELETE FROM owner_ai_direct_grants');
    await database.execute(
      "INSERT INTO owner_ai_direct_grants VALUES "
      "('owner','agent-ai','ai-account','conv-b',1,1,0)",
    );
    final created = await schedule(deliverToChat: true);

    final service = broker(answer: 'scheduled answer');
    final admission = await service.admitScheduled(
      created,
      created.runFor(created.dueAt),
    );
    final run = await runRow(admission.runId!);
    expect(run['scheduled_delivery_status'], agentDeliveryFailed);
    expect(run['scheduled_delivery_error'], 'private_chat_unavailable');
    // Nothing was appended anywhere: not to the group, not to the other
    // owner's conversation, and no new conversation was invented.
    expect(await database.query('SELECT * FROM messages'), isEmpty);
    expect(
      await database.query('SELECT * FROM direct_conversations'),
      hasLength(2),
    );
  });

  test(
    'one run appends at most one message, even when delivered twice',
    () async {
      final created = await schedule(deliverToChat: true);
      final service = broker(answer: 'scheduled answer');
      final admission = await service.admitScheduled(
        created,
        created.runFor(created.dueAt),
      );
      final runId = admission.runId!;

      // The deterministic client message id makes a repeated delivery a no-op
      // that returns the already-stored message.
      final delivery = SqliteAgentScheduledDelivery(
        database: database,
        messages: messages,
        clock: clock,
      );
      final repeated = await delivery.deliver(
        runId: runId,
        scheduleId: created.id,
        ownerId: 'owner',
        aiProfileId: 'agent-ai',
        aiAccountId: 'ai-account',
        answer: 'scheduled answer',
      );
      expect(repeated.delivered, isTrue);
      expect(repeated.conversationId, 'direct');
      expect(await database.query('SELECT * FROM messages'), hasLength(1));
      expect(repeated.messageId, (await runRow(runId))['final_message_id']);
      // The report carries the canonical payload shape the stream hub expects.
      expect(repeated.messagePayload?['messageId'], repeated.messageId);
      expect(repeated.messagePayload?['conversationId'], 'direct');
    },
  );

  test('a foreign owner identity never receives another AI answer', () async {
    // The grant names a different AI account than the one the schedule runs as.
    await database.execute(
      "INSERT INTO account VALUES ('ai-other', 'AI Other', 'ai', 0, 0, NULL, 0, 0)",
    );
    await database.execute(
      "INSERT INTO ai_profile VALUES ('other-ai', 'ai-other')",
    );
    await database.execute(
      "INSERT INTO direct_conversations VALUES ('conv-other', 'ai-other', 'owner', 0)",
    );
    await database.execute('DELETE FROM owner_ai_direct_grants');
    await database.execute(
      "INSERT INTO owner_ai_direct_grants VALUES "
      "('owner','other-ai','ai-other','conv-other',1,1,0)",
    );
    final created = await schedule(deliverToChat: true);

    final service = broker(answer: 'scheduled answer');
    final admission = await service.admitScheduled(
      created,
      created.runFor(created.dueAt),
    );
    // No grant exists for THIS ai profile, and the other AI's conversation is
    // unreachable from this run.
    final run = await runRow(admission.runId!);
    expect(run['scheduled_delivery_status'], agentDeliveryFailed);
    expect(run['scheduled_delivery_error'], 'private_chat_unavailable');
    expect(await database.query('SELECT * FROM messages'), isEmpty);
  });
}

final class _FakeSession implements AgentRunSession {
  _FakeSession(this.answer);

  final String answer;

  @override
  Future<AgentRunOutcome> run() async => AgentRunOutcome.completed(answer);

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
