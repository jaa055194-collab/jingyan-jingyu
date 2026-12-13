import 'memory_collection_gate.dart';
import 'memory_recall_ports.dart';
import 'memory_recall_types.dart';

/// A pure query plan: whether this turn should recall, and the bounded lexical
/// query. Planning never widens authorisation: the service still derives the
/// allowed scope from the trusted request.
final class RecallPlan {
  const RecallPlan({
    required this.needRecall,
    required this.query,
    required this.tokens,
    this.skipReason,
  });

  final bool needRecall;
  final String query;
  final List<String> tokens;
  final String? skipReason;
}

/// Host-owned planning rules. Deliberately deterministic and model-free: a
/// model may ask for recall through its own purpose, but it can neither force
/// a recall over an opt-out nor widen the scope.
final class MemoryRecallPlanner {
  const MemoryRecallPlanner({required this.tokenizer});

  /// Injected by the composition root: recall never imports the index module,
  /// and query-time tokens stay identical to index-time tokens.
  final RecallTokenizer tokenizer;

  static const int maxQueryUnits = 200;
  static const int maxTokens = 24;

  /// Time/past-fact signals that justify looking for an earlier record.
  static final RegExp _memorySignal = RegExp(
    r'记得|记不记得|还记得|以前|上次|之前|那天|那年|那次|我说过|我跟你说过|'
    r'我跟你讲|我提过|我最喜欢|我的生日|纪念日|哪年|几点|多久|'
    r'remember|last time|previously|birthday',
    caseSensitive: false,
  );

  /// Greetings and comfort turns should not dredge up the past by default.
  static final RegExp _smallTalk = RegExp(
    r'^(你好|您好|嗨|哈喽|在吗|早安|早上好|午安|晚安|谢谢|多谢|辛苦了|'
    r'抱抱|亲亲|想你|没事|算了|好的|嗯+|哦+|hi|hello|thanks)[\s!！?？。.,，~～]*$',
    caseSensitive: false,
  );

  static final RegExp _mention = RegExp(r'@[^\s@]{1,64}');
  static final RegExp _hidden = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]',
  );

  /// Sanitises the caller's text into a bounded lexical query.
  static String sanitizeQuery(String raw) {
    var text = raw
        .replaceAll(_hidden, ' ')
        .replaceAll(_mention, ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (text.runes.length > maxQueryUnits) {
      text = String.fromCharCodes(text.runes.take(maxQueryUnits));
    }
    return text;
  }

  List<String> queryTokens(String query) {
    final tokens = tokenizer(query).toList();
    if (tokens.length > maxTokens) return tokens.sublist(0, maxTokens);
    return List.unmodifiable(tokens);
  }

  RecallPlan plan({
    required String currentText,
    required RecallPurpose purpose,
  }) {
    final sanitized = sanitizeQuery(currentText);
    if (memoryCollectionOptedOut(currentText)) {
      return const RecallPlan(
        needRecall: false,
        query: '',
        tokens: [],
        skipReason: 'optedOut',
      );
    }
    if (sanitized.isEmpty || sanitized.runes.length < 2) {
      return RecallPlan(
        needRecall: false,
        query: sanitized,
        tokens: const [],
        skipReason: 'notNeeded',
      );
    }
    final tokens = queryTokens(sanitized);
    if (tokens.isEmpty) {
      return RecallPlan(
        needRecall: false,
        query: sanitized,
        tokens: const [],
        skipReason: 'notNeeded',
      );
    }
    if (purpose == RecallPurpose.agentRecall) {
      return RecallPlan(needRecall: true, query: sanitized, tokens: tokens);
    }
    // Chat turns: greetings/comfort skip unless they also point at a memory.
    if (_smallTalk.hasMatch(sanitized) && !_memorySignal.hasMatch(sanitized)) {
      return RecallPlan(
        needRecall: false,
        query: sanitized,
        tokens: tokens,
        skipReason: 'notNeeded',
      );
    }
    // Default bias is to look, so a false skip is not silently preferred over
    // a bounded search; an explicit signal is still required for small talk.
    return RecallPlan(needRecall: true, query: sanitized, tokens: tokens);
  }
}
