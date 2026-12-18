import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'strict_json.dart';
import 'time_zone_fields.dart';

enum ScheduleStatus { pending, delivered, cancelled, expired }

enum ScheduleProblem { refused, unavailable, unknown }

/// R3/T3：宿主给出的逐条待处理状态（可选；旧宿主不返回）。
enum ScheduledPendingState { scheduled, due, delivered, cancelled, expired }

/// R3/T3：宿主给出的逐条跳过原因（可选；旧宿主不返回）。
enum ScheduledSkipReason { expired, cancelled }

sealed class ScheduleResult {
  const ScheduleResult();
}

final class ScheduleCreated extends ScheduleResult {
  const ScheduleCreated(this.item);
  final ScheduledMessage item;
}

final class ScheduleLoaded extends ScheduleResult {
  const ScheduleLoaded(
    this.items, {
    required this.hasMore,
    this.asOf,
    this.timeZoneId,
    this.timeZoneSource,
  });
  final List<ScheduledMessage> items;
  final bool hasMore;

  /// R3/T3 列表投影的判定时刻与时区来源（旧宿主不返回）。
  final DateTime? asOf;
  final String? timeZoneId;
  final TimeZoneSource? timeZoneSource;
}

final class ScheduleCancelled extends ScheduleResult {
  const ScheduleCancelled();
}

final class ScheduleFailure extends ScheduleResult {
  const ScheduleFailure(this.problem);
  final ScheduleProblem problem;

  @override
  bool operator ==(Object other) =>
      other is ScheduleFailure && other.problem == problem;
  @override
  int get hashCode => problem.hashCode;
}

final class ScheduledMessage {
  const ScheduledMessage({
    required this.id,
    required this.conversationId,
    required this.at,
    required this.status,
    this.nextDueLocal,
    this.catchUpUntilUtc,
    this.pendingState,
    this.lastSkipReason,
    this.lastSkipDetail,
  });

  final String id;
  final String conversationId;
  final DateTime at;
  final ScheduleStatus status;

  /// R3/T3 逐条下次计划（本地墙钟 `yyyy-MM-dd HH:mm`；宿主不给时不伪造）。
  final String? nextDueLocal;

  /// R3/T3 补发截止（UTC）。
  final DateTime? catchUpUntilUtc;
  final ScheduledPendingState? pendingState;
  final ScheduledSkipReason? lastSkipReason;
  final String? lastSkipDetail;

  /// 已知可选字段白名单；缺失一律为 null。
  static const Map<String, Object?> optionalFields = {
    'nextDueLocal': null,
    'catchUpUntilUtc': null,
    'pendingState': null,
    'lastSkipReason': null,
    'lastSkipDetail': null,
  };

  static ScheduledMessage? tryParse(Object? value, String conversationId) {
    try {
      final fields = StrictJsonObject(
        value,
        requiredFields: const {'id', 'conversationId', 'deliverAt', 'status'},
        optionalFields: optionalFields,
        message: '定时消息响应无效',
      );
      final id = fields.requiredString('id');
      final group = fields.requiredString('conversationId');
      if (group != conversationId) return null;
      validateId(id, kind: 'scheduledMessage');
      validateId(group, kind: 'conversation');
      final at = fields.requiredUtc('deliverAt');
      final status = switch (fields.requiredString('status')) {
        'pending' => ScheduleStatus.pending,
        'delivered' => ScheduleStatus.delivered,
        'cancelled' => ScheduleStatus.cancelled,
        'expired' => ScheduleStatus.expired,
        _ => fields.invalid(),
      };
      final pendingState = switch (fields.optionalString('pendingState')) {
        null => null,
        'scheduled' => ScheduledPendingState.scheduled,
        'due' => ScheduledPendingState.due,
        'delivered' => ScheduledPendingState.delivered,
        'cancelled' => ScheduledPendingState.cancelled,
        'expired' => ScheduledPendingState.expired,
        _ => fields.invalid(),
      };
      final lastSkipReason = switch (fields.optionalString('lastSkipReason')) {
        null => null,
        'expired' => ScheduledSkipReason.expired,
        'cancelled' => ScheduledSkipReason.cancelled,
        _ => fields.invalid(),
      };
      return ScheduledMessage(
        id: id,
        conversationId: group,
        at: at,
        status: status,
        nextDueLocal: readLocalWallClock(fields, 'nextDueLocal'),
        catchUpUntilUtc: fields.optionalUtc('catchUpUntilUtc'),
        pendingState: pendingState,
        lastSkipReason: lastSkipReason,
        lastSkipDetail: readMachineDetail(fields, 'lastSkipDetail'),
      );
    } on FormatException {
      return null;
    }
  }
}

/// The existing host contract. All reads are sender-and-conversation-scoped;
/// no body or another account's metadata crosses this adapter.
class ScheduledMessagesApi {
  const ScheduledMessagesApi(this.connection);
  final HostConnection connection;

  static const maxResponseBytes = 64 * 1024;
  static const maxTextBytes = 64 * 1024;

  String _collection(String conversationId) {
    validateId(conversationId, kind: 'conversation');
    return Routes.scheduledMessages.replaceFirst(
      '{conversationId}',
      Uri.encodeComponent(conversationId),
    );
  }

  String _item(String conversationId, String scheduledId) {
    validateId(scheduledId, kind: 'scheduledMessage');
    return Routes.scheduledMessage
        .replaceFirst('{conversationId}', Uri.encodeComponent(conversationId))
        .replaceFirst('{scheduledId}', Uri.encodeComponent(scheduledId));
  }

  Future<ScheduleResult> create(
    String conversationId, {
    required String text,
    required DateTime at,
  }) async {
    final body = {'text': text};
    if (text.trim().isEmpty ||
        body.length != 1 ||
        utf8.encode(jsonEncode(body)).length > maxTextBytes ||
        !at.isUtc ||
        !at.isAfter(DateTime.now().toUtc())) {
      return const ScheduleFailure(ScheduleProblem.refused);
    }
    final String path;
    try {
      path = _collection(conversationId);
    } on FormatException {
      return const ScheduleFailure(ScheduleProblem.refused);
    }
    try {
      final payload = await connection.requestBoundedObject(
        'POST',
        path,
        body: {'kind': 'text', 'body': body, 'deliverAt': at.toIso8601String()},
        maxResponseBytes: maxResponseBytes,
        expectedStatus: 200,
      );
      final item = ScheduledMessage.tryParse(payload, conversationId);
      if (item == null ||
          item.status != ScheduleStatus.pending ||
          item.at != at) {
        return const ScheduleFailure(ScheduleProblem.unknown);
      }
      return ScheduleCreated(item);
    } on HostRequestException catch (error) {
      return ScheduleFailure(_problem(error, writing: true));
    } on FormatException {
      return const ScheduleFailure(ScheduleProblem.unknown);
    } on IOException {
      return const ScheduleFailure(ScheduleProblem.unknown);
    } on TimeoutException {
      return const ScheduleFailure(ScheduleProblem.unknown);
    } on StateError {
      return const ScheduleFailure(ScheduleProblem.unknown);
    }
  }

  Future<ScheduleResult> read(
    String conversationId, {
    String? knownId,
    String? timeZoneId,
  }) async {
    final String path;
    final Map<String, String>? query;
    try {
      path = _collection(conversationId);
      final params = <String, String>{};
      if (knownId != null) {
        params['scheduledId'] = validateId(knownId, kind: 'scheduledMessage');
      }
      if (timeZoneId != null) {
        // 仅本地展示建议值；不传时宿主返回的 nextDueLocal 为 null，不伪造。
        if (!isValidIanaTimeZoneId(timeZoneId)) {
          throw const FormatException('时区字段无效');
        }
        params['timeZoneId'] = timeZoneId;
      }
      query = params.isEmpty ? null : params;
    } on FormatException {
      return const ScheduleFailure(ScheduleProblem.refused);
    }
    try {
      final payload = await connection.requestBoundedObject(
        'GET',
        path,
        query: query,
        maxResponseBytes: maxResponseBytes,
        expectedStatus: 200,
      );
      final fields = StrictJsonObject(
        payload,
        requiredFields: const {'scheduledMessages', 'hasMore'},
        optionalFields: const {
          'asOf': null,
          'timeZoneId': null,
          'timeZoneSource': null,
        },
        message: '定时消息响应无效',
      );
      final raw = fields.requiredValue('scheduledMessages');
      final hasMore = fields.requiredBool('hasMore');
      if (raw is! List || (hasMore && knownId != null)) {
        return const ScheduleFailure(ScheduleProblem.unavailable);
      }
      final limit = knownId == null ? 50 : 1;
      if (raw.length > limit || (knownId != null && raw.isEmpty)) {
        return const ScheduleFailure(ScheduleProblem.unavailable);
      }
      final items = <ScheduledMessage>[];
      final ids = <String>{};
      for (final entry in raw) {
        final item = ScheduledMessage.tryParse(entry, conversationId);
        if (item == null ||
            !ids.add(item.id) ||
            (knownId != null && item.id != knownId)) {
          return const ScheduleFailure(ScheduleProblem.unavailable);
        }
        items.add(item);
      }
      return ScheduleLoaded(
        List.unmodifiable(items),
        hasMore: hasMore,
        asOf: fields.optionalUtc('asOf'),
        timeZoneId: readIanaTimeZoneId(fields, 'timeZoneId'),
        timeZoneSource: readTimeZoneSource(fields, 'timeZoneSource'),
      );
    } on HostRequestException catch (error) {
      return ScheduleFailure(_problem(error, writing: false));
    } on FormatException {
      return const ScheduleFailure(ScheduleProblem.unavailable);
    } on IOException {
      return const ScheduleFailure(ScheduleProblem.unavailable);
    } on TimeoutException {
      return const ScheduleFailure(ScheduleProblem.unavailable);
    } on StateError {
      return const ScheduleFailure(ScheduleProblem.unavailable);
    } catch (_) {
      return const ScheduleFailure(ScheduleProblem.unavailable);
    }
  }

  Future<ScheduleResult> cancel(
    String conversationId, {
    required ScheduledMessage item,
  }) async {
    if (item.conversationId != conversationId ||
        item.status != ScheduleStatus.pending) {
      return const ScheduleFailure(ScheduleProblem.refused);
    }
    final String path;
    try {
      path = _item(conversationId, item.id);
    } on FormatException {
      return const ScheduleFailure(ScheduleProblem.refused);
    }
    try {
      final payload = await connection.requestBoundedObject(
        'DELETE',
        path,
        maxResponseBytes: maxResponseBytes,
        expectedStatus: 200,
      );
      final fields = StrictJsonObject(
        payload,
        requiredFields: const {'cancelled'},
        message: '定时消息响应无效',
      );
      return fields.requiredBool('cancelled')
          ? const ScheduleCancelled()
          : const ScheduleFailure(ScheduleProblem.unknown);
    } on HostRequestException catch (error) {
      return ScheduleFailure(_problem(error, writing: true));
    } on FormatException {
      return const ScheduleFailure(ScheduleProblem.unknown);
    } on IOException {
      return const ScheduleFailure(ScheduleProblem.unknown);
    } on TimeoutException {
      return const ScheduleFailure(ScheduleProblem.unknown);
    } on StateError {
      return const ScheduleFailure(ScheduleProblem.unknown);
    }
  }

  static ScheduleProblem _problem(
    HostRequestException error, {
    required bool writing,
  }) => switch (error.failure.code) {
    FailureCode.invalidArgument ||
    FailureCode.unauthenticated ||
    FailureCode.forbidden ||
    FailureCode.notFound => ScheduleProblem.refused,
    _ => writing ? ScheduleProblem.unknown : ScheduleProblem.unavailable,
  };
}
