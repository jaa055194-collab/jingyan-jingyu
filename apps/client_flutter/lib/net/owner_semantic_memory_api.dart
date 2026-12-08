import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

enum OwnerSemanticMemoryProblem { refused, unavailable, conflict, unknown }

/// Default-off, per-AI Kurolace semantic rerank switch for the owner's own
/// already-authorized auto-memory entries.
///
/// It only re-orders active T0/T1 entries the owner already granted; it never
/// collects, injects or reads new content, never touches groups or third
/// parties, and never downloads a model.
final class OwnerSemanticMemorySettings {
  const OwnerSemanticMemorySettings({
    required this.profileId,
    required this.revision,
    required this.semanticEnabled,
    required this.defaults,
    required this.updatedAt,
  });

  final String profileId;

  /// Optimistic-concurrency revision shared with the host settings row.
  final int revision;
  final bool semanticEnabled;

  /// True while the host still reports the default (off) value.
  final bool defaults;

  /// Null until the switch has been changed at least once.
  final DateTime? updatedAt;

  factory OwnerSemanticMemorySettings.fromJson(
    String profile,
    Map<String, Object?> data,
  ) {
    const required = {'revision', 'semanticEnabled', 'defaults'};
    const allowed = {'revision', 'semanticEnabled', 'defaults', 'updatedAt'};
    final revision = data['revision'];
    final semanticEnabled = data['semanticEnabled'];
    final defaults = data['defaults'];
    if (!required.every(data.containsKey) ||
        !data.keys.every(allowed.contains) ||
        revision is! int ||
        revision < 0 ||
        semanticEnabled is! bool ||
        defaults is! bool) {
      throw const FormatException('Invalid semantic memory settings response');
    }
    final rawUpdatedAt = data['updatedAt'];
    final DateTime? updatedAt;
    if (rawUpdatedAt == null) {
      updatedAt = null;
    } else if (rawUpdatedAt is String) {
      updatedAt = _utc(rawUpdatedAt);
    } else {
      throw const FormatException('Invalid semantic memory timestamp');
    }
    AiId.parse(profile);
    return OwnerSemanticMemorySettings(
      profileId: profile,
      revision: revision,
      semanticEnabled: semanticEnabled,
      defaults: defaults,
      updatedAt: updatedAt,
    );
  }

  static DateTime _utc(String raw) {
    final parsed = DateTime.tryParse(raw);
    if (parsed == null || !parsed.isUtc || parsed.toIso8601String() != raw) {
      throw const FormatException('Invalid semantic memory timestamp');
    }
    return parsed;
  }
}

final class OwnerSemanticMemoryResult<T> {
  const OwnerSemanticMemoryResult._(this.state, this.problem);
  const OwnerSemanticMemoryResult.loaded(T state) : this._(state, null);
  const OwnerSemanticMemoryResult.failed(OwnerSemanticMemoryProblem problem)
    : this._(null, problem);

  final T? state;
  final OwnerSemanticMemoryProblem? problem;
}

/// Owner-scoped, default-off Kurolace semantic rerank switch.
///
/// [read] uses one explicit bounded GET and [setEnabled] one explicit CAS PUT.
/// It never retries and never guesses a revision: a conflict or an unverifiable
/// receipt requires an explicit re-read. Nothing is collected here, so no
/// group, third-party or new chat content is ever reachable through this API.
class OwnerSemanticMemoryApi {
  const OwnerSemanticMemoryApi(this.connection);
  final HostConnection connection;

  static const _maxResponseBytes = 64 * 1024;

  String _state(String profile) => Routes.aiOwnerAutoMemorySemantic
      .replaceFirst('{aiId}', Uri.encodeComponent(AiId.parse(profile).value));

  Future<OwnerSemanticMemoryResult<OwnerSemanticMemorySettings>> read(
    String profile, {
    HostReadCancellation? cancellation,
  }) async {
    final String path;
    try {
      path = _state(profile);
    } on FormatException {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.refused,
      );
    }
    try {
      final data = await connection.getBoundedJson(
        path,
        maxResponseBytes: _maxResponseBytes,
        cancellation: cancellation,
      );
      return OwnerSemanticMemoryResult.loaded(
        OwnerSemanticMemorySettings.fromJson(profile, data),
      );
    } on HostRequestException catch (error) {
      return OwnerSemanticMemoryResult.failed(_problem(error, writing: false));
    } on FormatException {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.unavailable,
      );
    } on TimeoutException {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.unavailable,
      );
    } on IOException {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.unavailable,
      );
    } on StateError {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.unavailable,
      );
    }
  }

  Future<OwnerSemanticMemoryResult<OwnerSemanticMemorySettings>> setEnabled(
    String profile, {
    required OwnerSemanticMemorySettings current,
    required bool semanticEnabled,
  }) async {
    if (current.profileId != profile ||
        current.semanticEnabled == semanticEnabled) {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.refused,
      );
    }
    final String path;
    try {
      path = _state(profile);
    } on FormatException {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.refused,
      );
    }
    try {
      final data = await connection.request(
        'PUT',
        path,
        body: {
          'expectedRevision': current.revision,
          'semanticEnabled': semanticEnabled,
        },
        retryAuthentication: false,
      );
      final saved = OwnerSemanticMemorySettings.fromJson(profile, data);
      final verified =
          saved.revision == current.revision + 1 &&
          saved.semanticEnabled == semanticEnabled &&
          !saved.defaults;
      return verified
          ? OwnerSemanticMemoryResult.loaded(saved)
          : const OwnerSemanticMemoryResult.failed(
              OwnerSemanticMemoryProblem.unknown,
            );
    } on HostRequestException catch (error) {
      return OwnerSemanticMemoryResult.failed(_problem(error, writing: true));
    } on FormatException {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.unknown,
      );
    } on TimeoutException {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.unknown,
      );
    } on IOException {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.unknown,
      );
    } on StateError {
      return const OwnerSemanticMemoryResult.failed(
        OwnerSemanticMemoryProblem.unknown,
      );
    }
  }

  static OwnerSemanticMemoryProblem _problem(
    HostRequestException error, {
    required bool writing,
  }) => switch (error.failure.code) {
    FailureCode.invalidArgument ||
    FailureCode.unauthenticated ||
    FailureCode.forbidden ||
    FailureCode.notFound => OwnerSemanticMemoryProblem.refused,
    FailureCode.conflict => OwnerSemanticMemoryProblem.conflict,
    _ =>
      writing
          ? OwnerSemanticMemoryProblem.unknown
          : OwnerSemanticMemoryProblem.unavailable,
  };
}
