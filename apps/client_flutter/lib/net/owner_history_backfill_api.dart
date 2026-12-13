import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// One-time bounded history backfill authorization, as reported by the host.
final class HistoryBackfillStatus {
  const HistoryBackfillStatus({
    required this.configured,
    required this.consumed,
    required this.revision,
    required this.rangeDays,
    required this.maxMessages,
    required this.maxBytes,
    required this.createdAt,
    required this.consumedAt,
    required this.targetMatches,
  });

  final bool configured;
  final bool consumed;
  final int revision;
  final int? rangeDays;
  final int? maxMessages;
  final int? maxBytes;
  final String? createdAt;
  final String? consumedAt;
  final bool targetMatches;

  factory HistoryBackfillStatus.fromJson(Object? value) {
    if (value is! Map<String, Object?>) {
      throw const FormatException('Invalid history backfill response');
    }
    const allowed = {
      'configured',
      'consumed',
      'revision',
      'rangeDays',
      'maxMessages',
      'maxBytes',
      'createdAt',
      'consumedAt',
      'targetMatches',
      'idempotent',
      'alreadyConsumed',
    };
    if (!value.keys.every(allowed.contains)) {
      throw const FormatException('Invalid history backfill response');
    }
    final configured = value['configured'];
    final consumed = value['consumed'];
    final revision = value['revision'];
    final targetMatches = value['targetMatches'];
    final rangeDays = value['rangeDays'];
    final maxMessages = value['maxMessages'];
    final maxBytes = value['maxBytes'];
    if (configured is! bool ||
        consumed is! bool ||
        targetMatches is! bool ||
        revision is! int ||
        revision < 0 ||
        (rangeDays != null && rangeDays is! int) ||
        (maxMessages != null && maxMessages is! int) ||
        (maxBytes != null && maxBytes is! int)) {
      throw const FormatException('Invalid history backfill response');
    }
    String? text(String key) {
      final raw = value[key];
      if (raw == null) return null;
      if (raw is! String) {
        throw const FormatException('Invalid history backfill response');
      }
      return raw;
    }

    return HistoryBackfillStatus(
      configured: configured,
      consumed: consumed,
      revision: revision,
      rangeDays: rangeDays as int?,
      maxMessages: maxMessages as int?,
      maxBytes: maxBytes as int?,
      createdAt: text('createdAt'),
      consumedAt: text('consumedAt'),
      targetMatches: targetMatches,
    );
  }
}

/// Non-content preview returned by the host for the disclosure UI.
final class HistoryBackfillEstimate {
  const HistoryBackfillEstimate({
    required this.messages,
    required this.storedBytes,
    required this.approxBytes,
    required this.magnitude,
    required this.rangeDays,
    required this.maxMessages,
    required this.maxBytes,
  });

  final int messages;
  final int storedBytes;
  final int approxBytes;
  final String magnitude;
  final int? rangeDays;
  final int maxMessages;
  final int maxBytes;

  static const _magnitudes = {'small', 'medium', 'large', 'veryLarge'};

  factory HistoryBackfillEstimate.fromJson(Object? value) {
    if (value is! Map<String, Object?>) {
      throw const FormatException('Invalid history backfill estimate');
    }
    const allowed = {
      'messages',
      'storedBytes',
      'approxBytes',
      'magnitude',
      'rangeDays',
      'maxMessages',
      'maxBytes',
    };
    if (!value.keys.every(allowed.contains)) {
      throw const FormatException('Invalid history backfill estimate');
    }
    final messages = value['messages'];
    final storedBytes = value['storedBytes'];
    final approxBytes = value['approxBytes'];
    final magnitude = value['magnitude'];
    final rangeDays = value['rangeDays'];
    final maxMessages = value['maxMessages'];
    final maxBytes = value['maxBytes'];
    if (messages is! int ||
        messages < 0 ||
        storedBytes is! int ||
        storedBytes < 0 ||
        approxBytes is! int ||
        approxBytes < 0 ||
        magnitude is! String ||
        !_magnitudes.contains(magnitude) ||
        (rangeDays != null && rangeDays is! int) ||
        maxMessages is! int ||
        maxMessages < 1 ||
        maxBytes is! int ||
        maxBytes < 1) {
      throw const FormatException('Invalid history backfill estimate');
    }
    return HistoryBackfillEstimate(
      messages: messages,
      storedBytes: storedBytes,
      approxBytes: approxBytes,
      magnitude: magnitude,
      rangeDays: rangeDays as int?,
      maxMessages: maxMessages,
      maxBytes: maxBytes,
    );
  }
}

/// Owner-only client for the one-time history backfill authorization route.
///
/// It never reads or sends message text. Every write carries the caller's
/// current revision, so a stale page cannot silently replace a grant.
final class OwnerHistoryBackfillApi {
  const OwnerHistoryBackfillApi(this.connection);
  final HostConnection connection;

  String _path(String aiId) => Routes.aiOwnerHistoryBackfill.replaceFirst(
    '{aiId}',
    Uri.encodeComponent(validateId(aiId, kind: 'ai')),
  );

  Future<HistoryBackfillStatus> read(String aiId) async {
    final json = await _request('GET', _path(aiId));
    return HistoryBackfillStatus.fromJson(json);
  }

  Future<HistoryBackfillEstimate> estimate(
    String aiId, {
    required int? rangeDays,
    required int maxMessages,
    required int maxBytes,
  }) async {
    final json = await _request(
      'POST',
      _path(aiId),
      body: {
        'action': 'estimate',
        'rangeDays': rangeDays,
        'maxMessages': maxMessages,
        'maxBytes': maxBytes,
      },
    );
    return HistoryBackfillEstimate.fromJson(json);
  }

  Future<HistoryBackfillStatus> create(
    String aiId, {
    required int expectedRevision,
    required int? rangeDays,
    required int maxMessages,
    required int maxBytes,
    bool confirmAllHistory = false,
    String? requestKey,
  }) async {
    final json = await _request(
      'POST',
      _path(aiId),
      body: {
        'action': 'create',
        'expectedRevision': expectedRevision,
        'rangeDays': rangeDays,
        'maxMessages': maxMessages,
        'maxBytes': maxBytes,
        'confirmAllHistory': confirmAllHistory,
        'requestKey': ?requestKey,
      },
    );
    return HistoryBackfillStatus.fromJson(json);
  }

  Future<HistoryBackfillStatus> consume(
    String aiId, {
    required int expectedRevision,
  }) async {
    final json = await _request(
      'POST',
      _path(aiId),
      body: {'action': 'consume', 'expectedRevision': expectedRevision},
    );
    return HistoryBackfillStatus.fromJson(json);
  }

  Future<void> revoke(String aiId, {required int expectedRevision}) async {
    final json = await _request(
      'POST',
      _path(aiId),
      body: {'action': 'revoke', 'expectedRevision': expectedRevision},
    );
    if (json['revoked'] != true) {
      throw const FormatException('Invalid history backfill revoke response');
    }
  }

  Future<Map<String, Object?>> _request(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) async {
    try {
      return await connection.request(
        method,
        path,
        body: body,
        retryAuthentication: false,
      );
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
