import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// Largest duration the host accepts on these routes (safe int64 microseconds).
const int groupAiMaxDurationSeconds = 9223372036854;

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

  /// Maximum admitted posts per AI in one round. The host requires at least 1.
  final int maxPerRound;

  /// Read-only shared baseline maintained by the host. Owners cannot set it on
  /// the settings route; per-AI overrides use [GroupAiApi.setInterval].
  final int minIntervalSeconds;

  /// Whether an AI may speak without being mentioned.
  final bool autonomousInterjection;

  /// Minimum gap between autonomous interjections, in seconds.
  final int interjectionGapSeconds;

  /// AI host mode. The host links this on to autonomous interjection.
  final bool hosting;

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

  GroupAiSettingsDraft get draft => GroupAiSettingsDraft(
    dailyCap: dailyCap,
    maxPerRound: maxPerRound,
    autonomousInterjection: autonomousInterjection,
    interjectionGapSeconds: interjectionGapSeconds,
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

  bool get valid =>
      dailyCap >= 0 &&
      maxPerRound >= 1 &&
      interjectionGapSeconds >= 0 &&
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

/// Host-authenticated group AI configuration.
///
/// The host offers four routes: settings GET/PUT, per-AI interval PUT, and
/// per-AI mute PUT. It exposes no per-AI mute/interval read route, so this API
/// cannot truthfully display that state; it only writes it.
///
/// The settings PUT is a full replacement and has no revision field. When a
/// [baseline] is supplied, [saveSettings] performs a best-effort preflight read
/// and refuses with [GroupAiProblem.conflict] if the host snapshot changed.
/// This protects against silent overwrites but is not atomic: no
/// `expectedRevision` field is invented because the host route does not define
/// one. Every request is one explicit attempt; there is no automatic write
/// replay.
class GroupAiApi {
  const GroupAiApi(this.connection);

  final HostConnection connection;

  String _settingsPath(String conversationId) =>
      Routes.groupAiSettings.replaceFirst(
        '{conversationId}',
        ConversationId.parse(conversationId).value,
      );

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
