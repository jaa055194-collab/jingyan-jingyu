/// HTTP JSON DTO 的严格字段校验与取值助手。
///
/// 约定见 `docs/architecture/contract-compatibility.md`：
/// - [requiredFields] 必须全部出现，值本身是否允许 null 由调用方校验；
/// - [optionalFields] 是已知可选字段白名单，缺失时使用给定的默认值；
/// - 未声明的键一律拒绝，保持严格以便尽早发现契约漂移。
final class StrictJsonObject {
  factory StrictJsonObject(
    Object? value, {
    required Set<String> requiredFields,
    Map<String, Object?> optionalFields = const {},
    String message = '响应字段无效',
  }) {
    if (requiredFields.any(optionalFields.containsKey)) {
      throw ArgumentError('必填字段与可选字段不能重叠');
    }
    if (value is! Map) throw FormatException(message);
    final values = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String ||
          (!requiredFields.contains(key) && !optionalFields.containsKey(key))) {
        throw FormatException(message);
      }
      values[key] = entry.value;
    }
    for (final key in requiredFields) {
      if (!values.containsKey(key)) throw FormatException(message);
    }
    return StrictJsonObject._(values, optionalFields, message);
  }

  StrictJsonObject._(
    this._values,
    Map<String, Object?> optionalFields,
    this._message,
  ) : _defaults = Map.unmodifiable(optionalFields);

  final Map<String, Object?> _values;
  final Map<String, Object?> _defaults;
  final String _message;

  /// 该字段是否由宿主实际返回（可选字段缺省时为 false）。
  bool contains(String key) => _values.containsKey(key);

  /// 必填字段的原始值。调用方需自行校验 null 与具体类型。
  Object? requiredValue(String key) {
    if (!_values.containsKey(key)) invalid();
    return _values[key];
  }

  /// 可选字段的原始值；字段缺失时返回白名单中声明的默认值。
  Object? optionalValue(String key) {
    if (_values.containsKey(key)) return _values[key];
    if (_defaults.containsKey(key)) return _defaults[key];
    invalid();
  }

  String requiredString(String key) {
    final value = requiredValue(key);
    if (value is! String) invalid();
    return value;
  }

  String? optionalString(String key) {
    final value = optionalValue(key);
    if (value == null) return null;
    if (value is! String) invalid();
    return value;
  }

  /// 必填但允许为 null 的字符串字段（键必须存在）。
  String? requiredNullableString(String key) {
    final value = requiredValue(key);
    if (value == null) return null;
    if (value is! String) invalid();
    return value;
  }

  int requiredInt(String key, {int? min, int? max}) {
    final value = requiredValue(key);
    if (value is! int ||
        (min != null && value < min) ||
        (max != null && value > max)) {
      invalid();
    }
    return value;
  }

  int? optionalInt(String key, {int? min, int? max}) {
    final value = optionalValue(key);
    if (value == null) return null;
    if (value is! int ||
        (min != null && value < min) ||
        (max != null && value > max)) {
      invalid();
    }
    return value;
  }

  /// 必填但允许为 null 的整数字段（键必须存在）。
  int? requiredNullableInt(String key, {int? min, int? max}) {
    final value = requiredValue(key);
    if (value == null) return null;
    if (value is! int ||
        (min != null && value < min) ||
        (max != null && value > max)) {
      invalid();
    }
    return value;
  }

  bool requiredBool(String key) {
    final value = requiredValue(key);
    if (value is! bool) invalid();
    return value;
  }

  bool? optionalBool(String key) {
    final value = optionalValue(key);
    if (value == null) return null;
    if (value is! bool) invalid();
    return value;
  }

  /// 必填的规范 UTC 时间戳（ISO-8601、毫秒精度、`Z` 结尾）。
  DateTime requiredUtc(String key) {
    final raw = requiredString(key);
    return _utc(raw) ?? invalid();
  }

  /// 可选的规范 UTC 时间戳；字段缺失或显式为 null 时返回 null。
  DateTime? optionalUtc(String key) {
    final raw = optionalString(key);
    if (raw == null) return null;
    return _utc(raw) ?? invalid();
  }

  /// 必填但允许为 null 的规范 UTC 时间戳（键必须存在）。
  DateTime? requiredNullableUtc(String key) {
    final raw = requiredNullableString(key);
    if (raw == null) return null;
    return _utc(raw) ?? invalid();
  }

  /// 按本响应定制的消息抛出格式错误；用于调用方自己的跨字段校验。
  Never invalid() => throw FormatException(_message);

  static DateTime? _utc(String raw) {
    final parsed = DateTime.tryParse(raw);
    if (parsed == null || !parsed.isUtc || parsed.toIso8601String() != raw) {
      return null;
    }
    return parsed;
  }
}
