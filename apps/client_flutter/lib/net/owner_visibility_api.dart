import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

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
  });

  final String scheduleId;
  final String prompt;
  final String dueAt;
  final String recurrence;
  final bool enabled;
  final bool deliverToChat;
  final String? lastStatus;

  factory AgentScheduleItem.fromJson(Object? value) {
    final json = _map(value, '定时任务响应无效');
    if (json['scheduleId'] is! String ||
        json['prompt'] is! String ||
        json['dueAt'] is! String ||
        json['recurrence'] is! String ||
        json['enabled'] is! bool ||
        json['deliverToChat'] is! bool) {
      throw const FormatException('定时任务响应无效');
    }
    return AgentScheduleItem(
      scheduleId: json['scheduleId']! as String,
      prompt: json['prompt']! as String,
      dueAt: json['dueAt']! as String,
      recurrence: json['recurrence']! as String,
      enabled: json['enabled']! as bool,
      deliverToChat: json['deliverToChat']! as bool,
      lastStatus: json['lastStatus'] as String?,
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
