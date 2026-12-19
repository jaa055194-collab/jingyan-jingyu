/// OpenAI 兼容视觉理解适配器（M05 vision 能力；M08 FR-33 消费方）。
///
/// 只依赖注入的受控 HTTP 传输（生产为 `GuardedHttpTransport.request`）与按
/// provider 解析的凭据（生产由宿主绑定/注册表解析后传入）；**不写死任何 key**。
/// 适配器不经任何响应/日志/错误暴露凭据，也不落盘图片字节。
///
/// 协议：OpenAI 兼容 `/chat/completions`，单条 `user` 消息内含 `text` 与
/// `image_url`（data URI）两部分。响应只接受非空文本；空/畸形响应如实失败。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../security/guarded_http.dart';
import '../storage/usage_recorder.dart';

/// T4 metering plan for one outbound vision/embedding model call. The caller
/// (composition) freezes the trusted context + provable bounds; the adapter
/// reserves and claims dispatch immediately before the HTTP request.
final class MediaCallMeter {
  const MediaCallMeter({
    required this.recorder,
    required this.context,
    required this.bounds,
  });

  final UsageRecorder recorder;
  final UsageAttemptContext context;
  final List<UsageBound> bounds;
}

/// Outcome of [acquireMediaUsage]. `acquired` is always true when returned;
/// `metered` is false for `usageNotMeteredReason` (proceed without recording,
/// never treat it as an acquired reservation).
final class MediaUsagePermit {
  const MediaUsagePermit.allow() : acquired = true, metered = true;
  const MediaUsagePermit.unmetered() : acquired = true, metered = false;

  final bool acquired;
  final bool metered;
}

/// Reserve + claim dispatch; an error means the provider must not be called.
/// A reserve/claim result with reason [usageNotMeteredReason] is not an
/// acquired reservation: return `unmetered` so the caller proceeds without
/// claiming or writing any receipt.
Future<Result<MediaUsagePermit>> acquireMediaUsage(MediaCallMeter usage) async {
  final requestId = usage.context.requestId;
  final Result<UsageReservation> reserved;
  try {
    reserved = await usage.recorder.reserve(usage.context, usage.bounds);
  } catch (_) {
    return err<MediaUsagePermit>(
      FailureCode.unavailable,
      'Usage recording unavailable',
    );
  }
  if (reserved case Err<UsageReservation>(:final failure)) {
    return Err<MediaUsagePermit>(failure);
  }
  final reservation = reserved.value;
  if (reservation.reason == usageNotMeteredReason) {
    return const Ok<MediaUsagePermit>(MediaUsagePermit.unmetered());
  }
  if (!reservation.acquired) {
    return err<MediaUsagePermit>(
      FailureCode.conflict,
      'Usage attempt is ${reservation.state}',
    );
  }
  final Result<UsageReservation> claimed;
  try {
    claimed = await usage.recorder.claimDispatch(
      requestId,
      expectedRevision: reservation.revision,
    );
  } catch (_) {
    await confirmMediaNoCharge(usage, 'dispatchNotClaimed');
    return err<MediaUsagePermit>(
      FailureCode.unavailable,
      'Usage dispatch unavailable',
    );
  }
  if (claimed case Err<UsageReservation>(:final failure)) {
    await confirmMediaNoCharge(usage, 'dispatchNotClaimed');
    return Err<MediaUsagePermit>(failure);
  }
  final claim = claimed.value;
  if (claim.reason == usageNotMeteredReason) {
    return const Ok<MediaUsagePermit>(MediaUsagePermit.unmetered());
  }
  if (!claim.acquired) {
    return err<MediaUsagePermit>(
      FailureCode.conflict,
      'Usage attempt was not claimed',
    );
  }
  return const Ok<MediaUsagePermit>(MediaUsagePermit.allow());
}

/// Best-effort final receipt; provider content is still delivered if the
/// ledger write fails (the hold stays for reconciliation).
Future<void> applyMediaReceipt(
  MediaCallMeter usage,
  UsageEvidence evidence,
) async {
  try {
    await usage.recorder.applyReceipt(usage.context.requestId, evidence);
  } catch (_) {
    // Keep the hold; never drop delivered provider content.
  }
}

/// Best-effort uncertain marking for a request that may have been billed.
Future<void> markMediaUsageUncertain(
  MediaCallMeter usage,
  String reason,
) async {
  try {
    await usage.recorder.markUncertain(usage.context.requestId, reason: reason);
  } catch (_) {
    // The hold remains visible to reconciliation.
  }
}

/// Best-effort no-charge confirmation for an attempt that never left the host.
Future<void> confirmMediaNoCharge(
  MediaCallMeter usage,
  String reason,
) async {
  try {
    await usage.recorder.confirmNoCharge(
      usage.context.requestId,
      reason: reason,
    );
  } catch (_) {
    // Nothing was sent; a stranded hold is safer than a false charge.
  }
}

/// Provider-side request reference from response headers (reconciliation only).
String? mediaProviderRequestRef(Map<String, List<String>> headers) {
  const names = <String>{
    'x-request-id',
    'openai-request-id',
    'x-trace-id',
    'request-id',
  };
  for (final entry in headers.entries) {
    if (!names.contains(entry.key.toLowerCase())) continue;
    if (entry.value.isEmpty) continue;
    final value = entry.value.first.trim();
    if (value.isNotEmpty &&
        value.length <= 256 &&
        !RegExp(r'[\x00-\x20\x7f]').hasMatch(value)) {
      return value;
    }
  }
  return null;
}

/// 与 [GuardedHttpTransport.request] 完全同形的受控传输回调。
typedef GuardedVisionRequest =
    Future<Result<GuardedResponse>> Function(
      String method,
      Uri uri, {
      Map<String, String> headers,
      List<int>? body,
    });

/// 视觉理解端口：输入已脱敏单帧字节，输出“能被直接看到的画面内容”描述。
///
/// 生产实现由宿主模型网关在请求时解析 owner/AI 的 `vision` 绑定并调用本适配器。
abstract interface class VisionModelAdapter {
  Future<Result<String>> describe({
    required Uri baseUrl,
    required String apiKey,
    required String model,
    required List<int> imageBytes,
    required String mime,
    MediaCallMeter? usage,
  });
}

/// 单帧画面描述提示词：只描述可直接看到的内容，不推测身份/关系/画面外信息。
const String defaultVisionPrompt =
    '用简体中文简短描述这张图片里能被直接看到的内容：人物外观、动作、场景和显著物品。'
    '只描述画面，不推测身份、关系、情绪原因或画面之外的信息。';

/// OpenAI 兼容视觉模型适配器。无重试、无 fallback；失败由调用方诚实降级。
final class OpenAiCompatibleVisionAdapter implements VisionModelAdapter {
  OpenAiCompatibleVisionAdapter(GuardedHttpTransport transport)
    : _request = transport.request;

  /// 可信注入点：离线测试与受控装配使用；实现方必须同样执行受控传输策略。
  OpenAiCompatibleVisionAdapter.withRequest(GuardedVisionRequest request)
    : _request = request;

  final GuardedVisionRequest _request;

  /// 单帧上限：客户端已降采样，宿主仍做硬边界，避免超长请求。
  static const int maxImageBytes = 2 * 1024 * 1024;

  /// 描述上限（按 Unicode 码点截断），与通话侧临时上下文预算一致。
  static const int maxSummaryChars = 1000;

  /// Output token cap sent to the provider (`max_tokens`). This is the only
  /// provable token bound for one vision request; input tokens are reported by
  /// the provider receipt (if any) and are never estimated.
  static const int maxOutputTokens = 300;

  static final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');

  /// 只接受客户端与宿主 `VisionFrameGuard` 都允许的图片 MIME。
  static bool isSupportedMime(String mime) =>
      voiceVisionMimeTypes.contains(mime);

  @override
  Future<Result<String>> describe({
    required Uri baseUrl,
    required String apiKey,
    required String model,
    required List<int> imageBytes,
    required String mime,
    MediaCallMeter? usage,
  }) async {
    if (model.isEmpty ||
        model.trim() != model ||
        _control.hasMatch(model) ||
        apiKey.isEmpty ||
        !isSupportedMime(mime) ||
        imageBytes.isEmpty ||
        imageBytes.length > maxImageBytes ||
        (baseUrl.scheme != 'http' && baseUrl.scheme != 'https') ||
        baseUrl.host.isEmpty ||
        baseUrl.hasQuery ||
        baseUrl.hasFragment ||
        baseUrl.userInfo.isNotEmpty) {
      return err<String>(FailureCode.invalidArgument, '视觉理解请求参数非法');
    }
    final endpoint = _endpoint(baseUrl, '/chat/completions');
    if (endpoint == null) {
      return err<String>(FailureCode.forbidden, '视觉理解接入点无效');
    }
    final body = <String, Object?>{
      'model': model,
      'messages': <Object?>[
        <String, Object?>{
          'role': 'user',
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': defaultVisionPrompt},
            <String, Object?>{
              'type': 'image_url',
              'image_url': <String, Object?>{
                'url': 'data:$mime;base64,${base64Encode(imageBytes)}',
              },
            },
          ],
        },
      ],
      'max_tokens': maxOutputTokens,
    };
    // T4: local validation and endpoint checks are complete. Reserve + claim
    // immediately before the outbound request; a refused claim never sends.
    var submitted = false;
    final plan = usage;
    if (plan != null) {
      final acquired = await acquireMediaUsage(plan);
      if (acquired case Err<MediaUsagePermit>(:final failure)) {
        return Err<String>(failure);
      }
      // `notMetered` means: send without recording; never claim receipts.
      submitted = acquired.value.metered;
    }
    Future<void> failUncertain(String reason) async {
      if (submitted && plan != null) {
        await markMediaUsageUncertain(plan, reason);
      }
    }

    try {
      final response = await _request(
        'POST',
        endpoint,
        headers: <String, String>{
          'content-type': 'application/json',
          'authorization': 'Bearer $apiKey',
        },
        body: utf8.encode(jsonEncode(body)),
      );
      if (response.isErr) {
        await failUncertain('transportFailure');
        final code = response.failureOrNull!.code == FailureCode.forbidden
            ? FailureCode.forbidden
            : FailureCode.modelUnavailable;
        return err<String>(code, '视觉理解请求失败');
      }
      final value = response.value;
      if (value.statusCode == 401 || value.statusCode == 403) {
        await failUncertain('providerAuthFailure');
        return err<String>(FailureCode.forbidden, '视觉理解厂商授权失败');
      }
      if (value.statusCode == 429) {
        await failUncertain('providerRateLimited');
        return err<String>(FailureCode.rateLimited, '视觉理解厂商限流');
      }
      if (value.statusCode != 200) {
        await failUncertain('providerHttp${value.statusCode}');
        return err<String>(FailureCode.modelUnavailable, '视觉理解厂商不可用');
      }
      final summary = _summaryOf(value.body);
      if (summary == null) {
        // 200 with a malformed/empty body may still have been billed.
        await failUncertain('malformedResponse');
        return err<String>(FailureCode.modelUnavailable, '视觉理解响应无效');
      }
      if (plan != null && submitted) {
        final providerRef = mediaProviderRequestRef(value.headers);
        final tokens = _usageTokensOf(value.body);
        await applyMediaReceipt(
          plan,
          UsageEvidence(
            items: <UsageMeasuredItem>[
              UsageMeasuredItem(
                itemKey: 'images',
                metric: 'images',
                unit: 'image',
                actual: BigInt.one,
                source: 'request_fact',
                confidence: 'exact',
                status: 'known',
              ),
              if (tokens.input != null)
                UsageMeasuredItem(
                  itemKey: 'input_tokens',
                  metric: 'tokens',
                  unit: 'token',
                  actual: BigInt.from(tokens.input!),
                  source: 'provider_receipt',
                  confidence: 'exact',
                  status: 'known',
                ),
              if (tokens.output != null)
                UsageMeasuredItem(
                  itemKey: 'output_tokens',
                  metric: 'tokens',
                  unit: 'token',
                  actual: BigInt.from(tokens.output!),
                  source: 'provider_receipt',
                  confidence: 'exact',
                  status: 'known',
                ),
              if (tokens.input == null &&
                  tokens.output == null &&
                  tokens.total != null)
                UsageMeasuredItem(
                  itemKey: 'total_tokens',
                  metric: 'tokens',
                  unit: 'token',
                  actual: BigInt.from(tokens.total!),
                  source: 'provider_receipt',
                  confidence: 'exact',
                  status: 'known',
                ),
            ],
            // The image count is the proven primary quantity; provider token
            // usage, when reported, is recorded as actual. Missing tokens stay
            // unknown (NULL), never zero. Vision has no token hold in PR1.
            finality: 'final',
            evidenceSource: 'adapter',
            eventId: providerRef ?? 'adapter-final',
            providerRequestRef: providerRef,
          ),
        );
      }
      return Ok<String>(_truncate(summary, maxSummaryChars));
    } catch (_) {
      await failUncertain('adapterException');
      rethrow;
    }
  }

  /// Provider-reported token usage, when the compatible endpoint includes it.
  /// Returns all-null when absent or malformed (never invents a value).
  ({int? input, int? output, int? total}) _usageTokensOf(List<int> body) {
    const none = (input: null, output: null, total: null);
    try {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! Map) return none;
      final usage = decoded['usage'];
      if (usage is! Map) return none;
      int? read(List<String> keys) {
        for (final key in keys) {
          final value = usage[key];
          if (value is int && value >= 0) return value;
        }
        return null;
      }

      return (
        input: read(const ['prompt_tokens', 'input_tokens']),
        output: read(const ['completion_tokens', 'output_tokens']),
        total: read(const ['total_tokens']),
      );
    } on FormatException {
      return none;
    }
  }

  /// 从严格 JSON 响应里取 `choices[0].message.content`；兼容分段 content。
  String? _summaryOf(List<int> body) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices.first;
    if (first is! Map) return null;
    final message = first['message'];
    if (message is! Map) return null;
    final content = message['content'];
    if (content is String) {
      final trimmed = content.trim();
      return trimmed.isEmpty ? null : trimmed;
    }
    if (content is List) {
      final parts = <String>[];
      for (final part in content) {
        if (part is Map && part['type'] == 'text' && part['text'] is String) {
          final text = (part['text'] as String).trim();
          if (text.isNotEmpty) parts.add(text);
        }
      }
      if (parts.isEmpty) return null;
      return parts.join('\n');
    }
    return null;
  }

  static Uri? _endpoint(Uri baseUrl, String suffix) {
    if (baseUrl.hasQuery ||
        baseUrl.hasFragment ||
        baseUrl.userInfo.isNotEmpty ||
        baseUrl.authority.contains('@')) {
      return null;
    }
    final trimmed = baseUrl.path.replaceFirst(RegExp(r'/+$'), '');
    return baseUrl.replace(path: '$trimmed$suffix');
  }

  static String _truncate(String text, int maxChars) {
    if (maxChars <= 0) return '';
    final runes = text.runes.toList(growable: false);
    if (runes.length <= maxChars) return text;
    return String.fromCharCodes(runes.take(maxChars));
  }
}
