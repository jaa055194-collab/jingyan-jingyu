/// T4 PR1: media gateway/composition integration against the real ledger.
///
/// Covers `VoiceGateway` (binding + default-vendor TTS/ASR, preview profile),
/// `visionUnderstandingFor`, `imageDescribeFor` and `embeddingRankFor` with the
/// real `usageRecorderFor` factory and a fake HTTP transport. No real network.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/image/image_vision_service.dart'
    show ImageVisionUsage;
import 'package:jingyu_host/src/composition/media_ports.dart';
import 'package:jingyu_host/src/composition/usage_recording.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_accounting_migrations.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/usage_recorder.dart';
import 'package:jingyu_host/src/voice/openai_voice_adapter.dart';
import 'package:jingyu_host/src/voice/vision_understanding.dart';
import 'package:jingyu_host/src/voice/voice_gateway.dart';
import 'package:jingyu_host/src/voice/voice_profiles.dart';
import 'package:test/test.dart';

const _owner = 'owner';
const _aiAccount = 'ai-account';
const _jpeg = <int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46];

final _migrations = <Migration>[
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  ...modelsMigrations,
  ...usageMigrations,
  budgetTimezoneMigration,
  usageAccountingMigration,
  aiIdentityMigration,
  bindingMigration,
];

Uint8List _le16(int value) => Uint8List.fromList(<int>[
  value & 0xFF,
  (value >> 8) & 0xFF,
]);

Uint8List _le32(int value) => Uint8List.fromList(<int>[
  value & 0xFF,
  (value >> 8) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 24) & 0xFF,
]);

Uint8List _wav({int ms = 100, int sampleRate = 16000}) {
  final frames = sampleRate * ms ~/ 1000;
  final dataSize = frames * 2;
  final builder = BytesBuilder()
    ..add(utf8.encode('RIFF'))
    ..add(_le32(36 + dataSize))
    ..add(utf8.encode('WAVE'))
    ..add(utf8.encode('fmt '))
    ..add(_le32(16))
    ..add(_le16(1))
    ..add(_le16(1))
    ..add(_le32(sampleRate))
    ..add(_le32(sampleRate * 2))
    ..add(_le16(2))
    ..add(_le16(16))
    ..add(utf8.encode('data'))
    ..add(_le32(dataSize))
    ..add(Uint8List(dataSize));
  return builder.takeBytes();
}

final class _MediaHttp {
  final List<String> paths = <String>[];
  final List<String> bodies = <String>[];

  Future<Result<GuardedResponse>> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    List<int>? body,
  }) async {
    paths.add(uri.path);
    bodies.add(
      body == null || uri.path.endsWith('/audio/transcriptions')
          ? ''
          : utf8.decode(body, allowMalformed: true),
    );
    GuardedResponse json(Object value, String requestId) => GuardedResponse(
      statusCode: 200,
      headers: <String, List<String>>{
        'content-type': <String>['application/json'],
        'x-request-id': <String>[requestId],
      },
      body: utf8.encode(jsonEncode(value)),
    );
    if (uri.path.endsWith('/audio/speech')) {
      return Ok<GuardedResponse>(
        GuardedResponse(
          statusCode: 200,
          headers: const <String, List<String>>{
            'content-type': <String>['audio/wav'],
            'x-request-id': <String>['req-tts-1'],
          },
          body: _wav(ms: 100),
        ),
      );
    }
    if (uri.path.endsWith('/audio/transcriptions')) {
      return Ok<GuardedResponse>(
        json(<String, Object?>{'text': '你好'}, 'req-asr-1'),
      );
    }
    if (uri.path.endsWith('/chat/completions')) {
      return Ok<GuardedResponse>(
        json(<String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'message': <String, Object?>{'content': '一张木桌。'},
            },
          ],
          'usage': <String, Object?>{
            'prompt_tokens': 10,
            'completion_tokens': 5,
            'total_tokens': 15,
          },
        }, 'req-vision-1'),
      );
    }
    if (uri.path.endsWith('/embeddings')) {
      final payload = jsonDecode(utf8.decode(body!)) as Map;
      final inputs = payload['input'] as List;
      return Ok<GuardedResponse>(
        json(<String, Object?>{
          'data': <Object?>[
            for (var index = 0; index < inputs.length; index++)
              <String, Object?>{
                'index': index,
                'embedding': (inputs[index] as String).contains('桂花')
                    ? <double>[1.0, 0.0]
                    : <double>[0.0, 1.0],
              },
          ],
          'usage': <String, Object?>{'prompt_tokens': 7, 'total_tokens': 7},
        }, 'req-emb-1'),
      );
    }
    return Ok<GuardedResponse>(
      GuardedResponse(
        statusCode: 404,
        headers: const <String, List<String>>{},
        body: utf8.encode('{}'),
      ),
    );
  }
}

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late UrlGuard guard;
  late ProviderRegistry providers;
  late BindingMatrix bindings;
  late AiId ai;
  late String providerId;
  late InMemoryVoiceProfiles profiles;
  late _MediaHttp http;

  Future<void> configureBudget({
    int tts = 10,
    int asr = 10,
    int vision = 10,
    int embedding = 5000,
  }) async {
    final result = await BudgetConfiguration.forOwner(
      ownerId: _owner,
      db: db,
      clock: clock,
    ).configure(
      ai,
      UsageBudget(
        dailyTokens: 100000,
        layerLimits: <BudgetLayer, int>{
          for (final layer in BudgetLayer.values)
            layer: layer == BudgetLayer.b2DeepChat ? 50000 : 0,
        },
        capabilityLimits: <ProviderCapability, int>{
          for (final capability in ProviderCapability.values)
            capability: switch (capability) {
              ProviderCapability.tts => tts,
              ProviderCapability.asr => asr,
              ProviderCapability.vision => vision,
              ProviderCapability.embedding => embedding,
              _ => 0,
            },
        },
      ),
      offsetMinutes: 0,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }

  UsageRecorder recorderFor({required String ownerId, required AiId ai}) =>
      usageRecorderFor(db: db, clock: clock, ownerId: ownerId, ai: ai);

  Future<Map<String, Object?>> attempt(String requestId) async {
    final rows = await db.query(
      'SELECT * FROM usage_attempts WHERE request_id=?',
      [requestId],
    );
    expect(rows, hasLength(1), reason: 'attempt $requestId');
    return rows.single;
  }

  Future<Map<String, Map<String, Object?>>> items(String requestId) async {
    final rows = await db.query(
      '''
SELECT i.* FROM usage_items i
JOIN usage_attempts a ON a.attempt_pk=i.attempt_pk
WHERE a.request_id=? ORDER BY i.item_key''',
      [requestId],
    );
    return <String, Map<String, Object?>>{
      for (final row in rows) row['item_key']! as String: row,
    };
  }

  Future<List<Map<String, Object?>>> allocations(String requestId) =>
      db.query(
        '''
SELECT al.* FROM usage_allocations al
JOIN usage_attempts a ON a.attempt_pk=al.attempt_pk
WHERE a.request_id=? ORDER BY al.bucket_id''',
        [requestId],
      );

  Future<int> attemptCount() async =>
      (await db.query('SELECT COUNT(*) AS c FROM usage_attempts')).single['c']!
          as int;

  VoiceUsageRequest usageFor(
    String requestId,
    String taskId, {
    String origin = 'call',
    BudgetLayer layer = BudgetLayer.b2DeepChat,
    bool allowDegraded = true,
  }) => VoiceUsageRequest(
    ownerId: _owner,
    ai: ai,
    requestId: requestId,
    taskId: taskId,
    origin: origin,
    budgetLayer: layer,
    allowDegradedLayer: allowDegraded,
  );

  VoiceGateway bindingGateway() => VoiceGateway(
    profiles: profiles,
    tts: const UnavailableTtsAdapter(),
    asr: const UnavailableAsrAdapter(),
    clock: clock,
    usageRecorderFor: recorderFor,
    defaultVendorProvider: 'doubao',
    ttsBindingResolver: ttsBindingResolverFor(
      database: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      request: http.request,
    ),
    asrBindingResolver: asrBindingResolverFor(
      database: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      request: http.request,
    ),
  );

  VoiceGateway defaultVendorGateway({bool ttsBinding = false}) => VoiceGateway(
    profiles: profiles,
    tts: OpenAiCompatibleTtsAdapter(
      request: http.request,
      resolveConfig: (_) async => Ok<VoiceVendorConfig>(
        VoiceVendorConfig(
          baseUrl: 'https://media.example/v1',
          apiKey: 'media-secret',
        ),
      ),
    ),
    asr: OpenAiCompatibleAsrAdapter(
      request: http.request,
      resolveConfig: (_) async => Ok<VoiceVendorConfig>(
        VoiceVendorConfig(
          baseUrl: 'https://media.example/v1',
          apiKey: 'media-secret',
        ),
      ),
      provider: 'doubao',
      model: 'default-asr',
    ),
    clock: clock,
    usageRecorderFor: recorderFor,
    defaultVendorProvider: 'doubao',
    ttsBindingResolver: ttsBinding
        ? ttsBindingResolverFor(
            database: db,
            cipher: cipher,
            urlGuard: guard,
            clock: clock,
            request: http.request,
          )
        : (ai) async => const Ok<TtsAdapterBinding?>(null),
  );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('usage-media-int-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: _migrations,
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 1));
    clock = FakeClock(DateTime.utc(2026, 12, 6, 12));
    guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);
    await db.execute(
      "INSERT INTO account VALUES (?, 'Owner', 'human', 0, 0, 'hash', 0, 0)",
      [_owner],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, 'AI', 'ai', 0, 0, NULL, 0, 0)",
      [_aiAccount],
    );
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      _aiAccount,
      _owner,
    ]);
    ai = (await AiIdentityResolver.forOwner(
      ownerId: _owner,
      db: db,
    ).register(AccountId.parse(_aiAccount))).value.profileId;
    providers = ProviderRegistry.forOwner(
      ownerId: _owner,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
    );
    bindings = BindingMatrix.forOwner(_owner, db);
    providerId = (await providers.create(
      name: 'media',
      baseUrl: 'https://media.example/v1',
      apiKey: 'media-secret',
      capabilities: <ProviderCapability>{
        ProviderCapability.tts,
        ProviderCapability.asr,
        ProviderCapability.vision,
        ProviderCapability.embedding,
      },
    )).value.id;
    for (final (capability, model) in <(ProviderCapability, String)>[
      (ProviderCapability.tts, 'tts-model'),
      (ProviderCapability.asr, 'asr-model'),
      (ProviderCapability.vision, 'vision-model'),
      (ProviderCapability.embedding, 'embed-model'),
    ]) {
      final bound = await bindings.set(
        ai,
        capability,
        providerId: providerId,
        model: model,
      );
      expect(bound.isOk, isTrue, reason: '${bound.failureOrNull}');
    }
    profiles = InMemoryVoiceProfiles(clock: clock);
    final created = await profiles.create(
      ai: ai,
      provider: 'minimax',
      model: 'speech-01',
      voiceId: 'voice-1',
      consentRef: 'consent-1',
      grantedBy: _owner,
      params: const <String, Object?>{'response_format': 'wav'},
    );
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    http = _MediaHttp();
    await configureBudget();
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await dir.delete(recursive: true);
  });

  group('VoiceGateway · TTS/ASR with the real recorder', () {
    test('binding TTS reserves, settles native characters and duration', () async {
      final gateway = bindingGateway();
      final spoken = await gateway.speak(
        ai: ai,
        text: '你好世界',
        usage: usageFor('call_task_1_tts', 'call_task_1'),
      );

      expect(spoken.isOk, isTrue, reason: '${spoken.failureOrNull}');
      expect(spoken.value.spoken, isTrue);
      expect(spoken.value.audio, isNotNull);
      expect(http.paths, <String>['/v1/audio/speech']);
      final body = jsonDecode(http.bodies.single) as Map;
      expect(body['model'], 'tts-model');
      expect(body['voice'], 'voice-1');
      expect(body['input'], '你好世界');

      final row = await attempt('call_task_1_tts');
      expect(row['capability'], 'tts');
      expect(row['budget_layer'], 'b2DeepChat');
      expect(row['origin'], 'call');
      expect(row['executor'], 'host');
      expect(row['backend'], 'cloud');
      expect(row['provider_ref'], providerId);
      expect(row['model_ref'], 'tts-model');
      expect(row['provider_request_ref'], 'req-tts-1');
      expect(row['task_id'], 'call_task_1');
      expect(row['state'], 'settled');
      expect(row['dispatch_state'], 'finished');
      expect(row['reason'], isNull);

      final byKey = await items('call_task_1_tts');
      expect(byKey['tts_characters']!['actual'], '4');
      expect(byKey['tts_characters']!['unit'], 'character');
      expect(byKey['tts_characters']!['source'], 'request_fact');
      expect(byKey['tts_audio_ms']!['actual'], '100');
      expect(byKey['tts_audio_ms']!['unit'], 'audio_ms');

      final held = await allocations('call_task_1_tts');
      expect(held, hasLength(1));
      expect(held.single['bucket_kind'], 'capabilityUnit');
      expect(held.single['initial_bound'], '4');
      expect(held.single['charged'], '4');
      expect(held.single['remaining_hold'], '0');
      expect(held.single['state'], 'settled');
      // Native-unit media never joins the shared token pool this round.
      expect(
        held.where(
          (a) => (a['bucket_kind'] as String).endsWith('Tokens'),
        ),
        isEmpty,
      );
      // Media is not projected into the legacy token ledger.
      expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
    });

    test('replay and same-id-different-content never call the vendor again', () async {
      final gateway = bindingGateway();
      final first = await gateway.speak(
        ai: ai,
        text: '你好',
        usage: usageFor('call_task_2_tts', 'call_task_2'),
      );
      expect(first.value.spoken, isTrue);
      expect(http.paths, hasLength(1));
      final attemptsBefore = await attemptCount();

      // Same id + same content: reserve reports replay (not acquired).
      final replay = await gateway.speak(
        ai: ai,
        text: '你好',
        usage: usageFor('call_task_2_tts', 'call_task_2'),
      );
      expect(replay.isOk, isTrue);
      expect(replay.value.spoken, isFalse);
      expect(replay.value.downgradeReason, 'conflict');

      // Same id + different content: reserve reports a digest conflict.
      final conflict = await gateway.speak(
        ai: ai,
        text: '不一样的内容',
        usage: usageFor('call_task_2_tts', 'call_task_2'),
      );
      expect(conflict.isOk, isTrue);
      expect(conflict.value.spoken, isFalse);
      expect(conflict.value.downgradeReason, 'conflict');

      expect(http.paths, hasLength(1));
      expect(await attemptCount(), attemptsBefore);
      final row = await attempt('call_task_2_tts');
      expect(row['state'], 'settled');
      expect((await items('call_task_2_tts'))['tts_characters']!['actual'], '2');
    });

    test('TTS capability limit zero degrades to text with the ledger reason', () async {
      await configureBudget(tts: 0);
      final gateway = bindingGateway();
      final result = await gateway.speak(
        ai: ai,
        text: '你好',
        usage: usageFor('call_task_deny_tts', 'call_task_deny'),
      );

      expect(result.isOk, isTrue);
      expect(result.value.spoken, isFalse);
      expect(result.value.hasPlayableAudio, isFalse);
      expect(result.value.text, '你好');
      expect(result.value.downgradeReason, 'budgetExhausted');
      // Provider config is preserved, not swapped.
      expect(result.value.provider, providerId);
      expect(result.value.voiceId, 'voice-1');
      expect(http.paths, isEmpty);

      final row = await attempt('call_task_deny_tts');
      expect(row['state'], 'noCharge');
      expect(row['reason'], 'limitExceeded');
      expect(row['dispatch_state'], 'none');
      expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
    });

    test('binding ASR settles decoded audio_ms; zero limit degrades', () async {
      final gateway = bindingGateway();
      final result = await gateway.transcribe(
        ai: ai,
        audio: _wav(ms: 100),
        usage: usageFor('call_task_3_asr', 'call_task_3'),
      );

      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      expect(
        result.value.degraded,
        isFalse,
        reason:
            'reason=${result.value.reason} paths=${http.paths} attempts=${await db.query('SELECT request_id, capability, state, reason FROM usage_attempts')}',
      );
      expect(result.value.transcript?.text, '你好');
      expect(http.paths, <String>['/v1/audio/transcriptions']);
      final row = await attempt('call_task_3_asr');
      expect(row['capability'], 'asr');
      expect(row['budget_layer'], 'b2DeepChat');
      expect(row['origin'], 'call');
      expect(row['executor'], 'host');
      expect(row['backend'], 'cloud');
      expect(row['provider_ref'], providerId);
      expect(row['model_ref'], 'asr-model');
      expect(row['task_id'], 'call_task_3');
      expect(row['provider_request_ref'], 'req-asr-1');
      expect(row['state'], 'settled');
      final byKey = await items('call_task_3_asr');
      expect(byKey['audio_ms']!['actual'], '100');
      expect(byKey['audio_ms']!['unit'], 'audio_ms');
      final held = await allocations('call_task_3_asr');
      expect(held, hasLength(1));
      expect(held.single['bucket_kind'], 'capabilityUnit');
      expect(held.single['initial_bound'], '100');
      expect(held.single['charged'], '100');

      await configureBudget(asr: 0);
      final denied = await gateway.transcribe(
        ai: ai,
        audio: _wav(ms: 100),
        usage: usageFor('call_task_deny_asr', 'call_task_deny'),
      );
      expect(denied.isOk, isTrue);
      expect(denied.value.degraded, isTrue);
      expect(denied.value.reason, 'budgetExhausted');
      expect(http.paths, hasLength(1));
      final deniedRow = await attempt('call_task_deny_asr');
      expect(deniedRow['state'], 'noCharge');
      expect(deniedRow['reason'], 'limitExceeded');
    });

    test('default vendor keeps the original AI attribution; transcribeAudio stays unmetered', () async {
      final before = await attemptCount();
      final gateway = defaultVendorGateway();

      // ASR falls back to the default vendor adapter: still the AI's attempt.
      final transcribed = await gateway.transcribe(
        ai: ai,
        audio: _wav(ms: 100),
        usage: usageFor('call_task_4_asr', 'call_task_4'),
      );
      expect(transcribed.isOk, isTrue, reason: '${transcribed.failureOrNull}');
      expect(transcribed.value.degraded, isFalse);
      final asrRow = await attempt('call_task_4_asr');
      expect(asrRow['capability'], 'asr');
      expect(asrRow['provider_ref'], 'doubao');
      expect(asrRow['model_ref'], isNull);
      expect(asrRow['origin'], 'call');
      expect(asrRow['task_id'], 'call_task_4');
      expect(asrRow['state'], 'settled');
      expect(await attemptCount(), before + 1);

      // TTS falls back to the default vendor adapter with the profile's
      // provider/model; attribution stays with the authorized AI.
      final spoken = await gateway.speak(
        ai: ai,
        text: '你好',
        usage: usageFor('call_task_5_tts', 'call_task_5'),
      );
      expect(spoken.isOk, isTrue, reason: '${spoken.failureOrNull}');
      expect(spoken.value.spoken, isTrue);
      final ttsRow = await attempt('call_task_5_tts');
      expect(ttsRow['capability'], 'tts');
      expect(ttsRow['provider_ref'], 'minimax');
      expect(ttsRow['model_ref'], 'speech-01');
      expect(ttsRow['task_id'], 'call_task_5');
      expect(ttsRow['state'], 'settled');

      // The standalone/unattributed transcribeAudio path is never metered.
      final countBefore = await attemptCount();
      final httpBefore = http.paths.length;
      final untracked = await gateway.transcribeAudio(audio: _wav(ms: 50));
      expect(untracked.isOk, isTrue);
      expect(untracked.value.degraded, isFalse);
      expect(http.paths.length, httpBefore + 1);
      expect(await attemptCount(), countBefore);
    });

    test('speakWithProfile preview is attributed to the authorized AI and profile target', () async {
      final gateway = defaultVendorGateway();
      final profile = (await profiles.get(ai: ai)).value;
      final spoken = await gateway.speakWithProfile(
        profile: profile,
        text: '预览',
        usage: usageFor(
          'tts_preview_1',
          'tts_preview_1',
          origin: 'preview',
          layer: BudgetLayer.b4Maintenance,
          allowDegraded: false,
        ),
      );

      expect(spoken.isOk, isTrue, reason: '${spoken.failureOrNull}');
      expect(spoken.value.spoken, isTrue);
      final row = await attempt('tts_preview_1');
      expect(row['capability'], 'tts');
      expect(row['origin'], 'preview');
      expect(row['budget_layer'], 'b4Maintenance');
      expect(row['provider_ref'], 'minimax');
      expect(row['model_ref'], 'speech-01');
      expect(row['task_id'], 'tts_preview_1');
      expect(row['state'], 'settled');
      final body = jsonDecode(http.bodies.last) as Map;
      expect(body['model'], 'speech-01');
      expect(body['input'], '预览');
      expect((await items('tts_preview_1'))['tts_characters']!['actual'], '2');
    });
  });

  group('vision · call and reply paths with the real recorder', () {
    test('call vision reserves one image and records provider tokens', () async {
      final understanding = visionUnderstandingFor(
        database: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        request: http.request,
        usageRecorderFor: recorderFor,
      );
      final result =
          await (understanding as MeteredContextualVisionUnderstanding)
              .describeForMetered(
                ownerAccountId: AccountId.parse(_owner),
                ai: ai,
                imageBytes: _jpeg,
                mime: 'image/jpeg',
                usage: VisionUsageRequest(
                  ownerId: _owner,
                  ai: ai,
                  requestId: 'call_v_1_vision_1',
                  taskId: 'call_v_1',
                  origin: 'call',
                  budgetLayer: 'b2DeepChat',
                  allowDegradedLayer: true,
                ),
              );

      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      expect(result.value.summary, '一张木桌。');
      expect(http.paths, <String>['/v1/chat/completions']);
      final row = await attempt('call_v_1_vision_1');
      expect(row['capability'], 'vision');
      expect(row['budget_layer'], 'b2DeepChat');
      expect(row['origin'], 'call');
      expect(row['executor'], 'host');
      expect(row['backend'], 'cloud');
      expect(row['provider_ref'], providerId);
      expect(row['model_ref'], 'vision-model');
      expect(row['provider_request_ref'], 'req-vision-1');
      expect(row['task_id'], 'call_v_1');
      expect(row['state'], 'settled');
      final byKey = await items('call_v_1_vision_1');
      expect(byKey['images']!['actual'], '1');
      expect(byKey['images']!['unit'], 'image');
      expect(byKey['input_tokens']!['actual'], '10');
      expect(byKey['output_tokens']!['actual'], '5');
      expect(byKey['total_tokens'], isNull);
      final held = await allocations('call_v_1_vision_1');
      expect(held, hasLength(1));
      expect(held.single['bucket_kind'], 'capabilityUnit');
      expect(held.single['charged'], '1');
      expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);

      // The legacy unmetered describeFor path still works and records nothing.
      final before = await attemptCount();
      final legacy = await (understanding as ContextualVisionUnderstanding)
          .describeFor(
            ownerAccountId: AccountId.parse(_owner),
            ai: ai,
            imageBytes: _jpeg,
            mime: 'image/jpeg',
          );
      expect(legacy.isOk, isTrue, reason: '${legacy.failureOrNull}');
      expect(await attemptCount(), before);
    });

    test('vision capability limit zero refuses before any egress', () async {
      await configureBudget(vision: 0);
      final understanding = visionUnderstandingFor(
        database: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        request: http.request,
        usageRecorderFor: recorderFor,
      );
      final denied =
          await (understanding as MeteredContextualVisionUnderstanding)
              .describeForMetered(
                ownerAccountId: AccountId.parse(_owner),
                ai: ai,
                imageBytes: _jpeg,
                mime: 'image/jpeg',
                usage: VisionUsageRequest(
                  ownerId: _owner,
                  ai: ai,
                  requestId: 'call_v_deny_vision_1',
                  taskId: 'call_v_deny',
                  origin: 'call',
                  budgetLayer: 'b2DeepChat',
                  allowDegradedLayer: true,
                ),
              );
      expect(denied.isErr, isTrue);
      expect(denied.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(http.paths, isEmpty);
      final row = await attempt('call_v_deny_vision_1');
      expect(row['state'], 'noCharge');
      expect(row['reason'], 'limitExceeded');
    });

    test('reply image description carries the od task id and settles', () async {
      final describe = imageDescribeFor(
        database: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        request: http.request,
        usageRecorderFor: recorderFor,
      );
      final result = await describe(
        ownerId: _owner,
        aiProfileId: ai.value,
        bytes: _jpeg,
        mime: 'image/jpeg',
        allowRemote: true,
        remoteRecipient: 'cloud:$providerId',
        usage: const ImageVisionUsage(
          requestId: 'od_abc123_vision',
          taskId: 'od_abc123',
        ),
      );
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      final row = await attempt('od_abc123_vision');
      expect(row['capability'], 'vision');
      expect(row['origin'], 'owner');
      expect(row['budget_layer'], 'b2DeepChat');
      expect(row['task_id'], 'od_abc123');
      expect(row['provider_ref'], providerId);
      expect(row['state'], 'settled');
      expect((await items('od_abc123_vision'))['images']!['actual'], '1');

      await configureBudget(vision: 0);
      final denied = await describe(
        ownerId: _owner,
        aiProfileId: ai.value,
        bytes: _jpeg,
        mime: 'image/jpeg',
        allowRemote: true,
        remoteRecipient: 'cloud:$providerId',
        usage: const ImageVisionUsage(
          requestId: 'od_def456_vision',
          taskId: 'od_def456',
        ),
      );
      expect(denied.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(http.paths, hasLength(1));
      final deniedRow = await attempt('od_def456_vision');
      expect(deniedRow['state'], 'noCharge');
      expect(deniedRow['reason'], 'limitExceeded');
    });
  });

  group('embedding · task-aware ranker with the real recorder', () {
    test('records input count and provider tokens; no shared token hold', () async {
      final ranker = embeddingRankFor(
        database: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        request: http.request,
        remoteAuthorized: (owner, ai) async => true,
        usageRecorderFor: recorderFor,
      );
      final order = await ranker(
        _owner,
        ai,
        '桂花',
        const <String>['猫', '桂花香'],
        taskId: 'od_embed_task',
        requestId: 'od_embed_task_embedding',
      );

      expect(order, <int>[1, 0]);
      expect(http.paths, <String>['/v1/embeddings']);
      final row = await attempt('od_embed_task_embedding');
      expect(row['capability'], 'embedding');
      expect(row['origin'], 'owner');
      expect(row['budget_layer'], 'b2DeepChat');
      expect(row['executor'], 'host');
      expect(row['backend'], 'cloud');
      expect(row['provider_ref'], providerId);
      expect(row['model_ref'], 'embed-model');
      expect(row['provider_request_ref'], 'req-emb-1');
      expect(row['task_id'], 'od_embed_task');
      expect(row['state'], 'settled');
      final byKey = await items('od_embed_task_embedding');
      expect(byKey['inputs']!['actual'], '3');
      expect(byKey['inputs']!['unit'], 'input');
      expect(byKey['input_tokens']!['actual'], '7');
      // Media does not join the shared token pool: no token allocation.
      expect(await allocations('od_embed_task_embedding'), isEmpty);
      expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
    });

    test('capability limit zero falls back to the local ranker without egress', () async {
      await configureBudget(embedding: 0);
      var fallbackCalls = 0;
      final ranker = embeddingRankFor(
        database: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        request: http.request,
        remoteAuthorized: (owner, ai) async => true,
        localFallback: (query, candidates) async {
          fallbackCalls++;
          return <int>[for (var i = 0; i < candidates.length; i++) i];
        },
        usageRecorderFor: recorderFor,
      );
      final order = await ranker(
        _owner,
        ai,
        '桂花',
        const <String>['猫', '桂花香'],
        taskId: 'od_embed_deny',
        requestId: 'od_embed_deny_embedding',
      );

      expect(order, <int>[0, 1]);
      expect(fallbackCalls, 1);
      expect(http.paths, isEmpty);
      final row = await attempt('od_embed_deny_embedding');
      expect(row['capability'], 'embedding');
      expect(row['state'], 'noCharge');
      expect(row['reason'], 'limitExceeded');
      expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
    });
  });
}
