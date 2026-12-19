/// R3/T4 host core integration: image generation wired to the neutral
/// `UsageRecorder` port (the only core path on the reservation route this
/// round; chat and agent stay on the legacy `UsageMeter` path).
///
/// The first group pins the caller-side lifecycle (reserve → claim → provider →
/// receipt/uncertain/no-charge, plus the `usageNotMeteredReason` safety net)
/// with an in-test recorder mirroring the frozen port contract. The second
/// group runs the real `usageRecorderOrNullFor` resolver against the real
/// ledger schema and legacy `usage_ledger` projection.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/life/proactive_timezone_migrations.dart';
import 'package:jingyu_host/src/composition/usage_recording.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/image_generation.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/openai_image_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_accounting_migrations.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/usage_recorder.dart';
import 'package:test/test.dart';

/// In-test [UsageRecorder] mirroring the frozen port contract closely enough to
/// pin caller behaviour: replay-first lookup, digest conflict, legacy
/// `usage_ledger` projection (image: 1 image = 1 compatibility token),
/// receipt/uncertain/no-charge and the lazy "not metered" answer.
final class _FakeRecorder implements UsageRecorder {
  _FakeRecorder(this.db, [List<String>? events]) : events = events ?? [];

  final Database db;
  late String ownerId;
  late String aiValue;
  int offsetMinutes = 0;

  final List<String> events;
  final List<UsageAttemptContext> contexts = [];
  final List<List<UsageBound>> bounds = [];
  final List<UsageEvidence> receipts = [];
  final Map<String, String> uncertain = {};
  final Map<String, String> noCharge = {};
  final Map<String, _Attempt> attempts = {};

  /// Scripted reserve denial (attempt recorded as no-charge, zero hold).
  Failure? denyReserve;

  /// Scripted claim denial after a successful reserve.
  bool denyClaim = false;

  /// Simulates the lazy recorder when no complete budget configuration exists.
  bool notMetered = false;

  /// Scripted receipt application failure after a provider success.
  bool failApplyReceipt = false;

  String _day(UsageAttemptContext context) =>
      DateTime.parse(context.startedAtUtc)
          .toUtc()
          .add(Duration(minutes: offsetMinutes))
          .toIso8601String()
          .substring(0, 10);

  String _legacyLayer(UsageAttemptContext context) =>
      context.origin == 'agent' ? 'agent' : context.budgetLayer;

  UsageAttemptContext _contextFor(String requestId) =>
      contexts.lastWhere((context) => context.requestId == requestId);

  Future<void> _ensurePending(UsageAttemptContext context) => db.execute(
    '''
INSERT OR IGNORE INTO usage_ledger(
 owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,source_usage_unknown
) VALUES(?,?,?,?,?,?,?,1)
''',
    [
      ownerId,
      aiValue,
      context.requestId,
      _day(context),
      offsetMinutes,
      _legacyLayer(context),
      context.capability,
    ],
  );

  @override
  Future<Result<UsageReservation>> reserve(
    UsageAttemptContext context,
    List<UsageBound> itemBounds,
  ) async {
    events.add('reserve:${context.requestId}');
    contexts.add(context);
    bounds.add(itemBounds);
    final existing = attempts[context.requestId];
    if (existing != null) {
      if (existing.digest != context.requestDigest) {
        events.add('conflict:${context.requestId}');
        return err(FailureCode.conflict, 'Request ID payload conflict');
      }
      events.add('replay:${context.requestId}');
      return Ok(
        UsageReservation(
          requestId: context.requestId,
          revision: existing.revision,
          acquired: false,
          state: existing.state,
          reason: 'replay',
        ),
      );
    }
    if (notMetered) {
      return Ok(
        UsageReservation(
          requestId: context.requestId,
          revision: 0,
          acquired: true,
          state: 'reserved',
          reason: usageNotMeteredReason,
        ),
      );
    }
    final denial = denyReserve;
    if (denial != null) {
      attempts[context.requestId] = _Attempt(
        digest: context.requestDigest,
        state: 'noCharge',
      );
      return Err(denial);
    }
    attempts[context.requestId] = _Attempt(
      digest: context.requestDigest,
      state: 'reserved',
    );
    await _ensurePending(context);
    return Ok(
      UsageReservation(
        requestId: context.requestId,
        revision: 1,
        acquired: true,
        state: 'reserved',
      ),
    );
  }

  @override
  Future<Result<UsageReservation>> claimDispatch(
    String requestId, {
    required int expectedRevision,
  }) async {
    events.add('claim:$requestId');
    final attempt = attempts[requestId];
    if (attempt == null ||
        attempt.state != 'reserved' ||
        attempt.revision != expectedRevision) {
      return Ok(
        UsageReservation(
          requestId: requestId,
          revision: attempt?.revision ?? expectedRevision,
          acquired: false,
          state: attempt?.state ?? 'noCharge',
          reason: 'replay',
        ),
      );
    }
    if (denyClaim) {
      attempt.state = 'noCharge';
      return Err(
        const Failure(FailureCode.unavailable, 'Dispatch claim denied'),
      );
    }
    events.add('claim-acquired:$requestId');
    return Ok(
      UsageReservation(
        requestId: requestId,
        revision: expectedRevision,
        acquired: true,
        state: 'reserved',
      ),
    );
  }

  @override
  Future<Result<void>> applyReceipt(
    String requestId,
    UsageEvidence evidence,
  ) async {
    events.add('receipt:$requestId');
    receipts.add(evidence);
    if (failApplyReceipt) {
      return err<void>(FailureCode.internal, 'Receipt apply failed');
    }
    final items = {
      for (final item in evidence.items) item.itemKey: item.actual,
    };
    final images = items['images'] ?? BigInt.zero;
    await db.execute(
      '''
UPDATE usage_ledger SET input_tokens='0',output_tokens=?,total_tokens=?,source_usage_unknown=0
WHERE owner_id=? AND ai_id=? AND request_id=?
''',
      [images.toString(), images.toString(), ownerId, aiValue, requestId],
    );
    final attempt = attempts[requestId];
    if (attempt != null) {
      attempt.state = 'settled';
      attempt.revision++;
    }
    return const Ok(null);
  }

  @override
  Future<Result<void>> markUncertain(
    String requestId, {
    required String reason,
  }) async {
    events.add('uncertain:$requestId');
    uncertain[requestId] = reason;
    final attempt = attempts[requestId];
    if (attempt != null) {
      attempt.state = 'pendingReview';
      attempt.revision++;
    }
    await _ensurePending(_contextFor(requestId));
    return const Ok(null);
  }

  @override
  Future<Result<void>> confirmNoCharge(
    String requestId, {
    required String reason,
    String? proofRef,
  }) async {
    events.add('noCharge:$requestId');
    noCharge[requestId] = reason;
    final attempt = attempts[requestId];
    if (attempt != null) {
      attempt.state = 'noCharge';
      attempt.revision++;
    }
    await db.execute(
      'DELETE FROM usage_ledger WHERE owner_id=? AND ai_id=? AND request_id=? AND source_usage_unknown=1',
      [ownerId, aiValue, requestId],
    );
    return const Ok(null);
  }
}

final class _Attempt {
  _Attempt({required this.digest, required this.state});
  final String digest;
  String state;
  int revision = 1;
}

ImageAttachmentStore _attachmentStore(AttachmentService service) => (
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

GuardedResponse _imageResponse() => GuardedResponse(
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

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AttachmentService attachments;
  late ProviderRegistry providers;
  late BindingMatrix bindings;
  late OpenAiCompatibleImageAdapter adapter;
  late ImageGenerationService service;
  late _FakeRecorder recorder;
  late AiId ai;
  var calls = 0;
  const owner = 'owner';
  final aiAccount = 'ai-account';
  final clock = FakeClock(DateTime.utc(2026, 12, 6, 12));
  final guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);
  final migrations = [
    ...allMigrations,
    ...accountsMigrations,
    ...messagesMigrations,
    ...modelsMigrations,
    ...usageMigrations,
    budgetTimezoneMigration,
    ownerAiTimeZoneMigration,
    usageAccountingMigration,
    aiIdentityMigration,
    bindingMigration,
  ];

  Future<void> configureBudget({
    int daily = 5,
    int? imageLimit,
    int layerLimit = 5,
  }) async {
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
                layer: layer == BudgetLayer.b2DeepChat ? layerLimit : 0,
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

  Future<void> bindAndEnable({int dailyCap = 5}) async {
    final provider = (await providers.create(
      name: 'images',
      baseUrl: 'https://images.example/v1',
      apiKey: 'test-key',
      capabilities: {ProviderCapability.imageGen},
    )).value.id;
    expect(
      (await bindings.set(
        ai,
        ProviderCapability.imageGen,
        providerId: provider,
        model: 'image-model',
      )).isOk,
      true,
    );
    expect(
      (await service.updateSettings(
        ai,
        imageEnabled: true,
        dailyCap: dailyCap,
      )).isOk,
      true,
    );
  }

  ImageGenerationService meteredService({
    OpenAiCompatibleImageAdapter? imageAdapter,
    ImageAttachmentStore? store,
  }) => ImageGenerationService.forOwner(
    ownerId: owner,
    db: db,
    cipher: cipher,
    urlGuard: guard,
    clock: clock,
    attachments: store ?? _attachmentStore(attachments),
    adapter: imageAdapter ?? adapter,
    usageRecorder: recorder,
  );

  setUp(() async {
    calls = 0;
    dir = await Directory.systemTemp.createTemp('usage-core-image-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: migrations,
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
      mediaDir: '${dir.path}/media',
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
      return Ok(_imageResponse());
    });
    recorder = _FakeRecorder(db)
      ..ownerId = owner
      ..aiValue = ai.value;
    service = meteredService();
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await dir.delete(recursive: true);
  });

  group('image generation with a usage recorder', () {
    test(
      'reserves one provider-capped image and settles on provider evidence',
      () async {
        await bindAndEnable();
        await configureBudget();
        final generated = await service.generate(
          ai,
          requestId: 'img-success',
          prompt: 'safe blue whale',
        );
        expect(generated.isOk, isTrue, reason: '${generated.failureOrNull}');
        final generationId = generated.value.id;
        expect(calls, 1);
        expect(recorder.events, [
          'reserve:$generationId',
          'claim:$generationId',
          'claim-acquired:$generationId',
          'receipt:$generationId',
        ]);
        expect(recorder.uncertain, isEmpty);
        expect(recorder.noCharge, isEmpty);

        final context = recorder.contexts.single;
        expect(context.requestId, generationId);
        expect(
          context.digestVersion,
          ImageGenerationService.imageDigestVersion,
        );
        expect(context.requestDigest, matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(
          context.requestDigest,
          ImageGenerationService.imageRequestDigest(
            generationId: generationId,
            request: ImageGenerationRequest(
              requestId: 'img-success',
              prompt: 'safe blue whale',
              negativePrompt: null,
              style: null,
              aspectRatio: null,
              seed: null,
            ),
            scene: ImageGenerationScene.userRequest,
            providerId: context.providerRef!,
            model: 'image-model',
          ),
        );
        expect(context.capability, 'imageGen');
        expect(context.budgetLayer, 'b2DeepChat');
        expect(context.origin, 'owner');
        expect(context.executor, 'host');
        expect(context.backend, 'cloud');
        expect(context.allowDegradedLayer, isTrue);
        expect(context.providerRef, isNotEmpty);
        expect(context.modelRef, 'image-model');

        final bound = recorder.bounds.single;
        expect(bound, hasLength(1));
        expect(bound.single.itemKey, 'images');
        expect(bound.single.metric, 'images');
        expect(bound.single.unit, 'image');
        expect(bound.single.maxQuantity, BigInt.one);
        expect(bound.single.proofKind, 'provider_cap');
        expect(bound.single.proofVersion, 't4-imagegen-1');

        final evidence = recorder.receipts.single;
        expect(evidence.finality, 'final');
        expect(evidence.evidenceSource, 'adapter');
        expect(evidence.eventId, 'image:generated');
        expect(evidence.items.single.itemKey, 'images');
        expect(evidence.items.single.metric, 'images');
        expect(evidence.items.single.unit, 'image');
        expect(evidence.items.single.actual, BigInt.one);
        expect(evidence.items.single.source, 'provider_receipt');
        expect(evidence.items.single.confidence, 'exact');
        expect(evidence.items.single.status, 'known');

        final row = (await db.query('SELECT * FROM usage_ledger')).single;
        expect(row['request_id'], generationId);
        expect(row['layer'], 'b2DeepChat');
        expect(row['capability'], 'imageGen');
        expect(row['input_tokens'], '0');
        expect(row['output_tokens'], '1');
        expect(row['total_tokens'], '1');
        expect(row['source_usage_unknown'], 0);
      },
    );

    test(
      'same request id replays only identical content; changed content conflicts',
      () async {
        await bindAndEnable();
        await configureBudget();
        final first = await service.generate(
          ai,
          requestId: 'img-replay',
          prompt: 'safe blue whale',
        );
        expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
        expect(
          recorder.events.where((event) => event.startsWith('reserve:')),
          hasLength(1),
        );

        final conflict = await service.generate(
          ai,
          requestId: 'img-replay',
          prompt: 'a different prompt',
        );
        expect(conflict.failureOrNull?.code, FailureCode.conflict);
        expect(
          conflict.failureOrNull?.message,
          'Image request payload conflict',
        );
        expect(calls, 1);
        expect(
          recorder.events.where((event) => event.startsWith('reserve:')),
          hasLength(1),
        );

        final replay = await service.generate(
          ai,
          requestId: 'img-replay',
          prompt: 'safe blue whale',
        );
        expect(replay.isOk, isTrue, reason: '${replay.failureOrNull}');
        expect(replay.value.id, first.value.id);
        expect(calls, 1);
        expect(
          recorder.events.where((event) => event.startsWith('reserve:')),
          hasLength(1),
        );
        expect(await db.query('SELECT * FROM usage_ledger'), hasLength(1));
      },
    );

    test(
      'attachment failure after provider evidence never releases the charge',
      () async {
        await bindAndEnable(dailyCap: 1);
        await configureBudget();
        final real = _attachmentStore(attachments);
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
        final faulty = meteredService(store: throwingStore);
        final failed = await faulty.generate(
          ai,
          requestId: 'img-storage-failure',
          prompt: 'safe blue whale',
        );
        expect(failed.failureOrNull?.code, FailureCode.modelUnavailable);
        expect(calls, 1);
        expect(recorder.receipts, hasLength(1));
        expect(recorder.uncertain, isEmpty);
        expect(recorder.noCharge, isEmpty);
        final generation = (await db.query(
          "SELECT status,attachment_id,id FROM image_generations WHERE request_id='img-storage-failure'",
        )).single;
        expect(generation['status'], 'failed');
        expect(generation['attachment_id'], isNull);
        final row = (await db.query('SELECT * FROM usage_ledger')).single;
        expect(row['request_id'], generation['id']);
        expect(row['source_usage_unknown'], 0);
        expect(row['total_tokens'], '1');
        // The failed generation's business daily-cap slot is released, so a new
        // request can still run even with dailyCap 1.
        final next = await service.generate(
          ai,
          requestId: 'img-after-storage-failure',
          prompt: 'safe blue whale',
        );
        expect(next.isOk, isTrue, reason: '${next.failureOrNull}');
      },
    );

    test(
      'disable mid-flight fails business delivery but keeps the settled charge',
      () async {
        await bindAndEnable();
        await configureBudget();
        final blocker = Completer<GuardedResponse>();
        final gated = OpenAiCompatibleImageAdapter.withRequest((
          method,
          uri, {
          headers = const {},
          body,
        }) async {
          calls++;
          await blocker.future;
          return Ok(_imageResponse());
        });
        final gatedService = meteredService(imageAdapter: gated);
        final inFlight = gatedService.generate(
          ai,
          requestId: 'img-disable-midflight',
          prompt: 'safe blue whale',
        );
        await Future<void>.delayed(Duration.zero);
        await service.updateSettings(ai, imageEnabled: false);
        blocker.complete(_imageResponse());
        final result = await inFlight;
        expect(result.failureOrNull?.code, FailureCode.conflict);
        expect(calls, 1);
        expect(recorder.receipts, hasLength(1));
        expect(recorder.uncertain, isEmpty);
        expect(recorder.noCharge, isEmpty);
        final generation = (await db.query(
          "SELECT status,attachment_id FROM image_generations WHERE request_id='img-disable-midflight'",
        )).single;
        expect(generation, {'status': 'failed', 'attachment_id': null});
        expect(
          (await attachments.listOwn(ownerAccountId: owner)).value,
          isEmpty,
        );
        final row = (await db.query('SELECT * FROM usage_ledger')).single;
        expect(row['source_usage_unknown'], 0);
        expect(row['total_tokens'], '1');
      },
    );

    test(
      'post-send provider failure marks usage uncertain and never deletes it',
      () async {
        await bindAndEnable(dailyCap: 1);
        await configureBudget();
        final failing = OpenAiCompatibleImageAdapter.withRequest((
          method,
          uri, {
          headers = const {},
          body,
        }) async {
          calls++;
          return err(FailureCode.modelUnavailable, 'provider unavailable');
        });
        final faulty = meteredService(imageAdapter: failing);
        final failed = await faulty.generate(
          ai,
          requestId: 'img-provider-failure',
          prompt: 'safe blue whale',
        );
        expect(failed.failureOrNull?.code, FailureCode.modelUnavailable);
        expect(calls, 1);
        expect(recorder.receipts, isEmpty);
        expect(recorder.uncertain.values.single, 'providerFailure');
        expect(recorder.noCharge, isEmpty);
        final failedRow = (await db.query(
          "SELECT status FROM image_generations WHERE request_id='img-provider-failure'",
        )).single;
        expect(failedRow['status'], 'failed');
        // A post-send unknown keeps the pending usage row (never deleted, never
        // zero-filled); the business daily-cap slot is released separately.
        final pending = (await db.query('SELECT * FROM usage_ledger')).single;
        expect(pending['source_usage_unknown'], 1);
        expect(pending['total_tokens'], isNull);
        final retry = await service.generate(
          ai,
          requestId: 'img-after-provider-failure',
          prompt: 'safe blue whale',
        );
        expect(retry.isOk, isTrue, reason: '${retry.failureOrNull}');
        expect(
          await db.query('SELECT * FROM usage_ledger'),
          hasLength(2),
          reason: 'the uncertain row must coexist with the later settled row',
        );
      },
    );

    test(
      'pre-send refusal creates no usage attempt and fails the business slot',
      () async {
        await bindAndEnable();
        await configureBudget();
        final withoutAdapter = ImageGenerationService.forOwner(
          ownerId: owner,
          db: db,
          cipher: cipher,
          urlGuard: guard,
          clock: clock,
          attachments: _attachmentStore(attachments),
          usageRecorder: recorder,
        );
        final result = await withoutAdapter.generate(
          ai,
          requestId: 'img-no-adapter',
          prompt: 'safe blue whale',
        );
        expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
        expect(calls, 0);
        expect(recorder.events, isEmpty);
        expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
        expect(
          (await db.query(
            "SELECT status FROM image_generations WHERE request_id='img-no-adapter'",
          )).single['status'],
          'failed',
        );
      },
    );

    test('budget refusal happens before the provider call', () async {
      await bindAndEnable();
      await configureBudget();
      recorder.denyReserve = const Failure(
        FailureCode.budgetExhausted,
        'Recorded daily or capability budget exhausted',
        details: {'scope': 'daily'},
      );
      final denied = await service.generate(
        ai,
        requestId: 'img-budget-denied',
        prompt: 'safe blue whale',
      );
      expect(denied.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(denied.failureOrNull?.details['scope'], 'daily');
      expect(calls, 0);
      expect(recorder.events, hasLength(1));
      expect(recorder.events.single, startsWith('reserve:'));
      expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
      expect(
        (await db.query(
          "SELECT status FROM image_generations WHERE request_id='img-budget-denied'",
        )).single['status'],
        'failed',
      );
    });

    test(
      'a refused dispatch claim releases the hold with no-charge proof',
      () async {
        await bindAndEnable();
        await configureBudget();
        recorder.denyClaim = true;
        final denied = await service.generate(
          ai,
          requestId: 'img-claim-denied',
          prompt: 'safe blue whale',
        );
        expect(denied.failureOrNull?.code, FailureCode.unavailable);
        expect(calls, 0);
        expect(recorder.events, [
          startsWith('reserve:'),
          startsWith('claim:'),
          startsWith('noCharge:'),
        ]);
        expect(recorder.noCharge.values.single, 'dispatchClaimRejected');
        expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
      },
    );

    test(
      'a not-metered reserve result falls back to the legacy unmetered path',
      () async {
        await bindAndEnable();
        await configureBudget();
        recorder.notMetered = true;
        final generated = await service.generate(
          ai,
          requestId: 'img-not-metered',
          prompt: 'safe blue whale',
        );
        expect(generated.isOk, isTrue, reason: '${generated.failureOrNull}');
        expect(generated.value.status, 'completed');
        expect(calls, 1);
        // Never an acquired reservation: reserve only, then no claim, receipt or
        // hold. The lazy recorder answers this way when no budget is configured.
        expect(recorder.events, [startsWith('reserve:')]);
        expect(recorder.receipts, isEmpty);
        expect(recorder.uncertain, isEmpty);
        expect(recorder.noCharge, isEmpty);
        expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
      },
    );

    test(
      'a receipt application failure freezes the attempt as uncertain',
      () async {
        await bindAndEnable();
        await configureBudget();
        recorder.failApplyReceipt = true;
        final failed = await service.generate(
          ai,
          requestId: 'img-receipt-failure',
          prompt: 'safe blue whale',
        );
        expect(failed.failureOrNull?.code, FailureCode.internal);
        expect(calls, 1);
        // Provider evidence existed but the receipt was rejected: the attempt
        // is explicitly frozen as uncertain before the business failure.
        expect(recorder.uncertain.values.single, 'receiptApplyFailed');
        expect(recorder.noCharge, isEmpty);
        expect(
          recorder.events,
          [
            startsWith('reserve:'),
            startsWith('claim:'),
            startsWith('claim-acquired:'),
            startsWith('receipt:'),
            startsWith('uncertain:'),
          ],
        );
        final generation = (await db.query(
          "SELECT status FROM image_generations WHERE request_id='img-receipt-failure'",
        )).single;
        expect(generation['status'], 'failed');
        final pending = (await db.query('SELECT * FROM usage_ledger')).single;
        expect(pending['source_usage_unknown'], 1);
        expect(pending['total_tokens'], isNull);
      },
    );
  });

  group('image generation with the real recorder factory', () {
    ImageGenerationService realService() => ImageGenerationService.forOwner(
      ownerId: owner,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      attachments: _attachmentStore(attachments),
      adapter: adapter,
      usageRecorderFor: ({required ownerId, required ai}) async =>
          usageRecorderOrNullFor(
            db: db,
            clock: clock,
            ownerId: ownerId,
            ai: ai,
          ),
    );

    test(
      'a configured AI reserves, settles and projects the compatibility row',
      () async {
        await bindAndEnable();
        await configureBudget();
        final service = realService();
        final generated = await service.generate(
          ai,
          requestId: 'real-img-1',
          prompt: 'safe blue whale',
        );
        expect(generated.isOk, isTrue, reason: '${generated.failureOrNull}');
        final generationId = generated.value.id;
        final attempts = await db.query('SELECT * FROM usage_attempts');
        expect(attempts, hasLength(1));
        expect(attempts.single['request_id'], generationId);
        expect(attempts.single['capability'], 'imageGen');
        expect(attempts.single['budget_layer'], 'b2DeepChat');
        expect(attempts.single['origin'], 'owner');
        expect(attempts.single['executor'], 'host');
        expect(attempts.single['backend'], 'cloud');
        expect(attempts.single['state'], 'settled');
        expect(attempts.single['dispatch_state'], 'finished');
        final row = (await db.query('SELECT * FROM usage_ledger')).single;
        expect(row['request_id'], generationId);
        expect(row['source_usage_unknown'], 0);
        expect(row['input_tokens'], '0');
        expect(row['output_tokens'], '1');
        expect(row['total_tokens'], '1');
        final items = await db.query('SELECT * FROM usage_items');
        expect(items, hasLength(1));
        expect(items.single['item_key'], 'images');
        expect(items.single['unit'], 'image');
        expect(items.single['actual'], '1');

        // Same id + changed content conflicts; identical content replays.
        final conflict = await service.generate(
          ai,
          requestId: 'real-img-1',
          prompt: 'different prompt',
        );
        expect(conflict.failureOrNull?.code, FailureCode.conflict);
        final replay = await service.generate(
          ai,
          requestId: 'real-img-1',
          prompt: 'safe blue whale',
        );
        expect(replay.isOk, isTrue, reason: '${replay.failureOrNull}');
        expect(replay.value.id, generationId);
        expect(await db.query('SELECT * FROM usage_attempts'), hasLength(1));
      },
    );

    test(
      'an unconfigured AI resolves to no recorder and keeps legacy behaviour',
      () async {
        await bindAndEnable();
        // No complete budget configuration: production composition resolves
        // `null`, so the service takes its legacy path (no attempt, no digest
        // conflict on replay, no provider enrichment beyond legacy).
        final service = realService();
        final first = await service.generate(
          ai,
          requestId: 'legacy-img-1',
          prompt: 'safe blue whale',
        );
        expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
        expect(calls, 1);
        expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
        expect(await db.query('SELECT * FROM usage_attempts'), isEmpty);

        // Legacy replay: the same request id with changed content returns the
        // stored completed generation without a provider call.
        final replay = await service.generate(
          ai,
          requestId: 'legacy-img-1',
          prompt: 'changed content still replays without a budget',
        );
        expect(replay.isOk, isTrue, reason: '${replay.failureOrNull}');
        expect(replay.value.id, first.value.id);
        expect(calls, 1);
        expect(await db.query('SELECT * FROM usage_attempts'), isEmpty);
      },
    );

    test(
      'a post-send provider failure leaves a pendingReview attempt and pending row',
      () async {
        await bindAndEnable();
        await configureBudget();
        final failing = OpenAiCompatibleImageAdapter.withRequest((
          method,
          uri, {
          headers = const {},
          body,
        }) async {
          calls++;
          return err(FailureCode.modelUnavailable, 'provider unavailable');
        });
        final service = ImageGenerationService.forOwner(
          ownerId: owner,
          db: db,
          cipher: cipher,
          urlGuard: guard,
          clock: clock,
          attachments: _attachmentStore(attachments),
          adapter: failing,
          usageRecorderFor: ({required ownerId, required ai}) async =>
              usageRecorderOrNullFor(
                db: db,
                clock: clock,
                ownerId: ownerId,
                ai: ai,
              ),
        );
        final failed = await service.generate(
          ai,
          requestId: 'real-img-fail',
          prompt: 'safe blue whale',
        );
        expect(failed.failureOrNull?.code, FailureCode.modelUnavailable);
        final attempt = (await db.query('SELECT * FROM usage_attempts')).single;
        expect(attempt['state'], 'pendingReview');
        final row = (await db.query('SELECT * FROM usage_ledger')).single;
        expect(row['source_usage_unknown'], 1);
        expect(row['total_tokens'], isNull);
        expect(
          (await db.query(
            "SELECT status FROM image_generations WHERE request_id='real-img-fail'",
          )).single['status'],
          'failed',
        );
      },
    );

    test(
      'capability token limit zero refuses; a positive limit does not cap images',
      () async {
        await bindAndEnable();
        await configureBudget(imageLimit: 0);
        final service = realService();
        final refused = await service.generate(
          ai,
          requestId: 'real-img-zero-cap',
          prompt: 'safe blue whale',
        );
        expect(refused.failureOrNull?.code, FailureCode.budgetExhausted);
        expect(calls, 0);
        expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
        final attempt = (await db.query('SELECT * FROM usage_attempts')).single;
        expect(attempt['state'], 'noCharge');
        expect(attempt['reason'], 'limitExceeded');

        // Image generations do not join the shared token pool this round: two
        // images succeed even when the capability token limit is 1.
        await configureBudget(imageLimit: 1);
        final first = await service.generate(
          ai,
          requestId: 'real-img-cap-1',
          prompt: 'safe blue whale',
        );
        expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
        final second = await service.generate(
          ai,
          requestId: 'real-img-cap-2',
          prompt: 'safe blue whale',
        );
        expect(second.isOk, isTrue, reason: '${second.failureOrNull}');
        expect(calls, 2);
      },
    );
  });
}
