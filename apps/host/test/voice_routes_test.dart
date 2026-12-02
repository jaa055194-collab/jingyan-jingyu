// M08 voice HTTP 路由契约测试。
//
// 覆盖：真实 bearer 认证（缺失/无效→401）、owner/AI 隔离与 404 不泄露、
// 票据 5 分钟且不含厂商 key、通话 create/answer/end/interrupt 生命周期，
// 以及本机豆包 TTS 朗读/ASR 转写/厂商状态路由的有界输入与凭据隔离。
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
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
  _FakeOwnership(this.ownerToAis, {this.conversations = const {}});

  final Map<String, Set<String>> ownerToAis;

  /// owner account id → conversation id → ai profile id
  final Map<String, Map<String, String>> conversations;

  @override
  Future<bool> ownsAi({required AccountId owner, required AiId ai}) async =>
      ownerToAis[owner.value]?.contains(ai.value) ?? false;

  @override
  Future<AiId?> aiForConversation({
    required AccountId owner,
    required String conversationId,
  }) async {
    final ai = conversations[owner.value]?[conversationId];
    if (ai == null || !(ownerToAis[owner.value]?.contains(ai) ?? false)) {
      return null;
    }
    return AiId.parse(ai);
  }
}

/// 返回可播放音频的假 TTS（vendorKey 恒为空，模拟真实适配器）。
class _FakeAudioTtsAdapter implements TtsAdapter {
  _FakeAudioTtsAdapter({Uint8List? bytes, this.available = true})
    : bytes = bytes ?? _defaultBytes;

  static final Uint8List _defaultBytes = Uint8List.fromList(const [
    0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // ID3
    0xFF, 0xFB, 0x90, 0x64, 0x00, 0x01, 0x02, 0x03, // MPEG frame
  ]);

  final Uint8List bytes;
  bool available;

  @override
  String get vendorKey => '';

  int calls = 0;

  @override
  Future<Result<SpeechArtifact>> synthesize({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
  }) async {
    calls++;
    if (!available) {
      return err<SpeechArtifact>(FailureCode.modelUnavailable, '厂商 TTS 不可用');
    }
    return Ok<SpeechArtifact>(
      SpeechArtifact(
        ref: 'fake-audio-$calls',
        duration: const Duration(milliseconds: 1200),
        audio: bytes,
        mimeType: 'audio/mpeg',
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
  late FakeTtsAdapter tts;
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
    VoiceGateway? gateway,
    TtsAdapter? ttsAdapter,
    AsrAdapter? asrAdapter,
    VoiceVendorStatus vendorStatus = VoiceVendorStatus.unconfigured,
    VoiceProfileDefaults? defaultVoice,
  }) async {
    final resolved = gateway ??
        VoiceGateway(
          profiles: profiles,
          tts: ttsAdapter ?? tts,
          asr: asrAdapter ?? asr,
          clock: clock,
          defaultBinding: defaultVoice,
        );
    final module = VoiceModule(
      profiles: profiles,
      gateway: resolved,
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

  setUp(() async {
    db = await SqliteDatabase.open(':memory:', migrations: _migrations);
    clock = FakeClock(DateTime.utc(2026, 1, 1));
    profiles = SqliteVoiceProfiles(database: db, clock: clock);
    calls = SqliteCallService(database: db, clock: clock);
    tts = FakeTtsAdapter(vendorKey: 'SECRET-VENDOR-KEY-123');
    asr = FakeAsrAdapter();
    ownership = _FakeOwnership(
      {
        'owner': {'ai1', 'ai2'},
        'other': {'ai-other'},
      },
      conversations: const {
        'owner': {'conv-ai1': 'ai1', 'conv-ai2': 'ai2'},
        'other': {'conv-other': 'ai-other'},
      },
    );
    pipeline = await buildPipeline();

    await profiles.create(
      ai: ai1,
      provider: 'minimax',
      model: 'speech-01',
      voiceId: 'v-100',
      consentRef: 'consent-1',
      grantedBy: 'owner',
      params: const {'speed': 1.0},
    );
  });

  tearDown(() async => db.close());

  String profilePath(String aiId) => '/api/v1/ai-profiles/$aiId/voice-profile';
  String ticketPath(String aiId) => '/api/v1/ai-profiles/$aiId/voice-ticket';
  const callsPath = '/api/v1/voice/calls';
  String callPath(String id) => '/api/v1/voice/calls/$id';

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

  group('auth', () {
    test('missing or invalid bearer returns 401', () async {
      expect((await call('GET', profilePath('ai1'), token: '')).status, 401);
      expect(
        (await call('GET', profilePath('ai1'), token: 'nope')).status,
        401,
      );
      expect((await call('POST', ticketPath('ai1'), token: '')).status, 401);
      expect(
        (await call(
          'POST',
          callsPath,
          token: 'nope',
          body: {'callId': 'c1', 'aiId': 'ai1'},
        )).status,
        401,
      );
    });
  });

  group('voice profile', () {
    test('owner reads own AI profile', () async {
      final response = await call('GET', profilePath('ai1'));
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json['aiId'], 'ai1');
      expect(json['provider'], 'minimax');
      expect(json['voiceId'], 'v-100');
      expect(json['revision'], 1);
    });

    test('foreign owner or missing AI is hidden as 404', () async {
      expect(
        (await call('GET', profilePath('ai1'), token: _otherToken)).status,
        404,
      );
      // other 的 AI 对 owner 不可见。
      expect((await call('GET', profilePath('ai-other'))).status, 404);
      expect((await call('GET', profilePath('missing'))).status, 404);
    });

    test('malformed AI id or body is 400', () async {
      expect((await call('GET', profilePath('bad%2Fid'))).status, 400);
      expect(
        (await call('GET', profilePath('ai1'), body: {'x': 1})).status,
        400,
      );
    });
  });

  group('voice ticket', () {
    test('is 5 minutes, owner-only and never exposes the vendor key', () async {
      final response = await call('POST', ticketPath('ai1'));
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json.keys.toSet(), {'token', 'aiId', 'expiresAt'});
      expect(json['aiId'], 'ai1');
      expect(
        json['expiresAt'],
        clock.now().toUtc().add(const Duration(minutes: 5)).toIso8601String(),
      );
      expect(response.encodeBody().contains(tts.vendorKey), isFalse);

      expect(
        (await call('POST', ticketPath('ai1'), token: _otherToken)).status,
        404,
      );
    });

    test('unexpected body or query is 400', () async {
      expect(
        (await call('POST', ticketPath('ai1'), body: {'k': 1})).status,
        400,
      );
      expect(
        (await call('POST', ticketPath('ai1'), query: {'k': 'v'})).status,
        400,
      );
    });
  });

  group('calls', () {
    test('create is idempotent and lifecycle works via routes', () async {
      final created = await call(
        'POST',
        callsPath,
        body: {'callId': 'c1', 'aiId': 'ai1'},
      );
      expect(created.status, 200);
      expect((created.json! as Map)['state'], 'ringing');

      final duplicate = await call(
        'POST',
        callsPath,
        body: {'callId': 'c1', 'aiId': 'ai1'},
      );
      expect(duplicate.status, 200);
      expect((duplicate.json! as Map)['state'], 'ringing');
      expect(calls.createdCount, 1);

      final answered = await call('POST', '${callPath('c1')}/answer');
      expect(answered.status, 200);
      expect((answered.json! as Map)['state'], 'active');

      final fetched = await call('GET', callPath('c1'));
      expect(fetched.status, 200);
      expect((fetched.json! as Map)['state'], 'active');

      // 模拟发言中途被打断，经路由触发打断清理。
      calls.beginAssistantTurn('c1', '半句话');
      calls.enqueueTts('c1', 'seg-1');
      calls.beginPlayback('c1');
      final interrupted = await call('POST', '${callPath('c1')}/interrupt');
      expect(interrupted.status, 200);
      final outcome = interrupted.json! as Map<String, Object?>;
      expect(outcome['llmCancelled'], isTrue);
      expect(outcome['ttsQueueEmpty'], isTrue);
      expect(outcome['playbackStopped'], isTrue);
      expect(outcome['truncated'], isTrue);
      expect(calls.utterancesOf('c1').single.marker, '中途被打断');

      final ended = await call('POST', '${callPath('c1')}/end');
      expect(ended.status, 200);
      expect((ended.json! as Map)['state'], 'ended');
    });

    test('foreign or missing call is hidden as 404', () async {
      await call('POST', callsPath, body: {'callId': 'c2', 'aiId': 'ai1'});
      expect(
        (await call('GET', callPath('c2'), token: _otherToken)).status,
        404,
      );
      expect(
        (await call(
          'POST',
          '${callPath('c2')}/answer',
          token: _otherToken,
        )).status,
        404,
      );
      expect((await call('GET', callPath('missing'))).status, 404);
      expect(
        (await call('POST', '${callPath('missing')}/interrupt')).status,
        404,
      );
    });

    test('strict body and id validation returns 400', () async {
      for (final body in <Object?>[
        null,
        <String, Object?>{},
        <String, Object?>{'callId': 'c9'},
        <String, Object?>{'callId': 'c9', 'aiId': 'ai1', 'extra': true},
        <String, Object?>{'callId': 1, 'aiId': 'ai1'},
        <String, Object?>{'callId': 'bad/id', 'aiId': 'ai1'},
        <String, Object?>{'callId': 'c9', 'aiId': 'bad/id'},
      ]) {
        expect((await call('POST', callsPath, body: body)).status, 400);
      }
      expect((await call('GET', callPath('bad%2Fid'))).status, 400);
    });
  });

  group('call list', () {
    Future<void> seed() async {
      await call('POST', callsPath, body: {'callId': 'm1', 'aiId': 'ai1'});
      clock.advance(const Duration(seconds: 10));
      await call('POST', callsPath, body: {'callId': 'm2', 'aiId': 'ai2'});
      clock.advance(const Duration(seconds: 10));
      await call('POST', callsPath, body: {'callId': 'm3', 'aiId': 'ai1'});
      // 别人的通话：对 owner 不可见。
      await call(
        'POST',
        callsPath,
        token: _otherToken,
        body: {'callId': 'o1', 'aiId': 'ai-other'},
      );
    }

    test('returns only own call metadata, newest first', () async {
      await seed();
      final response = await call('GET', callsPath);
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json.keys.toSet(), {'calls'});
      final list = json['calls']! as List<Object?>;
      expect(list.map((c) => (c as Map)['callId']).toList(), [
        'm3',
        'm2',
        'm1',
      ]);
      expect(list.every((c) => (c as Map)['callId'] != 'o1'), isTrue);
      expect(response.encodeBody().contains('utterances'), isFalse);
      expect(response.encodeBody().contains(tts.vendorKey), isFalse);
    });

    test('status, limit and before page the list', () async {
      await seed();
      await call('POST', '${callPath('m1')}/end');

      final ended = await call('GET', callsPath, query: {'status': 'ended'});
      expect(ended.status, 200);
      expect(
        ((ended.json! as Map)['calls']! as List)
            .map((c) => (c as Map)['callId'])
            .toList(),
        ['m1'],
      );

      final newest = await call('GET', callsPath, query: {'limit': '1'});
      expect(
        ((newest.json! as Map)['calls']! as List)
            .map((c) => (c as Map)['callId'])
            .toList(),
        ['m3'],
      );

      final first =
          (await call('GET', callsPath, query: {'limit': '2'})).json!
              as Map<String, Object?>;
      final oldestOfFirstPage =
          ((first['calls']! as List).last as Map)['startedAt'] as String;
      final older = await call(
        'GET',
        callsPath,
        query: {'before': oldestOfFirstPage},
      );
      // before 是严格游标：等于最旧项时间戳时该项不再返回。
      expect(
        ((older.json! as Map)['calls']! as List)
            .map((c) => (c as Map)['callId'])
            .toList(),
        ['m1'],
      );
    });

    Future<void> seedAdjacentCalls() async {
      final older = await call(
        'POST',
        callsPath,
        body: {'callId': 'micro-older', 'aiId': 'ai1'},
      );
      expect(older.status, 200);
      clock.advance(const Duration(microseconds: 1));
      final newer = await call(
        'POST',
        callsPath,
        body: {'callId': 'micro-newer', 'aiId': 'ai1'},
      );
      expect(newer.status, 200);
    }

    Future<List<Map<String, Object?>>> listedCalls({
      Map<String, String> query = const {},
    }) async {
      final response = await call('GET', callsPath, query: query);
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      return (json['calls']! as List).cast<Map<String, Object?>>();
    }

    test('limit applies after ordering calls one microsecond apart', () async {
      await seedAdjacentCalls();
      final page = await listedCalls(query: {'limit': '1'});
      expect(page.map((c) => (c['callId'], c['startedAt'])), [
        ('micro-newer', '2026-01-01T00:00:00.000001Z'),
      ]);
    });

    for (final (id, timestamp, olderIds) in [
      ('micro-newer', '2026-01-01T00:00:00.000001Z', ['micro-older']),
      ('micro-older', '2026-01-01T00:00:00.000Z', <String>[]),
    ]) {
      test('before $timestamp returns only strictly older calls', () async {
        await seedAdjacentCalls();
        final all = await listedCalls();
        final cursor =
            all.singleWhere((c) => c['callId'] == id)['startedAt']! as String;
        expect(cursor, timestamp);

        final page = await listedCalls(query: {'before': cursor});
        expect(page.map((c) => c['callId']), olderIds);
      });
    }

    test('unauthenticated, bad params and body are rejected', () async {
      await seed();
      expect((await call('GET', callsPath, token: '')).status, 401);
      expect(
        (await call('GET', callsPath, query: {'status': 'nope'})).status,
        400,
      );
      expect((await call('GET', callsPath, query: {'limit': '0'})).status, 400);
      expect(
        (await call('GET', callsPath, query: {'limit': '101'})).status,
        400,
      );
      expect((await call('GET', callsPath, query: {'limit': 'x'})).status, 400);
      expect(
        (await call('GET', callsPath, query: {'before': 'not-a-time'})).status,
        400,
      );
      expect((await call('GET', callsPath, query: {'other': '1'})).status, 400);
      expect((await call('GET', callsPath, body: {'x': 1})).status, 400);
    });
  });

  group('conversation ai voice (doubao tts route)', () {
    String voicePath(String conversationId) =>
        '/api/v1/conversations/$conversationId/ai-voice';

    test('owner conversation returns bounded audio envelope without secrets',
        () async {
      final audioTts = _FakeAudioTtsAdapter();
      final audioPipeline = await buildPipeline(ttsAdapter: audioTts);
      final response = await audioPipeline.handle(
        HostRequest(
          method: 'POST',
          path: voicePath('conv-ai1'),
          body: {'text': '你好，鲸言鲸语'},
          headers: {'authorization': 'Bearer $_ownerToken'},
        ),
      );
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json.keys.toSet(), {
        'mime',
        'size',
        'sha256',
        'dataBase64',
        'durationMs',
      });
      expect(json['mime'], 'audio/mpeg');
      final bytes = base64Decode(json['dataBase64']! as String);
      expect(bytes, orderedEquals(audioTts.bytes));
      expect(json['size'], bytes.length);
      expect(json['sha256'], sha256.convert(bytes).toString());
      expect(json['durationMs'], 1200);
      expect(response.encodeBody().contains('SECRET-VENDOR-KEY'), isFalse);
      expect(response.encodeBody().contains('apiKey'), isFalse);
      expect(audioTts.calls, 1);
    });

    test('unauthenticated, foreign or unknown conversation is hidden', () async {
      expect(
        (await call(
          'POST',
          voicePath('conv-ai1'),
          body: {'text': 'hi'},
          token: '',
        )).status,
        401,
      );
      expect(
        (await call(
          'POST',
          voicePath('conv-ai1'),
          body: {'text': 'hi'},
          token: _otherToken,
        )).status,
        404,
      );
      expect(
        (await call(
          'POST',
          voicePath('conv-other'),
          body: {'text': 'hi'},
        )).status,
        404,
      );
      expect(
        (await call('POST', voicePath('missing'), body: {'text': 'hi'})).status,
        404,
      );
      expect(
        (await call('POST', voicePath('bad%2Fid'), body: {'text': 'hi'})).status,
        400,
      );
    });

    test('strict body: only one bounded non-control text field', () async {
      for (final body in <Object?>[
        null,
        <String, Object?>{},
        <String, Object?>{'text': ''},
        <String, Object?>{'text': '   '},
        <String, Object?>{'text': 123},
        <String, Object?>{'text': 'hi', 'extra': true},
        <String, Object?>{'text': 'a' * 501},
        <String, Object?>{'text': 'line\nbreak'},
        <String, Object?>{'text': 'nul\u0000char'},
      ]) {
        expect(
          (await call('POST', voicePath('conv-ai1'), body: body)).status,
          400,
        );
      }
    });

    test('tts failure or missing profile degrades to unavailable, not 500',
        () async {
      final failing = _FakeAudioTtsAdapter(available: false);
      final failingPipeline = await buildPipeline(ttsAdapter: failing);
      final response = await failingPipeline.handle(
        HostRequest(
          method: 'POST',
          path: voicePath('conv-ai1'),
          body: {'text': '你好'},
          headers: {'authorization': 'Bearer $_ownerToken'},
        ),
      );
      expect(response.status, 503);

      // ai2 已授权但尚未建音色档案，且本 pipeline 没有默认绑定。
      final noProfile = await call(
        'POST',
        voicePath('conv-ai2'),
        body: {'text': '你好'},
      );
      expect(noProfile.status, 503);
    });

    test('local default binding creates one fixed voice profile on first use',
        () async {
      final bindingPipeline = await buildPipeline(
        ttsAdapter: _FakeAudioTtsAdapter(),
        defaultVoice: const VoiceProfileDefaults(
          provider: 'doubao',
          model: 'seed-tts-2.0-standard',
          voiceId: 'speaker-env',
          consentRef: 'local-owner-doubao-voice',
          params: {'format': 'mp3', 'sample_rate': 24000},
        ),
      );
      final response = await bindingPipeline.handle(
        HostRequest(
          method: 'POST',
          path: voicePath('conv-ai2'),
          body: {'text': '你好'},
          headers: {'authorization': 'Bearer $_ownerToken'},
        ),
      );
      expect(response.status, 200);
      final created = (await profiles.get(ai: AiId.parse('ai2'))).value;
      expect(created.provider, 'doubao');
      expect(created.voiceId, 'speaker-env');
      expect(created.revision, 1);
    });
  });

  group('voice transcription (doubao asr route)', () {
    Uint8List wav([List<int>? pcm]) {
      final samples = Uint8List.fromList(
        pcm ?? List<int>.generate(640, (index) => index % 256),
      );
      Uint8List u32(int value) {
        final data = ByteData(4)..setUint32(0, value, Endian.little);
        return data.buffer.asUint8List();
      }

      return (BytesBuilder()
            ..add(utf8.encode('RIFF'))
            ..add(u32(36 + samples.length))
            ..add(utf8.encode('WAVE'))
            ..add(utf8.encode('fmt '))
            ..add(u32(16))
            ..add(Uint8List.fromList([1, 0]))
            ..add(Uint8List.fromList([1, 0]))
            ..add(u32(16000))
            ..add(u32(32000))
            ..add(Uint8List.fromList([2, 0]))
            ..add(Uint8List.fromList([16, 0]))
            ..add(utf8.encode('data'))
            ..add(u32(samples.length))
            ..add(samples))
          .takeBytes();
    }

    Map<String, Object?> envelope(Uint8List bytes, {String mime = 'audio/wav'}) {
      return {
        'mime': mime,
        'size': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
        'dataBase64': base64Encode(bytes),
      };
    }

    test('authenticated owner transcribes bounded WAV audio', () async {
      const path = '/api/v1/voice/transcription';
      final response = await call('POST', path, body: envelope(wav()));
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json.keys.toSet(), {'text'});
      expect(json['text'], 'hello');
      expect(response.encodeBody().contains('dataBase64'), isFalse);
      expect(response.encodeBody().contains('apiKey'), isFalse);
    });

    test('raw PCM mime is accepted; unauthenticated is rejected', () async {
      const path = '/api/v1/voice/transcription';
      final pcm = Uint8List.fromList(List<int>.generate(640, (i) => i % 256));
      expect(
        (await call(
          'POST',
          path,
          body: envelope(pcm, mime: 'audio/L16'),
        )).status,
        200,
      );
      expect(
        (await call('POST', path, body: envelope(pcm), token: '')).status,
        401,
      );
    });

    test('strict envelope: mime, size, sha and base64 must agree', () async {
      const path = '/api/v1/voice/transcription';
      final bytes = wav();
      final valid = envelope(bytes);
      for (final body in <Object?>[
        null,
        <String, Object?>{},
        {...valid}..remove('sha256'),
        {...valid, 'extra': true},
        {...valid, 'mime': 'audio/mpeg'},
        {...valid, 'size': 0},
        {...valid, 'size': bytes.length + 1},
        {...valid, 'size': 2 * 1024 * 1024 + 1},
        {...valid, 'sha256': 'A' * 64},
        {...valid, 'sha256': '0' * 64},
        {...valid, 'dataBase64': 'not-base64!'},
        {...valid, 'dataBase64': base64Encode([1, 2, 3])},
      ]) {
        expect(
          (await call('POST', path, body: body)).status,
          400,
          reason: 'body=$body',
        );
      }
    });

    test('degraded asr maps to unavailable without echoing audio', () async {
      asr.available = false;
      const path = '/api/v1/voice/transcription';
      final response = await call('POST', path, body: envelope(wav()));
      expect(response.status, 503);
      expect(response.encodeBody().contains('dataBase64'), isFalse);
    });
  });

  group('voice vendor status', () {
    test('authenticated reads only booleans and fixed labels', () async {
      final response = await call('GET', '/api/v1/voice/vendor-status');
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json.keys.toSet(), {
        'provider',
        'ttsConfigured',
        'asrConfigured',
        'defaultSpeakerConfigured',
      });
      expect(json['provider'], 'doubao');
      expect(json.values.every((value) => value is bool || value == 'doubao'),
          isTrue);
      expect(response.encodeBody().contains('key'), isFalse);
      expect(
        (await call('GET', '/api/v1/voice/vendor-status', token: '')).status,
        401,
      );
      expect(
        (await call(
          'GET',
          '/api/v1/voice/vendor-status',
          query: {'x': 'y'},
        )).status,
        400,
      );
    });

    test('configured local vendor is reported without secrets', () async {
      final configured = await buildPipeline(
        ttsAdapter: _FakeAudioTtsAdapter(),
        vendorStatus: const VoiceVendorStatus(
          ttsConfigured: true,
          asrConfigured: true,
          defaultSpeakerConfigured: true,
        ),
      );
      final response = await configured.handle(
        HostRequest(
          method: 'GET',
          path: '/api/v1/voice/vendor-status',
          headers: {'authorization': 'Bearer $_ownerToken'},
        ),
      );
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json['ttsConfigured'], isTrue);
      expect(json['asrConfigured'], isTrue);
      expect(json['defaultSpeakerConfigured'], isTrue);
    });
  });

  group('DatabaseVoiceOwnership', () {
    test('only the owning operator of an active AI matches', () async {
      final gateDb = await SqliteDatabase.open(
        ':memory:',
        migrations: [
          ...allMigrations,
          ...accountsMigrations,
          aiIdentityMigration,
          ...voiceMigrations,
        ],
      );
      try {
        await gateDb.execute(
          "INSERT INTO account VALUES ('owner','Owner','human',0,0,'h',0,0)",
        );
        await gateDb.execute(
          "INSERT INTO account VALUES ('other','Other','human',0,0,'h2',0,0)",
        );
        await gateDb.execute(
          "INSERT INTO account VALUES ('ai','AI','ai',0,0,NULL,0,0)",
        );
        await gateDb.execute("INSERT INTO ai_operator VALUES ('ai','owner')");
        await gateDb.execute("INSERT INTO ai_profile VALUES ('profile','ai')");
        final gate = DatabaseVoiceOwnership(gateDb);
        expect(
          await gate.ownsAi(
            owner: AccountId.parse('owner'),
            ai: AiId.parse('profile'),
          ),
          isTrue,
        );
        expect(
          await gate.ownsAi(
            owner: AccountId.parse('other'),
            ai: AiId.parse('profile'),
          ),
          isFalse,
        );
        expect(
          await gate.ownsAi(
            owner: AccountId.parse('owner'),
            ai: AiId.parse('missing'),
          ),
          isFalse,
        );
        await gateDb.execute("UPDATE account SET disabled=1 WHERE id='owner'");
        expect(
          await gate.ownsAi(
            owner: AccountId.parse('owner'),
            ai: AiId.parse('profile'),
          ),
          isFalse,
        );
      } finally {
        await gateDb.close();
      }
    });

    test('resolves only enabled owner-AI direct conversations', () async {
      final gateDb = await SqliteDatabase.open(
        ':memory:',
        migrations: [
          ...allMigrations,
          ...accountsMigrations,
          aiIdentityMigration,
          friendshipMigration,
          privateConversationMigration,
          ownerAiDirectMigration,
          ...voiceMigrations,
        ],
      );
      try {
        await gateDb.execute(
          "INSERT INTO account VALUES ('owner','Owner','human',0,0,'h',0,0)",
        );
        await gateDb.execute(
          "INSERT INTO account VALUES ('other','Other','human',0,0,'h2',0,0)",
        );
        await gateDb.execute(
          "INSERT INTO account VALUES ('ai','AI','ai',0,0,NULL,0,0)",
        );
        await gateDb.execute("INSERT INTO ai_operator VALUES ('ai','owner')");
        await gateDb.execute("INSERT INTO ai_profile VALUES ('profile','ai')");
        await gateDb.execute(
          "INSERT INTO direct_conversations VALUES ('conv','ai','owner',0)",
        );
        await gateDb.execute(
          "INSERT INTO owner_ai_direct_grants VALUES "
          "('owner','profile','ai','conv',1,1,0)",
        );
        final gate = DatabaseVoiceOwnership(gateDb);
        expect(
          await gate.aiForConversation(
            owner: AccountId.parse('owner'),
            conversationId: 'conv',
          ),
          isNotNull,
        );
        expect(
          (await gate.aiForConversation(
            owner: AccountId.parse('owner'),
            conversationId: 'conv',
          ))!.value,
          'profile',
        );
        expect(
          await gate.aiForConversation(
            owner: AccountId.parse('other'),
            conversationId: 'conv',
          ),
          isNull,
        );
        expect(
          await gate.aiForConversation(
            owner: AccountId.parse('owner'),
            conversationId: 'missing',
          ),
          isNull,
        );
        await gateDb.execute(
          "UPDATE owner_ai_direct_grants SET enabled=0 WHERE conversation_id='conv'",
        );
        expect(
          await gate.aiForConversation(
            owner: AccountId.parse('owner'),
            conversationId: 'conv',
          ),
          isNull,
        );
      } finally {
        await gateDb.close();
      }
    });
  });
}
