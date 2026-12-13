import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_event_bus.dart';
import 'package:jingyu_host/src/agent/agent_owner_files.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_usage_report.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// P4-r1 crash/restart recovery for complete-agent runs.
///
/// Every scenario builds durable state the way the host does (real accepted
/// messages, real run rows, real encrypted events, real approval rows), then
/// kills the broker and reopens the same SQLite file. A "restart" is therefore
/// a second broker reading the rows a dead process left behind — never a
/// mocked recovery path. The dead broker's session is deliberately blocked
/// forever, so a bug that revived it would show up as an extra session launch
/// or a replayed tool side effect.
void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-recovery-');
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test(
    'startup recovery fails a running run closed and never re-executes it',
    () async {
      final host = _Host(directory);
      addTearDown(host.dispose);
      await host.boot();
      await _seedOwner(host);
      final source = await _seedMessage(
        host,
        'crash-running',
        text: 'running-body-marker',
      );

      final brokerA = host.broker(
        body: (launch, hooks) async {
          // Exactly one write really happened before the host died.
          host.toolSideEffects++;
          await hooks.emit('tool_running', const {
            'callId': 'call-1',
            'toolName': 'write_owner_file',
          });
          await Completer<void>().future; // the process never comes back
          return AgentRunOutcome.completed('unreachable');
        },
      );
      host.accept(brokerA, source);
      await host.waitFor(
        () async => (await host.database.query(
          "SELECT 1 FROM agent_run_events WHERE type='tool_running'",
        )).isNotEmpty,
        reason: 'the tool event to persist before the crash',
      );
      final runId = await _runIdOf(host, source);
      expect(
        (await _runRow(host, runId))['tools_executed'],
        1,
        reason: 'one tool really ran before the crash',
      );
      expect(host.launches, hasLength(1));
      expect(host.fallbackNotices, isEmpty);

      host.clock.advance(const Duration(minutes: 5));
      final restartedAt = host.clock.now().toUtc();
      await host.crash(brokerA);

      await host.boot();
      final brokerB = host.broker(
        body: (launch, hooks) async {
          host.toolSideEffects++;
          return AgentRunOutcome.completed('restarted');
        },
      );
      final notified = <String>[];
      final subscription = brokerB.notifications.listen(notified.add);
      await brokerB.recover();
      await subscription.cancel();

      final state = (await brokerB.runState(id: runId, ownerId: 'owner')).value;
      expect(state.status, AgentRunStatus.failed);
      expect(state.errorCode, agentHostRestartErrorCode);
      expect(
        state.toolsExecuted,
        1,
        reason: 'the pre-crash count is preserved, never replayed',
      );
      expect(state.finalMessageId, isNull);
      expect(state.completedAt, isNotNull);
      expect(state.completedAt!.isAtSameMomentAs(restartedAt), isTrue);
      expect(notified, [runId]);

      // Nothing was re-executed: no second session, no second tool, no answer
      // and no plain fallback reply (recovery is fail-closed, not a retry).
      expect(host.launches, hasLength(1));
      expect(host.toolSideEffects, 1);
      expect(host.fallbackNotices, isEmpty);
      expect(
        await host.database.query(
          "SELECT 1 FROM messages WHERE sender_id='ai-account'",
        ),
        isEmpty,
      );

      final events = await _events(host, brokerB, runId);
      expect(events.map((event) => event.seq), [1, 2, 3]);
      expect(events.map((event) => event.type), [
        'run_started',
        'tool_running',
        'run_failed',
      ]);
      expect(events.last.payload, {
        'errorCode': agentHostRestartErrorCode,
        'toolsExecuted': 1,
        'fallback': false,
      });
      final audit = await host.database.query(
        "SELECT meta FROM audit_log WHERE action='agent.run.failed' "
        'AND target_id=?',
        [runId],
      );
      expect(audit, hasLength(1));
      expect(
        (jsonDecode(audit.single['meta'] as String) as Map)['errorCode'],
        agentHostRestartErrorCode,
      );

      // Redelivering the crashed source message must not start a second run:
      // the durable row is the dedupe token, so no tool is replayed either.
      expect(await brokerB.handleAccepted(source), isTrue);
      expect(
        await host.database.query('SELECT id FROM agent_runs'),
        hasLength(1),
      );
      expect(host.launches, hasLength(1));
      expect(await _events(host, brokerB, runId), hasLength(3));
    },
  );

  test(
    'an unanswered approval is denied at restart and can never approve the tool',
    () async {
      final host = _Host(directory);
      addTearDown(host.dispose);
      await host.boot();
      await _seedOwner(host);
      final source = await _seedMessage(host, 'crash-approval');

      final brokerA = host.broker(
        // The crash happens long before this TTL matters; it is deliberately
        // long so the pending-approval timer never fires inside the test.
        approvalTtl: const Duration(hours: 1),
        body: (launch, hooks) async {
          final decision = await hooks.requestApproval(
            const AgentApprovalPrompt(
              callId: 'call-write',
              toolName: 'bash',
              tier: 'exec',
              argumentsSummary: 'echo never-approved',
            ),
          );
          if (decision != AgentApprovalDecision.deny) {
            host.toolSideEffects++;
            await hooks.emit('tool_running', const {
              'callId': 'call-write',
              'toolName': 'bash',
            });
            return AgentRunOutcome.completed('tool executed');
          }
          return AgentRunOutcome.completed('denied');
        },
      );
      host.accept(brokerA, source);
      await host.waitFor(() async {
        final rows = await host.database.query(
          'SELECT status FROM agent_runs WHERE source_message_id=?',
          [source.messageId],
        );
        return rows.isNotEmpty && rows.single['status'] == 'awaiting_approval';
      }, reason: 'the run to wait for approval');
      final runId = await _runIdOf(host, source);
      final approvalId =
          (await host.database.query(
                "SELECT id FROM agent_approvals WHERE run_id=? AND status='pending'",
                [runId],
              )).single['id']
              as String;
      expect(host.toolSideEffects, 0);
      expect((await _events(host, brokerA, runId)).map((event) => event.type), [
        'run_started',
        'approval_requested',
      ]);

      host.clock.advance(const Duration(minutes: 5));
      await host.crash(brokerA);

      await host.boot();
      final brokerB = host.broker(
        body: (launch, hooks) async {
          host.toolSideEffects++;
          return AgentRunOutcome.completed('must not run');
        },
      );
      await brokerB.recover();

      final state = (await brokerB.runState(id: runId, ownerId: 'owner')).value;
      expect(state.status, AgentRunStatus.failed);
      expect(state.errorCode, agentHostRestartErrorCode);
      expect(state.toolsExecuted, 0);
      final approval = (await host.database.query(
        'SELECT * FROM agent_approvals WHERE id=?',
        [approvalId],
      )).single;
      expect(approval['status'], 'denied');
      expect(approval['decision'], 'deny');
      expect(approval['resolved_at'], isNotNull);

      // The never-answered approval did not turn into an approval.
      expect(host.toolSideEffects, 0);
      expect(host.launches, hasLength(1));
      expect(
        await host.database.query(
          "SELECT 1 FROM messages WHERE sender_id='ai-account'",
        ),
        isEmpty,
      );
      final events = await _events(host, brokerB, runId);
      expect(events.map((event) => event.type), [
        'run_started',
        'approval_requested',
        'run_failed',
      ]);
      expect(
        events.where((event) => event.type.startsWith('tool_')),
        isEmpty,
        reason: 'the tool call behind the approval never executed',
      );

      // A late answer — even once/always — cannot approve a dead run.
      for (final decision in const [
        AgentApprovalResponse.once,
        AgentApprovalResponse.always,
      ]) {
        final answer = await brokerB.answerApproval(
          id: runId,
          approvalId: approvalId,
          ownerId: 'owner',
          decision: decision,
        );
        expect(answer.isErr, isTrue);
        expect(answer.failureOrNull?.code, FailureCode.conflict);
      }
      final afterAnswers = (await host.database.query(
        'SELECT * FROM agent_approvals WHERE id=?',
        [approvalId],
      )).single;
      expect(afterAnswers['status'], 'denied');
      expect(afterAnswers['decision'], 'deny');
      expect(
        host.policies.writes,
        0,
        reason: '"always" must not widen the policy of a dead run',
      );
      expect(host.toolSideEffects, 0);
      expect(
        (await brokerB.runState(id: runId, ownerId: 'owner')).value.status,
        AgentRunStatus.failed,
      );
    },
  );

  test(
    'an expired pending approval denies the tool even when answered once',
    () async {
      final host = _Host(directory);
      addTearDown(host.dispose);
      await host.boot();
      await _seedOwner(host);
      final source = await _seedMessage(host, 'expired-approval');
      final broker = host.broker(
        // The owner answers after this TTL in wall-clock terms only: the test
        // advances the durable clock past expires_at, which is the expired
        // approval a slow client would present after a restart.
        approvalTtl: const Duration(hours: 1),
        body: (launch, hooks) async {
          final decision = await hooks.requestApproval(
            const AgentApprovalPrompt(
              callId: 'call-1',
              toolName: 'bash',
              tier: 'exec',
              argumentsSummary: 'echo no',
            ),
          );
          if (decision != AgentApprovalDecision.deny) {
            host.toolSideEffects++;
            await hooks.emit('tool_running', const {
              'callId': 'call-1',
              'toolName': 'bash',
            });
            return AgentRunOutcome.completed('tool executed');
          }
          return AgentRunOutcome.completed('denied');
        },
      );
      final accepted = broker.handleAccepted(source);
      accepted.ignore();
      await host.waitFor(
        () async => (await host.database.query(
          "SELECT 1 FROM agent_approvals WHERE status='pending'",
        )).isNotEmpty,
        reason: 'the approval to be persisted',
      );
      final runId = await _runIdOf(host, source);
      final approvalId =
          (await host.database.query(
                'SELECT id FROM agent_approvals',
              )).single['id']
              as String;

      host.clock.advance(const Duration(hours: 2));
      final answer = await broker.answerApproval(
        id: runId,
        approvalId: approvalId,
        ownerId: 'owner',
        decision: AgentApprovalResponse.once,
      );
      expect(answer.isOk, isTrue);
      await accepted;

      final approval = (await host.database.query(
        'SELECT * FROM agent_approvals',
      )).single;
      expect(approval['status'], 'expired');
      expect(approval['decision'], 'deny');
      expect(host.toolSideEffects, 0);
      expect(host.policies.writes, 0);
      final run = (await broker.runState(id: runId, ownerId: 'owner')).value;
      expect(run.status, AgentRunStatus.completed);
      expect(run.toolsExecuted, 0);
      final events = await _events(host, broker, runId);
      expect(events.map((event) => event.type), [
        'run_started',
        'approval_requested',
        'approval_resolved',
        'run_completed',
      ]);
      expect(events[2].payload['decision'], 'deny');
      expect(events[2].payload['reason'], 'timeout');
      expect(events.where((event) => event.type.startsWith('tool_')), isEmpty);
      final page = await host.messages.since(
        conversationId: 'direct',
        afterSeq: 0,
      );
      expect(
        [
          for (final message in page.value.messages)
            if (message.senderId == 'ai-account') message.body['text'],
        ],
        ['denied'],
        reason: 'the session saw a denial, never an approval',
      );
    },
  );

  test('queued runs resume in durable arrival order after a restart', () async {
    final host = _Host(directory);
    addTearDown(host.dispose);
    await host.boot();
    await _seedOwner(host);
    final active = await _seedMessage(host, 'restart-active', text: 'active');
    final first = await _seedMessage(host, 'restart-queued-1', text: 'first');
    final second = await _seedMessage(host, 'restart-queued-2', text: 'second');
    final third = await _seedMessage(host, 'restart-queued-3', text: 'third');

    final brokerA = host.broker(
      body: (launch, hooks) async {
        await Completer<void>().future;
        return AgentRunOutcome.completed('never');
      },
    );
    host.accept(brokerA, active);
    await host.waitFor(() async {
      final rows = await host.database.query(
        'SELECT status FROM agent_runs WHERE source_message_id=?',
        [active.messageId],
      );
      return rows.isNotEmpty && rows.single['status'] == 'running';
    }, reason: 'the first run to occupy the slot');
    for (final message in [first, second, third]) {
      expect(await brokerA.handleAccepted(message), isTrue);
    }
    final queuedRows = await host.database.query(
      "SELECT source_message_id,queue_seq FROM agent_runs "
      "WHERE status='queued' ORDER BY queue_seq",
    );
    expect(queuedRows.map((row) => row['source_message_id']), [
      first.messageId,
      second.messageId,
      third.messageId,
    ]);
    final runIds = <String, String>{
      for (final message in [active, first, second, third])
        message.messageId: await _runIdOf(host, message),
    };

    await host.crash(brokerA);
    expect(host.launches, hasLength(1));

    await host.boot();
    final brokerB = host.broker(
      body: (launch, hooks) async {
        await hooks.emit('text_delta', const {'delta': 'resumed'});
        return AgentRunOutcome.completed('answer-${launch.id}');
      },
    );
    await brokerB.recover();

    // The run that had already started is failed closed, never revived.
    expect(
      (await brokerB.runState(
        id: runIds[active.messageId]!,
        ownerId: 'owner',
      )).value.status,
      AgentRunStatus.failed,
    );
    await host.waitFor(
      () async =>
          (await host.database.query(
            "SELECT COUNT(*) AS n FROM agent_runs WHERE status='completed'",
          )).single['n'] ==
          3,
      reason: 'all three queued runs to complete after the restart',
    );

    expect(host.launches.map((launch) => launch.sourceMessageId), [
      active.messageId,
      first.messageId,
      second.messageId,
      third.messageId,
    ]);
    expect(
      host.launches.skip(1).map((launch) => launch.ownerId),
      everyElement('owner'),
    );
    expect(
      host.launches.skip(1).map((launch) => launch.ai.value),
      everyElement('agent-ai'),
      reason: 'a resumed run keeps its durable AI binding',
    );
    expect(
      await host.database.query(
        "SELECT id FROM agent_runs WHERE status='queued'",
      ),
      isEmpty,
    );

    // A resumed run appends its start after its durable queue event: the
    // per-run sequence is still 1..4 with no gap or duplicate.
    for (final message in [first, second, third]) {
      final events = await _events(host, brokerB, runIds[message.messageId]!);
      expect(events.map((event) => event.seq), [1, 2, 3, 4]);
      expect(events.map((event) => event.type), [
        'run_queued',
        'run_started',
        'text_delta',
        'run_completed',
      ]);
    }
    final page = await host.messages.since(
      conversationId: 'direct',
      afterSeq: 0,
    );
    expect(
      [
        for (final message in page.value.messages)
          if (message.senderId == 'ai-account') message.body['text'],
      ],
      [
        for (final message in [first, second, third])
          'answer-${runIds[message.messageId]}',
      ],
      reason: 'answers are appended in the resumed arrival order',
    );
  });

  test(
    'a failed queue head after a restart does not strand its followers',
    () async {
      final host = _Host(directory);
      addTearDown(host.dispose);
      await host.boot();
      await _seedOwner(host);
      await _seedOwner(
        host,
        owner: 'owner-b',
        aiAccount: 'ai-account-b',
        aiProfile: 'agent-ai-b',
        conversation: 'direct-b',
      );
      final active = await _seedMessage(host, 'head-active');
      final recalled = await _seedMessage(host, 'head-recalled');
      final revoked = await _seedMessage(
        host,
        'head-revoked',
        conversation: 'direct-b',
        sender: 'owner-b',
        aiProfile: 'agent-ai-b',
        aiAccount: 'ai-account-b',
      );
      final healthy = await _seedMessage(host, 'tail-healthy');

      final brokerA = host.broker(
        body: (launch, hooks) async {
          await Completer<void>().future;
          return AgentRunOutcome.completed('never');
        },
      );
      host.accept(brokerA, active);
      await host.waitFor(
        () async => (await host.database.query(
          "SELECT 1 FROM agent_runs WHERE status='running'",
        )).isNotEmpty,
        reason: 'the slot-owning run to start',
      );
      for (final message in [recalled, revoked, healthy]) {
        expect(await brokerA.handleAccepted(message), isTrue);
      }
      final runIds = <String, String>{
        for (final message in [active, recalled, revoked, healthy])
          message.messageId: await _runIdOf(host, message),
      };
      // While the three runs wait, the first head loses its source and the
      // second head's owner switches the capability off.
      final recalledResult = await host.messages.recall(
        conversationId: 'direct',
        messageId: recalled.messageId,
        senderId: 'owner',
      );
      expect(recalledResult.isOk, isTrue);
      host.policies.disabledOwners.add('owner-b');

      await host.crash(brokerA);
      await host.boot();
      final brokerB = host.broker(
        body: (launch, hooks) async =>
            AgentRunOutcome.completed('answer-${launch.id}'),
      );
      await brokerB.recover();

      final healthyId = runIds[healthy.messageId]!;
      await host.waitFor(
        () async =>
            (await brokerB.runState(
              id: healthyId,
              ownerId: 'owner',
            )).value.status ==
            AgentRunStatus.completed,
        reason: 'the healthy run behind two failed heads to complete',
      );
      final recalledRun = (await brokerB.runState(
        id: runIds[recalled.messageId]!,
        ownerId: 'owner',
      )).value;
      expect(recalledRun.status, AgentRunStatus.failed);
      expect(recalledRun.errorCode, 'source_unavailable');
      final revokedRun = (await brokerB.runState(
        id: runIds[revoked.messageId]!,
        ownerId: 'owner-b',
      )).value;
      expect(revokedRun.status, AgentRunStatus.failed);
      expect(revokedRun.errorCode, 'policy_revoked');
      // Only the run that could safely start ever got a session.
      expect(host.launches.map((launch) => launch.sourceMessageId), [
        active.messageId,
        healthy.messageId,
      ]);
      expect(
        await host.database.query(
          "SELECT id FROM agent_runs WHERE status='queued'",
        ),
        isEmpty,
        reason: 'no run is left stranded behind the failed heads',
      );
      expect(host.fallbackNotices, isEmpty);
      for (final (message, code) in [
        (recalled, 'source_unavailable'),
        (revoked, 'policy_revoked'),
      ]) {
        final events = await _events(
          host,
          brokerB,
          runIds[message.messageId]!,
          ownerId: message.messageId == revoked.messageId ? 'owner-b' : 'owner',
        );
        expect(events.map((event) => event.seq), [1, 2]);
        expect(events.map((event) => event.type), ['run_queued', 'run_failed']);
        expect(events.last.payload['errorCode'], code);
        expect(events.last.payload['toolsExecuted'], 0);
      }
    },
  );

  test(
    'a client re-attaches by cursor after a restart with no gap or duplicate',
    () async {
      final host = _Host(directory);
      addTearDown(host.dispose);
      await host.boot();
      await _seedOwner(host);
      final source = await _seedMessage(
        host,
        'crash-cursor',
        text: 'cursor-body-marker',
      );
      final brokerA = host.broker(
        body: (launch, hooks) async {
          await hooks.emit('text_delta', const {'delta': 'one'});
          await hooks.emit('tool_requested', const {
            'callId': 'call-1',
            'toolName': 'bash',
          });
          await hooks.emit('tool_running', const {
            'callId': 'call-1',
            'toolName': 'bash',
          });
          await Completer<void>().future;
          return AgentRunOutcome.completed('never');
        },
      );
      host.accept(brokerA, source);
      await host.waitFor(
        () async =>
            (await host.database.query(
              'SELECT COUNT(*) AS n FROM agent_run_events',
            )).single['n'] ==
            4,
        reason: 'the pre-crash events to persist',
      );
      final runId = await _runIdOf(host, source);
      await host.crash(brokerA);

      await host.boot();
      final brokerB = host.broker(
        body: (launch, hooks) async => AgentRunOutcome.completed('never'),
      );
      await brokerB.recover();

      final all = await _events(host, brokerB, runId);
      expect(all.map((event) => event.seq), [1, 2, 3, 4, 5]);
      expect(all.map((event) => event.type), [
        'run_started',
        'text_delta',
        'tool_requested',
        'tool_running',
        'run_failed',
      ]);
      expect(all.last.payload['errorCode'], agentHostRestartErrorCode);

      // Every cursor replays exactly its suffix: nothing before it, nothing
      // twice, and no sequence number is skipped.
      for (var cursor = 0; cursor <= 5; cursor++) {
        final page = await _events(host, brokerB, runId, after: cursor);
        expect(page.map((event) => event.seq), [
          for (var seq = cursor + 1; seq <= 5; seq++) seq,
        ], reason: 'cursor $cursor');
      }
      // Two attaches from the same cursor see the identical persisted log.
      final firstReplay = await _events(host, brokerB, runId, after: 2);
      final secondReplay = await _events(host, brokerB, runId, after: 2);
      expect(
        [for (final event in secondReplay) jsonEncode(event.toJson())],
        [for (final event in firstReplay) jsonEncode(event.toJson())],
      );

      // The SSE surface re-attaches to the same durable log by cursor.
      final bus = _eventBus(host, brokerB);
      addTearDown(bus.close);
      final replayed = await bus
          .subscribe(id: runId, ownerId: 'owner', after: 2)
          .toList();
      expect(replayed.map((event) => event.seq), [3, 4, 5]);
      expect(replayed.map((event) => event.type), [
        'tool_requested',
        'tool_running',
        'run_failed',
      ]);
      expect(
        await bus.subscribe(id: runId, ownerId: 'owner', after: 5).toList(),
        isEmpty,
        reason: 'a caught-up cursor gets no duplicate of events it already saw',
      );

      // A second restart is idempotent: no second failure event or audit row.
      await host.stop(brokerB);
      await host.boot();
      final brokerC = host.broker(
        body: (launch, hooks) async => AgentRunOutcome.completed('never'),
      );
      await brokerC.recover();
      expect(
        (await host.database.query(
          "SELECT COUNT(*) AS n FROM agent_run_events "
          "WHERE run_id=? AND type='run_failed'",
          [runId],
        )).single['n'],
        1,
      );
      expect(
        (await host.database.query(
          "SELECT COUNT(*) AS n FROM audit_log "
          "WHERE action='agent.run.failed' AND target_id=?",
          [runId],
        )).single['n'],
        1,
      );
      expect((await _events(host, brokerC, runId)).map((event) => event.seq), [
        1,
        2,
        3,
        4,
        5,
      ]);
      expect(host.launches, hasLength(1));
    },
  );

  test('owner isolation holds on every recovery path', () async {
    final host = _Host(directory);
    addTearDown(host.dispose);
    await host.boot();
    await _seedOwner(host);
    await _seedOwner(
      host,
      owner: 'owner-b',
      aiAccount: 'ai-account-b',
      aiProfile: 'agent-ai-b',
      conversation: 'direct-b',
    );
    final aRunning = await _seedMessage(host, 'isolation-a-running');
    final aQueued = await _seedMessage(host, 'isolation-a-queued');
    final bQueued = await _seedMessage(
      host,
      'isolation-b-queued',
      conversation: 'direct-b',
      sender: 'owner-b',
      aiProfile: 'agent-ai-b',
      aiAccount: 'ai-account-b',
    );

    final brokerA = host.broker(
      approvalTtl: const Duration(hours: 1),
      body: (launch, hooks) async {
        await hooks.requestApproval(
          const AgentApprovalPrompt(
            callId: 'call-1',
            toolName: 'bash',
            tier: 'exec',
            argumentsSummary: 'echo a',
          ),
        );
        await Completer<void>().future;
        return AgentRunOutcome.completed('never');
      },
    );
    host.accept(brokerA, aRunning);
    await host.waitFor(
      () async => (await host.database.query(
        "SELECT 1 FROM agent_runs WHERE status='awaiting_approval'",
      )).isNotEmpty,
      reason: 'the owner-A run to wait for approval',
    );
    expect(await brokerA.handleAccepted(aQueued), isTrue);
    expect(await brokerA.handleAccepted(bQueued), isTrue);
    final aRunId = await _runIdOf(host, aRunning);
    final aQueuedRunId = await _runIdOf(host, aQueued);
    final bRunId = await _runIdOf(host, bQueued);
    final approvalId =
        (await host.database.query(
              'SELECT id FROM agent_approvals WHERE run_id=?',
              [aRunId],
            )).single['id']
            as String;

    await host.crash(brokerA);
    await host.boot();
    final brokerB = host.broker(
      body: (launch, hooks) async =>
          AgentRunOutcome.completed('answer-${launch.id}'),
    );
    await brokerB.recover();

    // Recovery fails owner A's started run closed and resumes both queued
    // runs in arrival order, each with its own owner identity.
    expect(
      (await brokerB.runState(id: aRunId, ownerId: 'owner')).value.status,
      AgentRunStatus.failed,
    );
    await host.waitFor(
      () async =>
          (await host.database.query(
            "SELECT COUNT(*) AS n FROM agent_runs WHERE status='completed'",
          )).single['n'] ==
          2,
      reason: 'both queued runs to complete after the restart',
    );
    expect(host.launches.map((launch) => launch.sourceMessageId), [
      aRunning.messageId,
      aQueued.messageId,
      bQueued.messageId,
    ]);
    expect(host.launches.map((launch) => launch.ownerId), [
      'owner',
      'owner',
      'owner-b',
    ]);
    expect(host.launches.map((launch) => launch.ai.value), [
      'agent-ai',
      'agent-ai',
      'agent-ai-b',
    ]);

    // Owner B can never see, cancel, answer or replay owner A's run.
    final foreignState = await brokerB.runState(id: aRunId, ownerId: 'owner-b');
    expect(foreignState.isErr, isTrue);
    expect(foreignState.failureOrNull?.code, FailureCode.notFound);
    final foreignEvents = await brokerB.events(id: aRunId, ownerId: 'owner-b');
    expect(foreignEvents.isErr, isTrue);
    expect(foreignEvents.failureOrNull?.code, FailureCode.notFound);
    final foreignCancel = await brokerB.cancel(id: aRunId, ownerId: 'owner-b');
    expect(foreignCancel.isErr, isTrue);
    expect(
      (await brokerB.runState(id: aRunId, ownerId: 'owner')).value.status,
      AgentRunStatus.failed,
      reason: 'a foreign cancel must not touch the recovered run',
    );
    final foreignApproval = await brokerB.answerApproval(
      id: aRunId,
      approvalId: approvalId,
      ownerId: 'owner-b',
      decision: AgentApprovalResponse.once,
    );
    expect(foreignApproval.isErr, isTrue);
    expect(foreignApproval.failureOrNull?.code, FailureCode.notFound);
    expect(
      (await host.database.query(
        'SELECT status FROM agent_approvals WHERE id=?',
        [approvalId],
      )).single['status'],
      'denied',
      reason: 'a foreign answer never flips the recovered approval',
    );
    expect(host.policies.writes, 0);
    expect(host.toolSideEffects, 0);
    expect((await brokerB.events(id: bRunId, ownerId: 'owner')).isErr, isTrue);

    // History and the SSE surface stay per-owner as well.
    final bHistory = (await brokerB.recentRuns(ownerId: 'owner-b')).value;
    expect(bHistory.map((run) => run.id), contains(bRunId));
    expect(bHistory.map((run) => run.id), isNot(contains(aRunId)));
    expect(
      (await brokerB.recentRuns(ownerId: 'owner')).value.map((run) => run.id),
      isNot(contains(bRunId)),
    );
    final bus = _eventBus(host, brokerB);
    addTearDown(bus.close);
    await expectLater(
      bus.subscribe(id: aRunId, ownerId: 'owner-b'),
      emitsError(isA<StateError>()),
    );
    expect(
      (await bus.subscribe(id: aRunId, ownerId: 'owner').toList()).map(
        (event) => event.type,
      ),
      ['run_started', 'approval_requested', 'run_failed'],
    );

    // Each answer landed only in its own owner's conversation, and the failed
    // run never wrote one at all.
    final direct = (await host.messages.since(
      conversationId: 'direct',
      afterSeq: 0,
    )).value.messages;
    final directB = (await host.messages.since(
      conversationId: 'direct-b',
      afterSeq: 0,
    )).value.messages;
    expect(
      [
        for (final message in direct)
          if (message.senderId == 'ai-account') message.body['text'],
      ],
      ['answer-$aQueuedRunId'],
    );
    expect(
      [
        for (final message in directB)
          if (message.senderId == 'ai-account-b') message.body['text'],
      ],
      ['answer-$bRunId'],
    );
  });
}

/// One host process: a durable SQLite file that survives the simulated crash,
/// a cipher key that stays the same (as it would on the same host), and the
/// brokers/connections that are torn down and rebuilt across a restart.
final class _Host {
  _Host(this.directory)
    : cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index)),
      clock = FakeClock(DateTime.utc(2026, 12, 13, 9));

  final Directory directory;
  final AesGcmColumnCipher cipher;
  final FakeClock clock;
  final _PolicyStore policies = _PolicyStore();

  String get _path => '${directory.path}/host.sqlite';

  late SqliteDatabase database;
  late SqliteMessageStore messages;

  final List<AgentBroker> _brokers = [];
  final List<Future<bool>> _accepted = <Future<bool>>[];
  final List<AgentRunLaunch> launches = <AgentRunLaunch>[];
  final List<String> fallbackNotices = <String>[];

  /// Counts the tool/write side effects a session body really performed. A
  /// restart must never increase this number.
  int toolSideEffects = 0;

  Future<void> boot() async {
    database = await SqliteDatabase.open(
      _path,
      migrations: defaultMigrationPlan(),
    );
    messages = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
  }

  AgentBroker broker({
    required Future<AgentRunOutcome> Function(
      AgentRunLaunch launch,
      AgentRunHooks hooks,
    )
    body,
    Duration approvalTtl = const Duration(minutes: 2),
  }) {
    final broker = AgentBroker(
      database: database,
      cipher: cipher,
      clock: clock,
      policyStore: policies,
      messages: messages,
      approvalTtl: approvalTtl,
      sessionFactory: (launch) {
        launches.add(launch);
        return _ScriptedSession(launch, (hooks) => body(launch, hooks));
      },
      fallback: (message, notice) async => fallbackNotices.add(notice),
    );
    _brokers.add(broker);
    return broker;
  }

  /// Accepts a source message without awaiting its run. The dead broker's
  /// future never completes, so errors are marked handled up front.
  void accept(AgentBroker broker, StoredMessage message) {
    final accepted = broker.handleAccepted(message);
    _accepted.add(accepted);
    accepted.ignore();
  }

  /// Simulates an abrupt host death: the broker stops writing (its blocked
  /// session is never resumed) and the database connection is gone.
  Future<void> crash(AgentBroker broker) async {
    await broker.close();
    await database.close();
  }

  /// Simulates a clean stop of a restarted host whose runs all terminated.
  Future<void> stop(AgentBroker broker) => crash(broker);

  Future<void> dispose() async {
    for (final broker in _brokers) {
      try {
        await broker.close();
      } catch (_) {}
    }
    for (final accepted in _accepted) {
      try {
        await accepted.timeout(const Duration(milliseconds: 20));
      } catch (_) {}
    }
    try {
      await database.close();
    } catch (_) {}
    cipher.dispose();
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
}

/// A session whose body is scripted per test and whose cancellation is a
/// no-op: once the simulated host is dead, nothing may write again.
final class _ScriptedSession implements AgentRunSession {
  _ScriptedSession(this.launch, this._body);

  final AgentRunLaunch launch;
  final Future<AgentRunOutcome> Function(AgentRunHooks hooks) _body;
  int cancelCalls = 0;

  @override
  Future<AgentRunOutcome> run() => _body(launch.hooks);

  @override
  void cancel() => cancelCalls++;
}

final class _PolicyStore implements AgentPolicyStore {
  AgentPolicy policy = AgentPolicy.defaults().copyWith(
    enabled: true,
    scenarios: const {AgentScenario.privateChat: true},
  );

  /// Owners whose capability was switched off while their run waited.
  final Set<String> disabledOwners = <String>{};
  int writes = 0;

  @override
  Future<Result<AgentPolicy>> read({
    required String ownerId,
    required AiId ai,
  }) async => Ok(
    disabledOwners.contains(ownerId) ? policy.copyWith(enabled: false) : policy,
  );

  @override
  Future<Result<AgentPolicy>> write({
    required String ownerId,
    required AiId ai,
    required int expectedRevision,
    required AgentPolicy policy,
  }) async {
    writes++;
    this.policy = policy.withRevision(expectedRevision + 1);
    return Ok(this.policy);
  }
}

Future<StoredMessage> _seedMessage(
  _Host host,
  String clientId, {
  String text = 'hello',
  String conversation = 'direct',
  String sender = 'owner',
  String aiProfile = 'agent-ai',
  String aiAccount = 'ai-account',
}) async {
  final result = await host.messages.append(
    conversationId: conversation,
    senderId: sender,
    clientMsgId: clientId,
    kind: MessageKind.text,
    body: {'text': text},
  );
  expect(result.isOk, isTrue, reason: 'seed $clientId');
  final message = result.value.message;
  await host.database.execute(
    'INSERT INTO owner_ai_direct_sources VALUES (?,?,?,?,?,1)',
    [message.messageId, sender, aiProfile, aiAccount, conversation],
  );
  return message;
}

Future<void> _seedOwner(
  _Host host, {
  String owner = 'owner',
  String aiAccount = 'ai-account',
  String aiProfile = 'agent-ai',
  String conversation = 'direct',
}) async {
  await host.database.execute(
    "INSERT INTO account VALUES (?,?,'human',0,0,'hash',0,0)",
    [owner, owner],
  );
  await host.database.execute(
    "INSERT INTO account VALUES (?,?,'ai',0,0,NULL,0,0)",
    [aiAccount, aiAccount],
  );
  await host.database.execute('INSERT INTO ai_operator VALUES (?,?)', [
    aiAccount,
    owner,
  ]);
  await host.database.execute('INSERT INTO ai_profile VALUES (?,?)', [
    aiProfile,
    aiAccount,
  ]);
  await host.database.execute(
    'INSERT INTO direct_conversations VALUES (?,?,?,0)',
    [conversation, aiAccount, owner],
  );
  await host.database.execute(
    'INSERT INTO owner_ai_direct_grants VALUES (?,?,?,?,1,1,0)',
    [owner, aiProfile, aiAccount, conversation],
  );
}

Future<String> _runIdOf(_Host host, StoredMessage message) async {
  final rows = await host.database.query(
    'SELECT id FROM agent_runs WHERE source_message_id=?',
    [message.messageId],
  );
  return rows.single['id'] as String;
}

Future<Map<String, Object?>> _runRow(_Host host, String id) async =>
    (await host.database.query('SELECT * FROM agent_runs WHERE id=?', [
      id,
    ])).single;

Future<List<AgentEventView>> _events(
  _Host host,
  AgentBroker broker,
  String id, {
  String ownerId = 'owner',
  int after = 0,
}) async {
  final result = await broker.events(id: id, ownerId: ownerId, after: after);
  expect(result.isOk, isTrue, reason: 'events for $id');
  return result.value;
}

AgentEventBus _eventBus(_Host host, AgentRunControl runs) {
  final attachments = AttachmentService(
    database: host.database,
    cipher: host.cipher,
    mediaDir: '${host.directory.path}/media',
  );
  return AgentEventBus(
    runs: runs,
    policies: host.policies,
    ownerFiles: AgentOwnerFileService(
      database: host.database,
      cipher: host.cipher,
      clock: host.clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
    ),
    usage: SqliteAgentUsageReport(
      database: host.database,
      clock: host.clock,
    ),
    authenticate: _authenticate,
  );
}

Future<Principal?> _authenticate(HostRequest request) async =>
    const Principal(accountId: 'owner', deviceId: 'device');
