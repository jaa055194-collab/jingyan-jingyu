import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/group_tools/group_collab_migrations.dart';
import 'package:jingyu_host/src/social/group_tools/group_collab_routes.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async =>
      'test:$password';

  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late ConversationService conversations;
  late FakeClock clock;
  late InMemoryAuditLog audit;
  late Pipeline pipeline;
  late Map<String, AccountId> ids;
  late Map<String, String> tokens;
  late String group;
  late String joinedGroup;
  var serial = 0;
  const password = 'group-chain-test-passphrase';

  Pipeline mounted() {
    final router = Router();
    mountGroupCollabRoutes(
      router,
      database: db,
      cipher: cipher,
      clock: clock,
      accounts: accounts,
      audit: audit,
    );
    return Pipeline(router: router, authenticate: DbAuthenticator(accounts).call);
  }

  Future<HostResponse> send(
    String method,
    String route, {
    String actor = 'owner',
    String? conversation,
    String chain = 'chain-1',
    Object? body,
    Map<String, String> query = const {},
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: route
          .replaceFirst('{conversationId}', conversation ?? group)
          .replaceFirst('{chainId}', chain),
      query: query,
      headers: {'authorization': 'Bearer ${tokens[actor]}'},
      body: body,
    ),
  );

  Future<Map<String, Object?>> createChain({
    String actor = 'owner',
    String? conversation,
    Map<String, Object?> body = const {
      'title': '周末羽毛球接龙',
      'note': '周六上午十点，体育馆',
    },
  }) async {
    final response = await send(
      'POST',
      Routes.groupChains,
      actor: actor,
      conversation: conversation,
      body: body,
    );
    expect(response.status, 201);
    return response.json as Map<String, Object?>;
  }

  List<Map<String, Object?>> entriesOf(Map<String, Object?> detail) => [
    for (final entry in detail['entries'] as List) entry as Map<String, Object?>,
  ];

  Future<Map<String, Object?>> detailOf(String chainId, {String actor = 'owner'}) async {
    final response = await send(
      'GET',
      Routes.groupChain,
      actor: actor,
      chain: chainId,
    );
    expect(response.status, 200);
    return response.json as Map<String, Object?>;
  }

  setUp(() async {
    serial = 0;
    directory = await Directory.systemTemp.createTemp('group-chain-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...socialMigrations,
        privateConversationMigration,
        ...groupCollabMigrations,
      ],
    );
    clock = FakeClock(DateTime.utc(2026, 11, 14, 9));
    cipher = AesGcmColumnCipher(List<int>.filled(32, 11));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ids = {};
    tokens = {};
    ids['owner'] = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value;
    tokens['owner'] = (await accounts.login(
      ids['owner']!,
      password,
      deviceName: 'owner device',
    )).value.accessToken;
    final admin = (await accounts.scope(tokens['owner']!)).value;
    for (final name in ['sender', 'third', 'late', 'outsider']) {
      ids[name] = (await admin.accounts.createHuman(
        displayName: name,
        password: password,
      )).value;
      tokens[name] = (await accounts.login(
        ids[name]!,
        password,
        deviceName: '$name device',
      )).value.accessToken;
    }
    conversations = ConversationService(
      database: db,
      clock: clock,
      headSeq: (tx, conversationId) async => 0,
      accountExists: (tx, id) async =>
          (await tx.query(
            'SELECT id FROM account WHERE id = ? AND disabled = 0',
            [id],
          )).isNotEmpty,
      newId: () => 'group-${++serial}',
    );
    group = (await conversations.createGroup(
      ownerAccountId: ids['owner']!.value,
      name: 'Group',
    )).value.id;
    joinedGroup = (await conversations.createGroup(
      ownerAccountId: ids['owner']!.value,
      name: 'Joined group',
      historyVisibility: HistoryVisibility.joined,
    )).value.id;
    for (final name in ['sender', 'third']) {
      for (final conversation in [group, joinedGroup]) {
        expect(
          (await conversations.addMember(
            actorAccountId: ids['owner']!.value,
            conversationId: conversation,
            memberAccountId: ids[name]!.value,
          )).isOk,
          isTrue,
        );
      }
    }
    audit = InMemoryAuditLog();
    pipeline = mounted();
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  test('create seals title/note and returns a host-owned detail', () async {
    final created = await createChain();
    final chainId = created['id'] as String;
    expect(created['conversationId'], group);
    expect(created['creatorId'], ids['owner']!.value);
    expect(created['title'], '周末羽毛球接龙');
    expect(created['note'], '周六上午十点，体育馆');
    expect(created['status'], 'open');
    expect(created['entryCount'], 0);
    expect(created['entries'], isEmpty);
    expect(created['createdAt'], clock.now().toUtc().toIso8601String());
    expect(created.containsKey('myEntry'), isFalse);

    final rows = await db.query('SELECT * FROM group_chains');
    expect(rows, hasLength(1));
    final raw = rows.single;
    expect(raw['title'] as String, startsWith('v1:'));
    expect(raw['note'] as String, startsWith('v1:'));
    expect(raw['title'] as String, isNot(contains('羽毛球')));
    expect(raw['note'] as String, isNot(contains('体育馆')));

    final entries = await audit.forTarget('groupChain', chainId);
    expect(entries, hasLength(1));
    expect(entries.single.action, 'group.chain.create');
    expect(entries.single.actorId, ids['owner']!.value);
    expect(entries.single.targetKind, 'groupChain');
    expect(entries.single.meta, {'conversationId': group});
    final encoded = jsonEncode([for (final entry in entries) entry.meta]);
    expect(encoded, isNot(contains('羽毛球')));
    expect(encoded, isNot(contains('体育馆')));

    expect(
      await db.query(
        'SELECT version FROM schema_migrations WHERE version IN (320, 321) ORDER BY version',
      ),
      [
        {'version': 320},
        {'version': 321},
      ],
    );
  });

  test('create validates title, note, deadline and body whitelist', () async {
    final tooLongTitle = List.filled(101, '标').join();
    final tooLongNote = List.filled(501, '注').join();
    final cases = <Map<String, Object?>>[
      {'title': ''},
      {'title': '   '},
      {'title': tooLongTitle},
      {'title': 'Q', 'note': tooLongNote},
      {'title': 'Q', 'note': 7},
      {'title': 7},
      {'title': 'Q', 'extra': true},
      {'title': 'Q', 'closesAt': 'tomorrow'},
      {'title': 'Q', 'closesAt': '2026-11-20T00:00:00'},
      {
        'title': 'Q',
        'closesAt': clock.now().toUtc().subtract(const Duration(minutes: 1)).toIso8601String(),
      },
      {
        'title': 'Q',
        'closesAt': clock.now().toUtc().add(const Duration(days: 366)).toIso8601String(),
      },
      <String, Object?>{},
    ];
    for (final body in cases) {
      expect(
        (await send('POST', Routes.groupChains, body: body)).status,
        400,
        reason: '$body',
      );
    }
    expect(
      (await send(
        'POST',
        Routes.groupChains,
        actor: 'outsider',
        body: {'title': 'Valid'},
      )).status,
      404,
    );
    expect(await db.query('SELECT * FROM group_chains'), isEmpty);
    expect(audit.entries, isEmpty);
  });

  test('entries keep host-assigned stable positions', () async {
    final created = await createChain();
    final chainId = created['id'] as String;
    var response = await send(
      'POST',
      Routes.groupChainEntries,
      actor: 'sender',
      chain: chainId,
      body: {'text': '第一个报名'},
    );
    expect(response.status, 200);
    var detail = response.json as Map<String, Object?>;
    expect(detail['entryCount'], 1);
    expect((detail['myEntry'] as Map)['position'], 1);
    expect((detail['myEntry'] as Map)['text'], '第一个报名');

    clock.advance(const Duration(minutes: 1));
    response = await send(
      'POST',
      Routes.groupChainEntries,
      actor: 'third',
      chain: chainId,
      body: {'text': '第二个报名'},
    );
    detail = response.json as Map<String, Object?>;
    expect(detail['entryCount'], 2);
    expect([for (final entry in entriesOf(detail)) entry['position']], [1, 2]);
    expect([for (final entry in entriesOf(detail)) entry['accountId']], [
      ids['sender']!.value,
      ids['third']!.value,
    ]);

    // Replacing text keeps the existing position and only bumps updatedAt.
    clock.advance(const Duration(minutes: 5));
    response = await send(
      'POST',
      Routes.groupChainEntries,
      actor: 'sender',
      chain: chainId,
      body: {'text': '第一个报名（改）'},
    );
    detail = response.json as Map<String, Object?>;
    expect(detail['entryCount'], 2);
    final first = entriesOf(detail).first;
    expect(first['position'], 1);
    expect(first['text'], '第一个报名（改）');
    expect(first['createdAt'], '2026-11-14T09:00:00.000Z');
    expect(first['updatedAt'], '2026-11-14T09:06:00.000Z');
    expect((detail['myEntry'] as Map)['id'], first['id']);

    // The owner reading the chain sees no myEntry; the list row shows theirs.
    final ownerView = await detailOf(chainId);
    expect(ownerView.containsKey('myEntry'), isFalse);
    expect(entriesOf(ownerView), hasLength(2));
    final list = (await send('GET', Routes.groupChains, actor: 'third')).json
        as Map<String, Object?>;
    final item = (list['items'] as List).single as Map<String, Object?>;
    expect(item['entryCount'], 2);
    expect((item['myEntry'] as Map)['position'], 2);
    expect((item['myEntry'] as Map)['text'], '第二个报名');
    final ownerList = (await send('GET', Routes.groupChains)).json
        as Map<String, Object?>;
    expect(((ownerList['items'] as List).single as Map).containsKey('myEntry'), isFalse);

    final raw = await db.query(
      "SELECT text FROM group_chain_entries WHERE position = 1",
    );
    expect(raw.single['text'] as String, startsWith('v1:'));
    expect(raw.single['text'] as String, isNot(contains('报名')));
    final encoded = jsonEncode([
      for (final entry in await audit.forTarget('groupChain', chainId)) entry.meta,
    ]);
    expect(encoded, isNot(contains('报名')));
  });

  test('repeated and concurrent joins never duplicate or collide positions', () async {
    final created = await createChain();
    final chainId = created['id'] as String;
    // Same request twice: one entry, same row, same position.
    final first = (await send(
      'POST',
      Routes.groupChainEntries,
      actor: 'sender',
      chain: chainId,
      body: {'text': '我来'},
    )).json as Map<String, Object?>;
    final second = (await send(
      'POST',
      Routes.groupChainEntries,
      actor: 'sender',
      chain: chainId,
      body: {'text': '我来'},
    )).json as Map<String, Object?>;
    expect(second['entryCount'], 1);
    expect((second['myEntry'] as Map)['position'], 1);
    expect((second['myEntry'] as Map)['id'], (first['myEntry'] as Map)['id']);
    expect(
      await db.query(
        "SELECT id FROM group_chain_entries WHERE chain_id = ? AND account_id = ?",
        [chainId, ids['sender']!.value],
      ),
      hasLength(1),
    );

    // Concurrent joins from two members are serialized: positions 2 and 3.
    final responses = await Future.wait([
      send(
        'POST',
        Routes.groupChainEntries,
        actor: 'third',
        chain: chainId,
        body: {'text': '第三'},
      ),
      send(
        'POST',
        Routes.groupChainEntries,
        actor: 'owner',
        chain: chainId,
        body: {'text': '第四'},
      ),
    ]);
    for (final response in responses) {
      expect(response.status, 200);
    }
    final entries = await db.query(
      'SELECT account_id, position FROM group_chain_entries WHERE chain_id = ? ORDER BY position',
      [chainId],
    );
    expect([for (final row in entries) row['position']], [1, 2, 3]);
    expect({for (final row in entries) row['account_id']}, {
      ids['sender']!.value,
      ids['third']!.value,
      ids['owner']!.value,
    });
  });

  test('entries are bounded to 1-200 characters after trim', () async {
    final created = await createChain();
    final chainId = created['id'] as String;
    for (final body in <Object?>[
      null,
      <String, Object?>{},
      {'text': ''},
      {'text': '   '},
      {'text': List.filled(201, '字').join()},
      {'text': 7},
      {'text': 'ok', 'extra': true},
    ]) {
      expect(
        (await send(
          'POST',
          Routes.groupChainEntries,
          chain: chainId,
          body: body,
        )).status,
        400,
        reason: '$body',
      );
    }
    expect(await db.query('SELECT * FROM group_chain_entries'), isEmpty);
    expect(
      (await send(
        'POST',
        Routes.groupChainEntries,
        chain: chainId,
        body: {'text': List.filled(200, '字').join()},
      )).status,
      200,
    );
  });

  test('closed chains reject appends and revokes, reads stay readable', () async {
    final created = await createChain(actor: 'sender', body: {'title': '关龙'});
    final chainId = created['id'] as String;
    await send(
      'POST',
      Routes.groupChainEntries,
      actor: 'sender',
      chain: chainId,
      body: {'text': '报名'},
    );
    expect(
      (await send('PATCH', Routes.groupChain, actor: 'third', chain: chainId, body: {'action': 'close'})).status,
      403,
    );
    for (final body in <Object?>[null, {}, {'action': 'open'}, {'action': 'close', 'x': 1}]) {
      expect(
        (await send('PATCH', Routes.groupChain, actor: 'sender', chain: chainId, body: body)).status,
        400,
        reason: '$body',
      );
    }
    var response = await send(
      'PATCH',
      Routes.groupChain,
      actor: 'sender',
      chain: chainId,
      body: {'action': 'close'},
    );
    expect(response.status, 200);
    var detail = response.json as Map<String, Object?>;
    expect(detail['status'], 'closed');
    expect(detail['closedAt'], clock.now().toUtc().toIso8601String());

    response = await send(
      'PATCH',
      Routes.groupChain,
      actor: 'sender',
      chain: chainId,
      body: {'action': 'close'},
    );
    expect(response.status, 200);
    final closeAudits = (await audit.forTarget('groupChain', chainId))
        .where((entry) => entry.action == 'group.chain.close');
    expect(closeAudits, hasLength(1));

    expect(
      (await send(
        'POST',
        Routes.groupChainEntries,
        actor: 'third',
        chain: chainId,
        body: {'text': '来不及了'},
      )).status,
      409,
    );
    expect(
      (await send('DELETE', Routes.groupChainEntries, actor: 'sender', chain: chainId)).status,
      409,
    );
    detail = await detailOf(chainId, actor: 'sender');
    expect(detail['entryCount'], 1);
    expect((detail['myEntry'] as Map)['text'], '报名');

    // The group owner may close another member's chain.
    final ownerClosed = await createChain(actor: 'third', body: {'title': '群主关龙'});
    expect(
      (await send(
        'PATCH',
        Routes.groupChain,
        chain: ownerClosed['id'] as String,
        body: {'action': 'close'},
      )).status,
      200,
    );
  });

  test('deadline closes a chain but keeps entries readable', () async {
    final closesAt = clock.now().toUtc().add(const Duration(minutes: 1));
    final created = await createChain(body: {
      'title': '截止接龙',
      'closesAt': closesAt.toIso8601String(),
    });
    final chainId = created['id'] as String;
    expect(
      (await send(
        'POST',
        Routes.groupChainEntries,
        chain: chainId,
        body: {'text': '先报名'},
      )).status,
      200,
    );
    clock.advance(const Duration(minutes: 5));
    expect(
      (await send(
        'POST',
        Routes.groupChainEntries,
        actor: 'sender',
        chain: chainId,
        body: {'text': '晚了一步'},
      )).status,
      409,
    );
    final detail = await detailOf(chainId);
    expect(detail['status'], 'closed');
    expect(detail['closedAt'], isNull);
    expect(detail['entryCount'], 1);
  });

  test('revoke entry is idempotent and audited once', () async {
    final created = await createChain();
    final chainId = created['id'] as String;
    await send(
      'POST',
      Routes.groupChainEntries,
      actor: 'sender',
      chain: chainId,
      body: {'text': '退出'},
    );
    var response = await send(
      'DELETE',
      Routes.groupChainEntries,
      actor: 'sender',
      chain: chainId,
    );
    expect(response.status, 200);
    var detail = response.json as Map<String, Object?>;
    expect(detail['entryCount'], 0);
    response = await send(
      'DELETE',
      Routes.groupChainEntries,
      actor: 'sender',
      chain: chainId,
    );
    expect(response.status, 200);
    detail = response.json as Map<String, Object?>;
    expect(detail['entryCount'], 0);
    final revokes = (await audit.forTarget('groupChain', chainId))
        .where((entry) => entry.action == 'group.chain.entry.revoke');
    expect(revokes, hasLength(1));
  });

  test('delete cascades entries and is restricted to creator or owner', () async {
    final created = await createChain(actor: 'sender', body: {'title': '待删除接龙'});
    final chainId = created['id'] as String;
    await send(
      'POST',
      Routes.groupChainEntries,
      actor: 'sender',
      chain: chainId,
      body: {'text': '一'},
    );
    await send(
      'POST',
      Routes.groupChainEntries,
      actor: 'third',
      chain: chainId,
      body: {'text': '二'},
    );
    expect((await db.query('SELECT * FROM group_chain_entries')), hasLength(2));

    expect(
      (await send('DELETE', Routes.groupChain, actor: 'third', chain: chainId)).status,
      403,
    );
    expect(
      (await send('DELETE', Routes.groupChain, actor: 'outsider', chain: chainId)).status,
      404,
    );
    final response = await send(
      'DELETE',
      Routes.groupChain,
      actor: 'sender',
      chain: chainId,
    );
    expect(response.status, 200);
    expect(response.json, {'removed': true});
    expect(await db.query('SELECT * FROM group_chains'), isEmpty);
    expect(await db.query('SELECT * FROM group_chain_entries'), isEmpty);
    expect((await send('GET', Routes.groupChain, chain: chainId)).status, 404);
    expect(
      (await audit.forTarget('groupChain', chainId))
          .map((entry) => entry.action)
          .toList(),
      ['group.chain.create', 'group.chain.entry', 'group.chain.entry', 'group.chain.delete'],
    );
    final encoded = jsonEncode([
      for (final entry in await audit.forTarget('groupChain', chainId)) entry.meta,
    ]);
    expect(encoded, isNot(contains('待删除')));
  });

  test('non-members get 404 everywhere and change nothing', () async {
    final created = await createChain();
    final chainId = created['id'] as String;
    final requests = <(String, String, Object?)>[
      ('GET', Routes.groupChains, null),
      ('GET', Routes.groupChain, null),
      ('PATCH', Routes.groupChain, {'action': 'close'}),
      ('DELETE', Routes.groupChain, null),
      ('POST', Routes.groupChainEntries, {'text': '越权'}),
      ('DELETE', Routes.groupChainEntries, null),
    ];
    for (final request in requests) {
      expect(
        (await send(
          request.$1,
          request.$2,
          actor: 'outsider',
          chain: chainId,
          body: request.$3,
        )).status,
        404,
        reason: '${request.$1} ${request.$2}',
      );
    }
    expect(
      (await send('GET', Routes.groupChain, chain: 'missing-chain')).status,
      404,
    );
    expect(
      (await send('GET', Routes.groupChains, conversation: 'no-group')).status,
      404,
    );
    expect(await db.query('SELECT * FROM group_chain_entries'), isEmpty);
    expect(
      (await db.query('SELECT closed_at FROM group_chains')).single['closed_at'],
      isNull,
    );
  });

  test("history_visibility='joined' hides chains created before joining", () async {
    final created = await createChain(
      conversation: joinedGroup,
      body: {'title': '加入前接龙'},
    );
    final chainId = created['id'] as String;
    clock.advance(const Duration(minutes: 5));
    expect(
      (await conversations.addMember(
        actorAccountId: ids['owner']!.value,
        conversationId: joinedGroup,
        memberAccountId: ids['late']!.value,
      )).isOk,
      isTrue,
    );
    expect(
      (await send('GET', Routes.groupChains, actor: 'late', conversation: joinedGroup)).json,
      {'items': <Object?>[]},
    );
    for (final request in <(String, String, Object?)>[
      ('GET', Routes.groupChain, null),
      ('POST', Routes.groupChainEntries, {'text': '越权'}),
      ('DELETE', Routes.groupChainEntries, null),
      ('PATCH', Routes.groupChain, {'action': 'close'}),
      ('DELETE', Routes.groupChain, null),
    ]) {
      expect(
        (await send(
          request.$1,
          request.$2,
          actor: 'late',
          conversation: joinedGroup,
          chain: chainId,
          body: request.$3,
        )).status,
        404,
        reason: request.$1,
      );
    }
    expect(
      (await send(
        'GET',
        Routes.groupChain,
        actor: 'sender',
        conversation: joinedGroup,
        chain: chainId,
      )).status,
      200,
    );
    final newer = await createChain(
      actor: 'late',
      conversation: joinedGroup,
      body: {'title': '加入后接龙'},
    );
    final visible = (await send(
      'GET',
      Routes.groupChains,
      actor: 'late',
      conversation: joinedGroup,
    )).json as Map<String, Object?>;
    expect([for (final item in visible['items'] as List) (item as Map)['id']], [newer['id']]);
  });

  test('list is newest first and limit/query/bodies are validated', () async {
    final first = await createChain(body: {'title': '先'});
    clock.advance(const Duration(minutes: 1));
    final second = await createChain(body: {'title': '后'});
    final list = (await send('GET', Routes.groupChains)).json as Map<String, Object?>;
    expect([
      for (final item in list['items'] as List) (item as Map)['id'],
    ], [second['id'], first['id']]);
    for (final limit in ['0', '51', 'abc', '-1']) {
      expect(
        (await send('GET', Routes.groupChains, query: {'limit': limit})).status,
        400,
        reason: limit,
      );
    }
    expect(
      (await send('GET', Routes.groupChains, query: {'unknown': '1'})).status,
      400,
    );
    expect(
      (await send('GET', Routes.groupChains, query: {'limit': '1'})).status,
      200,
    );
    expect(
      (await send('GET', Routes.groupChains, body: <String, Object?>{})).status,
      400,
    );
    expect(
      (await send('GET', Routes.groupChain, chain: first['id'] as String, query: {'limit': '1'})).status,
      400,
    );
  });
}
