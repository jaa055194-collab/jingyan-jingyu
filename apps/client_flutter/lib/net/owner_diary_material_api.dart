import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 每 AI「日记素材」两个开关（无行=默认都关；defaults 为 true 表示尚未显式设置）。
final class OwnerDiaryMaterialSettings {
  const OwnerDiaryMaterialSettings({
    required this.revision,
    required this.readItinerary,
    required this.readChat,
    required this.defaults,
    this.updatedAt,
  });

  final int revision;

  /// 写日记时是否读取她当天的行程。
  final bool readItinerary;

  /// 写日记时是否读取当天的私聊记录。
  final bool readChat;

  /// True when the host has no stored row yet and is serving the product
  /// default, which is **both switches off**.
  final bool defaults;
  final DateTime? updatedAt;

  static OwnerDiaryMaterialSettings fromJson(Object? value) {
    if (value is! Map ||
        value['revision'] is! int ||
        value['readItinerary'] is! bool ||
        value['readChat'] is! bool ||
        value['defaults'] is! bool) {
      throw const FormatException('日记素材开关响应无效');
    }
    final updatedAt = value['updatedAt'];
    if (updatedAt != null && updatedAt is! String) {
      throw const FormatException('日记素材开关响应无效');
    }
    return OwnerDiaryMaterialSettings(
      revision: value['revision'] as int,
      readItinerary: value['readItinerary'] as bool,
      readChat: value['readChat'] as bool,
      defaults: value['defaults'] as bool,
      updatedAt: updatedAt == null ? null : DateTime.parse(updatedAt as String),
    );
  }
}

/// 只读开关与 CAS 写入；不携带任何消息正文、行程正文或模型输出。
final class OwnerDiaryMaterialApi {
  OwnerDiaryMaterialApi(this.connection);

  final HostConnection connection;

  static String path(String aiId) => Routes.aiOwnerDiaryMaterial.replaceFirst(
    '{aiId}',
    validateId(aiId, kind: 'ai'),
  );

  Future<OwnerDiaryMaterialSettings> read(String aiId) async {
    final json = await connection.request(
      'GET',
      path(aiId),
      retryAuthentication: false,
    );
    return OwnerDiaryMaterialSettings.fromJson(json);
  }

  Future<OwnerDiaryMaterialSettings> write(
    String aiId, {
    required int expectedRevision,
    required bool readItinerary,
    required bool readChat,
  }) async {
    final json = await connection.request(
      'PUT',
      path(aiId),
      body: {
        'expectedRevision': expectedRevision,
        'readItinerary': readItinerary,
        'readChat': readChat,
      },
      retryAuthentication: false,
    );
    return OwnerDiaryMaterialSettings.fromJson(json);
  }
}
