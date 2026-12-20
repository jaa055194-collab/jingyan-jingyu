import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/favorite_blind_index.dart';
import 'package:jingyu_host/src/messages/favorites.dart';
import 'package:jingyu_host/src/messages/search.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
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

Future<({int freeBytes, int totalBytes})> _ampleDisk() async =>
    (freeBytes: 1 << 40, totalBytes: 1 << 40);

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AccountsDomain accounts;
  late SqliteMessageStore store;
  late ConversationService conversations;
  late PrivateConversations direct;
  late ContentReferenceService refs;
  late AttachmentService attachments;
  late FavoritesService favorites;
  late MomentService moments;
  late Pipeline pipeline;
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

  Future<HostResponse> send(
    String conversationId,
    String bearer,
    String clientMsgId,
    Map<String, Object?> body, {
    String kind = 'text',
  }) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: Routes.messages.replaceFirst('{conversationId}', conversationId),
      headers: {'authorization': 'Bearer $bearer'},
      body: {'clientMsgId': clientMsgId, 'kind': kind, 'body': body},
    ),
  );

  Future<String> upload({
    required String owner,
    required String conversationId,
    required String mime,
    required String text,
    String kind = 'text',
  }) async {
    final bytes = utf8.encode(text);
    final init = await attachments.initiateUpload(
      ownerAccountId: owner,
      mime: mime,
      size: bytes.length,
      kind: kind,
      conversationId: conversationId,
    );
    expect(init.isOk, isTrue, reason: 'initiate');
    final uploadId = init.value['uploadId'] as String;
    expect(
      (await attachments.uploadChunk(
        ownerAccountId: owner,
        uploadId: uploadId,
        index: 0,
        bytes: bytes,
      )).isOk,
      isTrue,
    );
    final done = await attachments.completeUpload(
      ownerAccountId: owner,
      uploadId: uploadId,
    );
    expect(done.isOk, isTrue, reason: 'complete');
    return done.value['id'] as String;
  }

  Future<void> makeFriends(String a, String b) async {
    final pair = a.compareTo(b) < 0 ? [a, b] : [b, a];
    await db.execute(
      'INSERT INTO friendships(account_low, account_high, created_at) '
      'VALUES (?, ?, ?)',
      [...pair, clock.now().toUtc().millisecondsSinceEpoch],
    );
  }

  Future<void> block(String blocker, String target) async {
    await db.execute(
      'INSERT INTO account_blocks(blocker, target, created_at) VALUES (?, ?, ?)',
      [blocker, target, clock.now().toUtc().millisecondsSinceEpoch],
    );
  }

  Map<String, Object?> body(HostResponse response) =>
      (response.json! as Map).cast<String, Object?>();

  List<Map<String, Object?>> hits(HostResponse response) =>
      (body(response)['hits']! as List).cast<Map<String, Object?>>();

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('search-domains-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 21, 9));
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
    for (final name in ['member', 'other', 'third']) {
      ids[name] = (await admin.accounts.createHuman(
        displayName: name == 'member'
            ? 'Member'
            : name == 'other'
            ? 'Other'
            : 'Third',
        password: password,
      )).value;
      tokens[name] = (await accounts.login(
        ids[name]!,
        password,
        deviceName: '$name device',
      )).value.accessToken;
    }
    refs = ContentReferenceService(database: db, cipher: cipher, clock: clock);
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${dir.path}/media',
      clock: clock,
      diskSpace: _ampleDisk,
    )..references = refs;
    store = SqliteMessageStore(
      database: db,
      cipher: cipher,
      clock: clock,
      references: refs,
    );
    direct = PrivateConversations(db: db, clock: clock);
    conversations = ConversationService(
      database: db,
      clock: clock,
      cipher: cipher,
      headSeq: store.headSeqInTransaction,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    final membership = CombinedMembership(
      db: db,
      group: conversations,
      direct: direct,
      groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction:
          conversations.firstVisibleSeqInTransaction,
    );
    moments = MomentService(
      database: db,
      cipher: cipher,
      clock: clock,
      references: refs,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    refs.configure(
      firstVisibleSeqInTransaction: membership.firstVisibleSeqInTransaction,
      canRead: membership.canRead,
      momentVisibleInTransaction: moments.visibleMomentInTransaction,
    );
    final blind = BlindIndexService(database: db, cipher: cipher);
    favorites = FavoritesService(
      database: db,
      cipher: cipher,
      clock: clock,
      blind: FavoriteBlindIndexService(database: db, cipher: cipher),
    );
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'test')
      ..provide<HistoryMembershipCheck>(membership, owner: 'test');
    final module = MessagesModule(
      store: store,
      authenticate: DbAuthenticator(accounts).call,
      search: MessageSearchService(
        database: db,
        store: store,
        blind: blind,
        cipher: cipher,
      ),
      blind: blind,
      favorites: favorites,
      attachments: attachments,
      references: refs,
      // 依赖倒置端口：动态域搜索复用 MomentService 可见性；会话域的 owner-AI
      // 直聊可见性沿用 OwnerAiDirectConsent 的标签裁决（与 composition 一致）。
      momentSearch: moments.searchPage,
      ownerAiDirectReadable: (tx, conversationId, accountId) async {
        final tag = await OwnerAiDirectConsent.tagInTx(tx, conversationId);
        return tag == null ||
            await OwnerAiDirectConsent.taggedReadInTx(tx, tag, accountId);
      },
      database: db,
      cipher: cipher,
      clock: clock,
    );
    await module.configure(services);
    final router = Router();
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
    await dir.delete(recursive: true);
  });

  test('conversation domain matches current members only, filters and pages',
      () async {
    final alpha = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Alpha Team',
    )).value;
    final foreign = (await conversations.createGroup(
      ownerAccountId: ids['other']!.value,
      name: 'Alpha Foreign',
    )).value;
    await makeFriends(ids['member']!.value, ids['other']!.value);
    final dm = (await direct.open(
      actorId: ids['member']!.value,
      targetId: ids['other']!.value,
    )).value;
    expect(dm.id, isNotEmpty);

    final all = await search(tokens['member'], query: {
      'type': 'conversation',
      'q': 'alpha',
      'paged': '1',
    });
    expect(all.status, 200, reason: '${all.json}');
    expect(hits(all), hasLength(1));
    expect(hits(all).single.keys.toSet(), {'conversationId', 'title', 'kind'});
    expect(hits(all).single['conversationId'], alpha.id);
    expect(hits(all).single['kind'], 'group');
    expect(body(all).keys.toSet(), {'type', 'hits', 'hasMore'});
    expect(body(all)['hasMore'], false);
    expect(body(all).containsKey('nextCursor'), false);

    final directHit = await search(tokens['member'], query: {
      'type': 'conversation',
      'q': 'other',
      'kind': 'direct',
      'paged': '1',
    });
    expect(hits(directHit).single['title'], 'Other');
    expect(hits(directHit).single['kind'], 'direct');
    expect(
      (await search(tokens['member'], query: {
        'type': 'conversation',
        'q': 'alpha',
        'kind': 'direct',
        'paged': '1',
      })).json,
      {'type': 'conversation', 'hits': [], 'hasMore': false},
    );
    // 非成员永远看不到别人的群。
    expect(
      (await search(tokens['third'], query: {
        'type': 'conversation',
        'q': 'alpha',
        'paged': '1',
      })).json,
      {'type': 'conversation', 'hits': [], 'hasMore': false},
    );
    expect(foreign.id, isNotEmpty);

    // 稳定键集分页：同一 created_at 下按 id 倒序，无重复、无遗漏。
    final beta = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Alpha Beta',
    )).value;
    final gamma = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Alpha Gamma',
    )).value;
    final expected = [alpha.id, beta.id, gamma.id]
      ..sort((a, b) => b.compareTo(a));
    final seen = <String>[];
    String? cursor;
    var pages = 0;
    do {
      final page = await search(tokens['member'], query: {
        'type': 'conversation',
        'q': 'alpha',
        'kind': 'group',
        'limit': '1',
        'paged': '1',
        'cursor': ?cursor,
      });
      expect(page.status, 200, reason: '${page.json}');
      seen.addAll(hits(page).map((hit) => hit['conversationId']! as String));
      final hasMore = body(page)['hasMore'] == true;
      cursor = body(page)['nextCursor'] as String?;
      expect(hasMore, cursor != null);
      pages++;
    } while (cursor != null);
    expect(seen, expected);
    expect(pages, 3);
    expect(
      (await search(tokens['member'], query: {
        'type': 'conversation',
        'q': 'alpha',
        'kind': 'nope',
        'paged': '1',
      })).status,
      400,
    );
  });

  test('conversation domain keeps owner-AI tagged direct visibility rules',
      () async {
    final memberId = ids['member']!.value;
    final thirdId = ids['third']!.value;
    final pair = memberId.compareTo(thirdId) < 0
        ? [memberId, thirdId]
        : [thirdId, memberId];
    await db.execute(
      'INSERT INTO direct_conversations(id, account_low, account_high, '
      'created_at) VALUES (?, ?, ?, ?)',
      ['tagged-dm', ...pair, 1000],
    );
    // 未标记的普通直聊：双方参与者都可见。
    final before = await search(tokens['third'], query: {
      'type': 'conversation',
      'q': 'member',
      'kind': 'direct',
      'paged': '1',
    });
    expect(hits(before).single['conversationId'], 'tagged-dm');
    expect(hits(before).single['title'], 'Member');
    // 标记为 owner-AI 直聊（owner=member，ai=third，但 third 并非有效 AI
    // 授权）：third 不再可见；owner 本人保留自己的历史仍可见。
    await db.execute(
      'INSERT INTO owner_ai_direct_grants(owner_account_id, ai_profile_id, '
      'ai_account_id, conversation_id, enabled, revision, updated_at) '
      'VALUES (?, ?, ?, ?, 0, 0, ?)',
      [memberId, 'profile-1', thirdId, 'tagged-dm', 1000],
    );
    expect(
      hits(
        await search(tokens['third'], query: {
          'type': 'conversation',
          'q': 'member',
          'kind': 'direct',
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    final ownerView = await search(tokens['member'], query: {
      'type': 'conversation',
      'q': 'third',
      'kind': 'direct',
      'paged': '1',
    });
    expect(hits(ownerView).single['conversationId'], 'tagged-dm');
    expect(hits(ownerView).single['title'], 'Third');
  });

  test('link domain extracts visible URLs with filters and continuation',
      () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Links',
    )).value;
    await conversations.addMember(
      actorAccountId: ids['member']!.value,
      conversationId: group.id,
      memberAccountId: ids['other']!.value,
    );
    await send(group.id, tokens['member']!, 'l1', {
      'text': '看 https://Example.com/path?q=1 和 http://foo.bar/a.',
    });
    await send(group.id, tokens['member']!, 'l2', {
      'text': '第二个 https://example.com/two',
    });
    final first = await search(tokens['member'], query: {
      'type': 'link',
      'q': 'example.com',
      'limit': '1',
      'paged': '1',
    });
    expect(first.status, 200, reason: '${first.json}');
    expect(hits(first), hasLength(1));
    expect(hits(first).single.keys.toSet(), {
      'conversationId',
      'messageId',
      'seq',
      'senderId',
      'url',
      'domain',
      'snippet',
      'sentAt',
      'mode',
    });
    expect(hits(first).single['url'], 'https://Example.com/path?q=1');
    expect(hits(first).single['domain'], 'example.com');
    expect(body(first)['hasMore'], true);
    final cursor = body(first)['nextCursor'] as String;
    final second = await search(tokens['member'], query: {
      'type': 'link',
      'q': 'example.com',
      'limit': '1',
      'paged': '1',
      'cursor': cursor,
    });
    expect(hits(second).single['url'], 'https://example.com/two');
    expect(body(second)['hasMore'], false);
    expect(body(second).containsKey('nextCursor'), false);
    // 查询匹配域名大小写不敏感，foo.bar 的尾部句点被剥离。
    final foo = await search(tokens['member'], query: {
      'type': 'link',
      'q': 'FOO.BAR',
      'paged': '1',
    });
    expect(hits(foo).single['url'], 'http://foo.bar/a');
    // 会话筛选。
    final otherGroup = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Other links',
    )).value;
    final filtered = await search(tokens['member'], query: {
      'type': 'link',
      'q': 'example.com',
      'conversationId': otherGroup.id,
      'paged': '1',
    });
    expect(hits(filtered), isEmpty);
    // 撤回后链接立即消失。
    final messageId = ((await db.query(
      'SELECT message_id FROM messages WHERE seq = 2 AND conversation_id = ?',
      [group.id],
    )).single['message_id']) as String;
    await store.recall(
      conversationId: group.id,
      messageId: messageId,
      senderId: ids['member']!.value,
    );
    final afterRecall = await search(tokens['member'], query: {
      'type': 'link',
      'q': 'example.com/two',
      'paged': '1',
    });
    expect(hits(afterRecall), isEmpty);
    // 退群后所有链接消失。
    await conversations.leave(
      actorId: ids['other']!.value,
      conversationId: group.id,
    );
    final afterLeave = await search(tokens['other'], query: {
      'type': 'link',
      'q': 'example.com',
      'paged': '1',
    });
    expect(hits(afterLeave), isEmpty);
  });

  test('file domain matches visible names, isolates extracted text and pages',
      () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Files',
    )).value;
    await conversations.addMember(
      actorAccountId: ids['member']!.value,
      conversationId: group.id,
      memberAccountId: ids['other']!.value,
    );
    final attachmentId = await upload(
      owner: ids['member']!.value,
      conversationId: group.id,
      mime: 'text/plain',
      text: 'secret-extracted-body',
    );
    await send(group.id, tokens['member']!, 'f1', {
      'attachmentId': attachmentId,
      'name': 'report.txt',
    }, kind: 'file');

    // 文件名对所有可见成员可搜；提取正文只对本人开放。
    final byName = await search(tokens['other'], query: {
      'type': 'file',
      'q': 'report.txt',
      'paged': '1',
    });
    expect(byName.status, 200, reason: '${byName.json}');
    expect(hits(byName), hasLength(1));
    expect(hits(byName).single.keys.toSet(), {
      'attachmentId',
      'conversationId',
      'name',
      'kind',
      'mime',
      'size',
      'createdAt',
      'snippet',
      'mode',
    });
    expect(hits(byName).single['attachmentId'], attachmentId);
    expect(hits(byName).single['name'], 'report.txt');
    expect(hits(byName).single['mode'], 'name');
    expect(hits(byName).single['snippet'], '');
    final byTextOther = await search(tokens['other'], query: {
      'type': 'file',
      'q': 'secret-extracted-body',
      'paged': '1',
    });
    expect(hits(byTextOther), isEmpty);
    final byTextOwner = await search(tokens['member'], query: {
      'type': 'file',
      'q': 'secret-extracted-body',
      'paged': '1',
    });
    expect(hits(byTextOwner), hasLength(1));
    expect(hits(byTextOwner).single['mode'], 'scan');
    expect('${hits(byTextOwner).single['snippet']}', contains('secret'));
    // 旧宿主形状保持：本人提取正文 + 旧字段 id。
    final legacy = await search(tokens['member'], query: {
      'type': 'file',
      'q': 'secret-extracted-body',
    });
    expect(body(legacy).keys.toSet(), {'type', 'hits'});
    expect(hits(legacy).single['id'], attachmentId);
    expect(hits(legacy).single.containsKey('attachmentId'), false);
    // 非成员不可见。
    expect(
      hits(
        await search(tokens['third'], query: {
          'type': 'file',
          'q': 'report.txt',
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    // 撤回消息引用后文件名也不再可见。
    final messageId = ((await db.query(
      'SELECT message_id FROM messages WHERE conversation_id = ?',
      [group.id],
    )).single['message_id']) as String;
    await store.recall(
      conversationId: group.id,
      messageId: messageId,
      senderId: ids['member']!.value,
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'file',
          'q': 'report.txt',
          'paged': '1',
        }),
      ),
      isEmpty,
    );
  });

  test('file domain filters, keyset paging and legacy shape', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Many files',
    )).value;
    final idsByName = <String, String>{};
    for (var i = 0; i < 3; i++) {
      final attachmentId = await upload(
        owner: ids['member']!.value,
        conversationId: group.id,
        mime: 'text/plain',
        text: 'body-$i',
      );
      await send(group.id, tokens['member']!, 'mf$i', {
        'attachmentId': attachmentId,
        'name': 'shared-$i.txt',
      }, kind: 'file');
      idsByName['shared-$i.txt'] = attachmentId;
    }
    final seen = <String>[];
    String? cursor;
    do {
      final page = await search(tokens['member'], query: {
        'type': 'file',
        'q': 'shared-',
        'limit': '1',
        'paged': '1',
        'cursor': ?cursor,
      });
      expect(page.status, 200, reason: '${page.json}');
      seen.addAll(hits(page).map((hit) => hit['name']! as String));
      cursor = body(page)['nextCursor'] as String?;
    } while (cursor != null);
    expect(seen.toSet(), idsByName.keys.toSet());
    expect(seen.length, 3);
    // kind 筛选 + 非法值。
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'file',
          'q': 'shared-',
          'kind': 'image',
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    // 上传者（senderId）与来源会话筛选。
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'file',
          'q': 'shared-',
          'senderId': ids['other']!.value,
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'file',
          'q': 'shared-',
          'senderId': ids['member']!.value,
          'conversationId': group.id,
          'paged': '1',
        }),
      ),
      hasLength(3),
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'file',
        'q': 'shared-',
        'kind': 'nope',
        'paged': '1',
      })).status,
      400,
    );
    // 时间筛选（含端点）。
    final now = clock.now().toUtc().toIso8601String();
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'file',
          'q': 'shared-',
          'from': now,
          'to': now,
          'paged': '1',
        }),
      ),
      hasLength(3),
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'file',
          'q': 'shared-',
          'from': clock.now().add(const Duration(days: 1)).toUtc().toIso8601String(),
          'paged': '1',
        }),
      ),
      isEmpty,
    );
  });

  test('favorite domain pages, filters and hides recalled/edited sources',
      () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Fav',
    )).value;
    final sent = await send(group.id, tokens['member']!, 'fav1', {
      'text': 'live-source-text',
    });
    final messageId = ((sent.json! as Map)['message'] as Map)['messageId'] as String;
    final added = await favorites.add(
      ownerAccountId: ids['member']!.value,
      kind: 'message',
      messageId: messageId,
      conversationId: group.id,
      title: '收藏标题',
      tags: ['工作'],
      note: '备注',
      firstVisibleSeq: (owner, cid) async => 1,
    );
    expect(added.isOk, isTrue);
    await favorites.add(
      ownerAccountId: ids['member']!.value,
      kind: 'text',
      title: '文本收藏',
      content: 'another-content',
      tags: ['生活'],
    );
    final bySource = await search(tokens['member'], query: {
      'type': 'favorite',
      'q': 'live-source-text',
      'paged': '1',
    });
    expect(bySource.status, 200, reason: '${bySource.json}');
    expect(hits(bySource), hasLength(1));
    expect(hits(bySource).single.keys.toSet(), {
      'id',
      'kind',
      'messageId',
      'conversationId',
      'title',
      'content',
      'tags',
      'note',
      'createdAt',
      'mode',
    });
    // 标签筛选（大小写不敏感）+ kind 筛选 + 时间筛选。
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'favorite',
          'q': '收藏',
          'tag': '工作',
          'paged': '1',
        }),
      ),
      hasLength(1),
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'favorite',
          'q': '收藏',
          'kind': 'text',
          'paged': '1',
        }),
      ),
      hasLength(1),
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'favorite',
          'q': '收藏',
          'kind': 'message',
          'tag': '生活',
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    // 旧宿主形状：{type, hits}；命中沿用旧收藏字段（含既有 mode，不多不少 10 键）。
    final legacy = await search(tokens['member'], query: {
      'type': 'favorite',
      'q': 'live-source-text',
    });
    expect(body(legacy).keys.toSet(), {'type', 'hits'});
    expect(hits(legacy), hasLength(1), reason: '${legacy.json}');
    expect(hits(legacy).single.keys.toSet(), {
      'id',
      'kind',
      'messageId',
      'conversationId',
      'title',
      'content',
      'tags',
      'note',
      'createdAt',
      'mode',
    });
    // 收藏时间筛选（含端点）。
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'favorite',
          'q': '收藏',
          'from': clock.now().add(const Duration(days: 1)).toUtc().toIso8601String(),
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'favorite',
          'q': '收藏',
          'from': clock.now().toUtc().toIso8601String(),
          'to': clock.now().toUtc().toIso8601String(),
          'paged': '1',
        }),
      ),
      hasLength(2),
    );
    // 编辑原消息：旧文本不再命中，新文本命中。
    await store.edit(
      conversationId: group.id,
      messageId: messageId,
      senderId: ids['member']!.value,
      body: {'text': 'edited-source-text'},
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'favorite',
          'q': 'live-source-text',
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'favorite',
          'q': 'edited-source-text',
          'paged': '1',
        }),
      ),
      hasLength(1),
    );
    // 撤回后收藏命中消失。
    await store.recall(
      conversationId: group.id,
      messageId: messageId,
      senderId: ids['member']!.value,
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'favorite',
          'q': 'edited-source-text',
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    // 他人收藏不可见。
    expect(
      hits(
        await search(tokens['other'], query: {
          'type': 'favorite',
          'q': '收藏',
          'paged': '1',
        }),
      ),
      isEmpty,
    );
  });

  test('favorite domain keyset paging covers blind and scan hits once',
      () async {
    for (var i = 0; i < 5; i++) {
      await favorites.add(
        ownerAccountId: ids['member']!.value,
        kind: 'text',
        title: 'needle-$i',
        content: 'body-$i',
      );
    }
    final seen = <String>[];
    String? cursor;
    do {
      final page = await search(tokens['member'], query: {
        'type': 'favorite',
        'q': 'needle-',
        'limit': '2',
        'paged': '1',
        'cursor': ?cursor,
      });
      expect(page.status, 200, reason: '${page.json}');
      seen.addAll(hits(page).map((hit) => hit['title']! as String));
      cursor = body(page)['nextCursor'] as String?;
    } while (cursor != null);
    expect(seen.toSet(), {for (var i = 0; i < 5; i++) 'needle-$i'});
    expect(seen.length, 5);
  });

  test('moment domain honors visibility, filters and paging', () async {
    await makeFriends(ids['member']!.value, ids['other']!.value);
    final publicMoment = await moments.publish(
      authorAccountId: ids['member']!.value,
      text: '公开动态 whale',
      visibility: 'all',
      topics: ['旅行'],
    );
    expect(publicMoment.isOk, isTrue);
    final friendsMoment = await moments.publish(
      authorAccountId: ids['member']!.value,
      text: '好友动态 whale',
      visibility: 'friends',
    );
    expect(friendsMoment.isOk, isTrue);
    final selfMoment = await moments.publish(
      authorAccountId: ids['member']!.value,
      text: '私密动态 whale',
      visibility: 'self',
    );
    expect(selfMoment.isOk, isTrue);

    final memberHits = await search(tokens['member'], query: {
      'type': 'moment',
      'q': 'whale',
      'paged': '1',
    });
    expect(memberHits.status, 200, reason: '${memberHits.json}');
    expect(hits(memberHits), hasLength(3));
    expect(hits(memberHits).first.keys.toSet(), {
      'momentId',
      'authorId',
      'authorName',
      'text',
      'topics',
      'createdAt',
      'mode',
    });
    expect(hits(memberHits).first['topics'], isA<List<String>>());
    // 好友可见 friends/all，看不到 self。
    expect(
      hits(
        await search(tokens['other'], query: {
          'type': 'moment',
          'q': 'whale',
          'paged': '1',
        }),
      ),
      hasLength(2),
    );
    // 非好友只见 all。
    expect(
      hits(
        await search(tokens['third'], query: {
          'type': 'moment',
          'q': 'whale',
          'paged': '1',
        }),
      ),
      hasLength(1),
    );
    // 话题与作者名匹配。
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'moment',
          'q': '旅行',
          'paged': '1',
        }),
      ),
      hasLength(1),
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'moment',
          'q': 'member',
          'authorId': ids['member']!.value,
          'paged': '1',
        }),
      ),
      hasLength(3),
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'moment',
          'q': 'whale',
          'authorId': ids['other']!.value,
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    // 动态时间筛选（含端点）。
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'moment',
          'q': 'whale',
          'from': clock.now().toUtc().toIso8601String(),
          'to': clock.now().toUtc().toIso8601String(),
          'paged': '1',
        }),
      ),
      hasLength(3),
    );
    expect(
      hits(
        await search(tokens['member'], query: {
          'type': 'moment',
          'q': 'whale',
          'from': clock.now().add(const Duration(days: 1)).toUtc().toIso8601String(),
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    // 拉黑后好友动态不可见。
    await block(ids['other']!.value, ids['member']!.value);
    expect(
      hits(
        await search(tokens['other'], query: {
          'type': 'moment',
          'q': 'whale',
          'paged': '1',
        }),
      ),
      isEmpty,
    );
    // 稳定键集分页（member 视角 3 条）。
    final seen = <String>[];
    String? cursor;
    do {
      final page = await search(tokens['member'], query: {
        'type': 'moment',
        'q': 'whale',
        'limit': '1',
        'paged': '1',
        'cursor': ?cursor,
      });
      expect(page.status, 200, reason: '${page.json}');
      seen.addAll(hits(page).map((hit) => hit['momentId']! as String));
      cursor = body(page)['nextCursor'] as String?;
    } while (cursor != null);
    expect(seen.length, 3);
    expect(seen.toSet().length, 3);
  });

  test('strict parameter validation across domains', () async {
    // 新域必须显式分页（paged=1 或 cursor）；非分页请求按旧宿主口径拒绝。
    expect(
      (await search(tokens['member'], query: {
        'type': 'conversation',
        'q': 'x',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'link',
        'q': 'x',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'moment',
        'q': 'x',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'conversation',
        'q': 'x',
        'paged': '2',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'link',
        'q': 'x',
        'paged': '2',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'moment',
        'q': 'x',
        'paged': '2',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'nope',
        'q': 'x',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'q': 'x',
        'unknown': '1',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'moment',
        'q': 'x',
        'senderId': ids['member']!.value,
        'paged': '1',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'favorite',
        'q': 'x',
        'tag': ' ',
        'paged': '1',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'link',
        'q': 'x',
        'from': 'bad',
        'paged': '1',
      })).status,
      400,
    );
    expect(
      (await search(tokens['member'], query: {
        'type': 'conversation',
        'q': 'x',
        'cursor': 'junk',
        'paged': '1',
      })).status,
      400,
    );
  });

  test('v2 cursors bind account, type, query and filters', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Cursor',
    )).value;
    await send(group.id, tokens['member']!, 'c1', {
      'text': 'https://example.com/a',
    });
    await send(group.id, tokens['member']!, 'c2', {
      'text': 'https://example.com/b',
    });
    final first = await search(tokens['member'], query: {
      'type': 'link',
      'q': 'example.com',
      'limit': '1',
      'paged': '1',
    });
    final cursor = body(first)['nextCursor']! as String;
    expect(cursor.startsWith('v2.'), true);
    // 换账号。
    expect(
      (await search(tokens['other'], query: {
        'type': 'link',
        'q': 'example.com',
        'limit': '1',
        'paged': '1',
        'cursor': cursor,
      })).status,
      400,
    );
    // 换域。
    expect(
      (await search(tokens['member'], query: {
        'type': 'file',
        'q': 'example.com',
        'limit': '1',
        'paged': '1',
        'cursor': cursor,
      })).status,
      400,
    );
    // 换关键词。
    expect(
      (await search(tokens['member'], query: {
        'type': 'link',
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
        'type': 'link',
        'q': 'example.com',
        'limit': '1',
        'paged': '1',
        'cursor': cursor,
        'senderId': ids['member']!.value,
      })).status,
      400,
    );
    // 篡改。
    final tampered = '${cursor.substring(0, cursor.length - 2)}xy';
    expect(
      (await search(tokens['member'], query: {
        'type': 'link',
        'q': 'example.com',
        'limit': '1',
        'paged': '1',
        'cursor': tampered,
      })).status,
      400,
    );
    // 消息域游标同样绑定账号与筛选。
    final messagePage = await search(tokens['member'], query: {
      'q': 'example',
      'limit': '1',
      'paged': '1',
    });
    final messageCursor = body(messagePage)['nextCursor'] as String?;
    if (messageCursor != null) {
      expect(messageCursor.startsWith('v2.'), true);
      expect(
        (await search(tokens['other'], query: {
          'q': 'example',
          'limit': '1',
          'paged': '1',
          'cursor': messageCursor,
        })).status,
        400,
      );
    }
  });

  test('favorite bounded scan continues past one request budget', () async {
    const total = 4300;
    final owner = ids['member']!.value;
    await db.transaction((tx) async {
      for (var i = 1; i <= total; i++) {
        final id = 'mass-$i';
        await tx.execute(
          'INSERT INTO favorites(id, owner_account_id, kind, title, content, '
          'created_at) VALUES (?, ?, ?, ?, ?, ?)',
          [
            id,
            owner,
            'text',
            null,
            cipher.encrypt(
              i == 1 ? 'needle-tail' : 'filler-$i',
              aad: 'favorites:content:$owner:$id',
            ),
            DateTime.fromMillisecondsSinceEpoch(
              1700000000000 + i * 1000,
              isUtc: true,
            ).toIso8601String(),
          ],
        );
      }
    });
    final first = await search(tokens['member'], query: {
      'type': 'favorite',
      'q': 'needle-tail',
      'paged': '1',
      'limit': '5',
    });
    expect(first.status, 200, reason: '${first.json}');
    // 首页只扫描了 20 批 × 200 行，最旧一条尚未到达：空页 + 稳定游标。
    expect(hits(first), isEmpty);
    expect(body(first)['hasMore'], true);
    final cursor = body(first)['nextCursor']! as String;
    expect(cursor.isNotEmpty, true);
    final second = await search(tokens['member'], query: {
      'type': 'favorite',
      'q': 'needle-tail',
      'paged': '1',
      'limit': '5',
      'cursor': cursor,
    });
    expect(second.status, 200, reason: '${second.json}');
    expect(hits(second), hasLength(1));
    expect(hits(second).single['content'], 'needle-tail');
    expect(hits(second).single['mode'], 'scan');
    expect(body(second)['hasMore'], false);
    expect(body(second).containsKey('nextCursor'), false);
  });

  test('link bounded scan continues past one request budget', () async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids['member']!.value,
      name: 'Link mass',
    )).value;
    const total = 4500;
    await db.transaction((tx) async {
      for (var i = 1; i <= total; i++) {
        await tx.execute(
          'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
          "client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,'text',?,?)",
          [
            'link-mass-$i',
            group.id,
            i,
            ids['member']!.value,
            'lm-$i',
            cipher.encrypt(
              i == total
                  ? '{"text":"tail https://tail.example.com/x"}'
                  : '{"text":"no link here"}',
              aad: 'messages:body:link-mass-$i',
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
    final first = await search(tokens['member'], query: {
      'type': 'link',
      'q': 'tail.example.com',
      'limit': '5',
      'paged': '1',
    });
    expect(first.status, 200, reason: '${first.json}');
    expect(hits(first), isEmpty);
    expect(body(first)['hasMore'], true);
    final cursor = body(first)['nextCursor']! as String;
    final second = await search(tokens['member'], query: {
      'type': 'link',
      'q': 'tail.example.com',
      'limit': '5',
      'paged': '1',
      'cursor': cursor,
    });
    expect(second.status, 200, reason: '${second.json}');
    expect(hits(second), hasLength(1));
    expect(hits(second).single['seq'], total);
    expect(hits(second).single['domain'], 'tail.example.com');
    expect(body(second)['hasMore'], false);
  });
}

