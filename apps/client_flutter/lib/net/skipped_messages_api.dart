import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 「她略过的消息」一条可见记录。记录本身不是聊天正文，只是回复决策元数据。
final class SkippedMessage {
  const SkippedMessage({
    required this.id,
    required this.at,
    required this.conversationId,
    required this.senderAccountId,
    required this.reason,
    required this.policy,
  });

  final String id;
  final DateTime at;
  final String conversationId;
  final String senderAccountId;
  final String reason;
  final ReplyPolicy policy;

  static final _control = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]');

  static bool _text(Object? value, int max) =>
      value is String &&
      value.isNotEmpty &&
      value.length <= max &&
      !_control.hasMatch(value);

  factory SkippedMessage.fromJson(Map<String, Object?> json) {
    const fields = {
      'id',
      'at',
      'conversationId',
      'senderAccountId',
      'reason',
      'policy',
    };
    final id = switch (json['id']) {
      final int value when value >= 1 => '$value',
      final String value when _text(value, 128) && value.trim().isNotEmpty =>
        value,
      _ => null,
    };
    final rawAt = json['at'];
    final conversationId = json['conversationId'];
    final senderAccountId = json['senderAccountId'];
    final reason = json['reason'];
    final policy = switch (json['policy']) {
      'always' => ReplyPolicy.always,
      'judge' => ReplyPolicy.judge,
      _ => null,
    };
    if (json.length != fields.length ||
        !fields.every(json.containsKey) ||
        id == null ||
        rawAt is! String ||
        !_text(conversationId, 256) ||
        !_text(senderAccountId, 256) ||
        reason is! String ||
        reason.length > 2000 ||
        _control.hasMatch(reason) ||
        policy == null) {
      throw const FormatException('略过消息响应无效');
    }
    final at = DateTime.tryParse(rawAt);
    if (at == null || !at.isUtc || at.toIso8601String() != rawAt) {
      throw const FormatException('略过消息时间无效');
    }
    return SkippedMessage(
      id: id,
      at: at,
      conversationId: conversationId! as String,
      senderAccountId: senderAccountId! as String,
      reason: reason,
      policy: policy,
    );
  }
}

final class SkippedMessagePage {
  const SkippedMessagePage({required this.items, required this.total});

  final List<SkippedMessage> items;
  final int total;

  factory SkippedMessagePage.fromJson(Map<String, Object?> json) {
    const fields = {'items', 'total'};
    final rawItems = json['items'];
    final total = json['total'];
    if (json.length != fields.length ||
        !fields.every(json.containsKey) ||
        rawItems is! List ||
        total is! int ||
        total < 0 ||
        total < rawItems.length) {
      throw const FormatException('略过消息列表响应无效');
    }
    final items = <SkippedMessage>[];
    for (final row in rawItems) {
      if (row is! Map<String, Object?>) {
        throw const FormatException('略过消息列表响应无效');
      }
      items.add(SkippedMessage.fromJson(row));
    }
    return SkippedMessagePage(
      items: List.unmodifiable(items),
      total: total,
    );
  }
}

enum SkippedMessagesProblem { refused, malformed, unavailable, conflict, unknown }

sealed class SkippedMessagesResult {
  const SkippedMessagesResult();
}

final class SkippedMessagesLoaded extends SkippedMessagesResult {
  const SkippedMessagesLoaded(this.page);
  final SkippedMessagePage page;
}

final class SkippedMessagesCleared extends SkippedMessagesResult {
  const SkippedMessagesCleared(this.cleared);
  final int cleared;
}

final class SkippedMessagesUnavailable extends SkippedMessagesResult {
  const SkippedMessagesUnavailable(this.problem);
  final SkippedMessagesProblem problem;
}

/// 「她略过的消息」GET 列表 / DELETE 清空客户端。
///
/// 列表只读；清空是不可逆的显式操作，不自动重试，结果未知时重新读取。
class SkippedMessagesApi {
  const SkippedMessagesApi(this.connection);

  final HostConnection connection;

  String _path(String aiId) => Routes.aiSkippedMessages.replaceFirst(
    '{aiId}',
    Uri.encodeComponent(AiId.parse(aiId).value),
  );

  Future<SkippedMessagesResult> read(
    String aiId, {
    int limit = 50,
    HostReadCancellation? cancellation,
  }) async {
    if (limit < 1 || limit > 100) {
      return const SkippedMessagesUnavailable(SkippedMessagesProblem.refused);
    }
    final String path;
    try {
      path = _path(aiId);
    } on FormatException {
      return const SkippedMessagesUnavailable(SkippedMessagesProblem.refused);
    }
    try {
      final data = await connection.getBoundedJsonWithQuery(
        path,
        query: {'limit': '$limit'},
        maxResponseBytes: 256 * 1024,
        cancellation: cancellation,
      );
      return SkippedMessagesLoaded(SkippedMessagePage.fromJson(data));
    } on HostRequestException catch (error) {
      return SkippedMessagesUnavailable(_problem(error));
    } on FormatException {
      return const SkippedMessagesUnavailable(
        SkippedMessagesProblem.malformed,
      );
    } on IOException {
      return const SkippedMessagesUnavailable(
        SkippedMessagesProblem.unavailable,
      );
    } on TimeoutException {
      return const SkippedMessagesUnavailable(
        SkippedMessagesProblem.unavailable,
      );
    } on StateError {
      return const SkippedMessagesUnavailable(
        SkippedMessagesProblem.unavailable,
      );
    }
  }

  Future<SkippedMessagesResult> clear(String aiId) async {
    final String path;
    try {
      path = _path(aiId);
    } on FormatException {
      return const SkippedMessagesUnavailable(SkippedMessagesProblem.refused);
    }
    try {
      final data = await connection.request(
        'DELETE',
        path,
        retryAuthentication: false,
      );
      final cleared = data['cleared'];
      if (data.length != 1 || cleared is! int || cleared < 0) {
        return const SkippedMessagesUnavailable(
          SkippedMessagesProblem.unknown,
        );
      }
      return SkippedMessagesCleared(cleared);
    } on HostRequestException catch (error) {
      return SkippedMessagesUnavailable(_problem(error, writing: true));
    } on FormatException {
      return const SkippedMessagesUnavailable(SkippedMessagesProblem.unknown);
    } on IOException {
      return const SkippedMessagesUnavailable(SkippedMessagesProblem.unknown);
    } on TimeoutException {
      return const SkippedMessagesUnavailable(SkippedMessagesProblem.unknown);
    } on StateError {
      return const SkippedMessagesUnavailable(SkippedMessagesProblem.unknown);
    }
  }

  static SkippedMessagesProblem _problem(
    HostRequestException error, {
    bool writing = false,
  }) => switch (error.failure.code) {
    FailureCode.invalidArgument ||
    FailureCode.unauthenticated ||
    FailureCode.forbidden ||
    FailureCode.notFound => SkippedMessagesProblem.refused,
    FailureCode.conflict => SkippedMessagesProblem.conflict,
    _ => writing
        ? SkippedMessagesProblem.unknown
        : SkippedMessagesProblem.unavailable,
  };
}
