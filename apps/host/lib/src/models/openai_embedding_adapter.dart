/// OpenAI 兼容嵌入适配器（M05 `embedding` 能力；M06 记忆检索消费者）。
///
/// 只依赖注入的受控 HTTP 传输与按请求解析的凭据；**不写死任何 key**。
/// 严格解析：向量数量/维度/有限值/索引都要对得上，畸形响应如实失败。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../security/guarded_http.dart';

/// 与 [GuardedHttpTransport.request] 完全同形的受控传输回调。
typedef GuardedEmbeddingRequest =
    Future<Result<GuardedResponse>> Function(
      String method,
      Uri uri, {
      Map<String, String> headers,
      List<int>? body,
    });

/// OpenAI 兼容 `/embeddings` 适配器。无重试、无 fallback。
final class OpenAiCompatibleEmbeddingAdapter {
  OpenAiCompatibleEmbeddingAdapter(GuardedHttpTransport transport)
    : _request = transport.request;

  /// 可信注入点：离线测试与受控装配使用。
  OpenAiCompatibleEmbeddingAdapter.withRequest(GuardedEmbeddingRequest request)
    : _request = request;

  final GuardedEmbeddingRequest _request;

  /// 单次批量上限：记忆/梗库候选有界，避免超长请求。
  static const int maxBatchSize = 32;

  /// 单条文本上限（字符）。
  static const int maxTextChars = 4000;

  /// 向量维度上限（防御性边界）。
  static const int maxDimension = 8192;

  static final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');

  Future<Result<List<List<double>>>> embed({
    required Uri baseUrl,
    required String apiKey,
    required String model,
    required List<String> texts,
  }) async {
    if (model.isEmpty ||
        model.trim() != model ||
        _control.hasMatch(model) ||
        apiKey.isEmpty ||
        texts.isEmpty ||
        texts.length > maxBatchSize ||
        texts.any(
          (text) =>
              text.trim().isEmpty ||
              text.length > maxTextChars ||
              _control.hasMatch(text),
        ) ||
        (baseUrl.scheme != 'http' && baseUrl.scheme != 'https') ||
        baseUrl.host.isEmpty ||
        baseUrl.hasQuery ||
        baseUrl.hasFragment ||
        baseUrl.userInfo.isNotEmpty) {
      return err<List<List<double>>>(FailureCode.invalidArgument, '嵌入请求参数非法');
    }
    final endpoint = _endpoint(baseUrl);
    if (endpoint == null) {
      return err<List<List<double>>>(FailureCode.forbidden, '嵌入接入点无效');
    }
    final response = await _request(
      'POST',
      endpoint,
      headers: <String, String>{
        'content-type': 'application/json',
        'authorization': 'Bearer $apiKey',
      },
      body: utf8.encode(
        jsonEncode(<String, Object?>{'model': model, 'input': texts}),
      ),
    );
    if (response.isErr) {
      final code = response.failureOrNull!.code == FailureCode.forbidden
          ? FailureCode.forbidden
          : FailureCode.modelUnavailable;
      return err<List<List<double>>>(code, '嵌入请求失败');
    }
    final value = response.value;
    if (value.statusCode == 401 || value.statusCode == 403) {
      return err<List<List<double>>>(FailureCode.forbidden, '嵌入厂商授权失败');
    }
    if (value.statusCode == 429) {
      return err<List<List<double>>>(FailureCode.rateLimited, '嵌入厂商限流');
    }
    if (value.statusCode != 200) {
      return err<List<List<double>>>(FailureCode.modelUnavailable, '嵌入厂商不可用');
    }
    final parsed = _vectorsOf(value.body, texts.length);
    if (parsed == null) {
      return err<List<List<double>>>(FailureCode.modelUnavailable, '嵌入响应无效');
    }
    return Ok<List<List<double>>>(parsed);
  }

  /// 严格解析 `data[{index, embedding[]}]`，返回按输入顺序排列的向量。
  List<List<double>>? _vectorsOf(List<int> body, int expected) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final data = decoded['data'];
    if (data is! List || data.length != expected) return null;
    final vectors = List<List<double>?>.filled(expected, null);
    int? dimension;
    for (final item in data) {
      if (item is! Map) return null;
      final index = item['index'];
      final embedding = item['embedding'];
      if (index is! int ||
          index < 0 ||
          index >= expected ||
          vectors[index] != null ||
          embedding is! List ||
          embedding.isEmpty ||
          embedding.length > maxDimension) {
        return null;
      }
      if (dimension == null) {
        dimension = embedding.length;
      } else if (dimension != embedding.length) {
        return null;
      }
      final values = <double>[];
      for (final raw in embedding) {
        if (raw is! num || !raw.toDouble().isFinite) return null;
        values.add(raw.toDouble());
      }
      vectors[index] = values;
    }
    if (vectors.any((vector) => vector == null)) return null;
    return <List<double>>[for (final vector in vectors) vector!];
  }

  static Uri? _endpoint(Uri baseUrl) {
    if (baseUrl.hasQuery ||
        baseUrl.hasFragment ||
        baseUrl.userInfo.isNotEmpty ||
        baseUrl.authority.contains('@')) {
      return null;
    }
    final trimmed = baseUrl.path.replaceFirst(RegExp(r'/+$'), '');
    return baseUrl.replace(path: '$trimmed/embeddings');
  }
}
