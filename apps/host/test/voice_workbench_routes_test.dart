// 阶段七音色工作台（FR-31，契约 §3.4）HTTP 契约测试。
//
// 覆盖：真实 bearer 认证（缺失/无效→401）、owner/AI 隔离（非归属统一 404）、
// 严格 body/query 白名单与参数范围（越界 400）、创建→读取→stage→apply→history
// →rollback→apply 全链、重复创建 409、preview A/B 两次合成为 current/pending
// 且不改变生效 revision（返回字节/hash/revision 一致）、删除后同意记录仍可读、
// 样本元数据质检门槛、vendor 目录诚实 unavailable（不伪造）、预览不泄露厂商 key。
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/voice/sqlite_calls.dart';
import 'package:jingyu_host/src/voice/sqlite_voice_profiles.dart';
import 'package:jingyu_host/src/voice/voice_gateway.dart';
import 'package:jingyu_host/src/voice/voice_migrations.dart';
import 'package:jingyu_host/src/voice/voice_module.dart';
import 'package:jingyu_host/src/voice/voice_ownership.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

class _FakeOwnership implements VoiceOwnership {
  _FakeOwnership(this.ownerToAis);

  final Map<String, Set<String>> ownerToAis;

  @override
  Future<bool> ownsAi({required AccountId owner, required AiId ai}) async =>
      ownerToAis[owner.value]?.contains(ai.value) ?? false;

  @override
  Future<AiId?> aiForConversation({
    required AccountId owner,
    required String conversationId,
  }) async => null;
}

/// 返回固定可播放音频的假 TTS；记录每次请求的实际参数用于断言 A/B 差异。
class _FakeAudioTts implements TtsAdapter {
  _FakeAudioTts({
    Uint8List? bytes,
    this.mimeType = 'audio/mpeg',
  }) : bytes = bytes ?? _defaultBytes;

  static final Uint8List _defaultBytes = Uint8List.fromList(const [
    0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // ID3
    0xFF, 0xFB, 0x90, 0x64, 0x00, 0x01, 0x02, 0x03, // MPEG frame
  ]);

  final Uint8List bytes;
  final String mimeType;
  bool available = true;
  int calls = 0;
  final List<Map<String, Object?>> requests = <Map<String, Object?>>[];

  @override
  String get vendorKey => 'SECRET-VENDOR-KEY-123';

  @override
  Future<Result<SpeechArtifact>> synthesize({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
  }) async {
    calls++;
    requests.add(<String, Object?>{
      'provider': provider,
      'model': model,
      'voiceId': voiceId,
      'text': text,
      'params': params,
    });
    if (!available) {
      return err<SpeechArtifact>(FailureCode.modelUnavailable, '厂商 TTS 不可用');
    }
    return Ok<SpeechArtifact>(
      SpeechArtifact(
        ref: 'fake-audio-$calls',
        duration: const Duration(milliseconds: 1200),
        audio: bytes,
        mimeType: mimeType,
      ),
    );
  }
}

const _migrations = [...allMigrations, ...voiceMigrations];

const _ownerToken = 'owner-token';
const _otherToken = 'other-token';

void main() {
  late SqliteDatabase db;
  late FakeClock clock;
  late SqliteVoiceProfiles profiles;
  late SqliteCallService calls;
  late _FakeAudioTts tts;
  late FakeAsrAdapter asr;
  late _FakeOwnership ownership;
  late Pipeline pipeline;

  final ai1 = AiId.parse('ai1');

  Future<Principal?> authenticate(HostRequest request) async {
    final header = request.headers['authorization'] ?? '';
    if (!header.startsWith('Bearer ')) return null;
    final token = header.substring(7);
    if (token == _ownerToken) {
      return const Principal(accountId: 'owner', deviceId: 'd-owner');
    }
    if (token == _otherToken) {
      return const Principal(accountId: 'other', deviceId: 'd-other');
    }
    return null;
  }

  Future<Pipeline> buildPipeline({
    VoiceProfileDefaults? defaultVoice,
    TtsAdapter? ttsAdapter,
    VoiceVendorStatus vendorStatus = VoiceVendorStatus.unconfigured,
  }) async {
    final gateway = VoiceGateway(
      profiles: profiles,
      tts: ttsAdapter ?? tts,
      asr: asr,
      clock: clock,
      defaultBinding: defaultVoice,
    );
    final module = VoiceModule(
      profiles: profiles,
      gateway: gateway,
      calls: calls,
      clock: clock,
      sweepInterval: Duration.zero,
      authenticate: authenticate,
      ownership: ownership,
      vendorStatus: vendorStatus,
    );
    final services = HostServices();
    await module.configure(services);
    final router = Router();
    module.mount(router);
    return Pipeline(router: router, authenticate: authenticate);
  }

  Future<void> seedProfile(
    AiId ai, {
    Map<String, Object?> params = const <String, Object?>{'speed': 1.0},
  }) async {
    final created = await profiles.create(
      ai: ai,
      provider: 'minimax',
      model: 'speech-01',
      voiceId: 'v-100',
      consentRef: 'consent-1',
      grantedBy: 'owner',
      params: params,
    );
    expect(created.isOk, isTrue, reason: 'fixture profile must be created');
  }

  setUp(() async {
    db = await SqliteDatabase.open(':memory:', migrations: _migrations);
    clock = FakeClock(DateTime.utc(2026, 1, 1));
    profiles = SqliteVoiceProfiles(database: db, clock: clock);
    calls = SqliteCallService(database: db, clock: clock);
    tts = _FakeAudioTts();
    asr = FakeAsrAdapter();
    ownership = _FakeOwnership({
      'owner': {'ai1', 'ai2'},
      'other': {'ai-other'},
    });
    pipeline = await buildPipeline();
  });

  tearDown(() async => db.close());

  const prefix = '/api/v1';

  String profilePath(String aiId) => '/api/v1/ai-profiles/$aiId/voice-profile';
  String historyPath(String aiId) =>
      '$prefix/ai-profiles/$aiId/voice-profile/history';
  String paramsPath(String aiId) =>
      '$prefix/ai-profiles/$aiId/voice-profile/params';
  String applyPath(String aiId) =>
      '$prefix/ai-profiles/$aiId/voice-profile/apply';
  String rollbackPath(String aiId) =>
      '$prefix/ai-profiles/$aiId/voice-profile/rollback';
  String consentsPath(String aiId) =>
      '$prefix/ai-profiles/$aiId/voice-profile/consents';
  String samplesPath(String aiId) =>
      '$prefix/ai-profiles/$aiId/voice-profile/samples';
  String previewPath(String aiId) =>
      '$prefix/ai-profiles/$aiId/voice-profile/preview';
  const voicesPath = '$prefix/voice/account-voices';

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    String token = _ownerToken,
    Map<String, String> query = const {},
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      body: body,
      query: query,
      headers: {'authorization': 'Bearer $token'},
    ),
  );

  Map<String, Object?> succeed(HostResponse response) {
    expect(response.status, 200, reason: 'expected 200, got ${response.json}');
    final json = response.json;
    expect(json, isA<Map<String, Object?>>());
    return json! as Map<String, Object?>;
  }

  Map<String, Object?> createBody({
    String provider = 'minimax',
    String model = 'speech-01',
    String voiceId = 'v-100',
    String consentRef = 'consent-1',
    String grantedBy = 'owner',
    Map<String, Object?>? params,
  }) => {
    'provider': provider,
    'model': model,
    'voiceId': voiceId,
    'consentRef': consentRef,
    'grantedBy': grantedBy,
    'params': ?params,
  };

  Map<String, Object?> validSample({String consentRef = 'sample-consent'}) => {
    'durationSeconds': 20,
    'sampleRateHz': 24000,
    'channels': 1,
    'hasBgm': false,
    'hasReverb': false,
    'silenceRatio': 0.2,
    'clippingRatio': 0.001,
    'snrDb': 25,
    'multiVoice': false,
    'consentRef': consentRef,
  };

  group('auth and ownership', () {
    test('missing or invalid bearer returns 401 on every workbench route', () async {
      final routes = <(String, String)>[
        ('POST', profilePath('ai1')),
        ('GET', historyPath('ai1')),
        ('POST', paramsPath('ai1')),
        ('POST', applyPath('ai1')),
        ('POST', rollbackPath('ai1')),
        ('GET', consentsPath('ai1')),
        ('DELETE', profilePath('ai1')),
        ('POST', samplesPath('ai1')),
        ('POST', previewPath('ai1')),
        ('GET', voicesPath),
      ];
      for (final (method, path) in routes) {
        expect(
          (await call(method, path, token: '')).status,
          401,
          reason: '$method $path without token',
        );
        expect(
          (await call(method, path, token: 'nope')).status,
          401,
          reason: '$method $path with invalid token',
        );
      }
    });

    test('foreign owner is hidden as 404 on every workbench route', () async {
      await seedProfile(ai1);
      final routes = <(String, String)>[
        ('POST', profilePath('ai1')),
        ('GET', historyPath('ai1')),
        ('POST', paramsPath('ai1')),
        ('POST', applyPath('ai1')),
        ('POST', rollbackPath('ai1')),
        ('GET', consentsPath('ai1')),
        ('DELETE', profilePath('ai1')),
        ('POST', samplesPath('ai1')),
        ('POST', previewPath('ai1')),
      ];
      for (final (method, path) in routes) {
        expect(
          (await call(method, path, token: _otherToken)).status,
          404,
          reason: '$method $path as other owner',
        );
      }
      // 自己的 AI 对 owner 可见，但不存在/未拥有同样是 404，不泄露。
      expect((await call('GET', historyPath('missing'))).status, 404);
      expect((await call('GET', historyPath('bad%2Fid'))).status, 400);
    });

    test('query strings and non-empty bodies are rejected where not allowed', () async {
      await seedProfile(ai1);
      expect(
        (await call('GET', historyPath('ai1'), query: {'x': '1'})).status,
        400,
      );
      expect((await call('GET', consentsPath('ai1'), body: {'x': 1})).status, 400);
      expect(
        (await call('POST', applyPath('ai1'), body: {'x': 1})).status,
        400,
      );
      expect((await call('DELETE', profilePath('ai1'), body: {'x': 1})).status, 400);
      expect((await call('GET', voicesPath, query: {'x': '1'})).status, 400);
    });
  });

  group('profile creation and strict validation', () {
    test('creates, reads and reports duplicate as 409', () async {
      final created = succeed(
        await call('POST', profilePath('ai1'), body: createBody()),
      );
      expect(created['aiId'], 'ai1');
      expect(created['provider'], 'minimax');
      expect(created['model'], 'speech-01');
      expect(created['voiceId'], 'v-100');
      expect(created['revision'], 1);
      expect(created['consentRef'], 'consent-1');
      expect(created['params'], isEmpty);

      final read = succeed(await call('GET', profilePath('ai1')));
      expect(read['aiId'], 'ai1');
      expect(read['revision'], 1);
      // 既有 GET 响应字段集合保持不变（不追加工作台字段）。
      expect(read.keys.toSet(), {
        'aiId',
        'provider',
        'model',
        'voiceId',
        'params',
        'revision',
        'consentRef',
        'activatedAt',
      });

      final duplicate = await call('POST', profilePath('ai1'), body: createBody());
      expect(duplicate.status, 409);
      expect((duplicate.json! as Map<String, Object?>)['error'], 'conflict');
    });

    test('accepts an omitted or empty params object', () async {
      final created = succeed(
        await call(
          'POST',
          profilePath('ai2'),
          body: createBody(voiceId: 'v-200', params: const {}),
        ),
      );
      expect(created['revision'], 1);
      expect(created['params'], isEmpty);
    });

    test('rejects unknown body fields and invalid labels', () async {
      expect(
        (await call(
          'POST',
          profilePath('ai2'),
          body: {...createBody(), 'apiKey': 'leak'},
        )).status,
        400,
      );
      expect(
        (await call(
          'POST',
          profilePath('ai2'),
          body: createBody(provider: ' padded '),
        )).status,
        400,
      );
      expect(
        (await call('POST', profilePath('ai2'), body: createBody(consentRef: ''))).status,
        400,
      );
      expect(
        (await call(
          'POST',
          profilePath('ai2'),
          body: {...createBody(), 'grantedBy': 'x\u0001y'},
        )).status,
        400,
      );
      // 非对象 body 与非法 ai 标识。
      expect((await call('POST', profilePath('ai2'), body: [1, 2])).status, 400);
      expect((await call('POST', profilePath('bad%2Fid'), body: createBody())).status, 400);
    });

    test('rejects params outside the whitelist and range', () async {
      final invalid = <Map<String, Object?>>[
        {'speed': 0.4},
        {'speed': 2.01},
        {'pitch': -12.5},
        {'pitch': 13},
        {'volume': -0.1},
        {'volume': 2.1},
        {'instruction': 'a' * 201},
        {'instruction': 'bad\u0000'},
        {'emotion': ''},
        {'unknown': 1},
      ];
      for (final params in invalid) {
        final response = await call(
          'POST',
          profilePath('ai2'),
          body: createBody(params: params),
        );
        expect(
          response.status,
          400,
          reason: 'params $params must be rejected',
        );
      }
      // params 不是对象。
      expect(
        (await call(
          'POST',
          profilePath('ai2'),
          body: {...createBody(), 'params': [1]},
        )).status,
        400,
      );
      // 合法边界值可通过。
      final created = succeed(
        await call(
          'POST',
          profilePath('ai2'),
          body: createBody(
            voiceId: 'v-200',
            params: {
              'speed': 0.5,
              'pitch': -12,
              'volume': 2,
              'instruction': '温柔一点',
              'emotion': '平静',
            },
          ),
        ),
      );
      expect((created['params']! as Map<String, Object?>)['speed'], 0.5);
    });
  });

  group('revision lifecycle', () {
    test('create -> stage -> apply -> history -> rollback -> apply', () async {
      final created = succeed(
        await call(
          'POST',
          profilePath('ai1'),
          body: createBody(params: const {'speed': 1.0}),
        ),
      );
      expect(created['revision'], 1);

      final staged = succeed(
        await call(
          'POST',
          paramsPath('ai1'),
          body: {
            'params': {'speed': 1.3, 'pitch': 2},
          },
        ),
      );
      expect(staged['revision'], 1);
      expect(staged['pendingRevision'], 2);
      expect((staged['pendingParams']! as Map<String, Object?>)['speed'], 1.3);
      // stage 不改变生效参数。
      expect(
        ((succeed(await call('GET', profilePath('ai1')))['params']!)
                as Map<String, Object?>)
            ['speed'],
        1.0,
      );

      final applied = succeed(await call('POST', applyPath('ai1')));
      expect(applied['revision'], 2);
      expect(applied.containsKey('pendingRevision'), isFalse);
      expect((applied['params']! as Map<String, Object?>)['speed'], 1.3);

      final history = succeed(await call('GET', historyPath('ai1')));
      final revisions = history['revisions']! as List<Object?>;
      expect(revisions.length, 2);
      final first = revisions[0]! as Map<String, Object?>;
      final second = revisions[1]! as Map<String, Object?>;
      expect(first['revision'], 1);
      expect(second['revision'], 2);
      expect((second['params']! as Map<String, Object?>)['speed'], 1.3);
      expect(DateTime.tryParse(second['createdAt']! as String), isNotNull);

      final rolled = succeed(
        await call('POST', rollbackPath('ai1'), body: {'revision': 1}),
      );
      expect(rolled['revision'], 2);
      expect(rolled['pendingRevision'], 3);
      expect((rolled['pendingParams']! as Map<String, Object?>)['speed'], 1.0);
      // 回滚仍待 apply：生效 revision 不变。
      expect(succeed(await call('GET', profilePath('ai1')))['revision'], 2);

      final reapplied = succeed(await call('POST', applyPath('ai1')));
      expect(reapplied['revision'], 3);
      expect((reapplied['params']! as Map<String, Object?>)['speed'], 1.0);
    });

    test('invalid stage/rollback bodies and unknown revision are rejected', () async {
      await seedProfile(ai1);
      expect((await call('POST', paramsPath('ai1'), body: {})).status, 400);
      expect(
        (await call('POST', paramsPath('ai1'), body: {'params': {}})).status,
        400,
      );
      expect(
        (await call(
          'POST',
          paramsPath('ai1'),
          body: {
            'params': {'speed': 1.1},
            'extra': true,
          },
        )).status,
        400,
      );
      expect(
        (await call('POST', rollbackPath('ai1'), body: {'revision': 0})).status,
        400,
      );
      expect(
        (await call('POST', rollbackPath('ai1'), body: {'revision': '1'})).status,
        400,
      );
      expect(
        (await call('POST', rollbackPath('ai1'), body: {'revision': 9})).status,
        404,
      );
      // 未创建档案的 AI：stage/apply/history 都是 404。
      expect(
        (await call('POST', paramsPath('ai2'), body: {'params': {'speed': 1.1}})).status,
        404,
      );
      expect((await call('POST', applyPath('ai2'))).status, 404);
      expect((await call('GET', historyPath('ai2'))).status, 404);
    });
  });

  group('preview A/B', () {
    test('current and pending use different params and never change the profile', () async {
      await seedProfile(ai1);
      succeed(
        await call(
          'POST',
          paramsPath('ai1'),
          body: {
            'params': {'speed': 1.6},
          },
        ),
      );
      tts.requests.clear();

      final current = succeed(
        await call(
          'POST',
          previewPath('ai1'),
          body: {'text': '你好，鲸鱼', 'revision': 'current'},
        ),
      );
      expect(current.keys.toSet(), {
        'mime',
        'size',
        'sha256',
        'dataBase64',
        'durationMs',
        'revision',
      });
      expect(current['revision'], 1);
      expect(current['mime'], 'audio/mpeg');
      expect(current['durationMs'], 1200);
      expect(tts.requests.length, 1);
      expect(tts.requests[0]['params'], {'speed': 1.0});
      expect(tts.requests[0]['voiceId'], 'v-100');
      expect(tts.requests[0]['text'], '你好，鲸鱼');
      final currentBytes = base64Decode(current['dataBase64']! as String);
      expect(currentBytes, tts.bytes);
      expect(current['size'], tts.bytes.length);
      expect(current['sha256'], sha256.convert(tts.bytes).toString());
      // 响应绝不带厂商 key。
      expect(jsonEncode(current), isNot(contains('SECRET-VENDOR-KEY-123')));

      final pending = succeed(
        await call(
          'POST',
          previewPath('ai1'),
          body: {'text': '你好，鲸鱼', 'revision': 'pending'},
        ),
      );
      expect(pending['revision'], 2);
      expect(tts.requests.length, 2);
      expect(tts.requests[1]['params'], {'speed': 1.6});
      expect(tts.requests[1]['voiceId'], 'v-100');

      // 预览不改变持久化档案：仍是 revision 1 + pending 2。
      final profile = succeed(await call('GET', profilePath('ai1')));
      expect(profile['revision'], 1);
      expect(profile['pendingRevision'], 2);
    });

    test('defaults to the current revision when revision is omitted', () async {
      await seedProfile(ai1);
      final response = succeed(
        await call('POST', previewPath('ai1'), body: {'text': '只预览当前'}),
      );
      expect(response['revision'], 1);
      expect(tts.requests.length, 1);
      expect(tts.requests[0]['params'], {'speed': 1.0});
    });

    test('rejects malformed preview requests', () async {
      await seedProfile(ai1);
      expect((await call('POST', previewPath('ai1'), body: {})).status, 400);
      expect(
        (await call('POST', previewPath('ai1'), body: {'text': ''})).status,
        400,
      );
      expect(
        (await call('POST', previewPath('ai1'), body: {'text': 'x' * 501})).status,
        400,
      );
      expect(
        (await call('POST', previewPath('ai1'), body: {'text': 'bad\u0000text'})).status,
        400,
      );
      expect(
        (await call(
          'POST',
          previewPath('ai1'),
          body: {'text': 'ok', 'revision': 'bogus'},
        )).status,
        400,
      );
      expect(
        (await call(
          'POST',
          previewPath('ai1'),
          body: {'text': 'ok', 'revision': 'pending'},
        )).status,
        400,
        reason: 'no pending revision was staged',
      );
      expect(
        (await call(
          'POST',
          previewPath('ai1'),
          body: {'text': 'ok', 'extra': 1},
        )).status,
        400,
      );
      // 未创建档案（但归属本人）：诚实按语音未配置 503 model_unavailable。
      final missing = await call(
        'POST',
        previewPath('ai2'),
        body: {'text': 'ok'},
      );
      expect(missing.status, 503);
      expect((missing.json! as Map<String, Object?>)['error'], 'model_unavailable');
    });

    test('vendor failure, oversized audio and bad mime are model_unavailable', () async {
      await seedProfile(ai1);
      final unavailable = _FakeAudioTts()..available = false;
      pipeline = await buildPipeline(ttsAdapter: unavailable);
      var response = await call('POST', previewPath('ai1'), body: {'text': 'hi'});
      expect(response.status, 503);
      expect((response.json! as Map<String, Object?>)['error'], 'model_unavailable');

      pipeline = await buildPipeline(
        ttsAdapter: _FakeAudioTts(bytes: Uint8List(2 * 1024 * 1024 + 1)),
      );
      response = await call('POST', previewPath('ai1'), body: {'text': 'hi'});
      expect(response.status, 503);

      pipeline = await buildPipeline(
        ttsAdapter: _FakeAudioTts(mimeType: 'audio/ogg'),
      );
      response = await call('POST', previewPath('ai1'), body: {'text': 'hi'});
      expect(response.status, 503);
    });
  });

  group('consents, deletion and samples', () {
    test('delete keeps consents readable and removes the profile', () async {
      await seedProfile(ai1);
      final deleted = succeed(await call('DELETE', profilePath('ai1')));
      expect(deleted['deleted'], true);
      final consentsAfterDelete = deleted['consents']! as List<Object?>;
      expect(consentsAfterDelete, isNotEmpty);
      expect(
        (consentsAfterDelete.first! as Map<String, Object?>)['consentRef'],
        'consent-1',
      );

      expect((await call('GET', profilePath('ai1'))).status, 404);
      expect((await call('GET', historyPath('ai1'))).status, 404);
      expect((await call('DELETE', profilePath('ai1'))).status, 404);

      final consents = succeed(await call('GET', consentsPath('ai1')));
      final remaining = consents['consents']! as List<Object?>;
      expect(remaining, isNotEmpty);
      expect(
        (remaining.first! as Map<String, Object?>)['consentRef'],
        'consent-1',
      );
    });

    test('sample metadata is validated and only a reference is returned', () async {
      await seedProfile(ai1);
      final imported = succeed(
        await call('POST', samplesPath('ai1'), body: validSample()),
      );
      expect(imported.keys.toSet(), {'sampleId'});
      expect(imported['sampleId'], isA<String>());
      expect((imported['sampleId']! as String).isNotEmpty, isTrue);
      // 不保存音频正文：响应里没有 dataBase64/bytes 字段。
      expect(jsonEncode(imported), isNot(contains('dataBase64')));

      final invalid = <Map<String, Object?>>[
        {...validSample(), 'durationSeconds': 5},
        {...validSample(), 'durationSeconds': 31},
        {...validSample(), 'durationSeconds': 0},
        {...validSample(), 'channels': 2},
        {...validSample(), 'sampleRateHz': 8000},
        {...validSample(), 'hasBgm': true},
        {...validSample(), 'hasReverb': true},
        {...validSample(), 'multiVoice': true},
        {...validSample(), 'silenceRatio': 0.7},
        {...validSample(), 'clippingRatio': 0.02},
        {...validSample(), 'snrDb': 10},
        {...validSample(), 'consentRef': ''},
        {...validSample(), 'silenceRatio': 'loud'},
        {...validSample(), 'extra': 1},
        {
          for (final key in validSample().keys)
            if (key != 'consentRef') key: validSample()[key],
        },
      ];
      for (final body in invalid) {
        final response = await call('POST', samplesPath('ai1'), body: body);
        expect(response.status, 400, reason: 'sample $body must be rejected');
      }
      // 可选字段缺省时按安全默认值处理。
      final minimal = succeed(
        await call('POST', samplesPath('ai1'), body: {
          'durationSeconds': 12.5,
          'sampleRateHz': 16000,
          'channels': 1,
          'consentRef': 'sample-consent-2',
        }),
      );
      expect(minimal['sampleId'], isA<String>());
    });
  });

  group('account voices directory', () {
    test('reports vendor_list_unavailable honestly without a directory', () async {
      final json = succeed(await call('GET', voicesPath));
      expect(json.keys.toSet(), {'provider', 'available', 'reason', 'voices'});
      expect(json['provider'], 'doubao');
      expect(json['available'], false);
      expect(json['reason'], 'vendor_list_unavailable');
      expect(json['voices'], isEmpty);
    });

    test('lists only the locally configured default voice', () async {
      pipeline = await buildPipeline(
        defaultVoice: const VoiceProfileDefaults(
          provider: 'doubao',
          model: 'seed-tts-2.0',
          voiceId: 'speaker-local-1',
          consentRef: 'local-consent',
        ),
      );
      final json = succeed(await call('GET', voicesPath));
      expect(json['provider'], 'doubao');
      expect(json['available'], false);
      expect(json['reason'], 'vendor_list_unavailable');
      final voices = json['voices']! as List<Object?>;
      expect(voices.length, 1);
      final voice = voices.first! as Map<String, Object?>;
      expect(voice['provider'], 'doubao');
      expect(voice['model'], 'seed-tts-2.0');
      expect(voice['voiceId'], 'speaker-local-1');
      expect(voice['source'], 'local-default');
      expect(voice.containsKey('consentRef'), isFalse);
    });
  });
}
