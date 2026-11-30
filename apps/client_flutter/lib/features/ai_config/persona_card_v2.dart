import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';

import 'persona_card_import.dart';

/// 人格卡 v2 的尺寸与内容上限（与共享模型一致）。
const int personaV2MaxBytes = PersonaV2Limits.maxCardBytes;
const int personaV2MaxValueChars = PersonaV2Limits.maxFieldCodePoints;
const int personaV2SampleMin = PersonaV2Limits.minVoiceSamples;
const int personaV2SampleMax = PersonaV2Limits.maxVoiceSamples;
const int personaV2ListMax = 64;

/// 一次导入的完整人格卡文档：可带旧版 p0/p1/p2 三层，也可带 v2 对象。
///
/// 解析复用 `jingyu_core` 的共享 [PersonaCardDocument]/[PersonaCardV2]；只有
/// 客户端导入文件额外携带 `format: PRIVATE_AI_PERSONA_1` 时，才先用既有
/// [PersonaCard] 严格校验旧层。旧卡（只有 p0/p1/p2）照常解析，不会被改写。
final class PersonaCardV2Document {
  const PersonaCardV2Document({this.legacy, this.v2});

  final PersonaCard? legacy;
  final PersonaCardV2? v2;

  bool get hasLegacy => legacy != null;
  bool get hasV2 => v2 != null;

  String get summary {
    final parts = <String>[
      if (legacy case final card?) '旧版三层 ${card.summary}',
      if (v2 case final data?)
        'v2 ${data.voice == null ? '' : '示例 ${data.voice!.samples.length} 段'}'
            '${data.life == null ? '' : ' · 爱好 ${data.life!.hobbies.length} 项'}',
    ];
    return parts.isEmpty ? '空人格卡' : parts.join(' · ');
  }

  factory PersonaCardV2Document.parseBytes(List<int> bytes) {
    if (bytes.isEmpty) throw const FormatException('人格卡为空');
    if (bytes.length > personaV2MaxBytes) {
      throw const FormatException('人格卡超过 64 KiB');
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      throw const FormatException('人格卡不允许 BOM');
    }
    final String text;
    try {
      text = utf8.decode(bytes, allowMalformed: false);
    } on FormatException {
      throw const FormatException('人格卡不是有效 UTF-8');
    }
    return PersonaCardV2Document.parseText(text);
  }

  factory PersonaCardV2Document.parseText(String text) {
    if (utf8.encode(text).length > personaV2MaxBytes) {
      throw const FormatException('人格卡超过 64 KiB');
    }
    // 先用严格解析器拒绝重复键、尾随内容和过深嵌套，再交给共享模型。
    final raw = StrictJsonParser(text).parseDocument();
    if (raw is! Map<String, Object?>) {
      throw const FormatException('人格卡顶层必须是 JSON 对象');
    }
    final hasFormat = raw.containsKey('format');
    final hasLayers = ['p0', 'p1', 'p2'].any(raw.containsKey);
    final hasV2 = raw.containsKey('v2');
    if (hasFormat) {
      if (raw['format'] != personaCardFormat) {
        throw const FormatException('人格卡格式不是 $personaCardFormat');
      }
      const allowed = {'format', 'p0', 'p1', 'p2', 'v2'};
      if (!raw.keys.every(allowed.contains)) {
        throw const FormatException('人格卡包含未知顶层字段');
      }
      final legacy = PersonaCard.parseText(
        jsonEncode({
          'format': personaCardFormat,
          'p0': raw['p0'],
          'p1': raw['p1'],
          'p2': raw['p2'],
        }),
      );
      final v2 = hasV2 ? PersonaCardV2.fromJson(raw['v2']) : null;
      return PersonaCardV2Document(legacy: legacy, v2: v2);
    }
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('人格卡顶层必须是 JSON 对象');
    }
    if (!hasLayers) {
      if (!hasV2 || raw.length != 1) {
        throw const FormatException('人格卡必须包含 p0/p1/p2 或顶层 v2');
      }
      return PersonaCardV2Document(v2: PersonaCardV2.fromJson(raw['v2']));
    }
    final stored = PersonaCardDocument.fromJson(decoded);
    return PersonaCardV2Document(
      legacy: _legacyFrom(stored),
      v2: stored.v2 ?? (hasV2 ? PersonaCardV2.fromJson(raw['v2']) : null),
    );
  }

  static PersonaCard _legacyFrom(PersonaCardDocument doc) =>
      PersonaCard.parseText(
        jsonEncode({
          'format': personaCardFormat,
          'p0': doc.p0,
          'p1': doc.p1,
          'p2': doc.p2,
        }),
      );

  /// 与宿主存储格式一致：旧卡三键，v2 卡追加顶层 `v2`（不含客户端 format 标记）。
  Map<String, Object?> toJson() => {
    if (legacy case final card?) ...{
      'p0': card.p0,
      'p1': card.p1,
      'p2': card.p2,
    },
    if (v2 case final data?) 'v2': data.toJson(),
  };

  String toJsonText({bool pretty = true}) => pretty
      ? const JsonEncoder.withIndent('  ').convert(toJson())
      : jsonEncode(toJson());
}

/// Convenience for callers that already hold UTF-8 bytes.
PersonaCardV2Document personaCardV2FromUtf8(Uint8List bytes) =>
    PersonaCardV2Document.parseBytes(bytes);
