import 'package:jingyu_core/jingyu_core.dart';

import 'provider_registry.dart';

/// Per-AI/capability request parameters. All fields are optional; a null value
/// means "not set" (the adapter falls back to provider defaults).
///
/// Persisted in `model_binding_params` (Migration 615). Bounds are enforced both
/// when parsing HTTP input and when the adapter builds a request:
/// - temperature: 0.0 – 2.0
/// - top_p: (0.0, 1.0]
/// - max_tokens: 1 – 131072
/// - timeout_ms: 1 – 300000 (5 minutes)
const int _maxTokensLimit = 131072;
const int _timeoutLimitMs = 300000;

final class BindingParams {
  const BindingParams({
    this.temperature,
    this.topP,
    this.thinking,
    this.jsonMode,
    this.maxTokens,
    this.timeoutMs,
  });

  static const empty = BindingParams();

  final double? temperature;
  final double? topP;

  /// false = explicitly disable provider thinking mode; true = provider default.
  final bool? thinking;
  final bool? jsonMode;
  final int? maxTokens;
  final int? timeoutMs;

  /// Sensible defaults from the v2.1 model-socket table.
  ///
  /// chat: non-thinking, temperature 1.3 for general conversation.
  /// chatFast: non-thinking JSON prediction with ~150 tokens and 1.5s timeout.
  static BindingParams defaultsFor(ProviderCapability capability) =>
      switch (capability) {
        ProviderCapability.chat => const BindingParams(
          temperature: 1.3,
          thinking: false,
        ),
        ProviderCapability.chatFast => const BindingParams(
          thinking: false,
          jsonMode: true,
          maxTokens: 150,
          timeoutMs: 1500,
        ),
        _ => empty,
      };

  /// Merge explicit values over the capability defaults. Used when a binding is
  /// created so chat/chatFast still get non-thinking semantics even if the caller
  /// only supplies one parameter.
  static BindingParams resolveFor(
    ProviderCapability capability,
    BindingParams? provided,
  ) => provided == null
      ? defaultsFor(capability)
      : defaultsFor(capability).merge(provided);

  BindingParams merge(BindingParams other) => BindingParams(
    temperature: other.temperature ?? temperature,
    topP: other.topP ?? topP,
    thinking: other.thinking ?? thinking,
    jsonMode: other.jsonMode ?? jsonMode,
    maxTokens: other.maxTokens ?? maxTokens,
    timeoutMs: other.timeoutMs ?? timeoutMs,
  );

  bool get isEmpty =>
      temperature == null &&
      topP == null &&
      thinking == null &&
      jsonMode == null &&
      maxTokens == null &&
      timeoutMs == null;

  bool get isWithinBounds =>
      (temperature == null || (temperature! >= 0 && temperature! <= 2)) &&
      (topP == null || (topP! > 0 && topP! <= 1)) &&
      (maxTokens == null ||
          (maxTokens! >= 1 && maxTokens! <= _maxTokensLimit)) &&
      (timeoutMs == null || (timeoutMs! >= 1 && timeoutMs! <= _timeoutLimitMs));

  Map<String, Object?> toJson() => {
    'temperature': temperature,
    'top_p': topP,
    'thinking': thinking,
    'json_mode': jsonMode,
    'max_tokens': maxTokens,
    'timeout_ms': timeoutMs,
  };

  static const _allowedKeys = {
    'temperature',
    'top_p',
    'thinking',
    'json_mode',
    'max_tokens',
    'timeout_ms',
  };

  /// Strict parser for the `params` object of a binding request. Unknown keys,
  /// wrong JSON types and out-of-range values are rejected rather than ignored.
  static Result<BindingParams> parse(Object? raw) {
    if (raw is! Map<String, Object?>) {
      return err(FailureCode.invalidArgument, 'Invalid binding parameters');
    }
    if (raw.keys.any((key) => !_allowedKeys.contains(key))) {
      return err(FailureCode.invalidArgument, 'Invalid binding parameters');
    }
    double? number(String key) {
      final value = raw[key];
      if (value == null) return null;
      if (value is num) return value.toDouble();
      throw const FormatException();
    }

    bool? boolean(String key) {
      final value = raw[key];
      if (value == null) return null;
      if (value is bool) return value;
      throw const FormatException();
    }

    int? integer(String key) {
      final value = raw[key];
      if (value == null) return null;
      if (value is int) return value;
      throw const FormatException();
    }

    try {
      final params = BindingParams(
        temperature: number('temperature'),
        topP: number('top_p'),
        thinking: boolean('thinking'),
        jsonMode: boolean('json_mode'),
        maxTokens: integer('max_tokens'),
        timeoutMs: integer('timeout_ms'),
      );
      return params.isWithinBounds
          ? Ok(params)
          : err(FailureCode.invalidArgument, 'Invalid binding parameters');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid binding parameters');
    }
  }
}
