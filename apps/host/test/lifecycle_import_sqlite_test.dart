/// A-02 回归：默认装配的导入必须真实落库，重开后按 owner 读回；失败回滚。
///
/// 审计第 7 节：使用默认生产装配 + 真实 SQLite，通过真实 HTTP 完成
/// 导出 → 导入 → 关闭重开 → 按 owner 读回；owner 隔离、事务回滚、
/// 不支持域 fail-closed。
/// 默认装配启动 + 关闭重开在 CI/负载下可能超过默认 30s：
/// 宿主启动含 4×PBKDF2(600k) 与 ~150 个迁移。
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'lifecycle_test_support.dart';

String sha256Hex(String content) =>
    sha256.convert(utf8.encode(content)).toString();

Map<String, Object?> fileMap(Object? value) => (value as Map).cast();

Future<Map<String, Object?>> exportBundle(Host host, String token) async =>
    okObject(await lifecyclePost(host, Routes.lifecycleExport, token: token));

Future<HostResponse> importBundle(
  Host host,
  String token,
  Map<String, String> files, {
  String mode = 'personaAndConversations',
}) => lifecyclePost(
  host,
  Routes.lifecycleImport,
  token: token,
  body: importBody(mode, files),
);

Future<List<String>> syncedTexts(
  Host host,
  String token,
  String conversationId,
) async {
  final response = await lifecycleGet(
    host,
    lifecyclePath(Routes.sync, {'conversationId': conversationId}),
    token: token,
    query: const {'afterSeq': '0'},
  );
  final json = await okObject(response);
  return [
    for (final row in (json['messages']! as List))
      objectOf(objectOf(row)['body'])['text']! as String,
  ];
}

void main() {
  late Directory sourceDir;
  late Host sourceHost;
  late String sourceToken;
  late String sourceGroupId;
  late Map<String, Object?> sourceBundle;

  setUp(() async {
    sourceDir = await Directory.systemTemp.createTemp('jingyu-import-source-');
    sourceHost = await buildLifecycleTestHost(sourceDir);
    final (_, token) = await bootstrapLifecycleAdmin(sourceHost);
    sourceToken = token;
    sourceGroupId = await createLifecycleGroup(
      sourceHost,
      sourceToken,
      name: '导入测试群',
    );
    await sendLifecycleMessage(sourceHost, sourceToken, sourceGroupId, 's-1', '第一句');
    await sendLifecycleMessage(sourceHost, sourceToken, sourceGroupId, 's-2', '第二句');
    sourceBundle = await exportBundle(sourceHost, sourceToken);
  });

  tearDown(() async {
    await sourceHost.shutdown();
    await sourceDir.delete(recursive: true);
  });

  group('A-02 导入真实落库', () {
    test('导入 → 关闭重开 → 按 owner 通过 HTTP 读回消息', () async {
      final targetDir = await Directory.systemTemp.createTemp('jingyu-import-target-');
      addTearDown(() => targetDir.delete(recursive: true));
      var target = await buildLifecycleTestHost(targetDir);
      final (targetId, targetToken) = await bootstrapLifecycleAdmin(target);

      final files = bundleFiles(sourceBundle);
      final response = await importBundle(target, targetToken, files);
      final report = await okObject(response);
      expect(report['checksumVerified'], isTrue);
      final imported = objectOf(report['imported']);
      expect(imported['conversations'], 1);
      expect(imported['messages'], 2);
      expect(imported['persona'], 0);
      expect(imported['memories'], 0);
      expect(imported['attachments'], 0);
      expect(report['conflicts'], isEmpty);

      // 落库：会话归 owner，消息体是生产 AES-GCM 密文（非明文）。
      final database = lifecycleDatabase(target);
      final conversations = await database.query(
        'SELECT id, owner_account_id FROM social_conversations WHERE id = ?',
        [sourceGroupId],
      );
      expect(conversations, hasLength(1));
      expect(conversations.single['owner_account_id'], targetId.value);
      final storedBodies = await database.query(
        'SELECT body FROM messages WHERE conversation_id = ?',
        [sourceGroupId],
      );
      expect(storedBodies, hasLength(2));
      for (final row in storedBodies) {
        final body = row['body']! as String;
        expect(body.startsWith('v1:'), isTrue);
        expect(body, isNot(contains('第一句')));
      }

      expect(
        await syncedTexts(target, targetToken, sourceGroupId),
        ['第一句', '第二句'],
      );

      // 关闭重开：数据必须仍在，并仍可被 owner 通过 HTTP 读回。
      await target.shutdown();
      target = await buildLifecycleTestHost(targetDir);
      addTearDown(target.shutdown);
      final reopenedToken = await loginLifecycleAccount(
        target,
        targetId,
        'reopened-device',
      );
      expect(
        await syncedTexts(target, reopenedToken, sourceGroupId),
        ['第一句', '第二句'],
      );
    });

    test('owner 隔离：不同 owner 各自导入互不可读、不覆盖', () async {
      final targetDir = await Directory.systemTemp.createTemp('jingyu-import-owner-');
      addTearDown(() => targetDir.delete(recursive: true));
      final target = await buildLifecycleTestHost(targetDir);
      addTearDown(target.shutdown);
      final (_, adminToken) = await bootstrapLifecycleAdmin(target);
      final (_, otherToken) = await createLifecycleHuman(
        target,
        adminToken,
        '另一个 owner',
      );

      final files = bundleFiles(sourceBundle);
      expect((await importBundle(target, adminToken, files)).status, 200);
      final report = await okObject(
        await importBundle(target, otherToken, files),
      );
      // 同 id 会话已存在：生成新 id 并记录冲突，不覆盖对方数据。
      final conflicts = (report['conflicts']! as List).cast<Map<String, Object?>>();
      final conversationConflict = conflicts.singleWhere(
        (conflict) => conflict['kind'] == 'conversation',
      );
      final otherConversationId = conversationConflict['newId']! as String;
      expect(otherConversationId, isNot(sourceGroupId));

      expect(await syncedTexts(target, adminToken, sourceGroupId), ['第一句', '第二句']);
      expect(await syncedTexts(target, otherToken, otherConversationId), [
        '第一句',
        '第二句',
      ]);
      // 交叉访问一律 404。
      expect(
        (await lifecycleGet(
          target,
          lifecyclePath(Routes.sync, {'conversationId': otherConversationId}),
          token: adminToken,
          query: const {'afterSeq': '0'},
        )).status,
        404,
      );
      expect(
        (await lifecycleGet(
          target,
          lifecyclePath(Routes.sync, {'conversationId': sourceGroupId}),
          token: otherToken,
          query: const {'afterSeq': '0'},
        )).status,
        404,
      );
    });

    test('后加入成员不可读取导入历史（joined 隐私语义 / AC-01）', () async {
      final targetDir = await Directory.systemTemp.createTemp('jingyu-import-privacy-');
      addTearDown(() => targetDir.delete(recursive: true));
      final target = await buildLifecycleTestHost(targetDir);
      addTearDown(target.shutdown);
      final (_, ownerToken) = await bootstrapLifecycleAdmin(target);
      final (memberId, memberToken) = await createLifecycleHuman(
        target,
        ownerToken,
        '后加入成员',
      );

      final files = bundleFiles(sourceBundle);
      expect((await importBundle(target, ownerToken, files)).status, 200);

      // 真实 HTTP：owner 把新成员加入导入会话；'joined' 语义下新成员从
      // head+1 起可见，不能读取导入的私人历史。
      final join = await lifecyclePost(
        target,
        lifecyclePath(Routes.conversationMembers, {'conversationId': sourceGroupId}),
        token: ownerToken,
        body: {'accountId': memberId.value},
      );
      expect(join.status, 200, reason: '${join.json}');
      expect(await syncedTexts(target, memberToken, sourceGroupId), isEmpty);

      // 新消息仍按正常差集可见。
      await sendLifecycleMessage(target, ownerToken, sourceGroupId, 'new-1', '导入后的新消息');
      expect(await syncedTexts(target, memberToken, sourceGroupId), ['导入后的新消息']);
    });

    test('写入失败（消息主键重复）整体回滚且不返回成功计数', () async {
      final targetDir = await Directory.systemTemp.createTemp('jingyu-import-rollback-');
      addTearDown(() => targetDir.delete(recursive: true));
      final target = await buildLifecycleTestHost(targetDir);
      addTearDown(target.shutdown);
      final (_, adminToken) = await bootstrapLifecycleAdmin(target);

      final files = bundleFiles(sourceBundle);
      final conversationPath = files.keys.singleWhere(
        (path) => path.startsWith('conversations/') && path.endsWith('.jsonl'),
      );
      final duplicate = files[conversationPath]!.split('\n').first;
      files[conversationPath] = '$duplicate\n$duplicate';
      final corrupt = resignBundle(files, sha256Hex: sha256Hex);

      final response = await importBundle(target, adminToken, corrupt);
      expect(response.status, 500, reason: '存储失败必须显式失败，不返回成功计数');
      expect((response.json! as Map)['error'], 'internal');

      final database = lifecycleDatabase(target);
      expect(await rowCount(database, 'social_conversations'), 0);
      expect(await rowCount(database, 'messages'), 0);
      expect(await rowCount(database, 'message_heads'), 0);
      expect(await rowCount(database, 'social_members'), 0);
    });

    for (final (name, path, content) in [
      ('非空人格 fail-closed', 'persona.json', jsonEncode({'name': '导入人格'})),
      (
        '非空记忆 fail-closed',
        'memories.json',
        jsonEncode({
          'memories': [
            {'memoryId': 'm1', 'tier': 'T0', 'text': '记忆正文'},
          ],
          'excludedT2Count': 0,
        }),
      ),
      (
        '非空附件 fail-closed（无 blob 可校验）',
        'attachments.json',
        jsonEncode({
          'attachments': [
            {'attachmentId': 'a1', 'name': 'cat.png', 'sha256': 'deadbeef'},
          ],
        }),
      ),
    ]) {
      test(name, () async {
        final targetDir = await Directory.systemTemp.createTemp(
          'jingyu-import-unsupported-',
        );
        addTearDown(() => targetDir.delete(recursive: true));
        final target = await buildLifecycleTestHost(targetDir);
        addTearDown(target.shutdown);
        final (_, adminToken) = await bootstrapLifecycleAdmin(target);

        final files = bundleFiles(sourceBundle);
        files[path] = content;
        final bundle = resignBundle(files, sha256Hex: sha256Hex);
        final response = await importBundle(target, adminToken, bundle);
        expect(response.status, 400, reason: '不支持的域必须显式失败');
        expect((response.json! as Map)['error'], 'invalid_argument');
        final database = lifecycleDatabase(target);
        expect(await rowCount(database, 'social_conversations'), 0);
        expect(await rowCount(database, 'messages'), 0);
      });
    }
  });
}
