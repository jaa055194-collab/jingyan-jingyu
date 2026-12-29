/// R3/E1 PR1：v2 账号导出包（离线二进制包）单元测试。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/export_package.dart';
import 'package:jingyu_host/src/lifecycle/owner_ai_config_export_source.dart';
import 'package:test/test.dart';

class _Source
    implements ExportSource, ExportAttachmentContent, ExportAttachmentHolds {
  final visible = <String>{};
  final blobs = <String, Uint8List>{};
  final attachmentRows = <Map<String, Object?>>[];
  final memoryRows = <Map<String, Object?>>[];
  final conversationRows = <ExportConversation>[];
  Map<String, Object?>? personaMap;
  var holds = 0;

  @override
  Future<Map<String, Object?>?> persona(String ownerAccountId) async =>
      personaMap;

  @override
  Future<List<ExportConversation>> conversations(String ownerAccountId) async =>
      conversationRows;

  @override
  Future<List<Map<String, Object?>>> memories(String ownerAccountId) async =>
      memoryRows;

  @override
  Future<List<Map<String, Object?>>> attachments(String ownerAccountId) async =>
      [
        for (final row in attachmentRows)
          if (visible.contains(row['attachmentId'])) row,
      ];

  @override
  Future<Uint8List?> attachmentBytes(
    String ownerAccountId,
    Map<String, Object?> attachment,
  ) async => blobs[attachment['attachmentId']];

  @override
  Future<String?> beginAttachmentHold(String ownerAccountId) async {
    holds++;
    return 'h$holds';
  }

  @override
  Future<void> endAttachmentHold(String ownerAccountId, String holderId) async {
    holds--;
  }
}

class _Models implements ExportModelAssetSource {
  final items = <ExportModelAsset>[];
  final blobs = <String, Uint8List>{};

  @override
  Future<List<ExportModelAsset>> listCompleted(String ownerAccountId) async =>
      items;

  @override
  Future<Uint8List?> readBytes(
    String ownerAccountId,
    ExportModelAsset asset,
  ) async => blobs[asset.assetId];
}

class _AiConfig implements AiConfigExportSource {
  Map<String, Object?> value = const {'providers': [], 'bindings': []};

  @override
  Future<Map<String, Object?>> aiConfig(String ownerAccountId) async => value;
}

const owner = 'owner-a';

ExportMessage _message(String id, int seq, String text) => ExportMessage(
  messageId: id,
  conversationId: 'conv-1',
  seq: seq,
  senderId: owner,
  kind: 'text',
  body: {'text': text},
  sentAt: DateTime.utc(2026, 12, 24, 1),
);

void main() {
  late _Source source;
  late _Models models;
  late _AiConfig ai;
  late InMemoryExportPackageStore packageStore;
  late ExportPackageService service;
  late Uint8List bigBlob;
  late Uint8List modelBytes;

  setUp(() async {
    source = _Source();
    source.personaMap = {
      'personas': [
        {
          'aiProfileId': 'profile-src',
          'version': 1,
          'layers': {
            'p0': {'name': '小鲸'},
          },
        },
      ],
    };
    source.conversationRows.add(
      ExportConversation(
        conversationId: 'conv-1',
        messages: [_message('m-1', 1, '第一句'), _message('m-2', 2, '第二句')],
      ),
    );
    source.memoryRows.addAll([
      {
        'memoryId': 'mem-1',
        'tier': 'T0',
        'text': '喜欢咖啡',
        'aiProfileId': 'profile-src',
        'scope': 'private:profile-src:owner-a',
        'sourceMessageIds': ['m-1'],
      },
      {'memoryId': 'mem-t2', 'tier': 'T2', 'text': 'T2-SECRET'},
    ]);
    bigBlob = Uint8List.fromList(List.generate(600000, (i) => i % 253));
    source.attachmentRows.add({
      'attachmentId': 'att-big',
      'conversationId': 'conv-1',
      'kind': 'file',
      'mime': 'application/octet-stream',
      'size': bigBlob.length,
      'sha256': sha256.convert(bigBlob).toString(),
    });
    source.blobs['att-big'] = bigBlob;
    source.attachmentRows.add({
      'attachmentId': 'att-missing',
      'conversationId': 'conv-1',
      'kind': 'file',
      'mime': 'text/plain',
      'size': 12,
      'sha256': sha256.convert(utf8.encode('missing-data')).toString(),
    });
    source.visible.addAll(['att-big', 'att-missing']);

    models = _Models();
    modelBytes = Uint8List.fromList(List.generate(200000, (i) => i % 241));
    final modelSha = sha256.convert(modelBytes).toString();
    for (final id in ['model-ok', 'model-missing']) {
      models.items.add(
        ExportModelAsset(
          assetId: id,
          displayName: id == 'model-ok' ? 'OK' : 'MISSING',
          sha256: modelSha,
          sizeBytes: modelBytes.length,
          visibility: 'private',
          createdAt: DateTime.utc(2026, 12, 24, 1),
          updatedAt: DateTime.utc(2026, 12, 24, 1),
        ),
      );
    }
    models.blobs['model-ok'] = modelBytes;

    ai = _AiConfig();
    ai.value = {
      'providers': [
        {
          'id': 'p1',
          'name': 'Provider 1',
          'enabled': true,
          'capabilities': ['chat'],
          'requiresCredential': true,
          'credentialState': 'placeholder',
          'baseUrl': 'https://api.example.com/v1',
          'catalog': {
            'models': ['m1'],
            'features': [],
          },
        },
      ],
      'bindings': [
        {
          'aiProfileId': 'profile-src',
          'capability': 'chat',
          'providerId': 'p1',
          'model': 'm1',
          'params': {'temperature': 0.7},
        },
      ],
    };
    packageStore = InMemoryExportPackageStore();
    service = ExportPackageService(
      source: source,
      clock: FakeClock(DateTime.utc(2026, 12, 24, 2)),
      store: packageStore,
      models: models,
      aiConfig: ai,
    );
  });

  Map<String, Object?> manifestOf(ExportPackageJob job) => job.manifest;

  test('v2 导出包：四域+配置+模型齐全，清单/SHA256SUMS/分块/缺件与密钥边界正确', () async {
    final result = await service.create(owner);
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    final job = result.value;
    final manifest = manifestOf(job);
    expect(manifest['formatVersion'], 2);
    expect(manifest['capabilityVersion'], 2);
    expect(manifest['packageId'], job.packageId);
    expect(manifest['ownerAccountId'], owner);
    expect(job.chunkSizeBytes, 256 * 1024);

    // 数据文件齐全：四域 + AI 配置 + 模型索引与字节。
    final paths = job.files.keys.toSet();
    expect(
      paths,
      containsAll([
        'persona.json',
        'memories.json',
        'attachments.json',
        'ai_config.json',
        'conversations/conv-1.jsonl',
        'attachments/att-big',
        'models/index.json',
        'models/model-ok.vrm',
      ]),
    );
    expect(paths, isNot(contains('models/model-missing.vrm')));
    expect(paths, isNot(contains('attachments/att-missing')));

    // 计数与域状态。
    final counts = manifest['counts']! as Map;
    expect(counts['conversations'], 1);
    expect(counts['messages'], 2);
    expect(counts['memories'], 1);
    expect(counts['attachments'], 2);
    expect(counts['persona'], 1);
    expect(counts['providers'], 1);
    expect(counts['bindings'], 1);
    expect(counts['models'], 1);
    final domains = (manifest['domains']! as List).cast<Map<String, Object?>>();
    final byId = {for (final d in domains) d['id']!: d};
    expect(byId['chatHistory']!['state'], 'included');
    expect(byId['persona']!['state'], 'included');
    expect(byId['memories']!['state'], 'included');
    expect(byId['attachments']!['state'], 'included');
    expect(byId['attachments']!['partial'], isTrue);
    expect(byId['aiProviders']!['state'], 'included');
    expect(byId['uploadedModelAssets']!['state'], 'included');
    expect(byId['uploadedModelAssets']!['partial'], isTrue);
    expect(byId['accountSettings']!['state'], 'unsupported');
    expect(byId['deviceLocalModels']!['state'], 'unsupported');
    final excluded = manifest['excluded']! as Map;
    expect(excluded['t2Memories'], 1);
    expect(excluded['attachmentBytes'], 1);
    expect(excluded['modelBytesMissing'], 1);
    expect(excluded['providerSecrets'], 'placeholder');
    final missing = (manifest['missing']! as List).cast<Map<String, Object?>>();
    expect(missing.single['assetId'], 'model-missing');
    expect(missing.single['reason'], 'bytesUnavailable');

    // SHA256SUMS 覆盖全部数据文件 + manifest，且与实际写入字节一致。
    final stored = packageStore.filesOf(job.packageId);
    expect(stored.keys, containsAll(['manifest.json', 'SHA256SUMS']));
    final sums = job.sha256sums.split('\n');
    final digestByPath = <String, String>{
      for (final line in sums)
        line.substring(line.indexOf('  ') + 2): line.substring(
          0,
          line.indexOf('  '),
        ),
    };
    for (final entry in stored.entries) {
      if (entry.key == 'SHA256SUMS') continue;
      expect(
        digestByPath[entry.key],
        sha256.convert(entry.value).toString(),
        reason: '${entry.key} 的校验和必须覆盖且匹配',
      );
    }
    expect(digestByPath.length, stored.length - 1);

    // 附件索引与字节状态。
    final attachmentIndex =
        jsonDecode(utf8.decode(stored['attachments.json']!)) as Map;
    final entries = (attachmentIndex['attachments']! as List)
        .cast<Map<String, Object?>>();
    final big = entries.singleWhere((e) => e['attachmentId'] == 'att-big');
    expect(big['bytesIncluded'], isTrue);
    expect(big['file'], 'attachments/att-big');
    final missingAtt = entries.singleWhere(
      (e) => e['attachmentId'] == 'att-missing',
    );
    expect(missingAtt['bytesIncluded'], isFalse);
    expect(missingAtt.containsKey('file'), isFalse);

    // 多分块读取：长度/偏移/摘要与拼接一致。
    final info = job.files['attachments/att-big']!;
    expect(info.chunkCount(job.chunkSizeBytes), 3);
    final rebuilt = BytesBuilder(copy: false);
    for (var index = 0; index < 3; index++) {
      final chunkResult = await service.readChunk(
        owner,
        job.packageId,
        'attachments/att-big',
        index,
      );
      expect(chunkResult.isOk, isTrue);
      final chunk = chunkResult.value;
      expect(chunk.chunkCount, 3);
      expect(chunk.index, index);
      expect(chunk.offset, index * job.chunkSizeBytes);
      expect(chunk.chunkSha256, sha256.convert(chunk.bytes).toString());
      expect(chunk.fileSha256, info.sha256);
      expect(chunk.contentType, 'application/octet-stream');
      expect(
        chunk.bytes.length,
        index == 2
            ? bigBlob.length - 2 * job.chunkSizeBytes
            : job.chunkSizeBytes,
      );
      rebuilt.add(chunk.bytes);
    }
    expect(rebuilt.toBytes(), bigBlob);

    // 文本分块与索引/异常。
    final textChunk = await service.readChunk(
      owner,
      job.packageId,
      'persona.json',
      0,
    );
    expect(textChunk.isOk, isTrue);
    expect(textChunk.value.contentType, 'text/plain; charset=utf-8');
    expect(
      (await service.readChunk(
        owner,
        job.packageId,
        'attachments/att-big',
        3,
      )).isErr,
      isTrue,
    );
    expect(
      (await service.readChunk(owner, job.packageId, '../secret', 0)).isErr,
      isTrue,
    );
    expect((await service.status('other-owner', job.packageId)).isErr, isTrue);

    // AI 配置与密钥边界：无密文/掩码字段，端点已清洗。
    final aiText = utf8.decode(stored['ai_config.json']!);
    expect(aiText, isNot(contains('encrypted_key')));
    expect(aiText, isNot(contains('key_mask')));
    expect(aiText, contains('requiresCredential'));
    expect(aiText, contains('placeholder'));
    final aiDecoded = jsonDecode(aiText) as Map;
    expect(
      (aiDecoded['providers'] as List).single['baseUrl'],
      'https://api.example.com/v1',
    );
    final allText = stored.entries
        .where(
          (entry) =>
              entry.key == 'manifest.json' ||
              job.files[entry.key]?.kind == 'text',
        )
        .map((entry) => utf8.decode(entry.value))
        .join('\n');
    expect(allText, isNot(contains('T2-SECRET')));

    // 状态查询与预检。
    final status = await service.status(owner, job.packageId);
    expect(status.isOk, isTrue);
    final preflight = await service.preflight(owner);
    expect(preflight.isOk, isTrue, reason: '${preflight.failureOrNull}');
    final plan = preflight.value;
    expect(plan['formatVersion'], 2);
    expect(plan['capabilityVersion'], 2);
    expect(plan['complete'], isFalse);
    expect(
      plan['includedDomains'],
      containsAll([
        'chatHistory',
        'persona',
        'memories',
        'attachments',
        'aiProviders',
        'uploadedModelAssets',
      ]),
    );
    final unsupported = (plan['unsupportedDomains']! as List)
        .map((item) => (item as Map)['id'])
        .toList();
    // O6 追加两个显式不支持迁移的有机体域（动作偏好需重新授权、实例头只重建），
    // 其余既有声明不变。
    expect(unsupported, [
      'accountSettings',
      'deviceLocalModels',
      'organismInstanceState',
      'organismActionPreferences',
    ]);
  });

  test('授权变化后旧导出任务与清单立即失效', () async {
    final job = (await service.create(owner)).value;
    source.visible.remove('att-big');
    // 分块下载先触发指纹复验：授权变化 → conflict，并使任务失效。
    final chunk = await service.readChunk(
      owner,
      job.packageId,
      'persona.json',
      0,
    );
    expect(chunk.isErr, isTrue);
    expect(chunk.failureOrNull!.code, FailureCode.conflict);
    // 失效任务已清理：再次查询为 notFound。
    expect(
      (await service.status(owner, job.packageId)).failureOrNull!.code,
      FailureCode.notFound,
    );
    expect(packageStore.filesOf(job.packageId), isEmpty);
  });

  test('同账号重新创建导出任务使旧任务失效', () async {
    final first = (await service.create(owner)).value;
    final second = (await service.create(owner)).value;
    expect(second.packageId, isNot(first.packageId));
    expect(
      (await service.status(owner, first.packageId)).failureOrNull!.code,
      FailureCode.notFound,
    );
    expect((await service.status(owner, second.packageId)).isOk, isTrue);
  });

  test('空账号：各域为 empty，空文件 chunkCount=0，清单不伪造可恢复', () async {
    final emptySource = _Source();
    final emptyService = ExportPackageService(
      source: emptySource,
      clock: FakeClock(DateTime.utc(2026, 12, 24, 3)),
      store: InMemoryExportPackageStore(),
    );
    final job = (await emptyService.create(owner)).value;
    final manifest = job.manifest;
    expect(manifest['counts'], {
      'conversations': 0,
      'messages': 0,
      'memories': 0,
      'attachments': 0,
      'persona': 0,
      'providers': 0,
      'bindings': 0,
      'models': 0,
    });
    final domains = (manifest['domains']! as List).cast<Map<String, Object?>>();
    for (final domain in domains) {
      if (domain['exportSupported'] == true) {
        expect(domain['state'], anyOf('empty', 'excluded'));
      }
    }
    expect(job.files.keys, {
      'persona.json',
      'memories.json',
      'attachments.json',
    });
    expect(job.totalBytes, greaterThan(0));
    final preflight = (await emptyService.preflight(owner)).value;
    expect(preflight['includedDomains'], isEmpty);
  });

  test('导出任务 TTL 过期后被清理', () async {
    final clock = FakeClock(DateTime.utc(2026, 12, 24, 4));
    final expiring = ExportPackageService(
      source: source,
      clock: clock,
      store: packageStore,
      ttl: const Duration(minutes: 1),
    );
    final job = (await expiring.create(owner)).value;
    clock.advance(const Duration(minutes: 2));
    await expiring.create(owner);
    expect(
      (await expiring.status(owner, job.packageId)).failureOrNull!.code,
      FailureCode.notFound,
    );
  });
}
