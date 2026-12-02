/// 群相册（FR-24）：登记 / 列表 / 有界图片字节 / 删除权限 / 历史边界 / 加密与审计。
///
/// 真实 SQLite + `Router`/`Pipeline` + 真实 `AttachmentService`（临时媒体目录），
/// 不依赖网络或真实聊天数据。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/group_tools/group_media_migrations.dart';
import 'package:jingyu_host/src/social/group_tools/group_media_routes.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

Future<({int freeBytes, int totalBytes})> _ampleDisk() async =>
    (freeBytes: 1 << 40, totalBytes: 1 << 40);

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
  late FakeClock clock;
  late String mediaDir;
  late AccountsDomain accounts;
  late ConversationService conversations;
  late AttachmentService attachments;
  late Pipeline pipeline;
  late Map<String, String> tokens;
  late Map<String, String> accountIds;
  late String groupId;

  const password = 'test-account-password';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('group-album-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        privateConversationMigration,
        ...groupMediaMigrations,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 11, 30, 9));
    mediaDir = '${directory.path}/media';
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    final adminId = (await accounts.bootstrapAdmin(
      displayName: 'Admin',
      password: password,
    )).value;
    final admin = (await accounts.scope(
      (await accounts.login(
        adminId,
        password,
        deviceName: 'admin',
      )).value.accessToken,
    )).value;
    final ownerId = (await admin.accounts.createHuman(
      displayName: 'Owner',
      password: password,
    )).value;
    final memberId = (await admin.accounts.createHuman(
      displayName: 'Member',
      password: password,
    )).value;
    final outsiderId = (await admin.accounts.createHuman(
      displayName: 'Outsider',
      password: password,
    )).value;
    accountIds = {
      'owner': ownerId.value,
      'member': memberId.value,
      'outsider': outsiderId.value,
    };
    tokens = {
      'owner': (await accounts.login(
        ownerId,
        password,
        deviceName: 'o',
      )).value.accessToken,
      'member': (await accounts.login(
        memberId,
        password,
        deviceName: 'm',
      )).value.accessToken,
      'outsider': (await accounts.login(
        outsiderId,
        password,
        deviceName: 'x',
      )).value.accessToken,
    };
    conversations = ConversationService(
      database: db,
      clock: clock,
      cipher: cipher,
      headSeq: (tx, id) async => 0,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    groupId = (await conversations.createGroup(
      ownerAccountId: ownerId.value,
      name: 'Album group',
    )).value.id;
    await conversations.addMember(
      actorAccountId: ownerId.value,
      conversationId: groupId,
      memberAccountId: memberId.value,
    );
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: mediaDir,
      clock: clock,
      diskSpace: _ampleDisk,
    );
    final router = Router();
    mountGroupMediaRoutes(
      router,
      database: db,
      cipher: cipher,
      clock: clock,
      accounts: accounts,
      audit: SqliteAuditLog(db),
      attachments: attachments,
      mediaDir: mediaDir,
    );
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  /// 走真实附件上传管线（分片 + 完成），返回附件 id。
  Future<String> upload({
    required String owner,
    required String mime,
    required String kind,
    required List<int> bytes,
    String? conversationId,
  }) async {
    final ownerAccountId = accountIds[owner]!;
    final init = await attachments.initiateUpload(
      ownerAccountId: ownerAccountId,
      mime: mime,
      size: bytes.length,
      kind: kind,
      conversationId: conversationId ?? groupId,
    );
    expect(init.isOk, isTrue, reason: 'initiate failed: ${init.failureOrNull}');
    final uploadId = init.value['uploadId'] as String;
    final chunk = await attachments.uploadChunk(
      ownerAccountId: ownerAccountId,
      uploadId: uploadId,
      index: 0,
      bytes: bytes,
    );
    expect(chunk.isOk, isTrue, reason: 'chunk failed: ${chunk.failureOrNull}');
    final done = await attachments.completeUpload(
      ownerAccountId: ownerAccountId,
      uploadId: uploadId,
    );
    expect(done.isOk, isTrue, reason: 'complete failed: ${done.failureOrNull}');
    return done.value['id'] as String;
  }

  Future<HostResponse> postAlbum(
    String? token,
    Object? body, {
    String? conversation,
  }) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: Routes.groupAlbum.replaceFirst(
        '{conversationId}',
        conversation ?? groupId,
      ),
      headers: {if (token != null) 'authorization': 'Bearer $token'},
      body: body,
    ),
  );

  Future<HostResponse> listAlbum(
    String? token, {
    Map<String, String> query = const {},
    String? conversation,
  }) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: Routes.groupAlbum.replaceFirst(
        '{conversationId}',
        conversation ?? groupId,
      ),
      query: query,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
    ),
  );

  Future<HostResponse> getImage(
    String? token,
    String itemId, {
    String? conversation,
  }) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: Routes.groupAlbumItemImage
          .replaceFirst('{conversationId}', conversation ?? groupId)
          .replaceFirst('{itemId}', itemId),
      headers: {if (token != null) 'authorization': 'Bearer $token'},
    ),
  );

  Future<HostResponse> deleteItem(
    String? token,
    String itemId, {
    String? conversation,
  }) => pipeline.handle(
    HostRequest(
      method: 'DELETE',
      path: Routes.groupAlbumItem
          .replaceFirst('{conversationId}', conversation ?? groupId)
          .replaceFirst('{itemId}', itemId),
      headers: {if (token != null) 'authorization': 'Bearer $token'},
    ),
  );

  Map<String, Object?> albumJson(HostResponse response) =>
      response.json! as Map<String, Object?>;

  List<Map<String, Object?>> albumItems(HostResponse response) => [
    for (final item in albumJson(response)['items']! as List)
      item as Map<String, Object?>,
  ];

  test('registers an own image with a sealed caption, lists for members, '
      'audits ids only', () async {
    final bytes = List<int>.generate(120, (i) => (i * 7) % 251);
    final attachmentId = await upload(
      owner: 'owner',
      mime: 'image/png',
      kind: 'image',
      bytes: bytes,
    );

    final registered = await postAlbum(tokens['owner'], {
      'attachmentId': attachmentId,
      'caption': '  周末聚餐 机密  ',
    });
    expect(registered.status, 201, reason: '${registered.json}');
    final item = albumJson(registered);
    expect(item['conversationId'], groupId);
    expect(item['uploaderId'], accountIds['owner']);
    expect(item['attachmentId'], attachmentId);
    expect(item['caption'], '周末聚餐 机密');
    expect(item['mime'], 'image/png');
    expect(item['size'], bytes.length);
    expect(item['width'], isNull);
    expect(item['height'], isNull);
    expect(item['createdAt'] as String, endsWith('Z'));
    final itemId = item['id'] as String;

    // 加密列不含明文，且是 v1 密文。
    final raw = (await db.query(
      'SELECT caption FROM group_album_items WHERE id = ?',
      [itemId],
    )).single;
    expect(raw['caption'], isNot(contains('周末聚餐')));
    expect(raw['caption'] as String, startsWith('v1:'));

    // 成员读到解密后的说明。
    final listed = await listAlbum(tokens['member']);
    expect(listed.status, 200);
    final items = albumItems(listed);
    expect(items, hasLength(1));
    expect(items.single['id'], itemId);
    expect(items.single['caption'], '周末聚餐 机密');

    // 审计只有 id，没有说明正文。
    final audit = await db.query('SELECT * FROM audit_log ORDER BY id');
    expect(audit, hasLength(1));
    expect(audit.single['action'], 'group.album.add');
    expect(audit.single['actor_id'], accountIds['owner']);
    expect(audit.single['target_kind'], 'conversation');
    expect(audit.single['target_id'], groupId);
    final meta = jsonDecode(audit.single['meta'] as String) as Map;
    expect(meta, {'itemId': itemId, 'attachmentId': attachmentId});
    expect(audit.single['meta'] as String, isNot(contains('周末聚餐')));

    // 迁移 330/331 已登记。
    final versions = await db.query(
      'SELECT version FROM schema_migrations WHERE version IN (330, 331) '
      'ORDER BY version',
    );
    expect(versions.map((row) => row['version']), [330, 331]);
  });

  test('rejects foreign, wrong-conversation, non-image, oversized and '
      'duplicate registrations', () async {
    // 他人附件。
    final memberImage = await upload(
      owner: 'member',
      mime: 'image/png',
      kind: 'image',
      bytes: [1, 2, 3, 4],
    );
    expect(
      (await postAlbum(tokens['owner'], {'attachmentId': memberImage})).status,
      400,
    );

    // 附件绑定在别的会话。
    final otherGroup = (await conversations.createGroup(
      ownerAccountId: accountIds['owner']!,
      name: 'Other group',
    )).value.id;
    final otherImage = await upload(
      owner: 'owner',
      mime: 'image/png',
      kind: 'image',
      bytes: [5, 6, 7, 8],
      conversationId: otherGroup,
    );
    expect(
      (await postAlbum(tokens['owner'], {'attachmentId': otherImage})).status,
      400,
    );

    // 非图片种类。
    final fileAttachment = await upload(
      owner: 'owner',
      mime: 'application/pdf',
      kind: 'file',
      bytes: [9, 9, 9, 9],
    );
    expect(
      (await postAlbum(tokens['owner'], {
        'attachmentId': fileAttachment,
      })).status,
      400,
    );

    // 超过 8 MiB 的图片附件（只建索引行，登记校验在读取磁盘前就拒绝）。
    await db.execute(
      'INSERT INTO attachments (id, owner_account_id, conversation_id, kind, '
      'mime, size, sha256, rel_path, width, height, duration_ms, '
      'extracted_text, extraction_status, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, NULL, ?, ?)',
      [
        'bigimage',
        accountIds['owner'],
        groupId,
        'image',
        'image/png',
        8 * 1024 * 1024 + 1,
        '0' * 64,
        '${accountIds['owner']}/bigimage',
        'unsupported',
        DateTime.utc(2026, 11, 30, 9).toIso8601String(),
      ],
    );
    expect(
      (await postAlbum(tokens['owner'], {'attachmentId': 'bigimage'})).status,
      400,
    );

    // 说明超长 / 未知字段 / 缺字段。
    final image = await upload(
      owner: 'owner',
      mime: 'image/jpeg',
      kind: 'image',
      bytes: [11, 12, 13],
    );
    expect(
      (await postAlbum(tokens['owner'], {
        'attachmentId': image,
        'caption': 'x' * 501,
      })).status,
      400,
    );
    expect(
      (await postAlbum(tokens['owner'], {
        'attachmentId': image,
        'name': 'x',
      })).status,
      400,
    );
    expect((await postAlbum(tokens['owner'], {'caption': 'x'})).status, 400);

    // 重复登记冲突。
    expect(
      (await postAlbum(tokens['owner'], {'attachmentId': image})).status,
      201,
    );
    expect(
      (await postAlbum(tokens['owner'], {'attachmentId': image})).status,
      409,
    );

    // 非成员 404、未认证 401。
    expect(
      (await postAlbum(tokens['outsider'], {'attachmentId': image})).status,
      404,
    );
    expect((await postAlbum(null, {'attachmentId': image})).status, 401);
    expect((await listAlbum(tokens['outsider'])).status, 404);
    expect((await listAlbum(null)).status, 401);

    // 失败的登记不写审计（只有成功那一条）。
    final audit = await db.query('SELECT action FROM audit_log');
    expect(audit, hasLength(1));
    expect(audit.single['action'], 'group.album.add');
  });

  test('validates list limit and ordering', () async {
    for (final (index, bytes) in [
      [1, 1, 1],
      [2, 2, 2],
      [3, 3, 3],
    ].indexed) {
      final attachmentId = await upload(
        owner: 'owner',
        mime: 'image/png',
        kind: 'image',
        bytes: bytes,
      );
      final response = await postAlbum(tokens['owner'], {
        'attachmentId': attachmentId,
        'caption': 'item-$index',
      });
      expect(response.status, 201);
      clock.advance(const Duration(minutes: 1));
    }

    final newest = albumItems(
      await listAlbum(tokens['member'], query: {'limit': '2'}),
    );
    expect(newest.map((item) => item['caption']), ['item-2', 'item-1']);
    final only = albumItems(
      await listAlbum(tokens['member'], query: {'limit': '1'}),
    );
    expect(only.single['caption'], 'item-2');

    for (final query in [
      {'limit': '0'},
      {'limit': '51'},
      {'limit': 'x'},
      {'offset': '1'},
    ]) {
      expect(
        (await listAlbum(tokens['member'], query: query)).status,
        400,
        reason: 'query $query should be rejected',
      );
    }
  });

  test(
    'serves bounded image bytes with sha256 verification and no-store',
    () async {
      final bytes = List<int>.generate(64, (i) => (i * 3) % 256);
      final attachmentId = await upload(
        owner: 'owner',
        mime: 'image/webp',
        kind: 'image',
        bytes: bytes,
      );
      final itemId =
          albumJson(
                await postAlbum(tokens['owner'], {
                  'attachmentId': attachmentId,
                }),
              )['id']
              as String;

      final served = await getImage(tokens['member'], itemId);
      expect(served.status, 200, reason: '${served.json}');
      final envelope = served.json! as Map<String, Object?>;
      expect(envelope['mime'], 'image/webp');
      expect(envelope['size'], bytes.length);
      expect(envelope['sha256'], sha256.convert(bytes).toString());
      expect(base64Decode(envelope['dataBase64'] as String), bytes);
      expect(served.headers['Cache-Control'], 'no-store');
      expect(served.headers['X-Content-Type-Options'], 'nosniff');

      // 非成员 / 未认证 / 不存在的条目。
      expect((await getImage(tokens['outsider'], itemId)).status, 404);
      expect((await getImage(null, itemId)).status, 401);
      expect((await getImage(tokens['member'], 'missingitem')).status, 404);
      expect((await getImage(tokens['member'], '!!!')).status, 400);

      // 磁盘内容被篡改（同长度）：sha256 不一致 → 404。
      final relPath =
          (await db.query('SELECT rel_path FROM attachments WHERE id = ?', [
                attachmentId,
              ])).single['rel_path']
              as String;
      final file = File('$mediaDir/$relPath');
      final original = await file.readAsBytes();
      await file.writeAsBytes(
        List<int>.generate(original.length, (i) => (original[i] + 1) % 256),
      );
      expect((await getImage(tokens['member'], itemId)).status, 404);

      // 恢复内容后重新可读；截断文件 → 404。
      await file.writeAsBytes(original);
      expect((await getImage(tokens['member'], itemId)).status, 200);
      await file.writeAsBytes(original.sublist(0, original.length - 1));
      expect((await getImage(tokens['member'], itemId)).status, 404);
    },
  );

  test(
    'hides items created before a member joined when history is joined',
    () async {
      final joinedGroup = (await conversations.createGroup(
        ownerAccountId: accountIds['owner']!,
        name: 'Joined history group',
        historyVisibility: HistoryVisibility.joined,
      )).value.id;
      final before = await upload(
        owner: 'owner',
        mime: 'image/png',
        kind: 'image',
        bytes: [21, 21, 21],
        conversationId: joinedGroup,
      );
      final beforeItem =
          albumJson(
                await postAlbum(tokens['owner'], {
                  'attachmentId': before,
                }, conversation: joinedGroup),
              )['id']
              as String;

      clock.advance(const Duration(minutes: 10));
      await conversations.addMember(
        actorAccountId: accountIds['owner']!,
        conversationId: joinedGroup,
        memberAccountId: accountIds['member']!,
      );
      final after = await upload(
        owner: 'owner',
        mime: 'image/png',
        kind: 'image',
        bytes: [22, 22, 22],
        conversationId: joinedGroup,
      );
      final afterItem =
          albumJson(
                await postAlbum(tokens['owner'], {
                  'attachmentId': after,
                }, conversation: joinedGroup),
              )['id']
              as String;

      final memberItems = albumItems(
        await listAlbum(tokens['member'], conversation: joinedGroup),
      );
      expect(memberItems.map((item) => item['id']), [afterItem]);
      expect(
        (await getImage(
          tokens['member'],
          beforeItem,
          conversation: joinedGroup,
        )).status,
        404,
      );
      expect(
        (await getImage(
          tokens['member'],
          afterItem,
          conversation: joinedGroup,
        )).status,
        200,
      );
      // 群主从建群起就在，历史边界不隐藏任何条目。
      final ownerItems = albumItems(
        await listAlbum(tokens['owner'], conversation: joinedGroup),
      );
      expect(ownerItems, hasLength(2));
    },
  );

  test(
    'deletes the item and attachment for the uploader or the group owner',
    () async {
      final ownerAttachment = await upload(
        owner: 'owner',
        mime: 'image/png',
        kind: 'image',
        bytes: [31, 32, 33],
      );
      final ownerItem =
          albumJson(
                await postAlbum(tokens['owner'], {
                  'attachmentId': ownerAttachment,
                }),
              )['id']
              as String;
      final memberAttachment = await upload(
        owner: 'member',
        mime: 'image/png',
        kind: 'image',
        bytes: [41, 42, 43],
      );
      final memberItem =
          albumJson(
                await postAlbum(tokens['member'], {
                  'attachmentId': memberAttachment,
                }),
              )['id']
              as String;

      // 非上传者的普通成员不能删除他人条目；非成员 404；未认证 401。
      expect((await deleteItem(tokens['member'], ownerItem)).status, 403);
      expect((await deleteItem(tokens['outsider'], ownerItem)).status, 404);
      expect((await deleteItem(null, ownerItem)).status, 401);

      // 群主可删除成员条目，并连带删除附件行与文件。
      final relPath =
          (await db.query('SELECT rel_path FROM attachments WHERE id = ?', [
                memberAttachment,
              ])).single['rel_path']
              as String;
      expect(File('$mediaDir/$relPath').existsSync(), isTrue);
      final removed = await deleteItem(tokens['owner'], memberItem);
      expect(removed.status, 200);
      expect(removed.json, {'removed': true});
      expect(
        await db.query('SELECT id FROM group_album_items WHERE id = ?', [
          memberItem,
        ]),
        isEmpty,
      );
      expect(
        await db.query('SELECT id FROM attachments WHERE id = ?', [
          memberAttachment,
        ]),
        isEmpty,
      );
      expect(File('$mediaDir/$relPath').existsSync(), isFalse);

      // 上传者可删除自己的条目；重复删除 404。
      expect((await deleteItem(tokens['owner'], ownerItem)).status, 200);
      expect((await deleteItem(tokens['owner'], ownerItem)).status, 404);

      final audit = await db.query(
        "SELECT action, meta FROM audit_log WHERE action = 'group.album.delete' "
        'ORDER BY id',
      );
      expect(audit, hasLength(2));
      expect(jsonDecode(audit.first['meta'] as String), {
        'itemId': memberItem,
        'attachmentId': memberAttachment,
      });
    },
  );
}
