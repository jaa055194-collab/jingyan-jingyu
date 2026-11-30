/// 人格卡 v2 的提示拼装（共享、纯字符串，不依赖 Flutter/宿主）。
///
/// 顺序照 v2 方案 §2.2：不变前缀 = 引擎规则 → 人格卡 → 示例对话；随后由宿主追加
/// 最近对话（只追加、超预算整段裁）与每轮变化块（她此刻/检索/梗/预判条子），最后
/// 是用户消息。这里只负责不变前缀；变化块与用户消息由宿主按同一顺序追加。
///
/// 引擎规则模板由调用方传入（`jingyu_host.dart` 现阶段注入的 system 文本），
/// 本模块不写死任何口吻或人格专属文字；示例对话、`voice.habits`、`voice.avoid`
/// 都会进入提示。
library;

import 'dart:convert';

import 'persona_v2.dart';

/// 可替换的提示区块标签。默认中文标签，调用方可整体替换。
final class PersonaPromptFormat {
  const PersonaPromptFormat({
    this.personaLayerHeader = '【人格设定】',
    this.lifeHeader = '【她的生活】',
    this.proactiveHeader = '【主动联系与黏人程度】',
    this.replyHeader = '【回不回与她说话的分寸】',
    this.habitsHeader = '【说话习惯】',
    this.avoidHeader = '【绝不要说的话】',
    this.samplesHeader = '【示例对话】',
    this.userPrefix = '你：',
    this.aiPrefix = '她：',
    this.lifeRoutineLabel = '作息',
    this.lifeHobbiesLabel = '长线爱好',
    this.lifePlacesLabel = '常去的地方',
    this.lifeSmallThingsLabel = '日常小事',
    this.proactiveClosenessLabel = '黏人程度',
    this.proactiveRememberWhenLabel = '会想起你的时候',
    this.replyPolicyLabel = '回不回策略',
    this.forceAfterSkipsLabel = '连续略过 3 条后强制回',
    this.policyAlwaysText = '每句都回',
    this.policyJudgeText = '自己判断，不想回时可以略过',
    this.engineHeader = '',
  });

  final String personaLayerHeader;
  final String lifeHeader;
  final String proactiveHeader;
  final String replyHeader;
  final String habitsHeader;
  final String avoidHeader;
  final String samplesHeader;
  final String userPrefix;
  final String aiPrefix;
  final String lifeRoutineLabel;
  final String lifeHobbiesLabel;
  final String lifePlacesLabel;
  final String lifeSmallThingsLabel;
  final String proactiveClosenessLabel;
  final String proactiveRememberWhenLabel;
  final String replyPolicyLabel;
  final String forceAfterSkipsLabel;
  final String policyAlwaysText;
  final String policyJudgeText;

  /// 非空时作为引擎规则区块的标题（例如“【引擎规则】”）。
  final String engineHeader;
}

/// 拼装结果：文本 + 是否省略了示例对话（宿主预算不足时为真）。
final class PersonaPrompt {
  const PersonaPrompt({required this.text, required this.samplesIncluded});

  final String text;
  final bool samplesIncluded;
}

/// 人格卡提示拼装器。无状态、无 IO。
final class PersonaPromptAssembler {
  const PersonaPromptAssembler({this.format = const PersonaPromptFormat()});

  final PersonaPromptFormat format;

  /// 拼装不变前缀：引擎规则 → 人格卡 → 示例对话。
  ///
  /// [layers] 为 p0/p1/p2 三层键值；[v2] 可空（旧卡）。[engineRules] 必须非空。
  String assemble({
    required String engineRules,
    required Map<String, Map<String, String>> layers,
    PersonaCardV2? v2,
  }) => _assemble(
    engineRules: engineRules,
    layers: layers,
    v2: v2,
    includeSamples: true,
    includeDetails: true,
  );

  String _assemble({
    required String engineRules,
    required Map<String, Map<String, String>> layers,
    PersonaCardV2? v2,
    required bool includeSamples,
    required bool includeDetails,
  }) {
    if (engineRules.trim().isEmpty) {
      throw const FormatException('Empty engine rules');
    }
    final buffer = StringBuffer();
    if (format.engineHeader.isNotEmpty) {
      buffer
        ..writeln(format.engineHeader)
        ..writeln();
    }
    buffer
      ..writeln(engineRules.trim())
      ..writeln()
      ..writeln(format.personaLayerHeader);
    for (final layer in const ['p0', 'p1', 'p2']) {
      final values = layers[layer];
      if (values == null || values.isEmpty) continue;
      for (final entry in values.entries) {
        buffer.writeln('- ${entry.key}：${entry.value}');
      }
    }
    _writeVoice(buffer, v2?.voice);
    if (includeDetails) {
      _writeLife(buffer, v2?.life);
      _writeProactive(buffer, v2?.proactive);
      _writeReply(buffer, v2?.reply);
    }
    if (includeSamples) _writeSamples(buffer, v2?.voice);
    return buffer.toString().trimRight();
  }

  /// 在 [maxBytes]（UTF-8 字节）内拼装：整段超预算时先整段裁掉示例对话，
  /// 再整段裁掉生活/主动/回不回细节，最后只保留引擎规则与人格三层。
  /// 不逐条截断；引擎规则本身超预算时由调用方退回原 system 文本。
  PersonaPrompt assembleBounded({
    required String engineRules,
    required Map<String, Map<String, String>> layers,
    PersonaCardV2? v2,
    required int maxBytes,
  }) {
    if (maxBytes <= 0) {
      return PersonaPrompt(text: engineRules.trim(), samplesIncluded: false);
    }
    final full = assemble(engineRules: engineRules, layers: layers, v2: v2);
    if (_utf8(full) <= maxBytes) {
      return PersonaPrompt(text: full, samplesIncluded: true);
    }
    final withoutSamples = _assemble(
      engineRules: engineRules,
      layers: layers,
      v2: v2,
      includeSamples: false,
      includeDetails: true,
    );
    if (_utf8(withoutSamples) <= maxBytes) {
      return PersonaPrompt(text: withoutSamples, samplesIncluded: false);
    }
    final minimal = _assemble(
      engineRules: engineRules,
      layers: layers,
      v2: v2,
      includeSamples: false,
      includeDetails: false,
    );
    if (_utf8(minimal) <= maxBytes) {
      return PersonaPrompt(text: minimal, samplesIncluded: false);
    }
    return PersonaPrompt(text: engineRules.trim(), samplesIncluded: false);
  }

  void _writeVoice(StringBuffer buffer, PersonaVoiceV2? voice) {
    if (voice == null) return;
    if (voice.habits.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln(format.habitsHeader);
      for (final habit in voice.habits) {
        buffer.writeln('- $habit');
      }
    }
    if (voice.avoid.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln(format.avoidHeader);
      for (final avoid in voice.avoid) {
        buffer.writeln('- $avoid');
      }
    }
  }

  void _writeLife(StringBuffer buffer, PersonaLifeV2? life) {
    if (life == null) return;
    buffer
      ..writeln()
      ..writeln(format.lifeHeader)
      ..writeln('- ${format.lifeRoutineLabel}：${life.routine}');
    if (life.hobbies.isNotEmpty) {
      buffer.writeln(
        '- ${format.lifeHobbiesLabel}：'
        '${life.hobbies.map((hobby) => '${hobby.name}（${hobby.unit}）').join('、')}',
      );
    }
    if (life.places.isNotEmpty) {
      buffer.writeln(
        '- ${format.lifePlacesLabel}：${life.places.join('、')}',
      );
    }
    if (life.smallThings.isNotEmpty) {
      buffer.writeln(
        '- ${format.lifeSmallThingsLabel}：${life.smallThings.join('、')}',
      );
    }
  }

  void _writeProactive(StringBuffer buffer, PersonaProactiveV2? proactive) {
    if (proactive == null) return;
    buffer
      ..writeln()
      ..writeln(format.proactiveHeader)
      ..writeln(
        '- ${format.proactiveClosenessLabel}：${proactive.closeness}',
      );
    if (proactive.rememberWhen.isNotEmpty) {
      buffer.writeln(
        '- ${format.proactiveRememberWhenLabel}：'
        '${proactive.rememberWhen.join('；')}',
      );
    }
  }

  void _writeReply(StringBuffer buffer, PersonaReplyV2? reply) {
    if (reply == null) return;
    buffer
      ..writeln()
      ..writeln(format.replyHeader)
      ..writeln(
        '- ${format.replyPolicyLabel}：'
        '${reply.policy == ReplyPolicy.always ? format.policyAlwaysText : format.policyJudgeText}',
      )
      ..writeln(
        '- ${format.forceAfterSkipsLabel}：'
        '${reply.forceAfterSkips ? '是' : '否'}',
      );
  }

  void _writeSamples(StringBuffer buffer, PersonaVoiceV2? voice) {
    if (voice == null || voice.samples.isEmpty) return;
    buffer
      ..writeln()
      ..writeln(format.samplesHeader);
    for (final sample in voice.samples) {
      buffer
        ..writeln('${format.userPrefix}${sample.user}')
        ..writeln('${format.aiPrefix}${sample.ai}');
    }
  }

  int _utf8(String text) => text.isEmpty ? 0 : _encoder.encode(text).length;
}

const _encoder = Utf8Codec();