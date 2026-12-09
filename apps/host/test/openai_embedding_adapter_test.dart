/// OpenAI 兼容嵌入适配器（M05 embedding 能力）。
///
/// 假 transport，不触网：验证请求形状、严格解析（index/维度/有限值）与诚实失败。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/models/openai_embedding_adapter.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:test/test.dart';

class _Captured {
  _Captured(this.method, this.uri, this.headers, this.body);
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final List<int>? body;
}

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

Map<String, Object?> _embeddingResponse(List<List<double>> vectors) => {
  'data': [
    for (var index = 0; index < vectors.length; index++)
      {'index': index, 'embedding': vectors[index]},
  ],
};

Uri get _base => Uri.parse('https://vendor.example/v1');

void main() {
  const secret = 'sk-embedding-synthetic-secret';

  test(
    'posts an OpenAI-compatible embeddings request and parses vectors',
    () async {
      final recorder = _Recorder(
        (_) => _json(
          _embeddingResponse([
            [0.1, 0.2, 0.3],
            [0.4, 0.5, 0.6],
          ]),
        ),
      );
      final adapter = OpenAiCompatibleEmbeddingAdapter.withRequest(
        recorder.transport,
      );
      final result = await adapter.embed(
        baseUrl: _base,
        apiKey: secret,
        model: 'embedding-model',
        texts: const ['第一句', '第二句'],
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(result.value, hasLength(2));
      expect(result.value[0], [0.1, 0.2, 0.3]);
      expect(result.value[1], [0.4, 0.5, 0.6]);
      expect(result.toString().contains(secret), isFalse);

      final call = recorder.calls.single;
      expect(call.method, 'POST');
      expect(call.uri.path, '/v1/embeddings');
      expect(call.headers['authorization'], 'Bearer $secret');
      expect(call.headers['content-type'], contains('application/json'));
      final payload = jsonDecode(utf8.decode(call.body!)) as Map;
      expect(payload['model'], 'embedding-model');
      expect(payload['input'], ['第一句', '第二句']);
    },
  );

  test('rejects empty or oversized batches before any request', () async {
    final recorder = _Recorder((_) => _json(_embeddingResponse([])));
    final adapter = OpenAiCompatibleEmbeddingAdapter.withRequest(
      recorder.transport,
    );
    final empty = await adapter.embed(
      baseUrl: _base,
      apiKey: secret,
      model: 'embedding-model',
      texts: const <String>[],
    );
    expect(empty.failureOrNull?.code, FailureCode.invalidArgument);
    final tooMany = await adapter.embed(
      baseUrl: _base,
      apiKey: secret,
      model: 'embedding-model',
      texts: List<String>.generate(
        OpenAiCompatibleEmbeddingAdapter.maxBatchSize + 1,
        (index) => 'text-$index',
      ),
    );
    expect(tooMany.failureOrNull?.code, FailureCode.invalidArgument);
    expect(recorder.calls, isEmpty);
  });

  test('rejects malformed responses (count/index/dimension/finite)', () async {
    final cases = <Object?>[
      <String, Object?>{},
      <String, Object?>{'data': <Object?>[]},
      // 数量不匹配
      _embeddingResponse([
        [0.1, 0.2],
      ]),
      // 维度不一致
      _embeddingResponse([
        [0.1, 0.2],
        [0.3],
      ]),
      // index 重复
      <String, Object?>{
        'data': <Object?>[
          <String, Object?>{
            'index': 0,
            'embedding': <double>[0.1],
          },
          <String, Object?>{
            'index': 0,
            'embedding': <double>[0.2],
          },
        ],
      },
    ];
    for (final response in cases) {
      final recorder = _Recorder((_) => _json(response));
      final result =
          await OpenAiCompatibleEmbeddingAdapter.withRequest(
            recorder.transport,
          ).embed(
            baseUrl: _base,
            apiKey: secret,
            model: 'embedding-model',
            texts: const ['a', 'b'],
          );
      expect(result.isErr, isTrue, reason: '$response');
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    }

    // JSON 不支持 NaN 字面量；1e999 解析为 Infinity，必须被拒绝。
    final recorder = _Recorder(
      (_) async => Ok<GuardedResponse>(
        GuardedResponse(
          statusCode: 200,
          headers: const <String, List<String>>{
            'content-type': <String>['application/json'],
          },
          body: utf8.encode('{"data":[{"index":0,"embedding":[1e999,0.2]}]}'),
        ),
      ),
    );
    final nonFinite =
        await OpenAiCompatibleEmbeddingAdapter.withRequest(
          recorder.transport,
        ).embed(
          baseUrl: _base,
          apiKey: secret,
          model: 'embedding-model',
          texts: const ['a'],
        );
    expect(nonFinite.failureOrNull?.code, FailureCode.modelUnavailable);
  });

  test('maps vendor failures honestly without leaking the key', () async {
    final statuses = <int, FailureCode>{
      401: FailureCode.forbidden,
      403: FailureCode.forbidden,
      429: FailureCode.rateLimited,
      500: FailureCode.modelUnavailable,
    };
    for (final entry in statuses.entries) {
      final recorder = _Recorder(
        (_) => _json(<String, Object?>{'error': 'x'}, status: entry.key),
      );
      final result =
          await OpenAiCompatibleEmbeddingAdapter.withRequest(
            recorder.transport,
          ).embed(
            baseUrl: _base,
            apiKey: secret,
            model: 'embedding-model',
            texts: const ['a'],
          );
      expect(
        result.failureOrNull?.code,
        entry.value,
        reason: 'status ${entry.key}',
      );
      expect(result.toString().contains(secret), isFalse);
    }
  });

  test(
    'transport failure is modelUnavailable and never echoes the key',
    () async {
      final adapter = OpenAiCompatibleEmbeddingAdapter.withRequest(
        (method, uri, {headers = const {}, body}) async =>
            err<GuardedResponse>(FailureCode.unavailable, 'down'),
      );
      final result = await adapter.embed(
        baseUrl: _base,
        apiKey: secret,
        model: 'embedding-model',
        texts: const ['a'],
      );
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
      expect(result.toString().contains(secret), isFalse);
    },
  );
}
