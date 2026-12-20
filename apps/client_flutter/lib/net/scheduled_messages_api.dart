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
    this.nextCursor,
    this.asOf,
    this.timeZoneId,
    this.timeZoneSource,
    this.legacy = false,
  });

  final List<ScheduledMessage> items;
  final bool hasMore;

  /// R3/M3：新版 `status` 分页续页游标；`hasMore=true` 的新版分页响应必须携带。
  /// 旧版无筛选列表（[legacy]）没有游标，也不允许续页。
  final String? nextCursor;

  /// R3/T3 列表投影的判定时刻与时区来源（旧宿主不返回）。
  final DateTime? asOf;
  final String? timeZoneId;
  final TimeZoneSource? timeZoneSource;

  /// R3/M3：该页来自旧宿主的无筛选列表（仅最近 50 条、不区分状态）。
  /// 界面据此显示范围提示、隐藏加载更多，并在本地按状态筛选。
  final bool legacy;
}

final class ScheduleCancelled extends ScheduleResult {
  const ScheduleCancelled();
}

final class ScheduleFailure extends ScheduleResult {
  const ScheduleFailure(this.problem, {this.code});
  final ScheduleProblem problem;

  /// R3/M3：宿主返回的原始失败码（本地校验失败时为 null）。界面用它区分
  /// 400 状态冲突 / 409（自动按 ID 回读终态）与 401/403/404。
  final FailureCode? code;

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
///
/// R3/M3 read modes (all share `GET .../scheduled-messages`):
/// * **paged** — `status` + `limit` (+ `cursor` for a continuation). The host
///   orders by `(deliver_at_us, id)` and returns `nextCursor` exactly when
///   `hasMore` is true. This is the only mode the M3 screens use on new hosts.
/// * **single ID** — `scheduledId` only; never combined with paging. Used for
///   cancel races and unknown cancel receipts (“核对中”).
/// * **legacy unfiltered** — no `status`/`scheduledId`; used to keep old
///   hosts working. The old host rejects any other query parameter with 400
///   `invalid_argument` and answers the newest 50 rows without a cursor.
class ScheduledMessagesApi {
  const ScheduledMessagesApi(this.connection);
  final HostConnection connection;

  static const maxResponseBytes = 64 * 1024;
  static const maxTextBytes = 64 * 1024;
  static const pageSize = 50;
  static const maxLimit = 100;
  static const maxCursorLength = 4096;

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
      return ScheduleFailure(
        _problem(error, writing: true),
        code: error.failure.code,
      );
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

  /// Reads sender-only scheduled-message metadata for [conversationId].
  ///
  /// * [knownId] — single-ID lookup (`scheduledId`), never paged.
  /// * [status] — paged status view; [cursor] must be the previous page's
  ///   `nextCursor` for the same status; [limit] is 1..[maxLimit].
  /// * neither — legacy unfiltered list (old-host compatibility fallback).
  ///
  /// Old-host compatibility: a first paged request (`status` set, no cursor)
  /// that the host rejects with 400 `invalid_argument` gets exactly one
  /// unfiltered legacy retry, whose successful answer is marked
  /// [ScheduleLoaded.legacy]. A rejected continuation is never retried:
  /// its 400 is a real rejected cursor.
  Future<ScheduleResult> read(
    String conversationId, {
    String? knownId,
    ScheduleStatus? status,
    String? cursor,
    int limit = pageSize,
    String? timeZoneId,
  }) async {
    final String path;
    final String? validatedId;
    final Map<String, String>? query;
    try {
      path = _collection(conversationId);
      if (knownId != null) {
        if (status != null || cursor != null || limit != pageSize) {
          return const ScheduleFailure(ScheduleProblem.refused);
        }
      } else if (status == null) {
        if (cursor != null || limit != pageSize) {
          return const ScheduleFailure(ScheduleProblem.refused);
        }
      } else {
        if (limit < 1 || limit > maxLimit) {
          return const ScheduleFailure(ScheduleProblem.refused);
        }
        if (cursor != null &&
            (cursor.isEmpty || cursor.length > maxCursorLength)) {
          return const ScheduleFailure(ScheduleProblem.refused);
        }
      }
      final params = <String, String>{};
      String? id;
      if (knownId != null) {
        id = validateId(knownId, kind: 'scheduledMessage');
        params['scheduledId'] = id;
      } else if (status != null) {
        params['status'] = status.name;
        params['limit'] = '$limit';
        if (cursor != null) params['cursor'] = cursor;
      }
      if (timeZoneId != null) {
        // 仅本地展示建议值；不传时宿主返回的 nextDueLocal 为 null，不伪造。
        if (!isValidIanaTimeZoneId(timeZoneId)) {
          throw const FormatException('时区字段无效');
        }
        params['timeZoneId'] = timeZoneId;
      }
      query = params.isEmpty ? null : params;
      validatedId = id;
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
      return _parseRead(
        payload,
        conversationId,
        knownId: validatedId,
        paged: status != null,
        requestCursor: cursor,
        limit: limit,
      );
    } on HostRequestException catch (error) {
      if (status != null &&
          validatedId == null &&
          cursor == null &&
          error.failure.code == FailureCode.invalidArgument) {
        // The old host rejects `status`/`limit` (any query except scheduledId)
        // with 400 invalid_argument. Retry once in the legacy unfiltered shape
        // and only accept it if that read succeeds.
        return _readLegacyFallback(path, conversationId);
      }
      return ScheduleFailure(
        _problem(error, writing: false),
        code: error.failure.code,
      );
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

  Future<ScheduleResult> _readLegacyFallback(
    String path,
    String conversationId,
  ) async {
    try {
      final payload = await connection.requestBoundedObject(
        'GET',
        path,
        maxResponseBytes: maxResponseBytes,
        expectedStatus: 200,
      );
      return _parseRead(
        payload,
        conversationId,
        knownId: null,
        paged: false,
        requestCursor: null,
        limit: pageSize,
      );
    } on HostRequestException catch (error) {
      return ScheduleFailure(
        _problem(error, writing: false),
        code: error.failure.code,
      );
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

  ScheduleResult _parseRead(
    Map<String, Object?> payload,
    String conversationId, {
    required String? knownId,
    required bool paged,
    required String? requestCursor,
    required int limit,
  }) {
    final fields = StrictJsonObject(
      payload,
      requiredFields: const {'scheduledMessages', 'hasMore'},
      optionalFields: const {
        'nextCursor': null,
        'asOf': null,
        'timeZoneId': null,
        'timeZoneSource': null,
      },
      message: '定时消息响应无效',
    );
    final raw = fields.requiredValue('scheduledMessages');
    final hasMore = fields.requiredBool('hasMore');
    final nextCursorRaw = fields.optionalValue('nextCursor');
    final String? nextCursor;
    if (nextCursorRaw == null) {
      nextCursor = null;
    } else if (nextCursorRaw is String &&
        nextCursorRaw.isNotEmpty &&
        nextCursorRaw.length <= maxCursorLength) {
      nextCursor = nextCursorRaw;
    } else {
      return const ScheduleFailure(ScheduleProblem.unavailable);
    }
    if (raw is! List) {
      return const ScheduleFailure(ScheduleProblem.unavailable);
    }
    final maxItems = knownId != null ? 1 : (paged ? limit : pageSize);
    if (raw.length > maxItems || (hasMore && raw.isEmpty)) {
      return const ScheduleFailure(ScheduleProblem.unavailable);
    }
    if (knownId != null) {
      if (hasMore || nextCursor != null || raw.isEmpty) {
        return const ScheduleFailure(ScheduleProblem.unavailable);
      }
    } else if (paged) {
      if (hasMore) {
        // R3/M3: a new status-paged answer that claims more rows must carry a
        // valid, non-repeating cursor; otherwise the page is malformed and the
        // UI keeps the already loaded rows and offers a retry.
        if (nextCursor == null || nextCursor == requestCursor || raw.isEmpty) {
          return const ScheduleFailure(ScheduleProblem.unavailable);
        }
      } else if (nextCursor != null) {
        return const ScheduleFailure(ScheduleProblem.unavailable);
      }
    } else if (nextCursor != null) {
      // Legacy unfiltered list has no cursor; a non-null one is not its shape.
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
      nextCursor: nextCursor,
      asOf: fields.optionalUtc('asOf'),
      timeZoneId: readIanaTimeZoneId(fields, 'timeZoneId'),
      timeZoneSource: readTimeZoneSource(fields, 'timeZoneSource'),
      legacy: !paged && knownId == null,
    );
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
      return ScheduleFailure(
        _problem(error, writing: true),
        code: error.failure.code,
      );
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
    FailureCode.notFound ||
    FailureCode.conflict => ScheduleProblem.refused,
    _ => writing ? ScheduleProblem.unknown : ScheduleProblem.unavailable,
  };
}
