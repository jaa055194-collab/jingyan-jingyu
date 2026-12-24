/// R3/E1 PR2：默认装配下 v2 导入包闭环端到端测试（真实 SQLite + 磁盘暂存）。
///
/// 覆盖：v2 导出→导入 roundtrip（多 AI 显式映射 + create:true、附件字节、供应商
/// 禁用草稿、绑定冲突保留目标、记忆来源重建、VRM 恢复、二次导出）、上传中断续跑、
/// 已发布重试返回原回执、create:true 预分配在发布前不可见、校验和不符 blocker 与
/// 声明缺件（declaredMissing 非 blocker）、非法/缺失映射 fail-closed、v1 wire 形状。
@Timeout(Duration(minutes: 12))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/world/vrm_assets.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'lifecycle_test_support.dart';

const int chunkSize = 256 * 1024;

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
  await db.execute(
    'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
    [aiAccount, owner],
  );
  await db.execute('INSERT INTO ai_profile (id, account_id) VALUES (?, ?)', [
    profile,
    aiAccount,
  ]);
}

Future<void> _seedPersonaCard(
  Database db,
  ColumnCipher cipher, {
  required String owner,
  required String profile,
  required String name,
}) async {
  final layers = <String, Object?>{
    'p0': {'name': name},
    'p1': {'style': 'warm'},
    'p2': {'boundary': 'private'},
  };
  await db.execute(
    '''INSERT INTO persona_cards (owner_id, ai_profile_id, version, locked, encrypted_card)
       VALUES (?, ?, 1, 0, ?)''',
    [
      owner,
      profile,
      cipher.encrypt(
        jsonEncode(layers),
        aad: jsonEncode([owner, profile, 1, 'card']),
      ),
    ],
  );
}

Future<void> _seedMemory(
  Database db,
  ColumnCipher cipher, {
  required String id,
  required String owner,
  required String profile,
  required String text,
  required List<String> messageIds,
  required Clock clock,
}) async {
  final scope = 'private:$profile:$owner';
  await db.execute(
    '''INSERT INTO encrypted_memory
       (id, owning_operator_id, ai_profile_id, source_account_id,
        about_account_id, scope_key, tier, status, evidence,
        encrypted_body, created_at, capture_key)
       VALUES (?, ?, ?, ?, ?, ?, 't0', 'active', 'userStated', ?, ?, NULL)''',
    [
      id,
      owner,
      profile,
      owner,
      owner,
      scope,
      cipher.encrypt(text, aad: jsonEncode([owner, profile, scope, id])),
      clock.now().toUtc().toIso8601String(),
    ],
  );
  for (final messageId in messageIds) {
    await db.execute('INSERT INTO memory_source_messages VALUES (?, ?)', [
      id,
      messageId,
    ]);
  }
}

Future<String> _seedAttachment(
  Host host,
  Directory dataDir,
  Database db,
  ColumnCipher cipher,
  String owner,
  String token,
  String conversationId,
  Uint8List bytes,
) async {
  final attachments = AttachmentService(
    database: db,
    cipher: cipher,
    mediaDir: '${dataDir.path}/media',
  );
  final initiated = await attachments.initiateUpload(
    ownerAccountId: owner,
    mime: 'text/plain',
    size: bytes.length,
    kind: 'file',
    conversationId: conversationId,
  );
  expect(initiated.isOk, isTrue, reason: '${initiated.failureOrNull}');
  final uploadId = initiated.value['uploadId']! as String;
  await attachments.uploadChunk(
    ownerAccountId: owner,
    uploadId: uploadId,
    index: 0,
    bytes: bytes,
  );
  final completed = await attachments.completeUpload(
    ownerAccountId: owner,
    uploadId: uploadId,
    expectedSha256: sha256.convert(bytes).toString(),
  );
  expect(completed.isOk, isTrue, reason: '${completed.failureOrNull}');
  final attachmentId = completed.value['id']! as String;
  final sent = await lifecyclePost(
    host,
    lifecyclePath(Routes.messages, {'conversationId': conversationId}),
    token: token,
    body: {
      'clientMsgId': 'e1-att-$attachmentId',
      'kind': 'file',
      'body': {'attachmentId': attachmentId, 'name': 'e1.txt'},
    },
  );
  expect(sent.status, 200, reason: '${sent.json}');
  return attachmentId;
}

Future<void> _seedVrm(
  Host host,
  String owner,
  Uint8List bytes, {
  String assetId = 'model-1',
}) async {
  final store = host.registry.services.get<VrmAssetStore>();
  final created = await store.create(
    ownerId: owner,
    assetId: assetId,
    displayName: 'M1',
  );
  expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
  await store.writeChunk(
    ownerId: owner,
    assetId: assetId,
    index: 0,
    bytes: bytes,
  );
  final completed = await store.complete(
    ownerId: owner,
    assetId: assetId,
    sha256: sha256.convert(bytes).toString(),
    sizeBytes: bytes.length,
  );
  expect(completed.isOk, isTrue, reason: '${completed.failureOrNull}');
}

/// v2 导出包：manifest + SHA256SUMS + 逐文件字节。
Future<(Map<String, Object?>, String, Map<String, List<int>>)> exportV2Package(
  Host host,
  String token,
) async {
  final created = await okObject(
    await lifecyclePost(
      host,
      Routes.lifecycleExportPackages,
      token: token,
      body: {},
    ),
  );
  final packageId = created['packageId']! as String;
  final files = <String, List<int>>{};
  for (final raw in (created['files']! as List).cast<Map<String, Object?>>()) {
    final path = raw['path']! as String;
    final size = (raw['size']! as num).toInt();
    final chunks = <int>[];
    final count = size == 0 ? 0 : (size + chunkSize - 1) ~/ chunkSize;
    for (var index = 0; index < count; index++) {
      final response = await lifecycleGet(
        host,
        lifecyclePath(Routes.lifecycleExportPackageFile, {
          'packageId': packageId,
        }),
        token: token,
        query: {'path': path, 'chunk': '$index'},
      );
      expect(response.status, 200, reason: '$path#$index: ${response.json}');
      chunks.addAll(response.bytes!);
    }
    files[path] = chunks;
  }
  return (
    objectOf(created['manifest']),
    created['sha256sums']! as String,
    files,
  );
}

Future<Map<String, Object?>> _registerPackage(
  Host host,
  String token,
  Map<String, Object?> manifest,
  String sums,
) async => okObject(
  await lifecyclePost(
    host,
    Routes.lifecycleImportPackages,
    token: token,
    body: {'manifest': manifest, 'sha256sums': sums},
  ),
);

/// 逐文件分块上传。
Future<void> uploadPackage(
  Host host,
  String token,
  String batchId,
  Map<String, List<int>> files, {
  Set<String> skip = const <String>{},
}) async {
  for (final entry in files.entries) {
    if (skip.contains(entry.key)) continue;
    final bytes = entry.value;
    for (var offset = 0; offset < bytes.length; offset += chunkSize) {
      final end = offset + chunkSize > bytes.length
          ? bytes.length
          : offset + chunkSize;
      final chunk = bytes.sublist(offset, end);
      final response = await lifecyclePost(
        host,
        lifecyclePath(Routes.lifecycleImportPackageChunks, {
          'batchId': batchId,
        }),
        token: token,
        body: {
          'path': entry.key,
          'offset': offset,
          'dataBase64': base64Encode(chunk),
          'sha256': sha256.convert(chunk).toString(),
        },
      );
      expect(
        response.status,
        200,
        reason: '${entry.key}@$offset: ${response.json}',
      );
    }
  }
}

/// 依据实际字节重建 manifest.files / SHA256SUMS（构造"声明缺件"等变体包）。
(Map<String, Object?>, String) resignPackage(
  Map<String, Object?> manifest,
  Map<String, List<int>> files,
) {
  final originalFiles = (manifest['files']! as List)
      .cast<Map<String, Object?>>();
  final updated = <String, Object?>{...manifest};
  updated['files'] = <Map<String, Object?>>[
    for (final path in files.keys.toList()..sort())
      <String, Object?>{
        ...originalFiles.singleWhere((entry) => entry['path'] == path),
        'size': files[path]!.length,
        'sha256': sha256.convert(files[path]!).toString(),
      },
  ];
  updated['totalBytes'] = files.values.fold<int>(0, (sum, b) => sum + b.length);
  final manifestText = jsonEncode(updated);
  final sums = <String, String>{
    for (final entry in files.entries)
      entry.key: sha256.convert(entry.value).toString(),
    'manifest.json': sha256.convert(utf8.encode(manifestText)).toString(),
  };
  final paths = sums.keys.toList()..sort();
  return (updated, paths.map((path) => '${sums[path]}  $path').join('\n'));
}

void main() {
  test('v2 导出→导入闭环：多 AI 映射+create、附件字节、供应商草稿、记忆来源、VRM、二次导出、重试回执', () async {
    final sourceDir = await Directory.systemTemp.createTemp('e1-v2-src-');
    final targetDir = await Directory.systemTemp.createTemp('e1-v2-dst-');
    addTearDown(() async {
      for (final dir in <Directory>[sourceDir, targetDir]) {
        try {
          if (await dir.exists()) await dir.delete(recursive: true);
        } catch (_) {
          // 清理尽力而为：Windows 上偶发的文件占用不应让测试失败。
        }
      }
    });
    final clock = FakeClock(DateTime.utc(2026, 12, 24, 9));

    // --- 源端：两个 AI profile、人格卡、群聊消息、记忆、附件、供应商/绑定、VRM。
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
    await _seedOwnerAi(
      sourceDb,
      owner: sourceId.value,
      aiAccount: 'ai-src2',
      profile: 'profile-src2',
    );
    await _seedPersonaCard(
      sourceDb,
      sourceCipher,
      owner: sourceId.value,
      profile: 'profile-src',
      name: '源 AI 一',
    );
    await _seedPersonaCard(
      sourceDb,
      sourceCipher,
      owner: sourceId.value,
      profile: 'profile-src2',
      name: '源 AI 二',
    );
    final groupId = await createLifecycleGroup(
      sourceHost,
      sourceToken,
      name: 'E1 v2 群',
    );
    final messageId = await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-v2-1',
      'v2 导入第一句',
    );
    await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-v2-2',
      'v2 导入第二句',
    );
    await _seedMemory(
      sourceDb,
      sourceCipher,
      id: 'mem-v2-a',
      owner: sourceId.value,
      profile: 'profile-src',
      text: 'v2 记忆 A',
      messageIds: [messageId],
      clock: clock,
    );
    await _seedMemory(
      sourceDb,
      sourceCipher,
      id: 'mem-v2-b',
      owner: sourceId.value,
      profile: 'profile-src2',
      text: 'v2 记忆 B',
      messageIds: const <String>[],
      clock: clock,
    );

    final attachmentBytes = Uint8List.fromList(utf8.encode('E1 v2 附件字节'));
    final attachmentId = await _seedAttachment(
      sourceHost,
      sourceDir,
      sourceDb,
      sourceCipher,
      sourceId.value,
      sourceToken,
      groupId,
      attachmentBytes,
    );

    await sourceDb.execute(
      '''INSERT INTO providers (owner_id, id, name, base_url, encrypted_key, key_mask, enabled, capabilities)
         VALUES (?, 'p1', 'Provider 1', 'https://api.example.com/v1', 'v1:secret', 'sk-****-live', 1, '["chat"]')''',
      [sourceId.value],
    );
    await sourceDb.execute(
      '''INSERT INTO model_provider_catalog (owner_id, provider_id, models, features)
         VALUES (?, 'p1', '["m1"]', '["tools"]')''',
      [sourceId.value],
    );
    await sourceDb.execute(
      '''INSERT INTO model_bindings (owner_id, ai_profile_id, capability, provider_id, model)
         VALUES (?, 'profile-src', 'chat', 'p1', 'm1')''',
      [sourceId.value],
    );
    await sourceDb.execute(
      '''INSERT INTO model_bindings (owner_id, ai_profile_id, capability, provider_id, model)
         VALUES (?, 'profile-src2', 'chat', 'p1', 'm1')''',
      [sourceId.value],
    );
    await sourceDb.execute(
      '''INSERT INTO model_binding_params
         (owner_id, ai_profile_id, capability, temperature, top_p, max_tokens)
         VALUES (?, 'profile-src', 'chat', 0.7, 0.9, 2048)''',
      [sourceId.value],
    );

    final modelBytes = Uint8List.fromList(
      List.generate(150000, (i) => i % 251),
    );
    final modelSha = sha256.convert(modelBytes).toString();
    await _seedVrm(sourceHost, sourceId.value, modelBytes);

    final (manifest, sums, files) = await exportV2Package(
      sourceHost,
      sourceToken,
    );
    // 导出包本身不得带密钥密文/掩码/认证头/带凭据 URL。
    final exportedAiConfig = utf8.decode(files['ai_config.json']!);
    expect(exportedAiConfig, isNot(contains('v1:secret')));
    expect(exportedAiConfig, isNot(contains('sk-****-live')));
    expect(exportedAiConfig, isNot(contains('user:pw')));
    expect(exportedAiConfig, isNot(contains('api_key=LEAK')));
    await sourceHost.shutdown();
    sourceRunning = false;

    // --- 目标端：A 已有一个 AI profile（含人格卡与既有 provider/绑定）。
    final targetHost = await buildLifecycleTestHost(targetDir, clock: clock);
    addTearDown(targetHost.shutdown);
    final (ownerA, tokenA) = await bootstrapLifecycleAdmin(targetHost);
    final targetDb = lifecycleDatabase(targetHost);
    final targetCipher = targetHost.registry.services.get<ColumnCipher>();
    await _seedOwnerAi(
      targetDb,
      owner: ownerA.value,
      aiAccount: 'ai-a',
      profile: 'profile-a',
    );
    await _seedPersonaCard(
      targetDb,
      targetCipher,
      owner: ownerA.value,
      profile: 'profile-a',
      name: '目标 AI',
    );
    await targetDb.execute(
      '''INSERT INTO providers (owner_id, id, name, base_url, encrypted_key, key_mask, enabled, capabilities)
         VALUES (?, 'p1', 'Target P1', 'https://target.example/v1', 'v1:target', 'tk-****', 1, '["chat"]')''',
      [ownerA.value],
    );
    await targetDb.execute(
      '''INSERT INTO model_bindings (owner_id, ai_profile_id, capability, provider_id, model)
         VALUES (?, 'profile-a', 'chat', 'p1', 'm1')''',
      [ownerA.value],
    );

    // 登记 + 分块上传。
    final registered = await _registerPackage(
      targetHost,
      tokenA,
      manifest,
      sums,
    );
    final batchId = registered['batchId']! as String;
    expect(registered['state'], 'staged');
    expect(registered['mappingVersion'], 0);
    expect(
      registered['totalBytes'],
      files.values.fold<int>(0, (s, b) => s + b.length),
    );
    await uploadPackage(targetHost, tokenA, batchId, files);

    // 预检。
    final preflight = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackagePreflight, {
          'batchId': batchId,
        }),
        token: tokenA,
        body: {},
      ),
    );
    expect(
      preflight['ready'],
      isTrue,
      reason: '${preflight['blockers']} ${preflight['problems']}',
    );
    final sourceProfiles = (preflight['sourceAiProfiles']! as List)
        .cast<Map<String, Object?>>();
    expect(
      sourceProfiles.map((p) => p['sourceAiProfileId']),
      containsAll(['profile-src', 'profile-src2']),
    );
    expect(preflight['declaredMissing'], isEmpty);
    final counts = objectOf(preflight['counts']);
    expect(counts['conversations'], 1);
    expect(counts['messages'], 3);
    expect(counts['memories'], 2);
    expect(counts['attachments'], 1);
    expect(counts['persona'], 2);
    expect(counts['providers'], 1);
    expect(counts['bindings'], 2);
    expect(counts['models'], 1);

    // 映射：profile-src → 既有 profile-a（人格/绑定冲突保留目标）；profile-src2 → create。
    final mapping = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': batchId,
        }),
        token: tokenA,
        body: {
          'aiMapping': {
            'profile-src': {'targetAiProfileId': 'profile-a'},
            'profile-src2': {'create': true},
          },
        },
      ),
    );
    expect(mapping['state'], 'mapped');
    expect(mapping['mappingVersion'], 1);
    expect(objectOf(mapping['targetProfiles'])['profile-src'], 'profile-a');
    final createdProfiles = (mapping['createdProfiles']! as List)
        .cast<Map<String, Object?>>();
    expect(createdProfiles, hasLength(1));
    final createdProfileId =
        createdProfiles.single['targetAiProfileId']! as String;
    final createdAccountId =
        createdProfiles.single['targetAiAccountId']! as String;
    expect(createdProfileId, startsWith('ai_'));

    // create:true 预分配在发布前不可见。
    expect(
      await targetDb.query('SELECT 1 FROM account WHERE id = ?', [
        createdAccountId,
      ]),
      isEmpty,
      reason: '发布前不得创建 AI 账号',
    );
    expect(
      await targetDb.query('SELECT 1 FROM ai_profile WHERE id = ?', [
        createdProfileId,
      ]),
      isEmpty,
    );

    // 同映射幂等；换映射 409。
    final sameMapping = await lifecyclePost(
      targetHost,
      lifecyclePath(Routes.lifecycleImportPackageMapping, {'batchId': batchId}),
      token: tokenA,
      body: {
        'aiMapping': {
          'profile-src': {'targetAiProfileId': 'profile-a'},
          'profile-src2': {'create': true},
        },
      },
    );
    expect(sameMapping.status, 200);
    expect(objectOf(sameMapping.json)['mappingVersion'], 1);
    final conflictingMapping = await lifecyclePost(
      targetHost,
      lifecyclePath(Routes.lifecycleImportPackageMapping, {'batchId': batchId}),
      token: tokenA,
      body: {
        'aiMapping': {
          'profile-src': {'create': true},
          'profile-src2': {'create': true},
        },
      },
    );
    expect(conflictingMapping.status, 409);

    // 发布。
    final commit = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageCommit, {
          'batchId': batchId,
        }),
        token: tokenA,
        body: {},
      ),
    );
    expect(commit['state'], 'published', reason: '${commit['receipt']}');
    final imported = objectOf(commit['imported']);
    expect(imported['conversations'], 1);
    expect(imported['messages'], 3);
    expect(imported['memories'], 2);
    expect(imported['attachments'], 1);
    expect(imported['providers'], 1);
    expect(imported['bindings'], 1);
    expect(imported['models'], 1);
    expect(commit['memorySourceMissing'], 0);
    expect(commit['memoryWatermarkHits'], 0);
    final conflicts = (commit['conflicts']! as List)
        .cast<Map<String, Object?>>();
    expect(
      conflicts.any(
        (c) => c['kind'] == 'persona' && c['oldId'] == 'profile-src',
      ),
      isTrue,
      reason: '目标已有人格卡必须保留并报告',
    );
    expect(
      conflicts.any((c) => c['kind'] == 'provider' && c['oldId'] == 'p1'),
      isTrue,
      reason: '同 id 不同内容的 provider 必须改名承接',
    );
    expect(
      conflicts.any(
        (c) => c['kind'] == 'binding' && c['oldId'] == 'profile-src/chat',
      ),
      isTrue,
      reason: '绑定冲突必须保留目标并报告',
    );

    // 已发布重试：直接返回原回执（publishedAt 不变，不重复写入）。
    final retry = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageCommit, {
          'batchId': batchId,
        }),
        token: tokenA,
        body: {},
      ),
    );
    final receipt = objectOf(commit['receipt']);
    final retryReceipt = objectOf(retry['receipt']);
    expect(retryReceipt['publishedAt'], receipt['publishedAt']);
    expect(retryReceipt['imported'], equals(receipt['imported']));
    final messageRows = await targetDb.query(
      'SELECT COUNT(*) AS c FROM messages WHERE conversation_id = ?',
      [groupId],
    );
    expect((messageRows.single['c']! as num).toInt(), 3, reason: '重试不得重复导入消息');

    // 落库事实：create:true 身份可见、人格按 profile、供应商草稿禁用、附件字节、VRM。
    final accountRow = await targetDb.query(
      'SELECT kind, disabled FROM account WHERE id = ?',
      [createdAccountId],
    );
    expect(accountRow.single['kind'], 'ai');
    expect(accountRow.single['disabled'], 0);
    final operatorRow = await targetDb.query(
      'SELECT operator_id FROM ai_operator WHERE ai_id = ?',
      [createdAccountId],
    );
    expect(operatorRow.single['operator_id'], ownerA.value);

    final personaRows = await targetDb.query(
      'SELECT ai_profile_id FROM persona_cards WHERE owner_id = ? ORDER BY ai_profile_id',
      [ownerA.value],
    );
    expect(
      personaRows.map((r) => r['ai_profile_id']),
      containsAll(['profile-a', createdProfileId]),
    );

    final providerRows = await targetDb.query(
      "SELECT id, enabled, key_mask, base_url, encrypted_key, name FROM providers WHERE owner_id = ? AND id != 'p1'",
      [ownerA.value],
    );
    expect(providerRows, hasLength(1));
    final draft = providerRows.single;
    expect(draft['enabled'], 0, reason: '含密钥 provider 必须以禁用草稿承接');
    expect(draft['key_mask'], '****', reason: '掩码只允许常量占位，不得复制源掩码');
    expect(draft['name'], 'Provider 1');
    expect(
      draft['base_url'],
      'https://api.example.com/v1',
      reason: '只承接清洗后的端点（不含凭据/查询串）',
    );
    expect(draft['encrypted_key'], isNot('v1:secret'), reason: '不得复制源密文');
    final draftKey = targetCipher.decrypt(
      draft['encrypted_key']! as String,
      aad: '${ownerA.value}:${draft['id']}:api_key',
    );
    expect(draftKey.value, 'pending-credential', reason: '目标行只存常量待配置占位密文');

    final bindingRows = await targetDb.query(
      'SELECT ai_profile_id, provider_id FROM model_bindings WHERE owner_id = ? AND capability = ?',
      [ownerA.value, 'chat'],
    );
    expect(bindingRows, hasLength(2), reason: '目标既有绑定保留 + create profile 新绑定');

    final memoryRows = await targetDb.query(
      "SELECT id, ai_profile_id FROM encrypted_memory WHERE owning_operator_id = ? AND id LIKE 'mem-v2-%'",
      [ownerA.value],
    );
    expect(memoryRows, hasLength(2));
    final memoryA = memoryRows.singleWhere((r) => r['id'] == 'mem-v2-a');
    final memoryRow = await targetDb.query(
      'SELECT scope_key, source_account_id, about_account_id FROM encrypted_memory WHERE id = ?',
      ['mem-v2-a'],
    );
    expect(
      memoryRow.single['scope_key'],
      'private:profile-a:${ownerA.value}',
      reason: 'scope 必须重映射到目标 AI profile 与目标 owner',
    );
    expect(memoryRow.single['source_account_id'], ownerA.value);
    expect(memoryRow.single['about_account_id'], ownerA.value);
    final links = await targetDb.query(
      'SELECT source_message_id FROM memory_source_messages WHERE memory_id = ?',
      [memoryA['id']],
    );
    expect(
      links.single['source_message_id'],
      messageId,
      reason: '无冲突时消息 ID 不变，来源链接应指向原 ID',
    );

    final attachmentRow = await targetDb.query(
      'SELECT sha256 FROM attachments WHERE id = ?',
      [attachmentId],
    );
    expect(
      attachmentRow.single['sha256'],
      sha256.convert(attachmentBytes).toString(),
    );
    final blob = File('${targetDir.path}/media/${ownerA.value}/$attachmentId');
    expect(await blob.readAsBytes(), attachmentBytes);

    final vrmStore = targetHost.registry.services.get<VrmAssetStore>();
    final restored = (await vrmStore.get(ownerA.value, 'model-1')).valueOrNull!;
    expect(restored.sha256, modelSha);
    expect(restored.sizeBytes, modelBytes.length);
    expect(restored.visibility.wire, 'private', reason: '恢复的模型默认私有');

    // 二次导出：恢复的数据可再次导出（记忆来源、附件、模型、供应商草稿）。
    final (reManifest, _, reFiles) = await exportV2Package(targetHost, tokenA);
    final reMemories =
        jsonDecode(utf8.decode(reFiles['memories.json']!)) as Map;
    final reMemoryList = (reMemories['memories']! as List)
        .cast<Map<String, Object?>>();
    expect(reMemoryList, hasLength(2));
    final reMemoryA = reMemoryList.singleWhere((m) => m['text'] == 'v2 记忆 A');
    expect((reMemoryA['sourceMessageIds']! as List).cast<String>(), [
      messageId,
    ]);
    final reModelIndex =
        jsonDecode(utf8.decode(reFiles['models/index.json']!)) as Map;
    final reAssets = (reModelIndex['assets']! as List)
        .cast<Map<String, Object?>>();
    expect(reAssets.single['assetId'], 'model-1');
    expect(reAssets.single['state'], 'included');
    final reAiConfig =
        jsonDecode(utf8.decode(reFiles['ai_config.json']!)) as Map;
    final reProviders = (reAiConfig['providers']! as List)
        .cast<Map<String, Object?>>();
    expect(reProviders, hasLength(2));
    final reDraft = reProviders.singleWhere((p) => p['id'] != 'p1');
    expect(reDraft['requiresCredential'], isTrue);
    expect(reDraft['credentialState'], 'placeholder');
    expect(objectOf(reManifest['counts'])['memories'], 2);

    // 跨账号隔离：B 读取/写入 A 的批次一律 404。
    final (_, tokenB) = await createLifecycleHuman(targetHost, tokenA, 'B');
    expect(
      (await lifecycleGet(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackage, {'batchId': batchId}),
        token: tokenB,
      )).status,
      404,
    );
    expect(
      (await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageChunks, {
          'batchId': batchId,
        }),
        token: tokenB,
        body: {
          'path': 'persona.json',
          'offset': 0,
          'dataBase64': base64Encode(utf8.encode('x')),
          'sha256': sha256.convert(utf8.encode('x')).toString(),
        },
      )).status,
      404,
    );
  });

  test('中断续跑 / 回执丢失 / 校验和 blocker / 声明缺件 / 非法映射 / v1 wire 形状', () async {
    final sourceDir = await Directory.systemTemp.createTemp('e1-v2b-src-');
    final targetDir = await Directory.systemTemp.createTemp('e1-v2b-dst-');
    addTearDown(() async {
      for (final dir in <Directory>[sourceDir, targetDir]) {
        try {
          if (await dir.exists()) await dir.delete(recursive: true);
        } catch (_) {
          // 清理尽力而为：Windows 上偶发的文件占用不应让测试失败。
        }
      }
    });
    final clock = FakeClock(DateTime.utc(2026, 12, 24, 10));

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
    await _seedOwnerAi(
      sourceDb,
      owner: sourceId.value,
      aiAccount: 'ai-src2',
      profile: 'profile-src2',
    );
    await _seedPersonaCard(
      sourceDb,
      sourceCipher,
      owner: sourceId.value,
      profile: 'profile-src',
      name: '源 AI',
    );
    await _seedPersonaCard(
      sourceDb,
      sourceCipher,
      owner: sourceId.value,
      profile: 'profile-src2',
      name: '源 AI 二',
    );
    final groupId = await createLifecycleGroup(
      sourceHost,
      sourceToken,
      name: 'E1 v2b 群',
    );
    final messageId = await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-v2b-1',
      'v2b 消息',
    );
    await _seedMemory(
      sourceDb,
      sourceCipher,
      id: 'mem-v2b',
      owner: sourceId.value,
      profile: 'profile-src',
      text: 'v2b 记忆',
      messageIds: [messageId],
      clock: clock,
    );
    final modelBytes = Uint8List.fromList(
      List.generate(120000, (i) => i % 241),
    );
    await _seedVrm(sourceHost, sourceId.value, modelBytes);
    final (manifest, sums, files) = await exportV2Package(
      sourceHost,
      sourceToken,
    );
    final v1Bundle = bundleFiles(
      await okObject(
        await lifecyclePost(
          sourceHost,
          Routes.lifecycleExport,
          token: sourceToken,
          body: {},
        ),
      ),
    );
    await sourceHost.shutdown();
    sourceRunning = false;

    final targetHost = await buildLifecycleTestHost(targetDir, clock: clock);
    var targetRunning = true;
    addTearDown(() async {
      if (targetRunning) await targetHost.shutdown();
    });
    final (ownerA, tokenA) = await bootstrapLifecycleAdmin(targetHost);
    final targetDb = lifecycleDatabase(targetHost);
    await _seedOwnerAi(
      targetDb,
      owner: ownerA.value,
      aiAccount: 'ai-a',
      profile: 'profile-a',
    );

    // 1) 上传中断：只传 persona.json → 预检 ready=false（fileMissing blocker）。
    final registered = await _registerPackage(
      targetHost,
      tokenA,
      manifest,
      sums,
    );
    final batchId = registered['batchId']! as String;
    await uploadPackage(
      targetHost,
      tokenA,
      batchId,
      files,
      skip: files.keys.where((path) => path != 'persona.json').toSet(),
    );
    final partial = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackagePreflight, {
          'batchId': batchId,
        }),
        token: tokenA,
        body: {},
      ),
    );
    expect(partial['ready'], isFalse);
    final blockers = (partial['blockers']! as List)
        .cast<Map<String, Object?>>();
    expect(
      blockers.where((b) => b['code'] == 'fileMissing'),
      isNotEmpty,
      reason: 'manifest 列出但包内缺件是 blocker',
    );

    // 2) 进程重启后续跑：批次与已上传进度持久。
    await targetHost.shutdown();
    targetRunning = false;
    final reopened = await buildLifecycleTestHost(targetDir, clock: clock);
    final reopenedToken = await loginLifecycleAccount(
      reopened,
      AccountId.parse(ownerA.value),
      'reopen-a',
    );
    final status = await okObject(
      await lifecycleGet(
        reopened,
        lifecyclePath(Routes.lifecycleImportPackage, {'batchId': batchId}),
        token: reopenedToken,
      ),
    );
    expect(status['state'], 'staged');
    final statusFiles = (status['files']! as List).cast<Map<String, Object?>>();
    final personaStatus = statusFiles.singleWhere(
      (f) => f['path'] == 'persona.json',
    );
    expect((personaStatus['uploadedBytes']! as num).toInt(), greaterThan(0));
    expect(personaStatus['verified'], isTrue);
    await uploadPackage(reopened, reopenedToken, batchId, files);
    final ready = await okObject(
      await lifecyclePost(
        reopened,
        lifecyclePath(Routes.lifecycleImportPackagePreflight, {
          'batchId': batchId,
        }),
        token: reopenedToken,
        body: {},
      ),
    );
    expect(ready['ready'], isTrue, reason: '${ready['blockers']}');

    // 3) create:true 预分配复用 + 发布前不可见。
    final mapping = await okObject(
      await lifecyclePost(
        reopened,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': batchId,
        }),
        token: reopenedToken,
        body: {
          'aiMapping': {
            'profile-src': {'create': true},
            'profile-src2': {'create': true},
          },
        },
      ),
    );
    final createdProfiles = (mapping['createdProfiles']! as List)
        .cast<Map<String, Object?>>();
    final createdProfileId =
        createdProfiles.singleWhere(
              (c) => c['sourceAiProfileId'] == 'profile-src',
            )['targetAiProfileId']!
            as String;
    final createdAccountId =
        createdProfiles.singleWhere(
              (c) => c['sourceAiProfileId'] == 'profile-src',
            )['targetAiAccountId']!
            as String;
    expect(
      await lifecycleDatabase(
        reopened,
      ).query('SELECT 1 FROM account WHERE id = ?', [createdAccountId]),
      isEmpty,
    );
    await reopened.shutdown();
    final resumed = await buildLifecycleTestHost(targetDir, clock: clock);
    final resumedToken = await loginLifecycleAccount(
      resumed,
      AccountId.parse(ownerA.value),
      'resume-a',
    );
    final remapped = await okObject(
      await lifecyclePost(
        resumed,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': batchId,
        }),
        token: resumedToken,
        body: {
          'aiMapping': {
            'profile-src': {'create': true},
            'profile-src2': {'create': true},
          },
        },
      ),
    );
    final remappedCreated = (remapped['createdProfiles']! as List)
        .cast<Map<String, Object?>>();
    expect(
      remappedCreated.singleWhere(
        (c) => c['sourceAiProfileId'] == 'profile-src',
      )['targetAiProfileId'],
      createdProfileId,
      reason: '续跑必须复用预分配身份',
    );

    // 4) 发布 + 回执丢失重试。
    // 冻结映射之后、发布之前：源消息原 ID 命中目标删除水位 → 发布时按源 ID 过滤，
    // 不复活已删除消息；记忆来源移除并记「删除水位命中」（不是「来源缺失」）。
    await DeleteWatermarkStore(
      database: lifecycleDatabase(resumed),
      clock: clock,
    ).recordDeletion(
      ownerId: ownerA.value,
      scopeKey: groupId,
      kind: DeleteWatermarkKind.message,
      itemId: messageId,
      sequence: 1,
    );
    final commit = await okObject(
      await lifecyclePost(
        resumed,
        lifecyclePath(Routes.lifecycleImportPackageCommit, {
          'batchId': batchId,
        }),
        token: resumedToken,
        body: {},
      ),
    );
    expect(commit['state'], 'published');
    expect(
      objectOf(commit['imported'])['messages'],
      0,
      reason: '命中删除水位的源消息不得复活',
    );
    expect(commit['memoryWatermarkHits'], 1);
    expect(commit['memorySourceMissing'], 0);
    final resumedMemoryRows = await lifecycleDatabase(resumed).query(
      "SELECT id FROM encrypted_memory WHERE owning_operator_id = ? AND id = 'mem-v2b'",
      [ownerA.value],
    );
    expect(resumedMemoryRows, hasLength(1));
    expect(
      await lifecycleDatabase(resumed).query(
        'SELECT 1 FROM memory_source_messages WHERE memory_id = ?',
        ['mem-v2b'],
      ),
      isEmpty,
      reason: '命中删除水位的来源链接必须移除',
    );
    final receipt = objectOf(commit['receipt']);
    final retry = await okObject(
      await lifecyclePost(
        resumed,
        lifecyclePath(Routes.lifecycleImportPackageCommit, {
          'batchId': batchId,
        }),
        token: resumedToken,
        body: {},
      ),
    );
    expect(objectOf(retry['receipt'])['publishedAt'], receipt['publishedAt']);
    final resumedDb = lifecycleDatabase(resumed);
    final aiRows = await resumedDb.query(
      "SELECT COUNT(*) AS c FROM account WHERE kind = 'ai' AND id = ?",
      [createdAccountId],
    );
    expect((aiRows.single['c']! as num).toInt(), 1, reason: '重试不得重复创建 AI');
    await resumed.shutdown();

    // 5) 校验和不符：同长度不同内容 → verified=false → fileChecksum blocker。
    final reopened2 = await buildLifecycleTestHost(targetDir, clock: clock);
    addTearDown(reopened2.shutdown);
    final reopened2Db = lifecycleDatabase(reopened2);
    final reopened2Token = await loginLifecycleAccount(
      reopened2,
      AccountId.parse(ownerA.value),
      'reopen-a2',
    );
    final (ownerC, tokenC) = await createLifecycleHuman(
      reopened2,
      reopened2Token,
      'C',
    );
    // owner C 也需要自有 AI profile，用于「重复目标」用例。
    await _seedOwnerAi(
      reopened2Db,
      owner: ownerC.value,
      aiAccount: 'ai-c1',
      profile: 'profile-c1',
    );
    await _seedOwnerAi(
      reopened2Db,
      owner: ownerC.value,
      aiAccount: 'ai-c2',
      profile: 'profile-c2',
    );
    final tampered = await _registerPackage(reopened2, tokenC, manifest, sums);
    final tamperedBatch = tampered['batchId']! as String;
    final tamperedPersona = List<int>.of(files['persona.json']!);
    tamperedPersona[0] = tamperedPersona[0] == 0x7b ? 0x7c : 0x7b;
    final tamperedFiles = <String, List<int>>{
      for (final entry in files.entries)
        entry.key: entry.key == 'persona.json' ? tamperedPersona : entry.value,
    };
    await uploadPackage(reopened2, tokenC, tamperedBatch, tamperedFiles);
    final tamperedPreflight = await okObject(
      await lifecyclePost(
        reopened2,
        lifecyclePath(Routes.lifecycleImportPackagePreflight, {
          'batchId': tamperedBatch,
        }),
        token: tokenC,
        body: {},
      ),
    );
    expect(tamperedPreflight['ready'], isFalse);
    final tamperedBlockers = (tamperedPreflight['blockers']! as List)
        .cast<Map<String, Object?>>();
    expect(
      tamperedBlockers.any(
        (b) => b['code'] == 'fileChecksum' && b['path'] == 'persona.json',
      ),
      isTrue,
    );
    expect(
      (await lifecyclePost(
        reopened2,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': tamperedBatch,
        }),
        token: tokenC,
        body: {
          'aiMapping': {
            'profile-src': {'create': true},
            'profile-src2': {'create': true},
          },
        },
      )).status,
      409,
      reason: '未就绪的批次不得冻结映射',
    );

    // 6) 声明缺件（declaredMissing）不是 blocker：去掉 VRM 字节并声明缺失。
    final missingFiles = <String, List<int>>{
      for (final entry in files.entries)
        if (entry.key != 'models/model-1.vrm') entry.key: entry.value,
    };
    final missingIndex =
        jsonDecode(utf8.decode(missingFiles['models/index.json']!))
            as Map<String, Object?>;
    final missingAssets = (missingIndex['assets']! as List)
        .cast<Map<String, Object?>>();
    for (final asset in missingAssets) {
      if (asset['assetId'] == 'model-1') {
        asset['state'] = 'missing';
        asset['reason'] = 'bytesUnavailable';
        asset.remove('file');
      }
    }
    missingFiles['models/index.json'] = utf8.encode(jsonEncode(missingIndex));
    final missingManifest = <String, Object?>{...manifest};
    missingManifest['missing'] = <Map<String, Object?>>[
      {
        'assetId': 'model-1',
        'reason': 'bytesUnavailable',
        'domain': 'uploadedModelAssets',
      },
    ];
    final (missingManifest2, missingSums) = resignPackage(
      missingManifest,
      missingFiles,
    );
    final missingRegistered = await _registerPackage(
      reopened2,
      tokenC,
      missingManifest2,
      missingSums,
    );
    final missingBatch = missingRegistered['batchId']! as String;
    await uploadPackage(reopened2, tokenC, missingBatch, missingFiles);
    final missingPreflight = await okObject(
      await lifecyclePost(
        reopened2,
        lifecyclePath(Routes.lifecycleImportPackagePreflight, {
          'batchId': missingBatch,
        }),
        token: tokenC,
        body: {},
      ),
    );
    expect(
      missingPreflight['ready'],
      isTrue,
      reason: '${missingPreflight['blockers']}',
    );
    final declaredMissing = (missingPreflight['declaredMissing']! as List)
        .cast<Map<String, Object?>>();
    expect(declaredMissing.map((m) => m['assetId']), contains('model-1'));

    // 7) 非法映射：漏映射 400 / 未知目标 400 / 重复目标 409。
    expect(
      (await lifecyclePost(
        reopened2,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': missingBatch,
        }),
        token: tokenC,
        body: {'aiMapping': <String, Object?>{}},
      )).status,
      400,
      reason: '漏映射 fail-closed',
    );
    expect(
      (await lifecyclePost(
        reopened2,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': missingBatch,
        }),
        token: tokenC,
        body: {
          'aiMapping': {
            'profile-src': {'targetAiProfileId': 'profile-nope'},
            'profile-src2': {'create': true},
          },
        },
      )).status,
      400,
      reason: '未知/非本账号目标 fail-closed',
    );
    expect(
      (await lifecyclePost(
        reopened2,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': missingBatch,
        }),
        token: tokenC,
        body: {
          'aiMapping': {
            'profile-src': {'targetAiProfileId': 'profile-c1'},
            'profile-src2': {'targetAiProfileId': 'profile-c1'},
          },
        },
      )).status,
      409,
      reason: '重复目标 fail-closed',
    );

    // 8) 声明缺件包发布：模型 0 个恢复，其余域照常。
    final missingMapping = await okObject(
      await lifecyclePost(
        reopened2,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': missingBatch,
        }),
        token: tokenC,
        body: {
          'aiMapping': {
            'profile-src': {'create': true},
            'profile-src2': {'create': true},
          },
        },
      ),
    );
    expect(missingMapping['mappingVersion'], 1);
    final missingCommit = await okObject(
      await lifecyclePost(
        reopened2,
        lifecyclePath(Routes.lifecycleImportPackageCommit, {
          'batchId': missingBatch,
        }),
        token: tokenC,
        body: {},
      ),
    );
    expect(objectOf(missingCommit['imported'])['models'], 0);
    // 删除水位按原始消息 ID 全局生效（同 ID 消息被 A 删除后，B/C 也不得复活）。
    expect(objectOf(missingCommit['imported'])['messages'], 0);

    // 9) v1 导入路由 wire 形状保持 {mode,checksumVerified,imported,conflicts}。
    // v2b 源端有两张人格卡；v1 导入只承接单卡，因此把包裁剪为单卡后重签。
    final singleCardPersona = objectOf(jsonDecode(v1Bundle['persona.json']!));
    final singleCards = (singleCardPersona['personas']! as List)
        .cast<Map<String, Object?>>();
    final trimmedBundle = <String, String>{
      ...v1Bundle,
      'persona.json': jsonEncode(<String, Object?>{
        'personas': [singleCards.first],
      }),
    };
    final v1ForD = resignBundle(
      trimmedBundle,
      sha256Hex: (content) => sha256.convert(utf8.encode(content)).toString(),
    );
    final importTarget = await createLifecycleHuman(
      reopened2,
      reopened2Token,
      'D',
    );
    await _seedOwnerAi(
      reopened2Db,
      owner: importTarget.$1.value,
      aiAccount: 'ai-d',
      profile: 'profile-d',
    );
    final v1Import = await lifecyclePost(
      reopened2,
      Routes.lifecycleImport,
      token: importTarget.$2,
      body: importBody('personaAndConversations', v1ForD),
    );
    expect(v1Import.status, 200, reason: '${v1Import.json}');
    expect(objectOf(v1Import.json).keys.toSet(), {
      'mode',
      'checksumVerified',
      'imported',
      'conflicts',
    }, reason: 'v1 wire 形状不得追加字段（客户端严格解析）');
  });

  test('冻结映射后目标被转交/停用：发布事务内复核 → 零写入 + 冲突 + 可重试', () async {
    final sourceDir = await Directory.systemTemp.createTemp('e1-v2c-src-');
    final targetDir = await Directory.systemTemp.createTemp('e1-v2c-dst-');
    addTearDown(() async {
      for (final dir in <Directory>[sourceDir, targetDir]) {
        try {
          if (await dir.exists()) await dir.delete(recursive: true);
        } catch (_) {}
      }
    });
    final clock = FakeClock(DateTime.utc(2026, 12, 24, 11));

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
    await _seedPersonaCard(
      sourceDb,
      sourceCipher,
      owner: sourceId.value,
      profile: 'profile-src',
      name: '源 AI',
    );
    final groupId = await createLifecycleGroup(
      sourceHost,
      sourceToken,
      name: 'E1 v2c 群',
    );
    final messageId = await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-v2c-1',
      'v2c 消息',
    );
    await _seedMemory(
      sourceDb,
      sourceCipher,
      id: 'mem-v2c',
      owner: sourceId.value,
      profile: 'profile-src',
      text: 'v2c 记忆',
      messageIds: [messageId],
      clock: clock,
    );
    await sourceDb.execute(
      '''INSERT INTO providers (owner_id, id, name, base_url, encrypted_key, key_mask, enabled, capabilities)
         VALUES (?, 'p1', 'Provider 1', 'https://api.example.com/v1', 'v1:secret', 'sk-****', 1, '["chat"]')''',
      [sourceId.value],
    );
    final (manifest, sums, files) = await exportV2Package(
      sourceHost,
      sourceToken,
    );
    await sourceHost.shutdown();
    sourceRunning = false;

    final targetHost = await buildLifecycleTestHost(targetDir, clock: clock);
    addTearDown(targetHost.shutdown);
    final (ownerA, tokenA) = await bootstrapLifecycleAdmin(targetHost);
    final (ownerB, _) = await createLifecycleHuman(targetHost, tokenA, 'B');
    final targetDb = lifecycleDatabase(targetHost);
    await _seedOwnerAi(
      targetDb,
      owner: ownerA.value,
      aiAccount: 'ai-x',
      profile: 'profile-x',
    );

    final registered = await _registerPackage(
      targetHost,
      tokenA,
      manifest,
      sums,
    );
    final batchId = registered['batchId']! as String;
    await uploadPackage(targetHost, tokenA, batchId, files);
    final mapping = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': batchId,
        }),
        token: tokenA,
        body: {
          'aiMapping': {
            'profile-src': {'targetAiProfileId': 'profile-x'},
          },
        },
      ),
    );
    expect(mapping['state'], 'mapped');

    // 映射冻结之后、发布之前：目标 AI 被转交给另一个 owner（映射仍然有效但权限变了）。
    await targetDb.execute(
      'UPDATE ai_operator SET operator_id = ? WHERE ai_id = ?',
      [ownerB.value, 'ai-x'],
    );

    final failed = await lifecyclePost(
      targetHost,
      lifecyclePath(Routes.lifecycleImportPackageCommit, {'batchId': batchId}),
      token: tokenA,
      body: {},
    );
    expect(failed.status, 409, reason: '${failed.json}');

    // 零写入：会话/消息/人格/记忆/供应商一条都不能落库。
    expect(
      await targetDb.query('SELECT 1 FROM messages WHERE conversation_id = ?', [
        groupId,
      ]),
      isEmpty,
    );
    expect(
      await targetDb.query('SELECT 1 FROM social_conversations WHERE id = ?', [
        groupId,
      ]),
      isEmpty,
    );
    expect(
      await targetDb.query('SELECT 1 FROM persona_cards WHERE owner_id = ?', [
        ownerA.value,
      ]),
      isEmpty,
    );
    expect(
      await targetDb.query(
        'SELECT 1 FROM encrypted_memory WHERE owning_operator_id = ?',
        [ownerA.value],
      ),
      isEmpty,
    );
    expect(
      await targetDb.query('SELECT 1 FROM providers WHERE owner_id = ?', [
        ownerA.value,
      ]),
      isEmpty,
    );

    // 批次可重试：失败原因保留，恢复权限后再次发布成功。
    final failedStatus = await okObject(
      await lifecycleGet(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackage, {'batchId': batchId}),
        token: tokenA,
      ),
    );
    expect(failedStatus['state'], 'failed');
    expect(failedStatus['failureReason'], 'targetProfileUnavailable');

    await targetDb.execute(
      'UPDATE ai_operator SET operator_id = ? WHERE ai_id = ?',
      [ownerA.value, 'ai-x'],
    );
    final published = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageCommit, {
          'batchId': batchId,
        }),
        token: tokenA,
        body: {},
      ),
    );
    expect(published['state'], 'published');
    expect(objectOf(published['imported'])['messages'], 1);
    expect(objectOf(published['imported'])['persona'], 1);
  });

  test('新映射版本：默认登记幂等；换映射未确认 → 409 且不建批次；显式新版本+确认建副本并发布；重复幂等；跨账号不可见', () async {
    final sourceDir = await Directory.systemTemp.createTemp('e1-v2d-src-');
    final targetDir = await Directory.systemTemp.createTemp('e1-v2d-dst-');
    addTearDown(() async {
      for (final dir in <Directory>[sourceDir, targetDir]) {
        try {
          if (await dir.exists()) await dir.delete(recursive: true);
        } catch (_) {}
      }
    });
    final clock = FakeClock(DateTime.utc(2026, 12, 24, 12));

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
    await _seedPersonaCard(
      sourceDb,
      sourceCipher,
      owner: sourceId.value,
      profile: 'profile-src',
      name: '源 AI',
    );
    final groupId = await createLifecycleGroup(
      sourceHost,
      sourceToken,
      name: 'E1 v2d 群',
    );
    final messageId = await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-v2d-1',
      'v2d 消息',
    );
    await _seedMemory(
      sourceDb,
      sourceCipher,
      id: 'mem-v2d',
      owner: sourceId.value,
      profile: 'profile-src',
      text: 'v2d 记忆',
      messageIds: [messageId],
      clock: clock,
    );
    final (manifest, sums, files) = await exportV2Package(
      sourceHost,
      sourceToken,
    );
    await sourceHost.shutdown();
    sourceRunning = false;

    final targetHost = await buildLifecycleTestHost(targetDir, clock: clock);
    addTearDown(targetHost.shutdown);
    final (ownerA, tokenA) = await bootstrapLifecycleAdmin(targetHost);
    final (ownerB, tokenB) = await createLifecycleHuman(
      targetHost,
      tokenA,
      'B',
    );
    final targetDb = lifecycleDatabase(targetHost);
    await _seedOwnerAi(
      targetDb,
      owner: ownerA.value,
      aiAccount: 'ai-a',
      profile: 'profile-a',
    );

    Future<int> batchCount(String owner, Object? digest) async =>
        (await targetDb.query(
              'SELECT COUNT(*) AS c FROM import_batches WHERE owner_account_id = ? AND package_digest = ?',
              [owner, digest],
            )).single['c']!
            as int;

    // --- 版本 1：映射到既有 profile-a，发布成功。
    final registered = await _registerPackage(
      targetHost,
      tokenA,
      manifest,
      sums,
    );
    final digest = registered['packageDigest'];
    final v1Batch = registered['batchId']! as String;
    expect(registered['mappingVersion'], 0);
    await uploadPackage(targetHost, tokenA, v1Batch, files);
    final mapV1 = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': v1Batch,
        }),
        token: tokenA,
        body: {
          'aiMapping': {
            'profile-src': {'targetAiProfileId': 'profile-a'},
          },
        },
      ),
    );
    expect(mapV1['mappingVersion'], 1);
    final commitV1 = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageCommit, {
          'batchId': v1Batch,
        }),
        token: tokenA,
        body: {},
      ),
    );
    expect(commitV1['state'], 'published');
    expect(objectOf(commitV1['imported'])['messages'], 1);
    expect(await batchCount(ownerA.value, digest), 1);

    // 默认登记：幂等返回最新（v1）批次。
    final defaultAgain = await _registerPackage(
      targetHost,
      tokenA,
      manifest,
      sums,
    );
    expect(defaultAgain['batchId'], v1Batch);
    expect(defaultAgain['state'], 'published');

    // 换映射（新版本 v2）未确认：409 明确告知会创建副本，且不建任何批次。
    final unconfirmed = await lifecyclePost(
      targetHost,
      Routes.lifecycleImportPackages,
      token: tokenA,
      body: {'manifest': manifest, 'sha256sums': sums, 'mappingVersion': 2},
    );
    expect(unconfirmed.status, 409, reason: '${unconfirmed.json}');
    final unconfirmedJson = objectOf(unconfirmed.json);
    expect(unconfirmedJson['reason'], 'confirmCreateCopyRequired');
    expect(unconfirmedJson['willCreateCopy'], isTrue);
    expect(await batchCount(ownerA.value, digest), 1, reason: '未确认不得创建新批次');

    // 显式 v2 + confirmCreateCopy：创建新副本批次（预留版本 2）。
    final copyRequest = <String, Object?>{
      'manifest': manifest,
      'sha256sums': sums,
      'mappingVersion': 2,
      'confirmCreateCopy': true,
    };
    final copyRegistered = await okObject(
      await lifecyclePost(
        targetHost,
        Routes.lifecycleImportPackages,
        token: tokenA,
        body: copyRequest,
      ),
    );
    final v2Batch = copyRegistered['batchId']! as String;
    expect(v2Batch, isNot(v1Batch));
    expect(copyRegistered['state'], 'staged');
    expect(copyRegistered['mappingVersion'], 2);
    expect(copyRegistered['newCopy'], isTrue);
    expect(copyRegistered['copyOf'], v1Batch);
    expect(await batchCount(ownerA.value, digest), 2);

    // 同一显式请求重复提交：返回同一批次（不重复建）。
    final copyAgain = await okObject(
      await lifecyclePost(
        targetHost,
        Routes.lifecycleImportPackages,
        token: tokenA,
        body: copyRequest,
      ),
    );
    expect(copyAgain['batchId'], v2Batch);
    expect(await batchCount(ownerA.value, digest), 2);

    // 已存在版本 v1 的显式登记：幂等返回 v1 批次。
    final v1Again = await okObject(
      await lifecyclePost(
        targetHost,
        Routes.lifecycleImportPackages,
        token: tokenA,
        body: {'manifest': manifest, 'sha256sums': sums, 'mappingVersion': 1},
      ),
    );
    expect(v1Again['batchId'], v1Batch);

    // 预留版本冻结：沿用预留的 v2（不再自增），换一份不同映射（create:true）。
    await uploadPackage(targetHost, tokenA, v2Batch, files);
    final preflightV2 = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackagePreflight, {
          'batchId': v2Batch,
        }),
        token: tokenA,
        body: {},
      ),
    );
    expect(preflightV2['ready'], isTrue, reason: '${preflightV2['blockers']}');
    final mapV2 = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': v2Batch,
        }),
        token: tokenA,
        body: {
          'aiMapping': {
            'profile-src': {'create': true},
          },
        },
      ),
    );
    expect(mapV2['state'], 'mapped');
    expect(mapV2['mappingVersion'], 2, reason: '预留版本批次冻结时不得再自增');
    final createdV2 = (mapV2['createdProfiles']! as List)
        .cast<Map<String, Object?>>();
    expect(createdV2, hasLength(1));

    // 发布第二份副本：会话/消息按冲突改名新增（不覆盖 v1 数据、不重复 AI/记忆）。
    final commitV2 = await okObject(
      await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageCommit, {
          'batchId': v2Batch,
        }),
        token: tokenA,
        body: {},
      ),
    );
    expect(commitV2['state'], 'published');
    final importedV2 = objectOf(commitV2['imported']);
    expect(importedV2['conversations'], 1);
    expect(importedV2['messages'], 1);
    expect(importedV2['memories'], 0, reason: '同 owner 已存在的记忆不覆盖、不重复');
    expect(importedV2['persona'], 1);
    expect(
      (await targetDb.query('SELECT COUNT(*) AS c FROM messages')).single['c'],
      2,
      reason: '两份副本各 1 条消息（第二份换新 ID），不覆盖第一份',
    );
    expect(
      (await targetDb.query(
        'SELECT COUNT(*) AS c FROM social_conversations WHERE owner_account_id = ?',
        [ownerA.value],
      )).single['c'],
      2,
    );
    expect(
      (await targetDb.query(
        "SELECT COUNT(*) AS c FROM encrypted_memory WHERE owning_operator_id = ? AND id = 'mem-v2d'",
        [ownerA.value],
      )).single['c'],
      1,
      reason: '记忆不因新版本重复',
    );
    expect(
      (await targetDb.query(
        "SELECT COUNT(*) AS c FROM account WHERE kind = 'ai' AND id = ?",
        [createdV2.single['targetAiAccountId']],
      )).single['c'],
      1,
    );
    // 已发布后换映射仍 409。
    expect(
      (await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageMapping, {
          'batchId': v2Batch,
        }),
        token: tokenA,
        body: {
          'aiMapping': {
            'profile-src': {'targetAiProfileId': 'profile-a'},
          },
        },
      )).status,
      409,
    );

    // 跨账号：B 看不到 A 的批次；B 登记同一包得到自己的 v0 批次。
    expect(
      (await lifecycleGet(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackage, {'batchId': v2Batch}),
        token: tokenB,
      )).status,
      404,
    );
    expect(
      (await lifecyclePost(
        targetHost,
        lifecyclePath(Routes.lifecycleImportPackageCommit, {
          'batchId': v2Batch,
        }),
        token: tokenB,
        body: {},
      )).status,
      404,
    );
    final bRegistered = await _registerPackage(
      targetHost,
      tokenB,
      manifest,
      sums,
    );
    expect(bRegistered['batchId'], isNot(v1Batch));
    expect(bRegistered['batchId'], isNot(v2Batch));
    expect(bRegistered['mappingVersion'], 0);
    expect(bRegistered['state'], 'staged');
    expect(await batchCount(ownerA.value, digest), 2);
    expect(await batchCount(ownerB.value, digest), 1);
  });
}
