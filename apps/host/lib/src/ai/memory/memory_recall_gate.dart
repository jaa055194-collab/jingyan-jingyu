import 'memory_embedding_store.dart' show RecallSourceKind;
import 'memory_recall_types.dart';

final RegExp _timeRangeQuery = RegExp(
  r'(哪年|哪一年|什么时候|何时|多久|几天|几个月|几年|几号|上周|上个月|去年|前年|'
  r'最近|之前|那次|那年|那天|生日|纪念日|日期)',
);
final RegExp _negationQuery = RegExp(r'(不|没|别|从未|没有|不想|讨厌|不再)');
final RegExp _nicknameQuery = RegExp(r'(昵称|外号|叫我|称呼|小名|名字|叫啥|叫什么)');

/// Heuristic category from the query text only; never from model output.
RecallQueryCategory classifyRecallQuery(String text) {
  if (_timeRangeQuery.hasMatch(text)) return RecallQueryCategory.timeRange;
  if (_nicknameQuery.hasMatch(text)) return RecallQueryCategory.nickname;
  if (_negationQuery.hasMatch(text)) return RecallQueryCategory.negation;
  return RecallQueryCategory.general;
}

/// Absolute-margin gate for one semantic channel.
///
/// The input candidates carry raw cosine scores (already scoped and filtered by
/// the query). Rules, from the measured failure mode where unrelated memories
/// share the same cosine band as the true one:
///
/// * drop the whole channel when the best score is below [absoluteMin];
/// * drop the whole channel when the best two scores are closer than
///   [marginMin] — a flat cosine field means "no distinct evidence";
/// * otherwise keep the single best candidate. The gate is deliberately
///   conservative: lexical channels keep their wider candidate lists.
List<RecallCandidate> gateSemanticChannel(
  List<RecallCandidate> candidates, {
  required double absoluteMin,
  required double marginMin,
}) {
  if (candidates.isEmpty) return const <RecallCandidate>[];
  final sorted = [...candidates]
    ..sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore != 0 ? byScore : a.id.compareTo(b.id);
    });
  final top = sorted.first;
  if (top.score < absoluteMin) return const <RecallCandidate>[];
  if (marginMin > 0 && sorted.length >= 2) {
    final gap = top.score - sorted[1].score;
    if (gap < marginMin) return const <RecallCandidate>[];
  }
  return <RecallCandidate>[top];
}

/// A semantic-only evidence id is supported when the lexical channels also
/// found the same source, or when the raw reranker logit clears its calibrated
/// absolute floor. Nothing here uses candidate-set z-scores.
bool semanticEvidenceSupported({
  required RecallSourceKind kind,
  required String id,
  required Set<String> lexicalSupport,
  required double? rawLogit,
  required double? logitMin,
}) {
  if (lexicalSupport.contains('${kind.name}:$id')) return true;
  if (rawLogit == null || logitMin == null) return false;
  return rawLogit >= logitMin;
}
