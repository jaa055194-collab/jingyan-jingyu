import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 每 AI 图片视觉授权状态（无行 = 默认关；远程接收方仍默认关闭）。
final class OwnerImageVisionSettings {
  const OwnerImageVisionSettings({
    required this.revision,
    required this.enabled,
    required this.allowRemote,
    required this.disclosure,
  });

  final int revision;
  final bool enabled;
  final bool allowRemote;
  final String disclosure;

  static OwnerImageVisionSettings fromJson(Object? value) {
    if (value is! Map ||
        value['revision'] is! int ||
        value['enabled'] is! bool ||
        value['allowRemote'] is! bool ||
        value['disclosure'] is! String) {
      throw const FormatException('图片视觉授权响应无效');
    }
    return OwnerImageVisionSettings(
      revision: value['revision'] as int,
      enabled: value['enabled'] as bool,
      allowRemote: value['allowRemote'] as bool,
      disclosure: value['disclosure'] as String,
    );
  }
}

/// 只读状态与 CAS 写入；不携带任何图片字节、描述或模型输出。
final class OwnerImageVisionApi {
  OwnerImageVisionApi(this.connection);

  final HostConnection connection;

  static String path(String aiId) => Routes.aiOwnerImageVision.replaceFirst(
    '{aiId}',
    validateId(aiId, kind: 'ai'),
  );

  Future<OwnerImageVisionSettings> read(String aiId) async {
    final json = await connection.request(
      'GET',
      path(aiId),
      retryAuthentication: false,
    );
    return OwnerImageVisionSettings.fromJson(json);
  }

  /// `allowRemote` is always sent as false: remote visual recipients stay
  /// default-off and need their own separate authorization and fee disclosure.
  Future<OwnerImageVisionSettings> write(
    String aiId, {
    required int expectedRevision,
    required bool enabled,
    required bool acknowledgeDisclosure,
  }) async {
    final json = await connection.request(
      'POST',
      path(aiId),
      body: {
        'action': 'set',
        'expectedRevision': expectedRevision,
        'enabled': enabled,
        'allowRemote': false,
        'acknowledgeDisclosure': acknowledgeDisclosure,
      },
      retryAuthentication: false,
    );
    return OwnerImageVisionSettings.fromJson(json);
  }
}
