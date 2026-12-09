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
///
/// 读取宿主已保存的卡用 [parseHostText]：JSON 语法检查与导入相同，但旧层按
/// 宿主读写规则校验（值允许制表符/换行，旧卡可超出导入上限），避免把宿主接受
/// 的内容判成「读取失败」。
final class PersonaCardV2Document {
  const PersonaCardV2Document({this.legacy, this.hostLayers, this.v2});

  final PersonaCard? legacy;

  /// 宿主保存的 p0/p1/p2 原样内容，仅当它通不过导入级旧卡校验时出现。只用于
  /// 展示与 JSON 预览；v2 保存只发送 `v2` 块，不会改写这些旧层。
  final Map<String, Map<String, String>>? hostLayers;
  final PersonaCardV2? v2;

  bool get hasLegacy => legacy != null || hostLayers != null;
  bool get hasV2 => v2 != null;

  String get summary {
    final parts = <String>[
      if (legacy case final card?) '旧版三层 ${card.summary}',
      if (hostLayers case final layers?)
        '旧版三层 P0 ${layers['p0']!.length} 项 · '
            'P1 ${layers['p1']!.length} 项 · P2 ${layers['p2']!.length} 项',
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

  /// 读取宿主已保存的人格卡。JSON 语法（重复键、尾随内容、嵌套深度）与导入
  /// 同一套检查；旧层只按宿主读写规则校验：非空字符串映射、键无控制字符且
  /// ≤64 码点，值允许制表符与普通换行。旧层若仍超出导入级校验，就原样保留在
  /// [hostLayers] 里供展示与 JSON 预览，不再让整张卡读取失败。
  factory PersonaCardV2Document.parseHostText(String text) {
    final raw = StrictJsonParser(text).parseDocument();
    if (raw is! Map<String, Object?>) {
      throw const FormatException('人格卡顶层必须是 JSON 对象');
    }
    const names = ['p0', 'p1', 'p2'];
    final hasLayers = names.any(raw.containsKey);
    final hasV2 = raw.containsKey('v2');
    if (!hasLayers) {
      if (!hasV2 || raw.length != 1) {
        throw const FormatException('人格卡必须包含 p0/p1/p2 或顶层 v2');
      }
      return PersonaCardV2Document(v2: PersonaCardV2.fromJson(raw['v2']));
    }
    if (!names.every(raw.containsKey) ||
        raw.keys.any((key) => !const {'p0', 'p1', 'p2', 'v2'}.contains(key))) {
      throw const FormatException('人格卡必须包含 p0/p1/p2');
    }
    final v2 = hasV2 ? PersonaCardV2.fromJson(raw['v2']) : null;
    final layers = <String, Map<String, String>>{
      for (final name in names) name: _hostLayer(name, raw[name]),
    };
    PersonaCard? legacy;
    try {
      legacy = PersonaCard.parseText(
        jsonEncode({'format': personaCardFormat, ...layers}),
      );
    } on FormatException {
      legacy = null;
    }
    return PersonaCardV2Document(
      legacy: legacy,
      hostLayers: legacy == null ? layers : null,
      v2: v2,
    );
  }

  // Host read rule: values may contain tabs and ordinary line breaks; keys may
  // not. Kept in sync with PersonaV2Api._hostLayers (net/persona_v2_api.dart);
  // a parity test covers both validators.
  static final _hostKeyControl = RegExp(r'[\x00-\x1f\x7f-\x9f]');
  static final _hostValueControl = RegExp(
    r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]',
  );

  static Map<String, String> _hostLayer(String label, Object? value) {
    if (value is! Map<String, Object?> || value.isEmpty) {
      throw FormatException('$label 必须是非空 JSON 对象');
    }
    final result = <String, String>{};
    for (final entry in value.entries) {
      final key = entry.key;
      final rawValue = entry.value;
      if (key.trim().isEmpty ||
          key.trim() != key ||
          key.runes.length > PersonaV2Limits.maxKeyCodePoints ||
          _hostKeyControl.hasMatch(key)) {
        throw FormatException('$label 的键无效');
      }
      if (rawValue is! String ||
          rawValue.trim().isEmpty ||
          _hostValueControl.hasMatch(rawValue)) {
        throw FormatException('$label 的值必须是字符串');
      }
      result[key] = rawValue;
    }
    return Map.unmodifiable(result);
  }

  /// 与宿主存储格式一致：旧卡三键，v2 卡追加顶层 `v2`（不含客户端 format 标记）。
  Map<String, Object?> toJson() => {
    if (legacy case final card?) ...{
      'p0': card.p0,
      'p1': card.p1,
      'p2': card.p2,
    },
    ...?hostLayers,
    if (v2 case final data?) 'v2': data.toJson(),
  };

  String toJsonText({bool pretty = true}) => pretty
      ? const JsonEncoder.withIndent('  ').convert(toJson())
      : jsonEncode(toJson());
}

/// Convenience for callers that already hold UTF-8 bytes.
PersonaCardV2Document personaCardV2FromUtf8(Uint8List bytes) =>
    PersonaCardV2Document.parseBytes(bytes);
