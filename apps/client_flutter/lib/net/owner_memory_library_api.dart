import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// Read-only client for one AI's memory library. Every method is a bounded GET;
/// this file never sends a write request.
final class MemoryLibraryContext {
  const MemoryLibraryContext({
    required this.recentMessages,
    required this.recentBytes,
    required this.memoryBytes,
    required this.tokenAccounting,
    required this.window,
  });

  final int recentMessages;
  final int recentBytes;
  final int memoryBytes;
  final String tokenAccounting;
  final String window;

  factory MemoryLibraryContext.fromJson(Object? value) {
    final json = _map(value, '记忆库上下文响应无效');
    final recentMessages = json['recentMessages'];
    final recentBytes = json['recentBytes'];
    final memoryBytes = json['memoryBytes'];
    final tokenAccounting = json['tokenAccounting'];
    final window = json['window'];
    if (recentMessages is! int ||
        recentBytes is! int ||
        memoryBytes is! int ||
        tokenAccounting is! String ||
        window is! String) {
      throw const FormatException('记忆库上下文响应无效');
    }
    return MemoryLibraryContext(
      recentMessages: recentMessages,
      recentBytes: recentBytes,
      memoryBytes: memoryBytes,
      tokenAccounting: tokenAccounting,
      window: window,
    );
  }
}

final class MemoryLibraryGate {
  const MemoryLibraryGate({
    required this.id,
    required this.state,
    required this.reason,
  });

  final String id;
  final String state;
  final String reason;

  factory MemoryLibraryGate.fromJson(Object? value) {
    final json = _map(value, '记忆库门槛响应无效');
    if (json['id'] is! String ||
        json['state'] is! String ||
        json['reason'] is! String) {
      throw const FormatException('记忆库门槛响应无效');
    }
    return MemoryLibraryGate(
      id: json['id']! as String,
      state: json['state']! as String,
      reason: json['reason']! as String,
    );
  }
}

final class MemoryLibraryHealth {
  const MemoryLibraryHealth({required this.gates});
  final List<MemoryLibraryGate> gates;

  factory MemoryLibraryHealth.fromJson(Object? value) {
    final json = _map(value, '记忆库健康度响应无效');
    final gates = json['gates'];
    if (gates is! List) throw const FormatException('记忆库健康度响应无效');
    return MemoryLibraryHealth(
      gates: List<MemoryLibraryGate>.unmodifiable(
        gates.map(MemoryLibraryGate.fromJson),
      ),
    );
  }
}

final class MemoryLibraryItem {
  const MemoryLibraryItem({
    required this.id,
    required this.tier,
    required this.status,
    required this.createdAt,
    required this.preview,
  });

  final String id;
  final String tier;
  final String status;
  final String createdAt;
  final String preview;

  factory MemoryLibraryItem.fromJson(Object? value) {
    final json = _map(value, '记忆条目响应无效');
    if (json.containsKey('text')) {
      throw const FormatException('记忆条目列表不得包含正文');
    }
    if (json['id'] is! String ||
        json['tier'] is! String ||
        json['status'] is! String ||
        json['createdAt'] is! String ||
        json['preview'] is! String) {
      throw const FormatException('记忆条目响应无效');
    }
    return MemoryLibraryItem(
      id: json['id']! as String,
      tier: json['tier']! as String,
      status: json['status']! as String,
      createdAt: json['createdAt']! as String,
      preview: json['preview']! as String,
    );
  }
}

final class MemoryLibraryDetail {
  const MemoryLibraryDetail({
    required this.id,
    required this.tier,
    required this.status,
    required this.evidence,
    required this.createdAt,
    required this.text,
    required this.sourceCount,
    required this.sources,
  });

  final String id;
  final String tier;
  final String status;
  final String evidence;
  final String createdAt;
  final String text;
  final int sourceCount;
  final List<({String messageId, String sentAt})> sources;

  factory MemoryLibraryDetail.fromJson(Object? value) {
    final json = _map(value, '记忆详情响应无效');
    final sources = json['sources'];
    if (json['id'] is! String ||
        json['tier'] is! String ||
        json['status'] is! String ||
        json['evidence'] is! String ||
        json['createdAt'] is! String ||
        json['text'] is! String ||
        json['sourceCount'] is! int ||
        sources is! List) {
      throw const FormatException('记忆详情响应无效');
    }
    return MemoryLibraryDetail(
      id: json['id']! as String,
      tier: json['tier']! as String,
      status: json['status']! as String,
      evidence: json['evidence']! as String,
      createdAt: json['createdAt']! as String,
      text: json['text']! as String,
      sourceCount: json['sourceCount']! as int,
      sources: List<({String messageId, String sentAt})>.unmodifiable([
        for (final source in sources)
          if (source is Map &&
              source['messageId'] is String &&
              source['sentAt'] is String)
            (
              messageId: source['messageId']! as String,
              sentAt: source['sentAt']! as String,
            ),
      ]),
    );
  }
}

final class MemoryLibrarySection {
  const MemoryLibrarySection({
    required this.available,
    required this.reason,
    required this.items,
    required this.nextAfter,
  });

  final bool available;
  final String? reason;
  final List<MemoryLibraryItem> items;
  final String? nextAfter;

  factory MemoryLibrarySection.fromJson(Object? value) {
    final json = _map(value, '记忆库分区响应无效');
    final available = json['available'];
    final reason = json['reason'];
    final items = json['items'];
    final nextAfter = json['nextAfter'];
    if (available is! bool ||
        (reason != null && reason is! String) ||
        items is! List ||
        (nextAfter != null && nextAfter is! String)) {
      throw const FormatException('记忆库分区响应无效');
    }
    return MemoryLibrarySection(
      available: available,
      reason: reason as String?,
      items: List<MemoryLibraryItem>.unmodifiable(
        items.map(MemoryLibraryItem.fromJson),
      ),
      nextAfter: nextAfter as String?,
    );
  }
}

final class OwnerMemoryLibraryApi {
  const OwnerMemoryLibraryApi(this.connection);
  final HostConnection connection;

  String _path(String pattern, String aiId, {String? itemId, String? query}) {
    final encoded = Uri.encodeComponent(validateId(aiId, kind: 'ai'));
    final base = pattern.replaceFirst('{aiId}', encoded);
    final withItem = itemId == null
        ? base
        : base.replaceFirst(
            RegExp(r'\{(memoryId|summaryId)\}'),
            Uri.encodeComponent(itemId),
          );
    return query == null ? withItem : '$withItem?$query';
  }

  Future<MemoryLibraryContext> context(String aiId) async =>
      MemoryLibraryContext.fromJson(
        await _get(_path(Routes.aiMemoryLibraryContext, aiId)),
      );

  Future<MemoryLibraryHealth> health(String aiId) async =>
      MemoryLibraryHealth.fromJson(
        await _get(_path(Routes.aiMemoryLibraryHealth, aiId)),
      );

  Future<MemoryLibrarySection> memories(
    String aiId, {
    String? after,
    int? limit,
  }) async => MemoryLibrarySection.fromJson(
    await _get(
      _path(
        Routes.aiMemoryLibraryMemories,
        aiId,
        query: _query(after: after, limit: limit),
      ),
    ),
  );

  Future<MemoryLibraryDetail> memory(String aiId, String id) async =>
      MemoryLibraryDetail.fromJson(
        await _get(_path(Routes.aiMemoryLibraryMemoryItem, aiId, itemId: id)),
      );

  Future<MemoryLibrarySummarySection> summaries(
    String aiId, {
    String? after,
    int? limit,
  }) async => MemoryLibrarySummarySection.fromJson(
    await _get(
      _path(
        Routes.aiMemoryLibrarySummaries,
        aiId,
        query: _query(after: after, limit: limit),
      ),
    ),
  );

  Future<MemoryLibrarySummaryDetail> summary(String aiId, String id) async =>
      MemoryLibrarySummaryDetail.fromJson(
        await _get(_path(Routes.aiMemoryLibrarySummaryItem, aiId, itemId: id)),
      );

  static String? _query({String? after, int? limit}) {
    final parts = <String>[
      if (after != null) 'after=${Uri.encodeQueryComponent(after)}',
      if (limit != null) 'limit=$limit',
    ];
    return parts.isEmpty ? null : parts.join('&');
  }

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

Map<String, Object?> _map(Object? value, String message) {
  if (value is! Map<String, Object?>) throw FormatException(message);
  return value;
}

/// One conversation summary row. The list never carries the body: only a
/// bounded preview and non-content metadata.
final class MemoryLibrarySummaryItem {
  const MemoryLibrarySummaryItem({
    required this.summaryId,
    required this.status,
    required this.kind,
    required this.version,
    required this.sourceCount,
    required this.recordedAt,
    required this.preview,
  });

  final String summaryId;
  final String status;
  final String kind;
  final int version;
  final int sourceCount;
  final String recordedAt;
  final String preview;

  factory MemoryLibrarySummaryItem.fromJson(Object? value) {
    final json = _map(value, '摘要条目响应无效');
    if (json.containsKey('text')) {
      throw const FormatException('摘要列表不得包含正文');
    }
    if (json['summaryId'] is! String ||
        json['status'] is! String ||
        json['kind'] is! String ||
        json['version'] is! int ||
        json['sourceCount'] is! int ||
        json['recordedAt'] is! String ||
        json['preview'] is! String) {
      throw const FormatException('摘要条目响应无效');
    }
    return MemoryLibrarySummaryItem(
      summaryId: json['summaryId']! as String,
      status: json['status']! as String,
      kind: json['kind']! as String,
      version: json['version']! as int,
      sourceCount: json['sourceCount']! as int,
      recordedAt: json['recordedAt']! as String,
      preview: json['preview']! as String,
    );
  }
}

final class MemoryLibrarySummarySection {
  const MemoryLibrarySummarySection({
    required this.available,
    required this.reason,
    required this.items,
    required this.nextAfter,
  });

  final bool available;
  final String? reason;
  final List<MemoryLibrarySummaryItem> items;
  final String? nextAfter;

  factory MemoryLibrarySummarySection.fromJson(Object? value) {
    final json = _map(value, '摘要分区响应无效');
    final available = json['available'];
    final reason = json['reason'];
    final items = json['items'];
    final nextAfter = json['nextAfter'];
    if (available is! bool ||
        (reason != null && reason is! String) ||
        items is! List ||
        (nextAfter != null && nextAfter is! String)) {
      throw const FormatException('摘要分区响应无效');
    }
    return MemoryLibrarySummarySection(
      available: available,
      reason: reason as String?,
      items: List<MemoryLibrarySummaryItem>.unmodifiable(
        items.map(MemoryLibrarySummaryItem.fromJson),
      ),
      nextAfter: nextAfter as String?,
    );
  }
}

final class MemoryLibrarySummaryDetail {
  const MemoryLibrarySummaryDetail({
    required this.summaryId,
    required this.status,
    required this.kind,
    required this.version,
    required this.recordedAt,
    required this.text,
    required this.sourceCount,
    required this.sources,
  });

  final String summaryId;
  final String status;
  final String kind;
  final int version;
  final String recordedAt;
  final String text;
  final int sourceCount;
  final List<({String messageId, String sentAt})> sources;

  factory MemoryLibrarySummaryDetail.fromJson(Object? value) {
    final json = _map(value, '摘要详情响应无效');
    final sources = json['sources'];
    if (json['summaryId'] is! String ||
        json['status'] is! String ||
        json['kind'] is! String ||
        json['version'] is! int ||
        json['recordedAt'] is! String ||
        json['text'] is! String ||
        json['sourceCount'] is! int ||
        sources is! List) {
      throw const FormatException('摘要详情响应无效');
    }
    return MemoryLibrarySummaryDetail(
      summaryId: json['summaryId']! as String,
      status: json['status']! as String,
      kind: json['kind']! as String,
      version: json['version']! as int,
      recordedAt: json['recordedAt']! as String,
      text: json['text']! as String,
      sourceCount: json['sourceCount']! as int,
      sources: List<({String messageId, String sentAt})>.unmodifiable([
        for (final source in sources)
          if (source is Map &&
              source['messageId'] is String &&
              source['sentAt'] is String)
            (
              messageId: source['messageId']! as String,
              sentAt: source['sentAt']! as String,
            ),
      ]),
    );
  }
}
