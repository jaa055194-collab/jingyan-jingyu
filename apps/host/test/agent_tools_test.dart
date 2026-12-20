import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/agent/agent_app_tools.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

void main() {
  late Directory directory;
  late Directory workspace;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late PrivateConversations direct;
  late ConversationService groups;
  late CombinedMembership membership;
  late AccountsDomain accounts;
  late SqliteAgentPolicyStore policies;
  late InMemoryAuditLog audit;
  late AgentPolicy policy;
  late List<(String, Map<String, Object?>)> events;

  final aiA = AiId.parse('ai-profile-a');
  final aiB = AiId.parse('ai-profile-b');

  Future<void> say(
    String conversation,
    String sender,
    String clientId,
    String text,
  ) async {
    final result = await messages.append(
      conversationId: conversation,
      senderId: sender,
      clientMsgId: clientId,
      kind: MessageKind.text,
      body: {'text': text},
    );
    expect(result.isOk, isTrue, reason: 'seed message $clientId');
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-tools-');
    workspace = await Directory.systemTemp.createTemp('agent-tools-run-');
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
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 11, 12));
    messages = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    direct = PrivateConversations(db: database, clock: clock);
    groups = ConversationService(
      database: database,
      clock: clock,
      headSeq: messages.headSeqInTransaction,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    membership = CombinedMembership(
      db: database,
      group: groups,
      direct: direct,
      groupHistoryInTransaction: groups.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction: groups.firstVisibleSeqInTransaction,
    );
    accounts = AccountsDomain(
      store: SqlAccountsStore(database),
      clock: clock,
      hasher: _FastHasher(),
    );
    policies = SqliteAgentPolicyStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    audit = InMemoryAuditLog(clock: clock);
    events = [];
    policy = AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
      capabilities: const {
        AgentCapability.appReadConversations: true,
        AgentCapability.appReadMessages: true,
        AgentCapability.appReadGroups: true,
        AgentCapability.appReadProfile: true,
      },
    );

    // Two owners, each with their own AI, private conversation and group.
    await database.execute(
      "INSERT INTO account VALUES ('owner-a', 'Owner A', 'human', 0, 0, 'hash', 0, 0)",
    );
    await database.execute(
      "INSERT INTO account VALUES ('owner-b', 'Owner B', 'human', 0, 0, 'hash', 0, 0)",
    );
    await database.execute(
      "INSERT INTO account VALUES ('ai-a', 'AI A', 'ai', 0, 0, NULL, 0, 0)",
    );
    await database.execute(
      "INSERT INTO account VALUES ('ai-b', 'AI B', 'ai', 0, 0, NULL, 0, 0)",
    );
    await database.execute("INSERT INTO ai_operator VALUES ('ai-a', 'owner-a')");
    await database.execute("INSERT INTO ai_operator VALUES ('ai-b', 'owner-b')");
    await database.execute("INSERT INTO ai_profile VALUES ('ai-profile-a', 'ai-a')");
    await database.execute("INSERT INTO ai_profile VALUES ('ai-profile-b', 'ai-b')");
    await database.execute(
      "INSERT INTO direct_conversations VALUES ('conv-a', 'ai-a', 'owner-a', 0)",
    );
    await database.execute(
      "INSERT INTO direct_conversations VALUES ('conv-b', 'ai-b', 'owner-b', 0)",
    );
    await database.execute(
      "INSERT INTO owner_ai_direct_grants VALUES ('owner-a','ai-profile-a','ai-a','conv-a',1,1,0)",
    );
    await database.execute(
      "INSERT INTO owner_ai_direct_grants VALUES ('owner-b','ai-profile-b','ai-b','conv-b',1,1,0)",
    );
    await database.execute(
      "INSERT INTO social_conversations VALUES ('group-a', 'owner-a', 'Group A', 'all', 0)",
    );
    await database.execute(
      "INSERT INTO social_members VALUES ('group-a', 'owner-a', 0, 1)",
    );
    await database.execute(
      "INSERT INTO social_members VALUES ('group-a', 'ai-a', 0, 1)",
    );
    await database.execute(
      "INSERT INTO social_conversations VALUES ('group-b', 'owner-b', 'Group B', 'all', 0)",
    );
    await database.execute(
      "INSERT INTO social_members VALUES ('group-b', 'owner-b', 0, 1)",
    );
    await say('conv-b', 'owner-b', 'b1', 'owner-b-private-message');
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
    if (await workspace.exists()) await workspace.delete(recursive: true);
  });

  Future<AgentPolicy?> readPolicy() async =>
      policy.enabled && policy.scenarios[AgentScenario.privateChat] == true
      ? policy
      : null;

  AgentRunLaunch launch({
    String ownerId = 'owner-a',
    String runId = 'run-a',
    Future<AgentPolicy?> Function()? readPolicyOverride,
  }) => AgentRunLaunch(
    id: runId,
    ownerId: ownerId,
    ai: ownerId == 'owner-a' ? aiA : aiB,
    aiAccountId: ownerId == 'owner-a' ? 'ai-a' : 'ai-b',
    conversationId: ownerId == 'owner-a' ? 'conv-a' : 'conv-b',
    sourceMessageId: 'source-message',
    text: 'run the app tools',
    policy: policy,
    startedAt: clock.now(),
    hooks: AgentRunHooks(
      emit: (type, payload) async => events.add((type, payload)),
      requestApproval: (prompt) async => AgentApprovalDecision.once,
      readPolicy: readPolicyOverride ?? readPolicy,
      isSessionAllowed: (_) => false,
      isCancellationRequested: () => false,
    ),
  );

  AgentAppTools toolsFor(AgentRunLaunch run) => AgentAppTools(
    launch: run,
    direct: direct,
    groups: groups,
    membership: membership,
    messages: messages,
    accounts: accounts,
    clock: clock,
    audit: audit,
  );

  Future<Map<String, Object?>> call(
    AgentAppTools tools,
    String name, [
    Map<String, dynamic> arguments = const {},
  ]) async {
    final tool = tools.tools().singleWhere((candidate) => candidate.name == name);
    final result = await tool.execute(arguments, null, null);
    final text = (result.content.single as TextContent).text;
    return (jsonDecode(text) as Map<String, dynamic>).cast<String, Object?>();
  }

  List<AuditEntry> toolAudits() => [
    for (final entry in audit.entries)
      if (entry.action == 'agent.app_tool.call') entry,
  ];

  test('the four app tools match the shared 17+1 definitions', () {
    final tools = toolsFor(launch()).tools();
    expect(tools.map((tool) => tool.name).toSet(), {
      listConversationsTool,
      readMessagesTool,
      listGroupsTool,
      getOwnProfileTool,
    });
    for (final tool in tools) {
      final definition = jingyuToolDefinition(tool.name)!;
      expect(tool.description, definition.description, reason: tool.name);
      expect(tool.parameters, equals(definition.inputSchema), reason: tool.name);
      expect(tool.tier, ApprovalTier.exec, reason: tool.name);
      expect(definition.requiresApproval, isFalse, reason: tool.name);
      expect(agentAppToolCapability(tool.name)?.name, definition.capability);
    }
    expect(agentAppToolCapability(createDocumentTool)?.name, 'appWriteDocuments');
  });

  group('additive policy capabilities', () {
    test('default off, legacy payloads parse, unknown keys rejected', () {
      final defaults = AgentPolicy.defaults();
      for (final capability in additiveAgentCapabilities) {
        expect(defaults.capabilities[capability], isFalse);
      }
      final full = defaults.toJson();
      final legacy = <String, Object?>{
        ...full,
        'capabilities': {
          for (final entry in (full['capabilities']! as Map).entries)
            if (!additiveAgentCapabilities.any(
              (capability) => capability.name == entry.key,
            ))
              entry.key: entry.value,
        },
      };
      final parsed = AgentPolicy.parse(legacy);
      for (final capability in additiveAgentCapabilities) {
        expect(parsed.capabilities[capability], isFalse);
      }
      expect(parsed.capabilities[AgentCapability.shell], isTrue);
      expect(
        () => AgentPolicy.parse({
          ...full,
          'capabilities': {...full['capabilities']! as Map, 'unknown': false},
        }),
        throwsFormatException,
      );
      expect(
        () => AgentPolicy.parse({
          ...full,
          'capabilities': {'shell': true},
        }),
        throwsFormatException,
      );
      // The v1 HTTP projection is exactly the closed shape the shipped
      // Android switch centre parses.
      final wire = defaults.toWireJson();
      expect(wire.keys, {
        'version',
        'revision',
        'enabled',
        'scenarios',
        'capabilities',
        'toolGrants',
        'budgets',
      });
      expect((wire['capabilities']! as Map).keys, {
        'planning',
        'subagents',
        'skills',
        'memoryRead',
        'memoryWrite',
        'fileRead',
        'fileWrite',
        'shell',
        'web',
        'appRead',
        'appWrite',
        'externalMcp',
      });
      // The v1 wire projection omits optional write capabilities, so parsing
      // it cannot recover the new appWriteOwnerFiles default.
      expect(
        AgentPolicy.parse(wire).toJson(),
        {
          ...full,
          'capabilities': {
            ...(full['capabilities']! as Map<String, Object?>),
            'appWriteOwnerFiles': false,
          },
        },
      );
    });

    test('new owner reads persist privately without expanding v1', () async {
      const gates = {
        'search_messages': 'appReadSearch',
        'list_favorites': 'appReadFavorites',
        'list_scheduled_messages': 'appReadSchedule',
        'list_moments': 'appReadMoments',
        'read_persona': 'appReadPersona',
        'read_memory': 'memoryRead',
      };
      final wire = policy.toWireJson();
      final legacy = AgentPolicy.parse(wire);
      for (final entry in gates.entries) {
        expect(toolAvailabilityIdOf(entry.key), isNull, reason: entry.key);
        final capability = agentAppToolCapability(entry.key);
        expect(capability?.name, entry.value, reason: entry.key);
        expect(legacy.capabilityEnabled(capability!), isFalse);
      }
      final armed = policy.copyWith(capabilities: {
        for (final name in gates.values)
          if (name != 'memoryRead') AgentCapability.values.byName(name): true,
      });
      expect(armed.toWireJson(), wire);
      final saved = await policies.write(
        ownerId: 'owner-a', ai: aiA, expectedRevision: 0, policy: armed,
      );
      expect(saved.isOk, isTrue);
      final loaded = await policies.read(ownerId: 'owner-a', ai: aiA);
      expect(loaded.value.capabilities, armed.capabilities);
    });

    test('store round trip persists additive capabilities encrypted', () async {
      final written = await policies.write(
        ownerId: 'owner-a',
        ai: aiA,
        expectedRevision: 0,
        policy: policy,
      );
      expect(written.isOk, isTrue);
      expect(written.value.revision, 1);
      final read = await policies.read(ownerId: 'owner-a', ai: aiA);
      expect(read.value.capabilities[AgentCapability.appReadConversations], isTrue);
      expect(read.value.capabilities[AgentCapability.appReadMessages], isTrue);
      expect(read.value.capabilities[AgentCapability.appReadGroups], isTrue);
      expect(read.value.capabilities[AgentCapability.appReadProfile], isTrue);
      final rows = await database.query('SELECT payload FROM agent_policies');
      expect(rows.single['payload'], isNot(contains('appReadConversations')));
    });

    test('pre-P2 encrypted payload still reads with app tools disabled', () async {
      final legacy = <String, Object?>{
        ...AgentPolicy.defaults()
            .copyWith(
              enabled: true,
              scenarios: const {AgentScenario.privateChat: true},
            )
            .toWireJson(),
        'revision': 1,
      };
      await database.execute(
        'INSERT INTO agent_policies(owner_id,ai_id,revision,schema_version,payload,updated_at) '
        'VALUES (?,?,?,1,?,?)',
        [
          'owner-a',
          'ai-profile-a',
          1,
          cipher.encrypt(
            jsonEncode(legacy),
            aad: 'agent_policy:owner-a:ai-profile-a',
          ),
          clock.now().toUtc().toIso8601String(),
        ],
      );
      final read = await policies.read(ownerId: 'owner-a', ai: aiA);
      expect(read.isOk, isTrue);
      expect(read.value.enabled, isTrue);
      expect(read.value.capabilities[AgentCapability.appReadConversations], isFalse);
    });
  });

  group('owner scoping', () {
    test('list_conversations returns only the caller\'s conversations', () async {
      final own = await call(toolsFor(launch()), listConversationsTool);
      expect(own['count'], 1);
      final items = own['conversations']! as List;
      expect(items.single['conversationId'], 'conv-a');
      expect(items.single['peerAccountId'], 'ai-a');
      expect(items.single.keys, {
        'conversationId',
        'kind',
        'peerAccountId',
        'createdAt',
        'updatedAt',
      });
      final other = await call(
        toolsFor(launch(ownerId: 'owner-b', runId: 'run-b')),
        listConversationsTool,
      );
      expect((other['conversations']! as List).single['conversationId'], 'conv-b');
      // A model-supplied owner id is ignored: the launch owner always wins.
      final forged = await call(toolsFor(launch()), listConversationsTool, {
        'ownerId': 'owner-b',
        'accountId': 'owner-b',
      });
      expect((forged['conversations']! as List).single['conversationId'], 'conv-a');
    });

    test('list_groups returns only the caller\'s groups with member counts', () async {
      final own = await call(toolsFor(launch()), listGroupsTool);
      final items = own['groups']! as List;
      expect(items.single['conversationId'], 'group-a');
      expect(items.single['name'], 'Group A');
      expect(items.single['memberCount'], 2);
      expect(items.single['isOwner'], isTrue);
      final other = await call(
        toolsFor(launch(ownerId: 'owner-b', runId: 'run-b')),
        listGroupsTool,
      );
      expect((other['groups']! as List).single['conversationId'], 'group-b');
      expect((other['groups']! as List).single['memberCount'], 1);
    });

    test('get_own_profile returns only the caller\'s own public fields', () async {
      final own = await call(toolsFor(launch()), getOwnProfileTool);
      expect(own, {
        'accountId': 'owner-a',
        'displayName': 'Owner A',
        'kind': 'human',
        'isAdmin': false,
      });
      final other = await call(
        toolsFor(launch(ownerId: 'owner-b', runId: 'run-b')),
        getOwnProfileTool,
      );
      expect(other['accountId'], 'owner-b');
      expect(other['displayName'], 'Owner B');
    });

    test('read_messages never returns another owner\'s conversation', () async {
      await say('conv-a', 'owner-a', 'a1', 'owner-a-message');
      final own = await call(toolsFor(launch()), readMessagesTool, {
        'conversationId': 'conv-a',
      });
      final items = own['messages']! as List;
      expect(items.single['text'], 'owner-a-message');
      expect(items.single['senderId'], 'owner-a');
      expect(
        () => call(toolsFor(launch()), readMessagesTool, {
          'conversationId': 'conv-b',
        }),
        throwsStateError,
      );
      expect(
        () => call(
          toolsFor(launch(ownerId: 'owner-b', runId: 'run-b')),
          readMessagesTool,
          {'conversationId': 'conv-a'},
        ),
        throwsStateError,
      );
      // Even a forged owner argument cannot re-scope the query.
      final forged = await call(toolsFor(launch()), readMessagesTool, {
        'conversationId': 'conv-a',
        'ownerId': 'owner-b',
      });
      expect((forged['messages']! as List).single['text'], 'owner-a-message');
      expect(toolAudits().map((entry) => entry.meta['outcome']), [
        'ok',
        'not_visible',
        'not_visible',
        'ok',
      ]);
    });
  });

  group('windows and caps', () {
    test('read_messages is newest-first with default 10 and hard cap 20', () async {
      for (var index = 1; index <= 12; index++) {
        await say('conv-a', 'owner-a', 'a$index', 'message-$index');
      }
      final page = await call(toolsFor(launch()), readMessagesTool, {
        'conversationId': 'conv-a',
      });
      final items = page['messages']! as List;
      expect(items, hasLength(10));
      expect(items.first['seq'], 12);
      expect(items.last['seq'], 3);
      expect(items.first['text'], 'message-12');
      expect(page['hasMore'], isTrue);
      final small = await call(toolsFor(launch()), readMessagesTool, {
        'conversationId': 'conv-a',
        'limit': 3,
      });
      expect(
        (small['messages']! as List).map((item) => item['seq']),
        [12, 11, 10],
      );
      expect(
        () => call(toolsFor(launch()), readMessagesTool, {
          'conversationId': 'conv-a',
          'limit': 21,
        }),
        throwsArgumentError,
      );
      expect(
        () => call(toolsFor(launch()), readMessagesTool, {
          'conversationId': 'conv-a',
          'limit': 0,
        }),
        throwsArgumentError,
      );
      expect(
        () => call(toolsFor(launch()), readMessagesTool, {
          'conversationId': 'not a valid id',
        }),
        throwsArgumentError,
      );
    });

    test('bodies are capped and non-text content carries no body', () async {
      final long = 'x' * 1200;
      await say('conv-a', 'owner-a', 'long', long);
      await messages.append(
        conversationId: 'conv-a',
        senderId: 'ai-a',
        clientMsgId: 'image',
        kind: MessageKind.image,
        body: const {'attachmentId': 'attachment-1'},
      );
      await messages.append(
        conversationId: 'conv-a',
        senderId: 'ai-a',
        clientMsgId: 'flash',
        kind: MessageKind.flash,
        body: const {'attachmentId': 'attachment-2'},
      );
      await say('conv-a', 'owner-a', 'recalled', 'recalled-message');
      await messages.recall(
        conversationId: 'conv-a',
        messageId: (await messages.since(
          conversationId: 'conv-a',
          afterSeq: 0,
        )).value.messages.last.messageId,
        senderId: 'owner-a',
      );
      final page = await call(toolsFor(launch()), readMessagesTool, {
        'conversationId': 'conv-a',
        'limit': 4,
      });
      final items = page['messages']! as List;
      expect(items[0]['recalled'], isTrue);
      expect(items[0].containsKey('text'), isFalse);
      expect(items[1]['kind'], 'flash');
      expect(items[1].containsKey('text'), isFalse);
      expect(items[2]['kind'], 'image');
      expect(items[2].containsKey('text'), isFalse);
      expect(items[3]['text'], hasLength(500));
      expect(items[3]['textTruncated'], isTrue);
    });

    test('list_conversations caps at 20 items and reports truncation', () async {
      for (var index = 1; index <= 25; index++) {
        await database.execute(
          "INSERT INTO account VALUES ('peer-$index', 'Peer $index', 'human', 0, 0, 'hash', 0, 0)",
        );
        await database.execute(
          "INSERT INTO direct_conversations VALUES ('conv-extra-$index', 'owner-a', 'peer-$index', $index)",
        );
      }
      final page = await call(toolsFor(launch()), listConversationsTool);
      final items = page['conversations']! as List;
      expect(items, hasLength(20));
      expect(page['truncated'], isTrue);
      expect(page['count'], 20);
      expect(
        items.every((item) => item['conversationId'] != 'conv-b'),
        isTrue,
      );
      final other = await call(
        toolsFor(launch(ownerId: 'owner-b', runId: 'run-b')),
        listConversationsTool,
      );
      expect(other['count'], 1);
      expect(other['truncated'], isFalse);
    });
  });

  group('policy enforcement and audit', () {
    test('revocation mid-run blocks the next call and audits both', () async {
      Future<AgentPolicy?> fresh() async {
        final result = await policies.read(ownerId: 'owner-a', ai: aiA);
        if (result.isErr ||
            !result.value.enabled ||
            result.value.scenarios[AgentScenario.privateChat] != true) {
          return null;
        }
        return result.value;
      }

      final enabled = await policies.write(
        ownerId: 'owner-a',
        ai: aiA,
        expectedRevision: 0,
        policy: policy,
      );
      expect(enabled.isOk, isTrue);
      final tools = toolsFor(launch(readPolicyOverride: fresh));
      final first = await call(tools, listConversationsTool);
      expect(first['count'], 1);
      final revoked = await policies.write(
        ownerId: 'owner-a',
        ai: aiA,
        expectedRevision: 1,
        policy: policy.copyWith(
          capabilities: const {AgentCapability.appReadConversations: false},
        ),
      );
      expect(revoked.isOk, isTrue);
      await expectLater(
        () => call(tools, listConversationsTool),
        throwsStateError,
      );
      // The other families are independently gated and still work.
      final profile = await call(tools, getOwnProfileTool);
      expect(profile['accountId'], 'owner-a');
      expect(toolAudits().map((entry) => entry.meta['outcome']), [
        'ok',
        'policy_revoked',
        'ok',
      ]);
      // Master switch off has the same effect on the very next call.
      await policies.write(
        ownerId: 'owner-a',
        ai: aiA,
        expectedRevision: 2,
        policy: policy.copyWith(enabled: false),
      );
      await expectLater(
        () => call(tools, getOwnProfileTool),
        throwsStateError,
      );
      expect(toolAudits().last.meta['outcome'], 'policy_revoked');
    });

    test('one bounded audit entry per call without message bodies', () async {
      await say('conv-a', 'owner-a', 'a1', 'private-body-marker');
      final page = await call(toolsFor(launch()), readMessagesTool, {
        'conversationId': 'conv-a',
        'limit': 5,
      });
      expect((page['messages']! as List).single['text'], 'private-body-marker');
      final entries = toolAudits();
      expect(entries, hasLength(1));
      final meta = entries.single.meta;
      expect(meta['tool'], 'read_messages');
      expect(meta['capability'], 'appReadMessages');
      expect(meta['outcome'], 'ok');
      expect(meta['itemCount'], 1);
      expect(meta['argsSummary'], contains('conv-a'));
      expect(meta['argsSummary'], isNot(contains('private-body-marker')));
      expect(jsonEncode(meta).length, lessThan(400));
      expect(entries.single.actorId, 'owner-a');
      expect(entries.single.targetKind, 'agent_run');
      expect(entries.single.targetId, 'run-a');
    });
  });

  group('harness stack with a scripted provider', () {
    AgentCoreSupervisor supervisor(_ScriptedProvider provider) =>
        AgentCoreSupervisor(
          workspaceRoot: workspace,
          resolveModel: (run) async => AgentModelConnection(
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
          appTools: (run) => toolsFor(run).tools(),
        );

    test('default-off capabilities expose no app tools to the model', () async {
      policy = policy.copyWith(
        capabilities: const {
          AgentCapability.appReadConversations: false,
          AgentCapability.appReadMessages: false,
          AgentCapability.appReadGroups: false,
          AgentCapability.appReadProfile: false,
        },
      );
      final provider = _ScriptedProvider([_Step.text('no tools')]);
      final session = await supervisor(provider).create(launch());
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.completed);
      final offered = provider.offeredTools.single;
      expect(offered, contains('bash'));
      for (final name in const [
        listConversationsTool,
        readMessagesTool,
        listGroupsTool,
        getOwnProfileTool,
      ]) {
        expect(offered, isNot(contains(name)));
      }
      expect(toolAudits(), isEmpty);
    });

    test('enabled capabilities expose exactly those tools and run them', () async {
      policy = policy.copyWith(
        capabilities: const {
          AgentCapability.appReadGroups: false,
          AgentCapability.appReadProfile: false,
        },
      );
      await say('conv-a', 'owner-a', 'a1', 'harness-body-marker');
      final provider = _ScriptedProvider([
        _Step.tool('call-1', listConversationsTool),
        _Step.tool('call-2', readMessagesTool, const {
          'conversationId': 'conv-a',
          'limit': 5,
        }),
        _Step.text('finished'),
      ]);
      final session = await supervisor(provider).create(launch());
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.completed);
      expect(outcome.answer, 'finished');
      final offered = provider.offeredTools.first;
      expect(offered, containsAll([listConversationsTool, readMessagesTool]));
      expect(offered, isNot(contains(listGroupsTool)));
      expect(offered, isNot(contains(getOwnProfileTool)));
      // Both results really reached the model, scoped to the caller only.
      final results = provider.toolResults.values.toList();
      expect(results, hasLength(2));
      expect(results[0].$1, listConversationsTool);
      expect(results[0].$2, contains('"conversationId":"conv-a"'));
      expect(results[0].$2, isNot(contains('conv-b')));
      expect(results[1].$1, readMessagesTool);
      expect(results[1].$2, contains('harness-body-marker'));
      expect(results[1].$2, isNot(contains('owner-b-private-message')));
      expect(toolAudits(), hasLength(2));
      // Run events and their audit rows stay body-free for app tools.
      final summaries = [
        for (final event in events)
          if (event.$1 == 'tool_result') event.$2['resultSummary'] as String,
      ];
      expect(summaries, hasLength(2));
      for (final summary in summaries) {
        expect(summary, isNot(contains('harness-body-marker')));
        expect(summary, isNot(contains('conv-b')));
        expect(summary.length, lessThan(200));
      }
      final running = [
        for (final event in events)
          if (event.$1 == 'tool_running') event.$2['argumentsSummary'] as String,
      ];
      expect(running[1], contains('conv-a'));
      expect(running[1], isNot(contains('harness-body-marker')));
    });

    test('revocation after approval blocks the next app tool call', () async {
      final provider = _ScriptedProvider([
        _Step.tool('call-1', listConversationsTool),
        _Step.tool('call-2', listConversationsTool),
        _Step.text('after revocation'),
      ]);
      var calls = 0;
      final run = launch();
      final revokedRun = AgentRunLaunch(
        id: run.id,
        ownerId: run.ownerId,
        ai: run.ai,
        aiAccountId: run.aiAccountId,
        conversationId: run.conversationId,
        sourceMessageId: run.sourceMessageId,
        text: run.text,
        policy: run.policy,
        startedAt: run.startedAt,
        hooks: AgentRunHooks(
          emit: run.hooks.emit,
          requestApproval: (prompt) async {
            calls++;
            if (calls == 2) policy = policy.copyWith(enabled: false);
            return AgentApprovalDecision.once;
          },
          readPolicy: run.hooks.readPolicy,
          isSessionAllowed: run.hooks.isSessionAllowed,
          isCancellationRequested: run.hooks.isCancellationRequested,
        ),
      );
      final session = await supervisor(provider).create(revokedRun);
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.failed);
      expect(outcome.errorCode, 'policy_revoked');
      expect(toolAudits(), hasLength(1));
      expect(
        events.where((event) => event.$1 == 'tool_running'),
        hasLength(1),
      );
    });
  });
}

String? _noEnvironment(String name) => null;

final class _Step {
  _Step.tool(String id, String name, [Map<String, dynamic> arguments = const {}])
    : id = id,
      toolCall = ToolCall(id: id, name: name, arguments: arguments),
      text = null;
  _Step.text(this.text) : id = null, toolCall = null;

  final String? id;
  final ToolCall? toolCall;
  final String? text;
}

final class _ScriptedProvider {
  _ScriptedProvider(this.steps);
  final List<_Step> steps;
  int calls = 0;
  final List<Set<String>> offeredTools = [];

  /// Latest result per tool call id, in first-seen order.
  final Map<String, (String, String)> toolResults = {};

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    offeredTools.add({
      for (final tool in context.tools ?? const <Tool>[]) tool.name,
    });
    for (final message in context.messages) {
      if (message is ToolResultMessage) {
        toolResults[message.toolCallId] = (
          message.toolName,
          [
            for (final block in message.content)
              if (block is TextContent) block.text,
          ].join(),
        );
      }
    }
    final step = steps[calls++];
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
      timestamp: DateTime.utc(2026, 12, 11),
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
