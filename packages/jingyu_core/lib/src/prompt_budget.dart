/// PR-2C-3 统一提示预算装包器（共享、纯函数，不依赖宿主/Flutter）。
///
/// 一个请求的真实预算是 **最终拼接结果的 UTF-8 字节**，不是字符数、token 估计或
/// 某个上游分段的独立上限。因此这里同时量两个口径：
///
/// * [PromptBudgetLimits.maxInputBytes]：所有消息 content 的 UTF-8 字节总和
///   （标题、分隔符都已含在 content 里）；
/// * [PromptBudgetLimits.maxEncodedRequestBytes]：完整 OpenAI 兼容 JSON 请求的
///   UTF-8 字节（引号、换行、反斜杠的转义开销也算）。
///
/// 装包按优先级整项取舍：P0 必须完整；P1/P2/P3 逐项尝试，放得下才保留，放不下
/// 整项丢弃，绝不逐字截断、绝不为挤下内容而破坏 JSON。P0 本身就超限时返回
/// [PromptOverBudget]，调用方必须明确报输入超限并且**零模型调用**。
///
/// 选择顺序与展示顺序解耦：候选列表给出考虑顺序（同优先级内按列表顺序），
/// [render] 负责把选中集合渲染成最终有序的 turns。同一组输入永远得到同一结果，
/// 与候选文本中的私密内容无关的排序规则不会泄漏私密差异。
library;

import 'dart:convert';

/// 提示内容优先级（GPT PR-2C-3 表）。
enum PromptPriority {
  /// P0：用户原话、必要规则、身份核心、边界、本轮硬约束。必须完整保留。
  p0,

  /// P1：本轮任务的直接依据、当前合法事实、相关未完成事项。
  p1,

  /// P2：召回证据、人格偏好、一组短样例、相关历史。整项取舍。
  p2,

  /// P3：无关生活细节、重复说明、额外样例。优先移除。
  p3,
}

/// 一个可选的装包候选。P0 候选总是被强制选中，其余按优先级尝试。
final class PromptCandidate {
  const PromptCandidate({required this.id, required this.priority});

  /// 在一份装包计划内唯一且稳定的标识。
  final String id;
  final PromptPriority priority;
}

/// 最终模型消息的一条 turn（只含 role/content，与宿主 ChatTurn 结构对齐）。
final class PromptTurn {
  const PromptTurn({required this.role, required this.content});

  final String role;
  final String content;
}

/// 预算口径。[maxEncodedRequestBytes] 为 null 时只量输入字节。
final class PromptBudgetLimits {
  const PromptBudgetLimits({
    required this.maxInputBytes,
    this.maxEncodedRequestBytes,
    this.model = '',
    this.maxTokens = 0,
  });

  final int maxInputBytes;
  final int? maxEncodedRequestBytes;

  /// 计算编码请求字节时使用的固定字段（与宿主请求投影一致）。
  final String model;
  final int maxTokens;
}

/// 超限原因。
enum PromptOverlimitReason {
  /// 所有 content 的 UTF-8 字节总和超限。
  inputBytes,

  /// 完整 JSON 请求的 UTF-8 字节超限（含转义开销）。
  encodedRequestBytes,
}

/// P0 本身已无法装入预算：这是输入超限，不是可降级修复的问题。
final class PromptOverlimit {
  const PromptOverlimit({
    required this.reason,
    required this.requiredInputBytes,
    required this.requiredEncodedRequestBytes,
    required this.limits,
  });

  final PromptOverlimitReason reason;
  final int requiredInputBytes;

  /// 未配置编码上限时为 0。
  final int requiredEncodedRequestBytes;
  final PromptBudgetLimits limits;

  Map<String, Object?> toDetails() => <String, Object?>{
    'reason': 'prompt_input_over_limit',
    'cause': reason.name,
    'requiredInputBytes': requiredInputBytes,
    'maxInputBytes': limits.maxInputBytes,
    if (limits.maxEncodedRequestBytes != null)
      'requiredEncodedRequestBytes': requiredEncodedRequestBytes,
    if (limits.maxEncodedRequestBytes != null)
      'maxEncodedRequestBytes': limits.maxEncodedRequestBytes,
  };
}

/// 装包成功：最终 turns、选中/丢弃集合与两种口径的真实字节。
final class PromptPacking {
  PromptPacking({
    required this.turns,
    required Set<String> selectedIds,
    required List<String> droppedIds,
    required this.inputBytes,
    required this.encodedRequestBytes,
  }) : selectedIds = Set<String>.unmodifiable(selectedIds),
       droppedIds = List<String>.unmodifiable(droppedIds);

  final List<PromptTurn> turns;
  final Set<String> selectedIds;

  /// 按考虑顺序被整项丢弃的候选（不含从未提供的项）。
  final List<String> droppedIds;
  final int inputBytes;

  /// 未配置编码上限时为 0。
  final int encodedRequestBytes;
}

sealed class PromptPackResult {
  const PromptPackResult();
}

final class PromptPacked extends PromptPackResult {
  const PromptPacked(this.packing);
  final PromptPacking packing;
}

final class PromptOverBudget extends PromptPackResult {
  const PromptOverBudget(this.overlimit);
  final PromptOverlimit overlimit;
}

/// P0 超限的显式异常（纯函数 API 用；宿主通常把它转成带原因的错误返回）。
final class PromptBudgetExceeded implements Exception {
  const PromptBudgetExceeded({
    required this.requiredBytes,
    required this.maxBytes,
  });

  final int requiredBytes;
  final int maxBytes;

  @override
  String toString() =>
      'PromptBudgetExceeded: required $requiredBytes UTF-8 bytes > '
      'budget $maxBytes';
}

/// 所有 content 的 UTF-8 字节总和。
int promptInputBytes(List<PromptTurn> turns) => turns.fold<int>(
  0,
  (sum, turn) => sum + utf8.encode(turn.content).length,
);

/// 完整 OpenAI 兼容请求体的 UTF-8 字节（与宿主请求投影逐字段一致）。
///
/// `stream`/`max_tokens` 由可信宿主固定；`stream_options` 属于适配器，不在此处。
int encodedChatRequestBytes({
  required String model,
  required List<PromptTurn> turns,
  required int maxTokens,
}) {
  final payload = jsonEncode(<String, Object?>{
    'model': model,
    'messages': <Map<String, Object?>>[
      for (final turn in turns) {'role': turn.role, 'content': turn.content},
    ],
    'stream': false,
    'max_tokens': maxTokens,
  });
  return utf8.encode(payload).length;
}

/// 统一装包。
///
/// 先用 P0 集合渲染；若 P0 已超限返回 [PromptOverBudget]。随后按 P1→P2→P3
/// 顺序逐项尝试：加入后能同时满足两种口径就保留，否则整项丢弃并继续尝试下一项
/// （低优先级项也可能在有空位时被保留，绝不截断文本）。
PromptPackResult packPromptBudget({
  required List<PromptCandidate> candidates,
  required List<PromptTurn> Function(Set<String> selectedIds) render,
  required PromptBudgetLimits limits,
}) {
  if (limits.maxInputBytes <= 0) {
    throw ArgumentError.value(
      limits.maxInputBytes,
      'maxInputBytes',
      'must be positive',
    );
  }
  final seen = <String>{};
  for (final candidate in candidates) {
    if (!seen.add(candidate.id)) {
      throw ArgumentError('Duplicate prompt candidate id: ${candidate.id}');
    }
  }
  final selected = <String>{
    for (final candidate in candidates)
      if (candidate.priority == PromptPriority.p0) candidate.id,
  };
  var turns = render(selected);
  var cost = _measure(turns, limits);
  final reason = _overflow(cost, limits);
  if (reason != null) {
    return PromptOverBudget(
      PromptOverlimit(
        reason: reason,
        requiredInputBytes: cost.input,
        requiredEncodedRequestBytes: cost.encoded,
        limits: limits,
      ),
    );
  }
  final dropped = <String>[];
  for (final priority in const [
    PromptPriority.p1,
    PromptPriority.p2,
    PromptPriority.p3,
  ]) {
    for (final candidate in candidates) {
      if (candidate.priority != priority) continue;
      selected.add(candidate.id);
      final trialTurns = render(selected);
      final trialCost = _measure(trialTurns, limits);
      if (_overflow(trialCost, limits) == null) {
        turns = trialTurns;
        cost = trialCost;
      } else {
        selected.remove(candidate.id);
        dropped.add(candidate.id);
      }
    }
  }
  return PromptPacked(
    PromptPacking(
      turns: turns,
      selectedIds: selected,
      droppedIds: dropped,
      inputBytes: cost.input,
      encodedRequestBytes: cost.encoded,
    ),
  );
}

final class _Cost {
  const _Cost(this.input, this.encoded);
  final int input;
  final int encoded;
}

_Cost _measure(List<PromptTurn> turns, PromptBudgetLimits limits) => _Cost(
  promptInputBytes(turns),
  limits.maxEncodedRequestBytes == null
      ? 0
      : encodedChatRequestBytes(
          model: limits.model,
          turns: turns,
          maxTokens: limits.maxTokens,
        ),
);

PromptOverlimitReason? _overflow(_Cost cost, PromptBudgetLimits limits) {
  if (cost.input > limits.maxInputBytes) {
    return PromptOverlimitReason.inputBytes;
  }
  final encodedLimit = limits.maxEncodedRequestBytes;
  if (encodedLimit != null && cost.encoded > encodedLimit) {
    return PromptOverlimitReason.encodedRequestBytes;
  }
  return null;
}
