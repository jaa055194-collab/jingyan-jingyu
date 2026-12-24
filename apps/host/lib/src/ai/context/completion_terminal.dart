/// 输出完整性的终止判定（PR-2C-1）。
///
/// 普通与流式回复共用同一套类型化终止判定：HTTP 200、连接关闭、收到部分正文
/// 都不构成"生成完成"的证明；只有供应商明确给出的 `stop` 才是完整输出。放在
/// `ai/context`（共享路径）里，让模型适配器、观察者与语音链路共用同一规则而
/// 不新增跨模块依赖。
library;

/// Closed set of normalized `finish_reason` values. `tool_calls` also covers
/// the legacy `function_call` terminal because neither is a text answer.
const String finishReasonStop = 'stop';
const String finishReasonLength = 'length';
const String finishReasonContentFilter = 'content_filter';
const String finishReasonToolCalls = 'tool_calls';
const String finishReasonUnknown = 'unknown';

/// Reduces a provider `finish_reason` to the closed set above. Missing,
/// malformed and unrecognized values become [finishReasonUnknown] instead of
/// being guessed as a complete answer.
String normalizeFinishReason(Object? raw) => switch (raw) {
  'stop' => finishReasonStop,
  'length' => finishReasonLength,
  'content_filter' => finishReasonContentFilter,
  'tool_calls' || 'function_call' => finishReasonToolCalls,
  _ => finishReasonUnknown,
};

/// Publishability of one completion terminal. Only an explicit `stop` proves a
/// complete answer. `length` is the sole recoverable case (one shorter
/// regeneration); content filtering, tool/non-text output, a missing terminal
/// and every unknown value are rejected.
enum CompletionVerdict { publishable, truncated, rejected }

CompletionVerdict completionVerdict(String finishReason) => switch (finishReason) {
  finishReasonStop => CompletionVerdict.publishable,
  finishReasonLength => CompletionVerdict.truncated,
  _ => CompletionVerdict.rejected,
};
