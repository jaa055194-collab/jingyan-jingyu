import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 召回档位（短名）：稳妥（默认）/ 均衡 / 记忆优先。
enum RecallPresetChoice {
  safe('safe', '稳妥', '默认：不放宽任何闸门，可能回忆不起来。'),
  balanced('balanced', '均衡', '召回更好，拒答仍然较高。'),
  memoryFirst('memoryFirst', '记忆优先', '回忆更多，但可能夹带不相关内容。');

  const RecallPresetChoice(this.wire, this.label, this.description);

  final String wire;
  final String label;
  final String description;

  static RecallPresetChoice fromWire(Object? value) {
    for (final choice in RecallPresetChoice.values) {
      if (choice.wire == value) return choice;
    }
    return RecallPresetChoice.safe;
  }
}

/// 每 AI 召回授权开关（无行=默认关；defaults 为 true 表示尚未显式设置）。
final class OwnerRecallAuthorizationSettings {
  const OwnerRecallAuthorizationSettings({
    required this.revision,
    required this.enabled,
    required this.preset,
    required this.defaults,
    this.updatedAt,
  });

  final int revision;
  final bool enabled;
  final RecallPresetChoice preset;

  /// True when the host has no stored row yet and is serving the product
  /// default, which is **disabled** and the safe tier.
  final bool defaults;
  final DateTime? updatedAt;

  static OwnerRecallAuthorizationSettings fromJson(Object? value) {
    if (value is! Map ||
        value['revision'] is! int ||
        value['enabled'] is! bool ||
        value['defaults'] is! bool) {
      throw const FormatException('召回授权响应无效');
    }
    final updatedAt = value['updatedAt'];
    if (updatedAt != null && updatedAt is! String) {
      throw const FormatException('召回授权响应无效');
    }
    return OwnerRecallAuthorizationSettings(
      revision: value['revision'] as int,
      enabled: value['enabled'] as bool,
      preset: RecallPresetChoice.fromWire(value['preset']),
      defaults: value['defaults'] as bool,
      updatedAt: updatedAt == null ? null : DateTime.parse(updatedAt as String),
    );
  }
}

/// 只读开关/档位与 CAS 写入；不携带任何消息正文、证据或模型输出。
final class OwnerRecallAuthorizationApi {
  OwnerRecallAuthorizationApi(this.connection);

  final HostConnection connection;

  static String path(String aiId) =>
      Routes.aiOwnerRecallAuthorization.replaceFirst(
        '{aiId}',
        validateId(aiId, kind: 'ai'),
      );

  Future<OwnerRecallAuthorizationSettings> read(String aiId) async {
    final json = await connection.request(
      'GET',
      path(aiId),
      retryAuthentication: false,
    );
    return OwnerRecallAuthorizationSettings.fromJson(json);
  }

  Future<OwnerRecallAuthorizationSettings> write(
    String aiId, {
    required int expectedRevision,
    required bool enabled,
    required RecallPresetChoice preset,
  }) async {
    final json = await connection.request(
      'PUT',
      path(aiId),
      body: {
        'expectedRevision': expectedRevision,
        'enabled': enabled,
        'preset': preset.wire,
      },
      retryAuthentication: false,
    );
    return OwnerRecallAuthorizationSettings.fromJson(json);
  }
}
