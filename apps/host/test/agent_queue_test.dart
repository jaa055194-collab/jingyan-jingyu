import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// C4 global run queue: a single-slot FIFO whose state is durable.
void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late _PolicyStore policies;
  late List<_ControlledSession> sessions;
  late List<Future<AgentRunOutcome> Function(AgentRunHooks)> bodies;
  late List<String> fallbackNotices;
  late List<AgentBroker> brokers;
  late List<Future<bool>> owned;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-queue-');
    database = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ownerAiDirectSourceMigration,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
        ownerAiDirectMigration,
        aiIdentityMigration,
        ...agentMigrations,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 12, 12));
    messages = SqliteMessageStore(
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
    await database.execute(
      "INSERT INTO direct_conversations VALUES ('direct', 'ai-account', 'owner', 0)",
    );
    await database.execute(
      "INSERT INTO owner_ai_direct_grants VALUES ('owner','agent-ai','ai-account','direct',1,1,0)",
    );
    policies = _PolicyStore(
      AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
      ),
    );
    sessions = [];
    bodies = [];
    fallbackNotices = [];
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

  Future<StoredMessage> seed(
    String clientId, {
    String text = 'hello',
    String conversation = 'direct',
    String sender = 'owner',
    String aiProfile = 'agent-ai',
    String aiAccount = 'ai-account',
  }) async {
    final result = await messages.append(
      conversationId: conversation,
      senderId: sender,
      clientMsgId: clientId,
      kind: MessageKind.text,
      body: {'text': text},
    );
    expect(result.isOk, isTrue, reason: 'seed $clientId');
    final message = result.value.message;
    await database.execute(
      'INSERT INTO owner_ai_direct_sources VALUES (?,?,?,?,?,1)',
      [message.messageId, sender, aiProfile, aiAccount, conversation],
    );
    return message;
  }

  AgentBroker makeBroker({Duration approvalTtl = const Duration(seconds: 5)}) {
    final broker = AgentBroker(
      database: database,
      cipher: cipher,
      clock: clock,
      policyStore: policies,
      messages: messages,
      sessionFactory: (launch) async {
        final session = _ControlledSession(launch);
        session.hooks = launch.hooks;
        session.body = bodies.isEmpty ? null : bodies.removeAt(0);
        sessions.add(session);
        return session;
      },
      approvalTtl: approvalTtl,
      fallback: (message, notice) async => fallbackNotices.add(notice),
    );
    brokers.add(broker);
    return broker;
  }

  Future<bool> start(AgentBroker broker, StoredMessage message) {
    final future = broker.handleAccepted(message);
    owned.add(future);
    return future;
  }

  Future<void> waitFor(
    Future<bool> Function() condition, {
    required String reason,
  }) async {
    for (var attempt = 0; attempt < 600; attempt++) {
      if (await condition()) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    throw StateError('Timed out waiting for $reason');
  }

  Future<String> runIdOf(StoredMessage message) async {
    final rows = await database.query(
      'SELECT id FROM agent_runs WHERE source_message_id=?',
      [message.messageId],
    );
    return rows.single['id'] as String;
  }

  Future<AgentRunView> view(
    AgentBroker broker,
    String id, {
    String ownerId = 'owner',
  }) async => (await broker.runState(id: id, ownerId: ownerId)).value;

  Future<void> waitStatus(
    AgentBroker broker,
    String id,
    AgentRunStatus status, {
    String ownerId = 'owner',
  }) => waitFor(() async {
    final result = await broker.runState(id: id, ownerId: ownerId);
    return result.isOk && result.value.status == status;
  }, reason: '$id to become ${status.wire}');

  test(
    'capacity constants keep the single synchronous slot and FIFO bound',
    () {
      expect(agentRunCapacity, 1);
      expect(agentMaxQueuedRuns, 50);
    },
  );

  test(
    'a second run while one is active is queued with position 1 and no stack',
    () async {
      final first = await seed('source-1', text: 'first-body-marker');
      final second = await seed('source-2', text: 'second-body-marker');
      final broker = makeBroker();
      start(broker, first);
      await waitFor(
        () async => sessions.length == 1 && sessions.first.started.isCompleted,
        reason: 'the first run to start',
      );

      expect(await broker.handleAccepted(second), isTrue);
      final secondId = await runIdOf(second);
      final queued = await view(broker, secondId);
      expect(queued.status, AgentRunStatus.queued);
      expect(queued.queuePosition, 1);
      // The queued run has not created a supervisor/model stack.
      expect(sessions, hasLength(1));

      final events = (await broker.events(
        id: secondId,
        ownerId: 'owner',
      )).value;
      expect(events.map((event) => event.type), ['run_queued']);
      expect(events.single.payload, {'position': 1});
      expect(events.single.payload.toString(), isNot(contains('body-marker')));

      final queuedAudit = await database.query(
        "SELECT * FROM audit_log WHERE action='agent.run.queued'",
      );
      expect(queuedAudit, hasLength(1));
      expect(jsonDecode(queuedAudit.single['meta'] as String), {'position': 1});
      expect(queuedAudit.single['meta'], isNot(contains('second-body-marker')));

      sessions.first.release.complete();
      await owned.first;
      await waitFor(
        () async => sessions.length == 2,
        reason: 'the queued run to start after the slot frees',
      );
      expect(sessions[1].launch.sourceMessageId, second.messageId);
      expect(sessions[1].launch.ai.value, 'agent-ai');
      sessions[1].release.complete();
      await waitStatus(broker, secondId, AgentRunStatus.completed);
      expect((await view(broker, secondId)).queuePosition, isNull);
    },
  );

  test('three runs start strictly in arrival order', () async {
    final first = await seed('order-1');
    final second = await seed('order-2');
    final third = await seed('order-3');
    final broker = makeBroker();
    start(broker, first);
    await waitFor(
      () async => sessions.length == 1 && sessions.first.started.isCompleted,
      reason: 'the first run to start',
    );
    await broker.handleAccepted(second);
    await broker.handleAccepted(third);

    sessions.first.release.complete();
    await owned.first;
    await waitFor(
      () async => sessions.length == 2 && sessions[1].started.isCompleted,
      reason: 'the second run to start',
    );
    expect(sessions[1].launch.sourceMessageId, second.messageId);
    sessions[1].release.complete();
    await waitFor(
      () async => sessions.length == 3 && sessions[2].started.isCompleted,
      reason: 'the third run to start',
    );
    expect(sessions[2].launch.sourceMessageId, third.messageId);
    sessions[2].release.complete();
    await waitStatus(broker, await runIdOf(third), AgentRunStatus.completed);
  });

  test('the slot stays held while the running run awaits approval', () async {
    final first = await seed('approval-1');
    final second = await seed('approval-2');
    bodies.add((hooks) async {
      final decision = await hooks.requestApproval(
        const AgentApprovalPrompt(
          callId: 'call-1',
          toolName: 'bash',
          tier: 'exec',
          argumentsSummary: 'echo ok',
        ),
      );
      return AgentRunOutcome.completed('approval-${decision.name}');
    });
    final broker = makeBroker();
    start(broker, first);
    await waitFor(
      () async => sessions.length == 1 && sessions.first.started.isCompleted,
      reason: 'the first run to start',
    );
    await waitFor(
      () async => (await database.query(
        "SELECT * FROM agent_approvals WHERE status='pending'",
      )).isNotEmpty,
      reason: 'the approval to be persisted',
    );
    final firstId = await runIdOf(first);
    expect(
      (await view(broker, firstId)).status,
      AgentRunStatus.awaitingApproval,
    );

    expect(await broker.handleAccepted(second), isTrue);
    expect(
      (await view(broker, await runIdOf(second))).status,
      AgentRunStatus.queued,
    );
    expect(sessions, hasLength(1));

    final approval = (await database.query(
      "SELECT * FROM agent_approvals WHERE status='pending'",
    )).single;
    final response = await broker.answerApproval(
      id: firstId,
      approvalId: approval['id'] as String,
      ownerId: 'owner',
      decision: AgentApprovalResponse.once,
    );
    expect(response.isOk, isTrue);
    await owned.first;
    await waitFor(
      () async => sessions.length == 2,
      reason: 'the queued run to start after approval resolves',
    );
    sessions[1].release.complete();
    await waitStatus(broker, await runIdOf(second), AgentRunStatus.completed);
  });

  test(
    'cancelling a queued run removes it and the next queued run starts',
    () async {
      final first = await seed('cancel-1');
      final second = await seed('cancel-2');
      final third = await seed('cancel-3');
      final broker = makeBroker();
      start(broker, first);
      await waitFor(
        () async => sessions.length == 1 && sessions.first.started.isCompleted,
        reason: 'the first run to start',
      );
      await broker.handleAccepted(second);
      await broker.handleAccepted(third);
      final secondId = await runIdOf(second);
      expect((await view(broker, secondId)).status, AgentRunStatus.queued);

      final cancelled = await broker.cancel(id: secondId, ownerId: 'owner');
      expect(cancelled.isOk, isTrue);
      expect(cancelled.value.status, AgentRunStatus.cancelled);
      expect(await broker.handleAccepted(second), isTrue); // idempotent dedupe
      expect((await view(broker, secondId)).status, AgentRunStatus.cancelled);
      expect(sessions, hasLength(1));

      sessions.first.release.complete();
      await owned.first;
      await waitFor(
        () async => sessions.length == 2,
        reason: 'the next queued run to start',
      );
      expect(sessions[1].launch.sourceMessageId, third.messageId);
      sessions[1].release.complete();
      await waitStatus(broker, await runIdOf(third), AgentRunStatus.completed);
      expect((await view(broker, secondId)).status, AgentRunStatus.cancelled);
    },
  );

  test(
    'restart fails a started run closed and resumes queued runs in order',
    () async {
      final started = await seed('restart-started');
      final queuedFirst = await seed('restart-queued-1');
      final queuedSecond = await seed('restart-queued-2');
      final startedId = await _seedRunRow(
        database: database,
        clock: clock,
        source: started,
        status: 'running',
        queueSeq: 1,
      );
      await _seedRunRow(
        database: database,
        clock: clock,
        source: queuedFirst,
        status: 'queued',
        queueSeq: 2,
      );
      await _seedRunRow(
        database: database,
        clock: clock,
        source: queuedSecond,
        status: 'queued',
        queueSeq: 3,
      );
      await database.execute(
        '''
INSERT INTO agent_approvals(
 id,run_id,tool_call_id,tool_name,tier,arguments_summary,status,created_at,expires_at
) VALUES('approval-restart',?,'call-1','bash','exec','encrypted', 'pending',?,?)''',
        [
          startedId,
          clock.now().toUtc().toIso8601String(),
          clock.now().toUtc().add(const Duration(minutes: 2)).toIso8601String(),
        ],
      );

      final broker = makeBroker();
      await broker.recover();

      // The already-started run is failed closed and never re-executed.
      final failed = await view(broker, startedId);
      expect(failed.status, AgentRunStatus.failed);
      expect(failed.errorCode, agentHostRestartErrorCode);
      final failedEvents = (await broker.events(
        id: startedId,
        ownerId: 'owner',
      )).value;
      expect(failedEvents.last.type, 'run_failed');
      expect(failedEvents.last.payload['errorCode'], agentHostRestartErrorCode);
      final failureAudit = await database.query(
        "SELECT * FROM audit_log WHERE action='agent.run.failed' AND target_id=?",
        [startedId],
      );
      expect(failureAudit, hasLength(1));
      expect(
        jsonDecode(failureAudit.single['meta'] as String)['errorCode'],
        agentHostRestartErrorCode,
      );
      final approvalRow = (await database.query(
        "SELECT * FROM agent_approvals WHERE id='approval-restart'",
      )).single;
      expect(approvalRow['status'], 'denied');

      // Only runs that had not started are resumed, in durable arrival order.
      await waitFor(
        () async => sessions.length == 1,
        reason: 'the first queued run to resume',
      );
      expect(sessions.first.launch.sourceMessageId, queuedFirst.messageId);
      sessions.first.release.complete();
      await waitFor(
        () async => sessions.length == 2,
        reason: 'the second queued run to resume after the first',
      );
      expect(sessions[1].launch.sourceMessageId, queuedSecond.messageId);
      sessions[1].release.complete();
      await waitStatus(
        broker,
        await runIdOf(queuedSecond),
        AgentRunStatus.completed,
      );
      expect(
        sessions,
        hasLength(2),
        reason: 'the started run never re-executes',
      );
    },
  );

  test('the slot is released on every terminal path', () async {
    for (final kind in const [
      'completed',
      'failed',
      'cancelled',
      'approval-timeout',
    ]) {
      final offset = sessions.length;
      final first = await seed('release-$kind-1');
      final second = await seed('release-$kind-2');
      final broker = makeBroker(
        approvalTtl: kind == 'approval-timeout'
            ? const Duration(milliseconds: 30)
            : const Duration(seconds: 5),
      );
      final failureGate = Completer<void>();
      bodies.clear();
      switch (kind) {
        case 'failed':
          bodies.add((hooks) async {
            await failureGate.future;
            throw StateError('sensitive detail');
          });
          break;
        case 'approval-timeout':
          bodies.add((hooks) async {
            final decision = await hooks.requestApproval(
              const AgentApprovalPrompt(
                callId: 'call-timeout',
                toolName: 'bash',
                tier: 'exec',
                argumentsSummary: 'echo no',
              ),
            );
            expect(decision, AgentApprovalDecision.deny);
            return AgentRunOutcome.completed('denied');
          });
          break;
      }
      final firstFuture = broker.handleAccepted(first);
      owned.add(firstFuture);
      await waitFor(
        () async =>
            sessions.length > offset && sessions[offset].started.isCompleted,
        reason: '$kind run to start',
      );
      expect(await broker.handleAccepted(second), isTrue);
      expect(
        (await view(broker, await runIdOf(second))).status,
        AgentRunStatus.queued,
        reason: '$kind keeps the slot',
      );

      switch (kind) {
        case 'completed':
          sessions[offset].release.complete();
          break;
        case 'failed':
          failureGate.complete();
          break;
        case 'cancelled':
          await broker.cancel(id: await runIdOf(first), ownerId: 'owner');
          break;
        case 'approval-timeout':
          break;
      }
      await firstFuture;
      await waitFor(
        () async => sessions.length > offset + 1,
        reason: 'the queued run to start after $kind',
      );
      expect(sessions[offset + 1].launch.sourceMessageId, second.messageId);
      sessions[offset + 1].release.complete();
      await waitStatus(broker, await runIdOf(second), AgentRunStatus.completed);
    }
  });

  test('the queue length guard rejects with a fixed neutral error', () async {
    final active = await seed('full-active');
    final broker = makeBroker();
    start(broker, active);
    await waitFor(
      () async => sessions.length == 1 && sessions.first.started.isCompleted,
      reason: 'the active run to start',
    );
    for (var index = 0; index < agentMaxQueuedRuns; index++) {
      expect(await broker.handleAccepted(await seed('full-$index')), isTrue);
    }
    expect(
      (await database.query(
        "SELECT id FROM agent_runs WHERE status='queued'",
      )).length,
      agentMaxQueuedRuns,
    );
    final overflow = await seed('full-overflow', text: 'overflow-body-marker');
    expect(await broker.handleAccepted(overflow), isTrue);
    final overflowId = await runIdOf(overflow);
    final rejected = await view(broker, overflowId);
    expect(rejected.status, AgentRunStatus.failed);
    expect(rejected.errorCode, agentQueueFullErrorCode);
    expect(sessions, hasLength(1), reason: 'a rejected run never starts');
    final events = (await broker.events(
      id: overflowId,
      ownerId: 'owner',
    )).value;
    expect(events.single.type, 'run_failed');
    expect(events.single.payload['errorCode'], agentQueueFullErrorCode);
    expect(
      events.single.payload.toString(),
      isNot(contains('overflow-body-marker')),
    );
    final rejectedAudit = await database.query(
      "SELECT * FROM audit_log WHERE action='agent.run.failed' AND target_id=?",
      [overflowId],
    );
    expect(rejectedAudit, hasLength(1));
    expect(
      jsonDecode(rejectedAudit.single['meta'] as String)['errorCode'],
      agentQueueFullErrorCode,
    );
    expect(
      rejectedAudit.single['meta'],
      isNot(contains('overflow-body-marker')),
    );
    expect(fallbackNotices, hasLength(1));
    expect(fallbackNotices.single, contains('排队'));
    expect(fallbackNotices.single, isNot(contains('overflow-body-marker')));
  });

  test('a queued run keeps the submitting AI model binding', () async {
    // A second owner/AI pair proves the queue is global while each run keeps
    // its own launch identity (and therefore its own model binding).
    await database.execute(
      "INSERT INTO account VALUES ('owner-b', 'Owner B', 'human', 0, 0, 'hash', 0, 0)",
    );
    await database.execute(
      "INSERT INTO account VALUES ('ai-account-b', 'AI B', 'ai', 0, 0, NULL, 0, 0)",
    );
    await database.execute(
      "INSERT INTO ai_operator VALUES ('ai-account-b', 'owner-b')",
    );
    await database.execute(
      "INSERT INTO ai_profile VALUES ('ai-profile-b', 'ai-account-b')",
    );
    await database.execute(
      "INSERT INTO direct_conversations VALUES ('conv-b', 'ai-account-b', 'owner-b', 0)",
    );
    await database.execute(
      "INSERT INTO owner_ai_direct_grants VALUES ('owner-b','ai-profile-b','ai-account-b','conv-b',1,1,0)",
    );
    final first = await seed('binding-1', text: 'owner-a-marker');
    final second = await seed(
      'binding-2',
      text: 'owner-b-marker',
      conversation: 'conv-b',
      sender: 'owner-b',
      aiProfile: 'ai-profile-b',
      aiAccount: 'ai-account-b',
    );
    final broker = makeBroker();
    start(broker, first);
    await waitFor(
      () async => sessions.length == 1 && sessions.first.started.isCompleted,
      reason: 'the first owner run to start',
    );
    expect(await broker.handleAccepted(second), isTrue);
    expect(sessions, hasLength(1));
    sessions.first.release.complete();
    await owned.first;
    await waitFor(
      () async => sessions.length == 2,
      reason: 'the second owner queued run to start',
    );
    final launch = sessions[1].launch;
    expect(launch.ownerId, 'owner-b');
    expect(launch.ai.value, 'ai-profile-b');
    expect(launch.aiAccountId, 'ai-account-b');
    expect(launch.conversationId, 'conv-b');
    expect(launch.sourceMessageId, second.messageId);
    sessions[1].release.complete();
    await waitStatus(
      broker,
      await runIdOf(second),
      AgentRunStatus.completed,
      ownerId: 'owner-b',
    );
  });

  test(
    'a queued head whose source is recalled does not stall the queue',
    () async {
      final first = await seed('stall-recall-1');
      final second = await seed('stall-recall-2');
      final third = await seed('stall-recall-3');
      final broker = makeBroker();
      start(broker, first);
      await waitFor(
        () async => sessions.length == 1 && sessions.first.started.isCompleted,
        reason: 'the first run to start',
      );
      await broker.handleAccepted(second);
      await broker.handleAccepted(third);
      final secondId = await runIdOf(second);
      final thirdId = await runIdOf(third);
      expect((await view(broker, secondId)).status, AgentRunStatus.queued);
      expect((await view(broker, thirdId)).status, AgentRunStatus.queued);

      // The owner recalls the head's source while it is still queued.
      final recalled = await messages.recall(
        conversationId: 'direct',
        messageId: second.messageId,
        senderId: 'owner',
      );
      expect(recalled.isOk, isTrue);

      sessions.first.release.complete();
      await owned.first;
      await waitStatus(broker, secondId, AgentRunStatus.failed);
      expect((await view(broker, secondId)).errorCode, 'source_unavailable');
      // The run behind the failed head must still get the slot.
      await waitFor(
        () async => sessions.length == 2 && sessions[1].started.isCompleted,
        reason: 'the run behind a failed head to start',
      );
      expect(sessions[1].launch.sourceMessageId, third.messageId);
      sessions[1].release.complete();
      await waitStatus(broker, thirdId, AgentRunStatus.completed);
      expect(
        await database.query("SELECT id FROM agent_runs WHERE status='queued'"),
        isEmpty,
        reason: 'no queued run is left stranded behind the failed head',
      );
    },
  );

  test(
    'a queued head whose policy was revoked does not stall the queue',
    () async {
      await database.execute(
        "INSERT INTO account VALUES ('owner-b', 'Owner B', 'human', 0, 0, 'hash', 0, 0)",
      );
      await database.execute(
        "INSERT INTO account VALUES ('ai-account-b', 'AI B', 'ai', 0, 0, NULL, 0, 0)",
      );
      await database.execute(
        "INSERT INTO ai_operator VALUES ('ai-account-b', 'owner-b')",
      );
      await database.execute(
        "INSERT INTO ai_profile VALUES ('ai-profile-b', 'ai-account-b')",
      );
      await database.execute(
        "INSERT INTO direct_conversations VALUES ('conv-b', 'ai-account-b', 'owner-b', 0)",
      );
      await database.execute(
        "INSERT INTO owner_ai_direct_grants VALUES ('owner-b','ai-profile-b','ai-account-b','conv-b',1,1,0)",
      );
      final first = await seed('stall-policy-1');
      final second = await seed(
        'stall-policy-2',
        conversation: 'conv-b',
        sender: 'owner-b',
        aiProfile: 'ai-profile-b',
        aiAccount: 'ai-account-b',
      );
      final third = await seed('stall-policy-3');
      final broker = makeBroker();
      start(broker, first);
      await waitFor(
        () async => sessions.length == 1 && sessions.first.started.isCompleted,
        reason: 'the first run to start',
      );
      await broker.handleAccepted(second);
      await broker.handleAccepted(third);
      final secondId = await runIdOf(second);
      final thirdId = await runIdOf(third);
      expect((await view(broker, secondId, ownerId: 'owner-b')).status,
          AgentRunStatus.queued);

      // Only the head's owner turns the capability off while it waits.
      policies.disabledOwners.add('owner-b');

      sessions.first.release.complete();
      await owned.first;
      await waitStatus(
        broker,
        secondId,
        AgentRunStatus.failed,
        ownerId: 'owner-b',
      );
      expect(
        (await view(broker, secondId, ownerId: 'owner-b')).errorCode,
        'policy_revoked',
      );
      await waitFor(
        () async => sessions.length == 2 && sessions[1].started.isCompleted,
        reason: 'the run behind a revoked head to start',
      );
      expect(sessions[1].launch.sourceMessageId, third.messageId);
      sessions[1].release.complete();
      await waitStatus(broker, thirdId, AgentRunStatus.completed);
      expect(
        await database.query("SELECT id FROM agent_runs WHERE status='queued'"),
        isEmpty,
        reason: 'no queued run is left stranded behind the revoked head',
      );
    },
  );
}

/// Inserts a durable run row that simulates a previous host process.
Future<String> _seedRunRow({
  required SqliteDatabase database,
  required FakeClock clock,
  required StoredMessage source,
  required String status,
  required int queueSeq,
}) async {
  final id = 'ar_restart_$queueSeq';
  final now = clock.now().toUtc().toIso8601String();
  await database.execute(
    '''
INSERT INTO agent_runs(
 id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
 policy_revision,tools_executed,created_at,updated_at,queue_seq
) VALUES(?,?,?,?,?,?,?,1,0,?,?,?)''',
    [
      id,
      'owner',
      'agent-ai',
      'ai-account',
      'direct',
      source.messageId,
      status,
      now,
      now,
      queueSeq,
    ],
  );
  return id;
}

final class _ControlledSession implements AgentRunSession {
  _ControlledSession(this.launch);

  final AgentRunLaunch launch;
  Future<AgentRunOutcome> Function(AgentRunHooks hooks)? body;
  final Completer<void> release = Completer<void>();
  final Completer<void> started = Completer<void>();
  late AgentRunHooks hooks;
  int cancelCalls = 0;

  @override
  Future<AgentRunOutcome> run() async {
    if (!started.isCompleted) started.complete();
    final custom = body;
    if (custom != null) return custom(hooks);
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

  /// Owners whose capability was switched off while their run waited.
  final Set<String> disabledOwners = <String>{};

  @override
  Future<Result<AgentPolicy>> read({
    required String ownerId,
    required AiId ai,
  }) async => Ok(
    disabledOwners.contains(ownerId)
        ? policy.copyWith(enabled: false)
        : policy,
  );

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
