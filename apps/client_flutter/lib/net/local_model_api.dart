import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 当前聊天/预判后端：云端 flash 或本机小模型。
enum LocalModelBackend { flash, local }

/// 宿主返回的本机小模型状态。`endpointMasked` 是宿主脱敏后的展示值，
/// 客户端从不读取、拼接或展示原始端点。
final class LocalModelStatus {
  const LocalModelStatus({
    required this.backend,
    required this.configured,
    required this.installed,
    required this.model,
    required this.displayName,
    required this.endpointMasked,
    required this.lastChangedAt,
    required this.lastChangedBy,
  });

  final LocalModelBackend backend;
  final bool configured;
  final bool installed;
  final String? model;
  final String? displayName;
  final String? endpointMasked;
  final DateTime? lastChangedAt;
  final String? lastChangedBy;

  static final _control = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]');

  static bool _text(Object? value, int max) =>
      value is String &&
      value.isNotEmpty &&
      value.length <= max &&
      !_control.hasMatch(value);

  factory LocalModelStatus.fromJson(Map<String, Object?> json) {
    const fields = {
      'backend',
      'configured',
      'installed',
      'model',
      'displayName',
      'endpointMasked',
      'lastChangedAt',
      'lastChangedBy',
    };
    final backend = switch (json['backend']) {
      'flash' => LocalModelBackend.flash,
      'local' => LocalModelBackend.local,
      _ => null,
    };
    final configured = json['configured'];
    final installed = json['installed'];
    final model = json['model'];
    final displayName = json['displayName'];
    final endpointMasked = json['endpointMasked'];
    final lastChangedBy = json['lastChangedBy'];
    final rawChangedAt = json['lastChangedAt'];
    if (json.length != fields.length ||
        !fields.every(json.containsKey) ||
        backend == null ||
        configured is! bool ||
        installed is! bool ||
        (model != null && !_text(model, 256)) ||
        (displayName != null && !_text(displayName, 128)) ||
        (endpointMasked != null && !_text(endpointMasked, 512)) ||
        (lastChangedBy != null && !_text(lastChangedBy, 128)) ||
        (rawChangedAt != null &&
            (rawChangedAt is! String ||
                !_isoUtc(rawChangedAt) ||
                _control.hasMatch(rawChangedAt))) ||
        (installed && (model == null || displayName == null || endpointMasked == null)) ||
        (backend == LocalModelBackend.local && !installed)) {
      throw const FormatException('本机小模型状态响应无效');
    }
    return LocalModelStatus(
      backend: backend,
      configured: configured,
      installed: installed,
      model: model as String?,
      displayName: displayName as String?,
      endpointMasked: endpointMasked as String?,
      lastChangedAt: rawChangedAt == null
          ? null
          : DateTime.parse(rawChangedAt as String),
      lastChangedBy: lastChangedBy as String?,
    );
  }

  static bool _isoUtc(String raw) {
    final at = DateTime.tryParse(raw);
    return at != null && at.isUtc && at.toIso8601String() == raw;
  }
}

enum LocalModelProblem { refused, malformed, unavailable, conflict, unknown }

sealed class LocalModelResult {
  const LocalModelResult();
}

final class LocalModelLoaded extends LocalModelResult {
  const LocalModelLoaded(this.status);
  final LocalModelStatus status;
}

final class LocalModelWritten extends LocalModelResult {
  const LocalModelWritten(this.status);
  final LocalModelStatus status;
}

final class LocalModelUnavailable extends LocalModelResult {
  const LocalModelUnavailable(this.problem);
  final LocalModelProblem problem;
}

/// 本机小模型设置：状态读取、登记/更换、切换绑定、卸载。
///
/// 切换只改绑定，不改人格或代码。写操作不自动重试或重放；结果未知时
/// 调用方必须重新读取状态。本客户端不内置推理运行时，也不下载权重。
class LocalModelApi {
  const LocalModelApi(this.connection);

  final HostConnection connection;

  Future<LocalModelResult> readStatus({HostReadCancellation? cancellation}) async {
    try {
      final data = await connection.getBoundedJson(
        Routes.modelProviderLocalStatus,
        maxResponseBytes: 16 * 1024,
        cancellation: cancellation,
      );
      return LocalModelLoaded(LocalModelStatus.fromJson(data));
    } on HostRequestException catch (error) {
      return LocalModelUnavailable(_problem(error, writing: false));
    } on FormatException {
      return const LocalModelUnavailable(LocalModelProblem.malformed);
    } on IOException {
      return const LocalModelUnavailable(LocalModelProblem.unavailable);
    } on TimeoutException {
      return const LocalModelUnavailable(LocalModelProblem.unavailable);
    } on StateError {
      return const LocalModelUnavailable(LocalModelProblem.unavailable);
    }
  }

  Future<LocalModelResult> setup({
    required int endpointPort,
    required String model,
    required String displayName,
  }) async {
    if (endpointPort < 1 ||
        endpointPort > 65535 ||
        model.trim() != model ||
        model.isEmpty ||
        model.length > 256 ||
        displayName.trim() != displayName ||
        displayName.isEmpty ||
        displayName.length > 128) {
      return const LocalModelUnavailable(LocalModelProblem.refused);
    }
    return _write(
      'PUT',
      Routes.modelProviderLocalSetup,
      body: {
        'endpointPort': endpointPort,
        'model': model,
        'displayName': displayName,
      },
      check: (status) =>
          status.installed &&
          status.model == model &&
          status.displayName == displayName,
    );
  }

  Future<LocalModelResult> switchBackend(LocalModelBackend backend) => _write(
    'POST',
    Routes.modelProviderLocalSwitch,
    body: {'backend': backend.name},
    check: (status) =>
        status.backend == backend &&
        (backend == LocalModelBackend.flash || status.installed),
  );

  Future<LocalModelResult> uninstall() => _write(
    'DELETE',
    Routes.modelProviderLocal,
    check: (status) => !status.installed,
  );

  Future<LocalModelResult> _write(
    String method,
    String path, {
    Map<String, Object?>? body,
    required bool Function(LocalModelStatus status) check,
  }) async {
    try {
      final data = await connection.request(
        method,
        path,
        body: body,
        retryAuthentication: false,
      );
      final status = LocalModelStatus.fromJson(data);
      if (!check(status)) {
        return const LocalModelUnavailable(LocalModelProblem.unknown);
      }
      return LocalModelWritten(status);
    } on HostRequestException catch (error) {
      return LocalModelUnavailable(_problem(error, writing: true));
    } on FormatException {
      return const LocalModelUnavailable(LocalModelProblem.unknown);
    } on IOException {
      return const LocalModelUnavailable(LocalModelProblem.unknown);
    } on TimeoutException {
      return const LocalModelUnavailable(LocalModelProblem.unknown);
    } on StateError {
      return const LocalModelUnavailable(LocalModelProblem.unknown);
    }
  }

  static LocalModelProblem _problem(
    HostRequestException error, {
    required bool writing,
  }) => switch (error.failure.code) {
    FailureCode.invalidArgument ||
    FailureCode.unauthenticated ||
    FailureCode.forbidden ||
    FailureCode.notFound => LocalModelProblem.refused,
    FailureCode.conflict => LocalModelProblem.conflict,
    _ => writing ? LocalModelProblem.unknown : LocalModelProblem.unavailable,
  };
}
