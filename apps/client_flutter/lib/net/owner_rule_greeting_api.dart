import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'proactive_plan_projection.dart';
import 'strict_json.dart';
import 'time_zone_fields.dart';

enum GreetingProblem { refused, malformed, unavailable, conflict, unknown }

sealed class GreetingResult {
  const GreetingResult();
}

final class GreetingUnavailable extends GreetingResult {
  const GreetingUnavailable(this.problem);
  final GreetingProblem problem;
}

final class GreetingSettingsLoaded extends GreetingResult {
  const GreetingSettingsLoaded(this.state);
  final OwnerRuleGreetingSettings state;
}

final class GreetingSettingsWritten extends GreetingResult {
  const GreetingSettingsWritten(this.state);
  final OwnerRuleGreetingSettings state;
}

final class GlobalGreetingStopLoaded extends GreetingResult {
  const GlobalGreetingStopLoaded(this.state);
  final GlobalGreetingStop state;
}

final class GlobalGreetingStopWritten extends GreetingResult {
  const GlobalGreetingStopWritten(this.state);
  final GlobalGreetingStop state;
}

final class OwnerRuleGreetingSettings {
  const OwnerRuleGreetingSettings({
    required this.aiProfileId,
    required this.revision,
    required this.enabled,
    required this.localMinute,
    required this.offsetMinutes,
    required this.quietStartMinute,
    required this.quietEndMinute,
    required this.globalBlocked,
    required this.globalRevision,
    required this.socialLevel,
    required this.chatRevision,
    required this.budgetReady,
    required this.lastSentAt,
    this.plan = ProactivePlanProjection.empty,
  });

  final String aiProfileId;
  final int revision;
  final bool enabled;
  final int localMinute;
  final int? offsetMinutes;
  final int quietStartMinute;
  final int quietEndMinute;
  final bool globalBlocked;
  final int globalRevision;
  final String? socialLevel;
  final int? chatRevision;
  final bool budgetReady;
  final DateTime? lastSentAt;

  /// R3/T3 计划投影（时区、下次计划、补发窗、待处理状态、跳过原因）。
  /// 旧宿主整体缺失时为 [ProactivePlanProjection.empty]，只做显式降级。
  final ProactivePlanProjection plan;

  bool get prerequisitesReady =>
      !globalBlocked &&
      const {'L3', 'L4'}.contains(socialLevel) &&
      chatRevision != null;

  factory OwnerRuleGreetingSettings.fromJson(
    String aiId,
    Map<String, Object?> json,
  ) {
    const requiredFields = {
      'revision',
      'enabled',
      'localMinute',
      'offsetMinutes',
      'quietStartMinute',
      'quietEndMinute',
      'globalBlocked',
      'globalRevision',
      'socialLevel',
      'chatRevision',
      'budgetReady',
      'lastSentAt',
    };
    final fields = StrictJsonObject(
      json,
      requiredFields: requiredFields,
      optionalFields: ProactivePlanProjection.optionalFields,
      message: 'Greeting settings response invalid',
    );
    AiId.parse(aiId);
    final revision = fields.requiredInt('revision', min: 0);
    final enabled = fields.requiredBool('enabled');
    final local = fields.requiredInt('localMinute', min: 0, max: 1439);
    final offset = fields.requiredNullableInt(
      'offsetMinutes',
      min: -840,
      max: 840,
    );
    final quietStart = fields.requiredInt(
      'quietStartMinute',
      min: 0,
      max: 1439,
    );
    final quietEnd = fields.requiredInt('quietEndMinute', min: 0, max: 1439);
    final blocked = fields.requiredBool('globalBlocked');
    final globalRevision = fields.requiredInt('globalRevision', min: 0);
    final socialLevel = fields.requiredNullableString('socialLevel');
    if (socialLevel != null &&
        !const {'L0', 'L1', 'L2', 'L3', 'L4'}.contains(socialLevel)) {
      fields.invalid();
    }
    final chatRevision = fields.requiredNullableInt('chatRevision', min: 1);
    final budgetReady = fields.requiredBool('budgetReady');
    final lastSentAt = fields.requiredNullableUtc('lastSentAt');
    final plan = ProactivePlanProjection.parse(fields);
    // 授权态必须有可解析的时区：显式偏移或 IANA 时区名（二者皆缺则无法判定）。
    if (quietStart == quietEnd ||
        (enabled &&
            ((offset == null && plan.timeZoneId == null) ||
                blocked ||
                !const {'L3', 'L4'}.contains(socialLevel) ||
                chatRevision == null))) {
      fields.invalid();
    }
    return OwnerRuleGreetingSettings(
      aiProfileId: aiId,
      revision: revision,
      enabled: enabled,
      localMinute: local,
      offsetMinutes: offset,
      quietStartMinute: quietStart,
      quietEndMinute: quietEnd,
      globalBlocked: blocked,
      globalRevision: globalRevision,
      socialLevel: socialLevel,
      chatRevision: chatRevision,
      budgetReady: budgetReady,
      lastSentAt: lastSentAt,
      plan: plan,
    );
  }
}

final class GlobalGreetingStop {
  const GlobalGreetingStop({required this.revision, required this.blocked});

  final int revision;
  final bool blocked;

  factory GlobalGreetingStop.fromJson(Map<String, Object?> json) {
    final fields = StrictJsonObject(
      json,
      requiredFields: const {'revision', 'blocked'},
      message: 'Greeting stop response invalid',
    );
    return GlobalGreetingStop(
      revision: fields.requiredInt('revision', min: 0),
      blocked: fields.requiredBool('blocked'),
    );
  }
}

class OwnerRuleGreetingApi {
  const OwnerRuleGreetingApi(this.connection);

  final HostConnection connection;

  String _settingsPath(String aiId) => Routes.aiOwnerRuleGreeting.replaceFirst(
    '{aiId}',
    Uri.encodeComponent(AiId.parse(aiId).value),
  );

  Future<GreetingResult> readSettings(String aiId) async {
    final String path;
    try {
      path = _settingsPath(aiId);
    } on FormatException {
      return const GreetingUnavailable(GreetingProblem.refused);
    }
    try {
      final data = await connection.request(
        'GET',
        path,
        retryAuthentication: false,
      );
      return GreetingSettingsLoaded(
        OwnerRuleGreetingSettings.fromJson(aiId, data),
      );
    } on HostRequestException catch (error) {
      return GreetingUnavailable(_problem(error, writing: false));
    } on FormatException {
      return const GreetingUnavailable(GreetingProblem.malformed);
    } on IOException {
      return const GreetingUnavailable(GreetingProblem.unavailable);
    } on TimeoutException {
      return const GreetingUnavailable(GreetingProblem.unavailable);
    } on StateError {
      return const GreetingUnavailable(GreetingProblem.unavailable);
    }
  }

  Future<GreetingResult> writeSettings(
    String aiId, {
    required OwnerRuleGreetingSettings current,
    required bool enabled,
    required int localMinute,
    required int? offsetMinutes,
    required int quietStartMinute,
    required int quietEndMinute,
    ProactiveTimeZoneUpdate timeZone = const ProactiveTimeZoneUnchanged(),
  }) async {
    if (current.aiProfileId != aiId ||
        localMinute < 0 ||
        localMinute > 1439 ||
        quietStartMinute < 0 ||
        quietStartMinute > 1439 ||
        quietEndMinute < 0 ||
        quietEndMinute > 1439 ||
        quietStartMinute == quietEndMinute ||
        (offsetMinutes != null && !_offset(offsetMinutes)) ||
        (timeZone is ProactiveTimeZoneSet &&
            !isValidIanaTimeZoneId(timeZone.id)) ||
        (enabled &&
            (!current.prerequisitesReady ||
                !current.budgetReady ||
                // R3/T3：本次请求、已存 IANA 或显式偏移任一可用即可（宿主口径）。
                (offsetMinutes == null &&
                    current.plan.timeZoneId == null &&
                    timeZone is! ProactiveTimeZoneSet)))) {
      return const GreetingUnavailable(GreetingProblem.refused);
    }
    final String path;
    try {
      path = _settingsPath(aiId);
    } on FormatException {
      return const GreetingUnavailable(GreetingProblem.refused);
    }
    try {
      final data = await connection.request(
        'PUT',
        path,
        body: {
          'expectedRevision': current.revision,
          'enabled': enabled,
          'localMinute': localMinute,
          'offsetMinutes': offsetMinutes,
          'quietStartMinute': quietStartMinute,
          'quietEndMinute': quietEndMinute,
          'expectedChatRevision': enabled ? current.chatRevision : null,
          'expectedGlobalRevision': enabled ? current.globalRevision : null,
          ...proactiveTimeZoneBody(timeZone),
        },
        retryAuthentication: false,
      );
      final next = OwnerRuleGreetingSettings.fromJson(aiId, data);
      if (next.revision != current.revision + 1 ||
          next.enabled != enabled ||
          next.localMinute != localMinute ||
          next.offsetMinutes != offsetMinutes ||
          next.quietStartMinute != quietStartMinute ||
          next.quietEndMinute != quietEndMinute ||
          (enabled &&
              (next.globalRevision != current.globalRevision ||
                  next.chatRevision != current.chatRevision)) ||
          (timeZone is ProactiveTimeZoneSet &&
              next.plan.timeZoneId != timeZone.id) ||
          (timeZone is ProactiveTimeZoneCleared &&
              next.plan.timeZoneId != null)) {
        return const GreetingUnavailable(GreetingProblem.unknown);
      }
      return GreetingSettingsWritten(next);
    } on HostRequestException catch (error) {
      return GreetingUnavailable(_problem(error, writing: true));
    } on FormatException {
      return const GreetingUnavailable(GreetingProblem.unknown);
    } on IOException {
      return const GreetingUnavailable(GreetingProblem.unknown);
    } on TimeoutException {
      return const GreetingUnavailable(GreetingProblem.unknown);
    } on StateError {
      return const GreetingUnavailable(GreetingProblem.unknown);
    }
  }

  Future<GreetingResult> readGlobalStop() async {
    try {
      final data = await connection.request(
        'GET',
        Routes.ownerRuleGreetingStop,
        retryAuthentication: false,
      );
      return GlobalGreetingStopLoaded(GlobalGreetingStop.fromJson(data));
    } on HostRequestException catch (error) {
      return GreetingUnavailable(_problem(error, writing: false));
    } on FormatException {
      return const GreetingUnavailable(GreetingProblem.malformed);
    } on IOException {
      return const GreetingUnavailable(GreetingProblem.unavailable);
    } on TimeoutException {
      return const GreetingUnavailable(GreetingProblem.unavailable);
    } on StateError {
      return const GreetingUnavailable(GreetingProblem.unavailable);
    }
  }

  Future<GreetingResult> writeGlobalStop({
    required GlobalGreetingStop current,
    required bool blocked,
  }) async {
    try {
      final data = await connection.request(
        'PUT',
        Routes.ownerRuleGreetingStop,
        body: {'expectedRevision': current.revision, 'blocked': blocked},
        retryAuthentication: false,
      );
      final next = GlobalGreetingStop.fromJson(data);
      if (next.revision != current.revision + 1 || next.blocked != blocked) {
        return const GreetingUnavailable(GreetingProblem.unknown);
      }
      return GlobalGreetingStopWritten(next);
    } on HostRequestException catch (error) {
      return GreetingUnavailable(_problem(error, writing: true));
    } on FormatException {
      return const GreetingUnavailable(GreetingProblem.unknown);
    } on IOException {
      return const GreetingUnavailable(GreetingProblem.unknown);
    } on TimeoutException {
      return const GreetingUnavailable(GreetingProblem.unknown);
    } on StateError {
      return const GreetingUnavailable(GreetingProblem.unknown);
    }
  }

  static bool _offset(int value) => value >= -840 && value <= 840;

  static GreetingProblem _problem(
    HostRequestException error, {
    required bool writing,
  }) => switch (error.failure.code) {
    FailureCode.invalidArgument ||
    FailureCode.unauthenticated ||
    FailureCode.forbidden ||
    FailureCode.notFound => GreetingProblem.refused,
    FailureCode.conflict => GreetingProblem.conflict,
    _ => writing ? GreetingProblem.unknown : GreetingProblem.unavailable,
  };
}
