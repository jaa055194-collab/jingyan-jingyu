import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'strict_json.dart';

export 'package:jingyu_core/jingyu_core.dart' show ReplyPolicy;

/// 宿主保存的回不回策略。只读快照，不是授权或已发送的证明。
final class ReplyPolicyState {
  const ReplyPolicyState({
    required this.aiProfileId,
    required this.policy,
    required this.forceAfterSkips,
    required this.revision,
    required this.skippedSinceReply,
  });

  final String aiProfileId;
  final ReplyPolicy policy;
  final bool forceAfterSkips;
  final int revision;
  final int skippedSinceReply;

  /// 严格解析 `{policy, forceAfterSkips, revision, skippedSinceReply}`。
  factory ReplyPolicyState.fromJson(String aiId, Map<String, Object?> json) {
    const requiredFields = {
      'policy',
      'forceAfterSkips',
      'revision',
      'skippedSinceReply',
    };
    final fields = StrictJsonObject(
      json,
      requiredFields: requiredFields,
      message: '回不回策略响应无效',
    );
    final policy = switch (fields.requiredValue('policy')) {
      'always' => ReplyPolicy.always,
      'judge' => ReplyPolicy.judge,
      _ => null,
    };
    if (policy == null) fields.invalid();
    AiId.parse(aiId);
    return ReplyPolicyState(
      aiProfileId: aiId,
      policy: policy,
      forceAfterSkips: fields.requiredBool('forceAfterSkips'),
      revision: fields.requiredInt('revision', min: 0),
      skippedSinceReply: fields.requiredInt('skippedSinceReply', min: 0),
    );
  }
}

enum ReplyPolicyProblem { refused, malformed, unavailable, conflict, unknown }

sealed class ReplyPolicyResult {
  const ReplyPolicyResult();
}

final class ReplyPolicyLoaded extends ReplyPolicyResult {
  const ReplyPolicyLoaded(this.state);
  final ReplyPolicyState state;
}

final class ReplyPolicyWritten extends ReplyPolicyResult {
  const ReplyPolicyWritten(this.state);
  final ReplyPolicyState state;
}

final class ReplyPolicyUnavailable extends ReplyPolicyResult {
  const ReplyPolicyUnavailable(this.problem);
  final ReplyPolicyProblem problem;
}

/// 回不回策略的 GET/PUT 客户端。写入使用 expectedRevision 做 CAS，且从不
/// 自动重试认证或重放写请求；结果未知时调用方必须重新读取。
class ReplyPolicyApi {
  const ReplyPolicyApi(this.connection);

  final HostConnection connection;

  String _path(String aiId) => Routes.aiReplyPolicy.replaceFirst(
    '{aiId}',
    Uri.encodeComponent(AiId.parse(aiId).value),
  );

  Future<ReplyPolicyResult> read(
    String aiId, {
    HostReadCancellation? cancellation,
  }) async {
    final String path;
    try {
      path = _path(aiId);
    } on FormatException {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.refused);
    }
    try {
      final data = await connection.getBoundedJson(
        path,
        maxResponseBytes: 8 * 1024,
        cancellation: cancellation,
      );
      return ReplyPolicyLoaded(ReplyPolicyState.fromJson(aiId, data));
    } on HostRequestException catch (error) {
      return ReplyPolicyUnavailable(_problem(error, writing: false));
    } on FormatException {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.malformed);
    } on IOException {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.unavailable);
    } on TimeoutException {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.unavailable);
    } on StateError {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.unavailable);
    }
  }

  Future<ReplyPolicyResult> write(
    String aiId, {
    required ReplyPolicyState current,
    required ReplyPolicy policy,
    required bool forceAfterSkips,
  }) async {
    if (current.aiProfileId != aiId) {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.refused);
    }
    final String path;
    try {
      path = _path(aiId);
    } on FormatException {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.refused);
    }
    try {
      final data = await connection.request(
        'PUT',
        path,
        body: {
          'policy': policy.name,
          'forceAfterSkips': forceAfterSkips,
          'expectedRevision': current.revision,
        },
        retryAuthentication: false,
      );
      final next = ReplyPolicyState.fromJson(aiId, data);
      if (next.revision != current.revision + 1 ||
          next.policy != policy ||
          next.forceAfterSkips != forceAfterSkips) {
        return const ReplyPolicyUnavailable(ReplyPolicyProblem.unknown);
      }
      return ReplyPolicyWritten(next);
    } on HostRequestException catch (error) {
      return ReplyPolicyUnavailable(_problem(error, writing: true));
    } on FormatException {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.unknown);
    } on IOException {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.unknown);
    } on TimeoutException {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.unknown);
    } on StateError {
      return const ReplyPolicyUnavailable(ReplyPolicyProblem.unknown);
    }
  }

  static ReplyPolicyProblem _problem(
    HostRequestException error, {
    required bool writing,
  }) => switch (error.failure.code) {
    FailureCode.invalidArgument ||
    FailureCode.unauthenticated ||
    FailureCode.forbidden ||
    FailureCode.notFound => ReplyPolicyProblem.refused,
    FailureCode.conflict when writing => ReplyPolicyProblem.conflict,
    _ => writing ? ReplyPolicyProblem.unknown : ReplyPolicyProblem.unavailable,
  };
}
