import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../security/guarded_http.dart';
import 'openai_chat_adapter.dart';

/// Validated image bytes returned by an OpenAI-compatible image endpoint.
final class GeneratedImage {
  GeneratedImage({required this.mime, required List<int> bytes})
    : bytes = List<int>.unmodifiable(bytes);

  final String mime;
  final List<int> bytes;
}

/// Single non-streaming OpenAI-compatible image generation request.
///
/// Retry, fallback, binding selection, and product policy belong to callers.
final class OpenAiCompatibleImageAdapter {
  OpenAiCompatibleImageAdapter(GuardedHttpTransport transport)
    : _request = transport.request;

  /// Trusted dependency injection with the guarded transport request shape.
  OpenAiCompatibleImageAdapter.withRequest(GuardedChatRequest request)
    : _request = request;

  static const _maxDecodedBytes = 8 * 1024 * 1024;
  static const _aspectSizes = <String, String>{
    '1:1': '1024x1024',
    '16:9': '1536x864',
    '9:16': '864x1536',
    '4:3': '1152x864',
    '3:4': '864x1152',
  };

  final GuardedChatRequest _request;

  Future<Result<GeneratedImage>> generate({
    required Uri baseUrl,
    required String apiKey,
    required String model,
    required String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
    Duration? timeout,
  }) async {
    final size = aspectRatio == null ? null : _aspectSizes[aspectRatio];
    if ((baseUrl.scheme != 'https' && baseUrl.scheme != 'http') ||
        baseUrl.host.isEmpty ||
        baseUrl.userInfo.isNotEmpty ||
        baseUrl.authority.contains('@') ||
        baseUrl.hasQuery ||
        baseUrl.hasFragment ||
        apiKey.isEmpty ||
        RegExp(r'[\x00-\x20\x7f]').hasMatch(apiKey) ||
        model.trim().isEmpty ||
        model.trim() != model ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(model) ||
        prompt.trim().isEmpty ||
        prompt.length > 4000 ||
        (negativePrompt != null && negativePrompt.length > 4000) ||
        (style != null && style.length > 100) ||
        (aspectRatio != null && size == null) ||
        (seed != null && (seed < 0 || seed > 2147483647)) ||
        (timeout != null && timeout <= Duration.zero)) {
      return err(FailureCode.invalidArgument, 'Invalid image request');
    }

    try {
      final path = baseUrl.path.replaceFirst(RegExp(r'/+$'), '');
      final endpoint = baseUrl.replace(path: '$path/images/generations');
      final body = <String, Object?>{
        'model': model,
        'prompt': prompt,
        'n': 1,
        'response_format': 'b64_json',
        'negative_prompt': ?negativePrompt,
        'style': ?style,
        'seed': ?seed,
        'size': ?size,
      };
      final pending = _request(
        'POST',
        endpoint,
        headers: {
          'content-type': 'application/json',
          'authorization': 'Bearer $apiKey',
        },
        body: utf8.encode(jsonEncode(body)),
      );
      final result = timeout == null
          ? await pending
          : await pending.timeout(timeout);
      if (result case Err<GuardedResponse>(:final failure)) {
        return failure.code == FailureCode.forbidden
            ? err(FailureCode.forbidden, 'Provider request blocked')
            : _unavailable();
      }
      final response = result.value;
      if (response.statusCode == 401 || response.statusCode == 403) {
        return err(FailureCode.forbidden, 'Provider authorization failed');
      }
      if (response.statusCode == 429) {
        return err(FailureCode.rateLimited, 'Provider rate limit reached');
      }
      if (response.statusCode != 200) return _unavailable();

      final payload = jsonDecode(utf8.decode(response.body));
      if (payload is! Map<String, dynamic>) return _unavailable();
      final data = payload['data'];
      if (data is! List || data.length != 1) return _unavailable();
      final item = data.single;
      if (item is! Map<String, dynamic>) return _unavailable();
      final encoded = item['b64_json'];
      final mime = item['mime'];
      final mimeType = item['mime_type'];
      if (encoded is! String ||
          (mime != null && mime is! String) ||
          (mimeType != null && mimeType is! String) ||
          (mime != null && mimeType != null && mime != mimeType)) {
        return _unavailable();
      }
      final declaredMime = (mime ?? mimeType ?? 'image/png') as String;
      if (declaredMime != 'image/png' && declaredMime != 'image/jpeg') {
        return _unavailable();
      }

      final bytes = base64Decode(encoded);
      if (bytes.isEmpty || bytes.length > _maxDecodedBytes) {
        return _unavailable();
      }
      final sniffedMime = _sniffMime(bytes);
      if (sniffedMime == null || sniffedMime != declaredMime) {
        return _unavailable();
      }
      return Ok(GeneratedImage(mime: sniffedMime, bytes: bytes));
    } catch (_) {
      // Provider bodies and exceptions may contain prompts or credentials.
      return _unavailable();
    }
  }

  static String? _sniffMime(List<int> bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4e &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0d &&
        bytes[5] == 0x0a &&
        bytes[6] == 0x1a &&
        bytes[7] == 0x0a) {
      return 'image/png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xff &&
        bytes[1] == 0xd8 &&
        bytes[2] == 0xff) {
      return 'image/jpeg';
    }
    return null;
  }

  Result<T> _unavailable<T>() =>
      err(FailureCode.modelUnavailable, 'Provider image unavailable');
}
