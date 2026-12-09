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
      'max_tokens': 300,
    };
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
      final code = response.failureOrNull!.code == FailureCode.forbidden
          ? FailureCode.forbidden
          : FailureCode.modelUnavailable;
      return err<String>(code, '视觉理解请求失败');
    }
    final value = response.value;
    if (value.statusCode == 401 || value.statusCode == 403) {
      return err<String>(FailureCode.forbidden, '视觉理解厂商授权失败');
    }
    if (value.statusCode == 429) {
      return err<String>(FailureCode.rateLimited, '视觉理解厂商限流');
    }
    if (value.statusCode != 200) {
      return err<String>(FailureCode.modelUnavailable, '视觉理解厂商不可用');
    }
    final summary = _summaryOf(value.body);
    if (summary == null) {
      return err<String>(FailureCode.modelUnavailable, '视觉理解响应无效');
    }
    return Ok<String>(_truncate(summary, maxSummaryChars));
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
