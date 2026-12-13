/// 媒体能力（vision/TTS/ASR/embedding）的生产装配端口测试。
///
/// composition 是允许 import 各模块的装配层：这里用真实 SQLite（provider
/// 注册表 + 绑定矩阵 + provider key 加密）与假 HTTP transport，验证四类能力
/// 的绑定解析真的接到厂商请求，且停用/本地/私网/未绑定都诚实失败。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/composition/media_ports.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/voice/vision_understanding.dart';
import 'package:jingyu_host/src/voice/voice_gateway.dart';
import 'package:test/test.dart';

const _owner = 'alice';
final _ai = AiId.parse('profile');
const _jpeg = <int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46];

List<int> _wav({int frames = 1600}) {
  final dataSize = frames * 2;
  final bytes = <int>[
    ...'RIFF'.codeUnits,
    ..._le32(36 + dataSize),
    ...'WAVE'.codeUnits,
    ...'fmt '.codeUnits,
    ..._le32(16),
    ..._le16(1),
    ..._le16(1),
    ..._le32(16000),
    ..._le32(32000),
    ..._le16(2),
    ..._le16(16),
    ...'data'.codeUnits,
    ..._le32(dataSize),
  ];
  bytes.addAll(List<int>.filled(dataSize, 0));
  return bytes;
}

List<int> _le16(int value) => [value & 0xFF, (value >> 8) & 0xFF];

List<int> _le32(int value) => [
  value & 0xFF,
  (value >> 8) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 24) & 0xFF,
];

class _Captured {
  _Captured(this.method, this.uri, this.headers, this.body);
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final List<int>? body;
}

/// 记录受控请求并按路径返回合成的厂商响应；从不触网。
class _MediaServer {
  final List<_Captured> calls = <_Captured>[];

  Future<Result<GuardedResponse>> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    List<int>? body,
  }) async {
    calls.add(_Captured(method, uri, headers, body));
    final path = uri.path;
    if (path.endsWith('/chat/completions')) {
      return _json({
        'choices': [
          {
            'message': {'content': '画面里有一张木桌。'},
          },
        ],
      });
    }
    if (path.endsWith('/embeddings')) {
      final payload = jsonDecode(utf8.decode(body!)) as Map;
      final inputs = payload['input'] as List;
      // 第 2 个候选与 query 方向一致，作可预测排序。
      final vectors = <List<double>>[
        [1, 0],
        for (final input in inputs.skip(1))
          (input as String).contains('桂花') ? [1, 0] : [0, 1],
      ];
      if (inputs.length > 1) vectors[0] = [1, 0];
      return _json({
        'data': [
          for (var index = 0; index < vectors.length; index++)
            {'index': index, 'embedding': vectors[index]},
        ],
      });
    }
    if (path.endsWith('/audio/speech')) {
      return Ok<GuardedResponse>(
        GuardedResponse(
          statusCode: 200,
          headers: const <String, List<String>>{
            'content-type': <String>['audio/mpeg'],
          },
          body: const <int>[0xFF, 0xFB, 0x90, 0x00, 0x11, 0x22],
        ),
      );
    }
    if (path.endsWith('/audio/transcriptions')) {
      return _json({'text': '你好，世界'});
    }
    return _json({'error': 'unexpected path'}, status: 404);
  }

  Future<Result<GuardedResponse>> _json(
    Object? json, {
    int status = 200,
  }) async => Ok<GuardedResponse>(
    GuardedResponse(
      statusCode: status,
      headers: const <String, List<String>>{
        'content-type': <String>['application/json'],
      },
      body: utf8.encode(jsonEncode(json)),
    ),
  );
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late UrlGuard guard;
  late ProviderRegistry registry;
  late BindingMatrix matrix;
  late _MediaServer server;
  late String providerId;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('media-ports-');
    db = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: const [
        ...allMigrations,
        ...accountsMigrations,
        ...modelsMigrations,
        aiIdentityMigration,
        bindingMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 10));
    guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);
    await db.execute(
      "INSERT INTO account VALUES ('$_owner', 'Alice', 'human', 0, 0, 'hash', 0, 0)",
    );
    await db.execute(
      "INSERT INTO account VALUES ('ai-account', 'AI', 'ai', 0, 0, NULL, 0, 0)",
    );
    await db.execute(
      "INSERT INTO ai_operator VALUES ('ai-account', '$_owner')",
    );
    await db.execute("INSERT INTO ai_profile VALUES ('profile', 'ai-account')");
    registry = ProviderRegistry.forOwner(
      ownerId: _owner,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
    );
    providerId = (await registry.create(
      name: 'Media Provider',
      baseUrl: 'https://media.example/v1',
      apiKey: 'media-secret',
      capabilities: const {
        ProviderCapability.vision,
        ProviderCapability.tts,
        ProviderCapability.asr,
        ProviderCapability.embedding,
      },
    )).value.id;
    matrix = BindingMatrix.forOwner(_owner, db);
    server = _MediaServer();
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<void> bind(ProviderCapability capability, String model) async {
    final result = await matrix.set(
      _ai,
      capability,
      providerId: providerId,
      model: model,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
  }

  /// 把 provider 改成已登记的本机模型（既有 NFR-05 窄例外）。
  Future<void> makeLocal(String baseUrl) async {
    final port = Uri.parse(baseUrl).port;
    await db.execute(
      "UPDATE providers SET kind = 'local', base_url = ? "
      'WHERE owner_id = ? AND id = ?',
      [baseUrl, _owner, providerId],
    );
    await db.execute(
      '''
INSERT INTO local_model_configs
(owner_id, ai_profile_id, enabled, endpoint_port, model, display_name,
 installed_at, updated_at)
VALUES (?, ?, 1, ?, 'local-model', 'Local model',
        '2026-12-10T00:00:00Z', '2026-12-10T00:00:00Z')
''',
      [_owner, 'profile', port],
    );
  }

  group('vision targets', () {
    VisionTargetResolver targets() => visionTargetsFor(
      database: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
    );

    test(
      'explicit binding resolves provider/model/key/URL for the owner+AI',
      () async {
        await bind(ProviderCapability.vision, 'vision-model-1');
        final result = await targets()(owner: AccountId.parse(_owner), ai: _ai);
        expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
        final target = result.value;
        expect(target.providerId, providerId);
        expect(target.model, 'vision-model-1');
        expect(target.baseUrl, 'https://media.example/v1');
        expect(target.apiKey, 'media-secret');
        expect(target.toString().contains('media-secret'), isFalse);
      },
    );

    test(
      'account default is used when no explicit vision binding exists',
      () async {
        final saved = await matrix.setAccountDefault(
          ProviderCapability.vision,
          providerId: providerId,
          model: 'default-vision',
        );
        expect(saved.isOk, isTrue);
        final result = await targets()(owner: AccountId.parse(_owner), ai: _ai);
        expect(result.isOk, isTrue);
        expect(result.value.model, 'default-vision');
      },
    );

    test('unbound vision is modelUnavailable', () async {
      final result = await targets()(owner: AccountId.parse(_owner), ai: _ai);
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
      expect(result.failureOrNull?.message, contains('未配置'));
    });

    test('disabled provider is modelUnavailable and never rebound', () async {
      await bind(ProviderCapability.vision, 'vision-model-1');
      await registry.update(providerId, enabled: false);
      final result = await targets()(owner: AccountId.parse(_owner), ai: _ai);
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    });

    test(
      'local provider resolves through the registered loopback exception',
      () async {
        await makeLocal('http://127.0.0.1:8099/v1');
        await bind(ProviderCapability.vision, 'vision-model-1');
        final result = await targets()(owner: AccountId.parse(_owner), ai: _ai);
        expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
        expect(result.value.baseUrl, 'http://127.0.0.1:8099/v1');
        expect(result.value.localPort, 8099);
        expect(result.value.model, 'vision-model-1');
      },
    );

    test('local provider without a registered port fails closed', () async {
      await db.execute(
        "UPDATE providers SET kind = 'local', base_url = 'http://127.0.0.1:8099/v1' "
        'WHERE owner_id = ? AND id = ?',
        [_owner, providerId],
      );
      await bind(ProviderCapability.vision, 'vision-model-1');
      final result = await targets()(owner: AccountId.parse(_owner), ai: _ai);
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    });

    test('private stored URLs are rejected at request time', () async {
      await db.execute(
        "UPDATE providers SET base_url = 'http://127.0.0.1:8098/v1' "
        'WHERE owner_id = ? AND id = ?',
        [_owner, providerId],
      );
      await bind(ProviderCapability.vision, 'vision-model-1');
      final result = await targets()(owner: AccountId.parse(_owner), ai: _ai);
      expect(result.failureOrNull?.code, FailureCode.forbidden);
    });

    test(
      'composed understanding sends the frame to the bound vendor',
      () async {
        await bind(ProviderCapability.vision, 'vision-model-1');
        final understanding = visionUnderstandingFor(
          database: db,
          cipher: cipher,
          urlGuard: guard,
          clock: clock,
          request: server.request,
        );
        final result = await (understanding as ContextualVisionUnderstanding)
            .describeFor(
              ownerAccountId: AccountId.parse(_owner),
              ai: _ai,
              imageBytes: _jpeg,
              mime: 'image/jpeg',
            );
        expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
        expect(result.value.summary, '画面里有一张木桌。');
        final call = server.calls.single;
        expect(
          call.uri.toString(),
          'https://media.example/v1/chat/completions',
        );
        expect(call.headers['authorization'], 'Bearer media-secret');
        final payload = jsonDecode(utf8.decode(call.body!)) as Map;
        expect(payload['model'], 'vision-model-1');
      },
    );
  });

  group('tts binding resolver', () {
    TtsBindingResolver resolver() => ttsBindingResolverFor(
      database: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      request: server.request,
    );

    test('bound TTS synthesizes through the provider registry', () async {
      await bind(ProviderCapability.tts, 'tts-model-1');
      final resolved = await resolver()(_ai);
      expect(resolved.isOk, isTrue, reason: resolved.failureOrNull?.message);
      final binding = resolved.value!;
      expect(binding.providerId, providerId);
      expect(binding.model, 'tts-model-1');

      final speech = await binding.adapter.synthesize(
        provider: binding.providerId,
        model: binding.model,
        voiceId: 'voice-1',
        text: '你好',
        params: const {'response_format': 'mp3'},
      );
      expect(speech.isOk, isTrue, reason: speech.failureOrNull?.message);
      expect(speech.value.audio, isNotNull);
      final call = server.calls.single;
      expect(call.uri.toString(), 'https://media.example/v1/audio/speech');
      expect(call.headers['authorization'], 'Bearer media-secret');
      final payload = jsonDecode(utf8.decode(call.body!)) as Map;
      expect(payload['model'], 'tts-model-1');
      expect(payload['voice'], 'voice-1');
      expect(payload['input'], '你好');
    });

    test('no tts binding returns null (legacy voice profile path)', () async {
      final resolved = await resolver()(_ai);
      expect(resolved.isOk, isTrue);
      expect(resolved.value, isNull);
    });

    test(
      'disabled tts provider is an error, never a silent fallback',
      () async {
        await bind(ProviderCapability.tts, 'tts-model-1');
        await registry.update(providerId, enabled: false);
        final resolved = await resolver()(_ai);
        expect(resolved.failureOrNull?.code, FailureCode.modelUnavailable);
      },
    );

    test(
      'local tts provider synthesizes through the registered loopback exception',
      () async {
        await makeLocal('http://127.0.0.1:8099/v1');
        await bind(ProviderCapability.tts, 'tts-model-1');
        final resolved = await resolver()(_ai);
        expect(resolved.isOk, isTrue, reason: resolved.failureOrNull?.message);
        final binding = resolved.value!;
        final speech = await binding.adapter.synthesize(
          provider: binding.providerId,
          model: binding.model,
          voiceId: 'voice-1',
          text: '你好',
          params: const {'response_format': 'mp3'},
        );
        expect(speech.isOk, isTrue, reason: speech.failureOrNull?.message);
        expect(server.calls.single.uri.path, '/v1/audio/speech');
      },
    );
  });

  group('asr binding resolver', () {
    AsrBindingResolver resolver() => asrBindingResolverFor(
      database: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      request: server.request,
    );

    test(
      'bound ASR transcribes through the provider registry with real WAV',
      () async {
        await bind(ProviderCapability.asr, 'whisper-1');
        final resolved = await resolver()(_ai);
        expect(resolved.isOk, isTrue, reason: resolved.failureOrNull?.message);
        final binding = resolved.value!;
        expect(binding.providerId, providerId);
        expect(binding.model, 'whisper-1');

        final transcript = await binding.adapter.transcribe(audio: _wav());
        expect(
          transcript.isOk,
          isTrue,
          reason: transcript.failureOrNull?.message,
        );
        expect(transcript.value.text, '你好，世界');
        final call = server.calls.single;
        expect(
          call.uri.toString(),
          'https://media.example/v1/audio/transcriptions',
        );
        expect(call.headers['authorization'], 'Bearer media-secret');
        final body = latin1.decode(call.body!);
        expect(body.contains('filename="audio.wav"'), isTrue);
        expect(body.contains('Content-Type: audio/wav'), isTrue);
      },
    );

    test('no asr binding returns null (legacy vendor path)', () async {
      final resolved = await resolver()(_ai);
      expect(resolved.isOk, isTrue);
      expect(resolved.value, isNull);
    });
  });

  group('embedding ranker', () {
    test(
      'explicitly authorized remote embedding ranks candidates through the provider',
      () async {
        await bind(ProviderCapability.embedding, 'embedding-model-1');
        final ranker = embeddingRankFor(
          database: db,
          cipher: cipher,
          urlGuard: guard,
          clock: clock,
          request: server.request,
          remoteAuthorized: (_, _) async => true,
        );
        final order = await ranker(_owner, _ai, '桂花', const ['猫', '桂花香']);
        expect(order.first, 1);
        final call = server.calls.single;
        expect(call.uri.toString(), 'https://media.example/v1/embeddings');
        expect(call.headers['authorization'], 'Bearer media-secret');
        final payload = jsonDecode(utf8.decode(call.body!)) as Map;
        expect(payload['model'], 'embedding-model-1');
        expect(payload['input'], ['桂花', '猫', '桂花香']);
      },
    );

    test('remote embedding without independent authorization sends nothing '
        'and uses the local ranker', () async {
      await bind(ProviderCapability.embedding, 'embedding-model-1');
      final fallbackCalls = <String>[];
      final ranker = embeddingRankFor(
        database: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        request: server.request,
        localFallback: (query, candidates) async {
          fallbackCalls.add(query);
          return [for (var i = candidates.length - 1; i >= 0; i--) i];
        },
      );
      final order = await ranker(_owner, _ai, '桂花', const ['猫', '桂花香']);
      expect(order, [1, 0]);
      expect(fallbackCalls, ['桂花']);
      expect(server.calls, isEmpty);
    });

    test('remote embedding without authorization and without local fallback '
        'never reaches the provider', () async {
      await bind(ProviderCapability.embedding, 'embedding-model-1');
      final ranker = embeddingRankFor(
        database: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        request: server.request,
      );
      await expectLater(
        () => ranker(_owner, _ai, '桂花', const ['猫', '桂花香']),
        throwsA(isA<StateError>()),
      );
      expect(server.calls, isEmpty);
    });

    test('local provider embedding needs no remote authorization', () async {
      await makeLocal('http://127.0.0.1:8099/v1');
      await bind(ProviderCapability.embedding, 'embedding-model-1');
      final ranker = embeddingRankFor(
        database: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        request: server.request,
      );
      final order = await ranker(_owner, _ai, '桂花', const ['猫', '桂花香']);
      expect(order.first, 1);
      expect(server.calls, hasLength(1));
      expect(server.calls.single.uri.host, '127.0.0.1');
    });

    test(
      'unbound embedding falls back to the local ranker with the same context',
      () async {
        final fallbackCalls = <String>[];
        final ranker = embeddingRankFor(
          database: db,
          cipher: cipher,
          urlGuard: guard,
          clock: clock,
          request: server.request,
          localFallback: (query, candidates) async {
            fallbackCalls.add(query);
            return [for (var i = candidates.length - 1; i >= 0; i--) i];
          },
        );
        final order = await ranker(_owner, _ai, '桂花', const ['猫', '桂花香']);
        expect(order, [1, 0]);
        expect(fallbackCalls, ['桂花']);
        expect(server.calls, isEmpty);
      },
    );

    test(
      'another owner cannot reuse the binding (no cross-owner key use)',
      () async {
        await bind(ProviderCapability.embedding, 'embedding-model-1');
        final ranker = embeddingRankFor(
          database: db,
          cipher: cipher,
          urlGuard: guard,
          clock: clock,
          request: server.request,
        );
        await expectLater(
          () => ranker('bob', _ai, '桂花', const ['猫']),
          throwsA(isA<StateError>()),
        );
        expect(server.calls, isEmpty);
      },
    );
  });
}
