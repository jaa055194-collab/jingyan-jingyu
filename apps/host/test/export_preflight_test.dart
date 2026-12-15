/// P2-10：按数据域/版本的导出导入能力表与预检（C1）。
///
/// 覆盖：能力表声明；导出 manifest 的 domains/coverage；导出预检；导入预检
/// （支持域/不支持域/旧聊天包/未知域/校验和/仅人格模式）；目标能力 blocker。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/export_capabilities.dart';
import 'package:jingyu_host/src/lifecycle/import.dart';
import 'package:test/test.dart';

Map<String, Object?> _object(Object? value) => (value as Map).cast<String, Object?>();

String _sums(Map<String, String> files) {
  final paths = files.keys.where((path) => path != 'SHA256SUMS').toList()
    ..sort();
  return paths
      .map((path) => '${sha256.convert(utf8.encode(files[path]!))}  $path')
      .join('\n');
}

/// 重算 SHA256SUMS 的包（模拟"校验和正确但内容不同"的包）。
ExportBundle _resign(ExportBundle bundle, Map<String, String> files) =>
    ExportBundle(
      ownerAccountId: bundle.ownerAccountId,
      files: {...files, 'SHA256SUMS': _sums(files)},
    );

ExportMessage _message(String id, String conv, int seq, String text) =>
    ExportMessage(
      messageId: id,
      conversationId: conv,
      seq: seq,
      senderId: 'u1',
      kind: 'text',
      body: {'text': text},
      sentAt: DateTime.utc(2026, 1, 1, 0, 0, seq),
    );

/// 只在预检里模拟"目标宿主能力探测"的落点（不参与正式导入逻辑）。
class _ProbeSink extends InMemoryImportSink implements ImportTargetProbe {
  _ProbeSink({this.aiProfiles = 1, this.acceptsIndexOnly = false});

  final int aiProfiles;
  final bool acceptsIndexOnly;

  @override
  Future<Map<String, Object?>> targetCapabilities(String ownerAccountId) async =>
      <String, Object?>{'aiProfiles': aiProfiles};

  @override
  bool get acceptsAttachmentIndexOnly => acceptsIndexOnly;
}

/// P2-10 修复前的旧聊天包：无 capabilityVersion/domains，coverage 用 pendingDomains。
ExportBundle _legacyChatOnlyBundle() {
  final files = <String, String>{
    'manifest.json': jsonEncode({
      'formatVersion': 1,
      'ownerAccountId': 'u1',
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
    'memories.json': jsonEncode({'memories': [], 'excludedT2Count': 0}),
    'conversations/c1.jsonl': jsonEncode(
      _message('m1', 'c1', 1, '旧包消息').toJson(),
    ),
  };
  files['SHA256SUMS'] = _sums(files);
  return ExportBundle(ownerAccountId: 'u1', files: files);
}

void main() {
  final blob = utf8.encode('hello');
  final blobDigest = sha256.convert(blob).toString();

  late InMemoryExportSource source;
  late ExportService service;

  setUp(() {
    source = InMemoryExportSource()
      ..setPersona({
        'personas': [
          {
            'aiProfileId': 'profile-src',
            'version': 1,
            'locked': false,
            'layers': {
              'p0': {'name': '小鲸', 'apiKey': 'sk-SECRET-abc'},
            },
          },
        ],
      })
      ..addConversation(
        ExportConversation(
          conversationId: 'c1',
          messages: [
            _message('m1', 'c1', 1, '你好'),
            _message('m2', 'c1', 2, '在吗'),
          ],
        ),
      )
      ..addMemory({'memoryId': 'mem1', 'tier': 'T0', 'text': '喜欢咖啡'})
      ..addMemory({'memoryId': 'mem2', 'tier': 'T2', 'text': 'T2-SECRET'})
      ..addAttachment({
        'attachmentId': 'a1',
        'conversationId': 'c1',
        'kind': 'file',
        'mime': 'text/plain',
        'size': blob.length,
        'sha256': blobDigest,
        'bytesIncluded': true,
        'blobBase64': base64Encode(blob),
      });
    service = ExportService(source: source, maxImportRequestBytes: 1 << 20);
  });

  group('能力表', () {
    test('按域与版本声明；四域支持，其余显式不支持并带边界', () {
      expect(exportCapabilityVersion, 1);
      final byId = {
        for (final capability in exportDomainCapabilities)
          capability.id: capability,
      };
      expect(byId.keys, [
        'chatHistory',
        'persona',
        'memories',
        'attachments',
        'aiProviders',
        'accountSettings',
        'uploadedModelAssets',
        'deviceLocalModels',
      ]);
      for (final id in ['chatHistory', 'persona', 'memories', 'attachments']) {
        expect(byId[id]!.version, 1, reason: id);
        expect(byId[id]!.exportSupported, isTrue, reason: id);
        expect(byId[id]!.importSupported, isTrue, reason: id);
      }
      for (final id in [
        'aiProviders',
        'accountSettings',
        'uploadedModelAssets',
        'deviceLocalModels',
      ]) {
        expect(byId[id]!.exportSupported, isFalse, reason: id);
        expect(byId[id]!.importSupported, isFalse, reason: id);
        expect(byId[id]!.boundary, isNotEmpty, reason: id);
      }
      // 能力表与查询一致；未知域返回 null。
      expect(exportDomainCapability('memories')!.importSupported, isTrue);
      expect(exportDomainCapability('nope'), isNull);
    });
  });

  group('导出预检', () {
    test('明示包含域、为空域、不支持域与传输预算', () async {
      final preflight = (await service.preflightExport('u1')).value;
      expect(preflight['capabilityVersion'], 1);
      expect(preflight['formatVersion'], 1);
      expect(preflight['maxTransferBytes'], 1 << 20);
      final byId = {
        for (final domain
            in (preflight['domains']! as List).cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      expect(byId['chatHistory']!['state'], 'included');
      expect(byId['chatHistory']!['counts'], {'conversations': 1, 'messages': 2});
      expect(byId['persona']!['state'], 'included');
      expect(byId['memories']!['state'], 'included');
      expect(byId['attachments']!['state'], 'included');
      expect(byId['aiProviders']!['state'], 'unsupported');
      expect(byId['uploadedModelAssets']!['state'], 'unsupported');
      expect(byId['aiProviders']!['boundary'], isNotEmpty);
      expect(
        preflight['includedDomains'],
        ['chatHistory', 'persona', 'memories', 'attachments'],
      );
      expect(
        (preflight['unsupportedDomains']! as List).map(
          (domain) => (domain as Map)['id'],
        ),
        [
          'aiProviders',
          'accountSettings',
          'uploadedModelAssets',
          'deviceLocalModels',
        ],
      );
      expect(preflight['complete'], isFalse);
    });

    test('空账号：支持域报 empty，不支持域仍明示', () async {
      final empty = ExportService(source: InMemoryExportSource());
      final preflight = (await empty.preflightExport('u2')).value;
      expect(preflight['includedDomains'], isEmpty);
      expect(
        preflight['emptyDomains'],
        ['chatHistory', 'persona', 'memories', 'attachments'],
      );
      expect((preflight['unsupportedDomains']! as List), hasLength(4));
      expect(preflight['complete'], isFalse);
    });

    test('chat-only 数据源：未提供的域标 excluded(sourceNotProvided)', () async {
      final chatOnly = ExportService(
        source: _ChatOnlySource(
          ExportConversation(conversationId: 'c1', messages: [_message('m1', 'c1', 1, 'hi')]),
        ),
      );
      final preflight = (await chatOnly.preflightExport('u1')).value;
      expect(preflight['includedDomains'], ['chatHistory']);
      expect(preflight['excludedDomains'], ['persona', 'memories', 'attachments']);
      final byId = {
        for (final domain
            in (preflight['domains']! as List).cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      expect(byId['persona']!['state'], 'excluded');
      expect(byId['persona']!['reason'], 'sourceNotProvided');
      expect(preflight['complete'], isFalse);
    });
  });

  group('manifest 分域声明', () {
    test('记录能力表版本、各域状态、覆盖率与携带的附件字节', () async {
      final bundle = (await service.export('u1')).value;
      final manifest = bundle.manifest();
      expect(manifest['capabilityVersion'], 1);
      final byId = {
        for (final domain
            in (manifest['domains']! as List).cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      expect(byId['chatHistory']!['state'], 'included');
      expect(byId['chatHistory']!['version'], 1);
      expect(byId['chatHistory']!['counts'], {'conversations': 1, 'messages': 2});
      expect(byId['persona']!['state'], 'included');
      expect(byId['persona']!['count'], 1);
      expect(byId['memories']!['state'], 'included');
      expect(byId['memories']!['count'], 1);
      expect(byId['attachments']!['state'], 'included');
      expect(byId['attachments']!['bytesExcluded'], 0);
      expect(byId['uploadedModelAssets']!['state'], 'unsupported');
      expect(byId['deviceLocalModels']!['state'], 'unsupported');

      final coverage = _object(manifest['coverage']);
      expect(coverage['scope'], 'accountData');
      expect(coverage['completeAccountExport'], false);
      expect(coverage['supportedDomainsComplete'], true);
      expect(
        coverage['includedDomains'],
        ['chatHistory', 'persona', 'memories', 'attachments'],
      );
      expect(coverage['emptyDomains'], isEmpty);
      expect(coverage['partialDomains'], isEmpty);
      expect(coverage['excludedDomains'], isEmpty);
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

      final attachments = _object(
        jsonDecode(bundle.file(ExportService.attachmentsFile)!),
      )['attachments']! as List;
      final entry = _object(attachments.single);
      expect(entry['bytesIncluded'], isTrue);
      expect(base64Decode(entry['blobBase64']! as String), blob);
      // T2 只计数、不出明文。
      expect((manifest['excluded']! as Map)['t2Memories'], 1);
      expect(bundle.allText(), isNot(contains('T2-SECRET')));
      expect(bundle.allText(), isNot(contains('sk-SECRET-abc')));
    });
  });

  group('导入预检', () {
    test('完整包的按域存在性/可导入性与不支持域', () async {
      final bundle = (await service.export('u1')).value;
      final preflight = (await ImportService().preflight(
        bundle: bundle,
        ownerAccountId: 'u1',
        sink: InMemoryImportSink(),
      )).value;
      expect(preflight['capabilityVersion'], 1);
      expect(preflight['formatVersion'], 1);
      expect(preflight['mode'], 'personaAndConversations');
      expect(preflight['checksumVerified'], isTrue);
      expect(preflight['importable'], isTrue);
      expect(preflight['blockers'], isEmpty);
      expect(preflight['problems'], isEmpty);
      final byId = {
        for (final domain
            in (preflight['domains']! as List).cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      expect(byId['chatHistory']!['present'], isTrue);
      expect(byId['chatHistory']!['action'], 'import');
      expect(byId['chatHistory']!['counts'], {'conversations': 1, 'messages': 2});
      expect(byId['persona']!['present'], isTrue);
      expect(byId['persona']!['action'], 'import');
      expect(byId['memories']!['present'], isTrue);
      expect(byId['memories']!['action'], 'import');
      expect(byId['memories']!['counts'], {'count': 1, 'excludedT2': 1});
      expect(byId['attachments']!['present'], isTrue);
      expect(byId['attachments']!['action'], 'import');
      expect(byId['attachments']!['counts'], {'count': 1, 'bytesMissing': 0});
      for (final id in [
        'aiProviders',
        'accountSettings',
        'uploadedModelAssets',
        'deviceLocalModels',
      ]) {
        expect(byId[id]!['present'], isFalse, reason: id);
        expect(byId[id]!['action'], 'unsupported', reason: id);
        expect(byId[id]!['boundary'], isNotEmpty, reason: id);
      }
      expect(
        (preflight['unsupportedDomains']! as List).map(
          (domain) => (domain as Map)['id'],
        ),
        [
          'aiProviders',
          'accountSettings',
          'uploadedModelAssets',
          'deviceLocalModels',
        ],
      );
    });

    test('旧聊天包（无新域字段）可读，预检列出 pending/不支持域，导入成功', () async {
      final legacy = _legacyChatOnlyBundle();
      final preflight = (await ImportService().preflight(
        bundle: legacy,
        ownerAccountId: 'u1',
        sink: InMemoryImportSink(),
      )).value;
      expect(preflight['checksumVerified'], isTrue);
      expect(preflight['importable'], isTrue);
      final byId = {
        for (final domain
            in (preflight['domains']! as List).cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      expect(byId['chatHistory']!['present'], isTrue);
      expect(byId['chatHistory']!['action'], 'import');
      expect(byId['persona']!['present'], isFalse);
      expect(byId['persona']!['action'], 'skip');
      expect(byId['memories']!['action'], 'skip');
      expect(byId['attachments']!['action'], 'skip');
      expect(
        (preflight['notIncludedDomains']! as List)
            .cast<Map<String, Object?>>()
            .map((domain) => '${domain['id']}:${domain['state']}'),
        ['persona:pending', 'memories:pending', 'attachments:pending'],
      );

      final sink = InMemoryImportSink();
      final report = (await ImportService().import(
        bundle: legacy,
        mode: ImportMode.personaAndConversations,
        ownerAccountId: 'u1',
        sink: sink,
      )).value;
      expect(report.importedConversations, 1);
      expect(report.importedMessages, 1);
      expect(report.importedPersona, 0);
      expect(report.importedMemories, 0);
      expect(report.importedAttachments, 0);
      expect(sink.messagesFor('u1', 'c1').single.body['text'], '旧包消息');
    });

    test('仅人格模式：未使用域的损坏不算问题，只报告人格域', () async {
      final bundle = (await service.export('u1')).value;
      final files = {...bundle.files};
      files['conversations/c1.jsonl'] =
          '${jsonEncode(_message('m1', 'c1', 1, '你好').toJson())}\n{broken: MARKER';
      final corrupt = _resign(bundle, files);
      final preflight = (await ImportService().preflight(
        bundle: corrupt,
        ownerAccountId: 'u1',
        sink: InMemoryImportSink(),
        mode: ImportMode.personaOnly,
      )).value;
      expect(preflight['mode'], 'personaOnly');
      expect(preflight['importable'], isTrue);
      final byId = {
        for (final domain
            in (preflight['domains']! as List).cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      expect(byId['persona']!['present'], isTrue);
      expect(byId['persona']!['action'], 'import');
      expect(byId['chatHistory']!['present'], isFalse);
      expect(byId['memories']!['present'], isFalse);
      expect(byId['attachments']!['present'], isFalse);

      // 同一包完整模式预检会报告会话结构问题。
      final full = (await ImportService().preflight(
        bundle: corrupt,
        ownerAccountId: 'u1',
        sink: InMemoryImportSink(),
      )).value;
      expect(full['importable'], isFalse);
      expect(
        (full['problems']! as List).map((problem) => (problem as Map)['code']),
        contains('conversationStructure'),
      );
    });

    test('校验和被篡改：checksumVerified=false 且不可导入', () async {
      final bundle = (await service.export('u1')).value;
      final tampered = ExportBundle(
        ownerAccountId: 'u1',
        files: {
          ...bundle.files,
          'conversations/c1.jsonl': jsonEncode(
            _message('m1', 'c1', 1, '被改写的消息').toJson(),
          ),
        },
      );
      final preflight = (await ImportService().preflight(
        bundle: tampered,
        ownerAccountId: 'u1',
        sink: InMemoryImportSink(),
      )).value;
      expect(preflight['checksumVerified'], isFalse);
      expect(preflight['importable'], isFalse);
      expect(
        (preflight['problems']! as List).map((problem) => (problem as Map)['code']),
        contains('checksum'),
      );
    });

    test('包中携带未知域文件：预检指出且导入整体拒绝', () async {
      final bundle = (await service.export('u1')).value;
      final files = {...bundle.files, 'vrm/model.vrm': 'MODEL-BYTES'};
      final withModel = _resign(bundle, files);
      final preflight = (await ImportService().preflight(
        bundle: withModel,
        ownerAccountId: 'u1',
        sink: InMemoryImportSink(),
      )).value;
      expect(preflight['importable'], isFalse);
      expect(
        (preflight['problems']! as List).map((problem) => (problem as Map)['code']),
        contains('packageIncompatible'),
      );
      final sink = InMemoryImportSink();
      final result = await ImportService().import(
        bundle: withModel,
        mode: ImportMode.personaAndConversations,
        ownerAccountId: 'u1',
        sink: sink,
      );
      expect(result.isErr, isTrue);
      expect(result.failureOrNull!.code, FailureCode.invalidArgument);
      expect(await sink.hasPersona('u1'), isFalse);
      expect(sink.conversationCount('u1'), 0);
    });

    test('manifest 声明未来域为 included：预检不可导入且导入拒绝', () async {
      final bundle = (await service.export('u1')).value;
      final manifest = Map<String, Object?>.of(bundle.manifest());
      final domains = List<Object?>.of(manifest['domains']! as List);
      domains.add(<String, Object?>{
        'id': 'uploadedModelAssets',
        'version': 1,
        'exportSupported': true,
        'importSupported': true,
        'state': 'included',
      });
      manifest['domains'] = domains;
      final files = {...bundle.files, 'manifest.json': jsonEncode(manifest)};
      final futurePackage = _resign(bundle, files);
      final preflight = (await ImportService().preflight(
        bundle: futurePackage,
        ownerAccountId: 'u1',
        sink: InMemoryImportSink(),
      )).value;
      expect(preflight['importable'], isFalse);
      expect(
        (preflight['problems']! as List).map((problem) => (problem as Map)['code']),
        contains('packageIncompatible'),
      );
      final result = await ImportService().import(
        bundle: futurePackage,
        mode: ImportMode.personaAndConversations,
        ownerAccountId: 'u1',
        sink: InMemoryImportSink(),
      );
      expect(result.isErr, isTrue);
      expect(result.failureOrNull!.code, FailureCode.invalidArgument);
    });
  });

  group('导入预检：目标能力 blocker', () {
    test('无人格槽位（aiProfiles=0）：人格与记忆各报 requiresSingleAiProfile', () async {
      final bundle = (await service.export('u1')).value;
      final preflight = (await ImportService().preflight(
        bundle: bundle,
        ownerAccountId: 'u1',
        sink: _ProbeSink(aiProfiles: 0),
      )).value;
      expect(preflight['importable'], isFalse);
      final blockers = (preflight['blockers']! as List)
          .cast<Map<String, Object?>>();
      expect(
        blockers.map((blocker) => '${blocker['domain']}:${blocker['code']}'),
        ['persona:requiresSingleAiProfile', 'memories:requiresSingleAiProfile'],
      );
      expect(blockers.every((blocker) => blocker['aiProfiles'] == 0), isTrue);
      final byId = {
        for (final domain
            in (preflight['domains']! as List).cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      expect(byId['persona']!['action'], 'blocked');
      expect(byId['memories']!['action'], 'blocked');
      expect(byId['chatHistory']!['action'], 'import');
      expect(byId['attachments']!['action'], 'import');
    });

    test('有唯一 AI profile 时人格/记忆不报 blocker', () async {
      final bundle = (await service.export('u1')).value;
      final preflight = (await ImportService().preflight(
        bundle: bundle,
        ownerAccountId: 'u1',
        sink: _ProbeSink(aiProfiles: 1),
      )).value;
      expect(preflight['importable'], isTrue);
      expect(preflight['blockers'], isEmpty);
    });

    test('旧格式非空人格 map：SQLite 类落点报 legacyPersonaNotImportable', () async {
      final bundle = (await service.export('u1')).value;
      final files = {
        ...bundle.files,
        'persona.json': jsonEncode({'name': '旧平面人格', 'apiKey': 'sk-x'}),
      };
      final legacyPersona = _resign(bundle, files);
      final preflight = (await ImportService().preflight(
        bundle: legacyPersona,
        ownerAccountId: 'u1',
        sink: _ProbeSink(aiProfiles: 1),
      )).value;
      expect(preflight['importable'], isFalse);
      final byId = {
        for (final domain
            in (preflight['domains']! as List).cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      expect(byId['persona']!['action'], 'blocked');
      expect(
        (preflight['blockers']! as List).map((blocker) => (blocker as Map)['code']),
        ['legacyPersonaNotImportable'],
      );
      // 没有探测能力的 InMemory 落点保持旧行为：预检不报 blocker（导入照样可写）。
      final inMemory = (await ImportService().preflight(
        bundle: legacyPersona,
        ownerAccountId: 'u1',
        sink: InMemoryImportSink(),
      )).value;
      expect(inMemory['importable'], isTrue);
    });

    test('索引-only 附件（缺 blob 字节）：SQLite 类落点报 missingAttachmentBytes', () async {
      final bundle = (await service.export('u1')).value;
      final files = {
        ...bundle.files,
        'attachments.json': jsonEncode({
          'attachments': [
            {
              'attachmentId': 'a1',
              'kind': 'file',
              'mime': 'text/plain',
              'size': blob.length,
              'sha256': blobDigest,
            },
          ],
        }),
      };
      final indexOnly = _resign(bundle, files);
      final preflight = (await ImportService().preflight(
        bundle: indexOnly,
        ownerAccountId: 'u1',
        sink: _ProbeSink(aiProfiles: 1),
      )).value;
      expect(preflight['importable'], isFalse);
      final byId = {
        for (final domain
            in (preflight['domains']! as List).cast<Map<String, Object?>>())
          domain['id'] as String: domain,
      };
      expect(byId['attachments']!['action'], 'blocked');
      expect(byId['attachments']!['counts'], {'count': 1, 'bytesMissing': 1});
      expect(
        (preflight['blockers']! as List)
            .cast<Map<String, Object?>>()
            .single['code'],
        'missingAttachmentBytes',
      );
      // 接受索引-only 的落点不报 blocker。
      final accepts = (await ImportService().preflight(
        bundle: indexOnly,
        ownerAccountId: 'u1',
        sink: _ProbeSink(aiProfiles: 1, acceptsIndexOnly: true),
      )).value;
      expect(accepts['importable'], isTrue);
    });
  });
}

/// chat-only 源：只声明 chatHistory 覆盖。
class _ChatOnlySource extends InMemoryExportSource implements ExportCoveredDomains {
  _ChatOnlySource(ExportConversation conversation) {
    addConversation(conversation);
  }

  @override
  Set<String> get coveredDomains => const {'chatHistory'};
}
