import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/message_event_publisher.dart';
import 'package:jingyu_host/src/agent/agent_app_tools.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/agent/agent_owner_files.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_store.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_authorization.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/composition/agent_write_tools.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/scheduled.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// Documented model arguments per write tool. Anything else is refused before
/// a domain service is touched.
const _toolArguments = <String, Set<String>>{
  'send_message': {'conversationId', 'text'},
  'create_scheduled_message': {'conversationId', 'text', 'deliverAt'},
  'write_memory': {'text'},
  'publish_moment': {'text', 'visibility', 'topic'},
  'save_file': {'name', 'mime', 'text'},
};

/// Identity the model must never be able to supply.
const _identityArguments = <String, Object?>{
  'ownerId': 'other',
  'ownerAccountId': 'other',
  'aiId': 'agent-ai',
  'aiAccountId': 'ai-account',
  'actorAccountId': 'ai-account',
  'accountId': 'other',
  'senderId': 'friend',
  'authorAccountId': 'other',
  'viewerAccountId': 'ai-account',
};

const _everyArgument = <String, Object?>{
  'conversationId': 'room',
  'text': 'osmanthus note',
  'deliverAt': '2026-12-13T09:00:00.000Z',
  'visibility': 'friends',
  'topic': 'tea',
  'query': 'osmanthus',
  'limit': 5,
  'attachmentId': 'att-1',
  'generationId': 'gen-1',
  'generated': true,
};

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late CombinedMembership membership;
  late ScheduledMessageService scheduled;
  late MomentService moments;
  late MemoryStore memory;
  late AgentOwnerFileService ownerFiles;
  late AgentWriteToolPorts ports;
  late InMemoryAuditLog audit;
  late _RecordingPublisher publisher;
  late List<(String, Map<String, Object?>)> events;
  late List<AgentApprovalPrompt> prompts;
  late String sourceMessageId;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-write-tools-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 12, 9));
    audit = InMemoryAuditLog(clock: clock);
    publisher = _RecordingPublisher();
    events = [];
    prompts = [];
    messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    final conversations = ConversationService(
      database: db,
      clock: clock,
      headSeq: messages.headSeqInTransaction,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    membership = CombinedMembership(
      db: db,
      group: conversations,
      direct: PrivateConversations(db: db, clock: clock),
      groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction:
          conversations.firstVisibleSeqInTransaction,
    );
    scheduled = ScheduledMessageService(
      database: db,
      cipher: cipher,
      store: messages,
      historyAccess: membership.firstVisibleSeqInTransaction,
      clock: clock,
    );
    moments = MomentService(
      database: db,
      cipher: cipher,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    memory = MemoryStore(
      database: db,
      cipher: cipher,
      clock: clock,
      authorizer: const OwnerPrivateMemoryAuthorization(),
    );
    final attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: clock,
    );
    ownerFiles = AgentOwnerFileService(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
      policy: const AgentOwnerFilePolicy(
        maxOwnerBytes: 10,
        maxOwnerFiles: 2,
        maxWritesPerRun: 1,
      ),
    );

    for (final (id, kind, operator) in [
      ('owner', 'human', null),
      ('other', 'human', null),
      ('friend', 'human', null),
      ('ai-account', 'ai', 'owner'),
    ]) {
      await db.execute(
        'INSERT INTO account '
        '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
        'VALUES (?,?,?,0,0,?,0,0)',
        [id, id, kind, kind == 'ai' ? null : 'hash'],
      );
      if (operator != null) {
        await db.execute(
          'INSERT INTO ai_operator(ai_id,operator_id) VALUES (?,?)',
          [id, operator],
        );
      }
    }
    await db.execute(
      "INSERT INTO ai_profile VALUES ('agent-ai', 'ai-account')",
    );
    await db.execute(
      "INSERT INTO direct_conversations VALUES ('direct', 'ai-account', 'owner', 0)",
    );
    await db.execute(
      "INSERT INTO owner_ai_direct_grants VALUES "
      "('owner','agent-ai','ai-account','direct',1,1,0)",
    );
    await db.execute(
      "INSERT INTO direct_conversations VALUES ('foreign', 'friend', 'other', 0)",
    );
    await db.execute(
      "INSERT INTO social_conversations VALUES ('room','owner','Room','all',0)",
    );
    for (final member in ['owner', 'friend']) {
      await db.execute('INSERT INTO social_members VALUES (?,?,0,1)', [
        'room',
        member,
      ]);
    }
    await db.execute('INSERT INTO friendships VALUES (?,?,0)', [
      'ai-account',
      'friend',
    ]);

    final source = await messages.append(
      conversationId: 'direct',
      senderId: 'owner',
      clientMsgId: 'source-1',
      kind: MessageKind.text,
      body: const {'text': 'remember the osmanthus latte'},
    );
    expect(source.isOk, isTrue, reason: '${source.failureOrNull}');
    sourceMessageId = source.value.message.messageId;

    ports = (
      database: db,
      store: messages,
      membership: membership,
      scheduled: scheduled,
      moments: moments,
      memory: memory,
      publisher: publisher,
      ownerFiles: ownerFiles,
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  /// Enables the owner-private auto-memory grant exactly as the product does:
  /// a live chat binding incarnation, an enabled settings row carrying the
  /// current target token, and the accepted-at source stamp.
  Future<void> grantAutoMemory() async {
    await db.execute(
      "INSERT INTO providers(owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities) "
      "VALUES ('owner','p1','p1','https://models.example/v1','enc','mask',1,'[\"chat\"]')",
    );
    await db.execute(
      "INSERT INTO model_bindings(owner_id,ai_profile_id,capability,provider_id,model) "
      "VALUES ('owner','agent-ai','chat','p1','m1')",
    );
    final epoch =
        (await db.query(
              "SELECT epoch FROM owner_auto_memory_target_epochs "
              "WHERE owner_id='owner' AND ai_profile_id='agent-ai'",
            )).single['epoch']!
            as String;
    final token = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'owner-auto-memory:v1',
              epoch,
              'owner',
              'agent-ai',
              'ai-account',
              'direct',
              1,
            ]),
          ),
        )
        .toString();
    await db.execute(
      'INSERT INTO owner_auto_memory_settings(owner_id,ai_profile_id,revision,enabled,target_token) '
      "VALUES ('owner','agent-ai',0,1,?)",
      [token],
    );
    await db.execute(
      'INSERT INTO owner_ai_direct_sources'
      '(source_message_id,owner_account_id,ai_profile_id,ai_account_id,conversation_id,grant_revision) '
      'VALUES (?,?,?,?,?,?)',
      [sourceMessageId, 'owner', 'agent-ai', 'ai-account', 'direct', 1],
    );
  }

  AgentPolicy policyWith({
    bool enabled = true,
    Map<AgentCapability, bool> capabilities = const {},
    AgentBudgets? budgets,
  }) => AgentPolicy.defaults().copyWith(
    enabled: enabled,
    scenarios: const {AgentScenario.privateChat: true},
    capabilities: {
      AgentCapability.shell: false,
      AgentCapability.fileRead: false,
      AgentCapability.fileWrite: false,
      AgentCapability.appWriteMessage: true,
      AgentCapability.appWriteSchedule: true,
      AgentCapability.appWriteMoment: true,
      AgentCapability.appWriteOwnerFiles: true,
      AgentCapability.memoryWrite: true,
      ...capabilities,
    },
    budgets: budgets,
  );

  AgentRunLaunch launch({
    String ownerId = 'owner',
    String conversationId = 'direct',
    AgentPolicy? policy,
    Future<AgentPolicy?> Function()? readPolicy,
    AgentApprovalDecision Function()? decide,
    String runId = 'run-1',
  }) => AgentRunLaunch(
    id: runId,
    ownerId: ownerId,
    ai: AiId.parse('agent-ai'),
    aiAccountId: 'ai-account',
    conversationId: conversationId,
    sourceMessageId: sourceMessageId,
    text: 'hello',
    policy: policy ?? policyWith(),
    startedAt: clock.now(),
    hooks: AgentRunHooks(
      emit: (type, payload) async => events.add((type, payload)),
      requestApproval: (prompt) async {
        prompts.add(prompt);
        return decide?.call() ?? AgentApprovalDecision.once;
      },
      readPolicy: readPolicy ?? (() async => policy ?? policyWith()),
      isSessionAllowed: (toolName) => false,
      isCancellationRequested: () => false,
    ),
  );

  AgentWriteTools toolsFor(AgentRunLaunch run) =>
      AgentWriteTools(launch: run, ports: ports, clock: clock, audit: audit);

  AgentTool toolFor(AgentRunLaunch run, String name) =>
      toolsFor(run).tools().singleWhere((tool) => tool.name == name);

  Future<Map<String, Object?>> call(
    String name, [
    Map<String, dynamic> arguments = const {},
    AgentRunLaunch? run,
  ]) async {
    final result = await toolFor(
      run ?? launch(),
      name,
    ).execute(arguments, null, null);
    final text = (result.content.single as TextContent).text;
    return (jsonDecode(text) as Map).cast<String, Object?>();
  }

  List<AuditEntry> toolAudits() => [
    for (final entry in audit.entries)
      if (entry.action == 'agent.app_tool.call') entry,
  ];

  Future<int> messageCount(String conversationId) async =>
      (await db.query(
            'SELECT COUNT(*) AS n FROM messages WHERE conversation_id=?',
            [conversationId],
          )).single['n']!
          as int;

  Future<int> memoryCount() async =>
      (await db.query(
            'SELECT COUNT(*) AS n FROM encrypted_memory',
          )).single['n']!
          as int;

  test('factory exposes exactly the five owner-on-behalf write tools', () {
    final tools = toolsFor(launch()).tools();
    expect(tools.map((tool) => tool.name).toSet(), _toolArguments.keys.toSet());
    for (final tool in tools) {
      final definition = jingyuToolDefinition(tool.name)!;
      expect(tool.description, definition.description, reason: tool.name);
      expect(tool.parameters, equals(definition.inputSchema), reason: tool.name);
      expect(tool.tier, ApprovalTier.write, reason: tool.name);
      expect(toolAvailabilityIdOf(tool.name), isNull, reason: tool.name);
      final properties = (tool.parameters['properties'] as Map).keys.toSet();
      expect(properties, _toolArguments[tool.name], reason: tool.name);
      expect(
        tool.parameters['additionalProperties'],
        isFalse,
        reason: tool.name,
      );
    }
  });

  test(
    'every write tool refuses arguments outside its documented keys',
    () async {
      for (final tool in toolsFor(launch()).tools()) {
        final allowed = _toolArguments[tool.name]!;
        final foreign = <String, dynamic>{
          for (final entry in _everyArgument.entries)
            if (!allowed.contains(entry.key)) entry.key: entry.value,
        };
        await expectLater(
          tool.execute(foreign, null, null),
          throwsA(isA<ArgumentError>()),
          reason: tool.name,
        );
      }
      expect(await messageCount('room'), 0);
      expect(await memoryCount(), 0);
    },
  );

  test('identity is never taken from the model', () async {
    for (final tool in toolsFor(launch()).tools()) {
      final allowed = _toolArguments[tool.name]!;
      await expectLater(
        tool.execute(
          {
            for (final entry in _everyArgument.entries)
              if (allowed.contains(entry.key)) entry.key: entry.value,
            ..._identityArguments,
          },
          null,
          null,
        ),
        throwsA(isA<ArgumentError>()),
        reason: tool.name,
      );
    }
  });

  test(
    'send_message appends one bounded text message as the launch owner',
    () async {
      final before = await messageCount('direct');
      final result = await call('send_message', {
        'conversationId': 'direct',
        'text': 'osmanthus report',
      });
      expect(result['conversationId'], 'direct');
      expect(result['messageId'], isA<String>());
      expect(await messageCount('direct'), before + 1);
      final stored = await messages.read(
        conversationId: 'direct',
        messageId: result['messageId']! as String,
      );
      expect(stored.isOk, isTrue);
      expect(stored.value.senderId, 'owner');
      expect(stored.value.kind, MessageKind.text);
      expect(stored.value.body, {
        'text': 'osmanthus report',
        'source': 'agent',
        'activityRefs': <String>[],
      });
      expect(publisher.published, hasLength(1));
      expect(toolAudits().single.meta['outcome'], 'ok');
      expect(toolAudits().single.meta['capability'], 'appWriteMessage');
    },
  );

  test('send_message reaches a group the owner can post in', () async {
    final result = await call('send_message', {
      'conversationId': 'room',
      'text': 'room note',
    });
    expect(result['conversationId'], 'room');
    final stored = await messages.read(
      conversationId: 'room',
      messageId: result['messageId']! as String,
    );
    expect(stored.value.senderId, 'owner');
  });

  test('non-postable, foreign and unknown conversations are refused', () async {
    for (final conversationId in ['foreign', 'missing']) {
      await expectLater(
        call('send_message', {
          'conversationId': conversationId,
          'text': 'intrude',
        }),
        throwsA(isA<StateError>()),
        reason: conversationId,
      );
      await expectLater(
        call('create_scheduled_message', {
          'conversationId': conversationId,
          'text': 'intrude',
          'deliverAt': '2026-12-13T09:00:00.000Z',
        }),
        throwsA(isA<StateError>()),
        reason: conversationId,
      );
    }
    expect(await messageCount('foreign'), 0);
    expect(publisher.published, isEmpty);
    expect(
      toolAudits().every((entry) => entry.meta['outcome'] == 'not_visible'),
      isTrue,
    );
  });

  test(
    'a launch for another owner cannot write into this owner chat',
    () async {
      final other = launch(ownerId: 'other');
      await expectLater(
        call('send_message', {
          'conversationId': 'direct',
          'text': 'not mine',
        }, other),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        call('write_memory', {'text': 'not mine'}, other),
        throwsA(isA<StateError>()),
      );
      expect(await memoryCount(), 0);
    },
  );

  test('past, malformed and missing deliverAt are refused', () async {
    for (final deliverAt in [
      '2026-12-12T08:00:00.000Z',
      '2026-12-12T09:00:00.000Z',
      'tomorrow please',
      '',
      12345,
    ]) {
      await expectLater(
        call('create_scheduled_message', {
          'conversationId': 'direct',
          'text': 'later',
          'deliverAt': deliverAt,
        }),
        throwsA(isA<ArgumentError>()),
        reason: '$deliverAt',
      );
    }
    await expectLater(
      call('create_scheduled_message', {
        'conversationId': 'direct',
        'text': 'later',
      }),
      throwsA(isA<ArgumentError>()),
    );
    final rows = await db.query('SELECT COUNT(*) AS n FROM scheduled_messages');
    expect(rows.single['n'], 0);
  });

  test(
    'create_scheduled_message schedules as the owner without attachments',
    () async {
      final result = await call('create_scheduled_message', {
        'conversationId': 'direct',
        'text': 'later osmanthus',
        'deliverAt': '2026-12-13T09:00:00.000Z',
      });
      expect(result['scheduledId'], isA<String>());
      expect(result['status'], 'pending');
      final rows = await db.query(
        'SELECT sender_id,kind,body FROM scheduled_messages WHERE id=?',
        [result['scheduledId']],
      );
      expect(rows.single['sender_id'], 'owner');
      expect(rows.single['kind'], 'text');
      final body =
          jsonDecode(
                cipher
                    .decrypt(
                      rows.single['body']! as String,
                      aad: 'scheduled_messages:body:${result['scheduledId']}',
                    )
                    .value,
              )
              as Map;
      expect(body.keys.toSet(), {'text', 'source', 'activityRefs'});
      expect(body['text'], 'later osmanthus');
      expect(toolAudits().single.meta['capability'], 'appWriteSchedule');
    },
  );

  test(
    'write_memory fails closed without owner-private authorization',
    () async {
      await expectLater(
        call('write_memory', {'text': 'owner likes osmanthus'}),
        throwsA(isA<StateError>()),
      );
      expect(await memoryCount(), 0);
      expect(toolAudits().single.meta['outcome'], 'error');
    },
  );

  test(
    'write_memory captures a pending owner-private note when authorized',
    () async {
      await grantAutoMemory();
      final result = await call('write_memory', {
        'text': 'owner likes osmanthus',
      });
      expect(result['captured'], isTrue);
      expect(result['status'], 'pending');
      final rows = await db.query(
        'SELECT owning_operator_id,ai_profile_id,source_account_id,scope_key,tier,status,evidence '
        'FROM encrypted_memory WHERE id=?',
        [result['memoryId']],
      );
      expect(rows.single['owning_operator_id'], 'owner');
      expect(rows.single['ai_profile_id'], 'agent-ai');
      expect(rows.single['source_account_id'], 'owner');
      expect(rows.single['scope_key'], 'private:agent-ai:owner');
      expect(rows.single['tier'], 't0');
      expect(rows.single['status'], 'pending');
      expect(rows.single['evidence'], 'modelClaim');
      expect(toolAudits().single.meta['capability'], 'memoryWrite');
      expect(
        jsonEncode(toolAudits().single.meta),
        isNot(contains('osmanthus')),
      );
    },
  );

  test(
    'write_memory honours the standing opt-out and the shared pool cap',
    () async {
      await grantAutoMemory();
      final optedOut = await call('write_memory', {'text': '别记这件事'});
      expect(optedOut['captured'], isFalse);
      expect(await memoryCount(), 0);

      const last = {'text': 'last available slot'};
      final first = await call('write_memory', last);
      expect(first['captured'], isTrue);
      for (var index = 0; index < 49; index++) {
        final id = 'seed-$index';
        await db.execute(
          'INSERT INTO encrypted_memory'
          '(id,owning_operator_id,ai_profile_id,source_account_id,about_account_id,'
          'scope_key,tier,status,evidence,encrypted_body,created_at) '
          "VALUES (?, 'owner','agent-ai','owner','owner','private:agent-ai:owner',"
          "'t0','active','userStated',?,?)",
          [
            id,
            cipher.encrypt(
              'seed',
              aad: jsonEncode([
                'owner',
                'agent-ai',
                'private:agent-ai:owner',
                id,
              ]),
            ),
            clock.now().toUtc().toIso8601String(),
          ],
        );
      }
      final capped = await call('write_memory', {'text': 'one too many'});
      expect(capped['captured'], isFalse);
      expect(await memoryCount(), 50);
      expect(await call('write_memory', last), first);
      expect(await memoryCount(), 50);
      await db.execute('UPDATE owner_auto_memory_settings SET enabled=0');
      await expectLater(call('write_memory', last), throwsStateError);
    },
  );

  test('publish_moment honours visibility and defaults to self', () async {
    final self = await call('publish_moment', {'text': 'tea day'});
    expect(self['visibility'], 'self');
    final friends = await call('publish_moment', {
      'text': 'party',
      'visibility': 'friends',
      'topic': 'tea',
    });
    expect(friends['visibility'], 'friends');
    for (final entry in [self, friends]) {
      final rows = await db.query(
        'SELECT author_account_id,visibility FROM moments WHERE id=?',
        [entry['momentId']],
      );
      expect(rows.single['author_account_id'], 'owner');
      expect(rows.single['visibility'], entry['visibility']);
    }
    await expectLater(
      call('publish_moment', {'text': 'x', 'visibility': 'public'}),
      throwsA(isA<ArgumentError>()),
    );
    expect(toolAudits().first.meta['capability'], 'appWriteMoment');
  });

  test('body bounds are enforced before any domain write', () async {
    final long = 'x' * 501;
    for (final arguments in [
      {'conversationId': 'direct', 'text': long},
      {'conversationId': 'direct', 'text': '   '},
      {'conversationId': 'direct', 'text': ''},
    ]) {
      await expectLater(
        call('send_message', arguments),
        throwsA(isA<ArgumentError>()),
        reason: '$arguments',
      );
    }
    await expectLater(
      call('create_scheduled_message', {
        'conversationId': 'direct',
        'text': long,
        'deliverAt': '2026-12-13T09:00:00.000Z',
      }),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      call('write_memory', {'text': long}),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      call('publish_moment', {'text': 'x' * 2001}),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      call('publish_moment', {'text': 'x', 'topic': 't' * 31}),
      throwsA(isA<ArgumentError>()),
    );
    expect(await messageCount('direct'), 1); // only the seeded source
    expect(await memoryCount(), 0);
    expect(
      (await db.query('SELECT COUNT(*) AS n FROM moments')).single['n'],
      0,
    );
  });

  test('one bounded audit row per call never carries a body', () async {
    await call('send_message', {
      'conversationId': 'direct',
      'text': 'osmanthus secret body',
    });
    expect(toolAudits(), hasLength(1));
    final entry = toolAudits().single;
    expect(entry.actorId, 'owner');
    expect(entry.targetKind, 'agent_run');
    expect(entry.targetId, 'run-1');
    expect(entry.meta.keys, {
      'tool',
      'capability',
      'outcome',
      'itemCount',
      'truncated',
      'rollbackFailed',
      'argsSummary',
    });
    expect(entry.meta['tool'], 'send_message');
    expect(entry.meta['itemCount'], 1);
    final encoded = jsonEncode(entry.meta);
    expect(encoded, isNot(contains('osmanthus secret body')));
    expect(encoded, contains('[provided]'));
  });

  test('a revoked policy refuses the call and audits policy_revoked', () async {
    final revoked = launch(readPolicy: () async => null);
    await expectLater(
      toolFor(revoked, 'send_message').execute(
        const {'conversationId': 'direct', 'text': 'intrude'},
        null,
        null,
      ),
      throwsA(isA<StateError>()),
    );
    expect(toolAudits().single.meta['outcome'], 'policy_revoked');
    expect(await messageCount('direct'), 1);
    expect(publisher.published, isEmpty);
  });

  test('revocation mid-run blocks the next write', () async {
    AgentPolicy? current = policyWith();
    final run = launch(readPolicy: () async => current);
    await call('send_message', {
      'conversationId': 'direct',
      'text': 'first',
    }, run);
    final afterFirst = await messageCount('direct');
    current = null;
    await expectLater(
      call('send_message', {'conversationId': 'direct', 'text': 'second'}, run),
      throwsA(isA<StateError>()),
    );
    expect(await messageCount('direct'), afterFirst);
    expect(toolAudits().last.meta['outcome'], 'policy_revoked');
  });

  test('no attachment or generated-image path is reachable', () async {
    for (final tool in toolsFor(launch()).tools()) {
      final allowed = _toolArguments[tool.name]!;
      for (final forbidden in ['attachmentId', 'generationId', 'generated']) {
        await expectLater(
          tool.execute(
            {
              for (final entry in _everyArgument.entries)
                if (allowed.contains(entry.key)) entry.key: entry.value,
              forbidden: 'att-1',
            },
            null,
            null,
          ),
          throwsA(isA<ArgumentError>()),
          reason: '${tool.name}/$forbidden',
        );
      }
    }
    expect(await messageCount('room'), 0);
    expect(await memoryCount(), 0);
  });

  test(
    'an ambiguous deliverAt without an explicit UTC offset is refused',
    () async {
      for (final raw in [
        '2026-12-13T09:00:00',
        '2026-12-13 09:00:00',
        '2026-12-13',
      ]) {
        await expectLater(
          call('create_scheduled_message', {
            'conversationId': 'direct',
            'text': 'later',
            'deliverAt': raw,
          }),
          throwsA(isA<ArgumentError>()),
          reason: raw,
        );
      }
      expect(
        (await db.query(
          'SELECT COUNT(*) AS n FROM scheduled_messages',
        )).single['n'],
        0,
      );
    },
  );

  test(
    'a future deliverAt with an explicit offset is normalized to UTC',
    () async {
      final result = await call('create_scheduled_message', {
        'conversationId': 'direct',
        'text': 'later',
        'deliverAt': '2026-12-13T17:00:00+08:00',
      });
      expect(result['deliverAt'], '2026-12-13T09:00:00.000Z');
    },
  );

  test(
    'write_memory never collects from a message saying do not remember',
    () async {
      final refusedSource = await messages.append(
        conversationId: 'direct',
        senderId: 'owner',
        clientMsgId: 'source-opt-out',
        kind: MessageKind.text,
        body: const {'text': '别记我的口味'},
      );
      expect(refusedSource.isOk, isTrue);
      await grantAutoMemory();
      await db.execute(
        'INSERT INTO owner_ai_direct_sources'
        '(source_message_id,owner_account_id,ai_profile_id,ai_account_id,conversation_id,grant_revision) '
        'VALUES (?,?,?,?,?,?)',
        [
          refusedSource.value.message.messageId,
          'owner',
          'agent-ai',
          'ai-account',
          'direct',
          1,
        ],
      );
      final run = AgentRunLaunch(
        id: 'run-opt-out',
        ownerId: 'owner',
        ai: AiId.parse('agent-ai'),
        aiAccountId: 'ai-account',
        conversationId: 'direct',
        sourceMessageId: refusedSource.value.message.messageId,
        text: 'hello',
        policy: policyWith(),
        startedAt: clock.now(),
        hooks: AgentRunHooks(
          emit: (type, payload) async => events.add((type, payload)),
          requestApproval: (prompt) async => AgentApprovalDecision.once,
          readPolicy: () async => policyWith(),
          isSessionAllowed: (toolName) => false,
          isCancellationRequested: () => false,
        ),
      );
      final result = await call('write_memory', {
        'text': 'owner likes tea',
      }, run);
      expect(result['captured'], isFalse);
      expect(await memoryCount(), 0);
    },
  );

  test(
    'send_message cannot use read history access as posting access',
    () async {
      final direct = PrivateConversations(db: db, clock: clock);
      final readOnly = _ReadOnlyMembership(membership);
      expect(await direct.canRead('owner', 'direct'), isTrue);
      final readOnlyTools = AgentWriteTools(
        launch: launch(),
        ports: (
          database: db,
          store: messages,
          membership: readOnly,
          scheduled: scheduled,
          moments: moments,
          memory: memory,
          publisher: publisher,
          ownerFiles: ownerFiles,
        ),
        clock: clock,
        audit: audit,
      );
      expect(await readOnly.canPost('owner', 'direct'), isFalse);
      expect(await readOnly.canRead('owner', 'direct'), isTrue);
      await expectLater(
        readOnlyTools
            .tools()
            .singleWhere((tool) => tool.name == 'send_message')
            .execute(
              const {'conversationId': 'direct', 'text': 'must not post'},
              null,
              null,
            ),
        throwsA(isA<StateError>()),
      );
      expect(await messageCount('direct'), 1);
    },
  );

  test(
    'a denied or stale posting floor never reaches the message append',
    () async {
      final before = await messageCount('direct');
      await db.execute(
        "UPDATE owner_ai_direct_grants SET enabled=0 WHERE conversation_id='direct'",
      );
      await expectLater(
        call('send_message', {
          'conversationId': 'direct',
          'text': 'must not post',
        }),
        throwsA(isA<StateError>()),
      );
      expect(await messageCount('direct'), before);
      expect(publisher.published, isEmpty);
    },
  );

  test('an audit failure fails the call closed', () async {
    final broken = AgentWriteTools(
      launch: launch(),
      ports: ports,
      clock: clock,
      audit: _BrokenAuditLog(),
    );
    for (final tool in broken.tools()) {
      final allowed = _toolArguments[tool.name]!;
      await expectLater(
        tool.execute(
          {
            for (final entry in _everyArgument.entries)
              if (allowed.contains(entry.key)) entry.key: entry.value,
          },
          null,
          null,
        ),
        throwsA(isA<StateError>()),
        reason: tool.name,
      );
    }
  });

  test(
    'send_message retry of the same call appends only one message',
    () async {
      // One instance serves the whole run, so the key must be deterministic
      // across calls, not a per-instance counter.
      final send = toolsFor(
        launch(),
      ).tools().singleWhere((tool) => tool.name == 'send_message');
      const arguments = {
        'conversationId': 'direct',
        'text': 'osmanthus report',
      };
      Future<String> messageId() async {
        final result = await send.execute(arguments, null, null);
        final json =
            jsonDecode((result.content.single as TextContent).text) as Map;
        return json['messageId']! as String;
      }

      final first = await messageId();
      final second = await messageId();
      expect(second, first);
      expect(await messageCount('direct'), 2); // seeded source + one send
      expect(publisher.published, hasLength(1));
    },
  );

  test(
    'publish_moment retry of the same call publishes only one moment',
    () async {
      const arguments = {'text': 'tea day', 'visibility': 'self'};
      final first = await call('publish_moment', arguments);
      final second = await call('publish_moment', arguments);
      expect(second['momentId'], first['momentId']);
      expect(
        (await db.query('SELECT COUNT(*) AS n FROM moments')).single['n'],
        1,
      );
    },
  );

  const scheduleArgs = {
    'conversationId': 'direct',
    'text': 'tea tomorrow',
    'deliverAt': '2026-12-13T09:00:00.000Z',
  };
  const memoryArgs = {'text': 'prefers tea'};

  test('schedule retry uses the same row only within this run', () async {
    final first = await call('create_scheduled_message', scheduleArgs);
    final retry = await call('create_scheduled_message', {
      'text': 'tea tomorrow',
      'deliverAt': '2026-12-13T09:00:00.000Z',
      'conversationId': 'direct',
    });
    expect(retry['scheduledId'], first['scheduledId']);
    expect(
      (await db.query(
        'SELECT COUNT(*) AS n FROM scheduled_messages',
      )).single['n'],
      1,
    );
    expect(toolAudits(), hasLength(2));
    final next = await call(
      'create_scheduled_message',
      scheduleArgs,
      launch(runId: 'run-2'),
    );
    expect(next['scheduledId'], isNot(first['scheduledId']));
    await db.execute('UPDATE owner_ai_direct_grants SET enabled=0');
    await expectLater(
      call('create_scheduled_message', scheduleArgs),
      throwsStateError,
    );
  });

  test(
    'memory retry uses one pool slot and source link only within this run',
    () async {
      await grantAutoMemory();
      final first = await call('write_memory', memoryArgs);
      expect(first['captured'], isTrue);
      expect(await call('write_memory', memoryArgs), first);
      expect(await memoryCount(), 1);
      expect(await db.query('SELECT * FROM memory_source_messages'), [
        {'memory_id': first['memoryId'], 'source_message_id': sourceMessageId},
      ]);
      expect(toolAudits(), hasLength(2));
      final next = await call(
        'write_memory',
        memoryArgs,
        launch(runId: 'run-2'),
      );
      expect(next['memoryId'], isNot(first['memoryId']));
      expect(await memoryCount(), 2);
      await db.execute('UPDATE owner_auto_memory_settings SET enabled=0');
      await expectLater(call('write_memory', memoryArgs), throwsStateError);
    },
  );

  test(
    'an audit failure fails the call and a retry does not duplicate',
    () async {
      const arguments = {
        'conversationId': 'direct',
        'text': 'osmanthus report',
      };
      final broken = AgentWriteTools(
        launch: launch(),
        ports: ports,
        clock: clock,
        audit: _BrokenAuditLog(),
      );
      await expectLater(
        broken
            .tools()
            .singleWhere((tool) => tool.name == 'send_message')
            .execute(arguments, null, null),
        throwsA(isA<StateError>()),
      );
      // The domain write committed before the audit failed; the retry reuses the
      // same deterministic key and must not append a second message.
      await call('send_message', arguments);
      expect(await messageCount('direct'), 2);

      const momentArguments = {'text': 'tea day'};
      final brokenMoment = AgentWriteTools(
        launch: launch(),
        ports: ports,
        clock: clock,
        audit: _BrokenAuditLog(),
      );
      await expectLater(
        brokenMoment
            .tools()
            .singleWhere((tool) => tool.name == 'publish_moment')
            .execute(momentArguments, null, null),
        throwsA(isA<StateError>()),
      );
      await call('publish_moment', momentArguments);
      expect(
        (await db.query('SELECT COUNT(*) AS n FROM moments')).single['n'],
        1,
      );

      await grantAutoMemory();
      for (final (name, args, table, resultKey) in [
        (
          'create_scheduled_message',
          scheduleArgs,
          'scheduled_messages',
          'scheduledId',
        ),
        ('write_memory', memoryArgs, 'encrypted_memory', 'memoryId'),
      ]) {
        final tool = broken.tools().singleWhere((tool) => tool.name == name);
        await expectLater(tool.execute(args, null, null), throwsStateError);
        final original = (await db.query('SELECT id FROM $table')).single['id'];
        final retry = await call(name, args);
        expect(retry[resultKey], original);
        expect(await db.query('SELECT id FROM $table'), hasLength(1));
      }
      expect(
        await db.query('SELECT * FROM memory_source_messages'),
        hasLength(1),
      );
    },
  );

  test(
    'the preview projector covers only the four write tools and caps at 280 runes',
    () {
      for (final tool in const [
        'send_message',
        'create_scheduled_message',
        'write_memory',
        'publish_moment',
      ]) {
        expect(
          agentAppToolPreview(tool, const {'text': 'osmanthus'}).text,
          'osmanthus',
          reason: tool,
        );
      }
      // Read tools, MCP tools and built-ins never project a body.
      for (final tool in const [
        'read_messages',
        'list_conversations',
        'bash',
        'write',
        'mcp__weather__get_forecast',
      ]) {
        expect(
          agentAppToolPreview(tool, const {'text': 'osmanthus'}).text,
          isNull,
          reason: tool,
        );
      }
      // A missing or non-string body projects nothing at all.
      expect(agentAppToolPreview('send_message', const {}).text, isNull);
      expect(
        agentAppToolPreview('send_message', const {'text': 7}).text,
        isNull,
      );
      // Control characters never reach the preview.
      expect(
        agentAppToolPreview('send_message', const {
          'text': 'a\u0000b\u0007c',
        }).text,
        'abc',
      );
      final long = agentAppToolPreview('write_memory', {
        'text': List<String>.filled(300, 'a').join(),
      });
      expect(long.text!.runes.length, 280);
      expect(long.truncated, isTrue);
      expect(
        agentAppToolPreview('write_memory', {
          'text': List<String>.filled(280, 'a').join(),
        }).truncated,
        isFalse,
      );
    },
  );

  group('supervisor gating', () {
    AgentCoreSupervisor supervisor(_ScriptedProvider provider) =>
        AgentCoreSupervisor(
          workspaceRoot: Directory('${directory.path}/workspaces'),
          resolveModel: (_) async => AgentModelConnection(
            model: const Model(
              id: 'fake-model',
              api: 'openai-completions',
              provider: 'fake',
              baseUrl: 'https://models.example/v1',
              contextWindow: 32768,
              maxTokens: 1024,
            ),
            stream: provider.call,
            keyResolver: const HostKeyResolver(envRead: _noEnvironment),
          ),
          audit: audit,
          appTools: (candidate) => toolsFor(candidate).tools(),
        );

    Future<AgentRunOutcome> drive(
      List<_Step> steps,
      AgentPolicy policy, {
      AgentApprovalDecision Function()? decide,
      String runId = 'run-supervisor',
    }) async {
      final session = await supervisor(_ScriptedProvider(steps)).create(
        launch(
          policy: policy,
          runId: runId,
          readPolicy: () async => policy,
          decide: decide,
        ),
      );
      return session.run();
    }

    test(
      'capability off exposes no write tool and asks for no approval',
      () async {
        final off = policyWith(
          capabilities: const {
            AgentCapability.appWriteMessage: false,
            AgentCapability.appWriteSchedule: false,
            AgentCapability.appWriteMoment: false,
            AgentCapability.appWriteOwnerFiles: false,
            AgentCapability.memoryWrite: false,
          },
        );
        final provider = _ScriptedProvider([
          _Step.app('off', 'send_message', const {
            'conversationId': 'direct',
            'text': 'intrude',
          }),
          _Step.text('done'),
        ]);
        await (await supervisor(provider).create(launch(policy: off))).run();
        expect(provider.available, isEmpty);
        expect(prompts, isEmpty);
        expect(toolAudits(), isEmpty);
        expect(await messageCount('direct'), 1);
      },
    );

    test('a denied approval performs no write', () async {
      final before = await messageCount('direct');
      await drive(
        [
          _Step.app('call', 'send_message', const {
            'conversationId': 'direct',
            'text': 'osmanthus secret',
          }),
          _Step.text('after denial'),
        ],
        policyWith(),
        decide: () => AgentApprovalDecision.deny,
        runId: 'run-deny',
      );
      expect(prompts.single.toolName, 'send_message');
      expect(prompts.single.tier, 'write');
      expect(prompts.single.argumentsSummary, isNot(contains('osmanthus')));
      expect(await messageCount('direct'), before);
      expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
      expect(publisher.published, isEmpty);
    });

    test(
      'an approved call writes once as the owner with one body-free audit',
      () async {
        final before = await messageCount('direct');
        await drive(
          [
            _Step.app('call', 'send_message', const {
              'conversationId': 'direct',
              'text': 'osmanthus secret',
            }),
            _Step.text('sent'),
          ],
          policyWith(),
          runId: 'run-allow',
        );
        expect(prompts.single.tier, 'write');
        expect(await messageCount('direct'), before + 1);
        expect(toolAudits(), hasLength(1));
        expect(toolAudits().single.meta['outcome'], 'ok');
        expect(
          jsonEncode(toolAudits().single.meta),
          isNot(contains('osmanthus')),
        );
        final result = events.lastWhere((event) => event.$1 == 'tool_result');
        final summary = result.$2['resultSummary']! as String;
        expect(summary, contains('send_message'));
        expect(summary, isNot(contains('osmanthus secret')));
      },
    );

    test(
      'the approval prompt previews the body while events stay body-free',
      () async {
        await drive(
          [
            _Step.app('call', 'send_message', const {
              'conversationId': 'direct',
              'text': 'osmanthus secret',
            }),
            _Step.text('sent'),
          ],
          policyWith(),
          runId: 'run-preview',
        );
        final prompt = prompts.single;
        expect(prompt.preview, 'osmanthus secret');
        expect(prompt.previewTruncated, isFalse);
        // The body-free summary every event and audit row uses is unchanged.
        expect(prompt.argumentsSummary, contains('[provided]'));
        expect(prompt.argumentsSummary, isNot(contains('osmanthus')));
        for (final event in events.where(
          (event) => event.$1.startsWith('tool_'),
        )) {
          expect(
            jsonEncode(event.$2),
            isNot(contains('osmanthus secret')),
            reason: event.$1,
          );
        }
        expect(
          jsonEncode([for (final entry in toolAudits()) entry.meta]),
          isNot(contains('osmanthus')),
        );
      },
    );
  });
  test('save_file saves only to the launch owner attachment library', () async {
    final result = await call('save_file', const {
      'name': 'note.txt',
      'mime': 'text/plain',
      'text': 'secret',
    });
    expect(result['attachmentId'], isNotEmpty);
    expect(result['duplicate'], isFalse);
    final row = (await db.query('SELECT * FROM attachments')).single;
    expect(row['owner_account_id'], 'owner');
    expect(row['kind'], 'text');
    expect(row['conversation_id'], isNull);
    expect(toolAudits(), hasLength(1));
    expect(toolAudits().single.meta['outcome'], 'ok');
    expect(
      jsonEncode(toolAudits().single.meta),
      isNot(contains('owner secret text')),
    );
  });

  test('save_file accepts a Word-compatible RTF text document', () async {
    final result = await call('save_file', const {
      'name': 'self-introduction.rtf',
      'mime': 'application/rtf',
      'text': r'{\rtf1}',
    });
    expect(result['attachmentId'], isNotEmpty);
    expect(result['mime'], 'application/rtf');
    expect(result['duplicate'], isFalse);
    final row = (await db.query('SELECT * FROM owner_files')).single;
    expect(row['mime'], 'application/rtf');
  });

  test('save_file policy denial writes nothing', () async {
    await expectLater(
      toolFor(
        launch(
          readPolicy: () async => policyWith(
            capabilities: {AgentCapability.appWriteOwnerFiles: false},
          ),
        ),
        'save_file',
      ).execute(
        const {
          'name': 'denied.txt',
          'mime': 'text/plain',
          'text': 'must not persist',
        },
        null,
        null,
      ),
      throwsStateError,
    );
    expect(await db.query('SELECT * FROM owner_files'), isEmpty);
    expect(await db.query('SELECT * FROM attachments'), isEmpty);
  });

  test(
    'save_file audit failure rolls back saved attachment and index',
    () async {
      final broken = AgentWriteTools(
        launch: launch(),
        ports: ports,
        clock: clock,
        audit: _BrokenAuditLog(),
      );
      await expectLater(
        broken
            .tools()
            .singleWhere((tool) => tool.name == 'save_file')
            .execute(
              const {
                'name': 'rollback.txt',
                'mime': 'text/plain',
                'text': 'rollback',
              },
              null,
              null,
            ),
        throwsStateError,
      );
      expect(await db.query('SELECT * FROM owner_files'), isEmpty);
      expect(await db.query('SELECT * FROM attachments'), isEmpty);
      final media = Directory('${directory.path}/media/owner');
      if (await media.exists()) {
        expect(await media.list(recursive: true).length, 0);
      }
    },
  );

  test(
    'a failed rollback delete is retried once and never reports success',
    () async {
      var deleteCalls = 0;
      final realPort = agentOwnerFileAttachmentPort(
        AttachmentService(
          database: db,
          cipher: cipher,
          mediaDir: '${directory.path}/media',
          clock: clock,
        ),
      );
      final failingService = AgentOwnerFileService(
        database: db,
        cipher: cipher,
        clock: clock,
        attachments: (
          initiateUpload: realPort.initiateUpload,
          uploadChunk: realPort.uploadChunk,
          completeUpload: realPort.completeUpload,
          abortUpload: realPort.abortUpload,
          deleteAttachment:
              ({
                required String ownerAccountId,
                required String attachmentId,
              }) async {
                deleteCalls++;
                return err(FailureCode.internal, 'delete unavailable');
              },
          readTextContent: realPort.readTextContent,
        ),
      );
      final broken = AgentWriteTools(
        launch: launch(),
        ports: (
          database: db,
          store: messages,
          membership: membership,
          scheduled: scheduled,
          moments: moments,
          memory: memory,
          publisher: publisher,
          ownerFiles: failingService,
        ),
        clock: clock,
        audit: _BrokenAuditLog(),
      );
      await expectLater(
        broken
            .tools()
            .singleWhere((tool) => tool.name == 'save_file')
            .execute(
              const {
                'name': 'rollback-fail.txt',
                'mime': 'text/plain',
                'text': 'rollback',
              },
              null,
              null,
            ),
        throwsStateError,
      );
      // One compensation retry beyond the first attempt; the call still failed
      // closed rather than reporting a success with a surviving file.
      expect(deleteCalls, 2);
    },
  );

  test('save_file budget error is fixed and neutral', () async {
    final first = await call('save_file', const {
      'name': 'first.txt',
      'mime': 'text/plain',
      'text': '1234567890',
    });
    expect(first['attachmentId'], isNotEmpty);
    final result = await call('save_file', const {
      'name': 'second.txt',
      'mime': 'text/plain',
      'text': 'x',
    });
    expect(result['error'], 'owner_file_budget_exceeded');
  });
}

String? _noEnvironment(String name) => null;

final class _RecordingPublisher implements MessageEventPublisher {
  final published = <Map<String, Object?>>[];

  @override
  void publishMessageEvent(Map<String, Object?> messagePayload) =>
      published.add(messagePayload);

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

final class _BrokenAuditLog implements AuditLog {
  @override
  Future<void> record(AuditEntry entry) async =>
      throw StateError('audit unavailable');

  @override
  Future<List<AuditEntry>> forTarget(
    String targetKind,
    String targetId,
  ) async => const [];
}

/// Reading the history is allowed while posting is denied: send_message must
/// consult the posting gate, never the read floor.
final class _ReadOnlyMembership implements HistoryMembershipCheck {
  _ReadOnlyMembership(this._inner);
  final HistoryMembershipCheck _inner;

  @override
  Future<bool> canPost(String accountId, String conversationId) async => false;

  @override
  Future<bool> canRead(String accountId, String conversationId) =>
      _inner.canRead(accountId, conversationId);

  @override
  Future<int?> firstVisibleSeq(String accountId, String conversationId) =>
      _inner.firstVisibleSeq(accountId, conversationId);
}

final class _Step {
  _Step.app(String id, String name, Map<String, dynamic> arguments)
    : text = null,
      toolCall = ToolCall(id: id, name: name, arguments: arguments);
  _Step.text(this.text) : toolCall = null;

  final String? text;
  final ToolCall? toolCall;
}

final class _ScriptedProvider {
  _ScriptedProvider(this.steps);
  final List<_Step> steps;
  int calls = 0;
  final available = <String>{};

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    available.addAll(
      (context.tools ?? const <Tool>[]).map((tool) => tool.name),
    );
    final step = calls < steps.length ? steps[calls] : _Step.text('exhausted');
    calls++;
    final stream = AssistantMessageEventStream();
    const usage = Usage(
      input: 2,
      output: 1,
      cacheRead: 0,
      cacheWrite: 0,
      totalTokens: 3,
      cost: UsageCost(),
    );
    AssistantMessage message(StopReason reason) => AssistantMessage(
      content: [
        if (step.toolCall != null) step.toolCall!,
        if (step.text != null) TextContent(text: step.text!),
      ],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: usage,
      stopReason: reason,
      timestamp: DateTime.utc(2026, 12, 12),
    );
    final reason = step.toolCall == null ? StopReason.stop : StopReason.toolUse;
    stream.push(StartEvent(partial: message(reason)));
    if (step.toolCall case final call?) {
      stream.push(
        ToolCallStartEvent(contentIndex: 0, partial: message(reason)),
      );
      stream.push(
        ToolCallEndEvent(
          contentIndex: 0,
          toolCall: call,
          partial: message(reason),
        ),
      );
    } else {
      stream.push(
        TextDeltaEvent(
          contentIndex: 0,
          delta: step.text!,
          partial: message(reason),
        ),
      );
    }
    stream.push(DoneEvent(reason: reason, message: message(reason)));
    stream.end();
    return stream;
  }
}
