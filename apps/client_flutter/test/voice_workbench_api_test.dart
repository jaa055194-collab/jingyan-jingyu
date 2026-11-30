// 客户端音色工作台 API 契约测试（FR-31）。
//
// 覆盖：每条写路由的 method/path/body 精确性、严格 DTO 解析（字段集合/类型/
// 范围/aiId 一致/摘要回读）、有界响应拒绝不可信响应、错误码诚实映射
// （401/403/404/409/503）、客户端先验校验不发请求、写请求不自动重试。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_workbench_api.dart';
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

/// 一个刻意伪造的 MP3：ID3v2 头 + MPEG 帧。
Uint8List mp3Bytes() => Uint8List.fromList(const [
  0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, //
  0xFF, 0xFB, 0x90, 0x64, 0x01, 0x02,
]);

Map<String, Object?> profileJson({
  String aiId = 'ai1',
  int revision = 1,
  bool pending = false,
  Map<String, Object?> params = const {'speed': 1.0},
}) => {
  'aiId': aiId,
  'provider': 'minimax',
  'model': 'speech-01',
  'voiceId': 'v-100',
  'params': params,
  'revision': revision,
  'consentRef': 'consent-1',
  'activatedAt': '2026-01-01T00:00:00.000Z',
  if (pending) 'pendingRevision': revision + 1,
  if (pending) 'pendingParams': {'speed': 1.4},
};

Map<String, Object?> historyJson() => {
  'revisions': [
    {
      'revision': 1,
      'params': {'speed': 1.0},
      'createdAt': '2026-01-01T00:00:00.000Z',
    },
    {
      'revision': 2,
      'params': {'speed': 1.3},
      'createdAt': '2026-01-02T00:00:00.000Z',
    },
  ],
};

Map<String, Object?> consentJson({String aiId = 'ai1'}) => {
  'consentRef': 'consent-1',
  'aiId': aiId,
  'grantedBy': 'owner',
  'grantedAt': '2026-01-01T00:00:00.000Z',
  'scope': '本人或已授权声音；禁第三方、未成年人',
};

Map<String, Object?> consentsJson() => {
  'consents': [consentJson()],
};

Map<String, Object?> deleteJson() => {
  'deleted': true,
  'consents': [consentJson()],
};

Map<String, Object?> previewJson(
  Uint8List bytes, {
  int revision = 1,
  Object? size,
  String? sha,
  String? dataBase64,
  String mime = 'audio/mpeg',
}) => {
  'mime': mime,
  'size': size ?? bytes.length,
  'sha256': sha ?? sha256.convert(bytes).toString(),
  'dataBase64': dataBase64 ?? base64Encode(bytes),
  'durationMs': 1200,
  'revision': revision,
};

Map<String, Object?> sampleJson() => {'sampleId': 'sample-1'};

Map<String, Object?> voicesJson({bool withDefault = true}) => {
  'provider': 'doubao',
  'available': false,
  'reason': 'vendor_list_unavailable',
  'voices': [
    if (withDefault)
      {
        'provider': 'doubao',
        'model': 'seed-tts-2.0',
        'voiceId': 'speaker-local-1',
        'source': 'local-default',
      },
  ],
};

const _prefix = '/api/v1';

void main() {
  late HttpServer server;
  late HostConnection connection;
  late VoiceWorkbenchApi api;
  late List<_Req> requests;
  Map<String, Object?>? responseJson;
  String? responseText;
  late int status;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-token',
    );
    api = VoiceWorkbenchApi(connection);
    requests = <_Req>[];
    responseJson = null;
    responseText = null;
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
      final text = responseText ?? jsonEncode(responseJson);
      if (text.isNotEmpty) {
        request.response.headers.contentType = ContentType.json;
        request.response.write(text);
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  String path(String aiId, String suffix) =>
      '$_prefix/ai-profiles/$aiId/voice-profile$suffix';

  test(
    'createProfile posts the strict whitelist body and parses the profile',
    () async {
      responseJson = profileJson(pending: true);
      final profile = await api.createProfile(
        'ai1',
        provider: 'minimax',
        model: 'speech-01',
        voiceId: 'v-100',
        consentRef: 'consent-1',
        grantedBy: 'owner',
        params: const {'speed': 1.0},
      );
      expect(profile.aiId, 'ai1');
      expect(profile.revision, 1);
      expect(profile.pendingRevision, 2);
      expect(requests.length, 1);
      expect(requests.single.method, 'POST');
      expect(requests.single.path, path('ai1', ''));
      expect(requests.single.auth, 'Bearer fixture-token');
      expect(jsonDecode(requests.single.body), {
        'provider': 'minimax',
        'model': 'speech-01',
        'voiceId': 'v-100',
        'consentRef': 'consent-1',
        'grantedBy': 'owner',
        'params': {'speed': 1.0},
      });
    },
  );

  test(
    'createProfile omits empty params and validates labels locally',
    () async {
      responseJson = profileJson();
      await api.createProfile(
        'ai1',
        provider: 'minimax',
        model: 'speech-01',
        voiceId: 'v-100',
        consentRef: 'consent-1',
        grantedBy: 'owner',
      );
      final body = jsonDecode(requests.single.body) as Map<String, Object?>;
      expect(body.keys.toSet(), {
        'provider',
        'model',
        'voiceId',
        'consentRef',
        'grantedBy',
      });

      requests.clear();
      await expectLater(
        api.createProfile(
          'ai1',
          provider: ' padded ',
          model: 'speech-01',
          voiceId: 'v-100',
          consentRef: 'consent-1',
          grantedBy: 'owner',
        ),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        api.createProfile(
          'ai1',
          provider: 'minimax',
          model: 'speech-01',
          voiceId: 'v-100',
          consentRef: 'consent-1',
          grantedBy: 'owner',
          params: const {'speed': 2.5},
        ),
        throwsA(isA<FormatException>()),
      );
      expect(requests, isEmpty);
    },
  );

  test('readProfile parses strictly and rejects mismatched aiId', () async {
    responseJson = profileJson();
    final profile = await api.readProfile('ai1');
    expect(profile.provider, 'minimax');
    expect(requests.single.method, 'GET');
    expect(requests.single.path, path('ai1', ''));

    responseJson = profileJson(aiId: 'ai2');
    await expectLater(api.readProfile('ai1'), throwsA(isA<FormatException>()));

    responseJson = {...profileJson(), 'vendorKey': 'leak'};
    await expectLater(api.readProfile('ai1'), throwsA(isA<FormatException>()));

    await expectLater(
      api.readProfile('bad/id'),
      throwsA(isA<FormatException>()),
    );
  });

  test('readHistory parses revisions and rejects malformed payloads', () async {
    responseJson = historyJson();
    final history = await api.readHistory('ai1');
    expect(history.length, 2);
    expect(history[1].revision, 2);
    expect(history[1].params['speed'], 1.3);
    expect(requests.single.path, path('ai1', '/history'));

    for (final malformed in <Map<String, Object?>>[
      {},
      {'revisions': 'nope'},
      {
        'revisions': [
          {'revision': 0, 'params': {}, 'createdAt': '2026-01-01T00:00:00Z'},
        ],
      },
      {
        'revisions': [
          {
            'revision': 1,
            'params': {},
            'createdAt': '2026-01-01T00:00:00Z',
            'extra': true,
          },
        ],
      },
    ]) {
      responseJson = malformed;
      await expectLater(
        api.readHistory('ai1'),
        throwsA(isA<FormatException>()),
        reason: 'payload $malformed',
      );
    }
  });

  test('stageParams then applyParams send exact bodies in order', () async {
    responseJson = profileJson(pending: true);
    final staged = await api.stageParams('ai1', const {'speed': 1.4});
    expect(staged.pendingRevision, 2);
    responseJson = profileJson(revision: 2);
    final applied = await api.applyParams('ai1');
    expect(applied.revision, 2);

    expect(requests.length, 2);
    expect(requests[0].method, 'POST');
    expect(requests[0].path, path('ai1', '/params'));
    expect(jsonDecode(requests[0].body), {
      'params': {'speed': 1.4},
    });
    expect(requests[1].method, 'POST');
    expect(requests[1].path, path('ai1', '/apply'));
    expect(requests[1].body, isEmpty);

    // 越界/未知参数在本地就被拒绝，不发请求。
    requests.clear();
    for (final bad in <Map<String, Object?>>[
      {},
      {'speed': 0.4},
      {'pitch': 12.5},
      {'volume': -1},
      {'instruction': 'x' * 201},
      {'apiKey': 'leak'},
      {'emotion': ''},
    ]) {
      await expectLater(
        api.stageParams('ai1', bad),
        throwsA(isA<FormatException>()),
        reason: 'params $bad',
      );
    }
    expect(requests, isEmpty);
  });

  test('rollback sends a bounded revision and validates it locally', () async {
    responseJson = profileJson(pending: true);
    final rolled = await api.rollback('ai1', 1);
    expect(rolled.pendingRevision, 2);
    expect(requests.single.path, path('ai1', '/rollback'));
    expect(jsonDecode(requests.single.body), {'revision': 1});

    requests.clear();
    await expectLater(api.rollback('ai1', 0), throwsA(isA<FormatException>()));
    await expectLater(api.rollback('ai1', -3), throwsA(isA<FormatException>()));
    expect(requests, isEmpty);
  });

  test('readConsents parses records and rejects aiId mismatch', () async {
    responseJson = consentsJson();
    final consents = await api.readConsents('ai1');
    expect(consents.length, 1);
    expect(consents.single.consentRef, 'consent-1');
    expect(consents.single.scope, contains('禁第三方'));

    responseJson = {
      'consents': [consentJson(aiId: 'ai-other')],
    };
    await expectLater(api.readConsents('ai1'), throwsA(isA<FormatException>()));
  });

  test('deleteProfile parses the retained consents', () async {
    responseJson = deleteJson();
    final result = await api.deleteProfile('ai1');
    expect(result.deleted, isTrue);
    expect(result.consents.single.consentRef, 'consent-1');
    expect(requests.single.method, 'DELETE');
    expect(requests.single.path, path('ai1', ''));

    responseJson = {'deleted': false, 'consents': []};
    await expectLater(
      api.deleteProfile('ai1'),
      throwsA(isA<FormatException>()),
    );
  });

  test('importSample sends metadata only and validates locally', () async {
    responseJson = sampleJson();
    final sampleId = await api.importSample(
      'ai1',
      const VoiceSampleInput(
        durationSeconds: 20,
        sampleRateHz: 24000,
        channels: 1,
        consentRef: 'sample-consent',
        silenceRatio: 0.2,
        clippingRatio: 0.001,
        snrDb: 25,
      ),
    );
    expect(sampleId, 'sample-1');
    expect(requests.single.path, path('ai1', '/samples'));
    final body = jsonDecode(requests.single.body) as Map<String, Object?>;
    expect(body.keys.toSet(), {
      'durationSeconds',
      'sampleRateHz',
      'channels',
      'hasBgm',
      'hasReverb',
      'silenceRatio',
      'clippingRatio',
      'snrDb',
      'multiVoice',
      'consentRef',
    });
    expect(body.containsKey('dataBase64'), isFalse);
    expect(body.containsKey('audio'), isFalse);

    requests.clear();
    const invalid = <VoiceSampleInput>[
      VoiceSampleInput(
        durationSeconds: 5,
        sampleRateHz: 24000,
        channels: 1,
        consentRef: 'c',
      ),
      VoiceSampleInput(
        durationSeconds: 20,
        sampleRateHz: 24000,
        channels: 2,
        consentRef: 'c',
      ),
      VoiceSampleInput(
        durationSeconds: 20,
        sampleRateHz: 8000,
        channels: 1,
        consentRef: 'c',
      ),
      VoiceSampleInput(
        durationSeconds: 20,
        sampleRateHz: 24000,
        channels: 1,
        consentRef: 'c',
        hasBgm: true,
      ),
      VoiceSampleInput(
        durationSeconds: 20,
        sampleRateHz: 24000,
        channels: 1,
        consentRef: 'c',
        snrDb: 10,
      ),
      VoiceSampleInput(
        durationSeconds: 20,
        sampleRateHz: 24000,
        channels: 1,
        consentRef: '',
      ),
    ];
    for (final sample in invalid) {
      await expectLater(
        api.importSample('ai1', sample),
        throwsA(isA<FormatException>()),
      );
    }
    expect(requests, isEmpty);
  });

  test('preview sends current/pending and parses bounded bytes', () async {
    final bytes = mp3Bytes();
    responseJson = previewJson(bytes, revision: 1);
    final current = await api.preview('ai1', text: '你好，鲸鱼');
    expect(current.revision, 1);
    expect(current.mime, 'audio/mpeg');
    expect(current.size, bytes.length);
    expect(current.bytes, bytes);
    expect(current.sha256, sha256.convert(bytes).toString());
    expect(current.playableBytes, bytes);
    expect(requests.single.path, path('ai1', '/preview'));
    expect(jsonDecode(requests.single.body), {
      'text': '你好，鲸鱼',
      'revision': 'current',
    });

    responseJson = previewJson(bytes, revision: 2);
    final pending = await api.preview('ai1', text: '你好，鲸鱼', pending: true);
    expect(pending.revision, 2);
    expect(jsonDecode(requests[1].body), {
      'text': '你好，鲸鱼',
      'revision': 'pending',
    });

    // 文本先验校验：空/超长/控制字符不发请求。
    requests.clear();
    for (final text in <String>['', '   ', 'x' * 501, 'bad\u0000text']) {
      await expectLater(
        api.preview('ai1', text: text),
        throwsA(isA<FormatException>()),
      );
    }
    expect(requests, isEmpty);
  });

  test('preview rejects untrusted envelopes', () async {
    final bytes = mp3Bytes();
    final malformed = <Map<String, Object?>>[
      previewJson(bytes, size: bytes.length + 1),
      previewJson(bytes, sha: 'f' * 64),
      previewJson(bytes, dataBase64: base64Encode(bytes.sublist(1))),
      previewJson(bytes, mime: 'audio/ogg'),
      previewJson(bytes, revision: 0),
      {...previewJson(bytes), 'extra': true},
      {...previewJson(bytes), 'dataBase64': 'not-base64!'},
      previewJson(Uint8List.fromList(const [0x00, 0x01, 0x02])),
    ];
    for (final env in malformed) {
      responseJson = env;
      await expectLater(
        api.preview('ai1', text: 'hi'),
        throwsA(isA<FormatException>()),
        reason: 'envelope $env',
      );
    }
  });

  test('readAccountVoices parses the honest unavailable directory', () async {
    responseJson = voicesJson();
    final voices = await api.readAccountVoices();
    expect(voices.provider, 'doubao');
    expect(voices.available, isFalse);
    expect(voices.reason, 'vendor_list_unavailable');
    expect(voices.voices.single.voiceId, 'speaker-local-1');
    expect(voices.voices.single.source, 'local-default');

    responseJson = voicesJson(withDefault: false);
    expect((await api.readAccountVoices()).voices, isEmpty);

    for (final malformed in <Map<String, Object?>>[
      {'provider': 'doubao', 'available': false, 'reason': null, 'voices': []},
      {...voicesJson(), 'extra': true},
      {...voicesJson(), 'available': 'no'},
      {
        ...voicesJson(),
        'voices': [
          {'provider': 'doubao', 'model': 'm', 'voiceId': 'v'},
        ],
      },
    ]) {
      responseJson = malformed;
      await expectLater(
        api.readAccountVoices(),
        throwsA(isA<FormatException>()),
        reason: 'payload $malformed',
      );
    }
  });

  test('host error codes map to the same honest failure categories', () async {
    final cases = <(int, String, FailureCode)>[
      (401, 'unauthenticated', FailureCode.unauthenticated),
      (403, 'forbidden', FailureCode.forbidden),
      (404, 'not_found', FailureCode.notFound),
      (409, 'conflict', FailureCode.conflict),
      (409, 'conflict', FailureCode.conflict),
      (503, 'model_unavailable', FailureCode.modelUnavailable),
      (503, 'unavailable', FailureCode.unavailable),
      (400, 'invalid_argument', FailureCode.invalidArgument),
    ];
    for (final (code, wire, expected) in cases) {
      status = code;
      responseJson = {'error': wire};
      try {
        await api.applyParams('ai1');
        fail('expected HostRequestException for $code $wire');
      } on HostRequestException catch (error) {
        expect(error.failure.code, expected, reason: '$code $wire');
      }
    }
    // 写请求不自动重试：401 只发一次。
    requests.clear();
    status = 401;
    responseJson = {'error': 'unauthenticated'};
    await expectLater(
      api.applyParams('ai1'),
      throwsA(isA<HostRequestException>()),
    );
    expect(requests.length, 1);

    status = 500;
    responseText = '<html>proxy</html>';
    await expectLater(
      api.applyParams('ai1'),
      throwsA(isA<HostRequestException>()),
    );
  });

  test('oversized bounded responses are rejected before decoding', () async {
    status = 200;
    final huge = jsonEncode({...profileJson(), 'padding': 'x' * (64 * 1024)});
    responseText = huge;
    await expectLater(api.applyParams('ai1'), throwsA(isA<FormatException>()));
  });
}
