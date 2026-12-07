/// CR-09 礼物认证路由测试：真实 AccountsDomain、DbAuthenticator、Router/Pipeline
/// 与 SQLite；不启动 HTTP 服务，也不依赖 Lead 后续默认装配。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/gifts/gifts_migrations.dart';
import 'package:jingyu_host/src/creative/gifts/gifts_module.dart';
import 'package:jingyu_host/src/creative/gifts/gifts_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/image_generation_migration.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

void main() {
  const secret = 'gifts-routes-test-secret';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late Router router;
  late Pipeline pipeline;
  late String ownerId;
  late String recipientId;
  late String otherId;
  late String ownerAiId;
  late String otherAiId;
  late String ownerToken;
  late String recipientToken;
  late String otherToken;
  var nextGiftId = 0;

  Future<HostResponse> call(
    String method,
    String path, {
    String? token,
    Object? body,
    Map<String, String> query = const {},
    Pipeline? through,
  }) => (through ?? pipeline).handle(
    HostRequest(
      method: method,
      path: path,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
      body: body,
      query: query,
    ),
  );

  String path(String pattern, String id) =>
      pattern.replaceFirst('{giftId}', Uri.encodeComponent(id));

  Map<String, Object?> validBody({String? aiId}) => {
    'aiAccountId': aiId ?? ownerAiId,
    'kind': 'card',
    'payloadRef': 'generated-media-1',
    'title': '为你生成的生日卡',
  };

  Future<void> attachment(
    String id,
    String owner, {
    String kind = 'image',
    String mime = 'image/png',
  }) => db.execute(
    '''INSERT INTO attachments
    (id,owner_account_id,conversation_id,kind,mime,size,sha256,rel_path,
     width,height,duration_ms,extracted_text,extraction_status,created_at)
    VALUES(?,?,NULL,?,?,1,'test-sha',?,NULL,NULL,NULL,NULL,'complete',?)''',
    [id, owner, kind, mime, '$owner/$id', clock.now().toIso8601String()],
  );

  Future<void> completedGeneration(String aiId) => db.execute(
    '''INSERT INTO image_generations
    (id,owner_id,ai_profile_id,ai_account_id,request_id,request_payload,status,
     usage_day,provider_id,model,attachment_id,policy_category,created_at,
     completed_at)
    VALUES('generation-gifts',?,?,?,'request-gifts','sealed','completed',
     '2026-12-02','provider','image-model',?,NULL,?,?)''',
    [
      ownerId,
      'profile-$aiId',
      aiId,
      'generated-media-1',
      clock.now().toUtc().toIso8601String(),
      clock.now().toUtc().toIso8601String(),
    ],
  );

  Future<String> create({String? token, Map<String, Object?>? body}) async {
    final response = await call(
      'POST',
      Routes.gifts,
      token: token ?? ownerToken,
      body: body ?? validBody(),
    );
    expect(response.status, 200, reason: response.encodeBody());
    return ((response.json! as Map)['gift']! as Map)['id']! as String;
  }

  Future<void> approve(String id, {String? token}) async {
    final response = await call(
      'POST',
      path(Routes.giftApprove, id),
      token: token ?? ownerToken,
    );
    expect(response.status, 200, reason: response.encodeBody());
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('gifts-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        imageGenerationMigration,
        giftsMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 2));
    clock = FakeClock(DateTime.utc(2026, 12, 2, 1));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ownerId = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: secret,
    )).value.value;
    ownerToken = (await accounts.login(
      AccountId.parse(ownerId),
      secret,
      deviceName: 'owner device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    recipientId = (await ownerSession.accounts.createHuman(
      displayName: 'Recipient',
      password: secret,
    )).value.value;
    otherId = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: secret,
    )).value.value;
    ownerAiId = (await ownerSession.accounts.createAi(
      operator: AccountId.parse(ownerId),
      displayName: '小鲸',
    )).value.value;
    recipientToken = (await accounts.login(
      AccountId.parse(recipientId),
      secret,
      deviceName: 'recipient device',
    )).value.accessToken;
    otherToken = (await accounts.login(
      AccountId.parse(otherId),
      secret,
      deviceName: 'other device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAiId = (await otherSession.accounts.createAi(
      operator: AccountId.parse(otherId),
      displayName: '别的AI',
    )).value.value;
    await attachment('generated-media-1', ownerId);

    nextGiftId = 0;
    final service = GiftsService(
      database: db,
      cipher: cipher,
      clock: clock,
      newId: () => 'gift-route-${++nextGiftId}',
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    final authenticator = DbAuthenticator(accounts);
    final module = GiftsModule(
      service: service,
      authenticate: authenticator.call,
    );
    final services = HostServices();
    await module.configure(services);
    expect(services.get<GiftsService>(), same(service));
    router = Router();
    module.mount(router);
    pipeline = Pipeline(router: router, authenticate: authenticator.call);
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'HTTP approval keeps generated labels without claiming verified delivery',
    () async {
      final created = await call(
        'POST',
        Routes.gifts,
        token: ownerToken,
        body: validBody(),
      );
      expect(created.status, 200, reason: created.encodeBody());
      expect(created.json! as Map, containsPair('generated', true));
      expect(created.json! as Map, containsPair('generationVerified', false));
      expect(created.json! as Map, containsPair('deliveryVerified', false));
      expect(
        (created.json! as Map)['generatedLabel'] as String,
        contains('生成'),
      );
      final gift = (created.json! as Map)['gift']! as Map;
      expect(gift['status'], 'pendingApproval');
      expect(gift['approvalRequired'], isTrue);
      expect(gift['generated'], isTrue);
      expect(gift['generationVerified'], isFalse);
      expect(gift['deliveryVerified'], isFalse);
      expect(gift.containsKey('deliveredAt'), isFalse);
      final id = gift['id']! as String;

      final earlyTransfer = await call(
        'POST',
        path(Routes.giftTransfer, id),
        token: ownerToken,
        body: {'toAccountId': recipientId},
      );
      expect(earlyTransfer.status, 409);
      expect(
        (await call('GET', path(Routes.gift, id), token: otherToken)).status,
        404,
      );
      expect(
        (await call(
          'POST',
          path(Routes.giftApprove, id),
          token: otherToken,
        )).status,
        404,
      );

      await approve(id);
      final fetched = await call(
        'GET',
        path(Routes.gift, id),
        token: ownerToken,
      );
      expect(fetched.status, 200);
      expect(fetched.json! as Map, containsPair('generationVerified', false));
      expect(fetched.json! as Map, containsPair('deliveryVerified', false));
      final approved = (fetched.json! as Map)['gift']! as Map;
      expect(approved['status'], 'approved');
      expect(approved['approvedAt'], isNotNull);
      expect(approved.containsKey('deliveredAt'), isFalse);
      expect(approved['generated'], isTrue);
      expect(approved['generationVerified'], isFalse);
      expect(approved['deliveryVerified'], isFalse);
      final listed = await call('GET', Routes.gifts, token: ownerToken);
      expect(listed.status, 200);
      expect((listed.json! as Map)['generated'], isTrue);
      expect((listed.json! as Map)['generationVerified'], isFalse);
      expect((listed.json! as Map)['deliveryVerified'], isFalse);
      final listedGift =
          ((listed.json! as Map)['items']! as List).single as Map;
      expect(listedGift['id'], id);
      expect(listedGift['status'], 'approved');
      expect(listedGift['deliveryVerified'], isFalse);

      final raw = (await db.query('SELECT * FROM gifts WHERE id=?', [
        id,
      ])).single;
      expect(raw['title'] as String, isNot(contains('为你生成的生日卡')));
      expect(raw['status'], 'approved');
      expect(raw.containsKey('delivered_at'), isFalse);
      expect(
        await db.query(
          'SELECT version FROM schema_migrations WHERE version=808',
        ),
        hasLength(1),
      );
    },
  );

  test(
    'HTTP gift envelopes prove completed generation but not delivery',
    () async {
      await completedGeneration(ownerAiId);
      final id = await create();
      final pending = await db.query("SELECT status FROM gifts WHERE id='$id'");
      expect(pending.single['status'], 'pendingApproval');
      final approvedAt = await db.query(
        "SELECT approved_at FROM gifts WHERE id='$id'",
      );
      expect(approvedAt.single['approved_at'], isNull);

      final createdDetail = await call(
        'GET',
        path(Routes.gift, id),
        token: ownerToken,
      );
      final createdGift = (createdDetail.json! as Map)['gift']! as Map;
      expect((createdDetail.json! as Map)['generationVerified'], isTrue);
      expect((createdDetail.json! as Map)['deliveryVerified'], isFalse);
      expect(createdGift['generationVerified'], isTrue);
      expect(createdGift['deliveryVerified'], isFalse);
      expect(createdGift['status'], 'pendingApproval');
      expect(createdGift['approvalRequired'], isTrue);
      expect(createdGift.containsKey('deliveredAt'), isFalse);

      await approve(id);
      final listed = await call('GET', Routes.gifts, token: ownerToken);
      final listedJson = listed.json! as Map;
      expect(listedJson['generationVerified'], isTrue);
      expect(listedJson['deliveryVerified'], isFalse);
      final listedGift = (listedJson['items']! as List).single as Map;
      expect(listedGift['generationVerified'], isTrue);
      expect(listedGift['deliveryVerified'], isFalse);
      expect(listedGift['status'], 'approved');
      expect(listedGift.containsKey('deliveredAt'), isFalse);
    },
  );

  test(
    'anonymous and forged pipeline principals get 401 on gift routes',
    () async {
      final id = await create();
      for (final (method, route, body) in <(String, String, Object?)>[
        ('GET', Routes.gifts, null),
        ('POST', Routes.gifts, validBody()),
        ('GET', path(Routes.gift, id), null),
        ('POST', path(Routes.giftApprove, id), null),
        ('POST', path(Routes.giftReject, id), null),
        ('POST', path(Routes.giftTransfer, id), {'toAccountId': recipientId}),
        ('POST', path(Routes.giftAccept, id), null),
      ]) {
        expect(
          (await call(method, route, body: body)).status,
          401,
          reason: route,
        );
      }
      final ownerPrincipal = await DbAuthenticator(accounts).call(
        HostRequest(
          method: 'GET',
          path: Routes.gifts,
          headers: {'authorization': 'Bearer $ownerToken'},
        ),
      );
      final forged = Pipeline(
        router: router,
        authenticate: (_) async => ownerPrincipal,
      );
      expect(
        (await call(
          'GET',
          Routes.gifts,
          token: recipientToken,
          through: forged,
        )).status,
        401,
      );
      expect((await call('GET', Routes.gifts, through: forged)).status, 401);
    },
  );

  test(
    'HTTP rejects unknown, foreign and non-image payload attachments',
    () async {
      await attachment('other-image-1', otherId);
      await attachment(
        'owner-text-1',
        ownerId,
        kind: 'text',
        mime: 'text/plain',
      );
      await attachment(
        'owner-voice-1',
        ownerId,
        kind: 'voice',
        mime: 'audio/ogg',
      );
      await attachment(
        'owner-fake-image-1',
        ownerId,
        kind: 'image',
        mime: 'text/plain',
      );

      for (final payloadRef in [
        'missing-media-1',
        'other-image-1',
        'owner-text-1',
        'owner-voice-1',
        'owner-fake-image-1',
      ]) {
        final response = await call(
          'POST',
          Routes.gifts,
          token: ownerToken,
          body: {...validBody(), 'payloadRef': payloadRef},
        );
        expect(response.status, 400, reason: payloadRef);
      }
      expect(await db.query('SELECT id FROM gifts'), isEmpty);

      final id = await create();
      final stored = await db.query('SELECT id FROM gifts');
      expect(stored, hasLength(1));
      expect(stored.single['id'], id);
    },
  );

  test(
    'strict body query policy and ownership validation return 400 or 404',
    () async {
      final valid = validBody();
      final badBodies = <Object?>[
        null,
        [],
        {},
        {...valid, 'unknown': 1},
        {...valid, 'approvalRequired': false},
        {...valid, 'ownerAccountId': otherId},
        {...valid, 'kind': 'video'},
        {...valid, 'kind': 7},
        {...valid, 'payloadRef': 'bad/ref'},
        {...valid, 'title': ''},
        {...valid, 'title': 'x' * 101},
        {...valid, 'title': 7},
        {...valid, 'realPersonPortrait': true},
        {...valid, 'publicFigure': true},
        {...valid, 'minor': true},
        {...valid, 'impersonation': true},
        {...valid, 'realPersonPortrait': 'false'},
      ];
      for (final body in badBodies) {
        final response = await call(
          'POST',
          Routes.gifts,
          token: ownerToken,
          body: body,
        );
        expect(response.status, 400, reason: '$body');
      }
      for (final target in [otherId, otherAiId, 'missing']) {
        expect(
          (await call(
            'POST',
            Routes.gifts,
            token: ownerToken,
            body: validBody(aiId: target),
          )).status,
          404,
        );
      }
      expect(
        (await call(
          'GET',
          Routes.gifts,
          token: ownerToken,
          query: {'owner': otherId},
        )).status,
        400,
      );
      expect(
        (await call('GET', Routes.gifts, token: ownerToken, body: {})).status,
        400,
      );
      expect(await db.query('SELECT id FROM gifts'), isEmpty);

      final id = await create();
      for (final response in [
        await call(
          'POST',
          path(Routes.giftTransfer, id),
          token: ownerToken,
          body: const {},
        ),
        await call(
          'POST',
          path(Routes.giftTransfer, id),
          token: ownerToken,
          body: {'toAccountId': recipientId, 'actor': ownerId},
        ),
        await call(
          'POST',
          path(Routes.giftApprove, id),
          token: ownerToken,
          body: const {'approved': true},
        ),
        await call(
          'POST',
          path(Routes.giftAccept, id),
          token: recipientToken,
          query: const {'force': '1'},
        ),
        await call('GET', path(Routes.gift, 'bad%2Fid'), token: ownerToken),
      ]) {
        expect(response.status, 400, reason: response.encodeBody());
      }
    },
  );

  test('HTTP transfer remains invisible until the recipient accepts', () async {
    final id = await create();
    await approve(id);
    final transferred = await call(
      'POST',
      path(Routes.giftTransfer, id),
      token: ownerToken,
      body: {'toAccountId': recipientId},
    );
    expect(transferred.status, 200, reason: transferred.encodeBody());
    expect(
      ((transferred.json! as Map)['gift']! as Map)['status'],
      'transferPending',
    );
    expect(
      ((transferred.json! as Map)['gift']! as Map)['deliveryVerified'],
      isFalse,
    );
    expect(
      (await call('GET', path(Routes.gift, id), token: recipientToken)).status,
      404,
    );
    final before = await call('GET', Routes.gifts, token: recipientToken);
    expect((before.json! as Map)['items'], isEmpty);
    expect(
      (await call(
        'POST',
        path(Routes.giftAccept, id),
        token: otherToken,
      )).status,
      404,
    );
    final accepted = await call(
      'POST',
      path(Routes.giftAccept, id),
      token: recipientToken,
    );
    expect(accepted.status, 200, reason: accepted.encodeBody());
    expect(accepted.json! as Map, containsPair('generated', true));
    expect(accepted.json! as Map, containsPair('generationVerified', false));
    expect(accepted.json! as Map, containsPair('deliveryVerified', false));
    final acceptedGift = (accepted.json! as Map)['gift']! as Map;
    expect(acceptedGift['status'], 'transferAccepted');
    expect(acceptedGift['generationVerified'], isFalse);
    expect(acceptedGift['deliveryVerified'], isFalse);
    expect(
      (await call('GET', path(Routes.gift, id), token: recipientToken)).status,
      200,
    );
    final after = await call('GET', Routes.gifts, token: recipientToken);
    expect((((after.json! as Map)['items']! as List).single as Map)['id'], id);
  });

  test(
    'cross-owner gift actions are 404 and rejection stays unapproved',
    () async {
      final id = await create();
      expect(
        ((await call('GET', Routes.gifts, token: otherToken)).json!
            as Map)['items'],
        isEmpty,
      );
      for (final response in [
        await call('GET', path(Routes.gift, id), token: otherToken),
        await call('POST', path(Routes.giftApprove, id), token: otherToken),
        await call('POST', path(Routes.giftReject, id), token: otherToken),
        await call(
          'POST',
          path(Routes.giftTransfer, id),
          token: otherToken,
          body: {'toAccountId': recipientId},
        ),
      ]) {
        expect(response.status, 404);
      }
      final rejected = await call(
        'POST',
        path(Routes.giftReject, id),
        token: ownerToken,
      );
      expect(rejected.status, 200);
      final rejectedGift = (rejected.json! as Map)['gift']! as Map;
      expect(rejectedGift['status'], 'rejected');
      expect(rejectedGift['approvedAt'], isNull);
      expect(rejectedGift.containsKey('deliveredAt'), isFalse);
      expect(rejectedGift['generationVerified'], isFalse);
      expect(rejectedGift['deliveryVerified'], isFalse);
      expect(
        (await call(
          'POST',
          path(Routes.giftApprove, id),
          token: ownerToken,
        )).status,
        409,
      );
    },
  );
}
