/// 群文件（FR-24）：登记 / 列表 / 有界内容 / 413 过大 / 删除权限 / 历史边界 /
/// 加密与审计。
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
    directory = await Directory.systemTemp.createTemp('group-files-');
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
      name: 'Files group',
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

  Future<HostResponse> postFile(
    String? token,
    Object? body, {
    String? conversation,
  }) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: Routes.groupFiles.replaceFirst(
        '{conversationId}',
        conversation ?? groupId,
      ),
      headers: {if (token != null) 'authorization': 'Bearer $token'},
      body: body,
    ),
  );

  Future<HostResponse> listFiles(
    String? token, {
    Map<String, String> query = const {},
    String? conversation,
  }) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: Routes.groupFiles.replaceFirst(
        '{conversationId}',
        conversation ?? groupId,
      ),
      query: query,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
    ),
  );

  Future<HostResponse> getContent(
    String? token,
    String fileId, {
    String? conversation,
  }) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: Routes.groupFileContent
          .replaceFirst('{conversationId}', conversation ?? groupId)
          .replaceFirst('{fileId}', fileId),
      headers: {if (token != null) 'authorization': 'Bearer $token'},
    ),
  );

  Future<HostResponse> deleteFile(
    String? token,
    String fileId, {
    String? conversation,
  }) => pipeline.handle(
    HostRequest(
      method: 'DELETE',
      path: Routes.groupFile
          .replaceFirst('{conversationId}', conversation ?? groupId)
          .replaceFirst('{fileId}', fileId),
      headers: {if (token != null) 'authorization': 'Bearer $token'},
    ),
  );

  Map<String, Object?> fileJson(HostResponse response) =>
      response.json! as Map<String, Object?>;

  List<Map<String, Object?>> fileItems(HostResponse response) => [
    for (final item in fileJson(response)['items']! as List)
      item as Map<String, Object?>,
  ];

  test('registers an own file with a sealed name, lists for members, '
      'audits ids only', () async {
    final bytes = List<int>.generate(200, (i) => (i * 11) % 251);
    final attachmentId = await upload(
      owner: 'owner',
      mime: 'application/pdf',
      kind: 'file',
      bytes: bytes,
    );

    final registered = await postFile(tokens['owner'], {
      'attachmentId': attachmentId,
      'name': '  季度报告 机密.pdf  ',
    });
    expect(registered.status, 201, reason: '${registered.json}');
    final item = fileJson(registered);
    expect(item['conversationId'], groupId);
    expect(item['uploaderId'], accountIds['owner']);
    expect(item['attachmentId'], attachmentId);
    expect(item['name'], '季度报告 机密.pdf');
    expect(item['mime'], 'application/pdf');
    expect(item['size'], bytes.length);
    expect(item['createdAt'] as String, endsWith('Z'));
    final fileId = item['id'] as String;

    // 显示名加密落库，不含明文。
    final raw = (await db.query('SELECT name FROM group_files WHERE id = ?', [
      fileId,
    ])).single;
    expect(raw['name'], isNot(contains('季度报告')));
    expect(raw['name'] as String, startsWith('v1:'));

    final listed = await listFiles(tokens['member']);
    expect(listed.status, 200);
    expect(fileItems(listed).single['name'], '季度报告 机密.pdf');

    final audit = await db.query('SELECT * FROM audit_log ORDER BY id');
    expect(audit, hasLength(1));
    expect(audit.single['action'], 'group.file.add');
    expect(audit.single['actor_id'], accountIds['owner']);
    expect(audit.single['target_kind'], 'conversation');
    expect(audit.single['target_id'], groupId);
    expect(jsonDecode(audit.single['meta'] as String), {
      'fileId': fileId,
      'attachmentId': attachmentId,
    });
    expect(audit.single['meta'] as String, isNot(contains('季度报告')));

    final versions = await db.query(
      'SELECT version FROM schema_migrations WHERE version IN (330, 331) '
      'ORDER BY version',
    );
    expect(versions.map((row) => row['version']), [330, 331]);
  });

  test('accepts file/text/video/live2d kinds and lists newest first', () async {
    final kinds = ['file', 'text', 'video', 'live2d'];
    final mimes = [
      'application/pdf',
      'text/plain',
      'video/mp4',
      'application/live2d',
    ];
    for (var index = 0; index < kinds.length; index++) {
      final attachmentId = await upload(
        owner: 'owner',
        mime: mimes[index],
        kind: kinds[index],
        bytes: [index, index, index],
      );
      final response = await postFile(tokens['owner'], {
        'attachmentId': attachmentId,
        'name': 'file-$index.${kinds[index]}',
      });
      expect(response.status, 201, reason: '${response.json}');
      clock.advance(const Duration(minutes: 1));
    }
    final listed = fileItems(
      await listFiles(tokens['member'], query: {'limit': '3'}),
    );
    expect(listed.map((item) => item['name']), [
      'file-3.live2d',
      'file-2.video',
      'file-1.text',
    ]);
    expect(listed.map((item) => item['mime']), [
      'application/live2d',
      'video/mp4',
      'text/plain',
    ]);
  });

  test('rejects foreign, wrong-conversation, image, invalid names and '
      'duplicate registrations', () async {
    // 他人附件。
    final memberFile = await upload(
      owner: 'member',
      mime: 'application/pdf',
      kind: 'file',
      bytes: [1, 2, 3, 4],
    );
    expect(
      (await postFile(tokens['owner'], {
        'attachmentId': memberFile,
        'name': 'x.pdf',
      })).status,
      400,
    );

    // 附件绑定在别的会话。
    final otherGroup = (await conversations.createGroup(
      ownerAccountId: accountIds['owner']!,
      name: 'Other group',
    )).value.id;
    final otherFile = await upload(
      owner: 'owner',
      mime: 'application/pdf',
      kind: 'file',
      bytes: [5, 6, 7],
      conversationId: otherGroup,
    );
    expect(
      (await postFile(tokens['owner'], {
        'attachmentId': otherFile,
        'name': 'x.pdf',
      })).status,
      400,
    );

    // 图片种类不属于群文件。
    final imageAttachment = await upload(
      owner: 'owner',
      mime: 'image/png',
      kind: 'image',
      bytes: [8, 8, 8],
    );
    expect(
      (await postFile(tokens['owner'], {
        'attachmentId': imageAttachment,
        'name': 'x.png',
      })).status,
      400,
    );

    final file = await upload(
      owner: 'owner',
      mime: 'application/pdf',
      kind: 'file',
      bytes: [9, 9, 9],
    );
    for (final name in [
      '',
      '   ',
      'x' * 201,
      'dir/file.pdf',
      r'dir\file.pdf',
      'bad\u0007name.pdf',
    ]) {
      expect(
        (await postFile(tokens['owner'], {
          'attachmentId': file,
          'name': name,
        })).status,
        400,
        reason: 'name ${jsonEncode(name)} should be rejected',
      );
    }
    expect(
      (await postFile(tokens['owner'], {
        'attachmentId': file,
        'caption': 'x',
      })).status,
      400,
    );
    expect((await postFile(tokens['owner'], {'name': 'x.pdf'})).status, 400);

    expect(
      (await postFile(tokens['owner'], {
        'attachmentId': file,
        'name': 'ok.pdf',
      })).status,
      201,
    );
    expect(
      (await postFile(tokens['owner'], {
        'attachmentId': file,
        'name': 'ok.pdf',
      })).status,
      409,
    );

    expect(
      (await postFile(tokens['outsider'], {
        'attachmentId': file,
        'name': 'x.pdf',
      })).status,
      404,
    );
    expect(
      (await postFile(null, {'attachmentId': file, 'name': 'x.pdf'})).status,
      401,
    );
    expect((await listFiles(tokens['outsider'])).status, 404);
    expect((await listFiles(null)).status, 401);

    final audit = await db.query('SELECT action FROM audit_log');
    expect(audit, hasLength(1));
    expect(audit.single['action'], 'group.file.add');
  });

  test(
    'serves bounded content with sha256 verification and no-store',
    () async {
      final bytes = List<int>.generate(96, (i) => (i * 5) % 251);
      final attachmentId = await upload(
        owner: 'owner',
        mime: 'text/markdown',
        kind: 'text',
        bytes: bytes,
      );
      final fileId =
          fileJson(
                await postFile(tokens['owner'], {
                  'attachmentId': attachmentId,
                  'name': 'notes.md',
                }),
              )['id']
              as String;

      final served = await getContent(tokens['member'], fileId);
      expect(served.status, 200, reason: '${served.json}');
      final envelope = served.json! as Map<String, Object?>;
      expect(envelope['mime'], 'text/markdown');
      expect(envelope['size'], bytes.length);
      expect(envelope['sha256'], sha256.convert(bytes).toString());
      expect(base64Decode(envelope['dataBase64'] as String), bytes);
      expect(served.headers['Cache-Control'], 'no-store');
      expect(served.headers['X-Content-Type-Options'], 'nosniff');

      expect((await getContent(tokens['outsider'], fileId)).status, 404);
      expect((await getContent(null, fileId)).status, 401);
      expect((await getContent(tokens['member'], 'missingfile')).status, 404);
      expect((await getContent(tokens['member'], '!!!')).status, 400);

      // 磁盘内容被篡改：sha256 不一致 → 404（下发前复校）。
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
      expect((await getContent(tokens['member'], fileId)).status, 404);
      await file.writeAsBytes(original);
      expect((await getContent(tokens['member'], fileId)).status, 200);
    },
  );

  test('reports too-large content with 413 and no bytes', () async {
    // 8 MiB + 1：登记允许（≤128MiB），内容下发拒绝。
    final oversized = 8 * 1024 * 1024 + 1;
    await db.execute(
      'INSERT INTO attachments (id, owner_account_id, conversation_id, kind, '
      'mime, size, sha256, rel_path, width, height, duration_ms, '
      'extracted_text, extraction_status, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, NULL, ?, ?)',
      [
        'bigfile',
        accountIds['owner'],
        groupId,
        'file',
        'application/octet-stream',
        oversized,
        '0' * 64,
        '${accountIds['owner']}/bigfile',
        'unsupported',
        DateTime.utc(2026, 11, 30, 9).toIso8601String(),
      ],
    );
    final registered = await postFile(tokens['owner'], {
      'attachmentId': 'bigfile',
      'name': 'big.bin',
    });
    expect(registered.status, 201, reason: '${registered.json}');
    final fileId = fileJson(registered)['id'] as String;

    final served = await getContent(tokens['member'], fileId);
    expect(served.status, 413);
    final body = served.json! as Map<String, Object?>;
    expect(body['tooLarge'], isTrue);
    expect(body['size'], oversized);
    expect(body.containsKey('dataBase64'), isFalse);
    expect(served.headers['Cache-Control'], 'no-store');
  });

  test('validates list limit and ordering', () async {
    for (var index = 0; index < 3; index++) {
      final attachmentId = await upload(
        owner: 'owner',
        mime: 'application/pdf',
        kind: 'file',
        bytes: [index, index, index],
      );
      expect(
        (await postFile(tokens['owner'], {
          'attachmentId': attachmentId,
          'name': 'item-$index.pdf',
        })).status,
        201,
      );
      clock.advance(const Duration(minutes: 1));
    }
    final newest = fileItems(
      await listFiles(tokens['member'], query: {'limit': '2'}),
    );
    expect(newest.map((item) => item['name']), ['item-2.pdf', 'item-1.pdf']);
    for (final query in [
      {'limit': '0'},
      {'limit': '51'},
      {'limit': 'x'},
      {'offset': '1'},
    ]) {
      expect(
        (await listFiles(tokens['member'], query: query)).status,
        400,
        reason: 'query $query should be rejected',
      );
    }
  });

  test(
    'hides files created before a member joined when history is joined',
    () async {
      final joinedGroup = (await conversations.createGroup(
        ownerAccountId: accountIds['owner']!,
        name: 'Joined history group',
        historyVisibility: HistoryVisibility.joined,
      )).value.id;
      final before = await upload(
        owner: 'owner',
        mime: 'application/pdf',
        kind: 'file',
        bytes: [21, 21, 21],
        conversationId: joinedGroup,
      );
      final beforeId =
          fileJson(
                await postFile(tokens['owner'], {
                  'attachmentId': before,
                  'name': 'before.pdf',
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
        mime: 'application/pdf',
        kind: 'file',
        bytes: [22, 22, 22],
        conversationId: joinedGroup,
      );
      final afterId =
          fileJson(
                await postFile(tokens['owner'], {
                  'attachmentId': after,
                  'name': 'after.pdf',
                }, conversation: joinedGroup),
              )['id']
              as String;

      final memberItems = fileItems(
        await listFiles(tokens['member'], conversation: joinedGroup),
      );
      expect(memberItems.map((item) => item['id']), [afterId]);
      expect(
        (await getContent(
          tokens['member'],
          beforeId,
          conversation: joinedGroup,
        )).status,
        404,
      );
      expect(
        (await getContent(
          tokens['member'],
          afterId,
          conversation: joinedGroup,
        )).status,
        200,
      );
      expect(
        fileItems(await listFiles(tokens['owner'], conversation: joinedGroup)),
        hasLength(2),
      );
    },
  );

  test(
    'deletes the file and attachment for the uploader or the group owner',
    () async {
      final ownerAttachment = await upload(
        owner: 'owner',
        mime: 'application/pdf',
        kind: 'file',
        bytes: [31, 32, 33],
      );
      final ownerFileId =
          fileJson(
                await postFile(tokens['owner'], {
                  'attachmentId': ownerAttachment,
                  'name': 'owner.pdf',
                }),
              )['id']
              as String;
      final memberAttachment = await upload(
        owner: 'member',
        mime: 'application/pdf',
        kind: 'file',
        bytes: [41, 42, 43],
      );
      final memberFileId =
          fileJson(
                await postFile(tokens['member'], {
                  'attachmentId': memberAttachment,
                  'name': 'member.pdf',
                }),
              )['id']
              as String;

      expect((await deleteFile(tokens['member'], ownerFileId)).status, 403);
      expect((await deleteFile(tokens['outsider'], ownerFileId)).status, 404);
      expect((await deleteFile(null, ownerFileId)).status, 401);

      final relPath =
          (await db.query('SELECT rel_path FROM attachments WHERE id = ?', [
                memberAttachment,
              ])).single['rel_path']
              as String;
      expect(File('$mediaDir/$relPath').existsSync(), isTrue);
      final removed = await deleteFile(tokens['owner'], memberFileId);
      expect(removed.status, 200);
      expect(removed.json, {'removed': true});
      expect(
        await db.query('SELECT id FROM group_files WHERE id = ?', [
          memberFileId,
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

      expect((await deleteFile(tokens['owner'], ownerFileId)).status, 200);
      expect((await deleteFile(tokens['owner'], ownerFileId)).status, 404);

      final audit = await db.query(
        "SELECT meta FROM audit_log WHERE action = 'group.file.delete' "
        'ORDER BY id',
      );
      expect(audit, hasLength(2));
      expect(jsonDecode(audit.first['meta'] as String), {
        'fileId': memberFileId,
        'attachmentId': memberAttachment,
      });
      expect(audit.first['meta'] as String, isNot(contains('member.pdf')));
    },
  );
}
