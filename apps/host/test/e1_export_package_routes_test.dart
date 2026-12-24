/// R3/E1 PR1：默认装配下 v2 导出包 HTTP 路由端到端测试（真实 SQLite + 磁盘包目录）。
@Timeout(Duration(minutes: 6))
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
import 'package:jingyu_host/src/world/vrm_assets.dart';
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
  await db.execute(
    'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
    [aiAccount, owner],
  );
  await db.execute('INSERT INTO ai_profile (id, account_id) VALUES (?, ?)', [
    profile,
    aiAccount,
  ]);
}

void main() {
  late Directory dataDir;
  late Host host;
  late AccountId ownerId;
  late String token;
  late String groupId;
  late String attachmentId;
  late Uint8List attachmentBytes;
  late Uint8List modelBytes;
  late String modelSha;
  late Database db;
  late ColumnCipher cipher;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('e1-export-routes-');
    host = await buildLifecycleTestHost(dataDir);
    final seeded = await bootstrapLifecycleAdmin(host);
    ownerId = seeded.$1;
    token = seeded.$2;
    db = lifecycleDatabase(host);
    cipher = host.registry.services.get<ColumnCipher>();
    await _seedOwnerAi(
      db,
      owner: ownerId.value,
      aiAccount: 'ai-src',
      profile: 'profile-src',
    );

    groupId = await createLifecycleGroup(host, token, name: 'E1 导出群');
    await sendLifecycleMessage(host, token, groupId, 'e1-1', '导出第一句');
    await sendLifecycleMessage(host, token, groupId, 'e1-2', '导出第二句');

    // 真实附件（带磁盘 blob 与一条文件消息引用）。
    attachmentBytes = Uint8List.fromList(utf8.encode('E1 导出附件字节'));
    final attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${dataDir.path}/media',
    );
    final initiated = await attachments.initiateUpload(
      ownerAccountId: ownerId.value,
      mime: 'text/plain',
      size: attachmentBytes.length,
      kind: 'file',
      conversationId: groupId,
    );
    expect(initiated.isOk, isTrue, reason: '${initiated.failureOrNull}');
    final uploadId = initiated.value['uploadId']! as String;
    await attachments.uploadChunk(
      ownerAccountId: ownerId.value,
      uploadId: uploadId,
      index: 0,
      bytes: attachmentBytes,
    );
    final completed = await attachments.completeUpload(
      ownerAccountId: ownerId.value,
      uploadId: uploadId,
      expectedSha256: sha256.convert(attachmentBytes).toString(),
    );
    expect(completed.isOk, isTrue, reason: '${completed.failureOrNull}');
    attachmentId = completed.value['id']! as String;
    final sent = await lifecyclePost(
      host,
      lifecyclePath(Routes.messages, {'conversationId': groupId}),
      token: token,
      body: {
        'clientMsgId': 'e1-att-1',
        'kind': 'file',
        'body': {'attachmentId': attachmentId, 'name': 'e1.txt'},
      },
    );
    expect(sent.status, 200, reason: '${sent.json}');

    // provider / catalog / binding / params（含密钥字段，验证白名单剥离）。
    await db.execute(
      '''INSERT INTO providers (owner_id, id, name, base_url, encrypted_key, key_mask, enabled, capabilities)
         VALUES (?, 'p1', 'Provider 1', ?, 'v1:secret-cipher', 'sk-****-live', 1, '["chat"]')''',
      [ownerId.value, 'https://user:pw@api.example.com/v1?api_key=LEAK#frag'],
    );
    await db.execute(
      '''INSERT INTO model_provider_catalog (owner_id, provider_id, models, features)
         VALUES (?, 'p1', '["m1","m2"]', '["tools"]')''',
      [ownerId.value],
    );
    await db.execute(
      '''INSERT INTO model_bindings (owner_id, ai_profile_id, capability, provider_id, model)
         VALUES (?, 'profile-src', 'chat', 'p1', 'm1')''',
      [ownerId.value],
    );
    await db.execute(
      '''INSERT INTO model_binding_params
         (owner_id, ai_profile_id, capability, temperature, top_p, thinking, json_mode, max_tokens, timeout_ms)
         VALUES (?, 'profile-src', 'chat', 0.7, 0.9, 1, 0, 2048, 60000)''',
      [ownerId.value],
    );

    // VRM 资产（真实 SQLite + 磁盘字节）。
    modelBytes = Uint8List.fromList(List.generate(120000, (i) => i % 239));
    modelSha = sha256.convert(modelBytes).toString();
    final store = host.registry.services.get<VrmAssetStore>();
    final created = await store.create(
      ownerId: ownerId.value,
      assetId: 'model-1',
      displayName: 'M1',
    );
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    await store.writeChunk(
      ownerId: ownerId.value,
      assetId: 'model-1',
      index: 0,
      bytes: modelBytes,
    );
    final completedModel = await store.complete(
      ownerId: ownerId.value,
      assetId: 'model-1',
      sha256: modelSha,
      sizeBytes: modelBytes.length,
    );
    expect(
      completedModel.isOk,
      isTrue,
      reason: '${completedModel.failureOrNull}',
    );
  });

  tearDown(() async {
    await host.shutdown();
    if (await dataDir.exists()) await dataDir.delete(recursive: true);
  });

  test('v2 预检/创建/清单/分块下载/隔离/失效，v1 导出与预检保持兼容', () async {
    // v1 预检保持 capabilityVersion=1 与不支持域口径。
    final v1Preflight = objectOf(
      (await lifecyclePost(
        host,
        Routes.lifecycleExportPreflight,
        token: token,
        body: {},
      )).json,
    );
    expect(v1Preflight['capabilityVersion'], 1);
    expect(v1Preflight['formatVersion'], 1);
    // v2 预检：非密钥配置与模型资产不再是不支持域。
    final preflightResponse = await lifecyclePost(
      host,
      Routes.lifecycleExportPreflight,
      token: token,
      body: {'packageFormat': 2},
    );
    expect(preflightResponse.status, 200, reason: '${preflightResponse.json}');
    final preflight = objectOf(preflightResponse.json);
    expect(preflight['capabilityVersion'], 2);
    expect(preflight['formatVersion'], 2);
    expect(preflight['complete'], isFalse);
    final domains = (preflight['domains']! as List)
        .cast<Map<String, Object?>>();
    final byId = {for (final d in domains) d['id']!: d};
    expect(byId['chatHistory']!['state'], 'included');
    expect(byId['attachments']!['state'], 'included');
    expect(byId['aiProviders']!['state'], 'included');
    expect(byId['uploadedModelAssets']!['state'], 'included');
    expect(byId['accountSettings']!['state'], 'unsupported');
    expect(byId['deviceLocalModels']!['state'], 'unsupported');

    // 创建导出包。
    final createdResponse = await lifecyclePost(
      host,
      Routes.lifecycleExportPackages,
      token: token,
      body: {},
    );
    expect(createdResponse.status, 200, reason: '${createdResponse.json}');
    final created = objectOf(createdResponse.json);
    final packageId = created['packageId']! as String;
    expect(created['formatVersion'], 2);
    expect(created['chunkSizeBytes'], 256 * 1024);
    final manifest = objectOf(created['manifest']);
    expect(manifest['formatVersion'], 2);
    expect(manifest['capabilityVersion'], 2);
    expect(manifest['packageId'], packageId);
    final files = (created['files']! as List).cast<Map<String, Object?>>();
    final paths = files.map((f) => f['path']! as String).toSet();
    expect(
      paths,
      containsAll([
        'persona.json',
        'memories.json',
        'attachments.json',
        'ai_config.json',
        'conversations/$groupId.jsonl',
        'attachments/$attachmentId',
        'models/index.json',
        'models/model-1.vrm',
      ]),
    );
    final sha256sums = created['sha256sums']! as String;
    expect(sha256sums, contains('  manifest.json'));
    expect(sha256sums, contains('  attachments/$attachmentId'));
    expect(sha256sums, contains('  models/model-1.vrm'));

    // AI 配置白名单：不含密文/掩码/带凭据 URL。
    final aiConfig =
        jsonDecode(await _textOf(host, token, packageId, 'ai_config.json'))
            as Map;
    final providers = (aiConfig['providers']! as List)
        .cast<Map<String, Object?>>();
    expect(providers.single['id'], 'p1');
    expect(providers.single['requiresCredential'], isTrue);
    expect(providers.single['credentialState'], 'placeholder');
    expect(providers.single['baseUrl'], 'https://api.example.com/v1');
    expect(providers.single.containsKey('encrypted_key'), isFalse);
    expect(providers.single.containsKey('key_mask'), isFalse);
    final catalog = objectOf(providers.single['catalog']);
    expect(catalog['models'], ['m1', 'm2']);
    final bindings = (aiConfig['bindings']! as List)
        .cast<Map<String, Object?>>();
    expect(bindings.single['aiProfileId'], 'profile-src');
    expect(bindings.single['model'], 'm1');
    expect(objectOf(bindings.single['params'])['temperature'], 0.7);
    expect(objectOf(bindings.single['params'])['maxTokens'], 2048);

    // 清单查询。
    final status = await lifecycleGet(
      host,
      lifecyclePath(Routes.lifecycleExportPackage, {'packageId': packageId}),
      token: token,
    );
    expect(status.status, 200, reason: '${status.json}');
    expect(objectOf(status.json)['packageId'], packageId);

    // 附件字节与模型字节分块下载（内容/摘要/头部）。
    final attChunk = await lifecycleGet(
      host,
      lifecyclePath(Routes.lifecycleExportPackageFile, {
        'packageId': packageId,
      }),
      token: token,
      query: {'path': 'attachments/$attachmentId', 'chunk': '0'},
    );
    expect(attChunk.status, 200, reason: '${attChunk.json}');
    expect(attChunk.bytes, attachmentBytes);
    expect(attChunk.headers['content-type'], 'application/octet-stream');
    expect(
      attChunk.headers['x-export-chunk-sha256'],
      sha256.convert(attachmentBytes).toString(),
    );
    expect(
      attChunk.headers['x-export-file-sha256'],
      sha256.convert(attachmentBytes).toString(),
    );
    expect(attChunk.headers['x-export-chunk-count'], '1');
    expect(attChunk.headers['x-export-chunk-index'], '0');

    final modelChunk = await lifecycleGet(
      host,
      lifecyclePath(Routes.lifecycleExportPackageFile, {
        'packageId': packageId,
      }),
      token: token,
      query: {'path': 'models/model-1.vrm', 'chunk': '0'},
    );
    expect(modelChunk.status, 200);
    expect(modelChunk.bytes, modelBytes);
    expect(modelChunk.headers['x-export-file-sha256'], modelSha);

    // 模型索引。
    final modelIndex =
        jsonDecode(await _textOf(host, token, packageId, 'models/index.json'))
            as Map;
    final assets = (modelIndex['assets']! as List).cast<Map<String, Object?>>();
    expect(assets.single['assetId'], 'model-1');
    expect(assets.single['state'], 'included');
    expect(assets.single['file'], 'models/model-1.vrm');

    // 异常路径：坏路径/坏序号/未知包/跨账号/旧任务失效。
    expect(
      (await lifecycleGet(
        host,
        lifecyclePath(Routes.lifecycleExportPackageFile, {
          'packageId': packageId,
        }),
        token: token,
        query: {'path': 'attachments/$attachmentId', 'chunk': '1'},
      )).status,
      400,
    );
    expect(
      (await lifecycleGet(
        host,
        lifecyclePath(Routes.lifecycleExportPackageFile, {
          'packageId': packageId,
        }),
        token: token,
        query: {'path': '../secret', 'chunk': '0'},
      )).status,
      400,
    );
    expect(
      (await lifecycleGet(
        host,
        lifecyclePath(Routes.lifecycleExportPackage, {'packageId': 'exp-nope'}),
        token: token,
      )).status,
      404,
    );
    final (_, otherToken) = await createLifecycleHuman(host, token, 'other');
    expect(
      (await lifecycleGet(
        host,
        lifecyclePath(Routes.lifecycleExportPackage, {'packageId': packageId}),
        token: otherToken,
      )).status,
      404,
    );
    expect(
      (await lifecycleGet(
        host,
        lifecyclePath(Routes.lifecycleExportPackageFile, {
          'packageId': packageId,
        }),
        token: otherToken,
        query: {'path': 'persona.json', 'chunk': '0'},
      )).status,
      404,
    );

    // v1 导出与导入预检仍可用（兼容路径未受影响）。
    final v1Export = await lifecyclePost(
      host,
      Routes.lifecycleExport,
      token: token,
      body: {},
    );
    expect(v1Export.status, 200);
    expect(objectOf(v1Export.json)['files'], isNotNull);

    // 同账号重新创建后旧任务失效。
    final recreated = await lifecyclePost(
      host,
      Routes.lifecycleExportPackages,
      token: token,
      body: {},
    );
    expect(recreated.status, 200);
    expect(
      (await lifecycleGet(
        host,
        lifecyclePath(Routes.lifecycleExportPackage, {'packageId': packageId}),
        token: token,
      )).status,
      404,
    );
  });
}

Future<String> _textOf(
  Host host,
  String token,
  String packageId,
  String path,
) async {
  final response = await lifecycleGet(
    host,
    lifecyclePath(Routes.lifecycleExportPackageFile, {'packageId': packageId}),
    token: token,
    query: {'path': path, 'chunk': '0'},
  );
  expect(response.status, 200, reason: '$path: ${response.json}');
  return utf8.decode(response.bytes!);
}
