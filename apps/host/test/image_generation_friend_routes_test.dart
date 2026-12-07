/// AC-12 second slice: owner grant and delivery HTTP boundaries.
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/composition/generated_image_delivery.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/image_generation.dart';
import 'package:jingyu_host/src/models/image_generation_routes.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _owner = 'owner-1';
const _other = 'other-1';
const _aiAccount = 'ai-account-1';
const _friend = 'friend-1';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AiId ai;
  late Router router;
  late Pipeline pipeline;
  late List<Map<String, Object?>> deliveries;

  Future<ImageAttachmentStore> unusedAttachments() async {
    Future<Result<Map<String, Object?>>> unusedMap() async =>
        err(FailureCode.internal, 'unused');
    Future<Result<void>> unusedVoid() async =>
        err(FailureCode.internal, 'unused');
    return (
      initiateUpload:
          ({
            required String ownerAccountId,
            required String mime,
            required int size,
            required String kind,
          }) => unusedMap(),
      uploadChunk:
          ({
            required String ownerAccountId,
            required String uploadId,
            required int index,
            required List<int> bytes,
          }) => unusedMap(),
      completeUpload:
          ({
            required String ownerAccountId,
            required String uploadId,
            String? expectedSha256,
          }) => unusedMap(),
      abortUpload:
          ({required String ownerAccountId, required String uploadId}) =>
              unusedVoid(),
      deleteAttachment:
          ({required String ownerAccountId, required String attachmentId}) =>
              unusedVoid(),
      readImageBytes:
          ({
            required String ownerAccountId,
            required String attachmentId,
          }) async => err<({String mime, List<int> bytes})>(
            FailureCode.internal,
            'unused',
          ),
    );
  }

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    String token = 'owner',
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      body: body,
      headers: {'authorization': 'Bearer $token'},
    ),
  );

  Map<String, Object?> jsonOf(HostResponse response) =>
      response.json! as Map<String, Object?>;

  setUp(() async {
    deliveries = [];
    directory = await Directory.systemTemp.createTemp('image-grant-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...modelsMigrations,
        privateConversationMigration,
        aiIdentityMigration,
        bindingMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List.generate(32, (index) => index + 1));
    late final AiId registeredAi;
    await db.execute(
      "INSERT INTO account VALUES (?, 'Owner', 'human', 0, 0, 'h', 0, 0)",
      [_owner],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, 'Other', 'human', 0, 0, 'h', 0, 0)",
      [_other],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, 'Friend', 'human', 0, 0, 'h', 0, 0)",
      [_friend],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, 'AI', 'ai', 0, 0, NULL, 0, 0)",
      [_aiAccount],
    );
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      _aiAccount,
      _owner,
    ]);
    registeredAi = (await AiIdentityResolver.forOwner(
      ownerId: _owner,
      db: db,
    ).register(AccountId.parse(_aiAccount))).value.profileId;
    ai = registeredAi;

    Future<Result<void>> eligible(
      Tx tx, {
      required String ownerAccountId,
      required String aiAccountId,
      required String friendAccountId,
    }) async => friendAccountId == _friend
        ? const Ok(null)
        : err(FailureCode.forbidden, 'Not a friend');

    Future<Result<Map<String, Object?>>> deliver({
      required String ownerId,
      required String aiProfileId,
      required String generationId,
      required String friendAccountId,
      required String conversationId,
      required String clientMsgId,
    }) async {
      final call = {
        'ownerId': ownerId,
        'aiProfileId': aiProfileId,
        'generationId': generationId,
        'friendAccountId': friendAccountId,
        'conversationId': conversationId,
        'clientMsgId': clientMsgId,
      };
      deliveries.add(call);
      if (friendAccountId != _friend) {
        return err(FailureCode.forbidden, 'Grant unavailable');
      }
      if (ownerId != _owner) {
        return err(FailureCode.notFound, 'Generation not found');
      }
      return Ok({
        'duplicate': false,
        'message': {
          'messageId': 'message-1',
          'conversationId': conversationId,
          'senderId': _aiAccount,
          'kind': 'image',
          'body': {
            'attachmentId': 'attachment-copy-1',
            'generationId': generationId,
            'generated': true,
            'generatedLabel': '生成',
          },
        },
      });
    }

    router = Router();
    mountImageGenerationRoutes(
      router,
      db: db,
      cipher: cipher,
      urlGuard: UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]),
      clock: FakeClock(DateTime.utc(2026, 12, 7, 3)),
      attachments: await unusedAttachments(),
      friendEligibility: eligible,
      friendConversation:
          GeneratedImageDeliveryService.resolveFriendConversationInTransaction,
      delivery: deliver,
    );
    pipeline = Pipeline(
      router: router,
      authenticate: (request) async {
        final token = request.headers['authorization'];
        if (token == 'Bearer owner') {
          return const Principal(accountId: _owner, deviceId: 'device-1');
        }
        if (token == 'Bearer other') {
          return const Principal(accountId: _other, deviceId: 'device-2');
        }
        return null;
      },
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test('grant routes require auth and keep owner isolation', () async {
    final listPath = Routes.aiImageGenerationFriendGrants.replaceFirst(
      '{aiId}',
      ai.value,
    );
    expect((await call('GET', listPath, token: 'none')).status, 401);
    expect((await call('GET', listPath, token: 'other')).status, 404);
    final grantPath = Routes.aiImageGenerationFriendGrant
        .replaceFirst('{aiId}', ai.value)
        .replaceFirst('{accountId}', _friend);
    expect((await call('PUT', grantPath, token: 'other')).status, 404);
  });

  test('grant, list and revoke expose exact recorded fields', () async {
    final listPath = Routes.aiImageGenerationFriendGrants.replaceFirst(
      '{aiId}',
      ai.value,
    );
    final grantPath = Routes.aiImageGenerationFriendGrant
        .replaceFirst('{aiId}', ai.value)
        .replaceFirst('{accountId}', _friend);
    final empty = await call('GET', listPath);
    expect(empty.status, 200);
    expect(jsonOf(empty), {'grants': <Object?>[]});

    final granted = await call('PUT', grantPath);
    expect(granted.status, 200);
    expect(jsonOf(granted), {
      'ownerId': _owner,
      'aiProfileId': ai.value,
      'friendAccountId': _friend,
      'grantedBy': _owner,
      'grantedAt': '2026-12-07T03:00:00.000Z',
      'revokedBy': null,
      'revokedAt': null,
      'active': true,
    });

    final listed = await call('GET', listPath);
    expect((jsonOf(listed)['grants']! as List), hasLength(1));

    final conversationPath = Routes.aiImageGenerationFriendConversation
        .replaceFirst('{aiId}', ai.value)
        .replaceFirst('{accountId}', _friend);
    final opened = await call('POST', conversationPath);
    expect(opened.status, 200);
    expect(jsonOf(opened), {
      'conversationId': isNotEmpty,
      'kind': 'direct',
      'accountLow': _aiAccount,
      'accountHigh': _friend,
      'createdAt': '2026-12-07T03:00:00.000Z',
    });
    final reopened = await call('POST', conversationPath);
    expect(
      jsonOf(reopened)['conversationId'],
      jsonOf(opened)['conversationId'],
    );

    final revoked = await call('DELETE', grantPath);
    expect(revoked.status, 200);
    expect(jsonOf(revoked)['active'], isFalse);
    expect(jsonOf(revoked)['revokedBy'], _owner);
    expect(jsonOf(revoked)['revokedAt'], '2026-12-07T03:00:00.000Z');
    expect((await call('POST', conversationPath)).status, 403);

    expect(
      (await call('DELETE', grantPath)).status,
      200,
      reason: 'revocation is idempotent',
    );
  });

  test(
    'grant routes reject malformed ids, nonempty bodies and bad friends',
    () async {
      final listPath = Routes.aiImageGenerationFriendGrants.replaceFirst(
        '{aiId}',
        ai.value,
      );
      final grantPath = Routes.aiImageGenerationFriendGrant
          .replaceFirst('{aiId}', ai.value)
          .replaceFirst('{accountId}', 'bad%2Fid');
      expect((await call('PUT', grantPath)).status, 400);
      expect(
        (await call(
          'PUT',
          Routes.aiImageGenerationFriendGrant
              .replaceFirst('{aiId}', ai.value)
              .replaceFirst('{accountId}', 'not-a-friend'),
        )).status,
        403,
      );
      expect(
        (await call('PUT', grantPath, body: {'to_friends': true})).status,
        400,
      );
      expect(
        (await call('PUT', grantPath, body: {'unexpected': true})).status,
        400,
      );
      expect(
        (await call('GET', listPath, body: {'unexpected': true})).status,
        400,
      );
    },
  );

  test(
    'delivery route validates exact body and uses authenticated owner',
    () async {
      final grantPath = Routes.aiImageGenerationFriendGrant
          .replaceFirst('{aiId}', ai.value)
          .replaceFirst('{accountId}', _friend);
      await call('PUT', grantPath);
      final path = Routes.aiImageGenerationDelivery
          .replaceFirst('{aiId}', ai.value)
          .replaceFirst('{generationId}', 'generation-1');
      const body = {
        'friendAccountId': _friend,
        'conversationId': 'direct-1',
        'clientMsgId': 'delivery-1',
      };
      final sent = await call('POST', path, body: body);
      expect(sent.status, 200);
      expect(jsonOf(sent)['duplicate'], isFalse);
      expect((jsonOf(sent)['message']! as Map)['senderId'], _aiAccount);
      expect(deliveries.single, {
        'ownerId': _owner,
        'aiProfileId': ai.value,
        'generationId': 'generation-1',
        'friendAccountId': _friend,
        'conversationId': 'direct-1',
        'clientMsgId': 'delivery-1',
      });

      for (final invalid in <Object?>[
        null,
        {},
        {...body, 'unknown': true},
        {...body, 'conversationId': null},
        {...body, 'friendAccountId': 1},
      ]) {
        expect(
          (await call('POST', path, body: invalid)).status,
          400,
          reason: '$invalid',
        );
      }
      expect(
        (await call(
          'POST',
          path,
          body: {...body, 'friendAccountId': 'not-a-friend'},
        )).status,
        403,
      );
      expect(
        (await call(
          'POST',
          path,
          body: {...body, 'clientMsgId': 'x' * 65},
        )).status,
        400,
      );
      expect(
        (await call('POST', path, body: body, token: 'other')).status,
        404,
        reason: 'foreign owner cannot deliver another owner AI generation',
      );
    },
  );
}
