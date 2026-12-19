/// Provider embedding 的语义排序器（M05 `embedding` → M06 记忆检索消费）。
///
/// 纯排序逻辑：向量由注入的 [EmbedTexts] 回调提供（composition 负责按
/// owner/AI 解析绑定、凭据与出站安全），本文件不 import 其它 host 模块。
/// 任何失败抛 [StateError]；上层 `OwnerSemanticMemory` 捕获后保持原有的
/// “最新优先”行为，绝不因为排序不可用而阻断回复。
library;

import 'dart:math' as math;

import 'package:jingyu_core/jingyu_core.dart';

/// 可信嵌入回调：owner/AI 来自调用上下文，返回与 [texts] 等长的向量列表。
typedef EmbedTexts =
    Future<Result<List<List<double>>>> Function({
      required String owner,
      required AiId ai,
      required List<String> texts,
    });

/// Task-aware embedding callback for T4 usage metering. The trusted task and
/// attempt ids come from host context; they are passed through to the metered
/// provider call and never derived from message text.
typedef EmbedTextsWithTask =
    Future<Result<List<List<double>>>> Function({
      required String owner,
      required AiId ai,
      required List<String> texts,
      String? taskId,
      String? requestId,
    });

/// 按余弦相似度对候选排序。返回候选下标（最相关在前）。
final class EmbeddingMemoryRanker {
  EmbeddingMemoryRanker({
    required this.embedTexts,
    this.embedTextsWithTask,
    this.maxCandidates = 64,
  }) : assert(maxCandidates > 0);

  final EmbedTexts embedTexts;

  /// Optional metered sibling; when present it is used instead of [embedTexts]
  /// so the provider attempt receives its trusted task/attempt ids.
  final EmbedTextsWithTask? embedTextsWithTask;

  /// 单次参与排序的候选上限；其余候选由上层按原顺序追加。
  final int maxCandidates;

  Future<List<int>> rank(
    String owner,
    AiId ai,
    String query,
    List<String> candidates, {
    String? taskId,
    String? requestId,
  }) async {
    if (query.trim().isEmpty || candidates.isEmpty) {
      throw StateError('embedding unavailable');
    }
    final bounded = candidates.length > maxCandidates
        ? candidates.sublist(0, maxCandidates)
        : List<String>.of(candidates);
    final texts = <String>[query, ...bounded];
    final withTask = embedTextsWithTask;
    final embedded = withTask != null
        ? await withTask(
            owner: owner,
            ai: ai,
            texts: texts,
            taskId: taskId,
            requestId: requestId,
          )
        : await embedTexts(owner: owner, ai: ai, texts: texts);
    if (embedded.isErr) throw StateError('embedding unavailable');
    final vectors = embedded.value;
    if (vectors.length != bounded.length + 1) {
      throw StateError('embedding unavailable');
    }
    final dimension = vectors.first.length;
    if (dimension == 0) throw StateError('embedding unavailable');
    final normalized = <List<double>>[];
    for (final vector in vectors) {
      if (vector.length != dimension ||
          vector.any((value) => !value.isFinite)) {
        throw StateError('embedding unavailable');
      }
      final lengthSquared = vector.fold<double>(
        0,
        (sum, value) => sum + value * value,
      );
      if (lengthSquared <= 0) throw StateError('embedding unavailable');
      final length = _sqrt(lengthSquared);
      normalized.add(<double>[for (final value in vector) value / length]);
    }
    final queryVector = normalized.first;
    final scores = <double>[
      for (var index = 1; index < normalized.length; index++)
        _dot(queryVector, normalized[index]),
    ];
    final order =
        <int>[for (var index = 0; index < scores.length; index++) index]
          ..sort((a, b) {
            final byScore = scores[b].compareTo(scores[a]);
            return byScore != 0 ? byScore : a.compareTo(b);
          });
    return order;
  }

  static double _dot(List<double> a, List<double> b) {
    var sum = 0.0;
    for (var i = 0; i < a.length; i++) {
      sum += a[i] * b[i];
    }
    return sum;
  }

  static double _sqrt(double value) => math.sqrt(value);
}
