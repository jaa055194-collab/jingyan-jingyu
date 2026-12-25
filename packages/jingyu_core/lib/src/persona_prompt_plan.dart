/// PR-2C-3 人格提示的候选化（assembled 结构化前缀与 raw-JSON 回退共用同一优先级）。
///
/// 两条读取路径必须对同一类内容给出同一优先级，否则旧卡 raw 回退会在预算紧张时
/// 静默回归成另一套装包规则：
///
/// * P0：人格 p0（身份核心/价值观/边界）与 `voice.avoid`（绝不要说的话）；
/// * P1：短期动态 P2（`personaDynamicP2Keys` 中的当前心情/能量/近期关注话题/
///   当前所在/当前动作/在场者等）——它们是本轮的当前合法事实；
/// * P2：一组最短示例对话（先保留，避免历史与低相关证据挤占全部样例空间）、
///   p1 风格、p2 非动态偏好、`voice.habits`；
/// * P3：其余示例、生活细节、主动/回不回配置。
///
/// 展示顺序保持 v2.1 §2.2 不变：引擎规则 → 人格三层 → habits/avoid → 生活/主动/
/// 回不回 → 示例对话。选择只决定保留哪些整项，绝不逐字截断。
library;

import 'dart:convert';

import 'persona_dynamic_p2.dart';
import 'persona_v2.dart';
import 'persona_v2_prompt.dart';
import 'prompt_budget.dart';

/// 人格提示候选计划：候选集合 + 把选中集合渲染成最终文本/JSON 的纯函数。
sealed class PersonaPromptPlan {
  const PersonaPromptPlan();

  List<PromptCandidate> get candidates;

  /// 选中集合里是否仍保留至少一组示例对话。
  bool samplesIncluded(Set<String> selectedIds);
}

/// 结构化前缀（引擎规则 + 人格卡 + 示例对话）。
final class AssembledPersonaPromptPlan extends PersonaPromptPlan {
  AssembledPersonaPromptPlan._(
    this._engineRules,
    this._format,
    this._sections,
    this.candidates,
    this._sampleIds,
  );

  final String _engineRules;
  final PersonaPromptFormat _format;
  final List<_PersonaSection> _sections;

  @override
  final List<PromptCandidate> candidates;
  final Set<String> _sampleIds;

  @override
  bool samplesIncluded(Set<String> selectedIds) =>
      _sampleIds.any(selectedIds.contains);

  /// 与 [PersonaPromptAssembler.assemble] 全量输出逐字节一致的渲染。
  String render(Set<String> selectedIds) {
    final buffer = StringBuffer();
    if (_format.engineHeader.isNotEmpty) {
      buffer
        ..writeln(_format.engineHeader)
        ..writeln();
    }
    buffer.writeln(_engineRules.trim());
    for (final section in _sections) {
      var any = false;
      for (final item in section.items) {
        if (selectedIds.contains(item.id)) {
          any = true;
          break;
        }
      }
      if (!any) continue;
      buffer
        ..writeln()
        ..writeln(section.header);
      for (final item in section.items) {
        if (selectedIds.contains(item.id)) buffer.writeln(item.text);
      }
    }
    return buffer.toString().trimRight();
  }
}

/// raw-JSON 回退：选中集合成一个合法 JSON 对象，绝不逐字截断 JSON 文本。
final class RawPersonaPromptPlan extends PersonaPromptPlan {
  RawPersonaPromptPlan._(
    this._p0,
    this._p1,
    this._p2,
    this._v2,
    this.candidates,
    this._sampleIds,
  );

  final Map<String, String> _p0;
  final Map<String, String> _p1;
  final Map<String, String> _p2;
  final PersonaCardV2? _v2;

  @override
  final List<PromptCandidate> candidates;
  final Set<String> _sampleIds;

  @override
  bool samplesIncluded(Set<String> selectedIds) =>
      _sampleIds.any(selectedIds.contains);

  /// 全量选中时与 `{p0, p1, p2, v2?}` 原 JSON 逐字节一致；裁剪只整项删键。
  /// 被整项裁空的 p1/p2 层不再输出空对象（未知省略，绝不编造空事实）。
  Map<String, Object?> renderJson(Set<String> selectedIds) {
    Map<String, String>? layer(Map<String, String> source, String name) {
      final chosen = <String, String>{
        for (final entry in source.entries)
          if (selectedIds.contains('raw.$name.${entry.key}'))
            entry.key: entry.value,
      };
      return chosen.isEmpty ? null : chosen;
    }

    final v2 = _v2;
    Map<String, Object?>? v2Out;
    if (v2 != null) {
      final voice = v2.voice;
      final samples = <Map<String, Object?>>[
        if (voice != null)
          for (var i = 0; i < voice.samples.length; i++)
            if (selectedIds.contains('raw.v2.voice.sample.$i'))
              voice.samples[i].toJson(),
      ];
      final habits = <String>[
        if (voice != null)
          for (var i = 0; i < voice.habits.length; i++)
            if (selectedIds.contains('raw.v2.voice.habit.$i')) voice.habits[i],
      ];
      final avoid = <String>[
        if (voice != null)
          for (var i = 0; i < voice.avoid.length; i++)
            if (selectedIds.contains('raw.v2.voice.avoid.$i')) voice.avoid[i],
      ];
      final hasVoice = samples.isNotEmpty || habits.isNotEmpty || avoid.isNotEmpty;
      final life = selectedIds.contains('raw.v2.life') ? v2.life : null;
      final proactive = selectedIds.contains('raw.v2.proactive')
          ? v2.proactive
          : null;
      final reply = selectedIds.contains('raw.v2.reply');
      if (hasVoice || life != null || proactive != null || reply) {
        v2Out = <String, Object?>{
          'version': v2.version,
          if (hasVoice)
            'voice': <String, Object?>{
              'samples': samples,
              'habits': habits,
              'avoid': avoid,
            },
          if (life != null) 'life': life.toJson(),
          if (proactive != null) 'proactive': proactive.toJson(),
          if (reply) 'reply': v2.reply.toJson(),
        };
      }
    }
    return <String, Object?>{
      'p0': layer(_p0, 'p0') ?? const <String, String>{},
      'p1': ?layer(_p1, 'p1'),
      'p2': ?layer(_p2, 'p2'),
      'v2': ?v2Out,
    };
  }
}

/// 结构化前缀候选计划。
AssembledPersonaPromptPlan buildAssembledPersonaPrompt({
  required String engineRules,
  required Map<String, String> p0,
  required Map<String, String> p1,
  required Map<String, String> p2,
  PersonaCardV2? v2,
  PersonaPromptFormat format = const PersonaPromptFormat(),
}) {
  if (engineRules.trim().isEmpty) {
    throw const FormatException('Empty engine rules');
  }
  final p0Items = <_PersonaItem>[];
  final p1Items = <_PersonaItem>[];
  final p2Items = <_PersonaItem>[];
  final p0Candidates = <PromptCandidate>[];
  final dynamicCandidates = <PromptCandidate>[];
  final p1Candidates = <PromptCandidate>[];
  final preferenceCandidates = <PromptCandidate>[];
  for (final entry in p0.entries) {
    final id = 'persona.p0.${entry.key}';
    p0Items.add(_PersonaItem(id, '- ${entry.key}：${entry.value}'));
    p0Candidates.add(
      PromptCandidate(id: id, priority: PromptPriority.p0),
    );
  }
  for (final entry in p1.entries) {
    final id = 'persona.p1.${entry.key}';
    p1Items.add(_PersonaItem(id, '- ${entry.key}：${entry.value}'));
    p1Candidates.add(PromptCandidate(id: id, priority: PromptPriority.p2));
  }
  for (final entry in p2.entries) {
    final id = 'persona.p2.${entry.key}';
    p2Items.add(_PersonaItem(id, '- ${entry.key}：${entry.value}'));
    final dynamicKey = personaDynamicP2Keys.contains(entry.key);
    (dynamicKey ? dynamicCandidates : preferenceCandidates).add(
      PromptCandidate(
        id: id,
        priority: dynamicKey ? PromptPriority.p1 : PromptPriority.p2,
      ),
    );
  }

  final voice = v2?.voice;
  final habitItems = <_PersonaItem>[];
  final habitCandidates = <PromptCandidate>[];
  if (voice != null) {
    for (var i = 0; i < voice.habits.length; i++) {
      final id = 'persona.voice.habit.$i';
      habitItems.add(_PersonaItem(id, '- ${voice.habits[i]}'));
      habitCandidates.add(PromptCandidate(id: id, priority: PromptPriority.p2));
    }
  }
  final avoidItems = <_PersonaItem>[];
  final avoidCandidates = <PromptCandidate>[];
  if (voice != null) {
    for (var i = 0; i < voice.avoid.length; i++) {
      final id = 'persona.voice.avoid.$i';
      avoidItems.add(_PersonaItem(id, '- ${voice.avoid[i]}'));
      avoidCandidates.add(PromptCandidate(id: id, priority: PromptPriority.p0));
    }
  }

  final sampleItems = <_PersonaItem>[];
  final sampleIds = <String>{};
  var reservedSample = -1;
  var reservedBytes = 1 << 62;
  if (voice != null) {
    for (var i = 0; i < voice.samples.length; i++) {
      final sample = voice.samples[i];
      final id = 'persona.voice.sample.$i';
      final text = '${format.userPrefix}${sample.user}\n'
          '${format.aiPrefix}${sample.ai}';
      sampleItems.add(_PersonaItem(id, text));
      sampleIds.add(id);
      final bytes = utf8.encode(text).length;
      if (bytes < reservedBytes) {
        reservedBytes = bytes;
        reservedSample = i;
      }
    }
  }
  final sampleCandidates = <PromptCandidate>[
    for (var i = 0; i < sampleItems.length; i++)
      PromptCandidate(
        id: sampleItems[i].id,
        priority: i == reservedSample ? PromptPriority.p2 : PromptPriority.p3,
      ),
  ];

  final lifeItems = <_PersonaItem>[];
  final lifeCandidates = <PromptCandidate>[];
  final life = v2?.life;
  if (life != null) {
    void add(String id, String text) {
      lifeItems.add(_PersonaItem(id, text));
      lifeCandidates.add(PromptCandidate(id: id, priority: PromptPriority.p3));
    }

    add('v2.life.routine', '- ${format.lifeRoutineLabel}：${life.routine}');
    if (life.hobbies.isNotEmpty) {
      add(
        'v2.life.hobbies',
        '- ${format.lifeHobbiesLabel}：'
        '${life.hobbies.map((hobby) => '${hobby.name}（${hobby.unit}）').join('、')}',
      );
    }
    if (life.places.isNotEmpty) {
      add('v2.life.places', '- ${format.lifePlacesLabel}：${life.places.join('、')}');
    }
    if (life.smallThings.isNotEmpty) {
      add(
        'v2.life.smallThings',
        '- ${format.lifeSmallThingsLabel}：${life.smallThings.join('、')}',
      );
    }
  }
  final proactiveItems = <_PersonaItem>[];
  final proactiveCandidates = <PromptCandidate>[];
  final proactive = v2?.proactive;
  if (proactive != null) {
    void add(String id, String text) {
      proactiveItems.add(_PersonaItem(id, text));
      proactiveCandidates.add(
        PromptCandidate(id: id, priority: PromptPriority.p3),
      );
    }

    add(
      'v2.proactive.closeness',
      '- ${format.proactiveClosenessLabel}：${proactive.closeness}',
    );
    if (proactive.rememberWhen.isNotEmpty) {
      add(
        'v2.proactive.rememberWhen',
        '- ${format.proactiveRememberWhenLabel}：'
        '${proactive.rememberWhen.join('；')}',
      );
    }
  }
  final replyItems = <_PersonaItem>[];
  final replyCandidates = <PromptCandidate>[];
  final reply = v2?.reply;
  if (v2 != null && reply != null) {
    void add(String id, String text) {
      replyItems.add(_PersonaItem(id, text));
      replyCandidates.add(PromptCandidate(id: id, priority: PromptPriority.p3));
    }

    add(
      'v2.reply.policy',
      '- ${format.replyPolicyLabel}：'
      '${reply.policy == ReplyPolicy.always ? format.policyAlwaysText : format.policyJudgeText}',
    );
    add(
      'v2.reply.forceAfterSkips',
      '- ${format.forceAfterSkipsLabel}：${reply.forceAfterSkips ? '是' : '否'}',
    );
  }

  final candidates = <PromptCandidate>[
    ...p0Candidates,
    ...avoidCandidates,
    ...dynamicCandidates,
    // 先给一组最短示例留机会，再装人格偏好，避免历史/证据挤占全部样例空间。
    if (reservedSample >= 0) sampleCandidates[reservedSample],
    ...p1Candidates,
    ...preferenceCandidates,
    ...habitCandidates,
    for (var i = 0; i < sampleCandidates.length; i++)
      if (i != reservedSample) sampleCandidates[i],
    ...lifeCandidates,
    ...proactiveCandidates,
    ...replyCandidates,
  ];
  return AssembledPersonaPromptPlan._(
    engineRules,
    format,
    <_PersonaSection>[
      _PersonaSection(format.personaLayerHeader, [
        ...p0Items,
        ...p1Items,
        ...p2Items,
      ]),
      if (habitItems.isNotEmpty) _PersonaSection(format.habitsHeader, habitItems),
      if (avoidItems.isNotEmpty) _PersonaSection(format.avoidHeader, avoidItems),
      if (lifeItems.isNotEmpty) _PersonaSection(format.lifeHeader, lifeItems),
      if (proactiveItems.isNotEmpty)
        _PersonaSection(format.proactiveHeader, proactiveItems),
      if (replyItems.isNotEmpty) _PersonaSection(format.replyHeader, replyItems),
      if (sampleItems.isNotEmpty)
        _PersonaSection(format.samplesHeader, sampleItems),
    ],
    candidates,
    sampleIds,
  );
}

/// raw-JSON 回退候选计划（与结构化路径同一优先级表）。
RawPersonaPromptPlan buildRawPersonaPrompt({
  required Map<String, String> p0,
  required Map<String, String> p1,
  required Map<String, String> p2,
  PersonaCardV2? v2,
}) {
  final p0Candidates = <PromptCandidate>[];
  final dynamicCandidates = <PromptCandidate>[];
  final p1Candidates = <PromptCandidate>[];
  final preferenceCandidates = <PromptCandidate>[];
  for (final entry in p0.entries) {
    p0Candidates.add(
      PromptCandidate(id: 'raw.p0.${entry.key}', priority: PromptPriority.p0),
    );
  }
  for (final entry in p1.entries) {
    p1Candidates.add(
      PromptCandidate(id: 'raw.p1.${entry.key}', priority: PromptPriority.p2),
    );
  }
  for (final entry in p2.entries) {
    final dynamicKey = personaDynamicP2Keys.contains(entry.key);
    (dynamicKey ? dynamicCandidates : preferenceCandidates).add(
      PromptCandidate(
        id: 'raw.p2.${entry.key}',
        priority: dynamicKey ? PromptPriority.p1 : PromptPriority.p2,
      ),
    );
  }
  final voice = v2?.voice;
  final avoidCandidates = <PromptCandidate>[
    if (voice != null)
      for (var i = 0; i < voice.avoid.length; i++)
        PromptCandidate(
          id: 'raw.v2.voice.avoid.$i',
          priority: PromptPriority.p0,
        ),
  ];
  final habitCandidates = <PromptCandidate>[
    if (voice != null)
      for (var i = 0; i < voice.habits.length; i++)
        PromptCandidate(
          id: 'raw.v2.voice.habit.$i',
          priority: PromptPriority.p2,
        ),
  ];
  final sampleIds = <String>{};
  var reservedSample = -1;
  var reservedBytes = 1 << 62;
  final sampleCandidates = <PromptCandidate>[];
  if (voice != null) {
    for (var i = 0; i < voice.samples.length; i++) {
      final id = 'raw.v2.voice.sample.$i';
      sampleIds.add(id);
      final bytes = utf8.encode(jsonEncode(voice.samples[i].toJson())).length;
      if (bytes < reservedBytes) {
        reservedBytes = bytes;
        reservedSample = i;
      }
      sampleCandidates.add(
        PromptCandidate(
          id: id,
          priority: i == reservedSample ? PromptPriority.p2 : PromptPriority.p3,
        ),
      );
    }
  }
  return RawPersonaPromptPlan._(
    p0,
    p1,
    p2,
    v2,
    <PromptCandidate>[
      ...p0Candidates,
      ...avoidCandidates,
      ...dynamicCandidates,
      if (reservedSample >= 0) sampleCandidates[reservedSample],
      ...p1Candidates,
      ...preferenceCandidates,
      ...habitCandidates,
      for (var i = 0; i < sampleCandidates.length; i++)
        if (i != reservedSample) sampleCandidates[i],
      if (v2?.life != null)
        const PromptCandidate(id: 'raw.v2.life', priority: PromptPriority.p3),
      if (v2?.proactive != null)
        const PromptCandidate(
          id: 'raw.v2.proactive',
          priority: PromptPriority.p3,
        ),
      if (v2 != null)
        const PromptCandidate(id: 'raw.v2.reply', priority: PromptPriority.p3),
    ],
    sampleIds,
  );
}

final class _PersonaSection {
  const _PersonaSection(this.header, this.items);
  final String header;
  final List<_PersonaItem> items;
}

final class _PersonaItem {
  const _PersonaItem(this.id, this.text);
  final String id;
  final String text;
}
