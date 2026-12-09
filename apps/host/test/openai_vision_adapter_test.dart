/// 视觉理解 OpenAI 兼容适配器（FR-33 / M05 vision 能力）。
///
/// 全程使用注入的假 transport：不建立真实 socket、不连接任何厂商、不使用
/// 真实凭据。只验证请求形状、严格解析、边界与诚实失败。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/models/openai_vision_adapter.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:test/test.dart';

class _Captured {
  _Captured(this.method, this.uri, this.headers, this.body);
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final List<int>? body;
}

/// 记录一次受控请求并按固定响应返回；从不发起真实网络。
class _Recorder {
  _Recorder(this.respond);
  final Future<Result<GuardedResponse>> Function(_Captured request) respond;
  final List<_Captured> calls = <_Captured>[];

  Future<Result<GuardedResponse>> transport(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    List<int>? body,
  }) async {
    final captured = _Captured(method, uri, headers, body);
    calls.add(captured);
    return respond(captured);
  }
}

Future<Result<GuardedResponse>> _json(Object? json, {int status = 200}) async =>
    Ok<GuardedResponse>(
      GuardedResponse(
        statusCode: status,
        headers: const <String, List<String>>{
          'content-type': <String>['application/json'],
        },
        body: utf8.encode(jsonEncode(json)),
      ),
    );

/// 最小 JPEG 头（只用于 MIME/字节边界测试，不解析图片）。
const _jpeg = <int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46];

Uri get _base => Uri.parse('https://vendor.example/v1');

void main() {
  const secret = 'sk-vision-synthetic-secret';

  test(
    'posts an OpenAI-compatible chat request with an image data URI',
    () async {
      final recorder = _Recorder(
        (_) => _json(<String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'message': <String, Object?>{'content': '  一杯咖啡在木桌上。  '},
            },
          ],
        }),
      );
      final adapter = OpenAiCompatibleVisionAdapter.withRequest(
        recorder.transport,
      );
      final result = await adapter.describe(
        baseUrl: _base,
        apiKey: secret,
        model: 'vision-model',
        imageBytes: _jpeg,
        mime: 'image/jpeg',
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(result.value, '一杯咖啡在木桌上。');
      expect(result.toString().contains(secret), isFalse);

      final call = recorder.calls.single;
      expect(call.method, 'POST');
      expect(call.uri.path, '/v1/chat/completions');
      expect(call.headers['authorization'], 'Bearer $secret');
      expect(call.headers['content-type'], contains('application/json'));
      final payload = jsonDecode(utf8.decode(call.body!)) as Map;
      expect(payload['model'], 'vision-model');
      final messages = payload['messages'] as List;
      final content = (messages.single as Map)['content'] as List;
      final textPart = content[0] as Map;
      expect(textPart['type'], 'text');
      expect(textPart['text'], isNotEmpty);
      final imagePart = content[1] as Map;
      expect(imagePart['type'], 'image_url');
      final imageUrl = (imagePart['image_url'] as Map)['url'] as String;
      expect(imageUrl, startsWith('data:image/jpeg;base64,'));
      expect(imageUrl, endsWith(base64Encode(_jpeg)));
    },
  );

  test('accepts PNG and keeps the declared MIME in the data URI', () async {
    final recorder = _Recorder(
      (_) => _json(<String, Object?>{
        'choices': <Object?>[
          <String, Object?>{
            'message': <String, Object?>{'content': '一张白底图片。'},
          },
        ],
      }),
    );
    final adapter = OpenAiCompatibleVisionAdapter.withRequest(
      recorder.transport,
    );
    const png = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    final result = await adapter.describe(
      baseUrl: _base,
      apiKey: secret,
      model: 'vision-model',
      imageBytes: png,
      mime: 'image/png',
    );
    expect(result.isOk, isTrue);
    final payload = jsonDecode(utf8.decode(recorder.calls.single.body!)) as Map;
    final imageUrl =
        (((payload['messages'] as List).single as Map)['content'] as List)[1]
            as Map;
    expect(
      (imageUrl['image_url'] as Map)['url'] as String,
      startsWith('data:image/png;base64,'),
    );
  });

  test(
    'rejects unsupported MIME and oversized frames before any request',
    () async {
      final recorder = _Recorder((_) => _json(<String, Object?>{}));
      final adapter = OpenAiCompatibleVisionAdapter.withRequest(
        recorder.transport,
      );
      for (final mime in const ['image/gif', 'image/webp', 'text/plain']) {
        final result = await adapter.describe(
          baseUrl: _base,
          apiKey: secret,
          model: 'vision-model',
          imageBytes: _jpeg,
          mime: mime,
        );
        expect(
          result.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: mime,
        );
      }
      final tooBig = await adapter.describe(
        baseUrl: _base,
        apiKey: secret,
        model: 'vision-model',
        imageBytes: List<int>.filled(
          OpenAiCompatibleVisionAdapter.maxImageBytes + 1,
          0,
        ),
        mime: 'image/jpeg',
      );
      expect(tooBig.failureOrNull?.code, FailureCode.invalidArgument);
      expect(recorder.calls, isEmpty);
    },
  );

  test(
    'maps vendor auth/limit/failure responses honestly without leaking key',
    () async {
      final cases = <int, FailureCode>{
        401: FailureCode.forbidden,
        403: FailureCode.forbidden,
        429: FailureCode.rateLimited,
        500: FailureCode.modelUnavailable,
      };
      for (final entry in cases.entries) {
        final recorder = _Recorder(
          (_) => _json(<String, Object?>{'error': 'x'}, status: entry.key),
        );
        final result =
            await OpenAiCompatibleVisionAdapter.withRequest(
              recorder.transport,
            ).describe(
              baseUrl: _base,
              apiKey: secret,
              model: 'vision-model',
              imageBytes: _jpeg,
              mime: 'image/jpeg',
            );
        expect(
          result.failureOrNull?.code,
          entry.value,
          reason: 'status ${entry.key}',
        );
        expect(result.toString().contains(secret), isFalse);
      }
    },
  );

  test(
    'malformed or empty vendor content is modelUnavailable, never fabricated',
    () async {
      final responses = <Object?>[
        <String, Object?>{},
        <String, Object?>{'choices': <Object?>[]},
        <String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'message': <String, Object?>{'content': '   '},
            },
          ],
        },
        <String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'message': <String, Object?>{'content': 42},
            },
          ],
        },
      ];
      for (final response in responses) {
        final recorder = _Recorder((_) => _json(response));
        final result =
            await OpenAiCompatibleVisionAdapter.withRequest(
              recorder.transport,
            ).describe(
              baseUrl: _base,
              apiKey: secret,
              model: 'vision-model',
              imageBytes: _jpeg,
              mime: 'image/jpeg',
            );
        expect(result.isErr, isTrue, reason: '$response');
        expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
      }
    },
  );

  test(
    'transport failure is modelUnavailable and never echoes the key',
    () async {
      final adapter = OpenAiCompatibleVisionAdapter.withRequest(
        (method, uri, {headers = const {}, body}) async =>
            err<GuardedResponse>(FailureCode.unavailable, 'down'),
      );
      final result = await adapter.describe(
        baseUrl: _base,
        apiKey: secret,
        model: 'vision-model',
        imageBytes: _jpeg,
        mime: 'image/jpeg',
      );
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
      expect(result.toString().contains(secret), isFalse);
    },
  );
}
