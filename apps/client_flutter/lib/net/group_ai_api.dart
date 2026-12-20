import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// Largest duration the host accepts on these routes (safe int64 microseconds).
const int groupAiMaxDurationSeconds = 9223372036854;

/// R3/M4 gate constants shared with the host contract: normal automatic group
/// AI posting is fixed at one message per AI per round, autonomous
/// interjections are at least 600 seconds apart, and the effective same-AI
/// interval never drops below 30 seconds.
const int groupAiFixedMaxPerRound = 1;
const int groupAiMinAutonomousGapSeconds = 600;
const int groupAiMinEffectiveIntervalSeconds = 30;

/// Why a group AI host call did not succeed.
///
/// These names match the host's actual failure codes; the client does not
/// claim a setting is unsupported when the host simply refused or was down.
enum GroupAiProblem {
  /// The host rejected the request shape or values.
  invalidArgument,

  /// Authentication is missing/stale, or the account lacks permission.
  denied,

  /// The conversation or its AI settings are not visible/configured.
  notFound,

  /// A newer host snapshot exists; the caller must re-read before saving.
  conflict,

  /// The host could not be reached, timed out, or returned a server error.
  unavailable,

  /// The host answered with a body that does not match the strict contract.
  malformed,

  /// A write may have reached the host but its result could not be confirmed.
  unknown,
}

/// One complete group AI settings snapshot returned by
/// `GET /conversations/{conversationId}/ai-settings`.
final class GroupAiSettings {
  const GroupAiSettings({
    required this.dailyCap,
    required this.maxPerRound,
    required this.minIntervalSeconds,
    required this.autonomousInterjection,
    required this.interjectionGapSeconds,
    required this.hosting,
  });

  /// Group-wide daily admission cap. The host accepts zero (off).
  final int dailyCap;

  /// Maximum admitted posts per AI in one round as stored by the host. The
  /// readback is preserved so an older host's legacy value is still visible;
  /// under the R3/M4 gate the effective value is always
  /// [groupAiFixedMaxPerRound] (1).
  final int maxPerRound;

  /// Read-only shared baseline maintained by the host. Owners cannot set it on
  /// the settings route; per-AI overrides use [GroupAiApi.setInterval].
  final int minIntervalSeconds;

  /// Whether an AI may speak without being mentioned.
  final bool autonomousInterjection;

  /// Minimum gap between autonomous interjections, in seconds, as stored by
  /// the host. Legacy values below [groupAiMinAutonomousGapSeconds] are still
  /// read so old data is not hidden; the effective value is
  /// [effectiveInterjectionGapSeconds] and new writes must be >= 600.
  final int interjectionGapSeconds;

  /// AI host mode. The host links this on to autonomous interjection.
  final bool hosting;

  /// Effective per-round cap under the R3/M4 gate: always one, even when an
  /// older host readback still reports a legacy value above one.
  int get effectiveMaxPerRound => groupAiFixedMaxPerRound;

  /// Effective autonomous interjection gap: never below 600 seconds.
  int get effectiveInterjectionGapSeconds =>
      interjectionGapSeconds < groupAiMinAutonomousGapSeconds
      ? groupAiMinAutonomousGapSeconds
      : interjectionGapSeconds;

  /// Effective shared same-AI interval: never below 30 seconds.
  int get effectiveMinIntervalSeconds =>
      minIntervalSeconds < groupAiMinEffectiveIntervalSeconds
      ? groupAiMinEffectiveIntervalSeconds
      : minIntervalSeconds;

  /// Exact host response fields; extra or missing fields fail closed.
  factory GroupAiSettings.fromJson(Map<String, Object?> json) {
    const fields = {
      'dailyCap',
      'maxPerRound',
      'minIntervalSeconds',
      'autonomousInterjection',
      'interjectionGapSeconds',
      'hosting',
    };
    if (json.length != fields.length || !fields.every(json.containsKey)) {
      throw const FormatException('群 AI 配置响应字段无效');
    }
    final dailyCap = json['dailyCap'];
    final maxPerRound = json['maxPerRound'];
    final minInterval = json['minIntervalSeconds'];
    final autonomous = json['autonomousInterjection'];
    final interjectionGap = json['interjectionGapSeconds'];
    final hosting = json['hosting'];
    if (dailyCap is! int ||
        dailyCap < 0 ||
        maxPerRound is! int ||
        maxPerRound < 1 ||
        minInterval is! int ||
        minInterval < 0 ||
        minInterval > groupAiMaxDurationSeconds ||
        autonomous is! bool ||
        interjectionGap is! int ||
        interjectionGap < 0 ||
        interjectionGap > groupAiMaxDurationSeconds ||
        hosting is! bool) {
      throw const FormatException('群 AI 配置响应值无效');
    }
    return GroupAiSettings(
      dailyCap: dailyCap,
      maxPerRound: maxPerRound,
      minIntervalSeconds: minInterval,
      autonomousInterjection: autonomous,
      interjectionGapSeconds: interjectionGap,
      hosting: hosting,
    );
  }

  /// A save draft seeded from this snapshot, normalized to the R3/M4 new-write
  /// gate: per-round cap 1 and autonomous gap at least 600 seconds. Legacy
  /// host values are never echoed back as-is.
  GroupAiSettingsDraft get draft => GroupAiSettingsDraft(
    dailyCap: dailyCap,
    maxPerRound: effectiveMaxPerRound,
    autonomousInterjection: autonomousInterjection,
    interjectionGapSeconds: effectiveInterjectionGapSeconds,
    hosting: hosting,
  );

  bool sameAs(GroupAiSettings other) =>
      dailyCap == other.dailyCap &&
      maxPerRound == other.maxPerRound &&
      minIntervalSeconds == other.minIntervalSeconds &&
      autonomousInterjection == other.autonomousInterjection &&
      interjectionGapSeconds == other.interjectionGapSeconds &&
      hosting == other.hosting;
}

/// Fields accepted by `PUT .../ai-settings`. `minIntervalSeconds` is absent:
/// the host rejects it on this route.
final class GroupAiSettingsDraft {
  const GroupAiSettingsDraft({
    required this.dailyCap,
    required this.maxPerRound,
    required this.autonomousInterjection,
    required this.interjectionGapSeconds,
    required this.hosting,
  });

  final int dailyCap;
  final int maxPerRound;
  final bool autonomousInterjection;
  final int interjectionGapSeconds;
  final bool hosting;

  /// Host defaults for a first configuration, used only to seed the form.
  ///
  /// The host contract requires `dailyCap` (there is no host default), so the
  /// caller must supply a value before saving.
  static const GroupAiSettingsDraft defaults = GroupAiSettingsDraft(
    dailyCap: 0,
    maxPerRound: 1,
    autonomousInterjection: false,
    interjectionGapSeconds: 600,
    hosting: false,
  );

  /// R3/M4 new-write validation: the host rejects anything else with 400, so
  /// the client refuses locally before any request. `maxPerRound` is fixed at
  /// 1 and the autonomous interjection gap must be at least 600 seconds.
  bool get valid =>
      dailyCap >= 0 &&
      maxPerRound == groupAiFixedMaxPerRound &&
      interjectionGapSeconds >= groupAiMinAutonomousGapSeconds &&
      interjectionGapSeconds <= groupAiMaxDurationSeconds;

  /// Exact PUT body allowed by the host; no client-only or revision fields.
  Map<String, Object?> toJson() => {
    'dailyCap': dailyCap,
    'maxPerRound': maxPerRound,
    'autonomousInterjection': autonomousInterjection,
    'interjectionGapSeconds': interjectionGapSeconds,
    'hosting': hosting,
  };
}

sealed class GroupAiReadResult {
  const GroupAiReadResult();
}

final class GroupAiSettingsLoaded extends GroupAiReadResult {
  const GroupAiSettingsLoaded(this.settings);
  final GroupAiSettings settings;
}

final class GroupAiReadFailure extends GroupAiReadResult {
  const GroupAiReadFailure(this.problem);
  final GroupAiProblem problem;
}

sealed class GroupAiSaveResult {
  const GroupAiSaveResult();
}

final class GroupAiSettingsSaved extends GroupAiSaveResult {
  const GroupAiSettingsSaved(this.settings);

  /// Host readback after the write, not an echo of the requested values.
  final GroupAiSettings settings;
}

final class GroupAiSaveFailure extends GroupAiSaveResult {
  const GroupAiSaveFailure(this.problem);
  final GroupAiProblem problem;
}

/// The host accepted the PUT, but the follow-up read failed. The write may
/// already be stored, so callers must re-read instead of blindly retrying.
final class GroupAiSaveUnconfirmed extends GroupAiSaveResult {
  const GroupAiSaveUnconfirmed(this.problem);
  final GroupAiProblem problem;
}

sealed class GroupAiMutationResult {
  const GroupAiMutationResult();
}

final class GroupAiMutationAccepted extends GroupAiMutationResult {
  const GroupAiMutationAccepted();
}

final class GroupAiMutationFailure extends GroupAiMutationResult {
  const GroupAiMutationFailure(this.problem);
  final GroupAiProblem problem;
}

/// The mutation request may have reached the host, but no confirmation exists.
final class GroupAiMutationUnconfirmed extends GroupAiMutationResult {
  const GroupAiMutationUnconfirmed(this.problem);
  final GroupAiProblem problem;
}

/// One per-AI row of `GET /conversations/{conversationId}/ai-stats`.
///
/// Every field comes from the host; nothing is inferred locally. A null
/// [nextAllowedAt] means the host reports that this AI has no admission yet.
final class GroupAiMemberStats {
  const GroupAiMemberStats({
    required this.accountId,
    required this.usedToday,
    required this.muted,
    required this.effectiveIntervalSeconds,
    required this.nextAllowedAt,
  });

  /// The AI account id (already validated as an account id).
  final String accountId;

  /// Successful posts by this AI in the host's current budget day.
  final int usedToday;

  /// Host mute row state (absent row = not muted).
  final bool muted;

  /// Effective same-AI interval, already including the 30-second floor.
  final int effectiveIntervalSeconds;

  /// Next moment this AI may speak (UTC), or null when it never posted.
  final DateTime? nextAllowedAt;

  static const Set<String> _fields = {
    'accountId',
    'usedToday',
    'muted',
    'effectiveIntervalSeconds',
    'nextAllowedAt',
  };

  factory GroupAiMemberStats.fromJson(Map<String, Object?> json) {
    if (json.length != _fields.length || !_fields.every(json.containsKey)) {
      throw const FormatException('群 AI 状态成员字段无效');
    }
    final accountId = json['accountId'];
    final usedToday = json['usedToday'];
    final muted = json['muted'];
    final interval = json['effectiveIntervalSeconds'];
    final nextRaw = json['nextAllowedAt'];
    if (accountId is! String ||
        usedToday is! int ||
        usedToday < 0 ||
        muted is! bool ||
        interval is! int ||
        interval < groupAiMinEffectiveIntervalSeconds ||
        interval > groupAiMaxDurationSeconds) {
      throw const FormatException('群 AI 状态成员值无效');
    }
    try {
      AccountId.parse(accountId);
    } on FormatException {
      throw const FormatException('群 AI 状态成员值无效');
    }
    final DateTime? nextAllowedAt;
    if (nextRaw == null) {
      nextAllowedAt = null;
    } else if (nextRaw is String) {
      final parsed = DateTime.tryParse(nextRaw);
      final looksUtc =
          nextRaw.endsWith('Z') ||
          nextRaw.endsWith('+00:00') ||
          nextRaw.endsWith('-00:00');
      if (parsed == null || !parsed.isUtc || !looksUtc) {
        throw const FormatException('群 AI 下次允许发言时间无效');
      }
      nextAllowedAt = parsed;
    } else {
      throw const FormatException('群 AI 下次允许发言时间无效');
    }
    return GroupAiMemberStats(
      accountId: accountId,
      usedToday: usedToday,
      muted: muted,
      effectiveIntervalSeconds: interval,
      nextAllowedAt: nextAllowedAt,
    );
  }
}

/// The cost block of the group AI status response.
///
/// Visible only to the model ledger principal (the AI's operator). Rule-only
/// S1 replies have no model call: `modelCalls == 0`, `costKnown == true`.
/// Unknown/pending-review attempts are never reported as zero: a reserved or
/// pending-review attempt raises [GroupAiCostVisible.modelCalls] and sets
/// [GroupAiCostVisible.costKnown] to false.
sealed class GroupAiCostStats {
  const GroupAiCostStats();

  /// Strict parser for the host's `cost` object: either exactly
  /// `{visible: false}` or exactly the six visible keys.
  static GroupAiCostStats fromJson(Map<String, Object?> json) {
    final visible = json['visible'];
    if (visible is! bool) {
      throw const FormatException('群 AI 费用状态无效');
    }
    if (!visible) {
      if (json.length != 1) {
        throw const FormatException('群 AI 费用状态无效');
      }
      return const GroupAiCostHidden();
    }
    const fields = {
      'visible',
      'modelCalls',
      'settled',
      'pendingReview',
      'noCharge',
      'costKnown',
    };
    if (json.length != fields.length || !fields.every(json.containsKey)) {
      throw const FormatException('群 AI 费用状态无效');
    }
    final modelCalls = json['modelCalls'];
    final settled = json['settled'];
    final pendingReview = json['pendingReview'];
    final noCharge = json['noCharge'];
    final costKnown = json['costKnown'];
    if (modelCalls is! int ||
        modelCalls < 0 ||
        settled is! int ||
        settled < 0 ||
        pendingReview is! int ||
        pendingReview < 0 ||
        noCharge is! int ||
        noCharge < 0 ||
        costKnown is! bool) {
      throw const FormatException('群 AI 费用状态无效');
    }
    // Every attempt is counted in modelCalls (reserved included), so the sum
    // of the named states can never exceed it.
    if (modelCalls < settled + pendingReview + noCharge) {
      throw const FormatException('群 AI 费用状态无效');
    }
    // No call at all means there is nothing unknown; an unknown cost means at
    // least one attempt exists.
    if (modelCalls == 0 && !costKnown) {
      throw const FormatException('群 AI 费用状态无效');
    }
    // Pending-review rows always force costKnown=false on the host.
    if (costKnown && pendingReview != 0) {
      throw const FormatException('群 AI 费用状态无效');
    }
    return GroupAiCostVisible(
      modelCalls: modelCalls,
      settled: settled,
      pendingReview: pendingReview,
      noCharge: noCharge,
      costKnown: costKnown,
    );
  }
}

/// The caller is not the model ledger principal: the host returned no numbers.
final class GroupAiCostHidden extends GroupAiCostStats {
  const GroupAiCostHidden();
}

/// Ledger statistics for the caller's group AI model calls in the budget day.
final class GroupAiCostVisible extends GroupAiCostStats {
  const GroupAiCostVisible({
    required this.modelCalls,
    required this.settled,
    required this.pendingReview,
    required this.noCharge,
    required this.costKnown,
  });

  /// All attempts, including in-flight (reserved) and pending-review rows.
  final int modelCalls;
  final int settled;
  final int pendingReview;
  final int noCharge;
  final bool costKnown;

  /// Rule-only S1 replies perform no model call and cost nothing.
  bool get ruleOnly => modelCalls == 0;
}

/// One complete group AI status snapshot from
/// `GET /conversations/{conversationId}/ai-stats` (R3/M4 PR2).
final class GroupAiStats {
  const GroupAiStats({
    required this.dailyCap,
    required this.usedToday,
    required this.remainingToday,
    required this.budgetDay,
    required this.perAi,
    required this.cost,
  });

  /// Group-wide daily admission cap; zero means off.
  final int dailyCap;

  /// Successful posts in the group for [budgetDay] (the only success count).
  final int usedToday;

  /// `max(0, dailyCap - usedToday)` as reported by the host.
  final int remainingToday;

  /// Host budget day key, `YYYY-MM-DD`.
  final String budgetDay;

  /// Group AI members, sorted ascending by account id.
  final List<GroupAiMemberStats> perAi;

  /// Cost block, visible only to the model ledger principal.
  final GroupAiCostStats cost;

  static final RegExp _budgetDayPattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  static bool _validBudgetDay(String value) {
    if (!_budgetDayPattern.hasMatch(value)) return false;
    final parsed = DateTime.tryParse('${value}T00:00:00Z');
    if (parsed == null) return false;
    String two(int number) => number.toString().padLeft(2, '0');
    return '${parsed.year.toString().padLeft(4, '0')}-${two(parsed.month)}-${two(parsed.day)}' ==
        value;
  }

  factory GroupAiStats.fromJson(Map<String, Object?> json) {
    const fields = {
      'dailyCap',
      'usedToday',
      'remainingToday',
      'budgetDay',
      'perAi',
      'cost',
    };
    if (json.length != fields.length || !fields.every(json.containsKey)) {
      throw const FormatException('群 AI 状态响应字段无效');
    }
    final dailyCap = json['dailyCap'];
    final usedToday = json['usedToday'];
    final remainingToday = json['remainingToday'];
    final budgetDay = json['budgetDay'];
    final perAiRaw = json['perAi'];
    final costRaw = json['cost'];
    if (dailyCap is! int ||
        dailyCap < 0 ||
        usedToday is! int ||
        usedToday < 0 ||
        remainingToday is! int ||
        remainingToday < 0 ||
        budgetDay is! String ||
        !_validBudgetDay(budgetDay) ||
        perAiRaw is! List ||
        costRaw is! Map<String, Object?>) {
      throw const FormatException('群 AI 状态响应值无效');
    }
    final expectedRemaining = dailyCap - usedToday > 0
        ? dailyCap - usedToday
        : 0;
    if (remainingToday != expectedRemaining) {
      throw const FormatException('群 AI 状态响应值无效');
    }
    final perAi = <GroupAiMemberStats>[];
    String? previous;
    for (final raw in perAiRaw) {
      if (raw is! Map<String, Object?>) {
        throw const FormatException('群 AI 状态成员无效');
      }
      final member = GroupAiMemberStats.fromJson(raw);
      if (previous != null && member.accountId.compareTo(previous) <= 0) {
        throw const FormatException('群 AI 状态成员顺序无效');
      }
      previous = member.accountId;
      perAi.add(member);
    }
    return GroupAiStats(
      dailyCap: dailyCap,
      usedToday: usedToday,
      remainingToday: remainingToday,
      budgetDay: budgetDay,
      perAi: List<GroupAiMemberStats>.unmodifiable(perAi),
      cost: GroupAiCostStats.fromJson(
        Map<String, Object?>.from(costRaw),
      ),
    );
  }
}

sealed class GroupAiStatsReadResult {
  const GroupAiStatsReadResult();
}

final class GroupAiStatsLoaded extends GroupAiStatsReadResult {
  const GroupAiStatsLoaded(this.stats);
  final GroupAiStats stats;
}

final class GroupAiStatsFailure extends GroupAiStatsReadResult {
  const GroupAiStatsFailure(this.problem);
  final GroupAiProblem problem;
}

/// Host-authenticated group AI configuration and status.
///
/// The host offers the settings GET/PUT, per-AI interval/mute writes, and the
/// R3/M4 read-only status route (`GET .../ai-stats`); per-AI mute state and
/// effective intervals are read from that status snapshot. The settings PUT is
/// a full replacement and has no revision field. When a [baseline] is
/// supplied, [saveSettings] performs a best-effort preflight read and refuses
/// with [GroupAiProblem.conflict] if the host snapshot changed. This protects
/// against silent overwrites but is not atomic: no `expectedRevision` field is
/// invented because the host route does not define one. Every request is one
/// explicit attempt; there is no automatic write replay.
class GroupAiApi {
  const GroupAiApi(this.connection);

  final HostConnection connection;

  String _settingsPath(String conversationId) =>
      Routes.groupAiSettings.replaceFirst(
        '{conversationId}',
        ConversationId.parse(conversationId).value,
      );

  String _statsPath(String conversationId) =>
      Routes.groupAiStats.replaceFirst(
        '{conversationId}',
        ConversationId.parse(conversationId).value,
      );

  /// Reads the success counters, limits, per-AI effective state and (when the
  /// caller is the model ledger principal) the cost block. A host without the
  /// R3/M4 route answers 404, surfaced as [GroupAiProblem.notFound] so the
  /// screen can say 「宿主不支持」 honestly while settings keep working.
  Future<GroupAiStatsReadResult> readStats(String conversationId) async {
    final String path;
    try {
      path = _statsPath(conversationId);
    } on FormatException {
      return const GroupAiStatsFailure(GroupAiProblem.invalidArgument);
    }
    try {
      final data = await connection.request(
        'GET',
        path,
        retryAuthentication: false,
      );
      return GroupAiStatsLoaded(GroupAiStats.fromJson(data));
    } on HostRequestException catch (error) {
      return GroupAiStatsFailure(_problem(error.failure.code));
    } on FormatException {
      return const GroupAiStatsFailure(GroupAiProblem.malformed);
    } on IOException {
      return const GroupAiStatsFailure(GroupAiProblem.unavailable);
    } on TimeoutException {
      return const GroupAiStatsFailure(GroupAiProblem.unavailable);
    } on StateError {
      return const GroupAiStatsFailure(GroupAiProblem.unavailable);
    }
  }

  String _perAiPath(String pattern, String conversationId, String accountId) =>
      pattern
          .replaceFirst(
            '{conversationId}',
            ConversationId.parse(conversationId).value,
          )
          .replaceFirst('{accountId}', AccountId.parse(accountId).value);

  Future<GroupAiReadResult> readSettings(String conversationId) async {
    final String path;
    try {
      path = _settingsPath(conversationId);
    } on FormatException {
      return const GroupAiReadFailure(GroupAiProblem.invalidArgument);
    }
    try {
      final data = await connection.request(
        'GET',
        path,
        retryAuthentication: false,
      );
      return GroupAiSettingsLoaded(GroupAiSettings.fromJson(data));
    } on HostRequestException catch (error) {
      return GroupAiReadFailure(_problem(error.failure.code));
    } on FormatException {
      return const GroupAiReadFailure(GroupAiProblem.malformed);
    } on IOException {
      return const GroupAiReadFailure(GroupAiProblem.unavailable);
    } on TimeoutException {
      return const GroupAiReadFailure(GroupAiProblem.unavailable);
    } on StateError {
      return const GroupAiReadFailure(GroupAiProblem.unavailable);
    }
  }

  Future<GroupAiSaveResult> saveSettings(
    String conversationId, {
    required GroupAiSettings? baseline,
    required GroupAiSettingsDraft draft,
  }) async {
    final String path;
    try {
      path = _settingsPath(conversationId);
    } on FormatException {
      return const GroupAiSaveFailure(GroupAiProblem.invalidArgument);
    }
    if (!draft.valid) {
      return const GroupAiSaveFailure(GroupAiProblem.invalidArgument);
    }
    if (baseline != null) {
      try {
        final current = GroupAiSettings.fromJson(
          await connection.request('GET', path, retryAuthentication: false),
        );
        if (!current.sameAs(baseline)) {
          return const GroupAiSaveFailure(GroupAiProblem.conflict);
        }
      } on HostRequestException catch (error) {
        return GroupAiSaveFailure(_problem(error.failure.code));
      } on FormatException {
        return const GroupAiSaveFailure(GroupAiProblem.malformed);
      } on IOException {
        return const GroupAiSaveFailure(GroupAiProblem.unavailable);
      } on TimeoutException {
        return const GroupAiSaveFailure(GroupAiProblem.unavailable);
      } on StateError {
        return const GroupAiSaveFailure(GroupAiProblem.unavailable);
      }
    }
    try {
      await connection.request(
        'PUT',
        path,
        body: draft.toJson(),
        retryAuthentication: false,
        allowEmptySuccess: true,
      );
    } on HostRequestException catch (error) {
      return GroupAiSaveFailure(_problem(error.failure.code));
    } on IOException {
      return const GroupAiSaveUnconfirmed(GroupAiProblem.unavailable);
    } on TimeoutException {
      return const GroupAiSaveUnconfirmed(GroupAiProblem.unavailable);
    } on StateError {
      return const GroupAiSaveUnconfirmed(GroupAiProblem.unavailable);
    }
    try {
      final data = await connection.request(
        'GET',
        path,
        retryAuthentication: false,
      );
      return GroupAiSettingsSaved(GroupAiSettings.fromJson(data));
    } on HostRequestException catch (error) {
      return GroupAiSaveUnconfirmed(_problem(error.failure.code));
    } on FormatException {
      return const GroupAiSaveUnconfirmed(GroupAiProblem.malformed);
    } on IOException {
      return const GroupAiSaveUnconfirmed(GroupAiProblem.unavailable);
    } on TimeoutException {
      return const GroupAiSaveUnconfirmed(GroupAiProblem.unavailable);
    } on StateError {
      return const GroupAiSaveUnconfirmed(GroupAiProblem.unavailable);
    }
  }

  /// Requires the actor to be the canonical operator of [accountId]; the host
  /// is authoritative. The route has no read counterpart.
  Future<GroupAiMutationResult> setInterval(
    String conversationId,
    String accountId, {
    required int seconds,
  }) async {
    if (seconds < 0 || seconds > groupAiMaxDurationSeconds) {
      return const GroupAiMutationFailure(GroupAiProblem.invalidArgument);
    }
    final String path;
    try {
      path = _perAiPath(Routes.groupAiInterval, conversationId, accountId);
    } on FormatException {
      return const GroupAiMutationFailure(GroupAiProblem.invalidArgument);
    }
    return _mutate(path, {'seconds': seconds});
  }

  /// Requires the group owner. Reads the host's explicit mute row; an absent
  /// row means not muted and is never inferred locally.
  Future<bool> readMuted(String conversationId, String accountId) async {
    final String path;
    try {
      path = _perAiPath(Routes.groupAiMute, conversationId, accountId);
    } on FormatException {
      throw const FormatException('群 AI 静音参数无效');
    }
    final json = await connection.request(
      'GET',
      path,
      retryAuthentication: false,
    );
    if (json.length != 1 || json['muted'] is! bool) {
      throw const FormatException('群 AI 静音响应无效');
    }
    return json['muted'] as bool;
  }

  /// Requires the group owner; the host is authoritative.
  Future<GroupAiMutationResult> setMuted(
    String conversationId,
    String accountId, {
    required bool muted,
  }) async {
    final String path;
    try {
      path = _perAiPath(Routes.groupAiMute, conversationId, accountId);
    } on FormatException {
      return const GroupAiMutationFailure(GroupAiProblem.invalidArgument);
    }
    return _mutate(path, {'muted': muted});
  }

  Future<GroupAiMutationResult> _mutate(
    String path,
    Map<String, Object?> body,
  ) async {
    try {
      await connection.request(
        'PUT',
        path,
        body: body,
        retryAuthentication: false,
        allowEmptySuccess: true,
      );
      return const GroupAiMutationAccepted();
    } on HostRequestException catch (error) {
      return GroupAiMutationFailure(_problem(error.failure.code));
    } on IOException {
      return const GroupAiMutationUnconfirmed(GroupAiProblem.unavailable);
    } on TimeoutException {
      return const GroupAiMutationUnconfirmed(GroupAiProblem.unavailable);
    } on StateError {
      return const GroupAiMutationUnconfirmed(GroupAiProblem.unavailable);
    }
  }

  static GroupAiProblem _problem(FailureCode code) => switch (code) {
    FailureCode.invalidArgument => GroupAiProblem.invalidArgument,
    FailureCode.unauthenticated ||
    FailureCode.forbidden => GroupAiProblem.denied,
    FailureCode.notFound => GroupAiProblem.notFound,
    FailureCode.conflict => GroupAiProblem.conflict,
    FailureCode.rateLimited ||
    FailureCode.budgetExhausted ||
    FailureCode.modelUnavailable ||
    FailureCode.internal ||
    FailureCode.unavailable => GroupAiProblem.unavailable,
  };
}
