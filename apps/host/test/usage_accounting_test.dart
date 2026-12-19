/// R3/T4 host ledger core tests (contract §9; authoritative gate semantics:
/// text/agent token pool only, media/native units independent, unprovable
/// bounds on token-joining attempts refuse before dispatch).
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/composition/usage_recording.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_accounting.dart';
import 'package:jingyu_host/src/models/usage_accounting_migrations.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/usage_recorder.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late String path;
  late SqliteDatabase db;
  late FakeClock clock;
  final ai = AiId.parse('profile');
  final migrations = [
    ...allMigrations,
    ...accountsMigrations,
    aiIdentityMigration,
    ...usageMigrations,
    budgetTimezoneMigration,
    usageAccountingMigration,
  ];

  Future<void> open() async {
    db = await SqliteDatabase.open(path, migrations: migrations);
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('usage-accounting-');
    path = '${dir.path}/db.sqlite';
    clock = FakeClock(DateTime.utc(2026, 11, 13, 15, 59));
    await open();
    for (final owner in ['alice', 'bob']) {
      await db.execute(
        "INSERT INTO account VALUES (?, ?, 'human', 0, 0, 'hash', 0, 0)",
        [owner, owner],
      );
    }
    await db.execute(
      "INSERT INTO account VALUES ('principal', 'AI', 'ai', 0, 0, NULL, 0, 0)",
    );
    await db.execute("INSERT INTO ai_operator VALUES ('principal', 'alice')");
    await db.execute("INSERT INTO ai_profile VALUES ('profile', 'principal')");
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  UsageAccounting service({String owner = 'alice', AiId? aiId}) =>
      UsageAccounting.forOwner(
        ownerId: owner,
        ai: aiId ?? ai,
        db: db,
        clock: clock,
      );

  UsageBudget budget({
    int daily = 100,
    Map<BudgetLayer, int>? layers,
    Map<ProviderCapability, int>? capabilities,
  }) => UsageBudget(
    dailyTokens: daily,
    layerLimits: {
      for (final layer in BudgetLayer.values) layer: layers?[layer] ?? 0,
    },
    capabilityLimits: {
      for (final cap in ProviderCapability.values) cap: capabilities?[cap] ?? 0,
    },
  );

  Future<void> configure({
    int daily = 100,
    Map<BudgetLayer, int>? layers,
    Map<ProviderCapability, int>? capabilities,
    int offset = 480,
  }) async {
    final configured = await BudgetConfiguration.forOwner(
      ownerId: 'alice',
      db: db,
      clock: clock,
    ).configure(
      ai,
      budget(daily: daily, layers: layers, capabilities: capabilities),
      offsetMinutes: offset,
    );
    expect(configured.isOk, isTrue, reason: '${configured.failureOrNull}');
  }

  UsageAttemptContext context(
    String requestId, {
    String capability = 'chat',
    String layer = 'b2DeepChat',
    String origin = 'owner',
    String digest = 'digest',
    String executor = 'host',
    String backend = 'cloud',
    String? taskId,
    String? rootTaskId,
    String? stepId,
    int? attemptNo,
    bool allowDegradedLayer = false,
    DateTime? startedAt,
  }) => UsageAttemptContext(
    requestId: requestId,
    requestDigest: digest,
    digestVersion: 'digest-v1',
    capability: capability,
    budgetLayer: layer,
    origin: origin,
    executor: executor,
    backend: backend,
    startedAtUtc: (startedAt ?? clock.now()).toUtc().toIso8601String(),
    taskId: taskId,
    rootTaskId: rootTaskId,
    stepId: stepId,
    attemptNo: attemptNo,
    allowDegradedLayer: allowDegradedLayer,
  );

  UsageBound tokenBound(
    String key,
    BigInt? max, {
    String proofKind = 'provider_cap',
    String proofVersion = 'proof-v1',
  }) => UsageBound(
    itemKey: key,
    metric: 'tokens',
    unit: 'token',
    maxQuantity: max,
    proofKind: proofKind,
    proofVersion: proofVersion,
  );

  UsageBound nativeBound(
    String itemKey,
    String metric,
    String unit,
    BigInt? max, {
    String proofKind = 'provider_cap',
    String proofVersion = 'native-v1',
  }) => UsageBound(
    itemKey: itemKey,
    metric: metric,
    unit: unit,
    maxQuantity: max,
    proofKind: proofKind,
    proofVersion: proofVersion,
  );

  /// Legacy text bounds had no provable token bound; the new contract refuses
  /// such attempts before dispatch with `boundUnavailable`.
  List<UsageBound> unboundedChatBounds() => [
    tokenBound('input_tokens', null, proofKind: 'unbounded', proofVersion: 't4-text-unbounded-v1'),
    tokenBound('output_tokens', null, proofKind: 'unbounded', proofVersion: 't4-text-unbounded-v1'),
    tokenBound('total_tokens', null, proofKind: 'unbounded', proofVersion: 't4-text-unbounded-v1'),
  ];

  List<UsageBound> chatBounds(int maxTokens) => [
    tokenBound('total_tokens', BigInt.from(maxTokens)),
  ];

  final imageBounds = [
    nativeBound(
      'images',
      'images',
      'image',
      BigInt.one,
      proofVersion: 't4-imagegen-1',
    ),
  ];
  final ttsBounds = [
    nativeBound(
      'tts_characters',
      'characters',
      'character',
      BigInt.from(5),
      proofKind: 'text_runes',
      proofVersion: 'tts-text-runes-v1',
    ),
  ];
  final asrBounds = [
    nativeBound(
      'audio_ms',
      'audio_ms',
      'audio_ms',
      BigInt.from(60001),
      proofKind: 'pcm_frames',
      proofVersion: 'asr-pcm-v1',
    ),
  ];

  UsageMeasuredItem tokenItem(String key, int value) => UsageMeasuredItem(
    itemKey: key,
    metric: 'tokens',
    unit: 'token',
    actual: BigInt.from(value),
    source: 'provider_receipt',
    confidence: 'exact',
    status: 'known',
  );

  UsageMeasuredItem nativeItem(UsageBound b, int value) => UsageMeasuredItem(
    itemKey: b.itemKey,
    metric: b.metric,
    unit: b.unit,
    actual: BigInt.from(value),
    source: 'provider_receipt',
    confidence: 'exact',
    status: 'known',
  );

  UsageEvidence evidence(
    List<UsageMeasuredItem> items, {
    String finality = 'final',
    String eventId = 'evt-1',
    int revision = 1,
    String source = 'adapter',
    String? payloadDigest,
    String? noChargeProof,
  }) => UsageEvidence(
    items: items,
    finality: finality,
    evidenceSource: source,
    eventId: eventId,
    revision: revision,
    payloadDigest: payloadDigest,
    noChargeProof: noChargeProof,
  );

  /// Full text evidence (input + output + total) for the legacy projection.
  UsageEvidence chatEvidence(
    int input,
    int output, {
    String eventId = 'chat:final',
    String finality = 'final',
    int revision = 1,
  }) => evidence(
    [
      tokenItem('input_tokens', input),
      tokenItem('output_tokens', output),
      tokenItem('total_tokens', input + output),
    ],
    finality: finality,
    eventId: eventId,
    revision: revision,
  );

  Future<List<Map<String, Object?>>> ledgerRows() =>
      db.query('SELECT * FROM usage_ledger ORDER BY request_id');
  Future<List<Map<String, Object?>>> attemptRows() =>
      db.query('SELECT * FROM usage_attempts ORDER BY attempt_pk');

  Future<Map<String, Object?>> allocationFor(
    String requestId,
    String bucketKind, {
    String? scope,
  }) async {
    final rows = await db.query(
      'SELECT al.* FROM usage_allocations al JOIN usage_attempts a '
      'ON a.attempt_pk=al.attempt_pk WHERE a.request_id=? '
      'AND al.bucket_kind=? ${scope == null ? '' : 'AND al.scope=?'}',
      [requestId, bucketKind, ?scope],
    );
    return rows.single;
  }

  Future<Map<String, Object?>> attemptRow(String requestId) async =>
      (await db.query('SELECT * FROM usage_attempts WHERE request_id=?', [
        requestId,
      ])).single;

  /// Reserve → claim → settle a text attempt with the given actuals.
  Future<void> settleChat(
    UsageAccounting acct,
    String id, {
    required int bound,
    required int input,
    required int output,
    String digest = 'digest',
  }) async {
    final reserved = await acct.reserve(
      context(id, digest: digest),
      chatBounds(bound),
    );
    expect(reserved.isOk, true, reason: 'reserve $id: ${reserved.failureOrNull}');
    expect(reserved.value.acquired, true, reason: 'acquire $id');
    expect(
      (await acct.claimDispatch(id, expectedRevision: reserved.value.revision)).value.acquired,
      true,
    );
    final applied = await acct.applyReceipt(
      id,
      chatEvidence(input, output, eventId: 'test:$id'),
    );
    expect(applied.isOk, true, reason: 'receipt $id: ${applied.failureOrNull}');
  }

  group('A01 refusal', () {
    test('proven bound over remaining hard limit is refused with zero new hold', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      await settleChat(acct, 'seed', bound: 100, input: 60, output: 31);
      final denied = await acct.reserve(
        context('denied', digest: 'denied'),
        chatBounds(10),
      );
      expect(denied.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(denied.failureOrNull?.details['scope'], 'daily');
      final row = await attemptRow('denied');
      expect(row['state'], 'noCharge');
      expect(row['reason'], 'limitExceeded');
      expect(row['dispatch_state'], 'none');
      expect(
        await db.query(
          'SELECT * FROM usage_allocations WHERE attempt_pk=?',
          [row['attempt_pk']],
        ),
        isEmpty,
      );
      // No legacy pending row for the refusal either.
      expect((await ledgerRows()).map((r) => r['request_id']), ['seed']);
      // Replay of the refused identity returns its recorded decision.
      final replay = await acct.reserve(
        context('denied', digest: 'denied'),
        chatBounds(10),
      );
      expect(replay.isOk, true);
      expect(replay.value.acquired, false);
      expect(replay.value.state, 'noCharge');
      expect(replay.value.reason, 'replay');
      // The remaining 9 tokens still fit exactly.
      final fits = await acct.reserve(
        context('fits', digest: 'fits'),
        chatBounds(9),
      );
      expect(fits.isOk, true, reason: '${fits.failureOrNull}');
      expect(fits.value.acquired, true);
    });

    test('layer degradation requires trusted allowDegradedLayer but never overrides hard caps', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 10},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      await settleChat(acct, 'seed', bound: 10, input: 6, output: 4);
      final denied = await acct.reserve(
        context('degraded-denied', digest: 'd1'),
        chatBounds(1),
      );
      expect(denied.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(denied.failureOrNull?.details['scope'], 'layer');
      final allowed = await acct.reserve(
        context('degraded-owner', digest: 'd2', allowDegradedLayer: true),
        chatBounds(10),
      );
      expect(allowed.isOk, true, reason: '${allowed.failureOrNull}');
      expect(allowed.value.acquired, true);
      // Daily/capability hard stops can never be overridden by the policy flag.
      await configure(
        daily: 10,
        layers: {BudgetLayer.b2DeepChat: 10},
        capabilities: {ProviderCapability.chat: 10},
      );
      final hard = await acct.reserve(
        context('hard-stop', digest: 'd3', allowDegradedLayer: true),
        chatBounds(1),
      );
      expect(hard.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(hard.failureOrNull?.details['scope'], 'daily');
    });

    test('capability token limit 0 still refuses native-unit attempts', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      final refused = await acct.reserve(
        context('tts-zero', capability: 'tts', digest: 'tts'),
        ttsBounds,
      );
      expect(refused.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(refused.failureOrNull?.details['scope'], 'capability');
      final row = await attemptRow('tts-zero');
      expect(row['state'], 'noCharge');
      expect(row['reason'], 'limitExceeded');
      expect(await db.query('SELECT * FROM usage_allocations'), isEmpty);
      expect(await ledgerRows(), isEmpty);
    });

    test('unprovable token bound on a text attempt refuses boundUnavailable with zero holds', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 80, ProviderCapability.asr: 20},
      );
      final acct = service();
      final refused = await acct.reserve(
        context('unbounded-chat', digest: 'uc'),
        unboundedChatBounds(),
      );
      expect(refused.failureOrNull?.code, FailureCode.unavailable);
      expect(refused.failureOrNull?.details['reason'], 'boundUnavailable');
      final row = await attemptRow('unbounded-chat');
      expect(row['state'], 'noCharge');
      expect(row['reason'], 'boundUnavailable');
      expect(await db.query('SELECT * FROM usage_allocations'), isEmpty);
      expect(await ledgerRows(), isEmpty);
      // Independent native-unit pools are still usable after the refusal.
      final asr = await acct.reserve(
        context('asr-after-refusal', capability: 'asr', digest: 'asr'),
        asrBounds,
      );
      expect(asr.isOk, true, reason: '${asr.failureOrNull}');
      expect(asr.value.acquired, true);
    });
  });

  group('A02 stream abort states', () {
    test('final usage settles once; cumulative partial and duplicate final never double count', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      final reserved = await acct.reserve(context('stream'), chatBounds(20));
      expect(reserved.value.acquired, true);
      expect((await acct.claimDispatch('stream', expectedRevision: 1)).value.acquired, true);
      expect(
        (await acct.applyReceipt(
          'stream',
          chatEvidence(2, 1, eventId: 'chat:partial', finality: 'partial'),
        )).isOk,
        true,
      );
      expect((await attemptRow('stream'))['state'], 'reserved');
      expect(
        (await acct.applyReceipt(
          'stream',
          chatEvidence(3, 2, eventId: 'chat:final'),
        )).isOk,
        true,
      );
      var daily = await allocationFor('stream', 'dailyTokens');
      expect(daily['charged'], '5');
      expect(daily['remaining_hold'], '0');
      expect(daily['state'], 'settled');
      final ledger = (await ledgerRows()).single;
      expect(ledger['source_usage_unknown'], 0);
      expect(ledger['input_tokens'], '3');
      expect(ledger['output_tokens'], '2');
      expect(ledger['total_tokens'], '5');
      // Duplicate delivery of the same final event is idempotent.
      final revisionBefore = (await attemptRow('stream'))['revision'];
      expect(
        (await acct.applyReceipt(
          'stream',
          chatEvidence(3, 2, eventId: 'chat:final'),
        )).isOk,
        true,
      );
      expect((await attemptRow('stream'))['revision'], revisionBefore);
      expect((await allocationFor('stream', 'dailyTokens'))['charged'], '5');
      // Same event id with different content conflicts and changes nothing.
      final conflict = await acct.applyReceipt(
        'stream',
        chatEvidence(9, 9, eventId: 'chat:final'),
      );
      expect(conflict.failureOrNull?.code, FailureCode.conflict);
      expect((await allocationFor('stream', 'dailyTokens'))['charged'], '5');
    });

    test('abort before final usage freezes the hold in pendingReview; independent ASR stays usable', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 60, ProviderCapability.asr: 40},
      );
      final acct = service();
      final reserved = await acct.reserve(context('abort'), chatBounds(60));
      expect(reserved.value.acquired, true);
      expect((await acct.claimDispatch('abort', expectedRevision: 1)).value.acquired, true);
      expect((await acct.markUncertain('abort', reason: 'streamAbort')).isOk, true);
      final pending = await attemptRow('abort');
      expect(pending['state'], 'pendingReview');
      expect(pending['reason'], 'awaitingReceipt');
      expect(pending['dispatch_state'], 'finished');
      expect((await ledgerRows()).single['source_usage_unknown'], 1);
      // The 60-token hold is still counted; the cap is full.
      final daily = await allocationFor('abort', 'dailyTokens');
      expect(daily['charged'], isNull);
      expect(daily['remaining_hold'], '60');
      final blocked = await acct.reserve(context('chat-2', digest: 'c2'), chatBounds(1));
      expect(blocked.failureOrNull?.code, FailureCode.budgetExhausted);
      // Independent native-unit ASR pool still works.
      final asr = await acct.reserve(
        context('asr-1', capability: 'asr', digest: 'asr1'),
        asrBounds,
      );
      expect(asr.isOk, true, reason: '${asr.failureOrNull}');
      expect(asr.value.acquired, true);
      // A late final receipt settles the original attempt and releases 55.
      expect(
        (await acct.applyReceipt('abort', chatEvidence(3, 2, eventId: 'late:final'))).isOk,
        true,
      );
      expect((await attemptRow('abort'))['state'], 'settled');
      final fits = await acct.reserve(context('fits-55', digest: 'f55'), chatBounds(55));
      expect(fits.isOk, true, reason: '${fits.failureOrNull}');
      final tooMuch = await acct.reserve(context('over-56', digest: 'o56'), chatBounds(56));
      expect(tooMuch.failureOrNull?.code, FailureCode.budgetExhausted);
    });

    test('late uncertainty after a final settlement is rejected', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      await settleChat(acct, 'done', bound: 10, input: 1, output: 1);
      final rejected = await acct.markUncertain('done', reason: 'late');
      expect(rejected.failureOrNull?.code, FailureCode.conflict);
      expect((await attemptRow('done'))['state'], 'settled');
    });
  });

  group('A03 post-billing timeout, restart and late receipt', () {
    test('hold 100 survives restart; late final 62 releases 38; duplicates are idempotent', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      expect((await acct.reserve(context('timeout'), chatBounds(100))).value.acquired, true);
      expect((await acct.claimDispatch('timeout', expectedRevision: 1)).value.acquired, true);
      expect((await acct.markUncertain('timeout', reason: 'providerTimeout')).isOk, true);
      var daily = await allocationFor('timeout', 'dailyTokens');
      expect(daily['initial_bound'], '100');
      expect(daily['remaining_hold'], '100');
      expect(daily['charged'], isNull);
      // Restart: close and reopen the real SQLite file.
      await db.close();
      await open();
      final restarted = service();
      daily = await allocationFor('timeout', 'dailyTokens');
      expect(daily['remaining_hold'], '100');
      expect((await attemptRow('timeout'))['state'], 'pendingReview');
      final blocked = await restarted.reserve(
        context('after-timeout', digest: 'after'),
        chatBounds(1),
      );
      expect(blocked.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(blocked.failureOrNull?.details['scope'], 'daily');
      // Late final receipt 62 settles the original day and releases 38.
      final late = await restarted.applyReceipt(
        'timeout',
        evidence([
          tokenItem('input_tokens', 40),
          tokenItem('output_tokens', 22),
          tokenItem('total_tokens', 62),
        ], eventId: 'provider:late'),
      );
      expect(late.isOk, true, reason: '${late.failureOrNull}');
      daily = await allocationFor('timeout', 'dailyTokens');
      expect(daily['charged'], '62');
      expect(daily['remaining_hold'], '0');
      expect(daily['state'], 'settled');
      expect((await attemptRow('timeout'))['state'], 'settled');
      expect((await ledgerRows()).single['total_tokens'], '62');
      // Duplicate late receipt adds nothing.
      expect(
        (await restarted.applyReceipt(
          'timeout',
          evidence([
            tokenItem('input_tokens', 40),
            tokenItem('output_tokens', 22),
            tokenItem('total_tokens', 62),
          ], eventId: 'provider:late'),
        )).isOk,
        true,
      );
      expect((await allocationFor('timeout', 'dailyTokens'))['charged'], '62');
      // 38 remain: 38 fits, 39 does not.
      final fit = await restarted.reserve(context('fit-38', digest: 'f38'), chatBounds(38));
      expect(fit.isOk, true, reason: '${fit.failureOrNull}');
      final over = await restarted.reserve(context('over-39', digest: 'o39'), chatBounds(39));
      expect(over.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(over.failureOrNull?.details['scope'], 'daily');
    });
  });

  group('A04 next-day receipt keeps the original day', () {
    test('23:59 reserve settled at 00:03 stays in the original budget day', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      final reserved = await acct.reserve(
        context('next-day', startedAt: DateTime.utc(2026, 11, 13, 15, 59)),
        chatBounds(50),
      );
      expect(reserved.value.acquired, true);
      expect((await acct.claimDispatch('next-day', expectedRevision: 1)).value.acquired, true);
      clock.advance(const Duration(minutes: 4)); // local 00:03 on 2026-11-14
      expect(
        (await acct.applyReceipt('next-day', chatEvidence(12, 8, eventId: 'next:final'))).isOk,
        true,
      );
      final original = await attemptRow('next-day');
      expect(original['budget_day'], '2026-11-13');
      expect(original['state'], 'settled');
      final alloc = await allocationFor('next-day', 'dailyTokens');
      expect(alloc['period'], '2026-11-13');
      expect(alloc['charged'], '20');
      // The new day is untouched: the full 100 are available.
      final newDay = await acct.reserve(context('new-day', digest: 'new-day'), chatBounds(100));
      expect(newDay.isOk, true, reason: '${newDay.failureOrNull}');
      expect((await allocationFor('new-day', 'dailyTokens'))['period'], '2026-11-14');
    });
  });

  group('A05 idempotency', () {
    test('10 concurrent replays acquire once; concurrent claims have one winner', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      final ctx = context('replay', digest: 'replay');
      final first = await acct.reserve(ctx, chatBounds(50));
      expect(first.value.acquired, true);
      final replays = await Future.wait(
        List.generate(10, (_) => acct.reserve(ctx, chatBounds(50))),
      );
      expect(replays.every((r) => r.isOk), true);
      expect(replays.every((r) => r.value.acquired == false), true);
      expect(replays.every((r) => r.value.reason == 'replay'), true);
      expect(replays.every((r) => r.value.state == 'reserved'), true);
      expect((await attemptRows()).length, 1);
      expect((await ledgerRows()).length, 1);
      expect((await allocationFor('replay', 'dailyTokens'))['remaining_hold'], '50');
      final claims = await Future.wait([
        acct.claimDispatch('replay', expectedRevision: 1),
        acct.claimDispatch('replay', expectedRevision: 1),
      ]);
      expect(claims.where((c) => c.isOk && c.value.acquired).length, 1);
      expect((await attemptRow('replay'))['revision'], 2);
    });

    test('10 concurrent fresh reserves of the same id yield one acquired and nine replays', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      final ctx = context('fresh', digest: 'fresh');
      final results = await Future.wait(
        List.generate(10, (_) => acct.reserve(ctx, chatBounds(10))),
      );
      expect(results.where((r) => r.isOk && r.value.acquired).length, 1);
      expect(
        results
            .where((r) => r.isOk && !r.value.acquired && r.value.reason == 'replay')
            .length,
        9,
      );
      expect((await attemptRows()).length, 1);
      expect((await ledgerRows()).length, 1);
    });
  });

  group('A06 same ID with different content', () {
    test('different digest conflicts without touching the original attempt or holds', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      expect((await acct.reserve(context('same', digest: 'content-A'), chatBounds(40))).value.acquired, true);
      final conflict = await acct.reserve(context('same', digest: 'content-B'), chatBounds(40));
      expect(conflict.failureOrNull?.code, FailureCode.conflict);
      expect((await attemptRows()).length, 1);
      expect((await attemptRow('same'))['request_digest'], 'content-A');
      expect((await allocationFor('same', 'dailyTokens'))['remaining_hold'], '40');
      // Same content with a different real request id is a separate attempt.
      final other = await acct.reserve(context('other', digest: 'content-A'), chatBounds(40));
      expect(other.value.acquired, true);
      // Same id + different content stays a conflict even after settlement.
      expect(
        (await acct.claimDispatch('same', expectedRevision: 1)).value.acquired,
        true,
      );
      expect(
        (await acct.applyReceipt('same', chatEvidence(6, 4, eventId: 'final-a'))).isOk,
        true,
      );
      final afterSettle = await acct.reserve(context('same', digest: 'content-C'), chatBounds(1));
      expect(afterSettle.failureOrNull?.code, FailureCode.conflict);
      // Replay with the original digest wins over any later budget state.
      final replay = await acct.reserve(context('same', digest: 'content-A'), chatBounds(40));
      expect(replay.isOk, true);
      expect(replay.value.acquired, false);
      expect(replay.value.state, 'settled');
    });

    test('same receipt event with different content conflicts and preserves confirmed amounts', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      expect((await acct.reserve(context('bec'), chatBounds(50))).value.acquired, true);
      expect(
        (await acct.applyReceipt('bec', chatEvidence(12, 8, eventId: 'bill-line-1'))).isOk,
        true,
      );
      final conflict = await acct.applyReceipt(
        'bec',
        chatEvidence(18, 12, eventId: 'bill-line-1'),
      );
      expect(conflict.failureOrNull?.code, FailureCode.conflict);
      expect((await allocationFor('bec', 'dailyTokens'))['charged'], '20');
    });
  });

  group('A07 concurrency and atomicity', () {
    test('70+70 only one succeeds; 60+40 both fit; a further 1 is refused', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      final pair1 = await Future.wait([
        acct.reserve(context('a70', digest: 'a'), chatBounds(70)),
        acct.reserve(context('b70', digest: 'b'), chatBounds(70)),
      ]);
      expect(pair1.where((r) => r.isOk && r.value.acquired).length, 1);
      final denied = pair1.firstWhere((r) => r.isErr);
      expect(denied.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(denied.failureOrNull?.details['scope'], 'daily');
      expect(
        (await db.query(
          "SELECT COUNT(*) AS c FROM usage_allocations WHERE bucket_kind='dailyTokens'",
        )).single['c'],
        1,
      );
      expect((await attemptRows()).length, 2);
      // Fresh state for 60+40 (delete attempts; cascade removes allocations).
      await db.execute('DELETE FROM usage_attempts');
      await db.execute('DELETE FROM usage_ledger');
      final pair2 = await Future.wait([
        acct.reserve(context('c60', digest: 'c'), chatBounds(60)),
        acct.reserve(context('d40', digest: 'd'), chatBounds(40)),
      ]);
      expect(pair2.every((r) => r.isOk && r.value.acquired), true);
      final plusOne = await acct.reserve(context('e1', digest: 'e'), chatBounds(1));
      expect(plusOne.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(plusOne.failureOrNull?.details['scope'], 'daily');
    });

    test('a failure while writing a later bucket rolls the whole reservation back', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.tts: 100},
      );
      await db.execute('''
CREATE TRIGGER fail_capability_unit BEFORE INSERT ON usage_allocations
WHEN NEW.bucket_kind = 'capabilityUnit'
BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;
''');
      final acct = service();
      await expectLater(
        acct.reserve(context('tts-trigger', capability: 'tts'), ttsBounds),
        throwsA(isA<Exception>()),
      );
      expect(await attemptRows(), isEmpty);
      expect(await db.query('SELECT * FROM usage_allocations'), isEmpty);
      expect(await db.query('SELECT * FROM usage_items'), isEmpty);
      expect(await ledgerRows(), isEmpty);
    });
  });

  group('A08 independent buckets', () {
    test('native-unit attempts never consume shared token buckets; media pools stay usable', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {
          ProviderCapability.chat: 40,
          ProviderCapability.chatFast: 20,
          ProviderCapability.asr: 20,
          ProviderCapability.imageGen: 20,
        },
      );
      final acct = service();
      // A legacy settled text row fills the shared daily bucket (100/100).
      await db.execute(
        '''INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,input_tokens,output_tokens,total_tokens,source_usage_unknown)
           VALUES('alice','profile','old-full','2026-11-13',480,'b2DeepChat','chat','60','40','100',0)''',
      );
      // Text attempts cannot use the exhausted shared daily pool.
      final chat = await acct.reserve(context('chat-more', digest: 'cm'), chatBounds(1));
      expect(chat.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(chat.failureOrNull?.details['scope'], 'daily');
      final bound = await acct.reserve(
        context('chat-fast-more', digest: 'cfm', capability: 'chatFast'),
        chatBounds(1),
      );
      expect(bound.failureOrNull?.code, FailureCode.budgetExhausted);
      // ASR seconds are an independent native-unit pool (capability limit 20 > 0).
      final asr = await acct.reserve(
        context('asr-ok', capability: 'asr', digest: 'asr-ok'),
        asrBounds,
      );
      expect(asr.isOk, true, reason: '${asr.failureOrNull}');
      expect(asr.value.acquired, true);
      expect((await allocationFor('asr-ok', 'capabilityUnit'))['remaining_hold'], '60001');
      // ASR has no shared token allocations at all.
      expect(
        await db.query(
          "SELECT al.* FROM usage_allocations al JOIN usage_attempts a ON a.attempt_pk=al.attempt_pk "
          "WHERE a.request_id='asr-ok' AND al.bucket_kind IN ('dailyTokens','capabilityTokens','layerTokens')",
        ),
        isEmpty,
      );
      // An imageGen attempt also adds no shared token usage.
      final image = await acct.reserve(
        context('img-ok', capability: 'imageGen', digest: 'img-ok'),
        [
          nativeBound('images', 'images', 'image', BigInt.one),
        ],
      );
      expect(image.isOk, true, reason: '${image.failureOrNull}');
      expect(
        await db.query(
          "SELECT al.* FROM usage_allocations al JOIN usage_attempts a ON a.attempt_pk=al.attempt_pk "
          "WHERE a.request_id='img-ok' AND al.bucket_kind='dailyTokens'",
        ),
        isEmpty,
      );
    });

    test('one capability exhausted does not block an independent capability pool', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {
          ProviderCapability.chat: 60,
          ProviderCapability.chatFast: 20,
          ProviderCapability.asr: 20,
        },
      );
      final acct = service();
      await settleChat(acct, 'chat-full', bound: 60, input: 40, output: 20);
      final chatMore = await acct.reserve(context('chat-more', digest: 'cm'), chatBounds(1));
      expect(chatMore.failureOrNull?.code, FailureCode.budgetExhausted);
      final chatFast = await acct.reserve(
        context('cf-1', capability: 'chatFast', digest: 'cf'),
        chatBounds(20),
      );
      expect(chatFast.isOk, true, reason: '${chatFast.failureOrNull}');
      final asr = await acct.reserve(
        context('asr-1', capability: 'asr', digest: 'asr'),
        asrBounds,
      );
      expect(asr.isOk, true, reason: '${asr.failureOrNull}');
    });
  });

  group('A09 partial and over-bound', () {
    test('partial 35 keeps 65 held; final 62 releases 38', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      expect((await acct.reserve(context('partial'), chatBounds(100))).value.acquired, true);
      expect((await acct.claimDispatch('partial', expectedRevision: 1)).value.acquired, true);
      expect(
        (await acct.applyReceipt(
          'partial',
          chatEvidence(20, 15, eventId: 'partial-1', finality: 'partial'),
        )).isOk,
        true,
      );
      var daily = await allocationFor('partial', 'dailyTokens');
      expect(daily['charged'], '35');
      expect(daily['remaining_hold'], '65');
      expect(daily['state'], 'held');
      expect((await attemptRow('partial'))['state'], 'reserved');
      expect(
        (await acct.applyReceipt(
          'partial',
          chatEvidence(40, 22, eventId: 'final-1'),
        )).isOk,
        true,
      );
      daily = await allocationFor('partial', 'dailyTokens');
      expect(daily['charged'], '62');
      expect(daily['remaining_hold'], '0');
      expect(daily['state'], 'settled');
      expect((await acct.reserve(context('fits-38', digest: 'f38'), chatBounds(38))).isOk, true);
      expect((await acct.reserve(context('over-39', digest: 'o39'), chatBounds(39))).isOk, false);
    });

    test('actual 108 above bound 100 is recorded as-is, flagged, stops the bucket; a correction repairs it', () async {
      await configure(
        daily: 200,
        layers: {BudgetLayer.b2DeepChat: 200},
        capabilities: {ProviderCapability.chat: 200},
      );
      final acct = service();
      expect((await acct.reserve(context('over'), chatBounds(100))).value.acquired, true);
      expect(
        (await acct.applyReceipt('over', chatEvidence(60, 48, eventId: 'final'))).isOk,
        true,
      );
      final row = await attemptRow('over');
      expect(row['state'], 'settled');
      expect(row['reason'], 'evidenceConflict');
      final daily = await allocationFor('over', 'dailyTokens');
      expect(daily['charged'], '108');
      expect(daily['remaining_hold'], '0');
      expect(daily['state'], 'exceeded');
      final blocked = await acct.reserve(context('blocked', digest: 'blocked'), chatBounds(1));
      expect(blocked.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(blocked.failureOrNull?.details['reason'], 'evidenceConflict');
      expect(blocked.failureOrNull?.details['scope'], 'daily');
      // A correction event repairs the evidence and clears the anomaly.
      expect(
        (await acct.applyReceipt('over', chatEvidence(55, 35, eventId: 'correction'))).isOk,
        true,
      );
      final repaired = await attemptRow('over');
      expect(repaired['state'], 'settled');
      expect(repaired['reason'], isNull);
      final after = await allocationFor('over', 'dailyTokens');
      expect(after['charged'], '90');
      expect(after['state'], 'settled');
      expect((await acct.reserve(context('allowed', digest: 'allowed'), chatBounds(10))).isOk, true);
    });

    test('unknown actual stays null and keeps the hold, never zero', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      expect((await acct.reserve(context('unknown'), chatBounds(100))).value.acquired, true);
      expect(
        (await acct.applyReceipt('unknown', evidence(const [], eventId: 'empty-final'))).isOk,
        true,
      );
      final row = await attemptRow('unknown');
      expect(row['state'], 'pendingReview');
      expect(row['reason'], 'awaitingReceipt');
      final daily = await allocationFor('unknown', 'dailyTokens');
      expect(daily['charged'], isNull);
      expect(daily['remaining_hold'], '100');
      expect(daily['state'], 'held');
      final item = (await db.query(
        "SELECT actual,status FROM usage_items WHERE item_key='total_tokens' "
        "AND attempt_pk=(SELECT attempt_pk FROM usage_attempts WHERE request_id='unknown')",
      )).single;
      expect(item['actual'], isNull);
      expect(item['status'], 'unknown');
    });

    test('explicit no-charge proof and confirmNoCharge release with known zero', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      expect((await acct.reserve(context('free'), chatBounds(100))).value.acquired, true);
      expect(
        (await acct.applyReceipt(
          'free',
          evidence(const [], eventId: 'provider:no-charge', noChargeProof: 'provider-receipt-zero'),
        )).isOk,
        true,
      );
      var row = await attemptRow('free');
      expect(row['state'], 'noCharge');
      expect(row['reason'], isNull);
      var daily = await allocationFor('free', 'dailyTokens');
      expect(daily['charged'], '0');
      expect(daily['remaining_hold'], '0');
      expect(daily['state'], 'released');
      expect(await ledgerRows(), isEmpty);
      // The full 100 is available again.
      expect((await acct.reserve(context('after-free', digest: 'af'), chatBounds(100))).isOk, true);
      expect((await acct.confirmNoCharge('after-free', reason: 'cleanup')).isOk, true);
      // dispatch claim rejected before hand-off: explicit no charge.
      final second = await acct.reserve(context('never-sent', digest: 'ns'), chatBounds(100));
      expect(second.value.acquired, true);
      expect((await acct.claimDispatch('never-sent', expectedRevision: 1)).value.acquired, true);
      expect((await acct.confirmNoCharge('never-sent', reason: 'dispatchAdmissionDenied')).isOk, true);
      row = await attemptRow('never-sent');
      expect(row['state'], 'noCharge');
      expect((await allocationFor('never-sent', 'dailyTokens'))['state'], 'released');
      expect(await ledgerRows(), isEmpty);
      // Idempotent repeat, then a settled attempt cannot be reopened as no-charge.
      expect((await acct.confirmNoCharge('never-sent', reason: 'again')).isOk, true);
      await settleChat(acct, 'settled-id', bound: 10, input: 1, output: 1);
      expect(
        (await acct.confirmNoCharge('settled-id', reason: 'late')).failureOrNull?.code,
        FailureCode.conflict,
      );
    });
  });

  group('A12 legacy rows, mixed ledgers and cross-owner isolation', () {
    test('legacy unknown rows block their capability and shared token buckets, not independent native pools', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {
          ProviderCapability.chat: 50,
          ProviderCapability.chatFast: 30,
          ProviderCapability.asr: 20,
        },
      );
      await db.execute(
        '''INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,source_usage_unknown)
           VALUES('alice','profile','legacy-pending','2026-11-13',480,'b2DeepChat','chat',1)''',
      );
      final acct = service();
      // Same capability: blocked.
      final chat = await acct.reserve(context('chat-new', digest: 'cn'), chatBounds(10));
      expect(chat.failureOrNull?.code, FailureCode.unavailable);
      expect(chat.failureOrNull?.details['reason'], 'legacyUnknownUnbounded');
      expect(chat.failureOrNull?.details['scope'], 'capability');
      final refused = await attemptRow('chat-new');
      expect(refused['state'], 'noCharge');
      expect(refused['reason'], 'legacyUnknownUnbounded');
      expect(await db.query('SELECT * FROM usage_allocations'), isEmpty);
      // Another token-joining capability shares the daily bucket: blocked too.
      final chatFast = await acct.reserve(
        context('cf-new', capability: 'chatFast', digest: 'cfn'),
        chatBounds(10),
      );
      expect(chatFast.failureOrNull?.code, FailureCode.unavailable);
      expect(chatFast.failureOrNull?.details['reason'], 'legacyUnknownUnbounded');
      expect(chatFast.failureOrNull?.details['scope'], 'daily');
      // Native-unit ASR is independent and remains usable.
      final asr = await acct.reserve(
        context('asr-new', capability: 'asr', digest: 'an'),
        asrBounds,
      );
      expect(asr.isOk, true, reason: '${asr.failureOrNull}');
      expect(asr.value.acquired, true);
      // A legacy unknown row of the same media capability does block it.
      await db.execute(
        '''INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,source_usage_unknown)
           VALUES('alice','profile','legacy-asr','2026-11-13',480,'b2DeepChat','asr',1)''',
      );
      final asr2 = await acct.reserve(
        context('asr-2', capability: 'asr', digest: 'a2'),
        asrBounds,
      );
      expect(asr2.failureOrNull?.code, FailureCode.unavailable);
      expect(asr2.failureOrNull?.details['scope'], 'capability');
    });

    test('legacy agent-layer unknown rows keep their 24h rule; normal chat unblocks after it', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      await db.execute(
        '''INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,source_usage_unknown)
           VALUES('alice','profile','old-agent','2026-11-13',480,'agent','chat',1)''',
      );
      final acct = service();
      final blocked = await acct.reserve(context('chat-1', digest: 'c1'), chatBounds(10));
      expect(blocked.failureOrNull?.code, FailureCode.unavailable);
      // Day end 2026-11-13T00:00Z + offset 480m = 2026-11-13T16:00Z; +24h.
      clock.advance(const Duration(hours: 24)); // 2026-11-14T15:59Z
      final still = await acct.reserve(context('chat-2', digest: 'c2'), chatBounds(10));
      expect(still.failureOrNull?.code, FailureCode.unavailable);
      clock.advance(const Duration(hours: 2)); // 2026-11-14T17:59Z
      final unblocked = await acct.reserve(context('chat-3', digest: 'c3'), chatBounds(10));
      expect(unblocked.isOk, true, reason: '${unblocked.failureOrNull}');
    });

    test('legacy settled history is counted once and new projections are not double counted', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      await db.execute(
        '''INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,input_tokens,output_tokens,total_tokens,source_usage_unknown)
           VALUES('alice','profile','old-settled','2026-11-13',480,'b2DeepChat','chat','20','10','30',0)''',
      );
      final acct = service();
      await settleChat(acct, 'new-1', bound: 65, input: 3, output: 2);
      expect((await ledgerRows()).length, 2);
      // Used = 30 legacy + 5 new = 35 (the projection row is excluded).
      final fits = await acct.reserve(context('fits-65', digest: 'f65'), chatBounds(65));
      expect(fits.isOk, true, reason: '${fits.failureOrNull}');
      final tooMuch = await acct.reserve(context('over-66', digest: 'o66'), chatBounds(66));
      expect(tooMuch.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(tooMuch.failureOrNull?.details['scope'], 'daily');
    });

    test('an all-legacy id cannot be replayed through the new writer', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      await db.execute(
        '''INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,input_tokens,output_tokens,total_tokens,source_usage_unknown)
           VALUES('alice','profile','legacy-only','2026-11-13',480,'b2DeepChat','chat','1','1','2',0)''',
      );
      final acct = service();
      final refused = await acct.reserve(context('legacy-only', digest: 'legacy'), chatBounds(10));
      expect(refused.failureOrNull?.code, FailureCode.conflict);
      expect(await attemptRows(), isEmpty);
    });

    test('UsageMeter legacy writers keep working alongside new attempts', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      await settleChat(acct, 'new-1', bound: 10, input: 3, output: 2);
      final meter = UsageMeter.forOwner(
        ownerId: 'alice',
        db: db,
        clock: clock,
        dayForClock: (c) => BudgetDay.fromClock(c, offsetMinutes: 480),
      );
      final begun = await meter.beginRequest(
        ai,
        requestId: 'legacy-writer',
        layer: BudgetLayer.b2DeepChat,
        capability: ProviderCapability.chat,
      );
      expect(begun.isOk, true, reason: '${begun.failureOrNull}');
      expect(
        (await meter.recordUsage(
          ai,
          requestId: 'legacy-writer',
          layer: BudgetLayer.b2DeepChat,
          capability: ProviderCapability.chat,
          input: 4,
          output: 1,
          total: 5,
        )).isOk,
        true,
      );
      // New gate sees the legacy writer's settled 5 as history (total 10).
      final fits = await acct.reserve(context('fits-90', digest: 'f90'), chatBounds(90));
      expect(fits.isOk, true, reason: '${fits.failureOrNull}');
      final over = await acct.reserve(context('over-91', digest: 'o91'), chatBounds(91));
      expect(over.failureOrNull?.code, FailureCode.budgetExhausted);
    });

    test('imageGen projects one image as one legacy token but consumes no shared token budget', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.imageGen: 10, ProviderCapability.chat: 90},
      );
      final acct = service();
      final ctx = context('img-1', capability: 'imageGen', digest: 'img-1');
      expect((await acct.reserve(ctx, imageBounds)).value.acquired, true);
      var ledger = (await ledgerRows()).single;
      expect(ledger['source_usage_unknown'], 1);
      expect(ledger['capability'], 'imageGen');
      expect((await acct.claimDispatch('img-1', expectedRevision: 1)).value.acquired, true);
      expect(
        (await acct.applyReceipt(
          'img-1',
          evidence([nativeItem(imageBounds.single, 1)], eventId: 'image:generated'),
        )).isOk,
        true,
      );
      ledger = (await ledgerRows()).single;
      expect(ledger['source_usage_unknown'], 0);
      expect(ledger['input_tokens'], '0');
      expect(ledger['output_tokens'], '1');
      expect(ledger['total_tokens'], '1');
      final unit = await allocationFor('img-1', 'capabilityUnit');
      expect(unit['charged'], '1');
      expect(unit['state'], 'settled');
      expect(
        await db.query(
          "SELECT al.* FROM usage_allocations al JOIN usage_attempts a ON a.attempt_pk=al.attempt_pk "
          "WHERE a.request_id='img-1' AND al.bucket_kind IN ('dailyTokens','capabilityTokens','layerTokens')",
        ),
        isEmpty,
      );
      // A positive capability token limit does not numerically cap images;
      // only limit 0 refuses (tested in A01).
      final second = await acct.reserve(
        context('img-2', capability: 'imageGen', digest: 'img-2'),
        imageBounds,
      );
      expect(second.isOk, true, reason: '${second.failureOrNull}');
      expect(second.value.acquired, true);
    });

    test('agent-origin attempts still project the folded agent layer when called', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final acct = service();
      final agentCtx = context(
        'agent-run_model_1',
        origin: 'agent',
        layer: 'agent',
        capability: 'chat',
        digest: 'agent-1',
        taskId: 'run',
        rootTaskId: 'run',
        stepId: '1',
        attemptNo: 1,
      );
      final reserved = await acct.reserve(agentCtx, chatBounds(20));
      expect(reserved.isOk, true, reason: '${reserved.failureOrNull}');
      expect(reserved.value.acquired, true);
      expect((await ledgerRows()).single['layer'], 'agent');
      expect((await ledgerRows()).single['capability'], 'chat');
      final allocs = await db.query(
        "SELECT al.bucket_kind FROM usage_allocations al JOIN usage_attempts a ON a.attempt_pk=al.attempt_pk WHERE a.request_id='agent-run_model_1'",
      );
      // Agent attempts do not create a B-layer allocation.
      expect(allocs.map((r) => r['bucket_kind']).toSet(), {'dailyTokens', 'capabilityTokens'});
      expect((await acct.claimDispatch('agent-run_model_1', expectedRevision: 1)).value.acquired, true);
      expect(
        (await acct.applyReceipt(
          'agent-run_model_1',
          evidence([
            tokenItem('input_tokens', 10),
            tokenItem('cache_read_tokens', 2),
            tokenItem('cache_write_tokens', 3),
            tokenItem('output_tokens', 5),
            tokenItem('total_tokens', 20),
          ], eventId: 'agent:final'),
        )).isOk,
        true,
      );
      final ledger = (await ledgerRows()).single;
      expect(ledger['layer'], 'agent');
      expect(ledger['input_tokens'], '15');
      expect(ledger['output_tokens'], '5');
      expect(ledger['total_tokens'], '20');
    });

    test('cross-owner same request id stays isolated', () async {
      await db.execute(
        "INSERT INTO account VALUES ('bob-ai', 'BobAI', 'ai', 0, 0, NULL, 0, 0)",
      );
      await db.execute("INSERT INTO ai_profile VALUES ('bob-profile', 'bob-ai')");
      await db.execute("INSERT INTO ai_operator VALUES ('bob-ai', 'bob')");
      final bobAi = AiId.parse('bob-profile');
      final bobConfig = await BudgetConfiguration.forOwner(
        ownerId: 'bob',
        db: db,
        clock: clock,
      ).configure(
        bobAi,
        budget(
          daily: 100,
          layers: {BudgetLayer.b2DeepChat: 100},
          capabilities: {ProviderCapability.chat: 100},
        ),
        offsetMinutes: 480,
      );
      expect(bobConfig.isOk, true);
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final alice = service();
      final bob = service(owner: 'bob', aiId: bobAi);
      final aliceRes = await alice.reserve(context('shared-id', digest: 'alice'), chatBounds(10));
      final bobRes = await bob.reserve(
        UsageAttemptContext(
          requestId: 'shared-id',
          requestDigest: 'bob',
          digestVersion: 'digest-v1',
          capability: 'chat',
          budgetLayer: 'b2DeepChat',
          origin: 'owner',
          executor: 'host',
          backend: 'cloud',
          startedAtUtc: clock.now().toUtc().toIso8601String(),
        ),
        chatBounds(10),
      );
      expect(aliceRes.value.acquired, true);
      expect(bobRes.value.acquired, true);
      expect((await ledgerRows()).map((r) => r['owner_id']).toList(), ['alice', 'bob']);
      // Alice cannot address Bob's AI.
      final foreign = await service(aiId: bobAi).reserve(context('x', digest: 'x'), chatBounds(1));
      expect(foreign.failureOrNull?.code, FailureCode.notFound);
    });
  });

  group('factory and configuration', () {
    test('unconfigured AI resolves to no metered recorder; configured resolves the real service', () async {
      final unconfigured = await usageRecorderOrNullFor(
        db: db,
        clock: clock,
        ownerId: 'alice',
        ai: ai,
      );
      expect(unconfigured, isNull);
      final lazy = usageRecorderFor(db: db, clock: clock, ownerId: 'alice', ai: ai);
      final noop = await lazy.reserve(context('no-config'), unboundedChatBounds());
      expect(noop.isOk, true);
      expect(noop.value.reason, usageNotMeteredReason);
      expect(await attemptRows(), isEmpty);
      expect(await ledgerRows(), isEmpty);
      // A direct service without configuration fails closed on the missing budget.
      final direct = await service().reserve(context('no-config'), chatBounds(10));
      expect(direct.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(direct.failureOrNull?.details['configurationRequired'], true);
      expect(await attemptRows(), isEmpty);
      // A complete configuration resolves to the real recorder.
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100},
      );
      final configured = await usageRecorderOrNullFor(
        db: db,
        clock: clock,
        ownerId: 'alice',
        ai: ai,
      );
      expect(configured, isNotNull);
      final reserved = await configured!.reserve(context('metered'), chatBounds(10));
      expect(reserved.isOk, true, reason: '${reserved.failureOrNull}');
      expect(reserved.value.acquired, true);
      expect((await attemptRow('metered'))['state'], 'reserved');
      expect((await ledgerRows()).single['request_id'], 'metered');
    });

    test('port recorder enforces capability limit 0, replay and conflict through the factory', () async {
      await configure(
        daily: 100,
        layers: {BudgetLayer.b2DeepChat: 100},
        capabilities: {ProviderCapability.chat: 100, ProviderCapability.chatFast: 0},
      );
      final recorder = (await usageRecorderOrNullFor(
        db: db,
        clock: clock,
        ownerId: 'alice',
        ai: ai,
      ))!;
      final denied = await recorder.reserve(
        context('tts-zero', capability: 'tts', digest: 't'),
        ttsBounds,
      );
      expect(denied.failureOrNull?.code, FailureCode.budgetExhausted);
      final first = await recorder.reserve(context('via-port'), chatBounds(10));
      expect(first.value.acquired, true);
      final replay = await recorder.reserve(context('via-port'), chatBounds(10));
      expect(replay.value.acquired, false);
      final conflict = await recorder.reserve(context('via-port', digest: 'other'), chatBounds(10));
      expect(conflict.failureOrNull?.code, FailureCode.conflict);
      expect((await recorder.claimDispatch('via-port', expectedRevision: first.value.revision)).value.acquired, true);
      expect(
        (await recorder.applyReceipt('via-port', chatEvidence(3, 2, eventId: 'port:final'))).isOk,
        true,
      );
      expect((await attemptRow('via-port'))['state'], 'settled');
    });
  });
}
