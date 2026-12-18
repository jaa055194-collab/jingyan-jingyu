import 'strict_json.dart';
import 'time_zone_fields.dart';

/// R3/T3「计划投影」：时区、下次计划、补发窗、待处理状态与跳过原因。
///
/// 这些字段全部是宿主在既有设置读写路由上的**只增可选字段**（见
/// `docs/architecture/contract-compatibility.md` 第 3/4 节）。旧宿主整体缺失
/// 时一律为 null：客户端只做显式降级（“宿主未提供”），绝不自行换算时区、
/// 推断 DST 或伪造下次计划。
/// 计划当前的待处理状态（宿主判定，客户端只展示）。
enum ProactivePendingState {
  disabled,
  blocked,
  scheduled,
  deferred,
  claimed,
  due,
}

/// 最近一次跳过的原因（宿主判定；明细在 [ProactivePlanProjection.lastSkipDetail]）。
enum ProactiveSkipReason {
  quiet,
  expired,
  quota,
  budget,
  grantRevoked,
  planDisabled,
  level,
  globalStop,
  zoneUnknown,
  zoneChanged,
  modelUnavailable,
  failed,
  cancelled,
  superseded,
}

final class ProactivePlanProjection {
  const ProactivePlanProjection({
    this.timeZoneId,
    this.zoneRevision,
    this.timeZoneSource,
    this.effectiveOffsetMinutes,
    this.zoneDataVersion,
    this.catchUpMinutes,
    this.nextNominalLocal,
    this.nextDueLocal,
    this.nextNominalAtUtc,
    this.nextDueUtc,
    this.nextCatchUpUntilUtc,
    this.nextPlanLocalDay,
    this.nextPlanSlot,
    this.nextDeferredByQuiet,
    this.pendingState,
    this.pendingReason,
    this.lastAttemptAt,
    this.lastSkipAt,
    this.lastSkipReason,
    this.lastSkipDetail,
    this.asOf,
  });

  /// 旧宿主/未设置时的空投影：所有字段为 null。
  static const ProactivePlanProjection empty = ProactivePlanProjection();

  /// IANA 时区名；null 表示未设置（回退到显式偏移或未知）。
  final String? timeZoneId;
  final int? zoneRevision;
  final TimeZoneSource? timeZoneSource;

  /// `asOf` 时刻的有效偏移（分钟）。
  final int? effectiveOffsetMinutes;

  /// 宿主固定的 tzdb 版本，例如 `2026e`。
  final String? zoneDataVersion;

  /// 补发窗长度（分钟）；T3 口径为 15。
  final int? catchUpMinutes;

  /// 下次计划的本地名义时刻与顺延后的到期时刻（`yyyy-MM-dd HH:mm` 墙钟）。
  final String? nextNominalLocal;
  final String? nextDueLocal;

  /// 上述两个时刻对应的 UTC 时刻。
  final DateTime? nextNominalAtUtc;
  final DateTime? nextDueUtc;

  /// 到期后的补发截止（UTC）。
  final DateTime? nextCatchUpUntilUtc;

  final String? nextPlanLocalDay;
  final int? nextPlanSlot;

  /// 到期时刻是否因静默窗而顺延。
  final bool? nextDeferredByQuiet;

  final ProactivePendingState? pendingState;
  final String? pendingReason;

  final DateTime? lastAttemptAt;
  final DateTime? lastSkipAt;
  final ProactiveSkipReason? lastSkipReason;
  final String? lastSkipDetail;

  /// 本次判定时刻（UTC）。
  final DateTime? asOf;

  bool get hasNextPlan => nextDueUtc != null || nextDueLocal != null;

  /// 已知可选字段白名单；缺失一律为 null。
  static const Map<String, Object?> optionalFields = {
    'timeZoneId': null,
    'zoneRevision': null,
    'timeZoneSource': null,
    'effectiveOffsetMinutes': null,
    'zoneDataVersion': null,
    'catchUpMinutes': null,
    'nextNominalLocal': null,
    'nextDueLocal': null,
    'nextNominalAtUtc': null,
    'nextDueUtc': null,
    'nextCatchUpUntilUtc': null,
    'nextPlanLocalDay': null,
    'nextPlanSlot': null,
    'nextDeferredByQuiet': null,
    'pendingState': null,
    'pendingReason': null,
    'lastAttemptAt': null,
    'lastSkipAt': null,
    'lastSkipReason': null,
    'lastSkipDetail': null,
    'asOf': null,
  };

  /// 严格解析：字段存在时类型/范围/格式必须正确，跨字段不变量同样拒绝。
  static ProactivePlanProjection parse(StrictJsonObject fields) {
    final timeZoneId = readIanaTimeZoneId(fields, 'timeZoneId');
    final zoneRevision = fields.optionalInt('zoneRevision', min: 0);
    final source = readTimeZoneSource(fields, 'timeZoneSource');
    final effectiveOffset = fields.optionalInt(
      'effectiveOffsetMinutes',
      min: -840,
      max: 840,
    );
    final zoneDataVersion = readShortCode(fields, 'zoneDataVersion');
    final catchUpMinutes = fields.optionalInt(
      'catchUpMinutes',
      min: 0,
      max: 1440,
    );
    final nextNominalLocal = readLocalWallClock(fields, 'nextNominalLocal');
    final nextDueLocal = readLocalWallClock(fields, 'nextDueLocal');
    final nextNominalAtUtc = fields.optionalUtc('nextNominalAtUtc');
    final nextDueUtc = fields.optionalUtc('nextDueUtc');
    final nextCatchUpUntilUtc = fields.optionalUtc('nextCatchUpUntilUtc');
    final nextPlanLocalDay = readLocalDay(fields, 'nextPlanLocalDay');
    final nextPlanSlot = fields.optionalInt('nextPlanSlot', min: 0, max: 1439);
    final nextDeferredByQuiet = fields.optionalBool('nextDeferredByQuiet');
    final pendingState = switch (fields.optionalString('pendingState')) {
      null => null,
      'disabled' => ProactivePendingState.disabled,
      'blocked' => ProactivePendingState.blocked,
      'scheduled' => ProactivePendingState.scheduled,
      'deferred' => ProactivePendingState.deferred,
      'claimed' => ProactivePendingState.claimed,
      'due' => ProactivePendingState.due,
      _ => fields.invalid(),
    };
    final pendingReason = readMachineDetail(fields, 'pendingReason');
    final lastAttemptAt = fields.optionalUtc('lastAttemptAt');
    final lastSkipAt = fields.optionalUtc('lastSkipAt');
    final lastSkipReason = switch (fields.optionalString('lastSkipReason')) {
      null => null,
      'quiet' => ProactiveSkipReason.quiet,
      'expired' => ProactiveSkipReason.expired,
      'quota' => ProactiveSkipReason.quota,
      'budget' => ProactiveSkipReason.budget,
      'grant_revoked' => ProactiveSkipReason.grantRevoked,
      'plan_disabled' => ProactiveSkipReason.planDisabled,
      'level' => ProactiveSkipReason.level,
      'global_stop' => ProactiveSkipReason.globalStop,
      'zone_unknown' => ProactiveSkipReason.zoneUnknown,
      'zone_changed' => ProactiveSkipReason.zoneChanged,
      'model_unavailable' => ProactiveSkipReason.modelUnavailable,
      'failed' => ProactiveSkipReason.failed,
      'cancelled' => ProactiveSkipReason.cancelled,
      'superseded' => ProactiveSkipReason.superseded,
      _ => fields.invalid(),
    };
    final lastSkipDetail = readMachineDetail(fields, 'lastSkipDetail');
    final asOf = fields.optionalUtc('asOf');

    // 跨字段不变量：静默顺延只会把到期推后；补发窗截止不早于到期；时区来源与
    // 时区名不能自相矛盾。
    if (nextNominalAtUtc != null &&
        nextDueUtc != null &&
        nextDueUtc.isBefore(nextNominalAtUtc)) {
      fields.invalid();
    }
    if (nextDueUtc != null &&
        nextCatchUpUntilUtc != null &&
        nextCatchUpUntilUtc.isBefore(nextDueUtc)) {
      fields.invalid();
    }
    if (timeZoneId != null && source == TimeZoneSource.legacyOffset) {
      fields.invalid();
    }
    if (source == TimeZoneSource.iana && timeZoneId == null) {
      fields.invalid();
    }
    return ProactivePlanProjection(
      timeZoneId: timeZoneId,
      zoneRevision: zoneRevision,
      timeZoneSource: source,
      effectiveOffsetMinutes: effectiveOffset,
      zoneDataVersion: zoneDataVersion,
      catchUpMinutes: catchUpMinutes,
      nextNominalLocal: nextNominalLocal,
      nextDueLocal: nextDueLocal,
      nextNominalAtUtc: nextNominalAtUtc,
      nextDueUtc: nextDueUtc,
      nextCatchUpUntilUtc: nextCatchUpUntilUtc,
      nextPlanLocalDay: nextPlanLocalDay,
      nextPlanSlot: nextPlanSlot,
      nextDeferredByQuiet: nextDeferredByQuiet,
      pendingState: pendingState,
      pendingReason: pendingReason,
      lastAttemptAt: lastAttemptAt,
      lastSkipAt: lastSkipAt,
      lastSkipReason: lastSkipReason,
      lastSkipDetail: lastSkipDetail,
      asOf: asOf,
    );
  }
}

/// PUT 的可选 `timeZoneId` 三态：缺省=不变；[ProactiveTimeZoneSet]=写入 IANA；
/// [ProactiveTimeZoneCleared]=清除并回退到显式 `offsetMinutes`。
sealed class ProactiveTimeZoneUpdate {
  const ProactiveTimeZoneUpdate();
}

final class ProactiveTimeZoneUnchanged extends ProactiveTimeZoneUpdate {
  const ProactiveTimeZoneUnchanged();
}

final class ProactiveTimeZoneSet extends ProactiveTimeZoneUpdate {
  const ProactiveTimeZoneSet(this.id);

  final String id;
}

final class ProactiveTimeZoneCleared extends ProactiveTimeZoneUpdate {
  const ProactiveTimeZoneCleared();
}

/// 写入请求体里的 `timeZoneId` 键：不变时整键省略。
Map<String, Object?> proactiveTimeZoneBody(ProactiveTimeZoneUpdate update) =>
    switch (update) {
      ProactiveTimeZoneUnchanged() => const {},
      ProactiveTimeZoneSet(:final id) => {'timeZoneId': id},
      ProactiveTimeZoneCleared() => const {'timeZoneId': null},
    };
