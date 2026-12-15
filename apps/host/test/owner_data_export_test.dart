/// P2-10 C5：默认装配端到端验收（FR-65 / AC-29）。
///
/// 合成账号分别创建各域内容（聊天、人格卡、T0/T1 记忆、附件索引+blob）→ 导出 →
/// 干净宿主导入 → 重启 → 按清单比对行数、附件摘要与引用；旧聊天包（无新域
/// 字段）仍可读；导出/导入预检明示包含域与不支持域（VRM 资产、设备本地模型、
/// provider 配置、账号设置）。
///
/// 端到端需要启动多个默认宿主，测试时限放宽；用 `dart test test/<本文件>` 定向运行。
@Timeout(Duration(minutes: 12))
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'lifecycle_test_support.dart';

Future<void> _seedOwnerAi(
  Database db, {
  required String owner,
  required String aiAccount,
  required String profile,
}) async {
  await db.execute(
    '''INSERT INTO account
       (id, display_name, kind, is_admin, disabled, password_hash, failed_passwords, locked_until)
       VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)''',
    [aiAccount, aiAccount],
  );
  await db.execute('INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)', [
    aiAccount,
    owner,
  ]);
  await db.execute('INSERT INTO ai_profile (id, account_id) VALUES (?, ?)', [
    profile,
    aiAccount,
  ]);
}

String _sums(Map<String, String> files) {
  final paths = files.keys.where((path) => path != 'SHA256SUMS').toList()
    ..sort();
  return paths
      .map((path) => '${sha256.convert(utf8.encode(files[path]!))}  $path')
      .join('\n');
}

void main() {
  test(
    '默认宿主：四域导出 → 干净宿主导入 → 重启读回；旧聊天包可读；预检明示不支持域',
    () async {
      final sourceDir = await Directory.systemTemp.createTemp(
        'jingyu-e2e-source-',
      );
      final targetDir = await Directory.systemTemp.createTemp(
        'jingyu-e2e-target-',
      );
      addTearDown(() async {
        if (await sourceDir.exists()) await sourceDir.delete(recursive: true);
        if (await targetDir.exists()) await targetDir.delete(recursive: true);
      });
      final clock = FakeClock(DateTime.utc(2026, 12, 6, 9));

      // ---------------- 源宿主：合成账号，各域内容 ----------------
      final sourceHost = await buildLifecycleTestHost(sourceDir, clock: clock);
      var sourceRunning = true;
      addTearDown(() async {
        if (sourceRunning) await sourceHost.shutdown();
      });
      final (sourceId, sourceToken) = await bootstrapLifecycleAdmin(sourceHost);
      final sourceDb = lifecycleDatabase(sourceHost);
      final sourceCipher = sourceHost.registry.services.get<ColumnCipher>();
      await _seedOwnerAi(
        sourceDb,
        owner: sourceId.value,
        aiAccount: 'ai-src',
        profile: 'profile-src',
      );

      // 人格卡（P0/P1/P2）。
      final initialized = await SqlitePersonaService.forOwner(
        ownerId: sourceId.value,
        actorAccountId: sourceId.value,
        database: sourceDb,
        cipher: sourceCipher,
        clock: clock,
      ).initialize(
        AiId.parse('profile-src'),
        initial: PersonaLayers(
          p0: const {'name': '小鲸'},
          p1: const {'style': '温柔'},
          p2: const {'boundary': '不编造事实'},
        ),
      );
      expect(initialized.isOk, isTrue, reason: '${initialized.failureOrNull}');

      // 聊天：一个群 + 一条文字消息 + 一条引用附件的文件消息。
      final groupId = await createLifecycleGroup(
        sourceHost,
        sourceToken,
        name: 'E2E 导出群',
      );
      final textMessageId = await sendLifecycleMessage(
        sourceHost,
        sourceToken,
        groupId,
        'e2e-text-1',
        'E2E 第一条文字',
      );
      final attachmentBytes = utf8.encode('E2E 附件字节');
      final sourceAttachments = AttachmentService(
        database: sourceDb,
        cipher: sourceCipher,
        mediaDir: '${sourceDir.path}/media',
        clock: clock,
      );
      final initiated = await sourceAttachments.initiateUpload(
        ownerAccountId: sourceId.value,
        mime: 'text/plain',
        size: attachmentBytes.length,
        kind: 'file',
        conversationId: groupId,
      );
      expect(initiated.isOk, isTrue, reason: '${initiated.failureOrNull}');
      final uploadId = initiated.value['uploadId']! as String;
      final chunk = await sourceAttachments.uploadChunk(
        ownerAccountId: sourceId.value,
        uploadId: uploadId,
        index: 0,
        bytes: attachmentBytes,
      );
      expect(chunk.isOk, isTrue, reason: '${chunk.failureOrNull}');
      final completed = await sourceAttachments.completeUpload(
        ownerAccountId: sourceId.value,
        uploadId: uploadId,
        expectedSha256: sha256.convert(attachmentBytes).toString(),
      );
      expect(completed.isOk, isTrue, reason: '${completed.failureOrNull}');
      final attachmentId = completed.value['id']! as String;
      final sentAttachment = await lifecyclePost(
        sourceHost,
        lifecyclePath(Routes.messages, {'conversationId': groupId}),
        token: sourceToken,
        body: {
          'clientMsgId': 'e2e-att-1',
          'kind': 'file',
          'body': {'attachmentId': attachmentId, 'name': 'e2e.txt'},
        },
      );
      expect(
        sentAttachment.status,
        200,
        reason: '${sentAttachment.json}',
      );
      final attachmentMessage = objectOf(
        objectOf(sentAttachment.json)['message'],
      );
      final attachmentMessageId = attachmentMessage['messageId']! as String;

      // 记忆：T0（关联文字消息）+ T2（不得出现在导出明文）。
      final scope = 'private:profile-src:${sourceId.value}';
      Future<void> seedMemory({
        required String id,
        required String tier,
        required String text,
        required bool linkText,
      }) async {
        await sourceDb.execute(
          '''INSERT INTO encrypted_memory
             (id, owning_operator_id, ai_profile_id, source_account_id,
              about_account_id, scope_key, tier, status, evidence,
              encrypted_body, created_at, capture_key)
             VALUES (?, ?, ?, ?, ?, ?, ?, 'active', 'userStated', ?, ?, NULL)''',
          [
            id,
            sourceId.value,
            'profile-src',
            sourceId.value,
            sourceId.value,
            scope,
            tier,
            sourceCipher.encrypt(
              text,
              aad: jsonEncode([sourceId.value, 'profile-src', scope, id]),
            ),
            '2026-12-06T09:00:00.000Z',
          ],
        );
        if (linkText) {
          await sourceDb.execute(
            'INSERT INTO memory_source_messages VALUES (?, ?)',
            [id, textMessageId],
          );
        }
      }

      await seedMemory(
        id: 'mem-e2e-1',
        tier: 't0',
        text: 'E2E 记忆：喜欢喝咖啡',
        linkText: true,
      );
      await seedMemory(
        id: 'mem-e2e-t2',
        tier: 't2',
        text: 'T2-E2E-SECRET',
        linkText: false,
      );

      // 导出预检：明示四域将随包导出、不支持域明确列出。
      final exportPreflightResponse = await lifecyclePost(
        sourceHost,
        Routes.lifecycleExportPreflight,
        token: sourceToken,
        body: {},
      );
      expect(exportPreflightResponse.status, 200);
      final exportPreflight = objectOf(exportPreflightResponse.json);
      expect(
        exportPreflight['includedDomains'],
        containsAll(['chatHistory', 'persona', 'memories', 'attachments']),
      );
      expect(
        (exportPreflight['unsupportedDomains']! as List).map(
          (domain) => (domain as Map)['id'],
        ),
        [
          'aiProviders',
          'accountSettings',
          'uploadedModelAssets',
          'deviceLocalModels',
        ],
      );
      expect(exportPreflight['complete'], isFalse);

      // 导出。
      final exportResponse = await lifecyclePost(
        sourceHost,
        Routes.lifecycleExport,
        token: sourceToken,
        body: {},
      );
      expect(exportResponse.status, 200, reason: '${exportResponse.json}');
      final bundle = objectOf(exportResponse.json);
      final files = bundleFiles(bundle);
      expect(files['SHA256SUMS'], _sums(files));
      final manifest = objectOf(bundle['manifest']);
      expect(manifest['counts'], {
        'conversations': 1,
        'messages': 2,
        'memories': 1,
        'attachments': 1,
        'persona': 1,
      });
      expect((manifest['excluded']! as Map)['t2Memories'], 1);
      expect((manifest['excluded']! as Map)['attachmentBytes'], 0);
      final coverage = objectOf(manifest['coverage']);
      expect(coverage['scope'], 'accountData');
      expect(coverage['includedDomains'], [
        'chatHistory',
        'persona',
        'memories',
        'attachments',
      ]);
      expect(coverage['partialDomains'], isEmpty);
      expect(coverage['excludedDomains'], isEmpty);
      expect(coverage['supportedDomainsComplete'], isTrue);
      expect(coverage['completeAccountExport'], isFalse);
      expect(
        (coverage['unsupportedDomains']! as List).map(
          (domain) => (domain as Map)['id'],
        ),
        [
          'aiProviders',
          'accountSettings',
          'uploadedModelAssets',
          'deviceLocalModels',
        ],
      );
      final allExportText = files.values.join('\n');
      expect(allExportText, isNot(contains('T2-E2E-SECRET')));
      expect(files.keys, containsAll(['persona.json', 'memories.json', 'attachments.json']));

      // 源宿主到此完成使命，释放资源。
      await sourceHost.shutdown();
      sourceRunning = false;

      // ---------------- 干净目标宿主 ----------------
      Host? targetHost;
      addTearDown(() async {
        try {
          await targetHost?.shutdown();
        } catch (_) {
          // 已关闭（重启测试中旧宿主已显式关闭）。
        }
      });
      targetHost = await buildLifecycleTestHost(targetDir, clock: clock);
      final (targetId, targetToken) = await bootstrapLifecycleAdmin(targetHost);
      final targetDb = lifecycleDatabase(targetHost);
      await _seedOwnerAi(
        targetDb,
        owner: targetId.value,
        aiAccount: 'ai-dst',
        profile: 'profile-dst',
      );

      // 旧聊天包（无新域字段/pendingDomains）可读：用独立会话 id 合成旧格式包，
      // 由另一个成员账号验证（不占用完整包的会话 id，避免全局会话 id 冲突）。
      final (legacyId, legacyToken) = await createLifecycleHuman(
        targetHost,
        targetToken,
        'Legacy member',
      );
      expect(files['conversations/$groupId.jsonl']!.split('\n'), hasLength(2));
      const legacyConversationId = 'legacy-conv-1';
      final legacyMessage = jsonEncode({
        'messageId': 'legacy-m1',
        'conversationId': legacyConversationId,
        'seq': 1,
        'senderId': 'legacy-sender',
        'kind': 'text',
        'body': {'text': '旧包唯一消息'},
        'sentAt': '2026-01-01T00:00:01.000Z',
      });
      final legacyFiles = <String, String>{
        'manifest.json': jsonEncode({
          'formatVersion': 1,
          'ownerAccountId': legacyId.value,
          'generatedAt': '2026-01-01T00:00:00.000Z',
          'counts': {
            'conversations': 1,
            'messages': 1,
            'memories': 0,
            'attachments': 0,
            'persona': 0,
          },
          'excluded': {'t2Memories': 0, 'byokSecrets': 'stripped'},
          'coverage': {
            'scope': 'chatHistory',
            'completeAccountExport': false,
            'pendingDomains': ['persona', 'memories', 'attachments'],
          },
        }),
        'persona.json': '{}',
        'memories.json': jsonEncode({
          'memories': <Object?>[],
          'excludedT2Count': 0,
        }),
        'conversations/$legacyConversationId.jsonl': legacyMessage,
      };
      legacyFiles['SHA256SUMS'] = _sums(legacyFiles);

      final legacyPreflightResponse = await lifecyclePost(
        targetHost,
        Routes.lifecycleImportPreflight,
        token: legacyToken,
        body: {'files': legacyFiles},
      );
      expect(legacyPreflightResponse.status, 200);
      final legacyPreflight = objectOf(legacyPreflightResponse.json);
      expect(legacyPreflight['checksumVerified'], isTrue);
      expect(legacyPreflight['importable'], isTrue);
      expect(
        (legacyPreflight['notIncludedDomains']! as List)
            .cast<Map<String, Object?>>()
            .map((domain) => '${domain['id']}:${domain['state']}'),
        ['persona:pending', 'memories:pending', 'attachments:pending'],
      );
      expect(
        (legacyPreflight['unsupportedDomains']! as List).map(
          (domain) => (domain as Map)['id'],
        ),
        [
          'aiProviders',
          'accountSettings',
          'uploadedModelAssets',
          'deviceLocalModels',
        ],
      );
      final legacyImport = await lifecyclePost(
        targetHost,
        Routes.lifecycleImport,
        token: legacyToken,
        body: {'mode': 'personaAndConversations', 'files': legacyFiles},
      );
      expect(legacyImport.status, 200, reason: '${legacyImport.json}');
      final legacyReport = objectOf(legacyImport.json);
      expect(objectOf(legacyReport['imported']), {
        'persona': 0,
        'conversations': 1,
        'messages': 1,
        'memories': 0,
        'attachments': 0,
      });
      final legacySync = await okObject(
        await lifecycleGet(
          targetHost,
          lifecyclePath(Routes.sync, {
            'conversationId': legacyConversationId,
          }),
          token: legacyToken,
          query: const {'afterSeq': '0'},
        ),
      );
      expect(
        (legacySync['messages']! as List).cast<Map<String, Object?>>().map(
          (message) =>
              objectOf(objectOf(message['body']))['text'],
        ),
        ['旧包唯一消息'],
      );

      // 完整包导入预检 + 导入到目标 owner（唯一 AI profile）。
      final importPreflightResponse = await lifecyclePost(
        targetHost,
        Routes.lifecycleImportPreflight,
        token: targetToken,
        body: {'files': files},
      );
      expect(importPreflightResponse.status, 200);
      final importPreflight = objectOf(importPreflightResponse.json);
      expect(importPreflight['checksumVerified'], isTrue);
      expect(
        importPreflight['importable'],
        isTrue,
        reason: '${importPreflight['blockers']} ${importPreflight['problems']}',
      );
      expect(importPreflight['blockers'], isEmpty);
      final preflightDomains = {
        for (final domain
            in (importPreflight['domains']! as List)
                .cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      for (final id in ['chatHistory', 'persona', 'memories', 'attachments']) {
        expect(preflightDomains[id]!['action'], 'import', reason: id);
      }
      for (final id in [
        'aiProviders',
        'accountSettings',
        'uploadedModelAssets',
        'deviceLocalModels',
      ]) {
        expect(preflightDomains[id]!['action'], 'unsupported', reason: id);
        expect(preflightDomains[id]!['boundary'], isNotEmpty, reason: id);
      }
      // 导入预检不写入。
      expect(await targetDb.query('SELECT * FROM persona_cards'), isEmpty);
      expect(await targetDb.query('SELECT * FROM attachments'), isEmpty);

      final importResponse = await lifecyclePost(
        targetHost,
        Routes.lifecycleImport,
        token: targetToken,
        body: {'mode': 'personaAndConversations', 'files': files},
      );
      expect(importResponse.status, 200, reason: '${importResponse.json}');
      final report = objectOf(importResponse.json);
      expect(report['checksumVerified'], isTrue);
      expect(objectOf(report['imported']), {
        'persona': 1,
        'conversations': 1,
        'messages': 2,
        'memories': 1,
        'attachments': 1,
      });
      expect(report['conflicts'], isEmpty);

      Future<void> verifyTarget(Host host) async {
        final db = lifecycleDatabase(host);
        final cipher = host.registry.services.get<ColumnCipher>();
        // 1) 聊天：HTTP 同步读回，消息 id/顺序与内容一致，文件消息引用附件。
        final sync = await okObject(
          await lifecycleGet(
            host,
            lifecyclePath(Routes.sync, {'conversationId': groupId}),
            token: targetToken,
            query: const {'afterSeq': '0'},
          ),
        );
        final messages = (sync['messages']! as List)
            .cast<Map<String, Object?>>();
        expect(
          messages.map((message) => message['messageId']),
          [textMessageId, attachmentMessageId],
        );
        expect(
          objectOf(objectOf(messages.first['body']))['text'],
          'E2E 第一条文字',
        );
        final attachmentBody = objectOf(objectOf(messages.last['body']));
        expect(attachmentBody['attachmentId'], attachmentId);

        // 2) 人格：真实服务读回目标 AI profile 上的当前卡。
        final persona = await SqlitePersonaService.forOwner(
          ownerId: targetId.value,
          actorAccountId: targetId.value,
          database: db,
          cipher: cipher,
          clock: clock,
        ).current(AiId.parse('profile-dst'));
        expect(persona.isOk, isTrue, reason: '${persona.failureOrNull}');
        expect(persona.value.layers.p0, {'name': '小鲸'});
        expect(persona.value.layers.p1, {'style': '温柔'});
        expect(persona.value.layers.p2, {'boundary': '不编造事实'});
        final personaRows = await db.query('SELECT * FROM persona_cards');
        expect(personaRows, hasLength(1));
        expect(personaRows.single['owner_id'], targetId.value);
        expect(personaRows.single['ai_profile_id'], 'profile-dst');

        // 3) 记忆：T0 绑定目标 owner/AI profile，正文可解密，来源消息引用保留。
        final memoryRows = await db.query('SELECT * FROM encrypted_memory');
        expect(memoryRows, hasLength(1));
        final memory = memoryRows.single;
        final targetScope = 'private:profile-dst:${targetId.value}';
        expect(memory['id'], 'mem-e2e-1');
        expect(memory['owning_operator_id'], targetId.value);
        expect(memory['ai_profile_id'], 'profile-dst');
        expect(memory['scope_key'], targetScope);
        expect(memory['source_account_id'], targetId.value);
        expect(memory['about_account_id'], targetId.value);
        expect(memory['tier'], 't0');
        expect(
          cipher
              .decrypt(
                memory['encrypted_body']! as String,
                aad: jsonEncode([
                  targetId.value,
                  'profile-dst',
                  targetScope,
                  'mem-e2e-1',
                ]),
              )
              .value,
          'E2E 记忆：喜欢喝咖啡',
        );
        final links = await db.query(
          'SELECT memory_id, source_message_id FROM memory_source_messages',
        );
        expect(links, hasLength(1));
        expect(links.single['memory_id'], 'mem-e2e-1');
        expect(links.single['source_message_id'], textMessageId);

        // 4) 附件：索引/blobs/摘要一致，消息 attachmentId 与附件会话引用可发送校验。
        final attachmentRows = await db.query('SELECT * FROM attachments');
        expect(attachmentRows, hasLength(1));
        final attachment = attachmentRows.single;
        expect(attachment['id'], attachmentId);
        expect(attachment['owner_account_id'], targetId.value);
        expect(attachment['conversation_id'], groupId);
        expect(
          attachment['sha256'],
          sha256.convert(attachmentBytes).toString(),
        );
        expect(attachment['rel_path'], '${targetId.value}/$attachmentId');
        final blob = File(
          '${targetDir.path}/media/${targetId.value}/$attachmentId',
        );
        expect(await blob.exists(), isTrue);
        final blobBytes = await blob.readAsBytes();
        expect(blobBytes, attachmentBytes);
        expect(
          sha256.convert(blobBytes).toString(),
          attachment['sha256'],
        );
        final service = AttachmentService(
          database: db,
          cipher: cipher,
          mediaDir: '${targetDir.path}/media',
          clock: clock,
        );
        final sendable = await service.assertSendable(
          ownerAccountId: targetId.value,
          attachmentId: attachmentId,
          conversationId: groupId,
        );
        expect(sendable.isOk, isTrue, reason: '${sendable.failureOrNull}');
        final metadata = await service.getAttachment(
          accountId: targetId.value,
          attachmentId: attachmentId,
          includeExtractedText: true,
        );
        expect(metadata.isOk, isTrue, reason: '${metadata.failureOrNull}');
        expect(
          metadata.value['sha256'],
          sha256.convert(attachmentBytes).toString(),
        );
        expect(metadata.value['extractedText'], 'E2E 附件字节');
      }

      await verifyTarget(targetHost);

      // 重启：关闭后重开同一 dataDir，再用新 token 读回所有域。
      await targetHost.shutdown();
      targetHost = await buildLifecycleTestHost(targetDir, clock: clock);
      final reopenedToken = await loginLifecycleAccount(
        targetHost,
        targetId,
        'reopened-device',
      );
      expect(reopenedToken, isNot(targetToken));
      // 重启后登录 token 变化：用新 token 做同步读回，其余域直读 SQLite。
      final reopenedSync = await okObject(
        await lifecycleGet(
          targetHost,
          lifecyclePath(Routes.sync, {'conversationId': groupId}),
          token: reopenedToken,
          query: const {'afterSeq': '0'},
        ),
      );
      expect(
        (reopenedSync['messages']! as List).cast<Map<String, Object?>>().length,
        2,
      );
      await verifyTarget(targetHost);
    },
  );
}
