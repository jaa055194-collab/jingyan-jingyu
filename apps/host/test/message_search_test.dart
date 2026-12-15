import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/search.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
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
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late SqliteMessageStore messages;
  late ConversationService conversations;
  late Pipeline pipeline;
  late FakeClock clock;
  late Map<String, AccountId> ids;
  late Map<String, String> tokens;
  const password = 'ack-boundary-test-password';

  Future<HostResponse> search(
    String? bearer, {
    Map<String, String> query = const {},
  }) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: Routes.search,
      query: query,
      headers: {if (bearer != null) 'authorization': 'Bearer $bearer'},
    ),
  );

  Future<HostResponse> sendMessage(
    String conversationId,
    String bearer,
    String clientMsgId,
    String text, {
    String kind = 'text',
  }) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: Routes.messages.replaceFirst('{conversationId}', conversationId),
      headers: {'authorization': 'Bearer $bearer'},
      body: {
        'clientMsgId': clientMsgId,
        'kind': kind,
        'body': {'text': text},
      },
    ),
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('message-search-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        privateConversationMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 11, 14, 9));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ids = {};
    tokens = {};
    ids['admin'] = (await accounts.bootstrapAdmin(
      displayName: 'Admin',
      password: password,
    )).value;
    final adminLogin = (await accounts.login(
      ids['admin']!,
      password,
      deviceName: 'admin device',
    )).value;
    final admin = (await accounts.scope(adminLogin.accessToken)).value;
    ids['member'] = (await admin.accounts.createHuman(
      displayName: 'Member',
      password: password,
    )).value;
    ids['other'] = (await admin.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value;
    for (final name in ['member', 'other']) {
      tokens[name] = (await accounts.login(
        ids[name]!,
        password,
        deviceName: '$name device',
      )).value.accessToken;
    }
    messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    conversations = ConversationService(
      database: db,
      clock: clock,
      headSeq: (tx, id) async {
        final rows = await tx.query(
          'SELECT seq FROM message_heads WHERE conversation_id = ?',
          [id],
        );
        return rows.isEmpty ? 0 : rows.single['seq'] as int;
      },
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    final membership = CombinedMembership(
      db: db,
      group: conversations,
      direct: PrivateConversations(db: db, clock: clock),
    );
    final router = Router();
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'search-test')
      ..provide<HistoryMembershipCheck>(membership, owner: 'search-test');
    final blind = BlindIndexService(database: db, cipher: cipher);
    final module = MessagesModule(
      store: messages,
      authenticate: DbAuthenticator(accounts).call,
      search: MessageSearchService(database: db, store: messages, blind: blind),
      blind: blind,
      clock: clock,
    );
    await module.configure(services);
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
      onError: (error, stack, request) =>
          Error.throwWithStackTrace(error, stack),
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  List<Map<String, Object?>> hits(HostResponse response) =>
      ((response.json! as Map)['hits'] as List).cast<Map<String, Object?>>();

  test('a single character or infix beyond row 4000 is searchable', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Long history',
    )).value;
    await db.transaction((tx) async {
      for (var i = 1; i <= 4499; i++) {
        await tx.execute('''INSERT INTO messages(message_id,conversation_id,seq,
sender_id,client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,'text',?,?)''', [
          'm$i', group.id, i, ids['member']!.value, 'c$i',
          cipher.encrypt('{"text":"other"}', aad: 'messages:body:m$i'),
          clock.now().toIso8601String(),
        ]);
      }
      await tx.execute('INSERT INTO message_heads VALUES (?,4499)', [group.id]);
    });
    await sendMessage(group.id, tokens['member']!, 'end', '鲸落 moonbeam');
    for (final q in ['鲸', 'moonbeam']) {
      final result = await search(tokens['member'], query: {
        'q': q, 'kind': 'text', 'senderId': ids['member']!.value,
        'from': clock.now().toIso8601String(), 'limit': '1', 'paged': '1',
      });
      expect(hits(result).map((hit) => hit['seq']), [4500], reason: q);
    }
    // English infixes are not indexed; the bounded scan needs its cursor.
    final infix = <int>[];
    String? cursor;
    do {
      final result = await search(tokens['member'], query: {
        'q': 'onBEa', 'kind': 'text', 'senderId': ids['member']!.value,
        'from': clock.now().toIso8601String(), 'limit': '1',
        'paged': '1', 'cursor': ?cursor,
      });
      infix.addAll(hits(result).map((hit) => hit['seq'] as int));
      cursor = (result.json! as Map)['nextCursor'] as String?;
    } while (cursor != null);
    expect(infix, contains(4500));
    // A legacy unindexed match beyond one request's scan budget remains
    // reachable through the stable cursor.
    await db.execute(
      '''INSERT INTO messages(message_id,conversation_id,seq,sender_id,client_msg_id,kind,body,sent_at)
VALUES(?,?,?,?,?,'text',?,?)''',
      [
        'legacy',
        group.id,
        4501,
        ids['member']!.value,
        'legacy-client',
        cipher.encrypt('{"text":"legacy"}', aad: 'messages:body:legacy'),
        clock.now().toIso8601String(),
      ],
    );
    await db.execute('UPDATE message_heads SET seq=4501 WHERE conversation_id=?', [
      group.id,
    ]);
    final page = await search(tokens['member'], query: {
      'q': 'legacy', 'paged': '1',
    });
    expect(hits(page), isEmpty);
    expect((page.json! as Map)['hasMore'], true);
    final more = await search(tokens['member'], query: {
      'q': 'legacy', 'paged': '1',
      'cursor': (page.json! as Map)['nextCursor'] as String,
    });
    expect(hits(more).single['seq'], 4501);
    expect((more.json! as Map)['hasMore'], false);
  });

  test('indexed and unindexed hits page without duplicates', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value, name: 'Paging',
    )).value;
    for (var i = 0; i < 5; i++) {
      await sendMessage(group.id, tokens['member']!, 's$i', 'needle');
    }
    await db.execute('DELETE FROM message_search_tokens WHERE message_id IN '
        '(SELECT message_id FROM messages WHERE seq IN (2,4))');
    final seen = <int>[];
    String? cursor;
    do {
      final response = await search(tokens['member'], query: {
        'q': 'needle', 'limit': '2', 'paged': '1', 'cursor': ?cursor,
      });
      final data = response.json! as Map;
      expect(hits(response).length, lessThanOrEqualTo(2));
      seen.addAll(hits(response).map((hit) => hit['seq'] as int));
      expect(data['hasMore'], isNotNull);
      cursor = data['nextCursor'] as String?;
      expect(data['hasMore'], cursor != null);
      expect(seen.length, lessThanOrEqualTo(5));
    } while (cursor != null);
    expect(seen, unorderedEquals([1,2,3,4,5]));
    final legacy = await search(tokens['member'], query: {'q': 'needle'});
    expect((legacy.json! as Map).keys, ['hits']);
    expect((await search(tokens['member'], query: {
      'q': 'needle', 'paged': '2',
    })).status, 400);
    expect((await search(tokens['member'], query: {
      'q': 'needle', 'cursor': 'junk',
    })).status, 400);
  });

  test('a common indexed word only checks each conversation once per page', () async {
    for (var i = 0; i < 10; i++) {
      final row = (await messages.append(conversationId: 'a', senderId: 'b',
        clientMsgId: 'c$i', kind: MessageKind.text, body: {'text':'common'})).value.message;
      await BlindIndexService(database: db, cipher: cipher).indexMessage(
        messageId: row.messageId, conversationId: 'a', body: row.body);
    }
    var reads = 0;
    final result = await MessageSearchService(database: db, store: messages,
      blind: BlindIndexService(database: db, cipher: cipher)).search(
      accountId: 'b', query: 'common', limit: 3,
      canRead: (_, _) async { reads++; return true; },
      firstVisibleSeq: (_, _) async => 1,
    );
    expect(result.value, hasLength(3));
    expect(reads, 1);
  });

  test(
    'search only returns messages in conversations the caller can read',
    () async {
      final own = (await conversations.createGroup(
        ownerAccountId: ids['member']!.value,
        name: 'Own group',
      )).value;
      await sendMessage(own.id, tokens['member']!, 's1', '项目代号鲸落');
      final foreign = (await conversations.createGroup(
        ownerAccountId: ids['other']!.value,
        name: 'Foreign group',
      )).value;
      await sendMessage(foreign.id, tokens['other']!, 's2', '项目代号鲸落');

      final found = await search(tokens['member'], query: {'q': '鲸落'});
      expect(found.status, 200);
      expect(hits(found), hasLength(1));
      expect(hits(found).single['conversationId'], own.id);
      expect(hits(found).single['mode'], 'blind');

      final filteredOut = await search(
        tokens['member'],
        query: {'q': '鲸落', 'senderId': ids['other']!.value},
      );
      expect(hits(filteredOut), isEmpty);

      final kindFiltered = await search(
        tokens['member'],
        query: {'q': '鲸落', 'kind': 'image'},
      );
      expect(hits(kindFiltered), isEmpty);
    },
  );

  test('joined history hides messages sent before joining', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Joined group',
      historyVisibility: HistoryVisibility.joined,
    )).value;
    await sendMessage(group.id, tokens['member']!, 'old', '入群前的旧秘密');
    await conversations.addMember(
      actorAccountId: ids['member']!.value,
      conversationId: group.id,
      memberAccountId: ids['other']!.value,
    );
    await sendMessage(group.id, tokens['member']!, 'new', '入群后的新秘密');

    final old = await search(tokens['other'], query: {'q': '旧秘密'});
    expect(hits(old), isEmpty);
    final fresh = await search(tokens['other'], query: {'q': '新秘密'});
    expect(hits(fresh), hasLength(1));
  });

  test('anonymous and malformed searches are rejected', () async {
    expect((await search(null, query: {'q': 'x'})).status, 401);
    expect((await search(tokens['member'], query: const {})).status, 400);
    expect((await search(tokens['member'], query: {'q': '  '})).status, 400);
    expect(
      (await search(tokens['member'], query: {'q': 'x', 'limit': '0'})).status,
      400,
    );
    expect(
      (await search(
        tokens['member'],
        query: {'q': 'x', 'limit': '101'},
      )).status,
      400,
    );
    expect(
      (await search(
        tokens['member'],
        query: {'q': 'x', 'kind': 'nope'},
      )).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {'q': 'x', 'from': 'bad'})).status,
      400,
    );
  });
}
