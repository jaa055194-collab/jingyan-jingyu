import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'strict_json.dart';
import 'time_zone_fields.dart';

/// One effective authorization switch of one AI, as reported by the host.
final class VisibilitySwitch {
  const VisibilitySwitch({
    required this.id,
    required this.state,
    required this.reason,
    required this.disableHint,
  });

  final String id;
  final String state;
  final String reason;
  final String disableHint;

  factory VisibilitySwitch.fromJson(Object? value) {
    final json = _map(value, '可见性开关响应无效');
    if (json['id'] is! String ||
        json['state'] is! String ||
        json['reason'] is! String ||
        json['disableHint'] is! String) {
      throw const FormatException('可见性开关响应无效');
    }
    return VisibilitySwitch(
      id: json['id']! as String,
      state: json['state']! as String,
      reason: json['reason']! as String,
      disableHint: json['disableHint']! as String,
    );
  }
}

final class VisibilityHealth {
  const VisibilityHealth({
    required this.tokenAccounting,
    required this.window,
    required this.recentMessages,
    required this.recentBytes,
    required this.gates,
    required this.unansweredAvailable,
    required this.unansweredReason,
    required this.unansweredPending,
    required this.unansweredPaused,
  });

  final String tokenAccounting;
  final String window;
  final int recentMessages;
  final int recentBytes;
  final List<VisibilitySwitch> gates;
  final bool unansweredAvailable;
  final String? unansweredReason;
  final int unansweredPending;
  final int unansweredPaused;

  factory VisibilityHealth.fromJson(Object? value) {
    final json = _map(value, '健康度响应无效');
    final gates = json['gates'];
    final unanswered = json['unanswered'];
    if (json['tokenAccounting'] is! String ||
        json['window'] is! String ||
        json['recentMessages'] is! int ||
        json['recentBytes'] is! int ||
        gates is! List ||
        unanswered is! Map ||
        unanswered['available'] is! bool) {
      throw const FormatException('健康度响应无效');
    }
    return VisibilityHealth(
      tokenAccounting: json['tokenAccounting']! as String,
      window: json['window']! as String,
      recentMessages: json['recentMessages']! as int,
      recentBytes: json['recentBytes']! as int,
      gates: List<VisibilitySwitch>.unmodifiable(
        gates.map(VisibilitySwitch.fromJson),
      ),
      unansweredAvailable: unanswered['available']! as bool,
      unansweredReason: unanswered['reason'] as String?,
      unansweredPending: unanswered['pendingItems'] as int? ?? 0,
      unansweredPaused: unanswered['pausedItems'] as int? ?? 0,
    );
  }
}

/// Read-only client for the per-AI visibility and health projection.
final class OwnerVisibilityApi {
  const OwnerVisibilityApi(this.connection);
  final HostConnection connection;

  String _path(String pattern, String aiId) => pattern.replaceFirst(
    '{aiId}',
    Uri.encodeComponent(validateId(aiId, kind: 'ai')),
  );

  Future<List<VisibilitySwitch>> switches(String aiId) async {
    final json = await _get(_path(Routes.aiVisibility, aiId));
    final rows = json['switches'];
    if (rows is! List) throw const FormatException('可见性响应无效');
    return List<VisibilitySwitch>.unmodifiable(
      rows.map(VisibilitySwitch.fromJson),
    );
  }

  Future<VisibilityHealth> health(String aiId) async =>
      VisibilityHealth.fromJson(await _get(_path(Routes.aiVisibilityHealth, aiId)));

  Future<Map<String, Object?>> _get(String path) async {
    try {
      return await connection.request('GET', path, retryAuthentication: false);
    } on FormatException {
      rethrow;
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }
}

/// R3/T3：Agent 定时任务逐条的待处理状态（可选；旧宿主不返回）。
enum AgentSchedulePendingState { scheduled, disabled }

/// R3/T3：Agent 定时任务逐条的跳过原因（可选；旧宿主不返回）。
enum AgentScheduleSkipReason { planDisabled }

/// One scheduled agent run, as listed by the existing host control plane.
final class AgentScheduleItem {
  const AgentScheduleItem({
    required this.scheduleId,
    required this.prompt,
    required this.dueAt,
    required this.recurrence,
    required this.enabled,
    required this.deliverToChat,
    required this.lastStatus,
    this.nextDueUtc,
    this.nextDueLocal,
    this.pendingState,
    this.lastSkipReason,
  });

  final String scheduleId;
  final String prompt;
  final String dueAt;
  final String recurrence;
  final bool enabled;
  final bool deliverToChat;
  final String? lastStatus;

  /// R3/T3 逐条下次计划与跳过原因（宿主不给时为 null，不伪造）。
  final DateTime? nextDueUtc;
  final String? nextDueLocal;
  final AgentSchedulePendingState? pendingState;
  final AgentScheduleSkipReason? lastSkipReason;

  /// 已知可选字段白名单：宿主既有投影键 + R3/T3 追加键；缺失一律为 null。
  static const Map<String, Object?> optionalFields = {
    'aiId': null,
    'allowedToolIds': null,
    'budgetCaps': null,
    'lastRunId': null,
    'lastStatus': null,
    'lastDeliveryStatus': null,
    'lastFiredAt': null,
    'consumedAt': null,
    'createdAt': null,
    'updatedAt': null,
    'nextDueUtc': null,
    'nextDueLocal': null,
    'pendingState': null,
    'lastSkipReason': null,
  };

  factory AgentScheduleItem.fromJson(Object? value) {
    final fields = StrictJsonObject(
      value,
      requiredFields: const {
        'scheduleId',
        'prompt',
        'dueAt',
        'recurrence',
        'enabled',
        'deliverToChat',
      },
      optionalFields: optionalFields,
      message: '定时任务响应无效',
    );
    final pendingState = switch (fields.optionalString('pendingState')) {
      null => null,
      'scheduled' => AgentSchedulePendingState.scheduled,
      'disabled' => AgentSchedulePendingState.disabled,
      _ => fields.invalid(),
    };
    final lastSkipReason = switch (fields.optionalString('lastSkipReason')) {
      null => null,
      'plan_disabled' => AgentScheduleSkipReason.planDisabled,
      _ => fields.invalid(),
    };
    return AgentScheduleItem(
      scheduleId: fields.requiredString('scheduleId'),
      prompt: fields.requiredString('prompt'),
      dueAt: fields.requiredString('dueAt'),
      recurrence: fields.requiredString('recurrence'),
      enabled: fields.requiredBool('enabled'),
      deliverToChat: fields.requiredBool('deliverToChat'),
      lastStatus: fields.optionalString('lastStatus'),
      nextDueUtc: fields.optionalUtc('nextDueUtc'),
      nextDueLocal: readLocalWallClock(fields, 'nextDueLocal'),
      pendingState: pendingState,
      lastSkipReason: lastSkipReason,
    );
  }
}

/// Client for the existing owner-scoped schedule control plane. Listing is a
/// GET; pausing and resuming reuse the host's explicit `enabled` route.
final class AgentSchedulesApi {
  const AgentSchedulesApi(this.connection);
  final HostConnection connection;

  static const String listPath = '/api/v1/agent-schedules';

  Future<List<AgentScheduleItem>> list(String aiId) async {
    final json = await connection.request(
      'GET',
      '$listPath?aiId=${Uri.encodeQueryComponent(aiId)}',
      retryAuthentication: false,
    );
    final rows = json['schedules'];
    if (rows is! List) throw const FormatException('定时任务响应无效');
    return List<AgentScheduleItem>.unmodifiable(
      rows.map(AgentScheduleItem.fromJson),
    );
  }

  Future<void> setEnabled(String scheduleId, bool enabled) async {
    await connection.request(
      'POST',
      '$listPath/${Uri.encodeComponent(scheduleId)}/enabled',
      body: {'enabled': enabled},
      retryAuthentication: false,
    );
  }
}

Map<String, Object?> _map(Object? value, String message) {
  if (value is! Map<String, Object?>) throw FormatException(message);
  return value;
}
