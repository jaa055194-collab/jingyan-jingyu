import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 人格卡 v2 读取/保存的错误分类。异常消息只带分类，不回显人格内容。
enum PersonaV2Problem {
  refused,
  personaMissing,
  unavailable,
  conflict,
  unknown,
}

final class PersonaV2Exception implements Exception {
  const PersonaV2Exception(this.problem);
  final PersonaV2Problem problem;

  @override
  String toString() => 'PersonaV2Exception(${problem.name})';
}

final class _PersonaCardSnapshot {
  const _PersonaCardSnapshot({
    required this.version,
    required this.v2Json,
    required this.layersJson,
  });

  final int version;
  final Map<String, Object?>? v2Json;
  final Map<String, Object?> layersJson;
}

/// 人格卡 v2 的读取/保存客户端。
///
/// - `loadV2` 读取 `GET /ai-profiles/{aiId}/persona` 的 `layers.v2`；
///   旧卡（无 v2）返回 null。
/// - `saveV2` 先读当前 `version`，再用 PATCH edit diff `{v2: ...}` 整块替换，
///   `expectedVersion` 做 CAS。相同内容不写，满足幂等；写失败不自动重试。
class PersonaV2Api {
  const PersonaV2Api(this.connection);

  final HostConnection connection;

  Future<Map<String, Object?>?> loadV2(String profileId) async =>
      (await _read(profileId)).v2Json;

  /// Loads the complete card for the editor, including legacy p0/p1/p2 cards.
  /// A legacy card is a real saved document, not a missing-persona response.
  Future<String> loadCard(String profileId) async =>
      jsonEncode((await _read(profileId)).layersJson);

  Future<void> saveV2(String profileId, Map<String, Object?> v2) async {
    final canonical = _validateV2(v2);
    final current = await _read(profileId);
    final existing = current.v2Json;
    if (existing != null &&
        jsonEncode(_validateV2(existing)) == jsonEncode(canonical)) {
      // Idempotent: the host already stores exactly this v2 block.
      return;
    }
    final path = _profilePath(profileId);
    try {
      final data = await connection.request(
        'PATCH',
        path,
        body: {
          'expectedVersion': current.version,
          'reason': '人格卡 v2 编辑',
          'diff': {'v2': canonical},
        },
        retryAuthentication: false,
      );
      final next = _parseCard(AiId.parse(profileId).value, data);
      if (next.version != current.version + 1 || next.v2Json == null) {
        throw const PersonaV2Exception(PersonaV2Problem.unknown);
      }
      if (jsonEncode(_validateV2(next.v2Json!)) != jsonEncode(canonical)) {
        throw const PersonaV2Exception(PersonaV2Problem.unknown);
      }
    } on HostRequestException catch (error) {
      throw PersonaV2Exception(_problem(error, writing: true));
    } on FormatException {
      throw const PersonaV2Exception(PersonaV2Problem.unknown);
    } on IOException {
      throw const PersonaV2Exception(PersonaV2Problem.unknown);
    } on TimeoutException {
      throw const PersonaV2Exception(PersonaV2Problem.unknown);
    } on StateError {
      throw const PersonaV2Exception(PersonaV2Problem.unknown);
    }
  }

  Future<_PersonaCardSnapshot> _read(String profileId) async {
    final String path;
    final String aiId;
    try {
      aiId = AiId.parse(profileId).value;
      path = _profilePath(aiId);
    } on FormatException {
      throw const PersonaV2Exception(PersonaV2Problem.refused);
    }
    try {
      final data = await connection.request(
        'GET',
        path,
        retryAuthentication: false,
      );
      return _parseCard(aiId, data);
    } on HostRequestException catch (error) {
      throw PersonaV2Exception(_problem(error, writing: false));
    } on FormatException {
      throw const PersonaV2Exception(PersonaV2Problem.unknown);
    } on IOException {
      throw const PersonaV2Exception(PersonaV2Problem.unavailable);
    } on TimeoutException {
      throw const PersonaV2Exception(PersonaV2Problem.unavailable);
    } on StateError {
      throw const PersonaV2Exception(PersonaV2Problem.unavailable);
    }
  }

  static String _profilePath(String profileId) => Routes.aiPersona.replaceFirst(
    '{aiId}',
    Uri.encodeComponent(AiId.parse(profileId).value),
  );

  static _PersonaCardSnapshot _parseCard(
    String aiId,
    Map<String, Object?> data,
  ) {
    const fields = {'aiId', 'version', 'locked', 'layers'};
    if (!fields.every(data.containsKey) ||
        data.keys.any((key) => !fields.contains(key)) ||
        data['aiId'] != aiId) {
      throw const FormatException('人格响应无效');
    }
    final rawLayers = data['layers'];
    if (rawLayers is! Map<String, Object?>) {
      throw const FormatException('人格响应无效');
    }
    final PersonaCardDocument document;
    try {
      document = PersonaCardDocument.fromJson(rawLayers);
    } on FormatException {
      throw const FormatException('人格卡内容无效');
    }
    final version = data['version'];
    if (version is! int || version < 1 || data['locked'] is! bool) {
      throw const FormatException('人格响应无效');
    }
    final v2 = document.v2?.toJson();
    if (v2 != null && utf8.encode(jsonEncode(v2)).length > 64 * 1024) {
      throw const FormatException('人格卡 v2 超过 64 KiB');
    }
    return _PersonaCardSnapshot(
      version: version,
      v2Json: v2,
      layersJson: Map<String, Object?>.from(rawLayers),
    );
  }

  /// 本地预校验：与宿主同源的共享 [PersonaCardV2] 校验 + 64 KiB 上限。
  static Map<String, Object?> _validateV2(Map<String, Object?> v2) {
    final PersonaCardV2 parsed;
    try {
      parsed = PersonaCardV2.fromJson(v2);
    } on FormatException {
      throw const PersonaV2Exception(PersonaV2Problem.refused);
    }
    final canonical = parsed.toJson();
    if (utf8.encode(jsonEncode(canonical)).length > 64 * 1024) {
      throw const PersonaV2Exception(PersonaV2Problem.refused);
    }
    return canonical;
  }

  static PersonaV2Problem _problem(
    HostRequestException error, {
    required bool writing,
  }) => switch (error.failure.code) {
    FailureCode.invalidArgument ||
    FailureCode.unauthenticated ||
    FailureCode.forbidden => PersonaV2Problem.refused,
    FailureCode.notFound => PersonaV2Problem.personaMissing,
    FailureCode.conflict => PersonaV2Problem.conflict,
    _ => writing ? PersonaV2Problem.unknown : PersonaV2Problem.unavailable,
  };
}
