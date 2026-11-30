// 群语音房 REST API 严格 DTO 与有界请求契约测试（不联网、不发声音）。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_room_api.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

class _Req {
  _Req(this.method, this.path, this.query, this.auth, this.body);

  final String method;
  final String path;
  final Map<String, String> query;
  final String? auth;
  final String body;
}

///  knowingly fake MP3（ID3 头），只用于 DTO 字节校验。
Uint8List mp3Bytes() => Uint8List.fromList(const [
  0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, //
  0xFF, 0xFB, 0x90, 0x64, 0x00, 0x01, 0x02, 0x03,
]);

Map<String, Object?> participantJson({
  String accountId = 'owner-1',
  String displayName = '群主',
  String joinedAt = '2026-11-30T12:00:00.000Z',
  bool muted = false,
}) => {
  'accountId': accountId,
  'displayName': displayName,
  'joinedAt': joinedAt,
  'muted': muted,
};

Map<String, Object?> statusJson({
  bool active = true,
  bool listenEnabled = false,
  List<Map<String, Object?>>? participants,
}) => {
  'active': active,
  'mode': 'push-to-talk',
  'listenEnabled': listenEnabled,
  'participants': participants ?? [participantJson()],
};

Map<String, Object?> candidateJson({
  String id = 'candidate-1',
  String status = 'pending',
  String createdAt = '2026-11-30T12:00:00.000Z',
  String speakerAccountId = 'member-1',
  String transcript = '大家好，我是小明',
}) => {
  'id': id,
  'status': status,
  'createdAt': createdAt,
  'speakerAccountId': speakerAccountId,
  'transcript': transcript,
};

Map<String, Object?> speechJson(Uint8List bytes, {int durationMs = 1200}) => {
  'mime': 'audio/mpeg',
  'size': bytes.length,
  'sha256': sha256.convert(bytes).toString(),
  'dataBase64': base64Encode(bytes),
  'durationMs': durationMs,
};

const _conversation = 'group-1';
const _roomPath = '/api/v1/conversations/group-1/voice-room';
const _candidatesPath = '$_roomPath/candidates';
const _promptPath = '$_roomPath/ai-prompt';

void main() {
  late HttpServer server;
  late HostConnection connection;
  late VoiceRoomApi api;
  late List<_Req> requests;
  Map<String, Object?>? responseJson;
  late int status;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-token',
    );
    api = VoiceRoomApi(connection);
    requests = <_Req>[];
    responseJson = null;
    status = 200;
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add(
        _Req(
          request.method,
          request.uri.path,
          request.uri.queryParameters,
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
    connection.client.close(force: true);
    await server.close(force: true);
  });

  group('readStatus', () {
    test('parses strict status with participants', () async {
      responseJson = statusJson(
        listenEnabled: true,
        participants: [
          participantJson(),
          participantJson(
            accountId: 'member-1',
            displayName: '成员',
            joinedAt: '2026-11-30T12:01:00.000Z',
          ),
        ],
      );
      final status = await api.readStatus(_conversation);
      expect(status.active, isTrue);
      expect(status.listenEnabled, isTrue);
      expect(status.participants.length, 2);
      expect(status.participants.first.accountId, 'owner-1');
      expect(status.participants.first.displayName, '群主');
      expect(status.participants.first.muted, isFalse);
      expect(
        status.participants.first.joinedAt,
        DateTime.parse('2026-11-30T12:00:00.000Z'),
      );
      expect(requests.single.method, 'GET');
      expect(requests.single.path, _roomPath);
      expect(requests.single.auth, 'Bearer fixture-token');
    });

    test('rejects unknown fields, wrong mode and wrong types', () async {
      for (final json in <Map<String, Object?>>[
        {...statusJson(), 'extra': 1},
        {...statusJson()..remove('active')},
        {...statusJson(), 'mode': 'full-duplex'},
        {...statusJson(), 'active': 'yes'},
        {...statusJson(), 'listenEnabled': 1},
        {...statusJson(), 'participants': 'nope'},
        {
          ...statusJson(),
          'participants': [
            {...participantJson(), 'extra': true},
          ],
        },
        {
          ...statusJson(),
          'participants': [
            {...participantJson(), 'accountId': 'bad id'},
          ],
        },
        {
          ...statusJson(),
          'participants': [participantJson(), participantJson()],
        },
      ]) {
        responseJson = json;
        await expectLater(
          api.readStatus(_conversation),
          throwsA(isA<FormatException>()),
          reason: 'json=$json',
        );
      }
    });

    test('maps HTTP failures to HostRequestException', () async {
      status = 404;
      responseJson = {'error': 'not_found'};
      await expectLater(
        api.readStatus(_conversation),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.notFound,
          ),
        ),
      );
      status = 401;
      responseJson = {'error': 'unauthenticated'};
      await expectLater(
        api.readStatus(_conversation),
        throwsA(isA<HostRequestException>()),
      );
      // 非法会话 id 在本地拒绝，不发请求。
      await expectLater(
        api.readStatus('bad/id'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('candidates', () {
    test('lists pending candidates with bounded pagination', () async {
      responseJson = {
        'items': [
          candidateJson(),
          candidateJson(id: 'candidate-2', transcript: '第二句'),
        ],
      };
      final items = await api.listCandidates(_conversation, limit: 5);
      expect(items.length, 2);
      expect(items.first.id, 'candidate-1');
      expect(items.first.status, 'pending');
      expect(items.first.transcript, '大家好，我是小明');
      expect(items.first.decidedBy, isNull);
      expect(requests.single.query, {'status': 'pending', 'limit': '5'});
      expect(requests.single.path, _candidatesPath);
    });

    test('listed candidates may be decided with audit-free metadata', () async {
      responseJson = {
        'items': [
          {
            ...candidateJson(status: 'confirmed'),
            'decidedBy': 'owner-1',
            'decidedAt': '2026-11-30T12:05:00.000Z',
          },
        ],
      };
      final items = await api.listCandidates(
        _conversation,
        status: 'confirmed',
        limit: 50,
      );
      expect(items.single.status, 'confirmed');
      expect(items.single.decidedBy, 'owner-1');
      expect(items.single.decidedAt, isNotNull);
    });

    test('local argument validation happens before any request', () async {
      for (final status in ['nope', 'PENDING', '']) {
        await expectLater(
          api.listCandidates(_conversation, status: status),
          throwsA(isA<FormatException>()),
        );
      }
      for (final limit in [0, 51, -1]) {
        await expectLater(
          api.listCandidates(_conversation, limit: limit),
          throwsA(isA<FormatException>()),
        );
      }
      expect(requests, isEmpty);
    });

    test('rejects malformed candidate payloads', () async {
      for (final item in <Map<String, Object?>>[
        {...candidateJson(), 'extra': 1},
        {...candidateJson()..remove('transcript')},
        {...candidateJson(), 'status': 'approved'},
        {...candidateJson(), 'transcript': ''},
        {...candidateJson(), 'transcript': 'x' * 2001},
        {...candidateJson(), 'speakerAccountId': 'bad id'},
        {...candidateJson(), 'decidedBy': 'owner-1'},
      ]) {
        responseJson = {
          'items': [item],
        };
        await expectLater(
          api.listCandidates(_conversation),
          throwsA(isA<FormatException>()),
          reason: 'item=$item',
        );
      }
      responseJson = {'items': 'nope'};
      await expectLater(
        api.listCandidates(_conversation),
        throwsA(isA<FormatException>()),
      );
    });

    test('decides one candidate with strict response echo', () async {
      responseJson = {'id': 'candidate-1', 'status': 'confirmed'};
      await api.decideCandidate(_conversation, 'candidate-1', confirm: true);
      expect(requests.single.method, 'POST');
      expect(
        requests.single.path,
        '$_candidatesPath/candidate-1',
      );
      expect(jsonDecode(requests.single.body), {'action': 'confirm'});

      responseJson = {'id': 'candidate-1', 'status': 'discarded'};
      await api.decideCandidate(_conversation, 'candidate-1', confirm: false);

      responseJson = {'id': 'other', 'status': 'confirmed'};
      await expectLater(
        api.decideCandidate(_conversation, 'candidate-1', confirm: true),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        api.decideCandidate(_conversation, 'bad id', confirm: true),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('listen toggle', () {
    test('owner toggles and echo is validated', () async {
      responseJson = {'listenEnabled': true};
      final enabled = await api.setListenEnabled(
        _conversation,
        enabled: true,
      );
      expect(enabled, isTrue);
      expect(requests.single.method, 'POST');
      expect(requests.single.path, _roomPath);
      expect(jsonDecode(requests.single.body), {'listenEnabled': true});

      responseJson = {'listenEnabled': true, 'extra': 1};
      await expectLater(
        api.setListenEnabled(_conversation, enabled: false),
        throwsA(isA<FormatException>()),
      );
      status = 403;
      responseJson = {'error': 'forbidden'};
      await expectLater(
        api.setListenEnabled(_conversation, enabled: false),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.forbidden,
          ),
        ),
      );
    });
  });

  group('ai prompt', () {
    test('returns transcript and bounded speech bytes', () async {
      final bytes = mp3Bytes();
      responseJson = {
        'transcript': '鲸鱼听见了。',
        'speech': speechJson(bytes),
      };
      final result = await api.promptAi(_conversation, text: '  介绍一下  ');
      expect(result.transcript, '鲸鱼听见了。');
      expect(result.speech.mime, 'audio/mpeg');
      expect(result.speech.bytes, orderedEquals(bytes));
      expect(result.speech.durationMs, 1200);
      expect(requests.single.path, _promptPath);
      expect(jsonDecode(requests.single.body), {'text': '介绍一下'});
    });

    test('local validation: bounded text, no control characters', () async {
      for (final text in ['', '   ', 'a' * 201, 'line\nbreak', 'nul\u0000char']) {
        await expectLater(
          api.promptAi(_conversation, text: text),
          throwsA(isA<FormatException>()),
          reason: 'text=$text',
        );
      }
      expect(requests, isEmpty);
    });

    test('rate limit and envelope errors are honest', () async {
      status = 429;
      responseJson = {'error': 'rate_limited'};
      await expectLater(
        api.promptAi(_conversation, text: '在吗'),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.rateLimited,
          ),
        ),
      );
      // 429 不是认证失败：不重放，只发一次请求。
      expect(requests.length, 1);

      status = 200;
      final bytes = mp3Bytes();
      responseJson = {
        'transcript': '好的',
        'speech': speechJson(bytes, durationMs: 0),
      };
      final ok = await api.promptAi(_conversation, text: '在吗');
      expect(ok.speech.durationMs, 0);

      for (final json in <Map<String, Object?>>[
        {'transcript': '好的'},
        {'transcript': '好的', 'speech': speechJson(bytes), 'extra': 1},
        {'transcript': '', 'speech': speechJson(bytes)},
        {
          'transcript': '好的',
          'speech': {...speechJson(bytes), 'mime': 'audio/ogg'},
        },
        {
          'transcript': '好的',
          'speech': {...speechJson(bytes), 'sha256': '0' * 64},
        },
      ]) {
        responseJson = json;
        await expectLater(
          api.promptAi(_conversation, text: '在吗'),
          throwsA(isA<FormatException>()),
          reason: 'json=$json',
        );
      }
    });
  });
}
