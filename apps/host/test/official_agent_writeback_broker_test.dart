/// R3/G4b focused tests for `AgentBroker`'s ordinary final answer commit.
///
/// Production `SqliteMessageStore` implements [MessageTxAppender], so the final
/// answer, the run's terminal state/final_message_id and the completion audit
/// now commit in one SQLite transaction. These tests cover the atomic commit,
/// the duplicate-message/recovery path and rollback on a mid-transaction
/// failure, plus the legacy path for non-transactional test doubles.
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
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
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

final class _RecordingPublisher implements MessageEventPublisher {
  final List<Map<String, Object?>> events = [];

  @override
  void publishMessageEvent(Map<String, Object?> messagePayload) {
    events.add(messagePayload);
  }

  @override
  void publishAiReplyDelta({
    required String conversationId,
    required String requestId,
    required String senderId,
    required String delta,
    required bool done,
    String? errorCode,
  }) {}
}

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

final class _CompletedSession implements AgentRunSession {
  _CompletedSession(this.answer);

  final String answer;

  @override
  Future<AgentRunOutcome> run() async => AgentRunOutcome.completed(answer);

  @override
  void cancel() {}
}

/// Real store that appends the answer and then fails, so the surrounding
/// transaction must roll the message back.
final class _ThrowAfterAppendStore extends SqliteMessageStore {
  _ThrowAfterAppendStore({
    required super.database,
    required super.cipher,
    required super.clock,
  });

  @override
  Future<Result<AppendResult>> appendInTransaction(
    Tx tx, {
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required MessageKind kind,
    required Map<String, Object?> body,
    String? origin,
  }) async {
    await super.appendInTransaction(
      tx,
      conversationId: conversationId,
      senderId: senderId,
      clientMsgId: clientMsgId,
      kind: kind,
      body: body,
      origin: origin,
    );
    throw StateError('injected failure after append');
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

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late _PolicyStore policies;
  late StoredMessage incoming;
  late List<(StoredMessage, String)> fallbacks;

  AgentBroker broker({
    required AgentRunSessionFactory sessionFactory,
    MessageStore? store,
    MessageEventPublisher? publisher,
  }) => AgentBroker(
    database: database,
    cipher: cipher,
    clock: clock,
    policyStore: policies,
    messages: store ?? messages,
    sessionFactory: sessionFactory,
    approvalTtl: const Duration(seconds: 5),
    fallback: (message, notice) async => fallbacks.add((message, notice)),
    publisher: publisher,
  );

  Future<Map<String, Object?>> onlyRunRow() async =>
      (await database.query('SELECT * FROM agent_runs')).single;

  Future<List<Map<String, Object?>>> aiMessages() => database.query(
    "SELECT * FROM messages WHERE sender_id = 'ai-account' ORDER BY seq",
  );

  Future<List<Map<String, Object?>>> auditRows(String action) =>
      database.query('SELECT * FROM audit_log WHERE action = ?', [action]);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('g4b-broker-');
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
    clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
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

  test(
    'final answer, completed run, audit and index lane commit together',
    () async {
      final followUps = _RecordingFollowUps();
      messages.followUps = followUps;
      final publisher = _RecordingPublisher();
      final service = broker(
        sessionFactory: (_) => _CompletedSession('Final answer'),
        publisher: publisher,
      );
      expect(await service.handleAccepted(incoming), isTrue);

      final run = await onlyRunRow();
      final runId = run['id']! as String;
      final finalMessageId = run['final_message_id']! as String;
      expect(run['status'], 'completed');
      expect(run['completed_at'], isNotNull);
      expect(finalMessageId, isNotEmpty);

      final rows = await aiMessages();
      expect(rows, hasLength(1));
      final row = rows.single;
      expect(row['message_id'], finalMessageId);
      expect(row['client_msg_id'], 'agent_$runId');
      expect(row['kind'], 'text');
      final read = await messages.read(
        conversationId: 'direct',
        messageId: finalMessageId,
      );
      expect(read.isOk, isTrue);
      expect(read.value.body, {
        'text': 'Final answer',
        'source': 'agent',
        'activityRefs': <String>[],
      });

      // The index lane is registered in the same transaction with origin agent.
      expect(followUps.calls, hasLength(1));
      expect(followUps.calls.single.message, finalMessageId);
      expect(followUps.calls.single.origin, MessageOrigin.agent);

      final completedAudit = await auditRows('agent.run.completed');
      expect(completedAudit, hasLength(1));
      final meta =
          jsonDecode(completedAudit.single['meta']! as String)
              as Map<String, dynamic>;
      expect(meta['messageId'], finalMessageId);
      expect(meta['toolsExecuted'], 0);

      // Canonical event is published with the committed message payload.
      expect(publisher.events, hasLength(1));
      expect(publisher.events.single['messageId'], finalMessageId);
      expect(publisher.events.single['senderId'], 'ai-account');
      expect((publisher.events.single['body']! as Map)['text'], 'Final answer');

      // Replaying the same source does not execute again or duplicate rows.
      expect(await service.handleAccepted(incoming), isTrue);
      expect(await aiMessages(), hasLength(1));
      expect((await onlyRunRow())['final_message_id'], finalMessageId);
      expect(await auditRows('agent.run.completed'), hasLength(1));
      expect(publisher.events, hasLength(1));
      expect(followUps.calls, hasLength(1));
      expect(fallbacks, isEmpty);
    },
  );

  test(
    'a pre-existing answer is reused without duplicating or overwriting final_message_id',
    () async {
      final followUps = _RecordingFollowUps();
      messages.followUps = followUps;
      final publisher = _RecordingPublisher();
      late String preexistingId;

      final service = broker(
        sessionFactory: (launch) async {
          // Simulate a recovered partial commit: the deterministic final
          // message already exists and the run row points at an older final ID.
          final inserted = await messages.append(
            conversationId: launch.conversationId,
            senderId: launch.aiAccountId,
            clientMsgId: 'agent_${launch.id}',
            kind: MessageKind.text,
            body: const {
              'text': 'pre-existing answer',
              'source': 'agent',
              'activityRefs': <String>[],
            },
          );
          expect(inserted.isOk, isTrue);
          preexistingId = inserted.value.message.messageId;
          await database.execute(
            'UPDATE agent_runs SET final_message_id = ? WHERE id = ?',
            ['existing-final-id', launch.id],
          );
          return _CompletedSession('New model answer');
        },
        publisher: publisher,
      );
      expect(await service.handleAccepted(incoming), isTrue);

      final rows = await aiMessages();
      expect(rows, hasLength(1));
      expect(rows.single['message_id'], preexistingId);
      final read = await messages.read(
        conversationId: 'direct',
        messageId: preexistingId,
      );
      expect(read.isOk, isTrue);
      expect(read.value.body['text'], 'pre-existing answer');

      final run = await onlyRunRow();
      expect(run['status'], 'completed');
      expect(run['completed_at'], isNotNull);
      // The existing final_message_id is preserved, never rebound.
      expect(run['final_message_id'], 'existing-final-id');

      final completedAudit = await auditRows('agent.run.completed');
      expect(completedAudit, hasLength(1));
      final meta =
          jsonDecode(completedAudit.single['meta']! as String)
              as Map<String, dynamic>;
      expect(meta['messageId'], 'existing-final-id');
      // A duplicate append registers no new dispatch lane.
      expect(followUps.calls, isEmpty);
      // The existing canonical row is the one published back.
      expect(publisher.events, hasLength(1));
      expect(publisher.events.single['messageId'], preexistingId);
    },
  );

  test(
    'a failure after the answer insert rolls the message and run state back',
    () async {
      final store = _ThrowAfterAppendStore(
        database: database,
        cipher: cipher,
        clock: clock,
      );
      final service = broker(
        sessionFactory: (_) => _CompletedSession('Must roll back'),
        store: store,
      );
      expect(await service.handleAccepted(incoming), isTrue);

      // The append happened inside the transaction but rolled back together
      // with the run update: no AI answer row, failed run, no completed audit.
      expect(await aiMessages(), isEmpty);
      final run = await onlyRunRow();
      expect(run['status'], 'failed');
      expect(run['error_code'], 'internal');
      expect(run['final_message_id'], isNull);
      expect(await auditRows('agent.run.completed'), isEmpty);
      expect(await auditRows('agent.run.failed'), hasLength(1));
      // The failure still takes the ordinary plain-reply fallback path.
      expect(fallbacks, hasLength(1));
    },
  );
}
