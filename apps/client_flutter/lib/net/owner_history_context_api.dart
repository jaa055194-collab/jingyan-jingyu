import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 每 AI「把近期对话交给模型」开关（默认开；无行时 defaults 为 true）。
final class OwnerHistoryContextSettings {
  const OwnerHistoryContextSettings({
    required this.revision,
    required this.enabled,
    required this.defaults,
    this.updatedAt,
  });

  final int revision;
  final bool enabled;

  /// True when the host has no stored row yet and is serving the product
  /// default (enabled).
  final bool defaults;
  final DateTime? updatedAt;

  static OwnerHistoryContextSettings fromJson(Object? value) {
    if (value is! Map ||
        value['revision'] is! int ||
        value['enabled'] is! bool ||
        value['defaults'] is! bool) {
      throw const FormatException('近期对话开关响应无效');
    }
    final updatedAt = value['updatedAt'];
    if (updatedAt != null && updatedAt is! String) {
      throw const FormatException('近期对话开关响应无效');
    }
    return OwnerHistoryContextSettings(
      revision: value['revision'] as int,
      enabled: value['enabled'] as bool,
      defaults: value['defaults'] as bool,
      updatedAt: updatedAt == null ? null : DateTime.parse(updatedAt as String),
    );
  }
}

/// 只读开关与 CAS 写入；不携带任何消息正文或模型输出。
final class OwnerHistoryContextApi {
  OwnerHistoryContextApi(this.connection);

  final HostConnection connection;

  static String path(String aiId) => Routes.aiOwnerHistoryContext.replaceFirst(
    '{aiId}',
    validateId(aiId, kind: 'ai'),
  );

  Future<OwnerHistoryContextSettings> read(String aiId) async {
    final json = await connection.request(
      'GET',
      path(aiId),
      retryAuthentication: false,
    );
    return OwnerHistoryContextSettings.fromJson(json);
  }

  Future<OwnerHistoryContextSettings> write(
    String aiId, {
    required int expectedRevision,
    required bool enabled,
  }) async {
    final json = await connection.request(
      'PUT',
      path(aiId),
      body: {'expectedRevision': expectedRevision, 'enabled': enabled},
      retryAuthentication: false,
    );
    return OwnerHistoryContextSettings.fromJson(json);
  }
}
