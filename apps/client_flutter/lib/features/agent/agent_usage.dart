/// Strict client view of the host-owned read-only Agent usage report.
///
/// `GET /api/v1/agent-usage?days=&aiId=` aggregates only recorded Agent ledger
/// rows. Token counters arrive as decimal strings because the ledger stores them
/// as TEXT to avoid int64 overflow, so this layer keeps them as strings and
/// never parses them into `int`. Cost is the settled integer micros sum; no
/// currency is invented here.
library;

/// Bounds of the read-only window, mirroring the host contract (1..30 recorded
/// budget days; the default is one week).
const int minAgentUsageDays = 1;
const int maxAgentUsageDays = 30;
const int defaultAgentUsageDays = 7;

/// The only window and basis labels this client understands. A host answer with
/// any other label is rejected rather than relabelled.
const String agentUsageWindowRolling = 'agentRolling';
const String agentUsageBasisRecordedBudgetDay = 'recordedBudgetDay';

final RegExp _decimal = RegExp(r'^(0|[1-9][0-9]*)$');
final RegExp _dayKeyPattern = RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}$');

/// The host accepts 1–128 URL-safe characters for an AI profile id; this route
/// passes it as a query value, so the same rule applies here.
final RegExp _aiIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

/// Read-only access to the aggregated Agent usage and cost window.
abstract interface class AgentUsageApi {
  /// Reads the last [days] recorded budget days, optionally narrowed to one AI.
  Future<AgentUsageReport> readUsage({
    int days = defaultAgentUsageDays,
    String? aiId,
  });
}

/// One counted bucket: the window totals or a single recorded day.
final class AgentUsageCounters {
  const AgentUsageCounters({
    required this.inputTokens,
    required this.outputTokens,
    required this.totalTokens,
    required this.costMicros,
    required this.requests,
    required this.unknownUsageRequests,
    required this.unsettledCostRows,
  });

  /// Exact decimal strings; never parsed into an `int`.
  final String inputTokens;
  final String outputTokens;
  final String totalTokens;

  /// Settled cost only, in integer micros. Unsettled rows contribute nothing.
  final int costMicros;

  final int requests;

  /// Requests whose provider usage is still unresolved; their tokens are
  /// missing from the token sums above.
  final int unknownUsageRequests;

  /// Cost rows started but never settled; their cost is missing above.
  final int unsettledCostRows;

  /// True when any recorded row is still unresolved, so the known sums above
  /// are a lower bound rather than the complete cost of this window.
  bool get incomplete => unknownUsageRequests > 0 || unsettledCostRows > 0;

  static const Set<String> keys = {
    'inputTokens',
    'outputTokens',
    'totalTokens',
    'costMicros',
    'requests',
    'unknownUsageRequests',
    'unsettledCostRows',
  };

  /// Parses one exactly-shaped counter object.
  factory AgentUsageCounters.fromJson(Map<String, Object?> json) {
    _exactKeys(json, required: keys);
    return _read(json);
  }

  /// Reads counters from an already key-checked map (a day row carries `day`).
  static AgentUsageCounters _read(Map<String, Object?> json) {
    final input = _counter(json['inputTokens']);
    final output = _counter(json['outputTokens']);
    final total = _counter(json['totalTokens']);
    if (BigInt.parse(input) + BigInt.parse(output) != BigInt.parse(total)) {
      _bad();
    }
    return AgentUsageCounters(
      inputTokens: input,
      outputTokens: output,
      totalTokens: total,
      costMicros: _nonNegativeInt(json['costMicros']),
      requests: _nonNegativeInt(json['requests']),
      unknownUsageRequests: _nonNegativeInt(json['unknownUsageRequests']),
      unsettledCostRows: _nonNegativeInt(json['unsettledCostRows']),
    );
  }
}

/// One ascending recorded budget day of the window.
final class AgentUsageDay {
  const AgentUsageDay({
    required this.day,
    this.aiId,
    required this.counters,
  });

  /// The recorded civil ledger day (`YYYY-MM-DD`), never a host-local invention.
  final String day;

  /// Present only when the window was narrowed to one AI profile.
  final String? aiId;

  final AgentUsageCounters counters;
}

/// The whole read-only window, exactly [windowDays] ascending day buckets.
final class AgentUsageReport {
  const AgentUsageReport({
    required this.window,
    required this.basis,
    required this.windowDays,
    required this.offsetMinutes,
    required this.startDay,
    required this.endDay,
    this.aiId,
    required this.totals,
    required this.days,
  });

  final String window;
  final String basis;
  final int windowDays;

  /// The stored budget offset the window was anchored with.
  final int offsetMinutes;

  final String startDay;
  final String endDay;

  /// Present only when the request filtered one AI profile.
  final String? aiId;

  final AgentUsageCounters totals;

  /// Always [windowDays] entries, oldest first, including all-zero days.
  final List<AgentUsageDay> days;

  /// The host's own evidence flag; it must agree with [totals].
  bool get incomplete => totals.incomplete;

  /// A window with no recorded Agent row at all.
  ///
  /// Cost rows live in their own table, so a window can record settled or
  /// unsettled cost with zero counted requests. Hiding that as "empty" would
  /// drop real money records, so emptiness needs every counter at zero.
  bool get isEmpty =>
      totals.requests == 0 &&
      totals.costMicros == 0 &&
      totals.unsettledCostRows == 0;

  /// Parses the host document, rejecting every shape this client cannot prove.
  factory AgentUsageReport.fromJson(
    Map<String, Object?> json, {
    required int expectedDays,
    String? expectedAiId,
  }) {
    _exactKeys(
      json,
      required: const {
        'window',
        'basis',
        'windowDays',
        'offsetMinutes',
        'startDay',
        'endDay',
        'totals',
        'days',
        'incomplete',
      },
      optional: const {'aiId'},
    );
    if (json['window'] != agentUsageWindowRolling ||
        json['basis'] != agentUsageBasisRecordedBudgetDay) {
      _bad();
    }
    final windowDays = json['windowDays'];
    if (windowDays is! int ||
        windowDays < minAgentUsageDays ||
        windowDays > maxAgentUsageDays ||
        windowDays != expectedDays) {
      _bad();
    }
    final offset = json['offsetMinutes'];
    if (offset is! int || offset < -840 || offset > 840) _bad();
    final start = _dayKey(json['startDay']);
    final end = _dayKey(json['endDay']);
    final aiId = json.containsKey('aiId') ? _aiId(json['aiId']) : null;
    // A 200 whose scope is not the window that was asked for is a protocol
    // error, never a silently wider or narrower answer.
    if (aiId != expectedAiId) _bad();
    final totals = AgentUsageCounters.fromJson(_object(json['totals']));
    final rawDays = json['days'];
    if (rawDays is! List || rawDays.length != windowDays) _bad();

    final days = <AgentUsageDay>[];
    var last = '';
    for (final entry in rawDays) {
      final row = _object(entry);
      _exactKeys(
        row,
        required: {...AgentUsageCounters.keys, 'day'},
        optional: const {'aiId'},
      );
      final day = _dayKey(row['day']);
      if (last.isNotEmpty && !_isNextDay(last, day)) _bad();
      last = day;
      final rowAi = row.containsKey('aiId') ? _aiId(row['aiId']) : null;
      if (rowAi != aiId) _bad();
      days.add(
        AgentUsageDay(
          day: day,
          aiId: rowAi,
          counters: AgentUsageCounters._read(row),
        ),
      );
    }
    if (days.first.day != start || days.last.day != end) _bad();
    _checkTotals(totals, days);

    final incomplete = json['incomplete'];
    if (incomplete is! bool || incomplete != totals.incomplete) _bad();
    return AgentUsageReport(
      window: agentUsageWindowRolling,
      basis: agentUsageBasisRecordedBudgetDay,
      windowDays: windowDays,
      offsetMinutes: offset,
      startDay: start,
      endDay: end,
      aiId: aiId,
      totals: totals,
      days: List<AgentUsageDay>.unmodifiable(days),
    );
  }
}

/// Groups the digits of a validated decimal string without ever converting it
/// to a number, so a counter wider than int64 renders exactly as recorded.
String groupDecimalDigits(String decimal) {
  if (!_decimal.hasMatch(decimal)) {
    throw ArgumentError.value(decimal, 'decimal');
  }
  final buffer = StringBuffer();
  for (var i = 0; i < decimal.length; i++) {
    if (i > 0 && (decimal.length - i) % 3 == 0) buffer.write(',');
    buffer.write(decimal[i]);
  }
  return buffer.toString();
}

/// The host-accepted AI profile id rule, exposed so a caller can reject an
/// invalid filter before any request is made.
bool isValidAgentUsageAiId(String value) => _aiIdPattern.hasMatch(value);

void _checkTotals(AgentUsageCounters totals, List<AgentUsageDay> days) {
  var input = BigInt.zero;
  var output = BigInt.zero;
  var total = BigInt.zero;
  var cost = 0, requests = 0, unknown = 0, unsettled = 0;
  for (final day in days) {
    final counters = day.counters;
    input += BigInt.parse(counters.inputTokens);
    output += BigInt.parse(counters.outputTokens);
    total += BigInt.parse(counters.totalTokens);
    cost += counters.costMicros;
    requests += counters.requests;
    unknown += counters.unknownUsageRequests;
    unsettled += counters.unsettledCostRows;
  }
  // The host derives the totals from the same rows; a mismatch is corrupt.
  if (input.toString() != totals.inputTokens ||
      output.toString() != totals.outputTokens ||
      total.toString() != totals.totalTokens ||
      cost != totals.costMicros ||
      requests != totals.requests ||
      unknown != totals.unknownUsageRequests ||
      unsettled != totals.unsettledCostRows) {
    _bad();
  }
}

Never _bad() => throw const FormatException('Agent usage response invalid');

Map<String, Object?> _object(Object? value) {
  if (value is! Map || value.keys.any((key) => key is! String)) _bad();
  return value.cast<String, Object?>();
}

void _exactKeys(
  Map<String, Object?> map, {
  required Set<String> required,
  Set<String> optional = const {},
}) {
  if (map.length > required.length + optional.length) _bad();
  for (final key in required) {
    if (!map.containsKey(key)) _bad();
  }
  for (final key in map.keys) {
    if (!required.contains(key) && !optional.contains(key)) _bad();
  }
}

String _counter(Object? raw) {
  if (raw is! String || !_decimal.hasMatch(raw)) _bad();
  return raw;
}

int _nonNegativeInt(Object? raw) {
  if (raw is! int || raw < 0) _bad();
  return raw;
}

String _dayKey(Object? raw) {
  if (raw is! String || !_dayKeyPattern.hasMatch(raw)) _bad();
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

bool _isNextDay(String previous, String next) =>
    DateTime.parse('${next}T00:00:00Z') ==
    DateTime.parse('${previous}T00:00:00Z').add(const Duration(days: 1));

String _aiId(Object? raw) {
  if (raw is! String || !_aiIdPattern.hasMatch(raw)) _bad();
  return raw;
}
