import 'dart:convert';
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
      search: MessageSearchService(
        database: db,
        store: messages,
        blind: blind,
        cipher: cipher,
      ),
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
    expect(
      (await search(tokens['member'], query: {'q': 'x', 'unknown': '1'})).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {'q': 'x', 'tag': 't'})).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'q': 'x',
        'conversationId': 'not a valid id',
      })).status,
      400,
    );
  });

  test('only user-visible fields match; internal keys never do', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Visible fields',
    )).value;
    await sendMessage(group.id, tokens['member']!, 'v1', 'hello world');
    await sendMessage(group.id, tokens['member']!, 'v2', 'attachmentId');
    await sendMessage(group.id, tokens['member']!, 'v3', 'recalled');
    await sendMessage(group.id, tokens['member']!, 'v4', 'text');
    await sendMessage(group.id, tokens['member']!, 'v5', 'caption');
    for (final q in ['attachmentId', 'recalled', 'text', 'caption']) {
      final result = await search(tokens['member'], query: {'q': q});
      final seqs = hits(result).map((hit) => hit['seq'] as int).toList();
      // 只有正文里真的出现该词的消息命中；键名本身不产生命中。
      expect(seqs, [q == 'attachmentId' ? 2 : q == 'recalled' ? 3 : q == 'text' ? 4 : 5], reason: q);
    }
    // 附件可见文件名参与匹配，attachmentId 值不参与（直接落库，避免上传夹具）。
    await db.execute(
      'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
      "client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,'file',?,?)",
      [
        'visible-file',
        group.id,
        6,
        ids['member']!.value,
        'v6',
        cipher.encrypt(
          jsonEncode({
            'attachmentId': 'att-secret-token',
            'name': '季度报告.txt',
          }),
          aad: 'messages:body:visible-file',
        ),
        clock.now().toUtc().toIso8601String(),
      ],
    );
    await db.execute(
      'UPDATE message_heads SET seq=6 WHERE conversation_id=?',
      [group.id],
    );
    final byName = await search(tokens['member'], query: {'q': '季度报告'});
    expect(hits(byName).map((hit) => hit['seq']), [6]);
    final byAttachmentId = await search(tokens['member'], query: {
      'q': 'att-secret-token',
    });
    expect(hits(byAttachmentId), isEmpty);
  });

  test('conversationId filter scopes message search', () async {
    final first = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'First',
    )).value;
    final second = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Second',
    )).value;
    await sendMessage(first.id, tokens['member']!, 'c1', 'needle');
    await sendMessage(second.id, tokens['member']!, 'c2', 'needle');
    final filtered = await search(tokens['member'], query: {
      'q': 'needle',
      'conversationId': second.id,
    });
    expect(hits(filtered).single['conversationId'], second.id);
    // 续查游标绑定 conversationId：换会话筛选即 400。
    final paged = await search(tokens['member'], query: {
      'q': 'needle',
      'conversationId': second.id,
      'limit': '1',
      'paged': '1',
    });
    final cursor = (paged.json! as Map)['nextCursor'] as String?;
    if (cursor != null) {
      expect(
        (await search(tokens['member'], query: {
          'q': 'needle',
          'conversationId': first.id,
          'limit': '1',
          'paged': '1',
          'cursor': cursor,
        })).status,
        400,
      );
    }
  });

  test('v2 cursors are signed and bound to account/query/filters', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Cursor binding',
    )).value;
    for (var i = 0; i < 3; i++) {
      await sendMessage(group.id, tokens['member']!, 'cb$i', 'needle');
    }
    final first = await search(tokens['member'], query: {
      'q': 'needle',
      'limit': '1',
      'paged': '1',
    });
    final cursor = (first.json! as Map)['nextCursor']! as String;
    expect(cursor.startsWith('v2.'), true);
    // 篡改。
    expect(
      (await search(tokens['member'], query: {
        'q': 'needle',
        'limit': '1',
        'paged': '1',
        'cursor': '${cursor.substring(0, cursor.length - 2)}xy',
      })).status,
      400,
    );
    // 换账号。
    expect(
      (await search(tokens['other'], query: {
        'q': 'needle',
        'limit': '1',
        'paged': '1',
        'cursor': cursor,
      })).status,
      400,
    );
    // 换关键词。
    expect(
      (await search(tokens['member'], query: {
        'q': 'other',
        'limit': '1',
        'paged': '1',
        'cursor': cursor,
      })).status,
      400,
    );
    // 换筛选。
    expect(
      (await search(tokens['member'], query: {
        'q': 'needle',
        'limit': '1',
        'paged': '1',
        'cursor': cursor,
        'kind': 'text',
      })).status,
      400,
    );
    // 正确续查仍然有效。
    final next = await search(tokens['member'], query: {
      'q': 'needle',
      'limit': '1',
      'paged': '1',
      'cursor': cursor,
    });
    expect(next.status, 200);
    expect(hits(next).single['seq'], 2);
  });

  test('legacy v1 cursor is accepted only with identical query/filters',
      () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Legacy cursor',
    )).value;
    for (var i = 0; i < 3; i++) {
      await sendMessage(group.id, tokens['member']!, 'lc$i', 'needle');
    }
    String legacyCursor(int afterSeq) => base64Url.encode(
      utf8.encode(
        jsonEncode({
          'v': 1,
          'p': 'blind',
          'c': group.id,
          'a': afterSeq,
          'q': 'needle',
          's': null,
          'k': null,
          'f': null,
          't': null,
        }),
      ),
    );
    final resumed = await search(tokens['member'], query: {
      'q': 'needle',
      'limit': '1',
      'paged': '1',
      'cursor': legacyCursor(1),
    });
    expect(resumed.status, 200, reason: '${resumed.json}');
    expect(hits(resumed).single['seq'], 2);
    // 新发出的游标一律 v2。
    expect(
      ((resumed.json! as Map)['nextCursor'] as String?)?.startsWith('v2.'),
      anyOf(isNull, isTrue),
    );
    // 换关键词/筛选即拒绝。
    expect(
      (await search(tokens['member'], query: {
        'q': 'other',
        'limit': '1',
        'paged': '1',
        'cursor': legacyCursor(1),
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'q': 'needle',
        'kind': 'text',
        'limit': '1',
        'paged': '1',
        'cursor': legacyCursor(1),
      })).status,
      400,
    );
    // 带 conversationId 的新筛选不接受 v1 游标。
    expect(
      (await search(tokens['member'], query: {
        'q': 'needle',
        'conversationId': group.id,
        'limit': '1',
        'paged': '1',
        'cursor': legacyCursor(1),
      })).status,
      400,
    );
  });

  test('same-millisecond hits keep stable seq ordering across pages', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Same millisecond',
    )).value;
    // 同一 sent_at 下混合索引/未索引消息。
    await db.transaction((tx) async {
      for (var i = 1; i <= 6; i++) {
        await tx.execute(
          'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
          "client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,'text',?,?)",
          [
            'same-$i',
            group.id,
            i,
            ids['member']!.value,
            'same-c$i',
            cipher.encrypt(
              '{"text":"needle"}',
              aad: 'messages:body:same-$i',
            ),
            clock.now().toUtc().toIso8601String(),
          ],
        );
      }
      await tx.execute('INSERT INTO message_heads VALUES (?,6)', [group.id]);
    });
    final blind = BlindIndexService(database: db, cipher: cipher);
    for (var i = 1; i <= 6; i += 2) {
      await blind.indexMessage(
        messageId: 'same-$i',
        conversationId: group.id,
        body: {'text': 'needle'},
      );
    }
    final seen = <int>[];
    String? cursor;
    do {
      final page = await search(tokens['member'], query: {
        'q': 'needle',
        'limit': '2',
        'paged': '1',
        'cursor': ?cursor,
      });
      expect(page.status, 200, reason: '${page.json}');
      seen.addAll(hits(page).map((hit) => hit['seq'] as int));
      cursor = (page.json! as Map)['nextCursor'] as String?;
    } while (cursor != null);
    expect(seen, [1, 3, 5, 2, 4, 6]);
  });

  test('mid-search revocation, leave and join-floor take effect on continuation',
      () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Revocation',
      historyVisibility: HistoryVisibility.joined,
    )).value;
    await conversations.addMember(
      actorAccountId: ids['member']!.value,
      conversationId: group.id,
      memberAccountId: ids['other']!.value,
    );
    for (var i = 0; i < 4; i++) {
      await sendMessage(group.id, tokens['member']!, 'rv$i', 'needle');
    }
    final first = await search(tokens['other'], query: {
      'q': 'needle',
      'limit': '1',
      'paged': '1',
    });
    expect(hits(first), hasLength(1));
    final cursor = (first.json! as Map)['nextCursor'] as String?;
    expect(cursor, isNotNull);
    // 退群后续页不再返回任何内容。
    await conversations.leave(
      actorId: ids['other']!.value,
      conversationId: group.id,
    );
    final afterLeave = await search(tokens['other'], query: {
      'q': 'needle',
      'limit': '1',
      'paged': '1',
      'cursor': cursor!,
    });
    expect(afterLeave.status, 200);
    expect(hits(afterLeave), isEmpty);
    expect((afterLeave.json! as Map)['hasMore'], false);
    // 重新入群（joined 历史下界）只可见入群之后的消息。
    await conversations.addMember(
      actorAccountId: ids['member']!.value,
      conversationId: group.id,
      memberAccountId: ids['other']!.value,
    );
    await sendMessage(group.id, tokens['member']!, 'rv-new', 'needle');
    final rejoined = await search(tokens['other'], query: {
      'q': 'needle',
      'limit': '10',
      'paged': '1',
    });
    final seqs = hits(rejoined).map((hit) => hit['seq'] as int).toList();
    expect(seqs, [5]);
  });

  test('high-frequency token stays bounded and continues correctly', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'High frequency',
    )).value;
    const total = 12000;
    // 1.2 万条消息全部包含同一个高频 token：旧实现会先 GROUP BY 全量候选。
    await db.transaction((tx) async {
      for (var i = 1; i <= total; i++) {
        await tx.execute(
          'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
          "client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,'text',?,?)",
          [
            'hf-$i',
            group.id,
            i,
            ids['member']!.value,
            'hf-c$i',
            cipher.encrypt(
              '{"text":"common"}',
              aad: 'messages:body:hf-$i',
            ),
            clock.now().toUtc().toIso8601String(),
          ],
        );
      }
      await tx.execute('INSERT INTO message_heads VALUES (?,?)', [
        group.id,
        total,
      ]);
    });
    final blind = BlindIndexService(database: db, cipher: cipher);
    // 只索引一部分：未索引行由扫描阶段补齐，续查不能丢。
    for (var i = 1; i <= total; i += 3) {
      await blind.indexMessage(
        messageId: 'hf-$i',
        conversationId: group.id,
        body: {'text': 'common'},
      );
    }
    final service = MessageSearchService(
      database: db,
      store: messages,
      blind: blind,
      cipher: cipher,
    );
    final seen = <int>[];
    String? cursor;
    var pages = 0;
    do {
      final before = blind.debugRowsExamined;
      final page = await service.searchPage(
        accountId: ids['member']!.value,
        query: 'common',
        canRead: (_, _) async => true,
        firstVisibleSeq: (_, _) async => 1,
        conversationId: group.id,
        limit: 100,
        cursor: cursor,
      );
      expect(page.isOk, isTrue, reason: '${page.failureOrNull}');
      // 有界窗口：单个请求最多 20 页 × 200 行，不随全表候选数增长。
      expect(blind.debugRowsExamined - before, lessThanOrEqualTo(4000));
      final value = page.value;
      seen.addAll(
        (value['hits']! as List).map((hit) => (hit as Map)['seq'] as int),
      );
      cursor = value['nextCursor'] as String?;
      pages++;
      expect(pages, lessThan(200));
    } while (cursor != null);
    expect(seen.length, total);
    expect(seen.toSet().length, total);
    expect(seen.first, 1);
    expect(seen.last, total);
    // 高频路径走的是有界 seq 窗口，而不是全量 GROUP BY 锚点。
    expect(blind.debugWindowBatches, greaterThan(0));
    expect(blind.debugAnchorBatches, 0);
  });

  test('sparse high-frequency hits advance by last scanned seq', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Sparse',
    )).value;
    const total = 5000;
    await db.transaction((tx) async {
      for (var i = 1; i <= total; i++) {
        await tx.execute(
          'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
          "client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,'text',?,?)",
          [
            'sp-$i',
            group.id,
            i,
            ids['member']!.value,
            'sp-c$i',
            cipher.encrypt(
              i == total ? '{"text":"common"}' : '{"text":"other"}',
              aad: 'messages:body:sp-$i',
            ),
            clock.now().toUtc().toIso8601String(),
          ],
        );
      }
      await tx.execute('INSERT INTO message_heads VALUES (?,?)', [
        group.id,
        total,
      ]);
    });
    final blind = BlindIndexService(database: db, cipher: cipher);
    // 高频 token 出现在所有行（other 也含 common 的索引 token 由调用方构造），
    // 但只有最后一行正文匹配：验证游标按实际扫描位置推进而不是停在首页。
    for (var i = 1; i <= total; i++) {
      await blind.indexMessage(
        messageId: 'sp-$i',
        conversationId: group.id,
        body: {'text': 'common'},
      );
    }
    final service = MessageSearchService(
      database: db,
      store: messages,
      blind: blind,
      cipher: cipher,
    );
    final seen = <int>[];
    String? cursor;
    var pages = 0;
    do {
      final page = await service.searchPage(
        accountId: ids['member']!.value,
        query: 'common',
        canRead: (_, _) async => true,
        firstVisibleSeq: (_, _) async => 1,
        conversationId: group.id,
        limit: 10,
        cursor: cursor,
      );
      expect(page.isOk, isTrue);
      seen.addAll(
        (page.value['hits']! as List).map((hit) => (hit as Map)['seq'] as int),
      );
      cursor = page.value['nextCursor'] as String?;
      pages++;
      expect(pages, lessThan(50));
    } while (cursor != null);
    expect(seen, [total]);
  });
}
