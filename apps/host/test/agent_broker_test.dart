import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_schedules.dart';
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

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late _PolicyStore policies;
  late StoredMessage incoming;
  late List<(StoredMessage, String)> fallbacks;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-broker-');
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
    clock = FakeClock(DateTime.utc(2026, 12, 11, 12));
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
    incoming = (await messages.append(
      conversationId: 'direct',
      senderId: 'owner',
      clientMsgId: 'source',
      kind: MessageKind.text,
      body: const {'text': 'hello'},
    )).value.message;
    await database.execute(
      "INSERT INTO owner_ai_direct_sources VALUES (?,'owner','agent-ai','ai-account','direct',1)",
      [incoming.messageId],
    );
    policies = _PolicyStore(
      AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
      ),
    );
    fallbacks = [];
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  AgentBroker broker(
    AgentRunSessionFactory factory, {
    Duration approvalTtl = const Duration(seconds: 5),
    bool executionEnabled = true,
  }) => AgentBroker(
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
    approvalTtl: approvalTtl,
    executionEnabled: executionEnabled,
    fallback: (message, notice) async => fallbacks.add((message, notice)),
  );

  Future<AgentRunView> onlyRun(AgentBroker service) async {
    final id =
        (await database.query('SELECT id FROM agent_runs')).single['id']
            as String;
    return (await service.runState(id: id, ownerId: 'owner')).value;
  }

  Future<void> insertRun(
    String id, {
    String owner = 'owner',
    String ai = 'agent-ai',
    String status = 'completed',
    required String createdAt,
    String? sourceMessageId,
  }) async {
    await database.execute(
      'INSERT INTO agent_runs(id,owner_id,ai_id,ai_account_id,conversation_id,'
      'source_message_id,status,policy_revision,tools_executed,created_at,updated_at)'
      ' VALUES (?,?,?,?,?,?,?,?,?,?,?)',
      [
        id,
        owner,
        ai,
        'ai-account',
        'direct',
        sourceMessageId ?? 'src-$id',
        status,
        1,
        0,
        createdAt,
        createdAt,
      ],
    );
  }

  test('recentRuns returns only the owner runs newest first and honors limit', () async {
    final service = broker((launch) => throw UnimplementedError());
    await insertRun('r-old', createdAt: '2026-12-11T10:00:00.000Z');
    await insertRun('r-new', createdAt: '2026-12-11T12:00:00.000Z');
    await insertRun('r-mid', createdAt: '2026-12-11T11:00:00.000Z');
    await insertRun(
      'r-other',
      owner: 'other-owner',
      createdAt: '2026-12-11T13:00:00.000Z',
    );
    final all = await service.recentRuns(ownerId: 'owner');
    expect(all.isOk, isTrue);
    expect(all.value.map((run) => run.id), ['r-new', 'r-mid', 'r-old']);
    final limited = await service.recentRuns(ownerId: 'owner', limit: 2);
    expect(limited.value.map((run) => run.id), ['r-new', 'r-mid']);
    final foreign = await service.recentRuns(ownerId: 'other-owner');
    expect(foreign.value.map((run) => run.id), ['r-other']);
  });

  test('recentRuns filters by aiId and rejects invalid limit or aiId', () async {
    final service = broker((launch) => throw UnimplementedError());
    await insertRun('r-a', ai: 'agent-ai', createdAt: '2026-12-11T10:00:00.000Z');
    await insertRun('r-b', ai: 'other-ai', createdAt: '2026-12-11T11:00:00.000Z');
    final filtered = await service.recentRuns(ownerId: 'owner', aiId: 'agent-ai');
    expect(filtered.value.map((run) => run.id), ['r-a']);
    expect((await service.recentRuns(ownerId: 'owner', limit: 0)).isErr, isTrue);
    expect((await service.recentRuns(ownerId: 'owner', limit: 51)).isErr, isTrue);
    expect(
      (await service.recentRuns(ownerId: 'owner', aiId: 'bad id!')).isErr,
      isTrue,
    );
  });

  test('recentRuns projects metadata only, never message body', () async {
    final service = broker((launch) => throw UnimplementedError());
    await insertRun('r-meta', createdAt: '2026-12-11T10:00:00.000Z');
    final view = (await service.recentRuns(ownerId: 'owner')).value.single;
    final json = view.toJson();
    expect(json['runId'], 'r-meta');
    expect(
      json.keys,
      isNot(
        anyOf(
          contains('text'),
          contains('body'),
          contains('sourceMessageId'),
          contains('ownerId'),
        ),
      ),
    );
  });

  test('switch off leaves the ordinary observer path untouched', () async {
    policies.policy = policies.policy.copyWith(enabled: false);
    var sessions = 0;
    final service = broker((launch) {
      sessions++;
      return _FakeSession.success();
    });
    expect(await service.handleAccepted(incoming), isFalse);
    expect(sessions, 0);
    expect(await database.query('SELECT * FROM agent_runs'), isEmpty);
    expect(fallbacks, isEmpty);
  });

  test(
    'execution switch off freezes recovery and rejects new chat without fallback',
    () async {
      await insertRun(
        'queued-before-switch',
        status: 'queued',
        createdAt: '2026-12-11T10:00:00.000Z',
      );
      await insertRun(
        'running-before-switch',
        status: 'running',
        createdAt: '2026-12-11T11:00:00.000Z',
      );
      var sessions = 0;
      final service = broker(
        (launch) {
          sessions++;
          return _FakeSession.success();
        },
        executionEnabled: false,
      );

      await service.recover();
      expect(await service.handleAccepted(incoming), isFalse);

      final rows = await database.query(
        'SELECT id,status FROM agent_runs ORDER BY id',
      );
      expect(rows, [
        {'id': 'queued-before-switch', 'status': 'queued'},
        {'id': 'running-before-switch', 'status': 'running'},
      ]);
      expect(sessions, 0);
      expect(fallbacks, isEmpty);
    },
  );

  test(
    'execution switch off keeps an already claimed source out of ordinary chat',
    () async {
      await insertRun(
        'claimed-before-switch',
        status: 'completed',
        createdAt: '2026-12-11T10:00:00.000Z',
        sourceMessageId: incoming.messageId,
      );
      var sessions = 0;
      final service = broker(
        (launch) {
          sessions++;
          return _FakeSession.success();
        },
        executionEnabled: false,
      );

      expect(await service.handleAccepted(incoming), isTrue);
      expect(sessions, 0);
      expect(fallbacks, isEmpty);
      expect(await database.query('SELECT * FROM agent_runs'), hasLength(1));
    },
  );

  test(
    'execution switch off skips a due schedule without claiming or running it',
    () async {
      final dueAt = DateTime.utc(2026, 12, 11, 12);
      final schedule = AgentSchedule(
        id: 'schedule-before-switch',
        ownerId: 'owner',
        aiId: 'agent-ai',
        aiAccountId: 'ai-account',
        prompt: 'read the latest conversation',
        dueAt: dueAt,
        recurrence: AgentScheduleRecurrence.once,
        enabled: true,
        allowedToolIds: const ['read'],
        caps: const AgentScheduleCaps(
          maxSteps: 1,
          maxToolCalls: 1,
          maxDurationSeconds: 60,
          maxTokens: 100,
          maxCostMicros: 100,
        ),
        createdAt: dueAt.subtract(const Duration(hours: 1)),
        updatedAt: dueAt.subtract(const Duration(hours: 1)),
      );
      var sessions = 0;
      final service = broker(
        (launch) {
          sessions++;
          return _FakeSession.success();
        },
        executionEnabled: false,
      );

      final admission = await service.admitScheduled(
        schedule,
        schedule.runFor(dueAt),
      );

      expect(admission.state, AgentScheduledLaunchState.skipped);
      expect(admission.errorCode, 'host_agent_disabled');
      expect(sessions, 0);
      expect(await database.query('SELECT * FROM agent_runs'), isEmpty);
    },
  );

  test(
    'successful run sequences events and appends encrypted audited answer once',
    () async {
      final service = broker(
        (launch) => _FakeSession((hooks) async {
          await hooks.emit('text_delta', const {'delta': 'Hel'});
          await hooks.emit('text_delta', const {'delta': 'lo'});
          return AgentRunOutcome.completed('Hello');
        }),
      );
      expect(await service.handleAccepted(incoming), isTrue);
      final run = await onlyRun(service);
      expect(run.status, AgentRunStatus.completed);
      expect(run.finalMessageId, isNotNull);
      expect(run.toolsExecuted, 0);
      final events = await service.events(id: run.id, ownerId: 'owner');
      expect(events.value.map((event) => event.seq), [1, 2, 3, 4]);
      expect(events.value.map((event) => event.type), [
        'run_started',
        'text_delta',
        'text_delta',
        'run_completed',
      ]);
      expect(events.value[1].toJson(), {
        'seq': 2,
        'type': 'text_delta',
        'runId': run.id,
        'at': clock.now().toUtc().toIso8601String(),
        'delta': 'Hel',
      });
      final page = await messages.since(conversationId: 'direct', afterSeq: 0);
      expect(page.value.messages.last.body, {
        'text': 'Hello',
        'source': 'agent',
        'activityRefs': <String>[],
      });
      final raw = await database.query(
        "SELECT body FROM messages WHERE sender_id='ai-account'",
      );
      expect(raw.single['body'], isNot(contains('Hello')));
      expect(
        await database.query(
          "SELECT * FROM audit_log WHERE action='agent.run.completed'",
        ),
        hasLength(1),
      );

      expect(await service.handleAccepted(incoming), isTrue);
      expect(await database.query('SELECT * FROM agent_runs'), hasLength(1));
      expect(
        await database.query(
          "SELECT * FROM messages WHERE sender_id='ai-account'",
        ),
        hasLength(1),
      );
    },
  );

  test(
    'failure before tools uses plain fallback with an explicit no-tools notice',
    () async {
      final service = broker(
        (launch) => _FakeSession((hooks) async {
          throw StateError('sensitive provider detail');
        }),
      );
      await service.handleAccepted(incoming);
      final run = await onlyRun(service);
      expect(run.status, AgentRunStatus.failed);
      expect(run.errorCode, 'internal');
      expect(fallbacks, hasLength(1));
      expect(fallbacks.single.$1.messageId, incoming.messageId);
      expect(fallbacks.single.$2, contains('未执行任何工具'));
      final events = await service.events(id: run.id, ownerId: 'owner');
      final failure = events.value.last.toJson().toString();
      expect(failure, contains('run_failed'));
      expect(failure, isNot(contains('sensitive provider detail')));
    },
  );

  test('failure after a tool started never claims that no tools ran', () async {
    final service = broker(
      (launch) => _FakeSession((hooks) async {
        await hooks.emit('tool_running', const {
          'callId': 'call-1',
          'toolName': 'bash',
        });
        return AgentRunOutcome.failed('tool_failed');
      }),
    );
    await service.handleAccepted(incoming);
    expect(fallbacks, isEmpty);
    expect((await onlyRun(service)).toolsExecuted, 1);
  });

  test('approval once is persisted and releases the waiting session', () async {
    late _FakeSession session;
    final service = broker((launch) {
      session = _FakeSession((hooks) async {
        final decision = await hooks.requestApproval(
          const AgentApprovalPrompt(
            callId: 'call-1',
            toolName: 'bash',
            tier: 'exec',
            argumentsSummary: 'echo ok',
          ),
        );
        if (decision == AgentApprovalDecision.once) {
          await hooks.emit('tool_running', const {
            'callId': 'call-1',
            'toolName': 'bash',
          });
        }
        return AgentRunOutcome.completed(decision.name);
      });
      return session;
    });
    final running = service.handleAccepted(incoming);
    final approval = await _waitApproval(database);
    final response = await service.answerApproval(
      id: approval['run_id'] as String,
      approvalId: approval['id'] as String,
      ownerId: 'owner',
      decision: AgentApprovalResponse.once,
    );
    expect(response.isOk, isTrue);
    await running;
    final saved = await database.query('SELECT * FROM agent_approvals');
    expect(saved.single['status'], 'allowed');
    expect(saved.single['decision'], 'once');
    expect((await onlyRun(service)).status, AgentRunStatus.completed);
    expect(session.cancelCalls, 0);
  });

  test(
    'tool and approval audit rows carry no command text or file content',
    () async {
      const commandMarker = 'COMMAND-TEXT-MARKER';
      const contentMarker = 'FILE-CONTENT-MARKER';
      final service = broker(
        (launch) => _FakeSession((hooks) async {
          await hooks.emit('tool_requested', {
            'callId': 'call-shell',
            'toolName': 'bash',
            'argumentsSummary': '{"command":"echo $commandMarker"}',
          });
          final decision = await hooks.requestApproval(
            AgentApprovalPrompt(
              callId: 'call-shell',
              toolName: 'bash',
              tier: 'exec',
              argumentsSummary: 'echo $commandMarker',
            ),
          );
          expect(decision, AgentApprovalDecision.once);
          await hooks.emit('tool_running', {
            'callId': 'call-shell',
            'toolName': 'bash',
            'argumentsSummary': '{"command":"echo $commandMarker"}',
          });
          await hooks.emit('tool_result', {
            'callId': 'call-shell',
            'toolName': 'bash',
            'isError': false,
            'resultSummary': '["$contentMarker"]',
          });
          return AgentRunOutcome.completed('done');
        }),
      );
      final running = service.handleAccepted(incoming);
      final approval = await _waitApproval(database);
      final response = await service.answerApproval(
        id: approval['run_id'] as String,
        approvalId: approval['id'] as String,
        ownerId: 'owner',
        decision: AgentApprovalResponse.once,
      );
      expect(response.isOk, isTrue);
      await running;

      // The approval prompt may keep its bounded command text, but the row is
      // encrypted at rest.
      final saved = await database.query('SELECT * FROM agent_approvals');
      expect(saved.single['arguments_summary'], isNot(contains(commandMarker)));

      // Every plaintext audit row stays body-free, approval included.
      final rows = await database.query(
        "SELECT action, meta FROM audit_log WHERE action LIKE 'agent.%'",
      );
      expect(
        rows.map((row) => row['action']),
        containsAll([
          'agent.run.started',
          'agent.tool_requested',
          'agent.approval.resolved',
          'agent.tool_running',
          'agent.tool_result',
          'agent.run.completed',
        ]),
      );
      for (final row in rows) {
        final meta = row['meta'] as String;
        expect(
          meta,
          isNot(contains(commandMarker)),
          reason: '${row['action']}',
        );
        expect(
          meta,
          isNot(contains(contentMarker)),
          reason: '${row['action']}',
        );
      }
      final toolMetas = [
        for (final row in rows)
          if ((row['action'] as String).startsWith('agent.tool_') ||
              row['action'] == 'agent.approval.resolved')
            (jsonDecode(row['meta'] as String) as Map).cast<String, Object?>(),
      ];
      expect(toolMetas, hasLength(4));
      for (final meta in toolMetas) {
        expect(meta.containsKey('argumentsSummary'), isFalse);
        expect(meta.containsKey('resultSummary'), isFalse);
        expect(meta['toolName'], 'bash');
      }

      // The run events keep their current bounded summaries (encrypted at
      // rest): the model still sees the tool result, only the audit row is
      // body-free.
      final run = await onlyRun(service);
      final events = await service.events(id: run.id, ownerId: 'owner');
      final requested = events.value.firstWhere(
        (event) => event.type == 'tool_requested',
      );
      expect(requested.payload['argumentsSummary'], contains(commandMarker));
      final result = events.value.firstWhere(
        (event) => event.type == 'tool_result',
      );
      expect(result.payload['resultSummary'], contains(contentMarker));
    },
  );

  test('file contents stay out of audit even without an approval', () async {
    final service = broker(
      (launch) => _FakeSession((hooks) async {
        await hooks.emit('tool_requested', const {
          'callId': 'blocked',
          'toolName': 'bash',
          'argumentsSummary': '{"command":"echo blocked-marker>file"}',
        });
        await hooks.emit('tool_result', const {
          'callId': 'read-call',
          'toolName': 'read',
          'isError': false,
          'resultSummary': '["private-file-marker"]',
        });
        return AgentRunOutcome.completed('done');
      }),
    );
    await service.handleAccepted(incoming);
    final rows = await database.query(
      "SELECT meta FROM audit_log WHERE action LIKE 'agent.tool_%' ORDER BY id",
    );
    expect(rows, hasLength(2));
    expect(rows.toString(), isNot(contains('marker')));
    expect(jsonDecode(rows.last['meta'] as String), {
      'toolName': 'read',
      'callId': 'read-call',
      'isError': false,
      'resultChars': '["private-file-marker"]'.length,
    });
  });

  test(
    'approval_requested emits the client tier while the row keeps the harness tier',
    () async {
      const cases = [
        ('bash', 'exec', 'execute'),
        ('mcp__weather__get_forecast', 'exec', 'external'),
        ('read', 'read', 'read'),
        ('write', 'write', 'write'),
      ];
      const commandMarker = 'APPROVAL-COMMAND-MARKER';
      final service = broker(
        (launch) => _FakeSession((hooks) async {
          for (final (index, case_) in cases.indexed) {
            final decision = await hooks.requestApproval(
              AgentApprovalPrompt(
                callId: 'call-$index',
                toolName: case_.$1,
                tier: case_.$2,
                argumentsSummary: 'echo $commandMarker',
              ),
            );
            expect(decision, AgentApprovalDecision.once);
          }
          return AgentRunOutcome.completed('done');
        }),
      );
      final running = service.handleAccepted(incoming);
      for (var i = 0; i < cases.length; i++) {
        final approval = await _waitApproval(database);
        expect(approval['tool_name'], cases[i].$1);
        final response = await service.answerApproval(
          id: approval['run_id'] as String,
          approvalId: approval['id'] as String,
          ownerId: 'owner',
          decision: AgentApprovalResponse.once,
        );
        expect(response.isOk, isTrue);
      }
      await running;

      final run = await onlyRun(service);
      final events = (await service.events(id: run.id, ownerId: 'owner')).value;
      final requested = events
          .where((event) => event.type == 'approval_requested')
          .toList();
      expect(requested.map((event) => event.payload['toolName']), [
        'bash',
        'mcp__weather__get_forecast',
        'read',
        'write',
      ]);
      // The wire carries the client tier vocabulary only.
      expect(requested.map((event) => event.payload['tier']), [
        'execute',
        'external',
        'read',
        'write',
      ]);
      // No other event field is added or reshaped by the mapping.
      for (final event in requested) {
        expect(event.payload.keys.toSet(), {
          'approvalId',
          'callId',
          'toolName',
          'tier',
          'argumentsSummary',
          'expiresAt',
        });
      }

      // The persisted row keeps the harness tier the broker logic depends on.
      final rows = await database.query(
        'SELECT tool_name,tier FROM agent_approvals',
      );
      expect(
        {for (final row in rows) row['tool_name'] as String: row['tier']},
        {
          'bash': 'exec',
          'mcp__weather__get_forecast': 'exec',
          'read': 'read',
          'write': 'write',
        },
      );

      // The mapping adds no command text to the audit rows.
      final audit = await database.query(
        "SELECT meta FROM audit_log WHERE action LIKE 'agent.%'",
      );
      for (final row in audit) {
        expect(row['meta'], isNot(contains(commandMarker)));
      }
    },
  );

  test('approval timeout denies by default and never runs the tool', () async {
    final service = broker(
      (launch) => _FakeSession((hooks) async {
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
      }),
      approvalTtl: const Duration(milliseconds: 20),
    );
    await service.handleAccepted(incoming);
    final approval = await database.query('SELECT * FROM agent_approvals');
    expect(approval.single['status'], 'expired');
    expect(approval.single['decision'], 'deny');
    final run = await onlyRun(service);
    final events = await service.events(id: run.id, ownerId: 'owner');
    expect(
      events.value
          .lastWhere((event) => event.type == 'approval_resolved')
          .payload,
      {
        'approvalId': approval.single['id'],
        'callId': 'call-timeout',
        'decision': 'deny',
        'reason': 'timeout',
      },
    );
    expect(run.toolsExecuted, 0);
  });

  test(
    'cancel stops the active session and records a terminal cancellation',
    () async {
      late _FakeSession session;
      final created = Completer<void>();
      final service = broker((launch) {
        session = _FakeSession.cancellable();
        created.complete();
        return session;
      });
      final running = service.handleAccepted(incoming);
      await created.future;
      await session.started.future;
      final run = await onlyRun(service);
      final result = await service.cancel(id: run.id, ownerId: 'owner');
      expect(result.isOk, isTrue);
      await running;
      expect(session.cancelCalls, 1);
      expect((await onlyRun(service)).status, AgentRunStatus.cancelled);
      final events = await service.events(id: run.id, ownerId: 'owner');
      expect(events.value.last.type, 'run_cancelled');
    },
  );

  test(
    'the write preview rides only the approval_requested event',
    () async {
      const bodyMarker = 'OSMANTHUS-PREVIEW-MARKER';
      const bodyFree = '{"conversationId":"conv-1","text":"[provided]"}';
      final service = broker(
        (launch) => _FakeSession((hooks) async {
          await hooks.emit('tool_requested', const {
            'callId': 'call-1',
            'toolName': 'send_message',
            'argumentsSummary': bodyFree,
          });
          final decision = await hooks.requestApproval(
            const AgentApprovalPrompt(
              callId: 'call-1',
              toolName: 'send_message',
              tier: 'write',
              argumentsSummary: bodyFree,
              preview: bodyMarker,
              previewTruncated: false,
            ),
          );
          expect(decision, AgentApprovalDecision.once);
          await hooks.emit('tool_running', const {
            'callId': 'call-1',
            'toolName': 'send_message',
            'argumentsSummary': bodyFree,
          });
          await hooks.emit('tool_result', const {
            'callId': 'call-1',
            'toolName': 'send_message',
            'isError': false,
            'resultSummary': '{"tool":"send_message","resultChars":1}',
          });
          return AgentRunOutcome.completed('done');
        }),
      );
      final running = service.handleAccepted(incoming);
      final approval = await _waitApproval(database);
      final response = await service.answerApproval(
        id: approval['run_id'] as String,
        approvalId: approval['id'] as String,
        ownerId: 'owner',
        decision: AgentApprovalResponse.once,
      );
      expect(response.isOk, isTrue);
      await running;

      final run = await onlyRun(service);
      final events = (await service.events(id: run.id, ownerId: 'owner')).value;
      final requested = events.firstWhere(
        (event) => event.type == 'approval_requested',
      );
      expect(requested.payload['preview'], bodyMarker);
      expect(requested.payload['previewTruncated'], isFalse);
      // No other run event carries the body, and their summaries keep the
      // body-free `[provided]` marker.
      for (final event in events.where(
        (event) => event.type != 'approval_requested',
      )) {
        expect(
          jsonEncode(event.payload),
          isNot(contains(bodyMarker)),
          reason: event.type,
        );
      }
      final toolRequested = events.firstWhere(
        (event) => event.type == 'tool_requested',
      );
      expect(toolRequested.payload['argumentsSummary'], contains('[provided]'));

      // The persisted approval row stays body-free (it is write-only today).
      final saved = await database.query('SELECT * FROM agent_approvals');
      expect(saved.single.toString(), isNot(contains(bodyMarker)));
      // Every plaintext audit row stays body-free, approval included.
      final rows = await database.query(
        "SELECT action, meta FROM audit_log WHERE action LIKE 'agent.%'",
      );
      for (final row in rows) {
        expect(
          row['meta'],
          isNot(contains(bodyMarker)),
          reason: '${row['action']}',
        );
      }
    },
  );

  test('an approval without a preview adds no payload field', () async {
    final service = broker(
      (launch) => _FakeSession((hooks) async {
        final decision = await hooks.requestApproval(
          const AgentApprovalPrompt(
            callId: 'call-read',
            toolName: 'read_messages',
            tier: 'read',
            argumentsSummary: '{"conversationId":"conv-1","limit":5}',
          ),
        );
        expect(decision, AgentApprovalDecision.once);
        return AgentRunOutcome.completed('done');
      }),
    );
    final running = service.handleAccepted(incoming);
    final approval = await _waitApproval(database);
    await service.answerApproval(
      id: approval['run_id'] as String,
      approvalId: approval['id'] as String,
      ownerId: 'owner',
      decision: AgentApprovalResponse.once,
    );
    await running;

    final run = await onlyRun(service);
    final events = (await service.events(id: run.id, ownerId: 'owner')).value;
    final requested = events.firstWhere(
      (event) => event.type == 'approval_requested',
    );
    expect(requested.payload.containsKey('preview'), isFalse);
    expect(requested.payload.containsKey('previewTruncated'), isFalse);
    expect(requested.payload.keys.toSet(), {
      'approvalId',
      'callId',
      'toolName',
      'tier',
      'argumentsSummary',
      'expiresAt',
    });
  });

  test(
    'a control-laden oversized preview is stripped, capped and flagged truncated',
    () async {
      const bodyFree = '{"conversationId":"conv-1","text":"[provided]"}';
      const marker = 'PREVIEW-MARKER';
      final filler = 'x' * 300;
      final raw = '$marker\u0000\u0007\u001f$filler';
      final service = broker(
        (launch) => _FakeSession((hooks) async {
          final decision = await hooks.requestApproval(
            AgentApprovalPrompt(
              callId: 'call-1',
              toolName: 'send_message',
              tier: 'write',
              argumentsSummary: bodyFree,
              preview: raw,
              previewTruncated: false,
            ),
          );
          expect(decision, AgentApprovalDecision.once);
          return AgentRunOutcome.completed('done');
        }),
      );
      final running = service.handleAccepted(incoming);
      final approval = await _waitApproval(database);
      await service.answerApproval(
        id: approval['run_id'] as String,
        approvalId: approval['id'] as String,
        ownerId: 'owner',
        decision: AgentApprovalResponse.once,
      );
      await running;

      final run = await onlyRun(service);
      final events = (await service.events(id: run.id, ownerId: 'owner')).value;
      final requested = events.firstWhere(
        (event) => event.type == 'approval_requested',
      );
      final preview = requested.payload['preview'] as String;
      // The server-side re-bound is self-sufficient: no control character and
      // no text beyond the 280-rune cap reaches the wire, and the cut is
      // reported instead of being silent.
      expect(
        preview,
        isNot(matches(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'))),
      );
      expect(preview, startsWith(marker));
      expect(preview.runes.length, 280);
      expect(requested.payload['previewTruncated'], isTrue);
      // The payload keys, the approval row, the tool events and every audit
      // row are unchanged: the body still rides only approval_requested.
      for (final event in events.where(
        (event) => event.type != 'approval_requested',
      )) {
        expect(
          jsonEncode(event.payload),
          isNot(contains(marker)),
          reason: event.type,
        );
      }
      final saved = await database.query('SELECT * FROM agent_approvals');
      expect(saved.single.toString(), isNot(contains(marker)));
      final rows = await database.query(
        "SELECT action, meta FROM audit_log WHERE action LIKE 'agent.%'",
      );
      for (final row in rows) {
        expect(
          row['meta'],
          isNot(contains(marker)),
          reason: '${row['action']}',
        );
      }
    },
  );

  test('run state and cursor reads hide another owner\'s runs', () async {
    final service = broker((launch) => _FakeSession.success());
    await service.handleAccepted(incoming);
    final run = await onlyRun(service);
    expect(
      (await service.runState(id: run.id, ownerId: 'other')).isErr,
      isTrue,
    );
    expect((await service.events(id: run.id, ownerId: 'other')).isErr, isTrue);
    expect(
      (await service.events(
        id: run.id,
        ownerId: 'owner',
        after: 2,
      )).value.map((e) => e.seq),
      [3],
    );
  });
}

Future<Map<String, Object?>> _waitApproval(SqliteDatabase database) async {
  for (var i = 0; i < 100; i++) {
    final rows = await database.query(
      "SELECT * FROM agent_approvals WHERE status='pending'",
    );
    if (rows.isNotEmpty) return rows.single;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  throw StateError('Approval was not persisted');
}

final class _FakeSession implements AgentRunSession {
  _FakeSession(this._body);
  factory _FakeSession.success() => _FakeSession((hooks) async {
    await hooks.emit('text_delta', const {'delta': 'answer'});
    return AgentRunOutcome.completed('answer');
  });
  factory _FakeSession.cancellable() {
    late _FakeSession session;
    session = _FakeSession((hooks) async {
      session.started.complete();
      await session.finished.future;
      return AgentRunOutcome.cancelled();
    });
    return session;
  }

  final Future<AgentRunOutcome> Function(AgentRunHooks hooks) _body;
  final Completer<void> started = Completer<void>();
  final Completer<void> finished = Completer<void>();
  int cancelCalls = 0;

  late AgentRunHooks hooks;

  @override
  Future<AgentRunOutcome> run() => _body(hooks);

  @override
  void cancel() {
    cancelCalls++;
    if (!finished.isCompleted) finished.complete();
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
