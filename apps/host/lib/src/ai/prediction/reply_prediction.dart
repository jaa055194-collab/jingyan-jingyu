import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../models/model_gateway.dart';
import '../../models/model_runtime.dart';
import '../../models/openai_chat_adapter.dart';

/// 回复长度建议。
enum ReplyLength { short, medium, long }

/// 预判条子（v2.1 §4：多出 `should_reply` / `why_not`）。
///
/// 条子只是参谋：judge 模式下决定回不回，always 模式下只影响语气/长度/检索。
/// 解析失败的条子一律当作“没有条子”，由调用方 fail-open 直接回。
final class ReplyPrediction {
  const ReplyPrediction({
    required this.shouldReply,
    this.whyNot,
    this.waitMore = false,
    this.replyLength = ReplyLength.medium,
    this.mood,
    this.joke = false,
    this.memeTerms = const <String>[],
    this.needRecall = false,
    this.recallQuery,
    this.aboutHer = false,
    this.topic,
  });

  final bool shouldReply;
  final String? whyNot;
  final bool waitMore;
  final ReplyLength replyLength;
  final String? mood;
  final bool joke;
  final List<String> memeTerms;
  final bool needRecall;
  final String? recallQuery;
  final bool aboutHer;
  final String? topic;

  /// 条子作为“每轮变化块”注入主模型时的 JSON（内容不可信，宿主按 untrusted 段处理）。
  Map<String, Object?> toJson() => {
    'should_reply': shouldReply,
    if (whyNot != null) 'why_not': whyNot,
    'wait_more': waitMore,
    'reply_len': replyLength.name,
    if (mood != null) 'mood': mood,
    'joke': joke,
    if (memeTerms.isNotEmpty) 'meme_terms': memeTerms,
    'need_recall': needRecall,
    if (recallQuery != null) 'recall_query': recallQuery,
    'about_her': aboutHer,
    if (topic != null) 'topic': topic,
  };

  /// 注入提示的完整 untrusted 段 JSON 字符串。
  String toSlipJson() =>
      jsonEncode({'kind': 'untrusted_prediction_slip', 'slip': toJson()});
}

/// 严格的条子 JSON 解析。非 JSON、未知字段、类型不符、超长或缺少
/// `should_reply` 都返回 null（fail-open 的“无条子”）。
final class ReplyPredictionParser {
  const ReplyPredictionParser();

  /// 解析上限：预判输出应远小于此；超长直接当无条子。
  static const int maxOutputBytes = 4096;

  static const Set<String> _fields = {
    'should_reply',
    'why_not',
    'wait_more',
    'reply_len',
    'mood',
    'joke',
    'meme_terms',
    'need_recall',
    'recall_query',
    'about_her',
    'topic',
  };

  ReplyPrediction? parse(String? output) {
    if (output == null) return null;
    final trimmed = output.trim();
    if (trimmed.isEmpty || utf8.encode(trimmed).length > maxOutputBytes) {
      return null;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    if (decoded.keys.any((key) => !_fields.contains(key))) return null;
    final shouldReply = decoded['should_reply'];
    if (shouldReply is! bool) return null;

    final whyNot = _optionalText(decoded['why_not']);
    final waitMore = _optionalBool(decoded['wait_more']);
    final replyLength = _replyLength(decoded['reply_len']);
    final mood = _optionalText(decoded['mood']);
    final joke = _optionalBool(decoded['joke']);
    final memeTerms = _textList(decoded['meme_terms']);
    final needRecall = _optionalBool(decoded['need_recall']);
    final recallQuery = _optionalText(decoded['recall_query']);
    final aboutHer = _optionalBool(decoded['about_her']);
    final topic = _optionalText(decoded['topic']);
    if (whyNot == _invalid ||
        waitMore == null ||
        replyLength == null ||
        mood == _invalid ||
        joke == null ||
        memeTerms == null ||
        needRecall == null ||
        recallQuery == _invalid ||
        aboutHer == null ||
        topic == _invalid) {
      return null;
    }
    return ReplyPrediction(
      shouldReply: shouldReply,
      whyNot: whyNot as String?,
      waitMore: waitMore,
      replyLength: replyLength,
      mood: mood as String?,
      joke: joke,
      memeTerms: memeTerms,
      needRecall: needRecall,
      recallQuery: recallQuery as String?,
      aboutHer: aboutHer,
      topic: topic as String?,
    );
  }

  static const Object _invalid = Object();

  Object? _optionalText(Object? value) {
    if (value == null) return null;
    if (value is! String) return _invalid;
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.runes.length > PersonaV2Limits.maxFieldCodePoints) {
      return _invalid;
    }
    if (RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(trimmed)) return _invalid;
    return trimmed;
  }

  bool? _optionalBool(Object? value) {
    if (value == null) return false;
    if (value is! bool) return null;
    return value;
  }

  ReplyLength? _replyLength(Object? value) {
    if (value == null) return ReplyLength.medium;
    if (value == 'short') return ReplyLength.short;
    if (value == 'medium') return ReplyLength.medium;
    if (value == 'long') return ReplyLength.long;
    return null;
  }

  List<String>? _textList(Object? value) {
    if (value == null) return const <String>[];
    if (value is! List) return null;
    if (value.length > 12) return null;
    final result = <String>[];
    for (final item in value) {
      if (item is! String) return null;
      final trimmed = item.trim();
      if (trimmed.isEmpty) continue;
      if (trimmed.runes.length > 100 ||
          RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(trimmed)) {
        return null;
      }
      result.add(trimmed);
    }
    return List<String>.unmodifiable(result);
  }
}

/// 预判请求提示。DeepSeek JSON 输出要求提示里出现 json 字样并给出样例，
/// 且 max_tokens 要留够，否则 JSON 会被截断。
final class ReplyPredictionPrompt {
  const ReplyPredictionPrompt();

  /// 预判系统提示：只要 json，不写回复。
  static const String systemPrompt = '''
你是鲸言鲸语的预判器，只判断“这一句该怎么接”，绝不写回复。
只输出一个 json 对象，不要输出 markdown、解释或任何其它文字。
json 必须包含 should_reply（布尔），其余字段可选：
{
  "should_reply": true,
  "why_not": "不回的一句理由",
  "wait_more": false,
  "reply_len": "short",
  "mood": "开心",
  "joke": false,
  "meme_terms": ["梗词"],
  "need_recall": false,
  "recall_query": "检索词",
  "about_her": false,
  "topic": "话题"
}
判断要点：纯表情/刷屏/明显不想接话时 should_reply=false 并给 why_not；
对方像没说完（半句话、刚说“然后”）时 wait_more=true；
玩梗时 joke=true 并给 meme_terms；提到以前的事时 need_recall=true；
问她在干嘛/今天怎么样时 about_her=true。只输出 json。''';

  /// 用户侧输入：最近对话 + 当前消息。
  String input({required String text, List<String> recentLines = const []}) {
    final buffer = StringBuffer();
    if (recentLines.isNotEmpty) {
      buffer
        ..writeln('最近对话：')
        ..writeln(recentLines.join('\n'))
        ..writeln();
    }
    buffer
      ..writeln('当前消息：')
      ..writeln(text);
    return buffer.toString();
  }

  /// 组装完整 turns（system + user）。
  List<ChatTurn> turns({required String text, List<String> recentLines = const []}) =>
      List<ChatTurn>.unmodifiable([
        const ChatTurn(role: 'system', content: systemPrompt),
        ChatTurn(
          role: 'user',
          content: input(text: text, recentLines: recentLines),
        ),
      ]);
}

/// 预判端口：宿主观察者只依赖这个接口，测试可完全离线替换。
abstract interface class ReplyPredictionSource {
  Future<ReplyPrediction?> predict({
    required String ownerId,
    required AiId ai,
    required String conversationId,
    required String requestId,
    required String text,
    List<String> recentLines = const [],
  });
}

/// 可注入的 chatFast 调用口（生产用 ModelRuntime；测试可离线替换）。
typedef PredictionChatInvoker =
    Future<Result<ChatCompletion>> Function({
      required String requestId,
      required List<ChatTurn> turns,
      required int maxTokens,
    });

/// 走 chatFast 绑定的预判实现。
///
/// - 层：`BudgetLayer.b1FastBrain`（供应商/JSON/非思考/超时绑定参数由模型插座管）；
/// - 1.5 秒超时；runtime 为 null、绑定缺失、预算不足、JSON 空/坏、任何异常都
///   返回 null（fail-open：没有条子就直回）。
/// - 本服务不发消息、不写记忆、不决定“不回”；只产参谋条子。
final class ChatFastReplyPrediction implements ReplyPredictionSource {
  ChatFastReplyPrediction({
    required this.runtime,
    this.invoker,
    this.timeout = const Duration(milliseconds: 1500),
    this.maxTokens = 200,
    this.parser = const ReplyPredictionParser(),
    this.prompt = const ReplyPredictionPrompt(),
  });

  final ModelRuntime? runtime;
  final PredictionChatInvoker? invoker;
  final Duration timeout;
  final int maxTokens;
  final ReplyPredictionParser parser;
  final ReplyPredictionPrompt prompt;

  @override
  Future<ReplyPrediction?> predict({
    required String ownerId,
    required AiId ai,
    required String conversationId,
    required String requestId,
    required String text,
    List<String> recentLines = const [],
  }) async {
    final active = runtime;
    if ((active == null && invoker == null) ||
        timeout <= Duration.zero ||
        maxTokens <= 0) {
      return null;
    }
    try {
      final turns = prompt.turns(text: text, recentLines: recentLines);
      final Future<Result<ChatCompletion>> flight;
      final custom = invoker;
      if (custom != null) {
        // Normalize the runtime generic so Future.timeout's callback type check
        // is not narrowed to a concrete Ok/Err subtype by the caller closure.
        flight = custom(
          requestId: requestId,
          turns: turns,
          maxTokens: maxTokens,
        ).then<Result<ChatCompletion>>((value) => value);
      } else {
        flight = active!
            .chat(
              ownerId: ownerId,
              ai: ai,
              turns: turns,
              requestId: requestId,
              layer: BudgetLayer.b1FastBrain,
              context: TrustedChatContext(
                initiator: AccountId.parse(ownerId),
                conversationKind: ChatConversationKind.private,
                scopeKey: conversationId,
              ),
              maxTokens: maxTokens,
            )
            .then<Result<ChatCompletion>>((value) => value);
      }
      final result = await flight.timeout(
        timeout,
        onTimeout: () => err<ChatCompletion>(
          FailureCode.modelUnavailable,
          'Prediction timed out',
        ),
      );
      if (result case Err<ChatCompletion>()) return null;
      return parser.parse(result.value.text);
    } catch (_) {
      // Provider/runtime errors, malformed ids or late failures: no slip.
      return null;
    }
  }
}