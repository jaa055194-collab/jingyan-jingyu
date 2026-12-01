/// Bounded JSON Schema support for plugin configuration.
///
/// This is deliberately a small, documented subset rather than a general JSON
/// Schema evaluator. Every installed schema is checked before it is accepted;
/// values are checked again at the manager boundary so callers cannot bypass
/// validation by skipping the form.
library;

/// A schema declaration that the plugin runtime cannot safely interpret.
class PluginConfigSchemaException implements Exception {
  const PluginConfigSchemaException(this.message, {this.path = ''});

  final String message;
  final String path;

  @override
  String toString() => path.isEmpty ? message : '$path: $message';
}

/// One scalar validation problem. Paths use JSON Pointer without the leading #.
class PluginConfigIssue {
  const PluginConfigIssue(this.path, this.message);

  final String path;
  final String message;

  @override
  String toString() => '$path: $message';
}

/// Supported value kinds for a flat plugin configuration form.
enum PluginConfigValueType { string, boolean, integer, number, array, object }

/// One field in a configuration schema. Object fields are supported only as
/// arrays of objects or an empty schema-free object, not as recursively rendered
/// nested forms; this keeps the generated UI and its resource use bounded.
class PluginConfigField {
  const PluginConfigField({
    required this.key,
    required this.title,
    required this.type,
    required this.required,
    this.description,
    this.defaultValue,
    this.enumValues,
    this.minimum,
    this.maximum,
    this.minLength,
    this.maxLength,
    this.minItems,
    this.maxItems,
    this.items,
    this.properties = const <String, Object?>{},
    this.additionalProperties = false,
    this.nullable = false,
  });

  final String key;
  final String title;
  final PluginConfigValueType type;
  final bool required;
  final String? description;
  final Object? defaultValue;
  final List<Object?>? enumValues;
  final num? minimum;
  final num? maximum;
  final int? minLength;
  final int? maxLength;
  final int? minItems;
  final int? maxItems;
  final PluginConfigField? items;

  /// Property names allowed by the schema. An empty set means no custom keys.
  final Map<String, Object?> properties;
  final bool additionalProperties;
  final bool nullable;
}

/// A validated, bounded configuration schema.
class PluginConfigSchema {
  const PluginConfigSchema._({
    required this.fields,
    required this.requiredKeys,
    required this.defaults,
  });

  /// Combine entry-level schemas into the bundle-level config stored by the
  /// existing manager. Property keys must be unique across entries.
  factory PluginConfigSchema.combine(Iterable<PluginConfigSchema> schemas) {
    final fields = <String, PluginConfigField>{};
    final required = <String>{};
    final defaults = <String, Object?>{};
    for (final schema in schemas) {
      for (final field in schema.fields) {
        if (fields.containsKey(field.key)) {
          throw PluginConfigSchemaException(
            '多个插件行重复声明配置字段 ${field.key}',
            path: '/${field.key}',
          );
        }
        fields[field.key] = field;
      }
      required.addAll(schema.requiredKeys);
      defaults.addAll(schema.defaults);
    }
    return PluginConfigSchema._(
      fields: List<PluginConfigField>.unmodifiable(fields.values),
      requiredKeys: Set<String>.unmodifiable(required),
      defaults: Map<String, Object?>.unmodifiable(defaults),
    );
  }

  final List<PluginConfigField> fields;
  final Set<String> requiredKeys;
  final Map<String, Object?> defaults;

  PluginConfigField? field(String key) {
    for (final field in fields) {
      if (field.key == key) return field;
    }
    return null;
  }

  /// Validate a value object. No exception escapes for ordinary bad input.
  List<PluginConfigIssue> validate(Map<String, Object?> value) {
    final issues = <PluginConfigIssue>[];
    for (final key in requiredKeys) {
      if (!value.containsKey(key)) {
        issues.add(PluginConfigIssue('/$key', '此字段为必填项'));
      }
    }
    for (final entry in value.entries) {
      final definition = field(entry.key);
      if (definition == null) {
        issues.add(PluginConfigIssue('/${entry.key}', '配置包含未声明字段'));
        continue;
      }
      _validateValue(entry.value, definition, '/${entry.key}', issues, false);
    }
    return List<PluginConfigIssue>.unmodifiable(issues);
  }
}

const int _maxSchemaDepth = 12;
const int _maxFields = 64;
const int _maxStringLength = 64 * 1024;
const int _maxItems = 128;
const Set<String> _topLevelAllowed = <String>{
  'type',
  'title',
  'description',
  'required',
  'properties',
  'additionalProperties',
};
const Set<String> _fieldAllowed = <String>{
  'type',
  'title',
  'description',
  'default',
  'enum',
  'minimum',
  'maximum',
  'minLength',
  'maxLength',
  'minItems',
  'maxItems',
  'items',
  'properties',
  'required',
  'additionalProperties',
};

/// Parse and validate the bounded JSON Schema used by plugin config forms.
PluginConfigSchema validatePluginConfigSchema(Map<String, Object?> raw) {
  _checkDepth(raw, 1);
  _checkAllowed(raw, _topLevelAllowed, '');
  final type = raw['type'];
  if (type != null && type != 'object') {
    throw const PluginConfigSchemaException('配置 schema 顶层 type 必须为 object');
  }
  final required = _stringSet(raw['required'], 'required');
  final rawProperties = raw['properties'];
  final properties = rawProperties == null
      ? <String, Object?>{}
      : _stringMap(rawProperties, 'properties');
  if (properties.length > _maxFields) {
    throw const PluginConfigSchemaException('配置字段数超过上限');
  }
  if (raw['additionalProperties'] != null &&
      raw['additionalProperties'] is! bool) {
    throw const PluginConfigSchemaException('additionalProperties 必须是布尔值');
  }
  final fields = <PluginConfigField>[];
  final defaults = <String, Object?>{};
  for (final entry in properties.entries) {
    final key = entry.key;
    if (key.isEmpty || key.length > 128) {
      throw PluginConfigSchemaException('字段名不合法', path: '/$key');
    }
    final value = _stringMap(entry.value, '/properties/$key');
    final field = _parseField(key, value, required.contains(key), 2);
    if (field.enumValues != null) {
      for (final enumValue in field.enumValues!) {
        final enumIssues = <PluginConfigIssue>[];
        _validateValue(enumValue, field, '/$key', enumIssues, false);
        if (enumIssues.isNotEmpty) {
          throw PluginConfigSchemaException(
            'enum 项不符合字段类型：${enumIssues.first.message}',
            path: '/$key',
          );
        }
      }
    }
    fields.add(field);
    if (value.containsKey('default')) {
      defaults[key] = _copyJson(field.defaultValue);
    }
  }
  final schema = PluginConfigSchema._(
    fields: List<PluginConfigField>.unmodifiable(fields),
    requiredKeys: Set<String>.unmodifiable(required),
    defaults: Map<String, Object?>.unmodifiable(defaults),
  );
  for (final entry in defaults.entries) {
    final field = schema.field(entry.key)!;
    final issues = <PluginConfigIssue>[];
    _validateValue(entry.value, field, '/${entry.key}', issues, false);
    if (issues.isNotEmpty) {
      throw PluginConfigSchemaException(
        issues.first.message,
        path: issues.first.path,
      );
    }
  }
  return schema;
}

PluginConfigField _parseField(
  String key,
  Map<String, Object?> raw,
  bool required,
  int depth,
) {
  if (depth > _maxSchemaDepth) {
    throw PluginConfigSchemaException('schema 嵌套超过上限', path: '/$key');
  }
  _checkAllowed(raw, _fieldAllowed, '/$key');
  final typeValue = raw['type'];
  final nullable = typeValue is List && typeValue.contains('null');
  String? typeName;
  if (typeValue is String) {
    typeName = typeValue;
  } else if (typeValue is List) {
    if (typeValue.isEmpty || typeValue.length > 2) {
      throw PluginConfigSchemaException('type 数组只允许一个类型加 null', path: '/$key');
    }
    final nonNull = typeValue.where((value) => value != 'null').toList();
    if (nonNull.length != 1 || nonNull.single is! String) {
      throw PluginConfigSchemaException('type 数组合法值不唯一', path: '/$key');
    }
    typeName = nonNull.single as String;
  } else if (typeValue != null) {
    throw PluginConfigSchemaException('type 必须是字符串或类型/null 数组', path: '/$key');
  }
  typeName ??= raw.containsKey('items') ? 'array' : 'string';
  final type = switch (typeName) {
    'string' => PluginConfigValueType.string,
    'boolean' => PluginConfigValueType.boolean,
    'integer' => PluginConfigValueType.integer,
    'number' => PluginConfigValueType.number,
    'array' => PluginConfigValueType.array,
    'object' => PluginConfigValueType.object,
    _ => throw PluginConfigSchemaException('不支持的配置类型 $typeName', path: '/$key'),
  };
  final title = raw['title'] ?? key;
  if (title is! String || title.isEmpty || title.length > 128) {
    throw PluginConfigSchemaException('title 必须是非空短字符串', path: '/$key');
  }
  final description = raw['description'];
  if (description != null &&
      (description is! String || description.length > 1024)) {
    throw PluginConfigSchemaException('description 长度不合法', path: '/$key');
  }
  final enumValue = raw['enum'];
  List<Object?>? enumValues;
  if (enumValue != null) {
    if (enumValue is! List || enumValue.isEmpty || enumValue.length > 64) {
      throw PluginConfigSchemaException('enum 必须是 1–64 项数组', path: '/$key');
    }
    enumValues = List<Object?>.unmodifiable(enumValue.map(_copyJson));
  }
  final minimum = _number(raw['minimum'], 'minimum', key);
  final maximum = _number(raw['maximum'], 'maximum', key);
  if (minimum != null && maximum != null && minimum > maximum) {
    throw PluginConfigSchemaException('minimum 不能大于 maximum', path: '/$key');
  }
  final minLength = _integer(raw['minLength'], 'minLength', key);
  final maxLength = _integer(raw['maxLength'], 'maxLength', key);
  if (minLength != null && minLength < 0 ||
      maxLength != null && maxLength < 0 ||
      minLength != null && maxLength != null && minLength > maxLength ||
      maxLength != null && maxLength > _maxStringLength) {
    throw PluginConfigSchemaException('字符串长度约束不合法', path: '/$key');
  }
  final minItems = _integer(raw['minItems'], 'minItems', key);
  final maxItems = _integer(raw['maxItems'], 'maxItems', key);
  if (minItems != null && minItems < 0 ||
      maxItems != null && maxItems < 0 ||
      minItems != null && maxItems != null && minItems > maxItems ||
      maxItems != null && maxItems > _maxItems) {
    throw PluginConfigSchemaException('数组长度约束不合法', path: '/$key');
  }
  PluginConfigField? items;
  if (type == PluginConfigValueType.array) {
    if (raw['items'] == null) {
      throw PluginConfigSchemaException('数组必须声明 items', path: '/$key');
    }
    items = _parseField(
      '$key[]',
      _stringMap(raw['items'], '/$key/items'),
      false,
      depth + 1,
    );
  } else if (raw.containsKey('items')) {
    throw PluginConfigSchemaException('items 只允许用于 array', path: '/$key');
  }
  final properties = raw['properties'];
  if (type == PluginConfigValueType.object && properties != null) {
    throw PluginConfigSchemaException('暂不支持嵌套 object 配置表单', path: '/$key');
  }
  if (raw['required'] != null && type != PluginConfigValueType.object) {
    throw PluginConfigSchemaException('required 只允许用于 object', path: '/$key');
  }
  final additionalProperties = raw['additionalProperties'];
  if (additionalProperties != null && additionalProperties is! bool) {
    throw PluginConfigSchemaException(
      'additionalProperties 必须是布尔值',
      path: '/$key',
    );
  }
  final defaultValue = raw.containsKey('default')
      ? _copyJson(raw['default'])
      : null;
  return PluginConfigField(
    key: key,
    title: title,
    type: type,
    required: required,
    description: description as String?,
    defaultValue: defaultValue,
    enumValues: enumValues,
    minimum: minimum,
    maximum: maximum,
    minLength: minLength,
    maxLength: maxLength,
    minItems: minItems,
    maxItems: maxItems,
    items: items,
    properties: const <String, Object?>{},
    additionalProperties: additionalProperties == true,
    nullable: nullable,
  );
}

void _validateValue(
  Object? value,
  PluginConfigField field,
  String path,
  List<PluginConfigIssue> issues,
  bool inArray,
) {
  if (value == null) {
    if (!field.nullable) {
      issues.add(PluginConfigIssue(path, '不允许为 null'));
    }
    return;
  }
  final typeOkay = switch (field.type) {
    PluginConfigValueType.string => value is String,
    PluginConfigValueType.boolean => value is bool,
    PluginConfigValueType.integer => value is int && value is! bool,
    PluginConfigValueType.number =>
      value is num && value is! bool && value.isFinite,
    PluginConfigValueType.array => value is List,
    PluginConfigValueType.object => value is Map,
  };
  if (!typeOkay) {
    issues.add(PluginConfigIssue(path, '类型不符合 schema'));
    return;
  }
  if (field.enumValues != null &&
      !field.enumValues!.any((item) => _jsonEquals(item, value))) {
    issues.add(PluginConfigIssue(path, '值不在 enum 允许范围内'));
    return;
  }
  if (value is String) {
    if (value.length > _maxStringLength) {
      issues.add(PluginConfigIssue(path, '字符串超过长度上限'));
    }
    if (field.minLength != null && value.length < field.minLength!) {
      issues.add(PluginConfigIssue(path, '字符串短于 minLength'));
    }
    if (field.maxLength != null && value.length > field.maxLength!) {
      issues.add(PluginConfigIssue(path, '字符串长于 maxLength'));
    }
  }
  if (value is num) {
    if (field.minimum != null && value < field.minimum!) {
      issues.add(PluginConfigIssue(path, '数值小于 minimum'));
    }
    if (field.maximum != null && value > field.maximum!) {
      issues.add(PluginConfigIssue(path, '数值大于 maximum'));
    }
  }
  if (value is List) {
    if (field.minItems != null && value.length < field.minItems!) {
      issues.add(PluginConfigIssue(path, '数组项少于 minItems'));
    }
    if (field.maxItems != null && value.length > field.maxItems!) {
      issues.add(PluginConfigIssue(path, '数组项多于 maxItems'));
    }
    if (value.length > _maxItems) {
      issues.add(PluginConfigIssue(path, '数组项超过运行期上限'));
    }
    for (var index = 0; index < value.length; index++) {
      _validateValue(value[index], field.items!, '$path/$index', issues, true);
    }
  }
  if (value is Map && field.type == PluginConfigValueType.object) {
    _validateFreeJson(value, path, issues, 1);
  }
}

void _validateFreeJson(
  Object? value,
  String path,
  List<PluginConfigIssue> issues,
  int depth,
) {
  if (depth > 8) {
    issues.add(PluginConfigIssue(path, 'object 嵌套超过上限'));
    return;
  }
  if (value == null || value is bool) return;
  if (value is num) {
    if (!value.isFinite) issues.add(PluginConfigIssue(path, '不接受非有限数字'));
    return;
  }
  if (value is String) {
    if (value.length > _maxStringLength) {
      issues.add(PluginConfigIssue(path, '字符串超过长度上限'));
    }
    return;
  }
  if (value is List) {
    if (value.length > _maxItems) {
      issues.add(PluginConfigIssue(path, '数组项超过上限'));
    }
    for (var index = 0; index < value.length; index++) {
      _validateFreeJson(value[index], '$path/$index', issues, depth + 1);
    }
    return;
  }
  if (value is Map) {
    for (final entry in value.entries) {
      if (entry.key is! String) {
        issues.add(PluginConfigIssue(path, '对象键必须是字符串'));
      } else {
        _validateFreeJson(entry.value, '$path/${entry.key}', issues, depth + 1);
      }
    }
    return;
  }
  issues.add(PluginConfigIssue(path, '值不是合法 JSON'));
}

bool _jsonEquals(Object? a, Object? b) => a == b;

Object? _copyJson(Object? value) {
  if (value == null || value is String || value is num || value is bool) {
    return value;
  }
  if (value is List) return List<Object?>.unmodifiable(value.map(_copyJson));
  if (value is Map) {
    return Map<String, Object?>.unmodifiable(<String, Object?>{
      for (final entry in value.entries)
        if (entry.key is String) entry.key as String: _copyJson(entry.value),
    });
  }
  throw const PluginConfigSchemaException('schema 含非 JSON 值');
}

void _checkDepth(Object? value, int depth) {
  if (depth > _maxSchemaDepth) {
    throw const PluginConfigSchemaException('schema 嵌套超过上限');
  }
  if (value is Map) {
    for (final entry in value.entries) {
      _checkDepth(entry.value, depth + 1);
    }
  } else if (value is List) {
    for (final item in value) {
      _checkDepth(item, depth + 1);
    }
  }
}

void _checkAllowed(Map<String, Object?> raw, Set<String> allowed, String path) {
  for (final key in raw.keys) {
    if (!allowed.contains(key)) {
      throw PluginConfigSchemaException('未知 schema 字段 $key', path: path);
    }
  }
}

Map<String, Object?> _stringMap(Object? value, String path) {
  if (value is! Map) {
    throw PluginConfigSchemaException('必须是 JSON 对象', path: path);
  }
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) {
      throw PluginConfigSchemaException('对象键必须是字符串', path: path);
    }
    result[entry.key as String] = entry.value;
  }
  return result;
}

Set<String> _stringSet(Object? value, String path) {
  if (value == null) return const <String>{};
  if (value is! List) throw PluginConfigSchemaException('必须是字符串数组', path: path);
  final result = <String>{};
  for (final item in value) {
    if (item is! String || item.isEmpty) {
      throw PluginConfigSchemaException('必须是非空字符串数组', path: path);
    }
    if (!result.add(item)) {
      throw PluginConfigSchemaException('required 不得重复', path: path);
    }
  }
  return result;
}

num? _number(Object? value, String name, String key) {
  if (value == null) return null;
  if (value is! num || value is bool || !value.isFinite) {
    throw PluginConfigSchemaException('$name 必须是有限数字', path: '/$key');
  }
  return value;
}

int? _integer(Object? value, String name, String key) {
  final number = _number(value, name, key);
  if (number == null) return null;
  if (number is! int) {
    throw PluginConfigSchemaException('$name 必须是整数', path: '/$key');
  }
  return number;
}
