/// 人格卡 v2 共享模型：纯解析、校验与序列化，不依赖 Flutter 或宿主。
///
/// 人格卡仍是 `persona_cards.encrypted_card` 里的整张加密 JSON。v2 只追加一个
/// 顶层 `v2` 对象；旧卡（只有 `p0`/`p1`/`p2`）照常解析。字段与边界见
/// `docs/persona-card-format.md`（第一期）与 v2.1 方案 §4：
/// - `voice.samples` 5–20 对 user/ai，`voice.habits`、`voice.avoid`；
/// - `life.routine`、`life.hobbies`（name+unit）、`life.places`、`life.small_things`；
/// - `proactive.closeness` 1–5、`proactive.remember_when`；
/// - `reply.policy` 为 `always`/`judge`（默认 judge），`reply.force_after_skips`
///   默认 true。
///
/// 单值不超过 [PersonaV2Limits.maxFieldCodePoints] 个 Unicode 码点，整卡不超过
/// [PersonaV2Limits.maxCardBytes] 字节；数组只允许出现在 v2 指定字段。构造即校验：
/// 校验失败抛 [FormatException]，其 message 只包含字段名，绝不回显内容。
library;

import 'dart:convert';

/// 人格卡 v2 的硬边界。
final class PersonaV2Limits {
  const PersonaV2Limits._();

  /// 整卡（含 p0/p1/p2 与 v2）UTF-8 JSON 字节上限。
  static const int maxCardBytes = 64 * 1024;

  /// 单个字符串值的 Unicode 码点上限。
  static const int maxFieldCodePoints = 2000;

  /// 人格键的 Unicode 码点上限。
  static const int maxKeyCodePoints = 64;

  /// 每个 p0/p1/p2 层的最多条目数。
  static const int maxLayerEntries = 32;

  /// 示例对话对数下限。
  static const int minVoiceSamples = 5;

  /// 示例对话对数上限。
  static const int maxVoiceSamples = 20;

  /// 黏人程度下限。
  static const int minCloseness = 1;

  /// 黏人程度上限。
  static const int maxCloseness = 5;
}

/// 回不回策略。默认 [judge]。
enum ReplyPolicy {
  /// 每句都回；预判条子只用于语气/长度/检索，不决定回不回。
  always,

  /// 由预判条子决定回/不回；不回必须留可见记录。
  judge;

  /// 线上 JSON 值（与 [name] 相同，单独给出避免调用方依赖枚举名）。
  String get wireName => name;

  /// 从 JSON 值解析；其它值抛 [FormatException]。
  static ReplyPolicy parse(Object? value) {
    if (value == 'always') return ReplyPolicy.always;
    if (value == 'judge') return ReplyPolicy.judge;
    throw const FormatException('Invalid reply.policy');
  }
}

/// 一段示例对话：用户一句、她一句。
final class PersonaVoiceSample {
  const PersonaVoiceSample._(this.user, this.ai);

  /// 严格校验并构造；只接受 `{user, ai}` 两个非空字符串。
  factory PersonaVoiceSample.fromJson(Object? json) {
    final map = _object(json, 'voice.samples[]');
    _onlyKeys(map, const {'user', 'ai'}, required: const {'user', 'ai'});
    return PersonaVoiceSample._(
      _text(map['user'], 'voice.samples[].user'),
      _text(map['ai'], 'voice.samples[].ai'),
    );
  }

  final String user;
  final String ai;

  Map<String, Object?> toJson() => {'user': user, 'ai': ai};

  @override
  bool operator ==(Object other) =>
      other is PersonaVoiceSample && other.user == user && other.ai == ai;

  @override
  int get hashCode => Object.hash(user, ai);
}

/// 声音层：示例对话、口头禅/语气/标点习惯、绝不说的套话。
final class PersonaVoiceV2 {
  PersonaVoiceV2({
    required List<PersonaVoiceSample> samples,
    List<String> habits = const [],
    List<String> avoid = const [],
  }) : samples = List<PersonaVoiceSample>.unmodifiable(samples),
       habits = List<String>.unmodifiable(habits),
       avoid = List<String>.unmodifiable(avoid) {
    if (this.samples.length < PersonaV2Limits.minVoiceSamples ||
        this.samples.length > PersonaV2Limits.maxVoiceSamples) {
      throw const FormatException('Invalid voice.samples count');
    }
  }

  /// 严格解析 `voice`；`samples` 必须 5–20 对，`habits`/`avoid` 可缺省。
  factory PersonaVoiceV2.fromJson(Object? json) {
    final map = _object(json, 'voice');
    _onlyKeys(map, const {'samples', 'habits', 'avoid'}, required: const {
      'samples',
    });
    final rawSamples = map['samples'];
    if (rawSamples is! List) throw const FormatException('Invalid voice.samples');
    return PersonaVoiceV2(
      samples: [
        for (final sample in rawSamples)
          PersonaVoiceSample.fromJson(sample),
      ],
      habits: _stringList(map['habits'], 'voice.habits'),
      avoid: _stringList(map['avoid'], 'voice.avoid'),
    );
  }

  final List<PersonaVoiceSample> samples;
  final List<String> habits;
  final List<String> avoid;

  Map<String, Object?> toJson() => {
    'samples': [for (final sample in samples) sample.toJson()],
    'habits': habits,
    'avoid': avoid,
  };

  @override
  bool operator ==(Object other) =>
      other is PersonaVoiceV2 &&
      _sameList(other.samples, samples) &&
      _sameList(other.habits, habits) &&
      _sameList(other.avoid, avoid);

  @override
  int get hashCode => Object.hash(
    Object.hashAll(samples),
    Object.hashAll(habits),
    Object.hashAll(avoid),
  );
}

/// 长线爱好与进度单位，例如“养多肉（株）”。
final class PersonaHobby {
  const PersonaHobby._(this.name, this.unit);

  /// 严格解析 `{name, unit}`。
  factory PersonaHobby.fromJson(Object? json) {
    final map = _object(json, 'life.hobbies[]');
    _onlyKeys(map, const {'name', 'unit'}, required: const {'name', 'unit'});
    return PersonaHobby._(
      _text(map['name'], 'life.hobbies[].name'),
      _text(map['unit'], 'life.hobbies[].unit'),
    );
  }

  final String name;
  final String unit;

  Map<String, Object?> toJson() => {'name': name, 'unit': unit};

  @override
  bool operator ==(Object other) =>
      other is PersonaHobby && other.name == name && other.unit == unit;

  @override
  int get hashCode => Object.hash(name, unit);
}

/// 生活层：作息骨架、长线爱好、常去地点、随机小事种子。
final class PersonaLifeV2 {
  PersonaLifeV2({
    required this.routine,
    List<PersonaHobby> hobbies = const [],
    List<String> places = const [],
    List<String> smallThings = const [],
  }) : hobbies = List<PersonaHobby>.unmodifiable(hobbies),
       places = List<String>.unmodifiable(places),
       smallThings = List<String>.unmodifiable(smallThings);

  /// 严格解析 `life`；`routine` 必填，其余数组可缺省。
  factory PersonaLifeV2.fromJson(Object? json) {
    final map = _object(json, 'life');
    _onlyKeys(map, const {
      'routine',
      'hobbies',
      'places',
      'small_things',
    }, required: const {'routine'});
    final rawHobbies = map['hobbies'];
    if (rawHobbies != null && rawHobbies is! List) {
      throw const FormatException('Invalid life.hobbies');
    }
    final hobbies = rawHobbies as List? ?? const <Object?>[];
    return PersonaLifeV2(
      routine: _text(map['routine'], 'life.routine'),
      hobbies: [
        for (final hobby in hobbies) PersonaHobby.fromJson(hobby),
      ],
      places: _stringList(map['places'], 'life.places'),
      smallThings: _stringList(map['small_things'], 'life.small_things'),
    );
  }

  final String routine;
  final List<PersonaHobby> hobbies;
  final List<String> places;
  final List<String> smallThings;

  Map<String, Object?> toJson() => {
    'routine': routine,
    'hobbies': [for (final hobby in hobbies) hobby.toJson()],
    'places': places,
    'small_things': smallThings,
  };

  @override
  bool operator ==(Object other) =>
      other is PersonaLifeV2 &&
      other.routine == routine &&
      _sameList(other.hobbies, hobbies) &&
      _sameList(other.places, places) &&
      _sameList(other.smallThings, smallThings);

  @override
  int get hashCode => Object.hash(
    routine,
    Object.hashAll(hobbies),
    Object.hashAll(places),
    Object.hashAll(smallThings),
  );
}

/// 主动消息层：黏人程度与“什么时候会想起你”。
final class PersonaProactiveV2 {
  PersonaProactiveV2({
    required this.closeness,
    List<String> rememberWhen = const [],
  }) : rememberWhen = List<String>.unmodifiable(rememberWhen) {
    if (closeness < PersonaV2Limits.minCloseness ||
        closeness > PersonaV2Limits.maxCloseness) {
      throw const FormatException('Invalid proactive.closeness');
    }
  }

  /// 严格解析 `proactive`；`closeness` 必须是 1–5 的整数。
  factory PersonaProactiveV2.fromJson(Object? json) {
    final map = _object(json, 'proactive');
    _onlyKeys(map, const {
      'closeness',
      'remember_when',
    }, required: const {'closeness'});
    final closeness = map['closeness'];
    if (closeness is! int) {
      throw const FormatException('Invalid proactive.closeness');
    }
    return PersonaProactiveV2(
      closeness: closeness,
      rememberWhen: _stringList(map['remember_when'], 'proactive.remember_when'),
    );
  }

  final int closeness;
  final List<String> rememberWhen;

  Map<String, Object?> toJson() => {
    'closeness': closeness,
    'remember_when': rememberWhen,
  };

  @override
  bool operator ==(Object other) =>
      other is PersonaProactiveV2 &&
      other.closeness == closeness &&
      _sameList(other.rememberWhen, rememberWhen);

  @override
  int get hashCode => Object.hash(closeness, Object.hashAll(rememberWhen));
}

/// 回不回配置。缺省为 `judge` + 连续 3 条强制回。
final class PersonaReplyV2 {
  const PersonaReplyV2({
    this.policy = ReplyPolicy.judge,
    this.forceAfterSkips = true,
  });

  /// 严格解析 `reply`；`policy` 必填，`force_after_skips` 可缺省（默认 true）。
  factory PersonaReplyV2.fromJson(Object? json) {
    final map = _object(json, 'reply');
    _onlyKeys(map, const {
      'policy',
      'force_after_skips',
    }, required: const {'policy'});
    final force = map['force_after_skips'];
    if (force != null && force is! bool) {
      throw const FormatException('Invalid reply.force_after_skips');
    }
    return PersonaReplyV2(
      policy: ReplyPolicy.parse(map['policy']),
      forceAfterSkips: force as bool? ?? true,
    );
  }

  final ReplyPolicy policy;
  final bool forceAfterSkips;

  PersonaReplyV2 copyWith({ReplyPolicy? policy, bool? forceAfterSkips}) =>
      PersonaReplyV2(
        policy: policy ?? this.policy,
        forceAfterSkips: forceAfterSkips ?? this.forceAfterSkips,
      );

  Map<String, Object?> toJson() => {
    'policy': policy.wireName,
    'force_after_skips': forceAfterSkips,
  };

  @override
  bool operator ==(Object other) =>
      other is PersonaReplyV2 &&
      other.policy == policy &&
      other.forceAfterSkips == forceAfterSkips;

  @override
  int get hashCode => Object.hash(policy, forceAfterSkips);
}

/// 顶层 `v2` 对象。各子对象可缺省（例如只写回不回策略时只有 `reply`），
/// 但出现时必须通过对应子模型的严格校验。
final class PersonaCardV2 {
  PersonaCardV2({
    this.version = 2,
    this.voice,
    this.life,
    this.proactive,
    this.reply = const PersonaReplyV2(),
  });

  /// 严格解析顶层 `v2`。`version` 必须是整数 2；至少包含一个子对象。
  factory PersonaCardV2.fromJson(Object? json) {
    final map = _object(json, 'v2');
    _onlyKeys(map, const {'version', 'voice', 'life', 'proactive', 'reply'});
    if (map['version'] != 2) {
      throw const FormatException('Unsupported persona v2 version');
    }
    if (!map.containsKey('voice') &&
        !map.containsKey('life') &&
        !map.containsKey('proactive') &&
        !map.containsKey('reply')) {
      throw const FormatException('Empty persona v2');
    }
    return PersonaCardV2(
      version: 2,
      voice: map.containsKey('voice')
          ? PersonaVoiceV2.fromJson(map['voice'])
          : null,
      life: map.containsKey('life') ? PersonaLifeV2.fromJson(map['life']) : null,
      proactive: map.containsKey('proactive')
          ? PersonaProactiveV2.fromJson(map['proactive'])
          : null,
      reply: map.containsKey('reply')
          ? PersonaReplyV2.fromJson(map['reply'])
          : const PersonaReplyV2(),
    );
  }

  final int version;
  final PersonaVoiceV2? voice;
  final PersonaLifeV2? life;
  final PersonaProactiveV2? proactive;
  final PersonaReplyV2 reply;

  PersonaCardV2 copyWith({
    PersonaVoiceV2? voice,
    PersonaLifeV2? life,
    PersonaProactiveV2? proactive,
    PersonaReplyV2? reply,
  }) => PersonaCardV2(
    voice: voice ?? this.voice,
    life: life ?? this.life,
    proactive: proactive ?? this.proactive,
    reply: reply ?? this.reply,
  );

  Map<String, Object?> toJson() => {
    'version': version,
    if (voice != null) 'voice': voice!.toJson(),
    if (life != null) 'life': life!.toJson(),
    if (proactive != null) 'proactive': proactive!.toJson(),
    'reply': reply.toJson(),
  };

  /// 内容等价（用于 CAS 前的幂等判断，不依赖对象身份）。
  bool sameContent(PersonaCardV2? other) =>
      other != null &&
      jsonEncode(toJson()) == jsonEncode(other.toJson());

  @override
  bool operator ==(Object other) =>
      other is PersonaCardV2 && sameContent(other);

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// 整张人格卡（p0/p1/p2 + 可选 v2），供导入校验与客户端/宿主共用。
///
/// 解析只接受四个顶层键 `p0`/`p1`/`p2`/`v2`；三层必须存在且非空，每层 1–32 项，
/// 键 ≤64 码点、值 ≤2000 码点，且不能包含 C0/C1 控制字符。v2 子对象与整卡
/// 64 KiB 上限同样在这里校验。JSON 重复键需要在解码边界拒绝（`jsonDecode`
/// 无法在解码后区分重复键），调用方负责严格 UTF-8 与重复键检查。
final class PersonaCardDocument {
  PersonaCardDocument({
    required Map<String, String> p0,
    required Map<String, String> p1,
    required Map<String, String> p2,
    this.v2,
  }) : p0 = Map<String, String>.unmodifiable(p0),
       p1 = Map<String, String>.unmodifiable(p1),
       p2 = Map<String, String>.unmodifiable(p2) {
    _validateLayer(this.p0, 'p0');
    _validateLayer(this.p1, 'p1');
    _validateLayer(this.p2, 'p2');
    if (utf8.encode(jsonEncode(toJson())).length >
        PersonaV2Limits.maxCardBytes) {
      throw const FormatException('Persona card exceeds 64 KiB');
    }
  }

  /// 严格解析整卡 JSON。
  factory PersonaCardDocument.fromJson(Object? json) {
    final map = _object(json, 'persona card');
    _onlyKeys(map, const {'p0', 'p1', 'p2', 'v2'}, required: const {
      'p0',
      'p1',
      'p2',
    });
    return PersonaCardDocument(
      p0: _layer(map['p0'], 'p0'),
      p1: _layer(map['p1'], 'p1'),
      p2: _layer(map['p2'], 'p2'),
      v2: map.containsKey('v2') ? PersonaCardV2.fromJson(map['v2']) : null,
    );
  }

  /// 导入入口：先查 64 KiB 字节上限，再严格 UTF-8 解码，最后解析 JSON。
  factory PersonaCardDocument.decode(List<int> bytes) {
    if (bytes.length > PersonaV2Limits.maxCardBytes) {
      throw const FormatException('Persona card exceeds 64 KiB');
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf) {
      throw const FormatException('Persona card must be UTF-8 without BOM');
    }
    final String text;
    try {
      text = const Utf8Decoder(allowMalformed: false).convert(bytes);
    } on FormatException {
      throw const FormatException('Persona card must be valid UTF-8');
    }
    return PersonaCardDocument.fromJson(jsonDecode(text));
  }

  final Map<String, String> p0;
  final Map<String, String> p1;
  final Map<String, String> p2;
  final PersonaCardV2? v2;

  /// 与宿主存储格式一致：旧卡三键，v2 卡追加顶层 `v2`。
  Map<String, Object?> toJson() => {
    'p0': p0,
    'p1': p1,
    'p2': p2,
    if (v2 != null) 'v2': v2!.toJson(),
  };
}

// ---------------------------------------------------------------------------
// 内部校验工具。错误消息只带字段名，避免把人格正文带进异常/日志。
// ---------------------------------------------------------------------------

Map<String, dynamic> _object(Object? json, String field) {
  if (json is! Map<String, dynamic>) {
    throw FormatException('Invalid $field');
  }
  return json;
}

void _onlyKeys(
  Map<String, dynamic> map,
  Set<String> allowed, {
  Set<String> required = const {},
}) {
  for (final key in map.keys) {
    if (!allowed.contains(key)) throw FormatException('Unknown persona field');
  }
  for (final key in required) {
    if (!map.containsKey(key)) throw FormatException('Missing persona field');
  }
}

String _text(Object? value, String field) {
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('Invalid $field');
  }
  if (value.runes.length > PersonaV2Limits.maxFieldCodePoints) {
    throw FormatException('Invalid $field length');
  }
  if (_control.hasMatch(value)) throw FormatException('Invalid $field');
  return value;
}

List<String> _stringList(Object? raw, String field) {
  if (raw == null) return const <String>[];
  if (raw is! List) throw FormatException('Invalid $field');
  return List<String>.unmodifiable([
    for (final item in raw) _text(item, '$field[]'),
  ]);
}

Map<String, String> _layer(Object? json, String field) {
  final map = _object(json, field);
  if (map.isEmpty || map.length > PersonaV2Limits.maxLayerEntries) {
    throw FormatException('Invalid $field entry count');
  }
  final result = <String, String>{};
  for (final entry in map.entries) {
    final key = entry.key;
    if (key.trim().isEmpty ||
        key.trim() != key ||
        key.runes.length > PersonaV2Limits.maxKeyCodePoints ||
        _keyControl.hasMatch(key)) {
      throw FormatException('Invalid $field key');
    }
    result[key] = _text(entry.value, '$field value');
  }
  return result;
}

void _validateLayer(Map<String, String> layer, String field) {
  _layer(layer, field);
}

bool _sameList<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

final RegExp _control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
final RegExp _keyControl = RegExp(r'[\x00-\x1f\x7f-\x9f]');