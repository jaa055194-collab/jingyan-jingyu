import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_store.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_authorization.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/composition/agent_app_tools.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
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

const _toolArguments = <String, Set<String>>{
  'app_search': {'query', 'limit'},
  'app_favorites': {'query', 'limit'},
  'app_schedule': {'scheduledId'},
  'app_moments': {'afterSeq', 'limit', 'topic', 'momentId'},
  'app_memory_read': {'query', 'limit'},
  'app_persona_read': <String>{},
};

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late FavoritesService favorites;
  late CombinedMembership membership;
  late AgentAppToolPorts ports;
  late List<(String, Map<String, Object?>)> events;
  late InMemoryAuditLog audit;
  late String ownerFavoriteId;
  late String friendMomentId;
  late String plainMomentId;
  late String ownerSelfMomentId;
  late String friendScheduledId;
  late List<String> roomMessageIds;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-app-tools-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 12, 9));
    events = [];
    audit = InMemoryAuditLog(clock: clock);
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
    favorites = FavoritesService(
      database: db,
      cipher: cipher,
      clock: clock,
    );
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
        await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES (?,?)', [
          id,
          operator,
        ]);
      }
    }
    await db.execute("INSERT INTO ai_profile VALUES ('agent-ai', 'ai-account')");
    await db.execute(
      "INSERT INTO direct_conversations VALUES ('direct', 'ai-account', 'owner', 0)",
    );
    await db.execute(
      "INSERT INTO owner_ai_direct_grants VALUES ('owner','agent-ai','ai-account','direct',1,1,0)",
    );
    await db.execute(
      "INSERT INTO direct_conversations VALUES ('foreign', 'friend', 'other', 0)",
    );
    await db.execute(
      "INSERT INTO social_conversations VALUES ('room','owner','Room','all',0)",
    );
    for (final member in ['ai-account', 'owner', 'friend']) {
      await db.execute(
        'INSERT INTO social_members VALUES (?,?,0,1)',
        ['room', member],
      );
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
    roomMessageIds = [
      for (var index = 0; index < 5; index++)
        await append(
          'room',
          'friend',
          'room-$index',
          MessageKind.text,
          {'text': 'osmanthus tea $index'},
        ),
    ];
    await append(
      'foreign',
      'other',
      'foreign-1',
      MessageKind.text,
      const {'text': 'osmanthus secret of other'},
    );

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
    expect(flashFavorite.isOk, isTrue);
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

    ports = (
      database: db,
      cipher: cipher,
      clock: clock,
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
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  AgentRunLaunch launch({
    String ownerId = 'owner',
    String aiProfileId = 'agent-ai',
    String aiAccountId = 'ai-account',
    String conversationId = 'direct',
  }) => AgentRunLaunch(
    id: 'run-1',
    ownerId: ownerId,
    ai: AiId.parse(aiProfileId),
    aiAccountId: aiAccountId,
    conversationId: conversationId,
    sourceMessageId: 'source',
    text: 'hello',
    policy: AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
      capabilities: const {AgentCapability.appRead: true},
    ),
    startedAt: clock.now(),
    hooks: AgentRunHooks(
      emit: (type, payload) async {},
      requestApproval: (prompt) async => AgentApprovalDecision.once,
      readPolicy: () async => null,
      isSessionAllowed: (toolName) => false,
      isCancellationRequested: () => false,
    ),
  );

  List<AgentTool> toolsFor(AgentRunLaunch run) => agentAppTools(ports, run);

  AgentTool toolFor(AgentRunLaunch run, String name) =>
      toolsFor(run).firstWhere((tool) => tool.name == name);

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

  test('factory exposes exactly the six P2a read-tier tools', () {
    final tools = toolsFor(launch());
    expect(tools.map((tool) => tool.name).toSet(), _toolArguments.keys.toSet());
    expect(tools.every((tool) => tool.tier == ApprovalTier.read), isTrue);
    for (final tool in tools) {
      final properties = (tool.parameters['properties'] as Map).keys.toSet();
      expect(properties, _toolArguments[tool.name]);
    }
  });

  test('every tool refuses arguments outside its documented keys', () async {
    const everyArgument = {
      'query': 'osmanthus',
      'limit': 5,
      'afterSeq': 0,
      'topic': 'tea',
      'scheduledId': 'sched-friend',
      'momentId': 'moment-1',
    };
    const identityArguments = {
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
    for (final tool in toolsFor(launch())) {
      final allowed = _toolArguments[tool.name]!;
      final foreign = {
        for (final entry in everyArgument.entries)
          if (!allowed.contains(entry.key)) entry.key: entry.value,
      };
      if (foreign.isNotEmpty) {
        await expectLater(
          tool.execute(foreign, null, null),
          throwsA(isA<AgentAppToolException>()),
          reason: tool.name,
        );
      }
      await expectLater(
        tool.execute({
          for (final entry in everyArgument.entries)
            if (allowed.contains(entry.key)) entry.key: entry.value,
          ...identityArguments,
        }, null, null),
        throwsA(isA<AgentAppToolException>()),
        reason: tool.name,
      );
    }
  });

  test('app_search returns only AI-visible non-flash hits', () async {
    final result = await call('app_search', {'query': 'osmanthus'});
    final hits = rows(result['hits']);
    expect(hits.map((hit) => hit['conversationId']).toSet(), {'direct', 'room'});
    expect(hits.every((hit) => hit['kind'] != MessageKind.flash.wire), isTrue);
    final encoded = jsonEncode(result);
    expect(encoded, isNot(contains('foreign')));
    expect(encoded, isNot(contains('att-osmanthus')));
    expect(encoded, isNot(contains('sk-live-secret')));
    expect(encoded, isNot(contains('apiKey')));
    expect(encoded, contains('osmanthus latte'));
  });

  test('app_search bounds the hit count by the requested limit', () async {
    final bounded = rows(
      (await call('app_search', {'query': 'osmanthus', 'limit': 2}))['hits'],
    );
    expect(bounded, hasLength(2));
    final roomOnly = await call('app_search', {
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
        call('app_search', invalid),
        throwsA(isA<AgentAppToolException>()),
        reason: '$invalid',
      );
    }
  });

  test('app_favorites returns only the launch owner and excludes flash', () async {
    final all = await call('app_favorites');
    final items = rows(all['favorites']);
    expect(items, hasLength(1));
    expect(items.single['id'], ownerFavoriteId);
    expect(items.single['content'], 'osmanthus notes');
    final encoded = jsonEncode(all);
    expect(encoded, isNot(contains('flash')));
    expect(encoded, isNot(contains('osmanthus private of other')));

    final searched = rows(
      (await call('app_favorites', {'query': 'osmanthus'}))['favorites'],
    );
    expect(searched.map((item) => item['id']), [ownerFavoriteId]);
    final foreign = rows(
      (await call('app_favorites', {'query': 'private of other'}))['favorites'],
    );
    expect(foreign, isEmpty);
    await expectLater(
      call('app_favorites', {'limit': 21}),
      throwsA(isA<AgentAppToolException>()),
    );
  });

  test(
    'app_schedule returns only owner-sender rows in the current conversation',
    () async {
      final result = await call('app_schedule');
      final items = rows(result['scheduledMessages']);
      expect(items, hasLength(1));
      expect(items.single['conversationId'], 'direct');
      expect(items.single['senderId'], 'owner');
      expect(jsonEncode(result), isNot(contains(friendScheduledId)));
      expect(jsonEncode(result), isNot(contains('room')));
      expect(jsonEncode(result), isNot(contains('later')));

      final single = rows(
        (await call('app_schedule', {
          'scheduledId': items.single['id'],
        }))['scheduledMessages'],
      );
      expect(single.single['id'], items.single['id']);
      for (final invalid in [
        {'scheduledId': friendScheduledId},
        {'scheduledId': 'not a valid id'},
      ]) {
        await expectLater(
          call('app_schedule', invalid),
          throwsA(isA<AgentAppToolException>()),
          reason: '$invalid',
        );
      }
    },
  );

  test('app_moments shows only AI-visible moments and filters by topic', () async {
    final feed = rows((await call('app_moments'))['moments']);
    expect(feed.map((moment) => moment['id']).toSet(), {
      friendMomentId,
      plainMomentId,
    });
    expect(jsonEncode(feed), isNot(contains(ownerSelfMomentId)));

    final tea = rows((await call('app_moments', {'topic': 'tea'}))['moments']);
    expect(tea.map((moment) => moment['id']), [friendMomentId]);
    final coffee = rows(
      (await call('app_moments', {'topic': 'coffee'}))['moments'],
    );
    expect(coffee, isEmpty);

    final comments = await call('app_moments', {'momentId': friendMomentId});
    expect(rows(comments['comments']), hasLength(1));
    expect(comments['commentCount'], 1);
    await expectLater(
      call('app_moments', {'momentId': ownerSelfMomentId}),
      throwsA(isA<AgentAppToolException>()),
    );
    for (final invalid in [
      {'limit': 21},
      {'afterSeq': -1},
      {'topic': 'x' * 31},
    ]) {
      await expectLater(
        call('app_moments', invalid),
        throwsA(isA<AgentAppToolException>()),
        reason: '$invalid',
      );
    }
  });

  test('app_memory_read returns only active owner-private memories', () async {
    final all = rows((await call('app_memory_read'))['memories']);
    expect(all.map((memory) => memory['id']).toSet(), {
      'mem-owner-t0',
      'mem-owner-t1',
    });
    final filtered = rows(
      (await call('app_memory_read', {'query': 'osmanthus'}))['memories'],
    );
    expect(filtered.map((memory) => memory['id']), ['mem-owner-t0']);
    final encoded = jsonEncode(all);
    expect(encoded, isNot(contains('pending')));
    expect(encoded, isNot(contains('t2')));
    expect(encoded, isNot(contains('group')));
    expect(encoded, isNot(contains('other')));
    await expectLater(
      call('app_memory_read', {'limit': 21}),
      throwsA(isA<AgentAppToolException>()),
    );
  });

  test('app_persona_read returns the launch owner card only', () async {
    final result = await call('app_persona_read');
    expect(result['aiId'], 'agent-ai');
    expect(result['version'], 1);
    expect(result['locked'], isFalse);
    final layers = (result['layers']! as Map).cast<String, Object?>();
    expect((layers['p0']! as Map)['name'], 'Xiao Jing');

    final missing = toolFor(
      launch(aiProfileId: 'other-ai'),
      'app_persona_read',
    );
    await expectLater(
      missing.execute(const {}, null, null),
      throwsA(isA<AgentAppToolException>()),
    );
  });

  test('app_persona_read clips long values and reports truncation', () async {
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
    final result = await call('app_persona_read');
    final layers = (result['layers']! as Map).cast<String, Object?>();
    final name = (layers['p0']! as Map)['name']! as String;
    expect(name.runes.length, lessThan(400));
    expect(result['truncated'], isTrue);
  });

  test('failures never expose internal details', () async {
    final broken = _BrokenDatabase();
    final brokenPorts = (
      database: broken,
      cipher: cipher,
      clock: clock,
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
    );
    const arguments = {
      'app_search': {'query': 'osmanthus'},
      'app_favorites': <String, dynamic>{},
      'app_schedule': <String, dynamic>{},
      'app_moments': <String, dynamic>{},
      'app_memory_read': <String, dynamic>{},
      'app_persona_read': <String, dynamic>{},
    };
    for (final tool in agentAppTools(brokenPorts, launch())) {
      await expectLater(
        tool.execute(arguments[tool.name]!, null, null),
        throwsA(
          isA<AgentAppToolException>().having(
            (error) => error.toString(),
            'message',
            allOf(
              startsWith(tool.name),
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
  test(
    'the composed factory drives a real supervisor run through app_search',
    () async {
      final supervisor = AgentCoreSupervisor(
        workspaceRoot: Directory('${directory.path}/workspaces'),
        resolveModel: (run) async => AgentModelConnection(
          model: const Model(
            id: 'fake-model',
            api: 'openai-completions',
            provider: 'fake',
            baseUrl: 'https://models.example/v1',
            contextWindow: 32768,
            maxTokens: 1024,
          ),
          stream: _ScriptedProvider([
            _Step.app('call-search', 'app_search', const {'query': 'osmanthus'}),
            _Step.text('found in the app'),
          ]).call,
          keyResolver: const HostKeyResolver(envRead: _noEnvironment),
        ),
        toolFactory: agentAppToolFactory(ports),
        audit: audit,
      );
      final prompts = <AgentApprovalPrompt>[];
      final session = await supervisor.create(
        AgentRunLaunch(
          id: 'run-tools',
          ownerId: 'owner',
          ai: AiId.parse('agent-ai'),
          aiAccountId: 'ai-account',
          conversationId: 'direct',
          sourceMessageId: 'source',
          text: 'search the app',
          policy: launch().policy,
          startedAt: clock.now(),
          hooks: AgentRunHooks(
            emit: (type, payload) async => events.add((type, payload)),
            requestApproval: (prompt) async {
              prompts.add(prompt);
              return AgentApprovalDecision.once;
            },
            readPolicy: () async => launch().policy,
            isSessionAllowed: (toolName) => false,
            isCancellationRequested: () => false,
          ),
        ),
      );
      final outcome = await session.run();
      expect(prompts.single.toolName, 'app_search');
      expect(prompts.single.tier, 'read');
      expect(outcome.status, AgentRunStatus.completed);
      expect(outcome.answer, 'found in the app');
      final result = events.lastWhere((event) => event.$1 == 'tool_result');
      expect(result.$2['isError'], isFalse);
      final summary = result.$2['resultSummary']! as String;
      expect(summary, contains('osmanthus latte'));
      expect(summary, contains(r'\"hits\"'));
      expect(summary, isNot(contains('flash')));
      expect(summary, isNot(contains('sk-live-secret')));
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

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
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
