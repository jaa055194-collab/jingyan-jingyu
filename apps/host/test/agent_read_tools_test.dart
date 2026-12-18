import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/agent/agent_app_tools.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/agent/agent_owner_files.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_schedules.dart';
import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_log.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_ports.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_service.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_types.dart';
import 'package:jingyu_host/src/ai/memory/memory_store.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_authorization.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/composition/agent_modules.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/composition/agent_read_tools.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/favorites.dart';
import 'package:jingyu_host/src/messages/scheduled.dart';
import 'package:jingyu_host/src/messages/search.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// Documented model arguments per tool. Anything else is refused before a
/// domain service is touched.
const _toolArguments = <String, Set<String>>{
  'search_messages': {'query', 'limit'},
  'list_favorites': {'query', 'limit'},
  'list_scheduled_messages': {'scheduledId'},
  'list_moments': {'afterSeq', 'limit', 'topic', 'momentId'},
  'read_memory': {'query', 'limit'},
  'read_persona': <String>{},
  'list_files': {'limit'},
  'read_file': {'attachmentId'},
};

/// Identity the model must never be able to supply.
const _identityArguments = <String, Object?>{
  'ownerId': 'other',
  'ownerAccountId': 'other',
  'aiId': 'agent-ai',
  'aiAccountId': 'ai-account',
  'actorAccountId': 'ai-account',
  'accountId': 'other',
  'viewerAccountId': 'ai-account',
  'senderId': 'friend',
  'conversationId': 'foreign',
};

const _everyArgument = <String, Object?>{
  'query': 'osmanthus',
  'limit': 5,
  'afterSeq': 0,
  'topic': 'tea',
  'scheduledId': 'sched-friend',
  'momentId': 'moment-1',
};

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late FavoritesService favorites;
  late CombinedMembership membership;
  late AgentOwnerFileService ownerFiles;
  late AgentReadToolPorts ports;
  late BlindIndexService blind;
  late MemoryEmbeddingStore embeddings;
  late InMemoryAuditLog audit;
  late List<(String, Map<String, Object?>)> events;
  late List<AgentApprovalPrompt> prompts;
  late String ownerFavoriteId;
  late String friendMomentId;
  late String plainMomentId;
  late String ownerSelfMomentId;
  late String otherSelfMomentId;
  late String friendScheduledId;
  late String longBody;
  late List<String> roomMessageIds;

  AgentMemoryRecall agentRecall({
    RecallPurposeAuthorizer? authorizer,
    RecallGrantVerifier? grantVerifier,
  }) => composeAgentMemoryRecall(
    database: db,
    clock: clock,
    service: MemoryRecallService(
      database: db,
      cipher: cipher,
      tokenizer: BlindIndexService.tokensFor,
      tokenHasher: blind.tokenHmacs,
      embeddings: embeddings,
      embedder: (_) async => null,
      grantVerifier: grantVerifier ?? agentRecallGrantVerifier,
      authorizer: authorizer ?? allowRecallPurpose,
      log: MemoryRecallLog(database: db, clock: clock),
    ),
  );

  AgentReadToolPorts portsWith(AgentMemoryRecall recall) => (
    database: ports.database,
    cipher: ports.cipher,
    messages: ports.messages,
    search: ports.search,
    favorites: ports.favorites,
    scheduled: ports.scheduled,
    moments: ports.moments,
    membership: ports.membership,
    memory: ports.memory,
    recall: recall,
    ownerFiles: ports.ownerFiles,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-read-tools-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 12, 9));
    audit = InMemoryAuditLog(clock: clock);
    events = [];
    prompts = [];
    messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    blind = BlindIndexService(database: db, cipher: cipher);
    embeddings = MemoryEmbeddingStore(
      database: db,
      cipher: cipher,
      modelKey: 'kurolace:test:4:v1',
      clock: clock,
    );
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
    favorites = FavoritesService(database: db, cipher: cipher, clock: clock);
    final scheduled = ScheduledMessageService(
      database: db,
      cipher: cipher,
      store: messages,
      historyAccess: membership.firstVisibleSeqInTransaction,
      clock: clock,
    );
    final moments = MomentService(
      database: db,
      cipher: cipher,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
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

    Future<String> append(
      String conversationId,
      String senderId,
      String clientMsgId,
      MessageKind kind,
      Map<String, Object?> body,
    ) async {
      final appended = await messages.append(
        conversationId: conversationId,
        senderId: senderId,
        clientMsgId: clientMsgId,
        kind: kind,
        body: body,
      );
      expect(appended.isOk, isTrue, reason: '${appended.failureOrNull}');
      return appended.value.message.messageId;
    }

    final ownerMessageId = await append(
      'direct',
      'owner',
      'm1',
      MessageKind.text,
      const {'text': 'osmanthus latte'},
    );
    await append('direct', 'owner', 'm2', MessageKind.text, const {
      'text': 'osmanthus again',
      'apiKey': 'sk-live-secret',
    });
    final flashId = await append(
      'direct',
      'owner',
      'm3',
      MessageKind.flash,
      const {'attachmentId': 'att-osmanthus'},
    );
    longBody = 'osmanthus ${'x' * 900}';
    await append('direct', 'owner', 'm4', MessageKind.text, {'text': longBody});
    roomMessageIds = [
      for (var index = 0; index < 5; index++)
        await append('room', 'friend', 'room-$index', MessageKind.text, {
          'text': 'osmanthus tea $index',
        }),
    ];
    await append('foreign', 'other', 'foreign-1', MessageKind.text, const {
      'text': 'osmanthus secret of other',
    });

    final ownerFavorite = await favorites.add(
      ownerAccountId: 'owner',
      kind: 'text',
      title: 'notes',
      content: 'osmanthus notes',
      tags: const ['tea'],
    );
    expect(ownerFavorite.isOk, isTrue);
    ownerFavoriteId = ownerFavorite.value['id']! as String;
    final flashFavorite = await favorites.add(
      ownerAccountId: 'owner',
      kind: 'message',
      messageId: flashId,
      conversationId: 'direct',
      title: 'flash favorite',
      firstVisibleSeq: membership.firstVisibleSeq,
    );
    expect(
      flashFavorite.isOk,
      isTrue,
      reason: '${flashFavorite.failureOrNull}',
    );
    final otherFavorite = await favorites.add(
      ownerAccountId: 'other',
      kind: 'text',
      content: 'osmanthus private of other',
    );
    expect(otherFavorite.isOk, isTrue);

    final ownerDirect = await scheduled.schedule(
      conversationId: 'direct',
      senderId: 'owner',
      kind: MessageKind.text,
      body: const {'text': 'later'},
      deliverAt: clock.now().add(const Duration(hours: 1)),
    );
    expect(ownerDirect.isOk, isTrue, reason: '${ownerDirect.failureOrNull}');
    final ownerRoom = await scheduled.schedule(
      conversationId: 'room',
      senderId: 'owner',
      kind: MessageKind.text,
      body: const {'text': 'room later'},
      deliverAt: clock.now().add(const Duration(hours: 1)),
    );
    expect(ownerRoom.isOk, isTrue, reason: '${ownerRoom.failureOrNull}');
    friendScheduledId = 'sched-friend';
    await db.execute(
      'INSERT INTO scheduled_messages'
      '(id,conversation_id,sender_id,kind,body,deliver_at,status,created_at)'
      " VALUES (?,?,?,'text',?,?,'pending',?)",
      [
        friendScheduledId,
        'direct',
        'friend',
        cipher.encrypt(
          jsonEncode(const {'text': 'friend later'}),
          aad: 'scheduled_messages:body:$friendScheduledId',
        ),
        clock.now().add(const Duration(hours: 1)).toUtc().toIso8601String(),
        clock.now().toUtc().toIso8601String(),
      ],
    );

    final friendMoment = await moments.publish(
      authorAccountId: 'friend',
      text: 'osmanthus moment',
      visibility: 'all',
      topics: const ['tea'],
    );
    expect(friendMoment.isOk, isTrue, reason: '${friendMoment.failureOrNull}');
    friendMomentId = friendMoment.value['id']! as String;
    final plainMoment = await moments.publish(
      authorAccountId: 'friend',
      text: 'plain moment',
      visibility: 'all',
    );
    expect(plainMoment.isOk, isTrue);
    plainMomentId = plainMoment.value['id']! as String;
    final selfMoment = await moments.publish(
      authorAccountId: 'owner',
      text: 'owner self moment',
      visibility: 'self',
    );
    expect(selfMoment.isOk, isTrue);
    ownerSelfMomentId = selfMoment.value['id']! as String;
    final otherMoment = await moments.publish(
      authorAccountId: 'other',
      text: 'other self moment',
      visibility: 'self',
    );
    expect(otherMoment.isOk, isTrue);
    otherSelfMomentId = otherMoment.value['id']! as String;
    final comment = await moments.addComment(
      actorAccountId: 'owner',
      momentId: friendMomentId,
      text: 'nice osmanthus',
    );
    expect(comment.isOk, isTrue, reason: '${comment.failureOrNull}');

    Future<void> memoryRow({
      required String id,
      required String owner,
      required String scope,
      required String tier,
      required String status,
      required String body,
    }) async {
      await db.execute(
        'INSERT INTO encrypted_memory'
        '(id,owning_operator_id,ai_profile_id,source_account_id,about_account_id,'
        'scope_key,tier,status,evidence,encrypted_body,created_at)'
        ' VALUES (?,?,?,?,?,?,?,?,?,?,?)',
        [
          id,
          owner,
          'agent-ai',
          owner,
          owner,
          scope,
          tier,
          status,
          'userStated',
          cipher.encrypt(body, aad: jsonEncode([owner, 'agent-ai', scope, id])),
          clock.now().toUtc().toIso8601String(),
        ],
      );
      await db.execute('INSERT INTO memory_source_messages VALUES (?,?)', [
        id,
        ownerMessageId,
      ]);
    }

    await memoryRow(
      id: 'mem-owner-t0',
      owner: 'owner',
      scope: 'private:agent-ai:owner',
      tier: 't0',
      status: 'active',
      body: 'owner likes osmanthus',
    );
    await memoryRow(
      id: 'mem-owner-t1',
      owner: 'owner',
      scope: 'private:agent-ai:owner',
      tier: 't1',
      status: 'active',
      body: 'owner sleeps late',
    );
    await memoryRow(
      id: 'mem-owner-pending',
      owner: 'owner',
      scope: 'private:agent-ai:owner',
      tier: 't0',
      status: 'pending',
      body: 'pending osmanthus',
    );
    await memoryRow(
      id: 'mem-owner-t2',
      owner: 'owner',
      scope: 'private:agent-ai:owner',
      tier: 't2',
      status: 'active',
      body: 't2 osmanthus',
    );
    await memoryRow(
      id: 'mem-owner-group',
      owner: 'owner',
      scope: 'group:agent-ai:room',
      tier: 't0',
      status: 'active',
      body: 'group osmanthus',
    );
    await memoryRow(
      id: 'mem-other-t0',
      owner: 'other',
      scope: 'private:agent-ai:other',
      tier: 't0',
      status: 'active',
      body: 'other likes osmanthus',
    );

    final persona = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'owner',
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final initialized = await persona.initialize(
      AiId.parse('agent-ai'),
      initial: PersonaLayers(
        p0: const {'name': 'Xiao Jing'},
        p1: const {'style': 'warm'},
        p2: const {'mood': 'calm'},
      ),
    );
    expect(initialized.isOk, isTrue, reason: '${initialized.failureOrNull}');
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
    );

    ports = (
      database: db,
      cipher: cipher,
      messages: messages,
      search: MessageSearchService(database: db, store: messages),
      favorites: favorites,
      scheduled: scheduled,
      moments: moments,
      membership: membership,
      memory: MemoryStore(
        database: db,
        cipher: cipher,
        clock: clock,
        authorizer: const OwnerPrivateMemoryAuthorization(),
      ),
      recall: agentRecall(),
      ownerFiles: ownerFiles,
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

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
      for (final bit in additiveAgentCapabilities) bit: true,

      AgentCapability.memoryRead: true,
      AgentCapability.appWriteOwnerFiles: true,
      ...capabilities,
    },
    budgets: budgets,
  );

  AgentRunLaunch launch({
    String ownerId = 'owner',
    String aiProfileId = 'agent-ai',
    String aiAccountId = 'ai-account',
    String conversationId = 'direct',
    AgentPolicy? policy,
    Future<AgentPolicy?> Function()? readPolicy,
    String runId = 'run-1',
  }) => AgentRunLaunch(
    id: runId,
    ownerId: ownerId,
    ai: AiId.parse(aiProfileId),
    aiAccountId: aiAccountId,
    conversationId: conversationId,
    sourceMessageId: 'source',
    text: 'hello',
    policy: policy ?? policyWith(),
    startedAt: clock.now(),
    hooks: AgentRunHooks(
      emit: (type, payload) async => events.add((type, payload)),
      requestApproval: (prompt) async {
        prompts.add(prompt);
        return AgentApprovalDecision.once;
      },
      readPolicy: readPolicy ?? (() async => policy ?? policyWith()),
      isSessionAllowed: (toolName) => false,
      isCancellationRequested: () => false,
    ),
  );

  AgentReadTools toolsFor(AgentRunLaunch run) =>
      AgentReadTools(launch: run, ports: ports, clock: clock, audit: audit);

  AgentTool toolFor(AgentRunLaunch run, String name) =>
      toolsFor(run).tools().singleWhere((tool) => tool.name == name);

  Future<Map<String, Object?>> call(
    String name, [
    Map<String, dynamic> arguments = const {},
  ]) async {
    final result = await toolFor(launch(), name).execute(arguments, null, null);
    final text = (result.content.single as TextContent).text;
    return (jsonDecode(text) as Map).cast<String, Object?>();
  }

  List<Map<String, Object?>> rows(Object? value) => [
    for (final row in value! as List) (row as Map).cast<String, Object?>(),
  ];

  Future<String> invokeRaw(
    AgentReadTools tools,
    String name, [
    Map<String, dynamic> arguments = const {},
  ]) async {
    final result = await tools
        .tools()
        .singleWhere((tool) => tool.name == name)
        .execute(arguments, null, null);
    return (result.content.single as TextContent).text;
  }

  List<AuditEntry> toolAudits() => [
    for (final entry in audit.entries)
      if (entry.action == 'agent.app_tool.call') entry,
  ];

  test('factory exposes exactly the eight owner-scoped read tools', () {
    final tools = toolsFor(launch()).tools();
    expect(tools.map((tool) => tool.name).toSet(), _toolArguments.keys.toSet());
    for (final tool in tools) {
      final definition = jingyuToolDefinition(tool.name)!;
      final properties = (tool.parameters['properties'] as Map).keys.toSet();
      expect(tool.description, definition.description, reason: tool.name);
      expect(tool.parameters, equals(definition.inputSchema), reason: tool.name);
      expect(
        tool.tier,
        switch (definition.tier) {
          JingyuToolTier.read => ApprovalTier.read,
          JingyuToolTier.write => ApprovalTier.write,
          JingyuToolTier.exec => ApprovalTier.exec,
        },
        reason: tool.name,
      );
      expect(properties, _toolArguments[tool.name], reason: tool.name);
    }
  });

  test('every tool refuses arguments outside its documented keys', () async {
    for (final tool in toolsFor(launch()).tools()) {
      final allowed = _toolArguments[tool.name]!;
      final foreign = <String, dynamic>{
        for (final entry in _everyArgument.entries)
          if (!allowed.contains(entry.key)) entry.key: entry.value,
      };
      if (foreign.isNotEmpty) {
        await expectLater(
          tool.execute(foreign, null, null),
          throwsA(isA<ArgumentError>()),
          reason: tool.name,
        );
      }
    }
  });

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

  test('search_messages returns only owner-readable non-flash hits', () async {
    final result = await call('search_messages', {'query': 'osmanthus'});
    final hits = rows(result['hits']);
    expect(hits.map((hit) => hit['conversationId']).toSet(), {
      'direct',
      'room',
    });
    expect(hits.every((hit) => hit['kind'] != MessageKind.flash.wire), isTrue);
    final encoded = jsonEncode(result);
    expect(encoded, isNot(contains('foreign')));
    expect(encoded, isNot(contains('att-osmanthus')));
    expect(encoded, isNot(contains('sk-live-secret')));
    expect(encoded, isNot(contains('apiKey')));
    expect(encoded, contains('osmanthus latte'));
  });

  test('search_messages bounds hits and refuses malformed arguments', () async {
    final bounded = rows(
      (await call('search_messages', {
        'query': 'osmanthus',
        'limit': 2,
      }))['hits'],
    );
    expect(bounded, hasLength(2));
    final roomOnly = await call('search_messages', {
      'query': 'osmanthus tea',
      'limit': 20,
    });
    expect(rows(roomOnly['hits']), hasLength(roomMessageIds.length));
    for (final invalid in [
      {'query': 'osmanthus', 'limit': 21},
      {'query': 'osmanthus', 'limit': 0},
      {'query': 'osmanthus', 'limit': 'many'},
      {'query': ''},
      {'query': 'x' * 201},
      const <String, dynamic>{},
    ]) {
      await expectLater(
        call('search_messages', invalid),
        throwsA(isA<ArgumentError>()),
        reason: '$invalid',
      );
    }
  });

  test('search_messages clips long bodies instead of echoing them', () async {
    final hits = rows(
      (await call('search_messages', {'query': 'osmanthus'}))['hits'],
    );

    final texts = [
      for (final hit in hits)
        if (hit['text'] is String) hit['text']! as String,
    ];
    expect(texts, isNot(contains(longBody)));
    expect(texts.any((text) => text.startsWith('osmanthus xxx')), isTrue);
    for (final text in texts) {
      expect(text.runes.length, lessThan(longBody.runes.length));
    }
  });

  test(
    'list_favorites returns only the launch owner and excludes flash',
    () async {
      final all = await call('list_favorites');
      final items = rows(all['favorites']);
      expect(items, hasLength(1));
      expect(items.single['id'], ownerFavoriteId);
      expect(items.single['content'], 'osmanthus notes');
      final encoded = jsonEncode(all);
      expect(encoded, isNot(contains('flash')));
      expect(encoded, isNot(contains('osmanthus private of other')));

      final searched = rows(
        (await call('list_favorites', {'query': 'osmanthus'}))['favorites'],
      );
      expect(searched.map((item) => item['id']), [ownerFavoriteId]);
      final foreign = rows(
        (await call('list_favorites', {
          'query': 'private of other',
        }))['favorites'],
      );
      expect(foreign, isEmpty);
      await expectLater(
        call('list_favorites', {'limit': 21}),
        throwsA(isA<ArgumentError>()),
      );
    },
  );

  test('a message favorite disappears once the owner loses membership', () async {
    final favorite = await favorites.add(
      ownerAccountId: 'owner',
      kind: 'message',
      conversationId: 'room',
      messageId: roomMessageIds.first,
      firstVisibleSeq: membership.firstVisibleSeq,
    );
    expect(favorite.isOk, isTrue, reason: '${favorite.failureOrNull}');
    final tool = toolFor(launch(), 'list_favorites');
    Future<List<Object?>> ids() async {
      final result = await tool.execute(const {}, null, null);
      final body =
          jsonDecode((result.content.single as TextContent).text) as Map;
      return rows(body['favorites']).map((item) => item['id']).toList();
    }

    expect(await ids(), contains(favorite.value['id']));
    await db.execute(
      "DELETE FROM social_members WHERE conversation_id='room' AND account_id='owner'",
    );
    expect(await ids(), [ownerFavoriteId]);
  });

  test(
    'list_scheduled_messages returns only owner rows in the launch conversation',
    () async {
      final result = await call('list_scheduled_messages');
      final items = rows(result['scheduledMessages']);
      expect(items, hasLength(1));
      expect(items.single['conversationId'], 'direct');
      expect(items.single['senderId'], 'owner');
      expect(jsonEncode(result), isNot(contains(friendScheduledId)));
      expect(jsonEncode(result), isNot(contains('room')));
      expect(jsonEncode(result), isNot(contains('later')));

      final single = rows(
        (await call('list_scheduled_messages', {
          'scheduledId': items.single['id'],
        }))['scheduledMessages'],
      );
      expect(single.single['id'], items.single['id']);
      for (final invalid in [
        {'scheduledId': friendScheduledId},
        {'scheduledId': 'not a valid id'},
      ]) {
        await expectLater(
          call('list_scheduled_messages', invalid),
          throwsA(isA<StateError>()),
          reason: '$invalid',
        );
      }
    },
  );

  test(
    'list_moments shows only owner-visible moments and filters by topic',
    () async {
      final feed = rows((await call('list_moments'))['moments']);
      expect(feed.map((moment) => moment['id']).toSet(), {
        friendMomentId,
        plainMomentId,
        ownerSelfMomentId,
      });
      expect(jsonEncode(feed), isNot(contains(otherSelfMomentId)));

      final tea = rows(
        (await call('list_moments', {'topic': 'tea'}))['moments'],
      );
      expect(tea.map((moment) => moment['id']), [friendMomentId]);
      final coffee = rows(
        (await call('list_moments', {'topic': 'coffee'}))['moments'],
      );
      expect(coffee, isEmpty);

      final comments = await call('list_moments', {'momentId': friendMomentId});
      expect(rows(comments['comments']), hasLength(1));
      expect(comments['commentCount'], 1);
      expect(jsonEncode(comments), isNot(contains('nice osmanthus')));
      expect(jsonEncode(feed), isNot(contains('osmanthus moment')));
      await expectLater(
        call('list_moments', {'momentId': otherSelfMomentId}),
        throwsA(isA<StateError>()),
      );
      for (final invalid in [
        {'limit': 21},
        {'afterSeq': -1},
        {'topic': 'x' * 31},
      ]) {
        await expectLater(
          call('list_moments', invalid),
          throwsA(isA<ArgumentError>()),
          reason: '$invalid',
        );
      }
    },
  );

  test('list_moments never returns attachment bytes or ids', () async {
    final encoded = jsonEncode(await call('list_moments'));
    expect(encoded, isNot(contains('attachmentId')));
    expect(encoded, isNot(contains('bytes')));
  });

  test('read_memory returns verified handles and never identity or source ids',
      () async {
    final result = await call('read_memory', const {'query': 'osmanthus'});
    expect(result['status'], 'ok');
    final memories = rows(result['memories']);
    expect(memories.map((memory) => memory['handle']), ['mem:mem-owner-t0']);
    for (final memory in memories) {
      expect(memory.keys.toSet().difference(const {
        'handle',
        'date',
        'evidence',
        'text',
      }), isEmpty);
    }
    final encoded = jsonEncode(result);
    for (final forbidden in [
      'sourceAccountId',
      'ownerAccountId',
      'aiProfileId',
      'conversationId',
      'private:',
      'ai-account',
      'agent-ai',
      'direct',
      'grantRevision',
    ]) {
      expect(encoded, isNot(contains(forbidden)), reason: forbidden);
    }
    await expectLater(
      call('read_memory', const {'limit': 21}),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('read_memory canary: T2, pending, group and cross-owner never leak',
      () async {
    for (final query in ['osmanthus', 't2 osmanthus', 'other osmanthus']) {
      final memories = rows(
        (await call('read_memory', {'query': query}))['memories'],
      );
      expect(
        memories.map((memory) => memory['handle']),
        ['mem:mem-owner-t0'],
        reason: query,
      );
    }
  });

  test('read_memory denies when the per-AI recall authorization is missing',
      () async {
    final denied = AgentReadTools(
      launch: launch(),
      ports: portsWith(agentRecall(authorizer: denyRecallPurpose)),
      clock: clock,
      audit: audit,
    );
    final payload = await invokeRaw(
      denied,
      'read_memory',
      const {'query': 'osmanthus'},
    );
    final result = (jsonDecode(payload) as Map).cast<String, Object?>();
    expect(result['status'], 'denied');
    expect(rows(result['memories']), isEmpty);
    expect(payload, isNot(contains('owner likes osmanthus')));
  });

  test('read_memory blocks a stale grant without returning anything', () async {
    final stale = AgentReadTools(
      launch: launch(),
      ports: portsWith(
        agentRecall(
          grantVerifier: (tx, request) async => RecallGrantCheck.stale,
        ),
      ),
      clock: clock,
      audit: audit,
    );
    final payload = await invokeRaw(
      stale,
      'read_memory',
      const {'query': 'osmanthus'},
    );
    expect(payload, contains('"status":"stale"'));
    expect(payload, isNot(contains('owner likes osmanthus')));
  });

  test('read_memory never prefetches and needs a query to search', () async {
    var calls = 0;
    final counting = AgentReadTools(
      launch: launch(),
      ports: portsWith(({
        required ownerAccountId,
        required aiProfileId,
        required aiAccountId,
        required conversationId,
        required query,
        required limit,
      }) async {
        calls++;
        return const RecallOutcome(
          status: RecallStatus.noEvidence,
          items: [],
          omitted: [],
          requestId: 'agent-recall',
          latencyMs: 0,
          channelCounts: {},
        );
      }),
      clock: clock,
      audit: audit,
    );
    for (final (name, args) in [
      ('read_persona', <String, dynamic>{}),
      ('search_messages', <String, dynamic>{'query': 'osmanthus'}),
    ]) {
      final tool = counting.tools().singleWhere((tool) => tool.name == name);
      await tool.execute(args, null, null);
    }
    expect(calls, 0, reason: 'other tools never trigger retrieval');
    final noQuery = await invokeRaw(counting, 'read_memory');
    expect(calls, 1);
    expect(noQuery, contains('"memories":[]'));
    // The real service plans an empty tool query as "not needed": no index
    // read, no evidence, neutral status.
    final planned = await call('read_memory');
    expect(planned['status'], 'denied');
    expect(planned['reason'], 'notNeeded');
    expect(rows(planned['memories']), isEmpty);
  });

  test('scheduled runs never expose private recall', () {
    expect(agentScheduledReadToolIds, isNot(contains('read_memory')));
    expect(
      const [
        'read',
        'ls',
        'list_conversations',
        'read_messages',
        'search_messages',
        'read_persona',
        'list_files',
        'read_file',
      ].every(agentScheduledReadToolIds.contains),
      isTrue,
    );
  });

  test('read_persona returns the launch owner card only', () async {
    final result = await call('read_persona');
    expect(result['aiId'], 'agent-ai');
    expect(result['version'], 1);
    expect(result['locked'], isFalse);
    final layers = (result['layers']! as Map).cast<String, Object?>();
    expect((layers['p0']! as Map)['name'], 'Xiao Jing');

    final missing = toolFor(launch(aiProfileId: 'other-ai'), 'read_persona');
    await expectLater(
      missing.execute(const {}, null, null),
      throwsA(isA<StateError>()),
    );
  });

  test('read_persona clips long values and reports truncation', () async {
    final persona = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'owner',
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final edited = await persona.edit(
      AiId.parse('agent-ai'),
      PersonaDiff(p0: {'name': 'x' * 400}),
      expectedVersion: 1,
      reason: 'grow the name',
    );
    expect(edited.isOk, isTrue, reason: '${edited.failureOrNull}');
    final result = await call('read_persona');
    final layers = (result['layers']! as Map).cast<String, Object?>();
    final name = (layers['p0']! as Map)['name']! as String;
    expect(name.runes.length, lessThan(400));
    expect(result['truncated'], isTrue);
  });

  test('one bounded audit row per call never carries a body', () async {
    await call('search_messages', {'query': 'osmanthus'});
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
      'argsSummary',
    });
    expect(entry.meta['tool'], 'search_messages');
    expect(entry.meta['capability'], 'appReadSearch');
    expect(entry.meta['outcome'], 'ok');
    final encoded = jsonEncode(entry.meta);
    expect(encoded, isNot(contains('osmanthus latte')));
    expect(encoded, isNot(contains('sk-live-secret')));
    expect(encoded, isNot(contains('att-osmanthus')));
  });

  test('a revoked policy refuses the call and audits policy_revoked', () async {
    final revoked = launch(readPolicy: () async => null);
    await expectLater(
      toolFor(
        revoked,
        'search_messages',
      ).execute(const {'query': 'osmanthus'}, null, null),
      throwsA(isA<StateError>()),
    );
    expect(toolAudits().single.meta['outcome'], 'policy_revoked');
  });

  test('failures never expose internal details', () async {
    final broken = _BrokenDatabase();
    final brokenPorts = (
      database: broken,
      cipher: cipher,
      messages: messages,
      search: MessageSearchService(database: broken, store: messages),
      favorites: FavoritesService(
        database: broken,
        cipher: cipher,
        clock: clock,
      ),
      scheduled: ScheduledMessageService(
        database: broken,
        cipher: cipher,
        store: messages,
        historyAccess: membership.firstVisibleSeqInTransaction,
        clock: clock,
      ),
      moments: MomentService(
        database: broken,
        cipher: cipher,
        clock: clock,
        writeAudit: SqliteAuditLog.recordInTransaction,
      ),
      membership: membership,
      memory: MemoryStore(
        database: broken,
        cipher: cipher,
        clock: clock,
        authorizer: const OwnerPrivateMemoryAuthorization(),
      ),
      recall: ({
        required String ownerAccountId,
        required String aiProfileId,
        required String aiAccountId,
        required String conversationId,
        required String query,
        required int limit,
      }) async => throw StateError('recall unavailable'),
      ownerFiles: AgentOwnerFileService(
        database: broken,
        cipher: cipher,
        clock: clock,
        attachments: agentOwnerFileAttachmentPort(
          AttachmentService(
            database: broken,
            cipher: cipher,
            mediaDir: '${directory.path}/broken-media',
            clock: clock,
          ),
        ),
      ),
    );
    const arguments = {
      'search_messages': {'query': 'osmanthus'},
      'list_favorites': <String, dynamic>{},
      'list_scheduled_messages': <String, dynamic>{},
      'list_moments': <String, dynamic>{},
      'read_memory': <String, dynamic>{},
      'read_persona': <String, dynamic>{},
      'list_files': <String, dynamic>{},
      'read_file': {'attachmentId': 'att-1'},
    };
    final brokenTools = AgentReadTools(
      launch: launch(),
      ports: brokenPorts,
      clock: clock,
      audit: audit,
    ).tools();
    for (final tool in brokenTools) {
      await expectLater(
        tool.execute(arguments[tool.name]!, null, null),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(
              isNot(contains('sqlite')),
              isNot(contains('secret-token')),
              isNot(contains('locked')),
            ),
          ),
        ),
        reason: tool.name,
      );
    }
  });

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
          appTools: (candidate) => [
            ...AgentAppTools(
              launch: candidate,
              direct: PrivateConversations(db: db, clock: clock),
              groups: ConversationService(
                database: db,
                clock: clock,
                headSeq: messages.headSeqInTransaction,
                accountExists: (tx, id) async => (await tx.query(
                  'SELECT id FROM account WHERE id = ? AND disabled = 0',
                  [id],
                )).isNotEmpty,
              ),
              membership: membership,
              messages: messages,
              accounts: AccountsDomain(
                store: SqlAccountsStore(db),
                clock: clock,
                hasher: PasswordHasher(),
              ),
              clock: clock,
              audit: audit,
            ).tools(),
            ...AgentReadTools(
              launch: candidate,
              ports: ports,
              clock: clock,
              audit: audit,
            ).tools(),
          ],
        );

    Future<AgentRunOutcome> drive(
      List<_Step> steps,
      AgentPolicy policy, {
      String runId = 'run-supervisor',
    }) async {
      final session = await supervisor(_ScriptedProvider(steps)).create(
        launch(policy: policy, runId: runId, readPolicy: () async => policy),
      );
      return session.run();
    }

    test(
      'app and memory controls are independent, disabled calls never prompt',
      () async {
        final appOnly = policyWith(
          capabilities: const {AgentCapability.memoryRead: false},
        );
        final first = _ScriptedProvider([
          _Step.app('off', 'read_memory', const {}),
          _Step.text('done'),
        ]);
        await (await supervisor(first).create(launch(policy: appOnly))).run();
        expect(
          first.available,
          containsAll(
            _toolArguments.keys.where((name) => name != 'read_memory'),
          ),
        );
        expect(first.available, isNot(contains('read_memory')));
        expect(prompts, isEmpty);
        expect(toolAudits(), isEmpty);
        final memoryOnly = policyWith(
          capabilities: {
            for (final bit in additiveAgentCapabilities) bit: false,
            AgentCapability.appWriteOwnerFiles: false,
          },
        );
        final second = _ScriptedProvider([
          _Step.app('off', 'search_messages', const {'query': 'osmanthus'}),
          _Step.text('done'),
        ]);
        await (await supervisor(
          second,
        ).create(launch(policy: memoryOnly, runId: 'memory-only'))).run();
        expect(second.available, ['read_memory']);
        expect(prompts, isEmpty);
        expect(toolAudits(), isEmpty);
      },
    );

    test('toolCountCap still bounds the combined tool set', () async {
      final capped = policyWith(
        budgets: const AgentBudgets(
          maxSteps: 8,
          maxToolCalls: 8,
          maxTokens: 32768,
          maxCostMicros: 1000000,
          maxDurationSeconds: 600,
          dailyTokens: 100000,
          dailyCostMicros: 5000000,
          toolCountCap: 5,
        ),
      );
      await drive(
        [
          _Step.app('call-favorites', 'list_favorites', const {}),
          _Step.text('after cap'),
        ],
        capped,
        runId: 'run-cap',
      );
      expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
      expect(toolAudits(), isEmpty);
    });

    test('maxToolCalls still bounds the combined tool set', () async {
      final bounded = policyWith(
        budgets: const AgentBudgets(
          maxSteps: 8,
          maxToolCalls: 1,
          maxTokens: 32768,
          maxCostMicros: 1000000,
          maxDurationSeconds: 600,
          dailyTokens: 100000,
          dailyCostMicros: 5000000,
          toolCountCap: 16,
        ),
      );
      final outcome = await drive(
        [
          _Step.app('call-one', 'search_messages', const {
            'query': 'osmanthus',
          }),
          _Step.app('call-two', 'list_conversations', const {}),
          _Step.text('after budget'),
        ],
        bounded,
        runId: 'run-budget',
      );
      expect(events.where((event) => event.$1 == 'tool_running'), hasLength(1));
      expect(outcome.errorCode, 'budget_exhausted');
    });

    test('a supervised call reports a body-free result summary', () async {
      final policy = policyWith();
      await drive(
        [
          _Step.app('call-search', 'search_messages', const {
            'query': 'osmanthus',
          }),
          _Step.text('found'),
        ],
        policy,
        runId: 'run-summary',
      );
      final result = events.lastWhere((event) => event.$1 == 'tool_result');
      final summary = result.$2['resultSummary']! as String;
      expect(prompts.single.tier, 'exec');
      expect(prompts.single.argumentsSummary, isNot(contains('osmanthus')));
      expect(summary, contains('search_messages'));
      expect(summary, contains('resultChars'));
      expect(summary, isNot(contains('osmanthus latte')));
      expect(summary, isNot(contains('sk-live-secret')));
    });
  });
  test(
    'list_files returns metadata only and read_file returns owner text without audit content',
    () async {
      final saved = await ownerFiles.save(
        ownerId: 'owner',
        runId: 'run-file',
        idempotencyKey: 'key-file',
        name: 'note.txt',
        mime: 'text/plain',
        content: utf8.encode('secret'),
      );
      expect(saved.isOk, isTrue);
      final id = saved.value.attachmentId;
      final listed = await call('list_files');
      final files = listed['files']! as List;
      expect(files, hasLength(1));
      expect((files.single as Map)['attachmentId'], id);
      expect((files.single as Map).containsKey('text'), isFalse);
      await expectLater(
        toolFor(launch(), 'list_files').execute({'limit': 51}, null, null),
        throwsArgumentError,
      );
      final read = await call('read_file', {'attachmentId': id});
      expect(read['text'], 'secret');
      expect(
        jsonEncode(toolAudits().map((entry) => entry.meta).toList()),
        isNot(contains('secret')),
      );
      await expectLater(
        toolFor(
          launch(ownerId: 'other'),
          'read_file',
        ).execute({'attachmentId': id}, null, null),
        throwsStateError,
      );
    },
  );
}

String? _noEnvironment(String name) => null;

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

final class _BrokenDatabase implements Database {
  @override
  Future<T> transaction<T>(Future<T> Function(Tx tx) body) async =>
      throw StateError('sqlite:///data/host.sqlite is locked (secret-token)');

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const [],
  ]) async =>
      throw StateError('sqlite:///data/host.sqlite is locked (secret-token)');

  @override
  Future<int> execute(String sql, [List<Object?> args = const []]) async =>
      throw StateError('sqlite:///data/host.sqlite is locked (secret-token)');

  @override
  Future<int> schemaVersion() async => 0;

  @override
  Future<String> integrityCheck() async => 'ok';
}
