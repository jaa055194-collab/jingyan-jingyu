/// Strict client view of the host-owned, owner-scoped usage attempt ledger
/// (R3/T4 「用量与对账」).
///
/// `GET /api/v1/ai-profiles/{aiId}/usage/attempts` is a read-only keyset page:
/// a window summary, the outstanding (待核实) hint and one row per recorded
/// attempt. Amounts arrive as canonical non-negative decimal strings and stay
/// strings here — they are never parsed into `int`, never converted between
/// units and never summed across units or currencies. `null` means unknown and
/// is never rendered or treated as zero.
///
/// Every answer is validated with [StrictJsonObject]: an unknown key, an
/// unknown enum, a non-decimal amount, a rolled-over day, a local timestamp or
/// a page larger than the requested limit is rejected as a whole rather than
/// partially rendered. Nothing here writes, retries or sends an owner selector;
/// the owner scope comes from the authenticated principal on the host.
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'model_access_api.dart' show ModelCapability;
import 'strict_json.dart';

/// The only schema literal this client understands. A different one is rejected.
const String usageAttemptsSchemaVersion = 'usageAttempts/1';

/// Bounds of the read-only window and page, mirroring the host contract.
const int minUsageAttemptsDays = 1;
const int maxUsageAttemptsDays = 30;
const int defaultUsageAttemptsDays = 7;
const int minUsageAttemptsLimit = 1;
const int maxUsageAttemptsLimit = 100;
const int defaultUsageAttemptsLimit = 20;

/// An opaque keyset cursor is bounded before it is ever sent.
const int maxUsageAttemptsCursorLength = 512;

/// Canonical decimal strings are bounded so a hostile answer cannot grow them.
const int maxUsageAttemptsAmountLength = 64;
const int maxUsageAttemptsTextLength = 128;

/// Structural bounds of one page.
const int maxUsageAttemptsSummaryBuckets = 64;
const int maxUsageAttemptsAffectedBuckets = 64;
const int maxUsageAttemptsMeasures = 16;
const int maxUsageAttemptsHolds = 16;

/// Wire-body bound of one page read, before UTF-8 or JSON decoding.
const int maxUsageAttemptsResponseBytes = 256 * 1024;

final RegExp _amountPattern = RegExp(r'^(0|[1-9][0-9]*)(\.[0-9]+)?$');
final RegExp _dayPattern = RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}$');
final RegExp _control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
const String _message = '用量与对账响应无效';

/// The four externally visible attempt states.
enum UsageAttemptState { reserved, settled, noCharge, pendingReview }

/// The fixed reason codes the page may explain. A different code is rejected.
enum UsageAttemptReason {
  limitExceeded,
  boundUnavailable,
  awaitingReceipt,
  evidenceConflict,
  legacyUnknownUnbounded,
  offlineAllocationRequired,
}

/// Whether a cost is known, unknown (never zero) or not applicable.
enum UsageAttemptCostStatus { known, unknown, notApplicable }

/// Where the attempt was executed.
enum UsageAttemptExecutor { host, android }

/// Which backend produced the attempt.
enum UsageAttemptBackend { cloud, hostLocal, deviceLocal }

/// What business origin issued the attempt.
enum UsageAttemptOrigin {
  owner,
  agent,
  proactive,
  group,
  call,
  room,
  preview,
  transcription,
}

/// Which budget bucket a summary or hold row belongs to.
enum UsageBucketKind {
  dailyTokens,
  layerTokens,
  capabilityTokens,
  capabilityUnit,
  parentTask,
}

/// Whether the bucket's provable bound is known, unknown or not applicable.
enum UsageBoundState { known, unknown, notApplicable }

/// One summary bucket of the window.
///
/// [settled] is the confirmed amount, [held] the amount still reserved and
/// [available] the remaining amount. Any of them may be `null` (unknown), which
/// is distinct from the known `"0"`; [limit] is `null` when this round has no
/// explicit limit for the bucket.
final class UsageSummaryBucket {
  const UsageSummaryBucket({
    required this.bucketKind,
    required this.scope,
    required this.unit,
    required this.currency,
    required this.limit,
    required this.settled,
    required this.held,
    required this.available,
    required this.boundState,
  });

  final UsageBucketKind bucketKind;
  final String scope;
  final String unit;
  final String? currency;
  final String? limit;
  final String? settled;
  final String? held;
  final String? available;
  final UsageBoundState boundState;

  static const Set<String> _keys = {
    'bucketKind',
    'scope',
    'unit',
    'currency',
    'limit',
    'settled',
    'held',
    'available',
    'boundState',
  };

  factory UsageSummaryBucket.fromJson(Object? value) {
    final json = _object(value, _keys);
    return UsageSummaryBucket(
      bucketKind: _enumOf(
        UsageBucketKind.values,
        json.requiredValue('bucketKind'),
      ),
      scope: _text(json.requiredValue('scope')),
      unit: _text(json.requiredValue('unit'), max: 64),
      currency: _nullableText(json.requiredValue('currency'), max: 32),
      limit: _nullableAmount(json.requiredValue('limit')),
      settled: _nullableAmount(json.requiredValue('settled')),
      held: _nullableAmount(json.requiredValue('held')),
      available: _nullableAmount(json.requiredValue('available')),
      boundState: _enumOf(
        UsageBoundState.values,
        json.requiredValue('boundState'),
      ),
    );
  }
}

/// The window summary: the recorded day range and its bounded buckets.
final class UsageSummary {
  const UsageSummary({
    required this.startDay,
    required this.endDay,
    required this.buckets,
  });

  final String startDay;
  final String endDay;
  final List<UsageSummaryBucket> buckets;

  static const Set<String> _keys = {'startDay', 'endDay', 'buckets'};

  factory UsageSummary.fromJson(Object? value) {
    final json = _object(value, _keys);
    final start = _dayKey(json.requiredValue('startDay'));
    final end = _dayKey(json.requiredValue('endDay'));
    // An inverted range is corrupt, not a window this client may reorder.
    if (start.compareTo(end) > 0) _bad();
    final raw = _list(
      json.requiredValue('buckets'),
      maxUsageAttemptsSummaryBuckets,
    );
    return UsageSummary(
      startDay: start,
      endDay: end,
      buckets: List<UsageSummaryBucket>.unmodifiable([
        for (final entry in raw) UsageSummaryBucket.fromJson(entry),
      ]),
    );
  }
}

/// One bucket the outstanding attempts still affect.
final class UsageAffectedBucket {
  const UsageAffectedBucket({required this.bucketKind, required this.scope});

  final UsageBucketKind bucketKind;
  final String scope;

  static const Set<String> _keys = {'bucketKind', 'scope'};

  factory UsageAffectedBucket.fromJson(Object? value) {
    final json = _object(value, _keys);
    return UsageAffectedBucket(
      bucketKind: _enumOf(
        UsageBucketKind.values,
        json.requiredValue('bucketKind'),
      ),
      scope: _text(json.requiredValue('scope')),
    );
  }
}

/// The outstanding (待核实) hint of the whole filtered range, not of this page.
final class UsageOutstanding {
  const UsageOutstanding({
    required this.pendingCount,
    required this.oldestStartedAtUtc,
    required this.affectedCapabilities,
    required this.affectedBuckets,
    required this.outsideWindow,
  });

  final int pendingCount;

  /// The oldest unresolved attempt in the filtered range; `null` when none.
  final DateTime? oldestStartedAtUtc;
  final List<ModelCapability> affectedCapabilities;
  final List<UsageAffectedBucket> affectedBuckets;

  /// True when some unresolved attempts fall outside the selected window.
  final bool outsideWindow;

  static const Set<String> _keys = {
    'pendingCount',
    'oldestStartedAtUtc',
    'affectedCapabilities',
    'affectedBuckets',
    'outsideWindow',
  };

  factory UsageOutstanding.fromJson(Object? value) {
    final json = _object(value, _keys);
    final capabilities = _list(
      json.requiredValue('affectedCapabilities'),
      maxUsageAttemptsSummaryBuckets,
    );
    final buckets = _list(
      json.requiredValue('affectedBuckets'),
      maxUsageAttemptsAffectedBuckets,
    );
    return UsageOutstanding(
      pendingCount: _nonNegativeInt(json.requiredValue('pendingCount')),
      oldestStartedAtUtc: _nullableUtc(
        json.requiredValue('oldestStartedAtUtc'),
      ),
      affectedCapabilities: List<ModelCapability>.unmodifiable([
        for (final entry in capabilities) _capability(entry),
      ]),
      affectedBuckets: List<UsageAffectedBucket>.unmodifiable([
        for (final entry in buckets) UsageAffectedBucket.fromJson(entry),
      ]),
      outsideWindow: json.requiredBool('outsideWindow'),
    );
  }
}

/// One recorded measure of an attempt, in its own unit.
final class UsageMeasure {
  const UsageMeasure({
    required this.metric,
    required this.unit,
    required this.actual,
    required this.conversionVersion,
  });

  final String metric;
  final String unit;

  /// The actual amount, or `null` when it is still unknown.
  final String? actual;
  final String? conversionVersion;

  static const Set<String> _keys = {
    'metric',
    'unit',
    'actual',
    'conversionVersion',
  };

  factory UsageMeasure.fromJson(Object? value) {
    final json = _object(value, _keys);
    return UsageMeasure(
      metric: _text(json.requiredValue('metric'), max: 64),
      unit: _text(json.requiredValue('unit'), max: 64),
      actual: _nullableAmount(json.requiredValue('actual')),
      conversionVersion: _nullableText(
        json.requiredValue('conversionVersion'),
        max: 64,
      ),
    );
  }
}

/// One budget-bucket hold of an attempt. Holds are never added up as spend.
final class UsageHold {
  const UsageHold({
    required this.bucketKind,
    required this.scope,
    required this.unit,
    required this.currency,
    required this.initialBound,
    required this.remainingHold,
    required this.charged,
  });

  final UsageBucketKind bucketKind;
  final String scope;
  final String unit;
  final String? currency;

  /// The provable bound taken at reservation time; `null` when unbounded.
  final String? initialBound;

  /// What is still reserved; `null` when unknown.
  final String? remainingHold;

  /// What has been charged; `null` when unknown.
  final String? charged;

  static const Set<String> _keys = {
    'bucketKind',
    'scope',
    'unit',
    'currency',
    'initialBound',
    'remainingHold',
    'charged',
  };

  factory UsageHold.fromJson(Object? value) {
    final json = _object(value, _keys);
    return UsageHold(
      bucketKind: _enumOf(
        UsageBucketKind.values,
        json.requiredValue('bucketKind'),
      ),
      scope: _text(json.requiredValue('scope')),
      unit: _text(json.requiredValue('unit'), max: 64),
      currency: _nullableText(json.requiredValue('currency'), max: 32),
      initialBound: _nullableAmount(json.requiredValue('initialBound')),
      remainingHold: _nullableAmount(json.requiredValue('remainingHold')),
      charged: _nullableAmount(json.requiredValue('charged')),
    );
  }
}

/// One recorded attempt. [publicId] is the host-assigned, desensitized locator.
final class UsageAttempt {
  const UsageAttempt({
    required this.publicId,
    required this.startedAtUtc,
    required this.budgetDay,
    required this.capability,
    required this.budgetLayer,
    required this.origin,
    required this.executor,
    required this.backend,
    required this.state,
    required this.reason,
    required this.measures,
    required this.holds,
    required this.costStatus,
    required this.revision,
  });

  final String publicId;
  final DateTime startedAtUtc;
  final String budgetDay;
  final ModelCapability capability;
  final BudgetLayer budgetLayer;
  final UsageAttemptOrigin origin;
  final UsageAttemptExecutor executor;
  final UsageAttemptBackend backend;
  final UsageAttemptState state;
  final UsageAttemptReason? reason;
  final List<UsageMeasure> measures;
  final List<UsageHold> holds;
  final UsageAttemptCostStatus costStatus;
  final int revision;

  static const Set<String> _keys = {
    'publicId',
    'startedAtUtc',
    'budgetDay',
    'capability',
    'budgetLayer',
    'origin',
    'executor',
    'backend',
    'state',
    'reason',
    'measures',
    'holds',
    'costStatus',
    'revision',
  };

  factory UsageAttempt.fromJson(Object? value) {
    final json = _object(value, _keys);
    final measures = _list(
      json.requiredValue('measures'),
      maxUsageAttemptsMeasures,
    );
    final holds = _list(json.requiredValue('holds'), maxUsageAttemptsHolds);
    final reason = json.requiredValue('reason');
    final revision = json.requiredValue('revision');
    if (revision is! int || revision < 1) _bad();
    return UsageAttempt(
      publicId: _text(json.requiredValue('publicId')),
      startedAtUtc: _utc(json.requiredValue('startedAtUtc')),
      budgetDay: _dayKey(json.requiredValue('budgetDay')),
      capability: _capability(json.requiredValue('capability')),
      budgetLayer: _enumOf(
        BudgetLayer.values,
        json.requiredValue('budgetLayer'),
      ),
      origin: _enumOf(UsageAttemptOrigin.values, json.requiredValue('origin')),
      executor: _enumOf(
        UsageAttemptExecutor.values,
        json.requiredValue('executor'),
      ),
      backend: _enumOf(
        UsageAttemptBackend.values,
        json.requiredValue('backend'),
      ),
      state: _enumOf(UsageAttemptState.values, json.requiredValue('state')),
      reason: reason == null
          ? null
          : _enumOf(UsageAttemptReason.values, reason),
      measures: List<UsageMeasure>.unmodifiable([
        for (final entry in measures) UsageMeasure.fromJson(entry),
      ]),
      holds: List<UsageHold>.unmodifiable([
        for (final entry in holds) UsageHold.fromJson(entry),
      ]),
      costStatus: _enumOf(
        UsageAttemptCostStatus.values,
        json.requiredValue('costStatus'),
      ),
      revision: revision,
    );
  }
}

/// One keyset page of the read-only attempt ledger.
final class UsageAttemptsPage {
  const UsageAttemptsPage({
    required this.schemaVersion,
    required this.asOfUtc,
    required this.budgetDay,
    required this.zoneRevision,
    required this.summary,
    required this.outstanding,
    required this.items,
    required this.nextCursor,
  });

  final String schemaVersion;
  final DateTime asOfUtc;
  final String budgetDay;

  /// The stored budget-zone revision, or `null` when the host has none.
  final String? zoneRevision;
  final UsageSummary summary;
  final UsageOutstanding outstanding;
  final List<UsageAttempt> items;

  /// The opaque cursor of the next page, or `null` at the end of the range.
  final String? nextCursor;

  bool get isEmpty => items.isEmpty && outstanding.pendingCount == 0;

  static const Set<String> _keys = {
    'schemaVersion',
    'asOfUtc',
    'budgetDay',
    'zoneRevision',
    'summary',
    'outstanding',
    'items',
    'nextCursor',
  };

  /// Parses the host document. [expectedLimit] is the limit the request asked
  /// for: a page larger than that is a protocol error, not a bigger answer.
  factory UsageAttemptsPage.fromJson(
    Map<String, Object?> json, {
    required int expectedLimit,
  }) {
    final root = _object(json, _keys);
    if (root.requiredString('schemaVersion') != usageAttemptsSchemaVersion) {
      _bad();
    }
    if (expectedLimit < minUsageAttemptsLimit ||
        expectedLimit > maxUsageAttemptsLimit) {
      throw ArgumentError.value(expectedLimit, 'expectedLimit');
    }
    final raw = _list(root.requiredValue('items'), expectedLimit);
    final cursor = root.requiredValue('nextCursor');
    final nextCursor = cursor == null ? null : _cursor(cursor);
    // A cursor with no row would page forever; that is a corrupt answer.
    if (nextCursor != null && raw.isEmpty) _bad();
    final items = <UsageAttempt>[];
    final seen = <String>{};
    for (final entry in raw) {
      final item = UsageAttempt.fromJson(entry);
      if (!seen.add(item.publicId)) _bad();
      items.add(item);
    }
    return UsageAttemptsPage(
      schemaVersion: usageAttemptsSchemaVersion,
      asOfUtc: _utc(root.requiredValue('asOfUtc')),
      budgetDay: _dayKey(root.requiredValue('budgetDay')),
      zoneRevision: _nullableText(
        root.requiredValue('zoneRevision'),
        max: 64,
      ),
      summary: UsageSummary.fromJson(root.requiredValue('summary')),
      outstanding: UsageOutstanding.fromJson(
        root.requiredValue('outstanding'),
      ),
      items: List<UsageAttempt>.unmodifiable(items),
      nextCursor: nextCursor,
    );
  }
}

/// One immutable filter set. A keyset cursor can only be attached through
/// [nextPage], so a filter can never change underneath an existing cursor.
final class UsageAttemptsQuery {
  const UsageAttemptsQuery._({
    required this.days,
    required this.limit,
    this.capability,
    this.state,
    this.executor,
    this.origin,
    this.cursor,
  });

  factory UsageAttemptsQuery({
    int days = defaultUsageAttemptsDays,
    int limit = defaultUsageAttemptsLimit,
    ModelCapability? capability,
    UsageAttemptState? state,
    UsageAttemptExecutor? executor,
    UsageAttemptOrigin? origin,
  }) {
    if (days < minUsageAttemptsDays || days > maxUsageAttemptsDays) {
      throw ArgumentError.value(days, 'days', '窗口天数范围为 1..30');
    }
    if (limit < minUsageAttemptsLimit || limit > maxUsageAttemptsLimit) {
      throw ArgumentError.value(limit, 'limit', '每页条数范围为 1..100');
    }
    return UsageAttemptsQuery._(
      days: days,
      limit: limit,
      capability: capability,
      state: state,
      executor: executor,
      origin: origin,
    );
  }

  final int days;
  final int limit;
  final ModelCapability? capability;
  final UsageAttemptState? state;
  final UsageAttemptExecutor? executor;
  final UsageAttemptOrigin? origin;

  /// The host-issued opaque cursor of this page; `null` for the first page.
  final String? cursor;

  /// The next keyset page of exactly this filter set.
  UsageAttemptsQuery nextPage(String cursor) {
    _checkCursor(cursor);
    return UsageAttemptsQuery._(
      days: days,
      limit: limit,
      capability: capability,
      state: state,
      executor: executor,
      origin: origin,
      cursor: cursor,
    );
  }

  /// The query string of this page. Only declared keys are ever sent and no
  /// owner selector exists: the host scopes the read to the principal.
  Map<String, String> toQuery() => {
    'days': '$days',
    'limit': '$limit',
    if (capability != null) 'capability': capability!.wire,
    if (state != null) 'state': state!.name,
    if (executor != null) 'executor': executor!.name,
    if (origin != null) 'origin': origin!.name,
    'cursor': ?cursor,
  };
}

/// The outcome of one read. A host that has no complete budget configuration
/// for the AI answers `{configurationRequired: true}`; that is a configuration
/// gap, never an empty ledger and never zero.
sealed class UsageAttemptsRead {
  const UsageAttemptsRead();
}

/// A proven page of the attempt ledger.
final class UsageAttemptsLoaded extends UsageAttemptsRead {
  const UsageAttemptsLoaded(this.page);

  final UsageAttemptsPage page;
}

/// The AI has no complete budget configuration; no amount is known.
final class UsageAttemptsUnconfigured extends UsageAttemptsRead {
  const UsageAttemptsUnconfigured();
}

/// Read-only access to the owner-scoped usage attempt ledger.
abstract interface class UsageAttemptsApi {
  /// One bounded, non-retried page read.
  Future<UsageAttemptsRead> readPage({
    required String aiId,
    required UsageAttemptsQuery query,
  });
}

/// Typed, GET-only adapter over the host attempt ledger.
final class UsageAttemptsClient implements UsageAttemptsApi {
  UsageAttemptsClient(this.connection);

  final HostConnection connection;

  @override
  Future<UsageAttemptsRead> readPage({
    required String aiId,
    required UsageAttemptsQuery query,
  }) async {
    final path = '${Routes.aiUsage}/attempts'.replaceFirst(
      '{aiId}',
      Uri.encodeComponent(_checkedId(aiId)),
    );
    // One bounded read: no redirect, no authentication renewal, no retry.
    final response = await connection.requestBoundedObject(
      'GET',
      path,
      query: query.toQuery(),
      maxResponseBytes: maxUsageAttemptsResponseBytes,
      expectedStatus: 200,
    );
    if (response.length == 1 && response['configurationRequired'] == true) {
      return const UsageAttemptsUnconfigured();
    }
    return UsageAttemptsLoaded(
      UsageAttemptsPage.fromJson(response, expectedLimit: query.limit),
    );
  }

  /// Identity errors carry the offending source; rethrow a source-free message
  /// so a caller can never log the rejected value.
  static String _checkedId(String raw) {
    try {
      return validateId(raw, kind: 'ai');
    } on FormatException {
      throw const FormatException('AI 档案标识无效');
    }
  }
}

Never _bad() => throw const FormatException(_message);

StrictJsonObject _object(Object? value, Set<String> required) =>
    StrictJsonObject(value, requiredFields: required, message: _message);

List<Object?> _list(Object? value, int max) {
  if (value is! List || value.length > max) _bad();
  return value;
}

String _text(Object? raw, {int max = maxUsageAttemptsTextLength}) {
  if (raw is! String ||
      raw.isEmpty ||
      raw.length > max ||
      raw.trim() != raw ||
      _control.hasMatch(raw)) {
    _bad();
  }
  return raw;
}

String? _nullableText(Object? raw, {int max = maxUsageAttemptsTextLength}) =>
    raw == null ? null : _text(raw, max: max);

/// A canonical non-negative decimal string, kept as a string.
String _amount(Object? raw) {
  if (raw is! String ||
      raw.length > maxUsageAttemptsAmountLength ||
      !_amountPattern.hasMatch(raw)) {
    _bad();
  }
  return raw;
}

String? _nullableAmount(Object? raw) => raw == null ? null : _amount(raw);

int _nonNegativeInt(Object? raw) {
  if (raw is! int || raw < 0) _bad();
  return raw;
}

String _dayKey(Object? raw) {
  if (raw is! String || !_dayPattern.hasMatch(raw)) _bad();
  final parsed = DateTime.tryParse('${raw}T00:00:00Z');
  if (parsed == null || parsed.year < 1) _bad();
  final padded =
      '${parsed.year.toString().padLeft(4, '0')}-'
      '${parsed.month.toString().padLeft(2, '0')}-'
      '${parsed.day.toString().padLeft(2, '0')}';
  // Reject rollovers such as 2026-02-31 rather than silently normalising.
  if (padded != raw) _bad();
  return raw;
}

/// A canonical UTC instant written with an explicit `Z`. A local time or an
/// offset form is rejected rather than shifted into UTC by this client.
DateTime _utc(Object? raw) {
  if (raw is! String || !raw.endsWith('Z')) _bad();
  final parsed = DateTime.tryParse(raw);
  if (parsed == null || !parsed.isUtc) _bad();
  return parsed;
}

DateTime? _nullableUtc(Object? raw) => raw == null ? null : _utc(raw);

T _enumOf<T extends Enum>(List<T> values, Object? raw) {
  if (raw is! String) _bad();
  for (final value in values) {
    if (value.name == raw) return value;
  }
  _bad();
}

ModelCapability _capability(Object? raw) {
  final capability = ModelCapability.tryParse(raw);
  if (capability == null) _bad();
  return capability;
}

bool _validCursor(String cursor) =>
    cursor.isNotEmpty &&
    cursor.length <= maxUsageAttemptsCursorLength &&
    cursor.trim() == cursor &&
    !_control.hasMatch(cursor);

void _checkCursor(String cursor) {
  if (!_validCursor(cursor)) {
    // Only the length is reported: the cursor is an opaque host value.
    throw ArgumentError.value(cursor.length, 'cursor', '游标无效');
  }
}

/// A cursor inside a host answer is part of the document: a bad one makes the
/// whole page unprovable, not the caller's argument.
String _cursor(Object? raw) {
  if (raw is! String || !_validCursor(raw)) _bad();
  return raw;
}
