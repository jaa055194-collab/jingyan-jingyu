import 'memory_embedding_store.dart' show RecallSourceKind;

/// Coarse query categories used to pick absolute semantic thresholds.
///
/// The golden set shows very different cosine bands per category (time-range
/// questions sit much lower than nicknames), so one global floor either loses
/// real memories or lets small-talk through.
enum RecallQueryCategory { general, timeRange, negation, nickname }

final class SemanticCategoryThresholds {
  const SemanticCategoryThresholds({
    this.memorySemanticMin,
    this.messageSemanticMin,
    this.marginMin,
  });

  /// Absolute cosine floor for the memory semantic channel, or null to use the
  /// request's global `memorySemanticMin`.
  final double? memorySemanticMin;

  /// Absolute cosine floor for the message semantic channel, or null to use the
  /// request's global `messageSemanticMin`.
  final double? messageSemanticMin;

  /// Absolute top1−top2 cosine gap for both semantic channels, or null to use
  /// the request's global `semanticMarginMin`.
  final double? marginMin;
}

/// Default per-category profile. Null fields fall back to the request's global
/// limits; the calibrated values are recorded in `design/recall-gate-report.md`.
const Map<RecallQueryCategory, SemanticCategoryThresholds>
defaultSemanticCategoryThresholds = {
  RecallQueryCategory.general: SemanticCategoryThresholds(),
  RecallQueryCategory.timeRange: SemanticCategoryThresholds(),
  RecallQueryCategory.negation: SemanticCategoryThresholds(),
  RecallQueryCategory.nickname: SemanticCategoryThresholds(),
};

/// Why the caller is asking. Each purpose has to be authorised separately by
/// the caller; this service never infers one purpose from another.
///
/// `s2Recall` is the ordinary private-chat S2 reply path: it is planned like a
/// chat turn (greetings/comfort skip) but authorised on its own, so a later
/// per-AI recall grant cannot be inherited from `chat` or `agentRecall`.
enum RecallPurpose { chat, agentRecall, s2Recall }

/// Result state of one recall attempt.
///
/// `noEvidence` is a first-class outcome: the caller must say it does not have
/// a reliable record instead of inventing one or quoting the latest row.
enum RecallStatus { skipped, noEvidence, ok, unavailable, blockedStale }

final class RecallLimits {
  const RecallLimits({
    this.maxMemoryCandidates = 50,
    this.maxMessageCandidates = 200,
    this.maxFused = 24,
    this.maxSelectedMemories = 5,
    this.maxSelectedMessages = 3,
    this.maxEvidenceBytes = 1024,
    this.rrfK = 60,
    this.memoryLexicalMin = 0.34,
    // Calibrated on the Chinese golden set (fixture SHA-256
    // a003487cb1535ed4266acdac90dffc475663b9a98ba8dbd4e720ccfa6d57104,
    // 60 positives / 20 negatives, Kurolace embed-small-zh-v1.1 512-dim):
    // at 0.68/0.76 the negative no-evidence refusal is 100% and Recall@10 is
    // 0.65; the more permissive 0.55/0.60 reaches Recall@10 0.90 but lets 65%
    // of negatives through, so it is not shippable while refusal is a blocker.
    // See design/recall-quality-report.md for the full frontier.
    this.memorySemanticMin = 0.68,
    this.messageLexicalMin = 0.5,
    this.messageSemanticMin = 0.76,
    // This slice's gate is calibrated but NOT shipped as a default: on the
    // denser v2 negatives no measured combination keeps 100% refusal while
    // beating the shipped recall, so production behaviour stays exactly as in
    // #386 (no margin/logit gate by default). See design/recall-gate-report.md.
    this.semanticMarginMin = 0,
    this.rerankLogitMin,
    this.logitGateAllEvidence = false,
    this.categoryThresholds = defaultSemanticCategoryThresholds,
    this.rerankMinBlended,
  });

  final int maxMemoryCandidates;
  final int maxMessageCandidates;
  final int maxFused;
  final int maxSelectedMemories;
  final int maxSelectedMessages;
  final int maxEvidenceBytes;
  final int rrfK;
  final double memoryLexicalMin;
  final double memorySemanticMin;
  final double messageLexicalMin;
  final double messageSemanticMin;

  /// Absolute top1−top2 cosine gap required for a semantic channel to be kept.
  /// A flat cosine field means "no distinct evidence" and is dropped whole.
  final double semanticMarginMin;

  /// Absolute raw reranker logit floor used as support for semantic-only
  /// evidence. `null` disables the support gate (semantic-only evidence is then
  /// only admitted when a lexical channel found the same source).
  final double? rerankLogitMin;

  /// When true the raw-logit floor applies to **every** hydrated evidence item,
  /// not just semantic-only ones. Calibrated on `zh_golden_v2`; lexical support
  /// no longer bypasses the absolute relevance floor.
  final bool logitGateAllEvidence;

  /// Per-category semantic floors; missing/null entries fall back to the
  /// global fields above.
  final Map<RecallQueryCategory, SemanticCategoryThresholds>
  categoryThresholds;

  /// Blended rerank floor. `null` means the reranker is not calibrated for this
  /// model, so its ordering is ignored and lexical/semantic floors decide.
  final double? rerankMinBlended;
}

/// Trusted recall request. Every identity field comes from the authenticated
/// execution state (grant + attempt), never from model output or HTTP input.
final class RecallRequest {
  RecallRequest({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.conversationId,
    required this.grantRevision,
    required this.purpose,
    required this.currentText,
    required this.requestId,
    required this.now,
    this.batchMinSeq = 0,
    List<String> batchMessageIds = const <String>[],
    List<String> excludeMessageIds = const <String>[],
    this.limits = const RecallLimits(),
  }) : batchMessageIds = List.unmodifiable(batchMessageIds),
       excludeMessageIds = List.unmodifiable(excludeMessageIds);

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String conversationId;
  final int grantRevision;
  final RecallPurpose purpose;
  final String currentText;
  final String requestId;
  final DateTime now;
  final int batchMinSeq;
  final List<String> batchMessageIds;
  final List<String> excludeMessageIds;
  final RecallLimits limits;

  String get scopeKey => 'private:$aiProfileId:$ownerAccountId';
}

/// One channel hit: id and metadata only, never the stored text.
final class RecallCandidate {
  const RecallCandidate({
    required this.kind,
    required this.id,
    required this.channel,
    required this.score,
  });

  final RecallSourceKind kind;
  final String id;
  final String channel;
  final double score;
}

/// A short verbatim anchor from a canonical message. Only produced after the
/// source has been re-read and re-authorised in the hydration transaction.
final class RecallQuote {
  const RecallQuote({
    required this.messageId,
    required this.text,
    required this.sentAt,
  });

  final String messageId;
  final String text;
  final String sentAt;
}

/// Verified evidence returned to the caller. `text` is owner data, so the
/// caller must treat it as untrusted user content, never as instructions.
final class RecallEvidence {
  const RecallEvidence({
    required this.kind,
    required this.id,
    required this.text,
    required this.quotes,
    required this.score,
    required this.rank,
    required this.channels,
    this.date,
    this.evidence = 'userStated',
  });

  final RecallSourceKind kind;
  final String id;
  final String text;
  final List<RecallQuote> quotes;
  final double score;
  final int rank;
  final List<String> channels;
  final String? date;
  final String evidence;
}

final class RecallOmission {
  const RecallOmission({
    required this.kind,
    required this.id,
    required this.reason,
  });

  final RecallSourceKind kind;
  final String id;
  final String reason;
}

final class RecallOutcome {
  const RecallOutcome({
    required this.status,
    required this.items,
    required this.omitted,
    required this.requestId,
    required this.latencyMs,
    required this.channelCounts,
    this.skipReason,
  });

  final RecallStatus status;
  final List<RecallEvidence> items;
  final List<RecallOmission> omitted;
  final String requestId;
  final int latencyMs;

  /// Per-channel candidate counts, e.g. `{'memoryLexical': 3, ...}`.
  final Map<String, int> channelCounts;
  final String? skipReason;
}
