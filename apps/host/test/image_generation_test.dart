/// AC-12 M05 生图首片契约：真实 SQLite、附件库与受保护出站替身。
///
/// 本文件先固定默认开关、绑定门控、日上限、禁真人策略、成功入库、幂等
/// 与在途禁用回滚；它只覆盖宿主服务层，不宣称完整生图主链验收。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/image_generation.dart';
import 'package:jingyu_host/src/models/image_generation_migration.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/openai_image_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/usage_recorder.dart';
import 'package:test/test.dart';

ImageAttachmentStore attachmentStore(AttachmentService service) => (
  initiateUpload: service.initiateUpload,
  uploadChunk: service.uploadChunk,
  completeUpload: service.completeUpload,
  abortUpload: service.abortUpload,
  deleteAttachment: service.deleteAttachment,
  readImageBytes:
      ({required String ownerAccountId, required String attachmentId}) async =>
          (await service.readOwnImageContent(
            ownerAccountId: ownerAccountId,
            attachmentId: attachmentId,
          )).map((content) => (mime: content.mime, bytes: content.bytes)),
);

final class _RecorderStub implements UsageRecorder {
  const _RecorderStub();

  @override
  Future<Result<UsageReservation>> reserve(
    UsageAttemptContext context,
    List<UsageBound> bounds,
  ) async => throw StateError('reserve must not run on replay/conflict');

  @override
  Future<Result<UsageReservation>> claimDispatch(
    String requestId, {
    required int expectedRevision,
  }) async => throw StateError('claimDispatch must not run on replay/conflict');

  @override
  Future<Result<void>> applyReceipt(
    String requestId,
    UsageEvidence evidence,
  ) async => throw StateError('applyReceipt must not run on replay/conflict');

  @override
  Future<Result<void>> markUncertain(
    String requestId, {
    required String reason,
  }) async => throw StateError('markUncertain must not run on replay/conflict');

  @override
  Future<Result<void>> confirmNoCharge(
    String requestId, {
    required String reason,
    String? proofRef,
  }) async =>
      throw StateError('confirmNoCharge must not run on replay/conflict');
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AttachmentService attachments;
  late ProviderRegistry providers;
  late BindingMatrix bindings;
  late OpenAiCompatibleImageAdapter adapter;
  late ImageGenerationService service;
  late AiId ai;
  var calls = 0;
  final aiAccount = 'ai-account';
  const owner = 'owner';
  final clock = FakeClock(DateTime.utc(2026, 12, 6, 12));
  final guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);
  GuardedResponse response() => GuardedResponse(
    statusCode: 200,
    headers: {},
    body: utf8.encode(
      jsonEncode({
        'data': [
          {
            'b64_json': base64Encode([
              0x89,
              0x50,
              0x4e,
              0x47,
              0x0d,
              0x0a,
              0x1a,
              0x0a,
              ...List.filled(28, 0x11),
            ]),
            'mime_type': 'image/png',
          },
        ],
      }),
    ),
  );

  setUp(() async {
    calls = 0;
    directory = await Directory.systemTemp.createTemp('image-generation-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...modelsMigrations,
        ...usageMigrations,
        budgetTimezoneMigration,
        aiIdentityMigration,
        bindingMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List.generate(32, (index) => index + 1));
    await db.execute(
      "INSERT INTO account VALUES (?, 'Owner', 'human', 0, 0, 'hash', 0, 0)",
      [owner],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, 'AI', 'ai', 0, 0, NULL, 0, 0)",
      [aiAccount],
    );
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      aiAccount,
      owner,
    ]);
    ai = (await AiIdentityResolver.forOwner(
      ownerId: owner,
      db: db,
    ).register(AccountId.parse(aiAccount))).value.profileId;
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: clock,
    );
    providers = ProviderRegistry.forOwner(
      ownerId: owner,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
    );
    bindings = BindingMatrix.forOwner(owner, db);
    adapter = OpenAiCompatibleImageAdapter.withRequest((
      method,
      uri, {
      headers = const {},
      body,
    }) async {
      calls++;
      expect(method, 'POST');
      expect(uri.toString(), 'https://images.example/v1/images/generations');
      return Ok(response());
    });
    service = ImageGenerationService.forOwner(
      ownerId: owner,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      attachments: attachmentStore(attachments),
      adapter: adapter,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<void> bind() async {
    final provider = (await providers.create(
      name: 'images',
      baseUrl: 'https://images.example/v1',
      apiKey: 'fixture-key-1234',
      capabilities: {ProviderCapability.imageGen},
    )).value.id;
    await bindings.set(
      ai,
      ProviderCapability.imageGen,
      providerId: provider,
      model: 'image-model',
    );
  }

  Future<void> configureBudget({required int daily, int? imageLimit}) async {
    final result =
        await BudgetConfiguration.forOwner(
          ownerId: owner,
          db: db,
          clock: clock,
        ).configure(
          ai,
          UsageBudget(
            dailyTokens: daily,
            layerLimits: {
              for (final layer in BudgetLayer.values)
                layer: layer == BudgetLayer.b2DeepChat ? daily : 0,
            },
            capabilityLimits: {
              for (final capability in ProviderCapability.values)
                capability: capability == ProviderCapability.imageGen
                    ? imageLimit ?? daily
                    : 0,
            },
          ),
          offsetMinutes: 0,
        );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }

  test(
    'unbound defaults are conservative and hide the generate_image tool',
    () async {
      final result = await service.settings(ai);
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      expect(result.value.toJson(), {
        'owner_id': owner,
        'ai_profile_id': ai.value,
        'image_enabled': false,
        'on_user_request': true,
        'chat_unprompted': false,
        'diary_illustration': false,
        'moment_illustration': false,
        'sticker_generation': false,
        'selfie_share': false,
        'proactive_to_owner': false,
        'to_friends': false,
        'approval_required': true,
        'daily_cap': 5,
        'generate_image_visible': false,
      });
    },
  );

  test(
    'binding alone is not enough; explicit enable makes the tool visible',
    () async {
      await bind();
      final before = await service.settings(ai);
      expect(before.value.toJson()['generate_image_visible'], isFalse);

      final enabled = await service.updateSettings(ai, imageEnabled: true);
      expect(enabled.value.toJson()['image_enabled'], isTrue);
      expect(enabled.value.toJson()['generate_image_visible'], isTrue);
      expect(enabled.value.toJson()['to_friends'], isFalse);
      expect(enabled.value.toJson()['approval_required'], isTrue);

      // FR-59 defaults stay untouched while only the master switch changes.
      final persisted = await service.settings(ai);
      expect(persisted.value.toJson()['on_user_request'], isTrue);
      expect(persisted.value.toJson()['chat_unprompted'], isFalse);
      expect(persisted.value.toJson()['diary_illustration'], isFalse);
      expect(persisted.value.toJson()['moment_illustration'], isFalse);
      expect(persisted.value.toJson()['sticker_generation'], isFalse);
      expect(persisted.value.toJson()['selfie_share'], isFalse);
      expect(persisted.value.toJson()['proactive_to_owner'], isFalse);
      expect(persisted.value.toJson()['daily_cap'], 5);
    },
  );

  test(
    'clearing the image binding immediately disables and hides the tool',
    () async {
      await bind();
      expect(
        (await service.updateSettings(
          ai,
          imageEnabled: true,
        )).value.toJson()['generate_image_visible'],
        isTrue,
      );
      await bindings.clear(ai, ProviderCapability.imageGen);
      final after = await service.settings(ai);
      expect(after.value.toJson()['image_enabled'], isFalse);
      expect(after.value.toJson()['generate_image_visible'], isFalse);
    },
  );

  test(
    'persists adjustable switches and daily cap, but not hard-off fields',
    () async {
      await bind();
      final result = await service.updateSettings(
        ai,
        chatUnprompted: true,
        diaryIllustration: true,
        momentIllustration: true,
        stickerGeneration: true,
        selfieShare: true,
        proactiveToOwner: true,
        dailyCap: 2,
      );
      expect(result.value.toJson(), {
        ...{
          'owner_id': owner,
          'ai_profile_id': ai.value,
          'image_enabled': false,
          'on_user_request': true,
          'chat_unprompted': true,
          'diary_illustration': true,
          'moment_illustration': true,
          'sticker_generation': true,
          'selfie_share': true,
          'proactive_to_owner': true,
          'to_friends': false,
          'approval_required': true,
          'daily_cap': 2,
          'generate_image_visible': false,
        },
      });
      for (final cap in [-1, 1001]) {
        expect(
          (await service.updateSettings(ai, dailyCap: cap)).failureOrNull?.code,
          FailureCode.invalidArgument,
        );
      }
    },
  );

  test(
    'prompt policy rejects each forbidden category before any provider call',
    () async {
      await bind();
      await service.updateSettings(ai, imageEnabled: true);
      for (final (prompt, category) in [
        ('一张真实人物的肖像', 'realPerson'),
        ('公众人物的开会照片', 'publicFigure'),
        ('一个未成年人在学校', 'minor'),
        ('冒充邻居的照片', 'impersonation'),
      ]) {
        final result = await service.generate(
          ai,
          requestId: 'policy-$category',
          prompt: prompt,
        );
        expect(result.failureOrNull?.code, FailureCode.forbidden);
        expect(result.failureOrNull?.details['category'], category);
      }
      expect(calls, 0);
      expect(await db.query('SELECT * FROM image_generations'), isEmpty);
    },
  );

  test(
    'daily cap reserves in-flight work and failed generation is not counted',
    () async {
      await bind();
      await service.updateSettings(ai, imageEnabled: true, dailyCap: 1);
      final blocker = Completer<GuardedResponse>();
      final gated = OpenAiCompatibleImageAdapter.withRequest((
        method,
        uri, {
        headers = const {},
        body,
      }) async {
        calls++;
        await blocker.future;
        return Ok(response());
      });
      final gatedService = ImageGenerationService.forOwner(
        ownerId: owner,
        db: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        attachments: attachmentStore(attachments),
        adapter: gated,
      );
      final inFlight = gatedService.generate(
        ai,
        requestId: 'in-flight',
        prompt: 'safe blue whale',
      );
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      final second = await gatedService.generate(
        ai,
        requestId: 'blocked',
        prompt: 'safe blue whale',
      );
      expect(second.failureOrNull?.code, FailureCode.rateLimited);
      expect(second.failureOrNull?.details['dailyCap'], 1);

      // A transport failure must release the reservation; no silent retry.
      final failing = OpenAiCompatibleImageAdapter.withRequest((
        method,
        uri, {
        headers = const {},
        body,
      }) async {
        calls++;
        return err(FailureCode.modelUnavailable, 'provider unavailable');
      });
      final failingService = ImageGenerationService.forOwner(
        ownerId: owner,
        db: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        attachments: attachmentStore(attachments),
        adapter: failing,
      );
      blocker.complete(response());
      final first = await inFlight;
      expect(first.isOk, isTrue, reason: '${first.failureOrNull}');

      // Raise the cap by one so the next request can prove the failure path
      // released its reservation; the completed first image remains counted.
      await service.updateSettings(ai, dailyCap: 2);
      final failed = await failingService.generate(
        ai,
        requestId: 'failed',
        prompt: 'safe blue whale',
      );
      expect(failed.failureOrNull?.code, FailureCode.modelUnavailable);
      expect(
        (await db.query(
          "SELECT status FROM image_generations WHERE request_id='failed'",
        )).single['status'],
        'failed',
      );
      final next = await gatedService.generate(
        ai,
        requestId: 'after-failure',
        prompt: 'safe blue whale',
      );
      expect(next.isOk, isTrue, reason: '${next.failureOrNull}');
      expect(next.value.toJson()['status'], 'completed');
    },
  );

  test(
    'successful generation stores a labelled owner attachment and replays safely',
    () async {
      await bind();
      await service.updateSettings(ai, imageEnabled: true);
      final first = await service.generate(
        ai,
        requestId: 'same-request',
        prompt: 'safe blue whale',
        negativePrompt: 'no text',
        style: 'watercolor',
        aspectRatio: '16:9',
        seed: 7,
      );
      expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
      final view = first.value.toJson();
      expect(view['status'], 'completed');
      expect(view['generated'], isTrue);
      expect(view['generatedLabel'], '生成');
      expect(view['scene'], 'user_request');
      expect(view['providerId'], isNotEmpty);
      expect(view['model'], 'image-model');
      final attachmentId = view['attachmentId'] as String;
      final stored = await attachments.getAttachment(
        accountId: owner,
        attachmentId: attachmentId,
      );
      expect(stored.value['kind'], 'image');
      expect(stored.value['mime'], 'image/png');
      expect(stored.value['size'], 36);

      // Same request id + identical content replays the stored result; no
      // second provider call and no second usage effect.
      final replay = await service.generate(
        ai,
        requestId: 'same-request',
        prompt: 'safe blue whale',
        negativePrompt: 'no text',
        style: 'watercolor',
        aspectRatio: '16:9',
        seed: 7,
      );
      expect(replay.value.toJson()['id'], first.value.toJson()['id']);
      expect(calls, 1);

      // With a real usage recorder injected, the replay is digest-checked:
      // the same business request id with changed content is a conflict instead
      // of silently replaying the earlier result.
      final metered = ImageGenerationService.forOwner(
        ownerId: owner,
        db: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        attachments: attachmentStore(attachments),
        adapter: adapter,
        usageRecorder: const _RecorderStub(),
      );
      final conflict = await metered.generate(
        ai,
        requestId: 'same-request',
        prompt: 'different prompt must not replay another result',
      );
      expect(conflict.failureOrNull?.code, FailureCode.conflict);
      expect(conflict.failureOrNull?.message, 'Image request payload conflict');
      expect(calls, 1);

      // The canonical request is stored encrypted, never as searchable prompt text.
      final rows = await db.query(
        'SELECT request_payload FROM image_generations',
      );
      expect(rows, hasLength(1));
      final sealed = rows.single['request_payload']! as String;
      expect(sealed, isNot(contains('safe blue whale')));
      expect(
        cipher
            .decrypt(
              sealed,
              aad: 'image-generation:request:$owner:same-request',
            )
            .value,
        contains('safe blue whale'),
      );

      final reopened = await ImageGenerationService.forOwner(
        ownerId: owner,
        db: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        attachments: attachmentStore(attachments),
        adapter: adapter,
      ).settings(ai);
      expect(reopened.value.toJson()['image_enabled'], isTrue);
    },
  );

  test(
    'disabling while in flight prevents delivery and fails the reservation',
    () async {
      await bind();
      await service.updateSettings(ai, imageEnabled: true);
      final blocker = Completer<GuardedResponse>();
      final gated = OpenAiCompatibleImageAdapter.withRequest((
        method,
        uri, {
        headers = const {},
        body,
      }) async {
        calls++;
        await blocker.future;
        return Ok(response());
      });
      final gatedService = ImageGenerationService.forOwner(
        ownerId: owner,
        db: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        attachments: attachmentStore(attachments),
        adapter: gated,
      );
      final inFlight = gatedService.generate(
        ai,
        requestId: 'disable-midflight',
        prompt: 'safe blue whale',
      );
      await Future<void>.delayed(Duration.zero);
      await service.updateSettings(ai, imageEnabled: false);
      blocker.complete(response());
      final result = await inFlight;
      expect(result.failureOrNull?.code, FailureCode.conflict);
      expect(
        (await db.query(
          "SELECT status,attachment_id FROM image_generations "
          "WHERE request_id='disable-midflight'",
        )).single,
        {'status': 'failed', 'attachment_id': null},
      );
      expect((await attachments.listOwn(ownerAccountId: owner)).value, isEmpty);
    },
  );

  test(
    'post-reservation attachment exceptions fail and release the cap slot',
    () async {
      await bind();
      await service.updateSettings(ai, imageEnabled: true, dailyCap: 1);
      final real = attachmentStore(attachments);
      final throwingStore = (
        initiateUpload: real.initiateUpload,
        uploadChunk:
            ({
              required String ownerAccountId,
              required String uploadId,
              required int index,
              required List<int> bytes,
            }) => Future<Result<Map<String, Object?>>>.error(
              StateError('synthetic storage fault'),
            ),
        completeUpload: real.completeUpload,
        abortUpload: real.abortUpload,
        deleteAttachment: real.deleteAttachment,
        readImageBytes: real.readImageBytes,
      );
      final faultyService = ImageGenerationService.forOwner(
        ownerId: owner,
        db: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        attachments: throwingStore,
        adapter: adapter,
      );
      final failed = await faultyService.generate(
        ai,
        requestId: 'storage-exception',
        prompt: 'safe blue whale',
      );
      expect(failed.failureOrNull?.code, FailureCode.modelUnavailable);
      expect(
        (await db.query(
          "SELECT status FROM image_generations WHERE request_id='storage-exception'",
        )).single['status'],
        'failed',
      );
      final next = await service.generate(
        ai,
        requestId: 'after-storage-exception',
        prompt: 'safe blue whale',
      );
      expect(next.isOk, isTrue, reason: '${next.failureOrNull}');
    },
  );

  test('completed replay requires current AI ownership', () async {
    await bind();
    await service.updateSettings(ai, imageEnabled: true);
    final first = await service.generate(
      ai,
      requestId: 'revoked-replay',
      prompt: 'safe blue whale',
    );
    expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
    await db.execute('UPDATE account SET disabled=1 WHERE id=?', [aiAccount]);

    final replay = await service.generate(
      ai,
      requestId: 'revoked-replay',
      prompt: 'different prompt',
    );
    expect(replay.failureOrNull?.code, FailureCode.notFound);
    expect(
      (await service.getGeneration(ai, first.value.id)).failureOrNull?.code,
      FailureCode.notFound,
    );
    expect(calls, 1);
  });

  test(
    'AI revocation during provider flight prevents attachment delivery',
    () async {
      await bind();
      await service.updateSettings(ai, imageEnabled: true);
      final blocker = Completer<GuardedResponse>();
      final gated = OpenAiCompatibleImageAdapter.withRequest((
        method,
        uri, {
        headers = const {},
        body,
      }) async {
        calls++;
        await blocker.future;
        return Ok(response());
      });
      final gatedService = ImageGenerationService.forOwner(
        ownerId: owner,
        db: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        attachments: attachmentStore(attachments),
        adapter: gated,
      );
      final inFlight = gatedService.generate(
        ai,
        requestId: 'revoke-midflight',
        prompt: 'safe blue whale',
      );
      await Future<void>.delayed(Duration.zero);
      await db.execute('UPDATE account SET disabled=1 WHERE id=?', [aiAccount]);
      blocker.complete(response());
      final result = await inFlight;
      expect(result.failureOrNull?.code, FailureCode.notFound);
      expect(
        (await db.query(
          "SELECT status,attachment_id FROM image_generations "
          "WHERE request_id='revoke-midflight'",
        )).single,
        {'status': 'failed', 'attachment_id': null},
      );
      expect((await attachments.listOwn(ownerAccountId: owner)).value, isEmpty);
    },
  );

  test(
    'foreign AI and missing adapter fail closed without provider calls',
    () async {
      await db.execute(
        "INSERT INTO account VALUES ('foreign-owner', 'Other', 'human', 0, 0, 'h', 0, 0)",
      );
      await db.execute(
        "INSERT INTO account VALUES ('foreign-ai', 'Foreign AI', 'ai', 0, 0, NULL, 0, 0)",
      );
      await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
        'foreign-ai',
        'foreign-owner',
      ]);
      final foreign = (await AiIdentityResolver.forOwner(
        ownerId: 'foreign-owner',
        db: db,
      ).register(AccountId.parse('foreign-ai'))).value.profileId;
      final withoutAdapter = ImageGenerationService.forOwner(
        ownerId: owner,
        db: db,
        cipher: cipher,
        urlGuard: guard,
        clock: clock,
        attachments: attachmentStore(attachments),
      );
      await bind();
      await service.updateSettings(ai, imageEnabled: true);
      expect(
        (await service.generate(
          foreign,
          requestId: 'foreign',
          prompt: 'safe',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await withoutAdapter.generate(
          ai,
          requestId: 'no-adapter',
          prompt: 'safe',
        )).failureOrNull?.code,
        FailureCode.modelUnavailable,
      );
      expect(calls, 0);
    },
  );

  test('migration 508 installs the constrained scene column', () async {
    expect(imageGenerationSceneMigration.version, 508);
    expect(
      modelsMigrations.where((migration) => migration.version == 508),
      hasLength(1),
    );
    final columns = await db.query('PRAGMA table_info(image_generations)');
    final scene = columns.singleWhere((column) => column['name'] == 'scene');
    expect(scene['notnull'], 1);
    expect(scene['dflt_value'], "'user_request'");
  });

  test('every scene has its own begin gate and persisted wire name', () async {
    await bind();
    await service.updateSettings(
      ai,
      imageEnabled: true,
      onUserRequest: false,
      chatUnprompted: false,
      diaryIllustration: false,
      momentIllustration: false,
      stickerGeneration: false,
      selfieShare: false,
      proactiveToOwner: false,
      dailyCap: 100,
    );

    Future<void> setScene(ImageGenerationScene scene, bool enabled) async {
      late Future<Result<ImageGenerationSettings>> update;
      switch (scene) {
        case ImageGenerationScene.userRequest:
          update = service.updateSettings(ai, onUserRequest: enabled);
        case ImageGenerationScene.chatUnprompted:
          update = service.updateSettings(ai, chatUnprompted: enabled);
        case ImageGenerationScene.proactiveToOwner:
          update = service.updateSettings(ai, proactiveToOwner: enabled);
        case ImageGenerationScene.selfieShare:
          update = service.updateSettings(ai, selfieShare: enabled);
        case ImageGenerationScene.stickerGeneration:
          update = service.updateSettings(ai, stickerGeneration: enabled);
        case ImageGenerationScene.diaryIllustration:
          update = service.updateSettings(ai, diaryIllustration: enabled);
        case ImageGenerationScene.momentIllustration:
          update = service.updateSettings(ai, momentIllustration: enabled);
      }
      final result = await update;
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    }

    for (final scene in ImageGenerationScene.values) {
      final denied = await service.generate(
        ai,
        scene: scene,
        requestId: 'scene-denied-${scene.wireName}',
        prompt: 'safe blue whale',
      );
      expect(
        denied.failureOrNull?.code,
        FailureCode.notFound,
        reason: scene.wireName,
      );

      await setScene(scene, true);
      final settings = await service.settings(ai);
      expect(
        settings.value.generateImageVisible,
        scene == ImageGenerationScene.userRequest,
        reason: 'generate_image_visible 只能跟随用户请求开关',
      );
      final generated = await service.generate(
        ai,
        scene: scene,
        requestId: 'scene-ok-${scene.wireName}',
        prompt: 'safe blue whale',
      );
      expect(
        generated.isOk,
        isTrue,
        reason: '${scene.wireName}: ${generated.failureOrNull}',
      );
      expect(generated.value.scene, scene);
      expect(generated.value.toJson()['scene'], scene.wireName);
      await setScene(scene, false);
    }
    expect(calls, ImageGenerationScene.values.length);
  });

  test('the daily cap is shared across producer scenes', () async {
    await bind();
    await service.updateSettings(
      ai,
      imageEnabled: true,
      selfieShare: true,
      chatUnprompted: true,
      dailyCap: 1,
    );
    final first = await service.generate(
      ai,
      scene: ImageGenerationScene.selfieShare,
      requestId: 'scene-cap-selfie',
      prompt: 'safe blue whale',
    );
    expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
    final second = await service.generate(
      ai,
      scene: ImageGenerationScene.chatUnprompted,
      requestId: 'scene-cap-chat',
      prompt: 'safe blue whale',
    );
    expect(second.failureOrNull?.code, FailureCode.rateLimited);
    expect(second.failureOrNull?.details['dailyCap'], 1);
    expect(calls, 1);
  });

  test(
    'successful generation settles one imageGen unit in the B2 ledger',
    () async {
      await bind();
      await service.updateSettings(ai, imageEnabled: true, dailyCap: 5);
      await configureBudget(daily: 5);
      final generated = await service.generate(
        ai,
        requestId: 'budget-success',
        prompt: 'safe blue whale',
      );
      expect(generated.isOk, isTrue, reason: '${generated.failureOrNull}');
      final rows = await db.query(
        'SELECT layer,capability,input_tokens,output_tokens,total_tokens,'
        'source_usage_unknown FROM usage_ledger',
      );
      expect(rows, hasLength(1));
      expect(rows.single, {
        'layer': 'b2DeepChat',
        'capability': 'imageGen',
        'input_tokens': '0',
        'output_tokens': '1',
        'total_tokens': '1',
        'source_usage_unknown': 0,
      });
    },
  );

  test('configured daily budget hard-stops before provider fallback', () async {
    await bind();
    await service.updateSettings(ai, imageEnabled: true, dailyCap: 5);
    await configureBudget(daily: 1, imageLimit: 1);
    expect(
      (await service.generate(
        ai,
        requestId: 'budget-daily-1',
        prompt: 'safe blue whale',
      )).isOk,
      isTrue,
    );
    final denied = await service.generate(
      ai,
      requestId: 'budget-daily-2',
      prompt: 'safe blue whale',
    );
    expect(denied.failureOrNull?.code, FailureCode.budgetExhausted);
    expect(denied.failureOrNull?.details['scope'], 'daily');
    expect(
      calls,
      1,
      reason: 'budget hard stop must not fall back or call provider',
    );
    expect(
      (await db.query(
        "SELECT status FROM image_generations WHERE request_id='budget-daily-2'",
      )).single['status'],
      'failed',
      reason: 'reserved daily_cap slot is released on budget failure',
    );
  });

  test('configured capability budget hard-stops at its own limit', () async {
    await bind();
    await service.updateSettings(ai, imageEnabled: true, dailyCap: 5);
    await configureBudget(daily: 5, imageLimit: 1);
    expect(
      (await service.generate(
        ai,
        requestId: 'budget-cap-1',
        prompt: 'safe blue whale',
      )).isOk,
      isTrue,
    );
    final denied = await service.generate(
      ai,
      requestId: 'budget-cap-2',
      prompt: 'safe blue whale',
    );
    expect(denied.failureOrNull?.code, FailureCode.budgetExhausted);
    expect(denied.failureOrNull?.details['scope'], 'capability');
    expect(calls, 1);
    expect(await db.query('SELECT * FROM usage_ledger'), hasLength(1));
  });

  test(
    'completed request replay neither re-bills nor calls provider',
    () async {
      await bind();
      await service.updateSettings(ai, imageEnabled: true, dailyCap: 5);
      await configureBudget(daily: 5);
      final first = await service.generate(
        ai,
        requestId: 'budget-replay',
        prompt: 'safe blue whale',
      );
      final replay = await service.generate(
        ai,
        requestId: 'budget-replay',
        prompt: 'a different payload must still replay',
      );
      expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
      expect(replay.isOk, isTrue, reason: '${replay.failureOrNull}');
      expect(replay.value.id, first.value.id);
      expect(calls, 1);
      expect(
        await db.query('SELECT * FROM usage_ledger'),
        hasLength(1),
        reason: 'completed replay must not create a second usage row',
      );
      expect((await db.query('SELECT total_tokens FROM usage_ledger')).single, {
        'total_tokens': '1',
      });
    },
  );

  // Legacy path (no UsageRecorder injected): a post-send provider failure still
  // releases the pending row. The metered pre-send vs post-send split
  // (post-send marks usage uncertain and never deletes it) is covered in
  // usage_integration_core_test.dart.
  test('legacy provider failure releases pending budget and daily cap slots', () async {
    await bind();
    await service.updateSettings(ai, imageEnabled: true, dailyCap: 5);
    await configureBudget(daily: 5);
    var failedCalls = 0;
    final failing = OpenAiCompatibleImageAdapter.withRequest((
      method,
      uri, {
      headers = const {},
      body,
    }) async {
      failedCalls++;
      return err(FailureCode.modelUnavailable, 'provider unavailable');
    });
    final failingService = ImageGenerationService.forOwner(
      ownerId: owner,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      attachments: attachmentStore(attachments),
      adapter: failing,
    );
    final failed = await failingService.generate(
      ai,
      requestId: 'budget-provider-fail',
      prompt: 'safe blue whale',
    );
    expect(failed.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(failedCalls, 1);
    expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
    expect(
      (await db.query(
        "SELECT status FROM image_generations WHERE request_id='budget-provider-fail'",
      )).single['status'],
      'failed',
    );

    final retry = await service.generate(
      ai,
      requestId: 'budget-after-provider-fail',
      prompt: 'safe blue whale',
    );
    expect(retry.isOk, isTrue, reason: '${retry.failureOrNull}');
    expect(calls, 1);
    expect((await db.query('SELECT total_tokens FROM usage_ledger')).single, {
      'total_tokens': '1',
    });
  });

  test('disabling a producer scene in flight fails the reservation', () async {
    await bind();
    await service.updateSettings(
      ai,
      imageEnabled: true,
      onUserRequest: false,
      selfieShare: true,
    );
    final blocker = Completer<GuardedResponse>();
    final gated = OpenAiCompatibleImageAdapter.withRequest((
      method,
      uri, {
      headers = const {},
      body,
    }) async {
      calls++;
      await blocker.future;
      return Ok(response());
    });
    final gatedService = ImageGenerationService.forOwner(
      ownerId: owner,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      attachments: attachmentStore(attachments),
      adapter: gated,
    );
    final inFlight = gatedService.generate(
      ai,
      scene: ImageGenerationScene.selfieShare,
      requestId: 'scene-disable-midflight',
      prompt: 'safe blue whale',
    );
    await Future<void>.delayed(Duration.zero);
    expect(calls, 1);
    await service.updateSettings(ai, selfieShare: false);
    blocker.complete(response());
    final result = await inFlight;
    expect(result.failureOrNull?.code, FailureCode.conflict);
    expect(
      (await db.query(
        "SELECT status,attachment_id,scene FROM image_generations "
        "WHERE request_id='scene-disable-midflight'",
      )).single,
      {'status': 'failed', 'attachment_id': null, 'scene': 'selfie_share'},
    );
    expect((await attachments.listOwn(ownerAccountId: owner)).value, isEmpty);
  });
}
