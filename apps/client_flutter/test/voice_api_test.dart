import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_api.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

class _Req {
  _Req(this.method, this.path, this.auth, this.body);
  final String method;
  final String path;
  final String? auth;
  final String body;
}

Map<String, Object?> profileJson({
  String aiId = 'profile',
  int revision = 1,
  bool pending = false,
}) => {
  'aiId': aiId,
  'provider': 'minimax',
  'model': 'speech-01',
  'voiceId': 'v-100',
  'params': {'speed': 1.1, 'emotion': 'happy'},
  'revision': revision,
  'consentRef': 'consent-1',
  'activatedAt': '2026-01-01T00:00:00.000Z',
  if (pending) 'pendingRevision': revision + 1,
  if (pending) 'pendingParams': {'speed': 1.2},
};

Map<String, Object?> ticketJson({String aiId = 'profile'}) => {
  'token': 'fixture-ticket-token',
  'aiId': aiId,
  'expiresAt': '2026-01-01T00:05:00.000Z',
};

/// A minimal, knowingly fake MP3: an ID3v2 tag header followed by padding.
Uint8List mp3Id3Bytes() => Uint8List.fromList([
  0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, //
  0x00, 0x00, 0x00, 0x00,
]);

/// A minimal, knowingly fake MP3 that starts at an MPEG frame sync.
Uint8List mp3FrameBytes() =>
    Uint8List.fromList([0xFF, 0xFB, 0x90, 0x64, 0x00, 0x00]);

/// A minimal, knowingly fake WAV: RIFF/WAVE headers plus padding.
Uint8List wavBytes() => Uint8List.fromList([
  0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00, // 'RIFF' + size
  0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20, // 'WAVE' + 'fmt '
  0x10, 0x00, 0x00, 0x00,
]);

Map<String, Object?> speechJson(
  Uint8List bytes, {
  String? mime,
  int? size,
  String? sha,
  String? dataBase64,
  Object? durationMs = 1200,
}) => {
  'mime': mime ?? 'audio/mpeg',
  'size': size ?? bytes.length,
  'sha256': sha ?? sha256.convert(bytes).toString(),
  'dataBase64': dataBase64 ?? base64Encode(bytes),
  'durationMs': ?durationMs,
};

Map<String, Object?> vendorStatusJson({
  String provider = 'doubao',
  bool ttsConfigured = true,
  bool asrConfigured = true,
  bool defaultSpeakerConfigured = true,
}) => {
  'provider': provider,
  'ttsConfigured': ttsConfigured,
  'asrConfigured': asrConfigured,
  'defaultSpeakerConfigured': defaultSpeakerConfigured,
};

const speechPath = '/api/v1/conversations/group/ai-voice';

void main() {
  late HttpServer server;
  late HostConnection connection;
  late VoiceApi api;
  late List<_Req> requests;
  Map<String, Object?>? responseJson;
  late int status;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-token',
    );
    api = VoiceApi(connection);
    requests = <_Req>[];
    responseJson = null;
    status = 200;
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add(
        _Req(
          request.method,
          request.uri.toString(),
          request.headers.value(HttpHeaders.authorizationHeader),
          body,
        ),
      );
      request.response.statusCode = status;
      if (responseJson != null) {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(responseJson));
      }
      await request.response.close();
    });
  });
  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  test(
    'reads profile and issues ticket on exact host path/method/empty body',
    () async {
      responseJson = profileJson();
      final profile = await api.readProfile('profile');
      expect(profile.aiId, 'profile');
      expect(profile.provider, 'minimax');
      expect(profile.model, 'speech-01');
      expect(profile.voiceId, 'v-100');
      expect(profile.params['speed'], 1.1);
      expect(profile.revision, 1);
      expect(profile.consentRef, 'consent-1');
      expect(
        profile.activatedAt.toUtc().toIso8601String(),
        '2026-01-01T00:00:00.000Z',
      );
      expect(profile.pendingRevision, isNull);

      responseJson = ticketJson();
      final ticket = await api.issueTicket('profile');
      expect(ticket.token, 'fixture-ticket-token');
      expect(ticket.aiId, 'profile');
      expect(
        ticket.expiresAt.toUtc().toIso8601String(),
        '2026-01-01T00:05:00.000Z',
      );

      const base = '/api/v1/ai-profiles/profile';
      expect(requests.map((r) => (r.method, r.path, r.auth)).toList(), [
        ('GET', '$base/voice-profile', 'Bearer fixture-token'),
        ('POST', '$base/voice-ticket', 'Bearer fixture-token'),
      ]);
      expect(requests[0].body, isEmpty);
      expect(requests[1].body, isEmpty);
    },
  );

  test('accepts paired pending revision and params', () async {
    responseJson = profileJson(revision: 2, pending: true);
    final profile = await api.readProfile('profile');
    expect(profile.revision, 2);
    expect(profile.pendingRevision, 3);
    expect(profile.pendingParams?['speed'], 1.2);
  });

  test(
    'rejects malformed profile DTOs (unknown/key fields, wrong aiId, types)',
    () async {
      final malformed = <Map<String, Object?>>[
        profileJson(aiId: 'other'), // context mismatch
        profileJson()..remove('voiceId'), // missing required
        profileJson()..['apiKey'] = 'sk-secret-should-never-parse',
        profileJson()..['revision'] = 0,
        profileJson()..['params'] = 'not-a-map',
        profileJson()..['activatedAt'] = 'not-a-date',
        profileJson()..['provider'] = '',
        {
          /* pendingRevision without pendingParams */ ...profileJson(),
          'pendingRevision': 3,
        },
      ];
      for (final bad in malformed) {
        responseJson = bad;
        await expectLater(
          api.readProfile('profile'),
          throwsA(isA<FormatException>()),
          reason: 'must reject $bad',
        );
      }
    },
  );

  test(
    'rejects malformed ticket DTOs including unexpected key fields',
    () async {
      final malformed = <Map<String, Object?>>[
        ticketJson(aiId: 'other'),
        ticketJson()..remove('expiresAt'),
        ticketJson()..['vendorKey'] = 'sk-secret',
        ticketJson()..['token'] = '',
        ticketJson()..['expiresAt'] = 'nope',
      ];
      for (final bad in malformed) {
        responseJson = bad;
        await expectLater(
          api.issueTicket('profile'),
          throwsA(isA<FormatException>()),
        );
      }
    },
  );

  test('rejects invalid aiId before any request', () async {
    await expectLater(
      api.readProfile('bad/id'),
      throwsA(isA<FormatException>()),
    );
    await expectLater(api.issueTicket(''), throwsA(isA<FormatException>()));
    expect(requests, isEmpty);
  });

  test('maps HTTP failures safely without leaking bearer or body', () async {
    status = 404;
    responseJson = {'error': 'not_found'};
    await expectLater(
      api.readProfile('profile'),
      throwsA(
        isA<HostRequestException>().having(
          (e) => e.failure.code,
          'code',
          FailureCode.notFound,
        ),
      ),
    );
    status = 500;
    responseJson = null;
    await expectLater(
      api.issueTicket('profile'),
      throwsA(
        isA<HostRequestException>().having(
          (e) => e.failure.code,
          'code',
          FailureCode.unavailable,
        ),
      ),
    );
    for (final request in requests) {
      expect(request.auth, 'Bearer fixture-token');
    }
  });

  test(
    'bounded 401 stays single-attempt when authentication cannot renew',
    () async {
      status = 401;
      responseJson = {'error': 'unauthenticated'};
      await expectLater(
        api.readProfile('profile', retryAuthentication: false),
        throwsA(
          isA<HostRequestException>().having(
            (e) => e.failure.code,
            'code',
            FailureCode.unauthenticated,
          ),
        ),
      );
      expect(requests.length, 1);

      final unbounded = HostConnection(
        Uri.parse('http://127.0.0.1:${server.port}'),
        'fixture-token',
        onUnauthorized: () async => false,
      );
      final retrying = VoiceApi(unbounded);
      try {
        await expectLater(
          retrying.issueTicket('profile'),
          throwsA(
            isA<HostRequestException>().having(
              (e) => e.failure.details['authenticationRenewalFailed'],
              'renewalFailed',
              true,
            ),
          ),
        );
        expect(requests.length, 2);
      } finally {
        await unbounded.close();
      }
    },
  );

  test(
    'reads one bounded speech envelope on the exact conversation route',
    () async {
      responseJson = speechJson(wavBytes(), mime: 'audio/wav');
      final speech = await api.speakForConversation('group', text: '你好，鲸言');
      expect(speech.bytes, orderedEquals(wavBytes()));
      expect(speech.bytes.length, wavBytes().length);
      expect(speech.size, wavBytes().length);
      expect(speech.mime, 'audio/wav');
      expect(speech.sha256, sha256.convert(wavBytes()).toString());
      expect(speech.durationMs, 1200);
      expect(requests, hasLength(1));
      expect(requests.single.method, 'POST');
      expect(requests.single.path, speechPath);
      expect(requests.single.auth, 'Bearer fixture-token');
      expect(jsonDecode(requests.single.body), {'text': '你好，鲸言'});
    },
  );

  test('accepts mp3 ID3, mp3 frame-sync and wav magic headers', () {
    for (final (bytes, mime) in [
      (mp3Id3Bytes(), 'audio/mpeg'),
      (mp3FrameBytes(), 'audio/mpeg'),
      (wavBytes(), 'audio/wav'),
    ]) {
      final view = VoiceSpeechView.fromJson(speechJson(bytes, mime: mime));
      expect(view.mime, mime);
      expect(view.bytes, orderedEquals(bytes));
    }
  });

  test('rejects malformed or non-audio speech envelopes', () {
    final bytes = mp3Id3Bytes();
    final digest = sha256.convert(bytes).toString();
    final malformed = <Map<String, Object?>>[
      speechJson(bytes)..remove('mime'),
      speechJson(bytes)..remove('durationMs'),
      speechJson(bytes)..['apiKey'] = 'sk-vendor-key-never-parse',
      speechJson(bytes, mime: 'audio/ogg'),
      speechJson(bytes, mime: ''),
      speechJson(bytes, size: 0),
      speechJson(bytes, size: -1),
      speechJson(bytes, size: VoiceSpeechView.maxBytes + 1),
      speechJson(bytes, size: bytes.length + 1),
      speechJson(bytes, sha: '0' * 64),
      speechJson(bytes, sha: digest.toUpperCase()),
      speechJson(bytes, sha: digest.substring(1)),
      speechJson(bytes, durationMs: '1200'),
      speechJson(bytes, durationMs: -1),
      speechJson(bytes, durationMs: 1200.5),
      speechJson(bytes, durationMs: null),
      speechJson(Uint8List.fromList(utf8.encode('not audio at all'))),
      speechJson(bytes, dataBase64: '!!!!'),
      speechJson(bytes, dataBase64: 'SUQz'),
      speechJson(bytes, dataBase64: base64Encode(bytes).replaceFirst('A', 'B')),
      {...speechJson(bytes), 'size': '${bytes.length}'},
      {
        // Non-canonical base64: decodes to one zero byte but re-encodes to 'AA=='.
        'mime': 'audio/mpeg',
        'size': 1,
        'sha256': sha256.convert(Uint8List.fromList([0])).toString(),
        'dataBase64': 'AB==',
        'durationMs': 0,
      },
    ];
    for (final bad in malformed) {
      expect(
        () => VoiceSpeechView.fromJson(bad),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            '语音朗读响应无效',
          ),
        ),
        reason: 'must reject $bad',
      );
    }
  });

  test('rejects invalid speech parameters before any request', () async {
    for (final call in [
      () => api.speakForConversation('../outside', text: '你好'),
      () => api.speakForConversation('', text: '你好'),
      () => api.speakForConversation('group', text: ''),
      () => api.speakForConversation('group', text: '   '),
      () => api.speakForConversation('group', text: 'a' * 501),
      // The host rejects control characters; the client refuses before sending.
      () => api.speakForConversation('group', text: '你好\n世界'),
      () => api.speakForConversation('group', text: 'a\tb'),
      () => api.speakForConversation('group', text: 'a\u0000b'),
    ]) {
      await expectLater(
        call(),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            '语音朗读参数无效',
          ),
        ),
      );
    }
    expect(requests, isEmpty);
  });

  test('rejects an oversized speech envelope before decoding it', () async {
    // One byte over the documented base64 envelope bound; the reader must
    // refuse it as an untrusted speech response without parsing the payload.
    responseJson = {
      'mime': 'audio/mpeg',
      'size': 1,
      'sha256': sha256.convert(Uint8List.fromList([0x49])).toString(),
      'dataBase64': 'A' * (VoiceSpeechView.maxResponseBytes + 1),
      'durationMs': 0,
    };
    await expectLater(
      api.speakForConversation('group', text: '你好'),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          '语音朗读响应无效',
        ),
      ),
    );
  });

  test('explicit 401 is reported and replayed only when allowed', () async {
    status = 401;
    responseJson = {'error': 'unauthenticated'};
    await expectLater(
      api.speakForConversation('group', text: '你好', retryAuthentication: false),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.unauthenticated,
        ),
      ),
    );
    expect(requests, hasLength(1));

    requests.clear();
    await expectLater(
      api.speakForConversation('group', text: '你好'),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.unauthenticated,
        ),
      ),
    );
    expect(requests, hasLength(2));
    for (final request in requests) {
      expect(request.body, jsonEncode({'text': '你好'}));
    }
  });

  test('maps unreachable host transport to unavailable', () async {
    await server.close(force: true);
    await expectLater(
      api.speakForConversation('group', text: '你好'),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.unavailable,
        ),
      ),
    );
  });

  test('reads the bounded vendor status used to gate read-aloud', () async {
    responseJson = vendorStatusJson();
    final status = await api.readVendorStatus();
    expect(status.provider, 'doubao');
    expect(status.ttsConfigured, isTrue);
    expect(status.asrConfigured, isTrue);
    expect(status.defaultSpeakerConfigured, isTrue);
    expect(status.assistantVoiceReady, isTrue);
    expect(requests.single.method, 'GET');
    expect(requests.single.path, '/api/v1/voice/vendor-status');
    expect(requests.single.auth, 'Bearer fixture-token');
    expect(requests.single.body, isEmpty);

    responseJson = vendorStatusJson(provider: 'local', ttsConfigured: false);
    final unavailable = await api.readVendorStatus();
    expect(unavailable.assistantVoiceReady, isFalse);
  });

  test(
    'rejects malformed vendor status or an oversized status response',
    () async {
      final malformed = <Map<String, Object?>>[
        vendorStatusJson()..remove('defaultSpeakerConfigured'),
        vendorStatusJson()..['apiKey'] = 'sk-vendor-key-never-parse',
        vendorStatusJson(provider: ''),
        vendorStatusJson(provider: ' doubao'),
        vendorStatusJson(provider: 'dou\u0000bao'),
        {...vendorStatusJson(), 'ttsConfigured': 'true'},
        {...vendorStatusJson(), 'asrConfigured': 1},
        vendorStatusJson(provider: 'a' * 2000),
      ];
      for (final bad in malformed) {
        responseJson = bad;
        await expectLater(
          api.readVendorStatus(),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              '语音配置响应无效',
            ),
          ),
          reason: 'must reject $bad',
        );
      }
    },
  );
}
