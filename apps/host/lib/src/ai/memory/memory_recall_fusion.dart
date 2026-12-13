import 'dart:convert';
import 'dart:math' as math;

import 'memory_embedding_store.dart' show RecallSourceKind;
import 'memory_recall_types.dart';

/// Reciprocal-rank fusion inputs are already ordered best-first per channel.
/// Rank-based fusion keeps a weak-ish lexical hit comparable to a semantic one
/// without pretending their raw scores share a scale.
final class FusedCandidate {
  const FusedCandidate({
    required this.kind,
    required this.id,
    required this.rrf,
    required this.channels,
  });

  final RecallSourceKind kind;
  final String id;
  final double rrf;
  final List<String> channels;
}

List<FusedCandidate> fuseRrf(
  Map<String, List<RecallCandidate>> channelsByChannel, {
  int k = 60,
  Map<String, double> weights = const <String, double>{},
}) {
  if (k < 1) throw ArgumentError.value(k, 'k', 'must be positive');
  final scores = <String, double>{};
  final kinds = <String, RecallSourceKind>{};
  final ids = <String, String>{};
  final hitChannels = <String, List<String>>{};
  for (final entry in channelsByChannel.entries) {
    final channel = entry.key;
    final weight = weights[channel] ?? 1.0;
    final ranked = entry.value;
    for (var index = 0; index < ranked.length; index++) {
      final candidate = ranked[index];
      final key = '${candidate.kind.name}:${candidate.id}';
      scores[key] = (scores[key] ?? 0) + weight / (k + index + 1);
      kinds[key] = candidate.kind;
      ids[key] = candidate.id;
      (hitChannels[key] ??= <String>[]).add(channel);
    }
  }
  final fused = <FusedCandidate>[
    for (final key in scores.keys)
      FusedCandidate(
        kind: kinds[key]!,
        id: ids[key]!,
        rrf: scores[key]!,
        channels: List.unmodifiable(hitChannels[key]!),
      ),
  ]..sort((a, b) {
      final byScore = b.rrf.compareTo(a.rrf);
      if (byScore != 0) return byScore;
      final byKind = a.kind.index.compareTo(b.kind.index);
      return byKind != 0 ? byKind : a.id.compareTo(b.id);
    });
  return fused;
}

/// Blends cosine and rerank logits the same way the bundled Kurolace runtime
/// does: z-score inside the candidate set, then 0.4 cosine + 0.6 rerank. The
/// result is a relative ordering score, not a probability.
List<double> blendRerankScores(
  List<double> cosine,
  List<double> rerankLogits,
) {
  if (cosine.length != rerankLogits.length || cosine.isEmpty) {
    throw ArgumentError('cosine and rerank scores must be parallel and non-empty');
  }
  final cosineZ = _zScores(cosine);
  final rerankZ = _zScores(rerankLogits);
  return <double>[
    for (var i = 0; i < cosine.length; i++) 0.4 * cosineZ[i] + 0.6 * rerankZ[i],
  ];
}

List<double> _zScores(List<double> values) {
  final mean = values.reduce((a, b) => a + b) / values.length;
  var variance = 0.0;
  for (final value in values) {
    variance += (value - mean) * (value - mean);
  }
  final deviation = math.sqrt(variance / values.length);
  if (deviation <= 0 || !deviation.isFinite) {
    return List<double>.filled(values.length, 0);
  }
  return <double>[for (final value in values) (value - mean) / deviation];
}

final class BudgetPacking {
  const BudgetPacking({required this.selected, required this.omitted});

  final List<RecallEvidence> selected;
  final List<RecallOmission> omitted;
}

/// Packs whole evidence items in rank order under the count and byte budget.
/// Never truncates a body: an item that does not fit is omitted whole.
BudgetPacking packEvidenceBudget(
  List<RecallEvidence> ranked, {
  required RecallLimits limits,
}) {
  final selected = <RecallEvidence>[];
  final omitted = <RecallOmission>[];
  var memories = 0;
  var messages = 0;
  var bytes = 0;
  for (final evidence in ranked) {
    final itemBytes = _evidenceBytes(evidence);
    final overCount = evidence.kind == RecallSourceKind.memory
        ? memories >= limits.maxSelectedMemories
        : messages >= limits.maxSelectedMessages;
    if (overCount || bytes + itemBytes > limits.maxEvidenceBytes) {
      omitted.add(
        RecallOmission(
          kind: evidence.kind,
          id: evidence.id,
          reason: overCount ? 'count' : 'budget',
        ),
      );
      continue;
    }
    selected.add(evidence);
    bytes += itemBytes;
    if (evidence.kind == RecallSourceKind.memory) {
      memories++;
    } else {
      messages++;
    }
  }
  return BudgetPacking(
    selected: List.unmodifiable(selected),
    omitted: List.unmodifiable(omitted),
  );
}

int _evidenceBytes(RecallEvidence evidence) {
  var bytes = utf8.encode(evidence.text).length;
  for (final quote in evidence.quotes) {
    bytes += utf8.encode(quote.text).length;
  }
  return bytes;
}
