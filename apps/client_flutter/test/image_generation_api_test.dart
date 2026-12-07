import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/image_generation_api.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

const _aiId = 'ai-profile-1';
const _ownerId = 'owner-1';
const _generationId = 'generation-1';
const _requestId = 'request-1';
const _createdAt = '2026-12-07T01:02:03.000Z';
const _completedAt = '2026-12-07T01:02:04.000Z';
const _friendId = 'friend-1';
const _conversationId = 'direct-1';
const _clientMsgId = 'delivery-1';
const _sentAt = '2026-12-07T02:03:04.000Z';

Map<String, Object?> _grantJson({bool revoked = false}) => <String, Object?>{
  'ownerId': _ownerId,
  'aiProfileId': _aiId,
  'friendAccountId': _friendId,
  'grantedBy': _ownerId,
  'grantedAt': _createdAt,
  'revokedBy': revoked ? _ownerId : null,
  'revokedAt': revoked ? _completedAt : null,
  'active': !revoked,
};

Map<String, Object?> _messageJson({
  String conversationId = _conversationId,
  String generationId = _generationId,
}) => <String, Object?>{
  'conversationId': conversationId,
  'seq': 7,
  'messageId': 'message-1',
  'senderId': 'ai-account-1',
  'kind': 'image',
  'body': {
    'attachmentId': 'attachment-ai-1',
    'generationId': generationId,
    'generated': true,
    'generatedLabel': '生成',
  },
  'sentAt': _sentAt,
};

Map<String, Object?> _deliveryJson({bool duplicate = false}) =>
    <String, Object?>{'duplicate': duplicate, 'message': _messageJson()};

Map<String, Object?> _settingsJson() => <String, Object?>{
  'owner_id': _ownerId,
  'ai_profile_id': _aiId,
  'image_enabled': true,
  'on_user_request': true,
  'chat_unprompted': false,
  'diary_illustration': false,
  'moment_illustration': true,
  'sticker_generation': false,
  'selfie_share': false,
  'proactive_to_owner': false,
  'to_friends': false,
  'approval_required': true,
  'daily_cap': 5,
  'generate_image_visible': true,
};

Map<String, Object?> _recordJson({
  String status = 'completed',
  String requestId = _requestId,
}) => <String, Object?>{
  'id': _generationId,
  'ownerId': _ownerId,
  'aiProfileId': _aiId,
  'requestId': requestId,
  'status': status,
  'scene': 'diary_illustration',
  'usageDay': '2026-12-07',
  'providerId': 'provider-1',
  'model': 'image-model-1',
  'attachmentId': status == 'completed' ? 'attachment-1' : null,
  'policyCategory': status == 'failed' ? 'realPerson' : null,
  'generated': status == 'completed',
  'generatedLabel': '生成',
  'createdAt': _createdAt,
  'completedAt': status == 'completed' ? _completedAt : null,
};

class _Request {
  const _Request(
    this.method,
    this.path,
    this.query,
    this.body,
    this.authorization,
  );

  final String method;
  final String path;
  final Map<String, String> query;
  final Map<String, Object?>? body;
  final String? authorization;
}

void main() {
  late HttpServer server;
  late HostConnection connection;
  late ImageGenerationApi api;
  late List<_Request> requests;
  late Map<String, Object?> responseJson;
  late int status;
  late int authenticationRenewals;
  Duration responseDelay = Duration.zero;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    requests = <_Request>[];
    responseJson = _settingsJson();
    status = 200;
    responseDelay = Duration.zero;
    authenticationRenewals = 0;
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-token',
      onUnauthorized: () async {
        authenticationRenewals++;
        return true;
      },
    );
    api = ImageGenerationApi(connection);
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add(
        _Request(
          request.method,
          request.uri.path,
          request.uri.queryParameters,
          raw.isEmpty ? null : (jsonDecode(raw) as Map).cast<String, Object?>(),
          request.headers.value(HttpHeaders.authorizationHeader),
        ),
      );
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(responseJson));
      await Future<void>.delayed(responseDelay);
      await request.response.close();
    });
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  group('settings', () {
    test('GET reads and strictly parses every host setting', () async {
      final settings = await api.settings(_aiId);

      expect(settings.ownerId, _ownerId);
      expect(settings.aiProfileId, _aiId);
      expect(settings.imageEnabled, isTrue);
      expect(settings.onUserRequest, isTrue);
      expect(settings.chatUnprompted, isFalse);
      expect(settings.diaryIllustration, isFalse);
      expect(settings.momentIllustration, isTrue);
      expect(settings.stickerGeneration, isFalse);
      expect(settings.selfieShare, isFalse);
      expect(settings.proactiveToOwner, isFalse);
      expect(settings.toFriends, isFalse);
      expect(settings.approvalRequired, isTrue);
      expect(settings.dailyCap, 5);
      expect(settings.generateImageVisible, isTrue);

      final request = requests.single;
      expect(request.method, 'GET');
      expect(
        request.path,
        Routes.aiImageGenerationSettings.replaceFirst('{aiId}', _aiId),
      );
      expect(request.query, isEmpty);
      expect(request.body, isNull);
      expect(request.authorization, 'Bearer fixture-token');
    });

    test(
      'rejects malformed or unsafe settings after exactly one GET',
      () async {
        final cases = <String, Map<String, Object?>>{
          'extra field': {..._settingsJson(), 'debug': 'secret'},
          'missing field': {..._settingsJson()}..remove('daily_cap'),
          'wrong bool type': {..._settingsJson(), 'image_enabled': 1},
          'friend sending escaped hard-off': {
            ..._settingsJson(),
            'to_friends': true,
          },
          'approval escaped hard-on': {
            ..._settingsJson(),
            'approval_required': false,
          },
          'wrong AI echo': {..._settingsJson(), 'ai_profile_id': 'ai-other'},
          'cap above host limit': {..._settingsJson(), 'daily_cap': 1001},
        };
        for (final entry in cases.entries) {
          requests.clear();
          responseJson = entry.value;
          await expectLater(
            api.settings(_aiId),
            throwsA(isA<FormatException>()),
            reason: entry.key,
          );
          expect(requests, hasLength(1), reason: entry.key);
        }
      },
    );

    test('validates the profile id before any request', () async {
      for (final bad in <String>['', 'bad id', 'bad/id', 'a' * 65, '中文']) {
        await expectLater(
          api.settings(bad),
          throwsA(isA<FormatException>()),
          reason: bad,
        );
      }
      expect(requests, isEmpty);
    });
  });

  group('updateSettings', () {
    test('PUT sends the exact writable fields and no hard fields', () async {
      responseJson = {
        ..._settingsJson(),
        'chat_unprompted': true,
        'diary_illustration': true,
        'moment_illustration': true,
        'sticker_generation': true,
        'selfie_share': true,
        'proactive_to_owner': true,
        'daily_cap': 9,
      };
      final settings = await api.updateSettings(
        _aiId,
        imageEnabled: true,
        onUserRequest: true,
        chatUnprompted: true,
        diaryIllustration: true,
        momentIllustration: true,
        stickerGeneration: true,
        selfieShare: true,
        proactiveToOwner: true,
        dailyCap: 9,
      );

      expect(settings.dailyCap, 9);
      expect(settings.selfieShare, isTrue);
      final request = requests.single;
      expect(request.method, 'PUT');
      expect(
        request.path,
        Routes.aiImageGenerationSettings.replaceFirst('{aiId}', _aiId),
      );
      expect(request.body, {
        'image_enabled': true,
        'on_user_request': true,
        'chat_unprompted': true,
        'diary_illustration': true,
        'moment_illustration': true,
        'sticker_generation': true,
        'selfie_share': true,
        'proactive_to_owner': true,
        'daily_cap': 9,
      });
      expect(request.body?.containsKey('to_friends'), isFalse);
      expect(request.body?.containsKey('approval_required'), isFalse);
    });

    test('partial update includes only explicitly supplied values', () async {
      responseJson = {
        ..._settingsJson(),
        'on_user_request': false,
        'generate_image_visible': false,
      };
      await api.updateSettings(_aiId, onUserRequest: false, dailyCap: 0);
      expect(requests.single.body, {'on_user_request': false, 'daily_cap': 0});
    });

    test('rejects empty updates and invalid caps before any request', () async {
      await expectLater(
        api.updateSettings(_aiId),
        throwsA(isA<FormatException>()),
      );
      for (final cap in <int>[-1, 1001]) {
        await expectLater(
          api.updateSettings(_aiId, dailyCap: cap),
          throwsA(isA<FormatException>()),
        );
      }
      expect(requests, isEmpty);
    });
  });

  group('generate', () {
    test('waits beyond the ordinary 15 second request timeout', () async {
      responseJson = _recordJson();
      responseDelay = const Duration(seconds: 16);
      final record = await api.generate(
        _aiId,
        requestId: _requestId,
        prompt: 'slow image',
      );
      expect(record.id, _generationId);
    }, timeout: const Timeout(Duration(seconds: 30)));

    test(
      'POST sends exact normalized fields and parses the full record',
      () async {
        responseJson = _recordJson();
        final record = await api.generate(
          _aiId,
          requestId: _requestId,
          prompt: '  moonlit garden  ',
          negativePrompt: '  blurry  ',
          style: '  ink  ',
          aspectRatio: '16:9',
          seed: 42,
        );

        expect(record.id, _generationId);
        expect(record.ownerId, _ownerId);
        expect(record.aiProfileId, _aiId);
        expect(record.requestId, _requestId);
        expect(record.status, 'completed');
        expect(record.scene, 'diary_illustration');
        expect(record.usageDay, '2026-12-07');
        expect(record.providerId, 'provider-1');
        expect(record.model, 'image-model-1');
        expect(record.attachmentId, 'attachment-1');
        expect(record.policyCategory, isNull);
        expect(record.generated, isTrue);
        expect(record.generatedLabel, '生成');
        expect(record.createdAt, DateTime.utc(2026, 12, 7, 1, 2, 3));
        expect(record.completedAt, DateTime.utc(2026, 12, 7, 1, 2, 4));

        final request = requests.single;
        expect(request.method, 'POST');
        expect(
          request.path,
          Routes.aiImageGenerations.replaceFirst('{aiId}', _aiId),
        );
        expect(request.body, {
          'requestId': _requestId,
          'prompt': 'moonlit garden',
          'negative_prompt': 'blurry',
          'style': 'ink',
          'aspect_ratio': '16:9',
          'seed': 42,
        });
      },
    );

    test('minimal POST omits every absent optional field', () async {
      responseJson = _recordJson();
      await api.generate(_aiId, requestId: _requestId, prompt: ' garden ');
      expect(requests.single.body, {
        'requestId': _requestId,
        'prompt': 'garden',
      });
    });

    test('validates all generation inputs before any request', () async {
      final cases = <String, Future<void> Function()>{
        'empty request id': () =>
            api.generate(_aiId, requestId: '', prompt: 'garden'),
        'long request id': () =>
            api.generate(_aiId, requestId: 'a' * 65, prompt: 'garden'),
        'untrimmed request id': () =>
            api.generate(_aiId, requestId: ' request-1 ', prompt: 'garden'),
        'control in request id': () =>
            api.generate(_aiId, requestId: 'request\n1', prompt: 'garden'),
        'blank prompt': () =>
            api.generate(_aiId, requestId: _requestId, prompt: '  '),
        'long prompt': () =>
            api.generate(_aiId, requestId: _requestId, prompt: 'a' * 4001),
        'blank negative prompt': () => api.generate(
          _aiId,
          requestId: _requestId,
          prompt: 'garden',
          negativePrompt: ' ',
        ),
        'long negative prompt': () => api.generate(
          _aiId,
          requestId: _requestId,
          prompt: 'garden',
          negativePrompt: 'a' * 4001,
        ),
        'blank style': () => api.generate(
          _aiId,
          requestId: _requestId,
          prompt: 'garden',
          style: ' ',
        ),
        'long style': () => api.generate(
          _aiId,
          requestId: _requestId,
          prompt: 'garden',
          style: 'a' * 101,
        ),
        'unknown aspect ratio': () => api.generate(
          _aiId,
          requestId: _requestId,
          prompt: 'garden',
          aspectRatio: '2:1',
        ),
        'negative seed': () => api.generate(
          _aiId,
          requestId: _requestId,
          prompt: 'garden',
          seed: -1,
        ),
        'seed overflow': () => api.generate(
          _aiId,
          requestId: _requestId,
          prompt: 'garden',
          seed: 2147483648,
        ),
      };
      for (final entry in cases.entries) {
        await expectLater(
          entry.value(),
          throwsA(isA<FormatException>()),
          reason: entry.key,
        );
      }
      expect(requests, isEmpty);
    });

    test('rejects malformed records without retrying generation', () async {
      final cases = <String, Map<String, Object?>>{
        'prompt echo': {..._recordJson(), 'prompt': 'private prompt'},
        'missing field': {..._recordJson()}..remove('model'),
        'missing scene': {..._recordJson()}..remove('scene'),
        'unknown scene': {..._recordJson(), 'scene': 'poster'},
        'wrong AI': {..._recordJson(), 'aiProfileId': 'ai-other'},
        'wrong request': {..._recordJson(), 'requestId': 'request-other'},
        'inconsistent generated flag': {
          ..._recordJson(status: 'failed'),
          'generated': true,
        },
        'completed without attachment': {
          ..._recordJson(),
          'attachmentId': null,
        },
        'unknown policy category': {
          ..._recordJson(),
          'policyCategory': 'unknown',
        },
        'non-UTC completion': {
          ..._recordJson(),
          'completedAt': '2026-12-07T01:02:04+08:00',
        },
        'missing generated label': {
          ..._recordJson(),
          'generatedLabel': 'photo',
        },
      };
      for (final entry in cases.entries) {
        requests.clear();
        responseJson = entry.value;
        await expectLater(
          api.generate(_aiId, requestId: _requestId, prompt: 'garden'),
          throwsA(isA<FormatException>()),
          reason: entry.key,
        );
        expect(requests, hasLength(1), reason: entry.key);
      }
    });

    test('401 does not renew authentication or replay generation', () async {
      status = 401;
      responseJson = {'error': 'unauthenticated'};
      await expectLater(
        api.generate(_aiId, requestId: _requestId, prompt: 'garden'),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.unauthenticated,
          ),
        ),
      );
      expect(requests, hasLength(1));
      expect(authenticationRenewals, 0);
    });
  });

  group('getGeneration', () {
    test('GET reads a failed record by its exact generation path', () async {
      responseJson = _recordJson(status: 'failed');
      final record = await api.getGeneration(_aiId, _generationId);

      expect(record.status, 'failed');
      expect(record.generated, isFalse);
      expect(record.attachmentId, isNull);
      expect(record.completedAt, isNull);
      expect(record.policyCategory, 'realPerson');
      expect(record.generatedLabel, '生成');
      final request = requests.single;
      expect(request.method, 'GET');
      expect(
        request.path,
        Routes.aiImageGeneration
            .replaceFirst('{aiId}', _aiId)
            .replaceFirst('{generationId}', _generationId),
      );
      expect(request.body, isNull);
    });

    test('validates profile and generation ids before any request', () async {
      await expectLater(
        api.getGeneration('bad id', _generationId),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        api.getGeneration(_aiId, 'bad/id'),
        throwsA(isA<FormatException>()),
      );
      expect(requests, isEmpty);
    });
  });

  group('generation attachment', () {
    final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y5q2gAAAABJRU5ErkJggg==',
    );

    test('GET reads bounded bytes and verifies declared digest', () async {
      responseJson = {
        'mime': 'image/png',
        'size': bytes.length,
        'sha256': crypto.sha256.convert(bytes).toString(),
        'dataBase64': base64Encode(bytes),
      };
      final image = await api.readGenerationAttachment(_aiId, _generationId);
      expect(image.bytes, bytes);
      expect(image.mime, 'image/png');
      expect(
        requests.single.path,
        '/api/v1/ai-profiles/$_aiId/image-generations/$_generationId/attachment',
      );
    });

    test('rejects a bad digest without retrying', () async {
      responseJson = {
        'mime': 'image/png',
        'size': bytes.length,
        'sha256': '0' * 64,
        'dataBase64': base64Encode(bytes),
      };
      await expectLater(
        api.readGenerationAttachment(_aiId, _generationId),
        throwsFormatException,
      );
      expect(requests, hasLength(1));
    });
  });

  group('friend grants', () {
    test('GET parses the grants envelope and typed active rows', () async {
      responseJson = {
        'grants': [_grantJson(), _grantJson(revoked: true)],
      };
      final grants = await api.listFriendGrants(_aiId);

      expect(grants, hasLength(2));
      expect(grants.first.ownerId, _ownerId);
      expect(grants.first.aiProfileId, _aiId);
      expect(grants.first.friendAccountId, _friendId);
      expect(grants.first.grantedBy, _ownerId);
      expect(grants.first.grantedAt, DateTime.utc(2026, 12, 7, 1, 2, 3));
      expect(grants.first.revokedBy, isNull);
      expect(grants.first.revokedAt, isNull);
      expect(grants.first.active, isTrue);
      expect(grants.last.revokedBy, _ownerId);
      expect(grants.last.revokedAt, DateTime.utc(2026, 12, 7, 1, 2, 4));
      expect(grants.last.active, isFalse);
      expect(() => grants.add(grants.first), throwsUnsupportedError);

      final request = requests.single;
      expect(request.method, 'GET');
      expect(
        request.path,
        Routes.aiImageGenerationFriendGrants.replaceFirst('{aiId}', _aiId),
      );
      expect(request.body, isNull);
      expect(request.query, isEmpty);
    });

    test('rejects malformed grant envelopes and rows after one GET', () async {
      final cases = <String, Map<String, Object?>>{
        'extra envelope field': {'grants': <Object?>[], 'debug': 'secret'},
        'missing grants': {'rows': <Object?>[]},
        'grants not a list': {'grants': <String, Object?>{}},
        'row is not an object': {
          'grants': ['row'],
        },
        'extra grant field': {
          'grants': [
            {..._grantJson(), 'note': 'private'},
          ],
        },
        'wrong AI': {
          'grants': [
            {..._grantJson(), 'aiProfileId': 'ai-other'},
          ],
        },
        'active conflicts with revokedAt': {
          'grants': [
            {..._grantJson(), 'active': false},
          ],
        },
        'revocation missing actor': {
          'grants': [
            {..._grantJson(revoked: true), 'revokedBy': null},
          ],
        },
        'invalid timestamp': {
          'grants': [
            {..._grantJson(), 'grantedAt': '2026-12-07 01:02:03'},
          ],
        },
      };
      for (final entry in cases.entries) {
        requests.clear();
        responseJson = entry.value;
        await expectLater(
          api.listFriendGrants(_aiId),
          throwsA(isA<FormatException>()),
          reason: entry.key,
        );
        expect(requests, hasLength(1), reason: entry.key);
      }
    });

    test(
      'PUT grants one friend with no request body and parses the grant',
      () async {
        responseJson = _grantJson();
        final grant = await api.grantFriend(_aiId, _friendId);

        expect(grant.active, isTrue);
        expect(grant.friendAccountId, _friendId);
        final request = requests.single;
        expect(request.method, 'PUT');
        expect(
          request.path,
          Routes.aiImageGenerationFriendGrant
              .replaceFirst('{aiId}', _aiId)
              .replaceFirst('{accountId}', _friendId),
        );
        expect(request.body, isNull);
        expect(request.query, isEmpty);
      },
    );

    test(
      'DELETE revokes one friend with no body and parses revocation',
      () async {
        responseJson = _grantJson(revoked: true);
        final grant = await api.revokeFriendGrant(_aiId, _friendId);

        expect(grant.active, isFalse);
        expect(grant.revokedBy, _ownerId);
        expect(grant.revokedAt, DateTime.utc(2026, 12, 7, 1, 2, 4));
        final request = requests.single;
        expect(request.method, 'DELETE');
        expect(
          request.path,
          Routes.aiImageGenerationFriendGrant
              .replaceFirst('{aiId}', _aiId)
              .replaceFirst('{accountId}', _friendId),
        );
        expect(request.body, isNull);
      },
    );

    test('grant mutations reject wrong echoes and invalid ids', () async {
      responseJson = {..._grantJson(), 'friendAccountId': 'friend-other'};
      await expectLater(
        api.grantFriend(_aiId, _friendId),
        throwsA(isA<FormatException>()),
      );
      expect(requests, hasLength(1));

      requests.clear();
      responseJson = _grantJson();
      await expectLater(
        api.listFriendGrants('bad id'),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        api.grantFriend(_aiId, 'bad/id'),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        api.revokeFriendGrant(_aiId, 'bad id'),
        throwsA(isA<FormatException>()),
      );
      expect(requests, isEmpty);
    });
  });

  group('friend conversation resolution', () {
    test(
      'POST resolves the exact canonical AI-friend direct conversation',
      () async {
        responseJson = {
          'conversationId': 'conversation-ai-friend',
          'kind': 'direct',
          'accountLow': 'ai-account-1',
          'accountHigh': _friendId,
          'createdAt': '2026-12-07T01:02:03.000Z',
        };
        final conversation = await api.openFriendConversation(_aiId, _friendId);
        expect(conversation.conversationId, 'conversation-ai-friend');
        expect(conversation.kind, 'direct');
        expect(conversation.accountLow, 'ai-account-1');
        expect(conversation.accountHigh, _friendId);
        expect(conversation.createdAt, DateTime.utc(2026, 12, 7, 1, 2, 3));
        final request = requests.single;
        expect(request.method, 'POST');
        expect(
          request.path,
          Routes.aiImageGenerationFriendConversation
              .replaceFirst('{aiId}', _aiId)
              .replaceFirst('{accountId}', _friendId),
        );
        expect(request.body, isNull);
      },
    );

    test('rejects a response that omits the requested friend', () async {
      responseJson = {
        'conversationId': 'conversation-ai-friend',
        'kind': 'direct',
        'accountLow': 'ai-account-1',
        'accountHigh': 'friend-other',
        'createdAt': '2026-12-07T01:02:03.000Z',
      };
      await expectLater(
        api.openFriendConversation(_aiId, _friendId),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('generated image delivery', () {
    test(
      'POST sends exact delivery fields and parses the canonical message',
      () async {
        responseJson = _deliveryJson();
        final result = await api.deliverGeneration(
          _aiId,
          _generationId,
          friendAccountId: _friendId,
          conversationId: _conversationId,
          clientMsgId: _clientMsgId,
        );

        expect(result.duplicate, isFalse);
        final message = result.message;
        expect(message.conversationId, _conversationId);
        expect(message.seq, 7);
        expect(message.messageId, 'message-1');
        expect(message.senderId, 'ai-account-1');
        expect(message.kind, MessageKind.image);
        expect(message.attachmentId, 'attachment-ai-1');
        expect(message.generationId, _generationId);
        expect(message.generated, isTrue);
        expect(message.generatedLabel, '生成');
        expect(message.sentAt, DateTime.utc(2026, 12, 7, 2, 3, 4));
        expect(() => message.body['generated'] = false, throwsUnsupportedError);

        final request = requests.single;
        expect(request.method, 'POST');
        expect(
          request.path,
          Routes.aiImageGenerationDelivery
              .replaceFirst('{aiId}', _aiId)
              .replaceFirst('{generationId}', _generationId),
        );
        expect(request.body, {
          'friendAccountId': _friendId,
          'conversationId': _conversationId,
          'clientMsgId': _clientMsgId,
        });
        expect(request.query, isEmpty);
      },
    );

    test(
      'accepts an idempotent duplicate response without changing it',
      () async {
        responseJson = _deliveryJson(duplicate: true);
        final result = await api.deliverGeneration(
          _aiId,
          _generationId,
          friendAccountId: _friendId,
          conversationId: _conversationId,
          clientMsgId: _clientMsgId,
        );
        expect(result.duplicate, isTrue);
        expect(result.message.messageId, 'message-1');
      },
    );

    test('validates delivery ids and clientMsgId before any request', () async {
      final cases = <Future<void> Function()>[
        () => api.deliverGeneration(
          'bad id',
          _generationId,
          friendAccountId: _friendId,
          conversationId: _conversationId,
          clientMsgId: _clientMsgId,
        ),
        () => api.deliverGeneration(
          _aiId,
          'bad/id',
          friendAccountId: _friendId,
          conversationId: _conversationId,
          clientMsgId: _clientMsgId,
        ),
        () => api.deliverGeneration(
          _aiId,
          _generationId,
          friendAccountId: 'bad/id',
          conversationId: _conversationId,
          clientMsgId: _clientMsgId,
        ),
        () => api.deliverGeneration(
          _aiId,
          _generationId,
          friendAccountId: _friendId,
          conversationId: 'bad id',
          clientMsgId: _clientMsgId,
        ),
        () => api.deliverGeneration(
          _aiId,
          _generationId,
          friendAccountId: _friendId,
          conversationId: _conversationId,
          clientMsgId: '',
        ),
        () => api.deliverGeneration(
          _aiId,
          _generationId,
          friendAccountId: _friendId,
          conversationId: _conversationId,
          clientMsgId: 'a' * 65,
        ),
      ];
      for (final call in cases) {
        await expectLater(call(), throwsA(isA<FormatException>()));
      }
      expect(requests, isEmpty);
    });

    test(
      'rejects malformed delivery responses after exactly one POST',
      () async {
        final cases = <String, Map<String, Object?>>{
          'extra response field': {..._deliveryJson(), 'debug': 'secret'},
          'duplicate wrong type': {..._deliveryJson(), 'duplicate': 0},
          'message missing': {'duplicate': false},
          'extra message field': {
            'duplicate': false,
            'message': {..._messageJson(), 'clientMsgId': _clientMsgId},
          },
          'wrong conversation': {
            'duplicate': false,
            'message': _messageJson(conversationId: 'direct-other'),
          },
          'wrong generation': {
            'duplicate': false,
            'message': _messageJson(generationId: 'generation-other'),
          },
          'wrong message kind': {
            'duplicate': false,
            'message': {..._messageJson(), 'kind': 'generated_image'},
          },
          'provenance missing': {
            'duplicate': false,
            'message': {
              ..._messageJson(),
              'body': {'attachmentId': 'attachment-ai-1'},
            },
          },
          'non-UTC sentAt': {
            'duplicate': false,
            'message': {
              ..._messageJson(),
              'sentAt': '2026-12-07T02:03:04+08:00',
            },
          },
        };
        for (final entry in cases.entries) {
          requests.clear();
          responseJson = entry.value;
          await expectLater(
            api.deliverGeneration(
              _aiId,
              _generationId,
              friendAccountId: _friendId,
              conversationId: _conversationId,
              clientMsgId: _clientMsgId,
            ),
            throwsA(isA<FormatException>()),
            reason: entry.key,
          );
          expect(requests, hasLength(1), reason: entry.key);
        }
      },
    );
  });

  group('mutation authentication failures', () {
    test('delivery grant and revoke never renew or replay on 401', () async {
      status = 401;
      responseJson = {'error': 'unauthenticated'};
      final calls = <Future<void> Function()>[
        () => api.deliverGeneration(
          _aiId,
          _generationId,
          friendAccountId: _friendId,
          conversationId: _conversationId,
          clientMsgId: _clientMsgId,
        ),
        () => api.grantFriend(_aiId, _friendId),
        () => api.revokeFriendGrant(_aiId, _friendId),
      ];
      for (final call in calls) {
        requests.clear();
        await expectLater(
          call(),
          throwsA(
            isA<HostRequestException>().having(
              (error) => error.failure.code,
              'code',
              FailureCode.unauthenticated,
            ),
          ),
        );
        expect(requests, hasLength(1));
      }
      expect(authenticationRenewals, 0);
    });
  });

  group('safe generation failures', () {
    test(
      'preserves category but no other provider or prompt details',
      () async {
        status = 403;
        responseJson = {
          'error': 'forbidden',
          'category': 'realPerson',
          'prompt': 'private prompt',
          'upstream': 'secret',
        };
        await expectLater(
          api.generate(_aiId, requestId: _requestId, prompt: 'garden'),
          throwsA(
            isA<HostRequestException>()
                .having(
                  (error) => error.failure.code,
                  'code',
                  FailureCode.forbidden,
                )
                .having((error) => error.failure.details, 'safe details', {
                  'category': 'realPerson',
                }),
          ),
        );
        expect(requests, hasLength(1));
      },
    );

    test('preserves dailyCap but no other diagnostic details', () async {
      status = 429;
      responseJson = {
        'error': 'rate_limited',
        'dailyCap': 5,
        'upstream': 'secret',
      };
      await expectLater(
        api.generate(_aiId, requestId: _requestId, prompt: 'garden'),
        throwsA(
          isA<HostRequestException>()
              .having(
                (error) => error.failure.code,
                'code',
                FailureCode.rateLimited,
              )
              .having((error) => error.failure.details, 'safe details', {
                'dailyCap': 5,
              }),
        ),
      );
      expect(requests, hasLength(1));
    });
  });
}
