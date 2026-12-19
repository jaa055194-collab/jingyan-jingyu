/// R3/T4 unified capability accounting: admission, holds, receipts and the
/// legacy `usage_ledger` compatibility projection.
///
/// One attempt is identified by `(owner_id, ai_id, request_id)` and carries a
/// frozen request digest. The service owns every accounting state transition;
/// `usage_ledger` is only a projection kept for old readers (a legacy row is
/// counted as history only while no matching attempt exists).
///
/// Accounting rules (see `docs/r3/t4/ledger.md`):
/// * `settled + outstanding holds + proven bound <= limit` for hard token
///   buckets (`dailyTokens`, `capabilityTokens`); layer limits are soft policy
///   gated by `allowDegradedLayer`, matching the legacy gateway.
/// * Text/agent attempts without a provable token upper bound hold no numeric
///   amount and fail the same capability closed (`legacyUnknownUnbounded`).
///   Every other unprovable bound refuses with `boundUnavailable`.
/// * Native units (image, character, audio_ms, ...) hold and settle in their
///   own `capabilityUnit` buckets (no limit this round); any token usage those
///   calls report is charged to the shared token buckets as actual usage.
/// * `charged`/`remaining_hold`/`initial_bound` are canonical decimal strings;
///   `null` is unknown and is never written as zero. A confirmed no-charge
///   releases with an explicit zero.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import '../storage/owner_ai_time_zones.dart';
import '../storage/usage_accounting_store.dart';
import '../storage/usage_recorder.dart';
import '../storage/usage_reservation.dart';
import 'provider_registry.dart';

const Set<String> _origins = {
  'owner',
  'agent',
  'proactive',
  'group',
  'call',
  'room',
  'preview',
  'transcription',
};
const Set<String> _executors = {'host', 'android'};
const Set<String> _backends = {'cloud', 'hostLocal', 'deviceLocal'};
const Set<String> _tokenUnits = {'token', 'tokens'};
const Set<String> _imageUnits = {'image', 'images'};
const Set<String> _finalities = {'final', 'partial', 'unknown'};
const Set<String> _tokenBucketKinds = {
  'dailyTokens',
  'capabilityTokens',
  'layerTokens',
  'parentTask',
};

final RegExp _decimal = RegExp(r'^(0|[1-9][0-9]*)$');
final RegExp _controls = RegExp(r'[\x00-\x1f\x7f]');

bool _validRequestId(String value) =>
    value.isNotEmpty && value.length <= 256 && !RegExp(r'[\x00-\x20\x7f]').hasMatch(value);

bool _validPrintable(String value, {int max = 256}) =>
    value.isNotEmpty && value.length <= max && !_controls.hasMatch(value);

bool _validBare(String value, {int max = 128}) =>
    value.isNotEmpty &&
    value.length <= max &&
    !RegExp(r'[\x00-\x20\x7f|]').hasMatch(value);

BigInt? _optionalDecimal(Object? value) {
  if (value is! String || !_decimal.hasMatch(value)) return null;
  return BigInt.parse(value);
}

BigInt _decimalOrZero(Object? value) => _optionalDecimal(value) ?? BigInt.zero;

BigInt? _actualOf(List<UsageItemRecord> items, String itemKey) {
  for (final item in items) {
    if (item.itemKey == itemKey) {
      return _optionalDecimal(item.actual);
    }
  }
  return null;
}

BigInt? _actualOrZeroIfAbsent(List<UsageItemRecord> items, String itemKey) {
  for (final item in items) {
    if (item.itemKey == itemKey) return _optionalDecimal(item.actual);
  }
  return BigInt.zero;
}

bool _isTokenUnit(String unit) => _tokenUnits.contains(unit.toLowerCase());

bool _sameUnit(String a, String b) =>
    a == b || (_isTokenUnit(a) && _isTokenUnit(b));

/// Pure, validated quote prepared before entering the write transaction.
final class UsageQuote {
  const UsageQuote({required this.context, required this.bounds});

  final UsageAttemptContext context;
  final List<UsageBound> bounds;
}

/// Validate and normalize an attempt context and its proven bounds. Pure: no
/// database access, no provider call, no budget decision.
Result<UsageQuote> quoteUsage(
  UsageAttemptContext context,
  List<UsageBound> bounds,
) {
  Result<T> invalid<T>(String message) =>
      err<T>(FailureCode.invalidArgument, message);
  if (!_validRequestId(context.requestId)) {
    return invalid('Invalid request ID');
  }
  if (!_validPrintable(context.requestDigest, max: 512) ||
      !_validPrintable(context.digestVersion, max: 64)) {
    return invalid('Invalid request digest');
  }
  if (!RegExp(
    r'^[A-Za-z][A-Za-z0-9_]*$',
  ).hasMatch(context.capability)) {
    return invalid('Invalid capability');
  }
  try {
    ProviderCapability.values.byName(context.capability);
  } on ArgumentError {
    return invalid('Invalid capability');
  }
  if (!_origins.contains(context.origin)) {
    return invalid('Invalid usage origin');
  }
  final validLayer = BudgetLayer.values.any((l) => l.name == context.budgetLayer);
  if (!validLayer &&
      !(context.origin == 'agent' && context.budgetLayer == 'agent')) {
    return invalid('Invalid budget layer');
  }
  if (!_executors.contains(context.executor)) {
    return invalid('Invalid executor');
  }
  if (!_backends.contains(context.backend)) {
    return invalid('Invalid backend');
  }
  final started = DateTime.tryParse(context.startedAtUtc);
  if (started == null) return invalid('Invalid start time');
  if (context.attemptNo != null && context.attemptNo! < 0) {
    return invalid('Invalid attempt number');
  }
  for (final (label, value, max) in <(String, String?, int)>[
    ('taskId', context.taskId, 256),
    ('rootTaskId', context.rootTaskId, 256),
    ('stepId', context.stepId, 128),
    ('providerRef', context.providerRef, 256),
    ('modelRef', context.modelRef, 256),
    ('policyRev', context.policyRev, 64),
  ]) {
    if (value != null &&
        (value.isEmpty ||
            value.length > max ||
            RegExp(r'[\x00-\x20\x7f]').hasMatch(value))) {
      return invalid('Invalid $label');
    }
  }
  final seen = <String>{};
  final normalizedBounds = <UsageBound>[];
  for (final bound in bounds) {
    if (!_validBare(bound.itemKey)) return invalid('Invalid item key');
    if (!seen.add(bound.itemKey)) return invalid('Duplicate item key');
    if (!_validBare(bound.metric, max: 64) ||
        !_validBare(bound.unit, max: 64)) {
      return invalid('Invalid usage unit');
    }
    if (!_validBare(bound.proofKind, max: 64) ||
        !_validBare(bound.proofVersion, max: 64)) {
      return invalid('Invalid usage proof');
    }
    if (bound.maxQuantity != null && bound.maxQuantity! < BigInt.zero) {
      return invalid('Usage bound must be non-negative');
    }
    normalizedBounds.add(bound);
  }
  final normalized = UsageAttemptContext(
    requestId: context.requestId,
    requestDigest: context.requestDigest,
    digestVersion: context.digestVersion,
    capability: context.capability,
    budgetLayer: context.budgetLayer,
    origin: context.origin,
    executor: context.executor,
    backend: context.backend,
    startedAtUtc: started.toUtc().toIso8601String(),
    taskId: context.taskId,
    rootTaskId: context.rootTaskId,
    stepId: context.stepId,
    attemptNo: context.attemptNo,
    providerRef: context.providerRef,
    modelRef: context.modelRef,
    policyRev: context.policyRev,
    allowDegradedLayer: context.allowDegradedLayer,
  );
  return Ok(
    UsageQuote(
      context: normalized,
      bounds: List<UsageBound>.unmodifiable(normalizedBounds),
    ),
  );
}

final class _BudgetConfig {
  const _BudgetConfig({
    required this.daily,
    required this.layerLimits,
    required this.capabilityLimits,
    required this.offsetMinutes,
  });

  final BigInt daily;
  final Map<BudgetLayer, BigInt> layerLimits;
  final Map<ProviderCapability, BigInt> capabilityLimits;
  final int offsetMinutes;
}

final class _DayInfo {
  const _DayInfo({
    required this.day,
    required this.offsetMinutes,
    this.zoneId,
    this.zoneRevision,
  });

  final String day;
  final int offsetMinutes;
  final String? zoneId;
  final String? zoneRevision;
}

enum _TokenMode { proven, notApplicable }

final class _NativeBound {
  const _NativeBound(this.bound, this.max);
  final UsageBound bound;

  /// Proven maximum, or null when the quantity is unbounded this round (the
  /// capabilityUnit bucket has no configured limit, so no hard limit depends
  /// on it and the attempt is still admitted with an unknown hold).
  final BigInt? max;
}

final class _BoundPlan {
  const _BoundPlan({
    required this.tokenMode,
    required this.tokenBound,
    required this.tokenProofKind,
    required this.tokenProofVersion,
    required this.native,
  });

  final _TokenMode tokenMode;
  final BigInt? tokenBound;
  final String tokenProofKind;
  final String? tokenProofVersion;
  final List<_NativeBound> native;
}

final class _AllocOutcome {
  const _AllocOutcome({
    required this.allocations,
    required this.requiredUnknown,
    required this.overBound,
    required this.changed,
  });

  final List<UsageAllocationRecord> allocations;
  final bool requiredUnknown;
  final bool overBound;
  final bool changed;
}

final class _LegacyValues {
  const _LegacyValues(this.input, this.output, this.total);
  final String input;
  final String output;
  final String total;
}

/// Unified accounting write service scoped to one owner and AI profile.
final class UsageAccounting {
  UsageAccounting.forOwner({
    required String ownerId,
    required AiId ai,
    required Database db,
    required Clock clock,
  }) : _ownerId = validateId(ownerId, kind: 'owner'),
       _ai = ai,
       _db = db,
       _clock = clock;

  final String _ownerId;
  final AiId _ai;
  final Database _db;
  final Clock _clock;
  final UsageAccountingStore _store = const UsageAccountingStore();

  /// Pure quote validation; the returned value can be passed to [reserveInTx].
  static Result<UsageQuote> quote(
    UsageAttemptContext context,
    List<UsageBound> bounds,
  ) => quoteUsage(context, bounds);

  Future<bool> _owns(Tx tx) async => (await tx.query(
    '''
SELECT p.id FROM ai_profile p
JOIN account a ON a.id = p.account_id AND a.kind = 'ai' AND a.disabled = 0
JOIN ai_operator o ON o.ai_id = a.id
JOIN account owner ON owner.id = o.operator_id AND owner.disabled = 0 AND owner.kind = 'human'
WHERE p.id = ? AND o.operator_id = ?
''',
    [_ai.value, _ownerId],
  )).isNotEmpty;

  Result<T> _hidden<T>() => err(FailureCode.notFound, 'AI identity not found');

  Future<_BudgetConfig?> _loadConfig(Tx tx) async {
    final rows = await tx.query(
      'SELECT * FROM usage_budget WHERE owner_id=? AND ai_id=?',
      [_ownerId, _ai.value],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final offset = row['offset_minutes'];
    if (offset is! int || offset < -840 || offset > 840) return null;
    try {
      final daily = _optionalDecimal(row['daily_tokens']);
      if (daily == null) return null;
      final layersRaw = jsonDecode(row['layer_limits']! as String) as Map;
      final capsRaw = jsonDecode(row['capability_limits']! as String) as Map;
      if (layersRaw.length != BudgetLayer.values.length ||
          capsRaw.length != ProviderCapability.values.length) {
        return null;
      }
      final layers = <BudgetLayer, BigInt>{};
      var layerSum = BigInt.zero;
      for (final layer in BudgetLayer.values) {
        final parsed = _optionalDecimal(layersRaw[layer.name]);
        if (parsed == null) return null;
        layers[layer] = parsed;
        layerSum += parsed;
      }
      final caps = <ProviderCapability, BigInt>{};
      var capSum = BigInt.zero;
      for (final capability in ProviderCapability.values) {
        final parsed = _optionalDecimal(capsRaw[capability.name]);
        if (parsed == null) return null;
        caps[capability] = parsed;
        capSum += parsed;
      }
      if (layerSum > daily || capSum > daily) return null;
      return _BudgetConfig(
        daily: daily,
        layerLimits: layers,
        capabilityLimits: caps,
        offsetMinutes: offset,
      );
    } catch (_) {
      return null;
    }
  }

  Future<_DayInfo> _dayInfo(
    Tx tx,
    DateTime startedAt,
    int budgetOffsetMinutes,
  ) async {
    // The shared T3 zone table is optional for hosts assembled without the
    // proactive/timezone migrations; the explicit budget offset still applies.
    final hasZoneTable = (await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='owner_ai_time_zones'",
    )).isNotEmpty;
    final zone = hasZoneTable
        ? await OwnerAiTimeZones.readInTx(tx, _ownerId, _ai.value)
        : null;
    final resolver = OwnerAiTimeZones.resolverFor(
      zone,
      legacyOffsetMinutes: budgetOffsetMinutes,
    );
    final offset = resolver.offsetMinutesAt(startedAt) ?? budgetOffsetMinutes;
    final day =
        resolver.localDayKey(startedAt) ??
        dayKey(startedAt.toUtc().add(Duration(minutes: offset)));
    return _DayInfo(
      day: day,
      offsetMinutes: offset,
      zoneId: zone?.timeZoneId,
      zoneRevision: zone?.zoneRevision.toString(),
    );
  }

  // --- Admission -------------------------------------------------------------

  /// Reserve every applicable bucket for [context] with [bounds] in one write
  /// transaction. Replay is checked before any budget decision.
  Future<Result<UsageReservation>> reserve(
    UsageAttemptContext context,
    List<UsageBound> bounds,
  ) async {
    final quoted = UsageAccounting.quote(context, bounds);
    if (quoted case Err<UsageQuote>(:final failure)) {
      return Err<UsageReservation>(failure);
    }
    return _db.transaction((tx) => reserveInTx(tx, quoted.value));
  }

  /// Reserve inside a caller-owned transaction. All policy checks happen
  /// before the first write; a refusal is recorded as a `noCharge` attempt
  /// with its closed reason and no holds, while replay/conflict/config errors
  /// write nothing.
  Future<Result<UsageReservation>> reserveInTx(Tx tx, UsageQuote quote) async {
    if (!await _owns(tx)) return _hidden<UsageReservation>();
    final context = quote.context;
    // Replay-first lookup: an existing identity is answered before any budget
    // check so a settled request is never hidden by later exhaustion.
    final existing = await _store.findAttempt(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: context.requestId,
    );
    if (existing != null) {
      if (existing.requestDigest == context.requestDigest &&
          existing.digestVersion == context.digestVersion) {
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
      return err<UsageReservation>(
        FailureCode.conflict,
        'Request ID payload conflict',
      );
    }
    final legacy = await _store.findLegacyRow(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: context.requestId,
    );
    if (legacy != null) {
      return err<UsageReservation>(
        FailureCode.conflict,
        'Request already began; legacy request cannot be replayed',
      );
    }
    final config = await _loadConfig(tx);
    if (config == null) {
      return err<UsageReservation>(
        FailureCode.budgetExhausted,
        'Budget configuration required',
        {'configurationRequired': true},
      );
    }
    final started = DateTime.parse(context.startedAtUtc).toUtc();
    final day = await _dayInfo(tx, started, config.offsetMinutes);
    final capability = ProviderCapability.values.byName(context.capability);
    final capabilityLimit = config.capabilityLimits[capability]!;
    final budgetLayer = BudgetLayer.values
        .where((l) => l.name == context.budgetLayer)
        .firstOrNull;

    final planResult = _planBounds(context, quote.bounds);
    if (planResult case Err<_BoundPlan>(:final failure)) {
      await _insertAttempt(
        tx,
        context,
        day,
        state: 'noCharge',
        reason: 'boundUnavailable',
        dispatchState: 'none',
      );
      return Err<UsageReservation>(failure);
    }
    final plan = planResult.value;

    // Legacy unknown/unbounded rows that have no attempt in the new ledger
    // block the capability they belong to plus the shared token buckets they
    // provably share (daily and the original layer). Native-unit attempts that
    // do not join the token pool stay usable unless their own capability is
    // the blocked one. Agent-origin rows expire 24 hours after their recorded
    // budget day, exactly like `usageReservationBlocks`.
    final now = _clock.now();
    final unknownScope = await _unknownBlockScope(tx, context, plan, now);
    if (unknownScope != null) {
      await _insertAttempt(
        tx,
        context,
        day,
        state: 'noCharge',
        reason: 'legacyUnknownUnbounded',
        dispatchState: 'none',
      );
      return err<UsageReservation>(
        FailureCode.unavailable,
        'Provider usage requires settlement or reconciliation',
        {
          'sourceUsageUnknown': true,
          'reason': 'legacyUnknownUnbounded',
          'scope': unknownScope,
        },
      );
    }

    final dailyUsed = await _bucketUsed(
      tx,
      kind: 'dailyTokens',
      period: day.day,
    );
    final capabilityUsed = await _bucketUsed(
      tx,
      kind: 'capabilityTokens',
      scope: capability.name,
      period: day.day,
    );
    final legacyRows = await _store.legacyHistoryForDay(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      budgetDay: day.day,
    );
    final dailyTotal = _sumLegacy(legacyRows, (row) => true, dailyUsed);
    final capabilityTotal = _sumLegacy(
      legacyRows,
      (row) => row.capability == capability.name,
      capabilityUsed,
    );
    final layerUsed = budgetLayer == null
        ? null
        : _sumLegacy(
            legacyRows,
            (row) => row.layer == budgetLayer.name,
            await _bucketUsed(
              tx,
              kind: 'layerTokens',
              scope: budgetLayer.name,
              period: day.day,
            ),
          );

    // Over-bound allocations stop their bucket for the recorded period until
    // a correction or reconciliation repairs the evidence. A native-unit
    // over-bound stops that capability; only token-joining attempts share the
    // daily/layer token buckets.
    final capabilityExceeded =
        await _hasExceeded(
          tx,
          kind: 'capabilityTokens',
          scope: capability.name,
          period: day.day,
        ) ||
        await _hasExceeded(
          tx,
          kind: 'capabilityUnit',
          scope: capability.name,
          period: day.day,
        );
    Future<Result<UsageReservation>> refuse(
      String reason,
      String message,
      FailureCode code,
      Map<String, Object?> details,
    ) async {
      await _insertAttempt(
        tx,
        context,
        day,
        state: 'noCharge',
        reason: reason,
        dispatchState: 'none',
      );
      return err<UsageReservation>(code, message, details);
    }

    if (plan.tokenMode == _TokenMode.notApplicable) {
      // Native-unit-only attempts do not consume the shared token buckets,
      // but a capability token limit of zero still refuses (existing guide
      // rule) and an over-bound native allocation stops the capability.
      if (capabilityLimit == BigInt.zero) {
        return refuse(
          'limitExceeded',
          'Recorded daily or capability budget exhausted',
          FailureCode.budgetExhausted,
          {'scope': 'capability'},
        );
      }
      if (capabilityExceeded) {
        return refuse(
          'evidenceConflict',
          'Recorded daily or capability budget exhausted',
          FailureCode.budgetExhausted,
          {'scope': 'capability', 'reason': 'evidenceConflict'},
        );
      }
    } else {
      // Token-joining attempt: a numeric hold only exists when the bound was
      // proven (plan.tokenMode == proven); otherwise `_planBounds` already
      // refused with boundUnavailable and zero hold.
      final bound = plan.tokenBound!;
      final dailyExceeded = await _hasExceeded(
        tx,
        kind: 'dailyTokens',
        period: day.day,
      );
      final layerExceeded = budgetLayer == null
          ? false
          : await _hasExceeded(
              tx,
              kind: 'layerTokens',
              scope: budgetLayer.name,
              period: day.day,
            );
      if (dailyExceeded) {
        return refuse(
          'evidenceConflict',
          'Recorded daily or capability budget exhausted',
          FailureCode.budgetExhausted,
          {'scope': 'daily', 'reason': 'evidenceConflict'},
        );
      }
      if (capabilityExceeded) {
        return refuse(
          'evidenceConflict',
          'Recorded daily or capability budget exhausted',
          FailureCode.budgetExhausted,
          {'scope': 'capability', 'reason': 'evidenceConflict'},
        );
      }
      if (layerExceeded) {
        return refuse(
          'evidenceConflict',
          'Recorded layer budget exceeded; reconciliation required',
          FailureCode.budgetExhausted,
          {'scope': 'layer', 'reason': 'evidenceConflict'},
        );
      }
      final dailyLimit = config.daily;
      final dailyBlocked =
          dailyTotal >= dailyLimit || dailyTotal + bound > dailyLimit;
      final capabilityBlocked =
          capabilityTotal >= capabilityLimit ||
          capabilityTotal + bound > capabilityLimit;
      if (dailyBlocked) {
        return refuse(
          'limitExceeded',
          'Recorded daily or capability budget exhausted',
          FailureCode.budgetExhausted,
          {'scope': 'daily'},
        );
      }
      if (capabilityBlocked) {
        return refuse(
          'limitExceeded',
          'Recorded daily or capability budget exhausted',
          FailureCode.budgetExhausted,
          {'scope': 'capability'},
        );
      }
      // Layer limits are degradation policy, not a hard stop. Agent-origin
      // attempts use their own legacy `agent` layer and skip this check.
      if (budgetLayer != null && context.origin != 'agent') {
        final layerLimit = config.layerLimits[budgetLayer]!;
        final used = layerUsed!;
        final degraded = used >= layerLimit || used + bound > layerLimit;
        if (degraded && !context.allowDegradedLayer) {
          return refuse(
            'limitExceeded',
            'Recorded layer budget exhausted; trusted gateway policy required',
            FailureCode.budgetExhausted,
            {'scope': 'layer', 'degradeLevel': DegradeLevel.degraded.name},
          );
        }
      }
    }

    // All checks passed: persist the attempt, its holds and its items in the
    // same transaction as the legacy pending projection.
    final attemptPk = await _insertAttempt(
      tx,
      context,
      day,
      state: 'reserved',
      reason: null,
      dispatchState: 'none',
    );
    await _insertAllocations(
      tx,
      attemptPk,
      context,
      day,
      plan,
      quote.bounds,
    );
    await _projectLegacyPendingIfNeeded(tx, attemptPk, context, day);
    return Ok(
      UsageReservation(
        requestId: context.requestId,
        revision: 1,
        acquired: true,
        state: 'reserved',
      ),
    );
  }

  Result<_BoundPlan> _planBounds(
    UsageAttemptContext context,
    List<UsageBound> bounds,
  ) {
    Result<_BoundPlan> unavailable() => err<_BoundPlan>(
      FailureCode.unavailable,
      'Provable usage bound required',
      {'reason': 'boundUnavailable', 'boundUnavailable': true},
    );
    final tokenBounds = bounds.where((b) => _isTokenUnit(b.unit)).toList();
    final nativeBounds = bounds.where((b) => !_isTokenUnit(b.unit)).toList();
    final native = <_NativeBound>[
      for (final bound in nativeBounds) _NativeBound(bound, bound.maxQuantity),
    ];
    final capability = context.capability;
    final isText =
        capability == 'chat' ||
        capability == 'chatFast' ||
        context.origin == 'agent';

    if (!isText) {
      // Media/image/native-unit attempts do not join the shared token buckets
      // this round (no conversion rule): token bounds are not used for holds,
      // only their own capabilityUnit buckets are recorded (limit-free).
      return Ok(
        _BoundPlan(
          tokenMode: _TokenMode.notApplicable,
          tokenBound: null,
          tokenProofKind: 'notApplicable',
          tokenProofVersion: null,
          native: native,
        ),
      );
    }

    // Text/agent attempts consume the shared token buckets, whose hard limits
    // depend on the token quantity. A numeric reservation is only possible
    // with a provable total bound (vendor total cap, or a proven input+output
    // and cache bound); otherwise refuse before dispatch with zero hold.
    final total = tokenBounds
        .where((b) => b.itemKey == 'total_tokens')
        .firstOrNull;
    if (total != null && total.maxQuantity != null) {
      return Ok(
        _BoundPlan(
          tokenMode: _TokenMode.proven,
          tokenBound: total.maxQuantity,
          tokenProofKind: total.proofKind,
          tokenProofVersion: total.proofVersion,
          native: native,
        ),
      );
    }
    final input = tokenBounds
        .where((b) => b.itemKey == 'input_tokens')
        .firstOrNull;
    final output = tokenBounds
        .where((b) => b.itemKey == 'output_tokens')
        .firstOrNull;
    final cacheRead = tokenBounds
        .where((b) => b.itemKey == 'cache_read_tokens')
        .firstOrNull;
    final cacheWrite = tokenBounds
        .where((b) => b.itemKey == 'cache_write_tokens')
        .firstOrNull;
    final provable =
        input?.maxQuantity != null &&
        output?.maxQuantity != null &&
        (cacheRead == null || cacheRead.maxQuantity != null) &&
        (cacheWrite == null || cacheWrite.maxQuantity != null);
    if (!provable) return unavailable();
    final sum =
        input!.maxQuantity! +
        output!.maxQuantity! +
        (cacheRead?.maxQuantity ?? BigInt.zero) +
        (cacheWrite?.maxQuantity ?? BigInt.zero);
    return Ok(
      _BoundPlan(
        tokenMode: _TokenMode.proven,
        tokenBound: sum,
        tokenProofKind: 'combined_tokens',
        tokenProofVersion: _joinVersions([
          input,
          output,
          ?cacheRead,
          ?cacheWrite,
        ]),
        native: native,
      ),
    );
  }

  String _joinVersions(List<UsageBound> bounds) {
    final versions = bounds.map((b) => b.proofVersion).toSet().toList()..sort();
    return versions.join('+');
  }

  /// Legacy unknown/unbounded rows that have no matching attempt are the only
  /// source of fail-closed unknown exposure (new text/agent attempts without a
  /// provable bound are refused with `boundUnavailable` and hold nothing).
  ///
  /// Returns the blocked scope (`capability`, `daily` or null). A row blocks
  /// its own capability in every case. For token-joining attempts (text and
  /// agent) it also blocks the shared daily token bucket (and the original
  /// layer bucket when the row carries that layer); native-unit-only attempts
  /// do not join the token pool, so independent media pools stay usable.
  Future<String?> _unknownBlockScope(
    Tx tx,
    UsageAttemptContext context,
    _BoundPlan plan,
    DateTime now,
  ) async {
    final rows = await _store.legacyUnknownRows(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
    );
    final active = rows
        .where(
          (row) => usageReservationBlocks(
            layer: row.layer,
            budgetDay: row.budgetDay,
            offsetMinutes: row.offsetMinutes,
            now: now,
          ),
        )
        .toList(growable: false);
    if (active.isEmpty) return null;
    final capabilityBlocked = active.any(
      (row) => row.capability == context.capability,
    );
    if (plan.tokenMode != _TokenMode.proven) {
      return capabilityBlocked ? 'capability' : null;
    }
    if (capabilityBlocked) return 'capability';
    // Even a row recorded for another capability shares the AI's daily token
    // bucket (all legacy metered writers charged tokens there).
    return 'daily';
  }

  Future<BigInt> _bucketUsed(
    Tx tx, {
    required String kind,
    String? scope,
    required String period,
  }) async {
    final rows = await _store.allocationsInScope(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      bucketKind: kind,
      scope: scope,
      period: period,
    );
    var total = BigInt.zero;
    for (final row in rows) {
      total += _decimalOrZero(row['charged']);
      total += _decimalOrZero(row['remaining_hold']);
    }
    return total;
  }

  BigInt _sumLegacy(
    List<LegacyLedgerRow> rows,
    bool Function(LegacyLedgerRow) include,
    BigInt base,
  ) {
    var total = base;
    for (final row in rows) {
      if (row.sourceUsageUnknown != 0) continue;
      if (!include(row)) continue;
      total += _optionalDecimal(row.totalTokens) ?? BigInt.zero;
    }
    return total;
  }

  Future<bool> _hasExceeded(
    Tx tx, {
    required String kind,
    String? scope,
    required String period,
  }) async {
    final rows = await _store.allocationsInScope(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      bucketKind: kind,
      scope: scope,
      period: period,
    );
    return rows.any((row) => row['state'] == 'exceeded');
  }

  Future<int> _insertAttempt(
    Tx tx,
    UsageAttemptContext context,
    _DayInfo day, {
    required String state,
    required String? reason,
    required String dispatchState,
  }) async {
    final id = await _store.insertAttempt(
      tx,
      UsageAttemptRecord(
        ownerId: _ownerId,
        aiId: _ai.value,
        requestId: context.requestId,
        taskId: context.taskId,
        rootTaskId: context.rootTaskId,
        stepId: context.stepId,
        attemptNo: context.attemptNo,
        requestDigest: context.requestDigest,
        digestVersion: context.digestVersion,
        capability: context.capability,
        budgetLayer: context.budgetLayer,
        origin: context.origin,
        executor: context.executor,
        backend: context.backend,
        providerRef: context.providerRef,
        modelRef: context.modelRef,
        policyRev: context.policyRev,
        startedAtUtc: context.startedAtUtc,
        budgetDay: day.day,
        zoneId: day.zoneId,
        offsetMinutes: day.offsetMinutes,
        zoneRevision: day.zoneRevision,
        dispatchState: dispatchState,
        state: state,
        reason: reason,
        revision: 1,
      ),
    );
    return id;
  }

  Future<void> _insertAllocations(
    Tx tx,
    int attemptPk,
    UsageAttemptContext context,
    _DayInfo day,
    _BoundPlan plan,
    List<UsageBound> bounds,
  ) async {
    final capability = context.capability;
    final agent = context.origin == 'agent';
    UsageAllocationRecord allocation({
      required String bucketId,
      required String kind,
      required String scope,
      String? initialBound,
      required String proofKind,
      String? proofVersion,
    }) => UsageAllocationRecord(
      bucketId: bucketId,
      bucketKind: kind,
      scope: scope,
      period: day.day,
      initialBound: initialBound,
      remainingHold: initialBound,
      charged: null,
      proofKind: proofKind,
      proofVersion: proofVersion,
      state: 'held',
    );
    // Shared token buckets are only held/charged by token-joining attempts
    // (text and agent with a proven total bound). Media/image attempts never
    // join them this round; only their own native-unit buckets are recorded.
    if (plan.tokenMode == _TokenMode.proven) {
      final tokenInitial = plan.tokenBound!.toString();
      final tokenKind = plan.tokenProofKind;
      final tokenVersion = plan.tokenProofVersion;
      await _store.upsertAllocation(
        tx,
        attemptPk,
        allocation(
          bucketId: 'dailyTokens|${day.day}',
          kind: 'dailyTokens',
          scope: _ai.value,
          initialBound: tokenInitial,
          proofKind: tokenKind,
          proofVersion: tokenVersion,
        ),
      );
      await _store.upsertAllocation(
        tx,
        attemptPk,
        allocation(
          bucketId: 'capabilityTokens|$capability|${day.day}',
          kind: 'capabilityTokens',
          scope: capability,
          initialBound: tokenInitial,
          proofKind: tokenKind,
          proofVersion: tokenVersion,
        ),
      );
      if (!agent) {
        final layer = BudgetLayer.values
            .where((l) => l.name == context.budgetLayer)
            .firstOrNull;
        if (layer != null) {
          await _store.upsertAllocation(
            tx,
            attemptPk,
            allocation(
              bucketId: 'layerTokens|${layer.name}|${day.day}',
              kind: 'layerTokens',
              scope: layer.name,
              initialBound: tokenInitial,
              proofKind: tokenKind,
              proofVersion: tokenVersion,
            ),
          );
        }
      }
    }
    for (final native in plan.native) {
      final bound = native.bound;
      await _store.upsertAllocation(
        tx,
        attemptPk,
        allocation(
          bucketId:
              'capabilityUnit|$capability|${bound.metric}|${bound.unit}|${bound.itemKey}|${day.day}',
          kind: 'capabilityUnit',
          scope: capability,
          initialBound: native.max?.toString(),
          proofKind: bound.proofKind,
          proofVersion: bound.proofVersion,
        ),
      );
    }
    // Seed unknown items for every declared bound so unknown is explicit and
    // can never be mistaken for a zero actual.
    for (final bound in bounds) {
      await _store.upsertItem(
        tx,
        attemptPk,
        UsageItemRecord(
          itemKey: bound.itemKey,
          metric: bound.metric,
          unit: bound.unit,
          status: 'unknown',
        ),
      );
    }
  }

  // --- Dispatch --------------------------------------------------------------

  Future<Result<UsageReservation>> claimDispatch(
    String requestId, {
    required int expectedRevision,
  }) => _db.transaction(
    (tx) => claimDispatchInTx(
      tx,
      requestId,
      expectedRevision: expectedRevision,
    ),
  );

  /// Conditional hand-off. Only the caller whose claim transitions the attempt
  /// from `none` to `handedOff` at the expected revision may dispatch.
  Future<Result<UsageReservation>> claimDispatchInTx(
    Tx tx,
    String requestId, {
    required int expectedRevision,
  }) async {
    if (!await _owns(tx)) return _hidden<UsageReservation>();
    if (!_validRequestId(requestId)) {
      return err<UsageReservation>(FailureCode.invalidArgument, 'Invalid request ID');
    }
    final attempt = await _store.findAttempt(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: requestId,
    );
    if (attempt == null) {
      return err<UsageReservation>(
        FailureCode.notFound,
        'Request must begin before dispatch',
      );
    }
    if (attempt.state != 'reserved' || attempt.dispatchState != 'none') {
      return Ok(
        UsageReservation(
          requestId: requestId,
          revision: attempt.revision,
          acquired: false,
          state: attempt.state,
          reason: 'replay',
        ),
      );
    }
    if (attempt.revision != expectedRevision) {
      return err<UsageReservation>(
        FailureCode.conflict,
        'Usage request revision changed',
      );
    }
    final revision = attempt.revision + 1;
    await _store.updateAttemptState(
      tx,
      attemptPk: attempt.attemptPk!,
      dispatchState: 'handedOff',
      state: 'reserved',
      reason: attempt.reason,
      revision: revision,
    );
    return Ok(
      UsageReservation(
        requestId: requestId,
        revision: revision,
        acquired: true,
        state: 'reserved',
      ),
    );
  }

  // --- Receipts --------------------------------------------------------------

  Future<Result<void>> applyReceipt(
    String requestId,
    UsageEvidence evidence,
  ) => _db.transaction(
    (tx) => applyReceiptInTx(tx, requestId, evidence),
  );

  /// Apply provider/device evidence on the original request day. Event replay
  /// (same attempt, evidence source, event id and revision) is idempotent;
  /// the same event with different content is a conflict and changes nothing.
  Future<Result<void>> applyReceiptInTx(
    Tx tx,
    String requestId,
    UsageEvidence evidence,
  ) async {
    if (!await _owns(tx)) return _hidden<void>();
    if (!_validRequestId(requestId)) {
      return err<void>(FailureCode.invalidArgument, 'Invalid request ID');
    }
    final attempt = await _store.findAttempt(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: requestId,
    );
    if (attempt == null) {
      return err<void>(
        FailureCode.notFound,
        'Request must begin before usage settlement',
      );
    }
    if (!_finalities.contains(evidence.finality)) {
      return err<void>(FailureCode.invalidArgument, 'Invalid evidence finality');
    }
    if (!_validBare(evidence.evidenceSource, max: 64)) {
      return err<void>(
        FailureCode.invalidArgument,
        'Invalid evidence source',
      );
    }
    final eventId = evidence.eventId ?? '';
    if (eventId.isNotEmpty && !_validPrintable(eventId, max: 256)) {
      return err<void>(FailureCode.invalidArgument, 'Invalid receipt event ID');
    }
    if (evidence.revision < 1 || evidence.revision > 1000000000) {
      return err<void>(FailureCode.invalidArgument, 'Invalid receipt revision');
    }
    if (evidence.noChargeProof != null &&
        !_validPrintable(evidence.noChargeProof!, max: 256)) {
      return err<void>(
        FailureCode.invalidArgument,
        'Invalid no-charge proof',
      );
    }
    String? providerRequestRef;
    if (evidence.providerRequestRef != null) {
      if (!_validRequestId(evidence.providerRequestRef!)) {
        return err<void>(
          FailureCode.invalidArgument,
          'Invalid provider request reference',
        );
      }
      providerRequestRef = evidence.providerRequestRef;
    }
    if (evidence.payloadDigest != null &&
        !_validPrintable(evidence.payloadDigest!, max: 256)) {
      return err<void>(
        FailureCode.invalidArgument,
        'Invalid evidence payload digest',
      );
    }

    final existingItems = await _store.itemsForAttempt(
      tx,
      attempt.attemptPk!,
    );
    final seen = <String>{};
    for (final item in evidence.items) {
      if (!_validBare(item.itemKey) ||
          !_validBare(item.metric, max: 64) ||
          !_validBare(item.unit, max: 64)) {
        return err<void>(
          FailureCode.invalidArgument,
          'Invalid measured usage item',
        );
      }
      if (!seen.add(item.itemKey)) {
        return err<void>(
          FailureCode.invalidArgument,
          'Duplicate measured usage item',
        );
      }
      if (item.actual != null && item.actual! < BigInt.zero) {
        return err<void>(
          FailureCode.invalidArgument,
          'Negative measured usage',
        );
      }
      if (item.currency != null &&
          !RegExp(r'^[A-Z]{3}$').hasMatch(item.currency!)) {
        return err<void>(
          FailureCode.invalidArgument,
          'Invalid usage currency',
        );
      }
      for (final value in [
        item.source,
        item.confidence,
        item.tariffVersion,
        item.conversionVersion,
        item.roundingRule,
        item.status,
      ]) {
        if (value != null && !_validBare(value, max: 64)) {
          return err<void>(
            FailureCode.invalidArgument,
            'Invalid measured usage attribute',
          );
        }
      }
    }
    // Conflict checks against already-known items are read-only; nothing is
    // written until all checks (including the receipt guard) pass.
    final merged = <String, UsageItemRecord>{
      for (final item in existingItems) item.itemKey: item,
    };
    for (final item in evidence.items) {
      final prior = merged[item.itemKey];
      if (prior != null) {
        if (prior.metric != item.metric || !_sameUnit(prior.unit, item.unit)) {
          return err<void>(FailureCode.conflict, 'Usage item unit conflict');
        }
        if (prior.currency != null &&
            item.currency != null &&
            prior.currency != item.currency) {
          return err<void>(
            FailureCode.conflict,
            'Usage item currency conflict',
          );
        }
      }
      final actual = item.actual?.toString() ?? prior?.actual;
      merged[item.itemKey] = UsageItemRecord(
        itemKey: item.itemKey,
        metric: item.metric,
        unit: item.unit,
        actual: actual,
        source: item.source ?? prior?.source,
        confidence: item.confidence ?? prior?.confidence,
        currency: item.currency ?? prior?.currency,
        tariffVersion: item.tariffVersion ?? prior?.tariffVersion,
        conversionVersion: item.conversionVersion ?? prior?.conversionVersion,
        roundingRule: item.roundingRule ?? prior?.roundingRule,
        status:
            item.status ??
            (item.actual != null ? 'known' : prior?.status ?? 'unknown'),
      );
    }
    final mergedItems = merged.values.toList()
      ..sort((a, b) => a.itemKey.compareTo(b.itemKey));

    final digest = evidence.payloadDigest ?? _evidenceDigest(evidence);
    final priorRevision = attempt.revision;
    final priorReceipt = await _store.findReceipt(
      tx,
      attemptPk: attempt.attemptPk!,
      evidenceSource: evidence.evidenceSource,
      eventId: eventId,
      revision: evidence.revision,
    );
    if (priorReceipt != null) {
      if (priorReceipt.payloadDigest == digest) {
        if (providerRequestRef != null &&
            attempt.providerRequestRef == null) {
          await _store.updateProviderRequestRef(
            tx,
            attemptPk: attempt.attemptPk!,
            providerRequestRef: providerRequestRef,
          );
        }
        return const Ok(null);
      }
      return err<void>(FailureCode.conflict, 'Receipt event payload conflict');
    }
    if (attempt.state == 'noCharge') {
      return err<void>(
        FailureCode.conflict,
        'Usage attempt is already closed as no charge',
      );
    }

    final nowIso = _clock.now().toUtc().toIso8601String();
    final newRevision = priorRevision + 1;

    Future<void> writeItems() async {
      for (final item in mergedItems) {
        await _store.upsertItem(tx, attempt.attemptPk!, item);
      }
    }

    if (evidence.noChargeProof != null) {
      await writeItems();
      await _releaseAllocations(tx, attempt.attemptPk!, charged: '0');
      await _store.updateAttemptState(
        tx,
        attemptPk: attempt.attemptPk!,
        dispatchState: 'finished',
        state: 'noCharge',
        reason: null,
        revision: newRevision,
        providerRequestRef: providerRequestRef,
      );
      await _store.insertReceipt(
        tx,
        attempt.attemptPk!,
        UsageReceiptRecord(
          evidenceSource: evidence.evidenceSource,
          eventId: eventId,
          revision: evidence.revision,
          payloadDigest: digest,
          kind: 'noCharge',
          receivedAt: nowIso,
          reason: evidence.noChargeProof,
          actor: evidence.evidenceSource,
          priorRevision: priorRevision,
        ),
      );
      await _deleteLegacyPending(tx, attempt);
      return const Ok(null);
    }

    final existingAllocations = await _store.allocationsForAttempt(
      tx,
      attempt.attemptPk!,
    );
    final finality = evidence.finality;
    final mode = finality == 'final'
        ? 'final'
        : finality == 'partial'
        ? 'partial'
        : 'unknown';
    final outcome = _computeAllocations(
      allocations: existingAllocations,
      items: mergedItems,
      mode: mode,
    );
    String nextState;
    String? nextReason;
    String nextDispatch;
    switch (finality) {
      case 'final':
        nextDispatch = 'finished';
        if (outcome.requiredUnknown) {
          nextState = 'pendingReview';
          nextReason = outcome.overBound
              ? 'evidenceConflict'
              : 'awaitingReceipt';
        } else {
          nextState = 'settled';
          nextReason = outcome.overBound ? 'evidenceConflict' : null;
        }
      case 'partial':
        nextState = 'reserved';
        nextDispatch = 'handedOff';
        nextReason = outcome.overBound
            ? 'evidenceConflict'
            : (attempt.reason == 'legacyUnknownUnbounded'
                  ? 'legacyUnknownUnbounded'
                  : null);
      default:
        nextState = 'pendingReview';
        nextDispatch = 'finished';
        nextReason = outcome.overBound
            ? 'evidenceConflict'
            : 'awaitingReceipt';
    }
    await writeItems();
    for (final allocation in outcome.allocations) {
      await _store.upsertAllocation(tx, attempt.attemptPk!, allocation);
    }
    await _store.updateAttemptState(
      tx,
      attemptPk: attempt.attemptPk!,
      dispatchState: nextDispatch,
      state: nextState,
      reason: nextReason,
      revision: newRevision,
      providerRequestRef: providerRequestRef,
    );
    final kind = finality == 'final' && nextState == 'settled'
        ? 'settle'
        : 'partial';
    await _store.insertReceipt(
      tx,
      attempt.attemptPk!,
      UsageReceiptRecord(
        evidenceSource: evidence.evidenceSource,
        eventId: eventId,
        revision: evidence.revision,
        payloadDigest: digest,
        kind: kind,
        receivedAt: nowIso,
        reason: evidence.noChargeProof,
        actor: evidence.evidenceSource,
        priorRevision: priorRevision,
      ),
    );
    await _projectLegacyForState(
      tx,
      attempt,
      mergedItems,
      state: nextState,
      finalEvidence: finality == 'final',
    );
    return const Ok(null);
  }

  // --- Uncertainty / release -------------------------------------------------

  Future<Result<void>> markUncertain(
    String requestId, {
    required String reason,
  }) => _db.transaction(
    (tx) => markUncertainInTx(tx, requestId, reason: reason),
  );

  /// Freeze the unverified remainder on the original request day. Idempotent
  /// while already `pendingReview`; a settled or no-charge attempt is closed.
  Future<Result<void>> markUncertainInTx(
    Tx tx,
    String requestId, {
    required String reason,
  }) async {
    if (!await _owns(tx)) return _hidden<void>();
    if (!_validRequestId(requestId)) {
      return err<void>(FailureCode.invalidArgument, 'Invalid request ID');
    }
    if (!_validPrintable(reason, max: 200)) {
      return err<void>(FailureCode.invalidArgument, 'Invalid uncertainty reason');
    }
    final attempt = await _store.findAttempt(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: requestId,
    );
    if (attempt == null) {
      return err<void>(FailureCode.notFound, 'Usage request not found');
    }
    if (attempt.state == 'pendingReview') return const Ok(null);
    if (attempt.state == 'settled' || attempt.state == 'noCharge') {
      return err<void>(
        FailureCode.conflict,
        'Usage attempt is already closed',
      );
    }
    final nowIso = _clock.now().toUtc().toIso8601String();
    final priorRevision = attempt.revision;
    final newRevision = priorRevision + 1;
    await _store.updateAttemptState(
      tx,
      attemptPk: attempt.attemptPk!,
      dispatchState: 'finished',
      state: 'pendingReview',
      reason: 'awaitingReceipt',
      revision: newRevision,
    );
    await _store.insertReceipt(
      tx,
      attempt.attemptPk!,
      UsageReceiptRecord(
        evidenceSource: 'host',
        eventId: 'local:uncertain:$newRevision',
        revision: newRevision,
        payloadDigest: _sha256('uncertain|$reason'),
        kind: 'reconcile',
        receivedAt: nowIso,
        reason: reason,
        actor: 'host',
        priorRevision: priorRevision,
      ),
    );
    await _ensureLegacyPending(tx, attempt);
    return const Ok(null);
  }

  Future<Result<void>> confirmNoCharge(
    String requestId, {
    required String reason,
    String? proofRef,
  }) => _db.transaction(
    (tx) => confirmNoChargeInTx(
      tx,
      requestId,
      reason: reason,
      proofRef: proofRef,
    ),
  );

  /// Release every hold with explicit no-charge proof. Idempotent once
  /// `noCharge`; a settled attempt is never reversed by this call.
  Future<Result<void>> confirmNoChargeInTx(
    Tx tx,
    String requestId, {
    required String reason,
    String? proofRef,
  }) async {
    if (!await _owns(tx)) return _hidden<void>();
    if (!_validRequestId(requestId)) {
      return err<void>(FailureCode.invalidArgument, 'Invalid request ID');
    }
    if (!_validPrintable(reason, max: 200)) {
      return err<void>(FailureCode.invalidArgument, 'Invalid no-charge reason');
    }
    if (proofRef != null && !_validPrintable(proofRef, max: 256)) {
      return err<void>(FailureCode.invalidArgument, 'Invalid no-charge proof');
    }
    final attempt = await _store.findAttempt(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: requestId,
    );
    if (attempt == null) {
      return err<void>(FailureCode.notFound, 'Usage request not found');
    }
    if (attempt.state == 'noCharge') return const Ok(null);
    if (attempt.state == 'settled') {
      return err<void>(FailureCode.conflict, 'Usage already settled');
    }
    final nowIso = _clock.now().toUtc().toIso8601String();
    final priorRevision = attempt.revision;
    final newRevision = priorRevision + 1;
    await _releaseAllocations(tx, attempt.attemptPk!, charged: '0');
    await _store.updateAttemptState(
      tx,
      attemptPk: attempt.attemptPk!,
      dispatchState: 'finished',
      state: 'noCharge',
      reason: null,
      revision: newRevision,
    );
    await _store.insertReceipt(
      tx,
      attempt.attemptPk!,
      UsageReceiptRecord(
        evidenceSource: 'host',
        eventId: 'local:noCharge:$newRevision',
        revision: newRevision,
        payloadDigest: _sha256('noCharge|$reason|${proofRef ?? ''}'),
        kind: 'noCharge',
        receivedAt: nowIso,
        reason: proofRef == null ? reason : '$reason|$proofRef',
        actor: 'host',
        priorRevision: priorRevision,
      ),
    );
    await _deleteLegacyPending(tx, attempt);
    return const Ok(null);
  }

  // --- Repair ----------------------------------------------------------------

  Future<Result<void>> reconcile(String requestId) => _db.transaction(
    (tx) => reconcileInTx(tx, requestId),
  );

  /// Idempotent repair from durable items and state. It never turns unknown
  /// into zero and never releases a pending hold without a receipt.
  Future<Result<void>> reconcileInTx(Tx tx, String requestId) async {
    if (!await _owns(tx)) return _hidden<void>();
    if (!_validRequestId(requestId)) {
      return err<void>(FailureCode.invalidArgument, 'Invalid request ID');
    }
    final attempt = await _store.findAttempt(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: requestId,
    );
    if (attempt == null) {
      return err<void>(FailureCode.notFound, 'Usage request not found');
    }
    final items = await _store.itemsForAttempt(tx, attempt.attemptPk!);
    final existing = await _store.allocationsForAttempt(
      tx,
      attempt.attemptPk!,
    );
    if (attempt.state == 'noCharge') {
      var changed = false;
      final updated = <UsageAllocationRecord>[];
      for (final allocation in existing) {
        final next = UsageAllocationRecord(
          attemptPk: allocation.attemptPk,
          bucketId: allocation.bucketId,
          bucketKind: allocation.bucketKind,
          scope: allocation.scope,
          period: allocation.period,
          initialBound: allocation.initialBound,
          remainingHold: '0',
          charged: '0',
          proofKind: allocation.proofKind,
          proofVersion: allocation.proofVersion,
          state: 'released',
        );
        if (allocation.charged != '0' ||
            allocation.remainingHold != '0' ||
            allocation.state != 'released') {
          changed = true;
        }
        updated.add(next);
      }
      if (changed) {
        for (final allocation in updated) {
          await _store.upsertAllocation(tx, attempt.attemptPk!, allocation);
        }
        await _store.updateAttemptState(
          tx,
          attemptPk: attempt.attemptPk!,
          dispatchState: 'finished',
          state: 'noCharge',
          reason: null,
          revision: attempt.revision + 1,
        );
        await _insertRepairReceipt(
          tx,
          attempt,
          priorRevision: attempt.revision,
          detail: 'reconcile_noCharge',
        );
      }
      await _deleteLegacyPending(tx, attempt);
      return const Ok(null);
    }
    final mode = attempt.state == 'settled'
        ? 'final'
        : attempt.state == 'pendingReview'
        ? 'unknown'
        : 'partial';
    final outcome = _computeAllocations(
      allocations: existing,
      items: items,
      mode: mode,
    );
    var nextState = attempt.state;
    String? nextReason = attempt.reason;
    if (attempt.state == 'settled') {
      if (outcome.requiredUnknown) {
        nextState = 'pendingReview';
        nextReason = 'awaitingReceipt';
      } else {
        nextReason = outcome.overBound ? 'evidenceConflict' : null;
      }
    } else if (attempt.state == 'pendingReview') {
      nextReason = outcome.overBound ? 'evidenceConflict' : 'awaitingReceipt';
    } else {
      nextReason = outcome.overBound
          ? 'evidenceConflict'
          : (attempt.reason == 'legacyUnknownUnbounded'
                ? 'legacyUnknownUnbounded'
                : null);
    }
    final changed =
        outcome.changed ||
        nextState != attempt.state ||
        nextReason != attempt.reason;
    if (changed) {
      for (final allocation in outcome.allocations) {
        await _store.upsertAllocation(tx, attempt.attemptPk!, allocation);
      }
      await _store.updateAttemptState(
        tx,
        attemptPk: attempt.attemptPk!,
        dispatchState: nextState == 'reserved'
            ? (attempt.dispatchState == 'none' ? 'none' : 'handedOff')
            : 'finished',
        state: nextState,
        reason: nextReason,
        revision: attempt.revision + 1,
      );
      await _insertRepairReceipt(
        tx,
        attempt,
        priorRevision: attempt.revision,
        detail: 'reconcile',
      );
    }
    await _projectLegacyForState(
      tx,
      attempt,
      items,
      state: nextState,
      finalEvidence: false,
    );
    return const Ok(null);
  }

  Future<void> _insertRepairReceipt(
    Tx tx,
    UsageAttemptRecord attempt, {
    required int priorRevision,
    required String detail,
  }) async {
    final revision = priorRevision + 1;
    await _store.insertReceipt(
      tx,
      attempt.attemptPk!,
      UsageReceiptRecord(
        evidenceSource: 'host',
        eventId: 'local:$detail:$revision',
        revision: revision,
        payloadDigest: _sha256('$detail|$priorRevision'),
        kind: 'reconcile',
        receivedAt: _clock.now().toUtc().toIso8601String(),
        reason: detail,
        actor: 'host',
        priorRevision: priorRevision,
      ),
    );
  }

  // --- Legacy projection -----------------------------------------------------

  _LegacyValues? _legacyValues(
    String capability,
    String? origin,
    List<UsageItemRecord> items,
  ) {
    if (capability == 'imageGen') {
      BigInt? images;
      for (final item in items) {
        final unit = item.unit.toLowerCase();
        if (_imageUnits.contains(unit)) {
          final actual = _optionalDecimal(item.actual);
          if (actual == null) return null;
          images = (images ?? BigInt.zero) + actual;
        }
      }
      if (images == null) return null;
      final text = images.toString();
      return _LegacyValues('0', text, text);
    }
    if (capability == 'chat' || capability == 'chatFast') {
      final input = _actualOf(items, 'input_tokens');
      final output = _actualOf(items, 'output_tokens');
      final total = _actualOf(items, 'total_tokens');
      if (input == null || output == null || total == null) return null;
      if (input + output != total) return null;
      return _LegacyValues(
        input.toString(),
        output.toString(),
        total.toString(),
      );
    }
    return null;
  }

  _LegacyValues? _legacyValuesForAttempt(
    UsageAttemptRecord attempt,
    List<UsageItemRecord> items,
  ) {
    final agent = attempt.origin == 'agent';
    if (agent) {
      if (attempt.capability != 'chat') return null;
      final input = _actualOf(items, 'input_tokens');
      final output = _actualOf(items, 'output_tokens');
      final cacheRead = _actualOrZeroIfAbsent(items, 'cache_read_tokens');
      final cacheWrite = _actualOrZeroIfAbsent(items, 'cache_write_tokens');
      final total = _actualOf(items, 'total_tokens');
      if (input == null || output == null || total == null) return null;
      if (cacheRead == null || cacheWrite == null) return null;
      final folded = input + cacheRead + cacheWrite;
      if (folded + output != total) return null;
      return _LegacyValues(
        folded.toString(),
        output.toString(),
        total.toString(),
      );
    }
    return _legacyValues(attempt.capability, attempt.origin, items);
  }

  bool _projectsLegacy(UsageAttemptRecord attempt) =>
      attempt.capability == 'chat' ||
      attempt.capability == 'chatFast' ||
      attempt.capability == 'imageGen' ||
      (attempt.origin == 'agent' && attempt.capability == 'chat');

  String _legacyLayer(UsageAttemptRecord attempt) =>
      attempt.origin == 'agent' ? agentUsageLayer : attempt.budgetLayer;

  String _legacyCapability(UsageAttemptRecord attempt) =>
      attempt.origin == 'agent' ? 'chat' : attempt.capability;

  Future<void> _projectLegacyPendingIfNeeded(
    Tx tx,
    int attemptPk,
    UsageAttemptContext context,
    _DayInfo day,
  ) async {
    final projects =
        context.capability == 'chat' ||
        context.capability == 'chatFast' ||
        context.capability == 'imageGen' ||
        (context.origin == 'agent' && context.capability == 'chat');
    if (!projects) return;
    final layer = context.origin == 'agent' ? 'agent' : context.budgetLayer;
    final capability = context.origin == 'agent'
        ? 'chat'
        : context.capability;
    await _store.insertLegacyPending(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: context.requestId,
      budgetDay: day.day,
      offsetMinutes: day.offsetMinutes,
      layer: layer,
      capability: capability,
    );
  }

  Future<void> _ensureLegacyPending(
    Tx tx,
    UsageAttemptRecord attempt,
  ) async {
    if (!_projectsLegacy(attempt)) return;
    final row = await _store.findLegacyRow(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: attempt.requestId,
    );
    if (row != null) return;
    await _store.insertLegacyPending(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: attempt.requestId,
      budgetDay: attempt.budgetDay,
      offsetMinutes: attempt.offsetMinutes ?? 0,
      layer: _legacyLayer(attempt),
      capability: _legacyCapability(attempt),
    );
  }

  Future<void> _deleteLegacyPending(
    Tx tx,
    UsageAttemptRecord attempt,
  ) async {
    if (!_projectsLegacy(attempt)) return;
    await _store.deleteLegacyPending(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: attempt.requestId,
    );
  }

  Future<void> _projectLegacyForState(
    Tx tx,
    UsageAttemptRecord attempt,
    List<UsageItemRecord> items, {
    required String state,
    required bool finalEvidence,
  }) async {
    if (!_projectsLegacy(attempt)) return;
    if (state == 'noCharge') {
      await _deleteLegacyPending(tx, attempt);
      return;
    }
    final values = _legacyValuesForAttempt(attempt, items);
    if (values == null) {
      await _ensureLegacyPending(tx, attempt);
      return;
    }
    // Only a terminal settlement (or a final receipt whose token projection is
    // complete) may settle the legacy row; partial/uncertain evidence keeps it
    // pending so old readers stay fail-closed.
    if (state != 'settled' && !finalEvidence) {
      await _ensureLegacyPending(tx, attempt);
      return;
    }
    final row = await _store.findLegacyRow(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      requestId: attempt.requestId,
    );
    if (row == null) {
      await _store.insertLegacySettled(
        tx,
        ownerId: _ownerId,
        aiId: _ai.value,
        requestId: attempt.requestId,
        budgetDay: attempt.budgetDay,
        offsetMinutes: attempt.offsetMinutes ?? 0,
        layer: _legacyLayer(attempt),
        capability: _legacyCapability(attempt),
        input: values.input,
        output: values.output,
        total: values.total,
      );
      return;
    }
    if (row['source_usage_unknown'] == 1) {
      await _store.settleLegacyPending(
        tx,
        ownerId: _ownerId,
        aiId: _ai.value,
        requestId: attempt.requestId,
        input: values.input,
        output: values.output,
        total: values.total,
      );
      return;
    }
    if (row['input_tokens'] != values.input ||
        row['output_tokens'] != values.output ||
        row['total_tokens'] != values.total) {
      await _store.updateLegacySettled(
        tx,
        ownerId: _ownerId,
        aiId: _ai.value,
        requestId: attempt.requestId,
        input: values.input,
        output: values.output,
        total: values.total,
      );
    }
  }

  // --- Bucket arithmetic -----------------------------------------------------

  Future<void> _releaseAllocations(
    Tx tx,
    int attemptPk, {
    required String charged,
  }) async {
    final allocations = await _store.allocationsForAttempt(tx, attemptPk);
    for (final allocation in allocations) {
      await _store.upsertAllocation(
        tx,
        attemptPk,
        UsageAllocationRecord(
          attemptPk: allocation.attemptPk,
          bucketId: allocation.bucketId,
          bucketKind: allocation.bucketKind,
          scope: allocation.scope,
          period: allocation.period,
          initialBound: allocation.initialBound,
          remainingHold: '0',
          charged: charged,
          proofKind: allocation.proofKind,
          proofVersion: allocation.proofVersion,
          state: 'released',
        ),
      );
    }
  }

  /// Actual token total for a token-joining attempt (text/agent). Total wins;
  /// otherwise input+output plus any cache items (cache items that exist but
  /// are still unknown make the total unknown, never zero).
  BigInt? _tokenActual(List<UsageItemRecord> items) {
    final total = _actualOf(items, 'total_tokens');
    if (total != null) return total;
    final input = _actualOf(items, 'input_tokens');
    final output = _actualOf(items, 'output_tokens');
    final cacheRead = _actualOrZeroIfAbsent(items, 'cache_read_tokens');
    final cacheWrite = _actualOrZeroIfAbsent(items, 'cache_write_tokens');
    if (input == null || output == null) return null;
    if (cacheRead == null || cacheWrite == null) return null;
    return input + output + cacheRead + cacheWrite;
  }

  String? _nativeItemKey(UsageAllocationRecord allocation) {
    final parts = allocation.bucketId.split('|');
    if (parts.length < 6) return null;
    return parts[4];
  }

  _AllocOutcome _computeAllocations({
    required List<UsageAllocationRecord> allocations,
    required List<UsageItemRecord> items,
    required String mode,
  }) {
    final tokenActual = _tokenActual(items);
    var requiredUnknown = false;
    var overBound = false;
    var changed = false;
    final updated = <UsageAllocationRecord>[];
    for (final allocation in allocations) {
      final isToken = _tokenBucketKinds.contains(allocation.bucketKind);
      // A token allocation only exists for a proven-bound text/agent attempt,
      // so its actual is always required. A native-unit allocation requires
      // its actual only when it carried a numeric bound; an unbounded native
      // hold (limit-free this round) may settle with an unknown charge.
      final required = isToken || allocation.initialBound != null;
      final BigInt? actual;
      if (isToken) {
        actual = tokenActual;
      } else {
        final key = _nativeItemKey(allocation);
        actual = key == null ? null : _actualOf(items, key);
      }
      final initial = _optionalDecimal(allocation.initialBound);
      final known = actual != null;
      final over = known && initial != null && actual > initial;
      String? charged = allocation.charged;
      String? remaining = allocation.remainingHold;
      String state = allocation.state;
      if (mode == 'final') {
        if (known) {
          charged = actual.toString();
          remaining = '0';
          state = over ? 'exceeded' : 'settled';
        } else if (required) {
          requiredUnknown = true;
          remaining = allocation.remainingHold ?? allocation.initialBound;
          state = allocation.state == 'exceeded' ? 'exceeded' : 'held';
        } else {
          remaining = '0';
          state = 'settled';
        }
      } else {
        if (known) {
          charged = actual.toString();
          remaining = initial == null
              ? null
              : (initial - actual < BigInt.zero
                    ? BigInt.zero
                    : initial - actual).toString();
          state = over ? 'exceeded' : 'held';
        }
        // Unknown actual keeps the existing hold (never treated as zero).
      }
      if (state == 'exceeded') overBound = true;
      if (charged != allocation.charged ||
          remaining != allocation.remainingHold ||
          state != allocation.state) {
        changed = true;
      }
      updated.add(
        UsageAllocationRecord(
          attemptPk: allocation.attemptPk,
          bucketId: allocation.bucketId,
          bucketKind: allocation.bucketKind,
          scope: allocation.scope,
          period: allocation.period,
          initialBound: allocation.initialBound,
          remainingHold: remaining,
          charged: charged,
          proofKind: allocation.proofKind,
          proofVersion: allocation.proofVersion,
          state: state,
        ),
      );
    }
    return _AllocOutcome(
      allocations: updated,
      requiredUnknown: requiredUnknown,
      overBound: overBound,
      changed: changed,
    );
  }

  String _sha256(String value) =>
      sha256.convert(utf8.encode(value)).toString();

  String _evidenceDigest(UsageEvidence evidence) {
    final items = [...evidence.items]
      ..sort((a, b) => a.itemKey.compareTo(b.itemKey));
    return _sha256(
      jsonEncode({
        'finality': evidence.finality,
        'evidenceSource': evidence.evidenceSource,
        'eventId': evidence.eventId,
        'revision': evidence.revision,
        'noChargeProof': evidence.noChargeProof,
        'providerRequestRef': evidence.providerRequestRef,
        'items': [
          for (final item in items)
            {
              'itemKey': item.itemKey,
              'metric': item.metric,
              'unit': item.unit,
              'actual': item.actual?.toString(),
              'source': item.source,
              'confidence': item.confidence,
              'currency': item.currency,
              'tariffVersion': item.tariffVersion,
              'conversionVersion': item.conversionVersion,
              'roundingRule': item.roundingRule,
              'status': item.status,
            },
        ],
      }),
    );
  }
}
