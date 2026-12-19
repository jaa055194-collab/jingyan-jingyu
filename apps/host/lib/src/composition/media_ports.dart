/// 媒体能力（vision / tts / asr / embedding）的生产装配端口。
///
/// composition 是唯一允许同时 import 各模块的装配层。本文件把“模型接入”页
/// 写入的 Provider / 账号默认 / 每 AI 绑定解析成真实厂商调用端口，注入给：
///
/// * `VoiceModule` / `CallMediaService`：视觉理解（`call.vision`）与 TTS/ASR；
/// * `CompanionModule`：记忆语义检索（`OwnerSemanticMemory.contextualRanker`）。
///
/// 安全：每次请求重新解析 owner 作用域的 provider 凭据并重过 URL 防护。
/// 云端 provider 走 [UrlGuard.check]（每跳重查、拒绝私网/环回）；已登记的
/// 本机模型 provider 复用既有 NFR-05 窄例外：`ProviderGatewayConfig.localPort`
/// 必须当前 owner 启用、地址为规范 `http://127.0.0.1:<port>/v1`，再用
/// [GuardedHttpTransport.allowedLocalPorts] 构造**仅该端口**的受控传输。
/// 本地能力逐项说明：vision（图片帧只发本机）、tts/asr（音频字节只发本机）、
/// embedding（记忆候选文本只发本机）均不引入新的出站面；厂商是否支持对应
/// OpenAI 兼容端点由用户在本机运行时负责。任何响应/错误都不含明文 key；
/// 未绑定返回 null 让调用方保持既有路径，绝不伪造可用。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../ai/image/image_vision_service.dart' show ImageVisionUsage;
import '../ai/memory/embedding_ranker.dart';
import '../brain/semantic_memory.dart' show ContextualTaskMemorySemanticRanker;
import '../models/binding_matrix.dart';
import '../models/openai_embedding_adapter.dart';
import '../models/openai_vision_adapter.dart';
import '../models/provider_registry.dart';
import '../security/guarded_http.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/image_vision_ports.dart';
import '../storage/usage_recorder.dart';
import '../voice/openai_voice_adapter.dart';
import '../voice/vision_understanding.dart';
import '../voice/voice_gateway.dart';

/// 与 [GuardedHttpTransport.request] 完全同形的受控传输回调。
typedef MediaHttpRequest =
    Future<Result<GuardedResponse>> Function(
      String method,
      Uri uri, {
      Map<String, String> headers,
      List<int>? body,
    });

Duration get _mediaTimeout => const Duration(seconds: 20);
int get _maxMediaBytes => 4 * 1024 * 1024;

/// Resolves the owner/AI-scoped usage recorder for one media attempt.
/// Composition injects the SQLite-backed implementation; null keeps the
/// legacy unmetered path.
typedef MediaUsageRecorderResolver =
    UsageRecorder Function({required String ownerId, required AiId ai});

const String _mediaUsageDigestVersion = 't4-media-v1';

String _sha256Hex(Object? value) {
  final bytes = value is List<int> ? value : utf8.encode('$value');
  return sha256.convert(bytes).toString();
}

Object? _canonicalMediaJson(Object? value) {
  if (value is Map) {
    final keys = <String>[
      for (final key in value.keys) key.toString(),
    ]..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalMediaJson(value[key]),
    };
  }
  if (value is List) {
    return <Object?>[for (final item in value) _canonicalMediaJson(item)];
  }
  return value;
}

String _mediaUsageDigest(Object? content) => sha256
    .convert(utf8.encode(jsonEncode(_canonicalMediaJson(content))))
    .toString();

/// Builds the frozen metering plan for one vision/embedding provider attempt.
/// `digestContent` must cover the final request content but never credentials.
MediaCallMeter _mediaCallMeter({
  required UsageRecorder recorder,
  required Clock clock,
  required String requestId,
  required String taskId,
  required String capability,
  required String origin,
  required String budgetLayer,
  required bool allowDegradedLayer,
  required String backend,
  required String providerId,
  required String model,
  required Object? digestContent,
  required List<UsageBound> bounds,
}) => MediaCallMeter(
  recorder: recorder,
  context: UsageAttemptContext(
    requestId: requestId,
    requestDigest: _mediaUsageDigest(digestContent),
    digestVersion: _mediaUsageDigestVersion,
    capability: capability,
    budgetLayer: budgetLayer,
    origin: origin,
    executor: 'host',
    backend: backend,
    startedAtUtc: clock.now().toUtc().toIso8601String(),
    allowDegradedLayer: allowDegradedLayer,
    taskId: taskId,
    providerRef: providerId,
    modelRef: model,
  ),
  bounds: bounds,
);

Object? _visionDigestContent({
  required String providerId,
  required String model,
  required String mime,
  required List<int> imageBytes,
}) => <String, Object?>{
  'v': 1,
  'capability': 'vision',
  'provider': providerId,
  'model': model,
  'mime': mime,
  'imageSha256': _sha256Hex(imageBytes),
  'prompt': defaultVisionPrompt,
  'maxOutputTokens': OpenAiCompatibleVisionAdapter.maxOutputTokens,
};

/// Vision has no provable total-token tokenizer bound in PR1: only the single
/// image is reserved. Provider token usage (when reported) is recorded as
/// actual usage and charged to token buckets without a token hold.
UsageBound _visionImagesBound() => UsageBound(
  itemKey: 'images',
  metric: 'images',
  unit: 'image',
  maxQuantity: BigInt.one,
  proofKind: 'provider_cap',
  proofVersion: 'vision-one-image-v1',
);

/// 云端生产传输：每跳重查 URL/DNS、拒绝环回与重定向；媒体响应体有界。
MediaHttpRequest defaultMediaHttpRequest() => GuardedHttpTransport(
  timeout: _mediaTimeout,
  maxResponseBytes: _maxMediaBytes,
).request;

/// 已登记本机端口的受控传输：仅放行该字面量 `127.0.0.1:<port>`。
MediaHttpRequest localMediaHttpRequest(int port) => GuardedHttpTransport(
  timeout: _mediaTimeout,
  maxResponseBytes: _maxMediaBytes,
  allowedLocalPorts: <int>{port},
).request;

typedef _MediaTarget = ({
  String providerId,
  String baseUrl,
  String apiKey,
  int? localPort,
});

/// 解析 owner 作用域的 AI 归属；未知/停用 AI 返回 null（按未绑定处理）。
Future<String?> _ownerOfAi(Database database, AiId ai) async {
  final rows = await database.query(
    '''
SELECT o.operator_id
FROM ai_profile p
JOIN account a ON a.id = p.account_id AND a.kind = 'ai' AND a.disabled = 0
JOIN ai_operator o ON o.ai_id = a.id
JOIN account owner ON owner.id = o.operator_id
  AND owner.kind = 'human' AND owner.disabled = 0
WHERE p.id = ?
''',
    [ai.value],
  );
  return rows.isEmpty ? null : rows.single['operator_id'] as String;
}

/// 请求时解析 provider 凭据并重过 URL 防护（云端 blocklist / 本机窄例外）。
Future<Result<_MediaTarget>> _credentialFor({
  required String owner,
  required String providerId,
  required Database database,
  required ColumnCipher cipher,
  required UrlGuard urlGuard,
  required Clock clock,
  required String capabilityLabel,
}) async {
  final credential = await ProviderRegistry.forOwner(
    ownerId: owner,
    db: database,
    cipher: cipher,
    urlGuard: urlGuard,
    clock: clock,
  ).credentialForGateway(providerId);
  if (credential case Err<ProviderGatewayConfig>(:final failure)) {
    return err<_MediaTarget>(
      failure.code == FailureCode.notFound
          ? FailureCode.modelUnavailable
          : failure.code,
      '$capabilityLabel 模型不可用',
    );
  }
  final config = credential.value;
  final Result<Uri> checked;
  if (config.kind == ProviderKind.local) {
    final port = config.localPort;
    if (port == null) {
      return err<_MediaTarget>(
        FailureCode.modelUnavailable,
        '$capabilityLabel 本机模型不可用',
      );
    }
    // 端口登记/规范 /v1/无 query 片段由 checkLocalEndpoint 再校验一次。
    checked = await urlGuard.checkLocalEndpoint(config.baseUrl, port: port);
    if (checked case Err<Uri>(:final failure)) {
      return err<_MediaTarget>(
        failure.code == FailureCode.forbidden
            ? FailureCode.forbidden
            : failure.code,
        '$capabilityLabel 本机模型接入点无效',
      );
    }
    return Ok<_MediaTarget>((
      providerId: config.providerId,
      baseUrl: checked.value.toString(),
      apiKey: config.apiKey,
      localPort: port,
    ));
  }
  final endpoint = await urlGuard.check(config.baseUrl);
  if (endpoint case Err<Uri>(:final failure)) {
    return Err<_MediaTarget>(failure);
  }
  return Ok<_MediaTarget>((
    providerId: config.providerId,
    baseUrl: endpoint.value.toString(),
    apiKey: config.apiKey,
    localPort: null,
  ));
}

/// 按目标选择传输：显式注入（测试/受控装配）优先；本机目标仅放行登记端口。
MediaHttpRequest _requestFor(_MediaTarget target, MediaHttpRequest? override) {
  if (override != null) return override;
  final port = target.localPort;
  if (port != null) return localMediaHttpRequest(port);
  return defaultMediaHttpRequest();
}

/// 视觉目标解析：显式绑定优先，账号默认兜底；停用 provider 不改绑。
VisionTargetResolver visionTargetsFor({
  required Database database,
  required ColumnCipher cipher,
  required UrlGuard urlGuard,
  required Clock clock,
}) => ({required owner, required ai}) async {
  final binding = await BindingMatrix.forOwner(
    owner.value,
    database,
  ).resolve(ai, ProviderCapability.vision);
  if (binding case Err<ResolvedBinding>(:final failure)) {
    return err<VisionModelTarget>(
      FailureCode.modelUnavailable,
      failure.code == FailureCode.notFound ? '视觉理解未配置' : '视觉理解模型不可用',
    );
  }
  final resolved = await _credentialFor(
    owner: owner.value,
    providerId: binding.value.providerId,
    database: database,
    cipher: cipher,
    urlGuard: urlGuard,
    clock: clock,
    capabilityLabel: '视觉理解',
  );
  if (resolved case Err<_MediaTarget>(:final failure)) {
    return Err<VisionModelTarget>(failure);
  }
  final target = resolved.value;
  return Ok<VisionModelTarget>(
    VisionModelTarget(
      providerId: target.providerId,
      model: binding.value.model,
      baseUrl: target.baseUrl,
      apiKey: target.apiKey,
      localPort: target.localPort,
    ),
  );
};

/// 生产视觉理解：绑定解析 + OpenAI 兼容视觉适配器（按目标选传输）。
///
/// 传入 [usageRecorderFor] 时，带 [VisionUsageRequest] 的调用（通话
/// `describeForMetered`）在适配器出站边界计量；不带的旧调用保持未计量。
VisionUnderstanding visionUnderstandingFor({
  required Database database,
  required ColumnCipher cipher,
  required UrlGuard urlGuard,
  required Clock clock,
  MediaHttpRequest? request,
  MediaUsageRecorderResolver? usageRecorderFor,
}) {
  Future<Result<String>> describe({
    required VisionModelTarget target,
    required List<int> imageBytes,
    required String mime,
    VisionUsageRequest? usage,
  }) {
    final adapter = OpenAiCompatibleVisionAdapter.withRequest(
      _requestFor((
        providerId: target.providerId,
        baseUrl: target.baseUrl,
        apiKey: target.apiKey,
        localPort: target.localPort,
      ), request),
    );
    MediaCallMeter? meter;
    if (usage != null && usageRecorderFor != null) {
      final recorder = usageRecorderFor(ownerId: usage.ownerId, ai: usage.ai);
      meter = _mediaCallMeter(
        recorder: recorder,
        clock: clock,
        requestId: usage.requestId,
        taskId: usage.taskId,
        capability: 'vision',
        origin: usage.origin,
        budgetLayer: usage.budgetLayer,
        allowDegradedLayer: usage.allowDegradedLayer,
        backend: target.localPort == null ? 'cloud' : 'hostLocal',
        providerId: target.providerId,
        model: target.model,
        digestContent: _visionDigestContent(
          providerId: target.providerId,
          model: target.model,
          mime: mime,
          imageBytes: imageBytes,
        ),
        bounds: <UsageBound>[_visionImagesBound()],
      );
    }
    return adapter.describe(
      baseUrl: Uri.parse(target.baseUrl),
      apiKey: target.apiKey,
      model: target.model,
      imageBytes: imageBytes,
      mime: mime,
      usage: meter,
    );
  }

  return buildVisionUnderstanding(
    targets: visionTargetsFor(
      database: database,
      cipher: cipher,
      urlGuard: urlGuard,
      clock: clock,
    ),
    describeImage: ({required target, required imageBytes, required mime}) =>
        describe(target: target, imageBytes: imageBytes, mime: mime),
    describeImageMetered:
        ({required target, required imageBytes, required mime, required usage}) =>
            describe(
              target: target,
              imageBytes: imageBytes,
              mime: mime,
              usage: usage,
            ),
  );
}

int _recipientEpoch(List<String> parts) {
  final digest = sha256.convert(utf8.encode(parts.join('\u0000'))).bytes;
  return (digest[0] << 24 | digest[1] << 16 | digest[2] << 8 | digest[3]) &
      0x7fffffff;
}

/// P5：每 AI 的视觉/聊天接收方快照。epoch 变化即表示接收方换绑，必须让
/// 已保存的图片许可与接受戳失效；远程目标在未授权时只报告状态，不出站。
ImageRecipientResolver imageRecipientFor({
  required Database database,
  required ColumnCipher cipher,
  required UrlGuard urlGuard,
  required Clock clock,
}) => ({required ownerId, required aiProfileId}) async {
  VisionModelTarget? target;
  try {
    final resolved = await visionTargetsFor(
      database: database,
      cipher: cipher,
      urlGuard: urlGuard,
      clock: clock,
    )(owner: AccountId.parse(ownerId), ai: AiId.parse(aiProfileId));
    if (resolved.isOk) target = resolved.value;
  } on FormatException {
    target = null;
  }
  final remote = target != null && target.localPort == null;
  final label = target == null
      ? 'none'
      : target.localPort == null
      ? 'cloud:${target.providerId}'
      : 'local:${target.localPort}';
  final visionEpoch = target == null
      ? _recipientEpoch(['none', ownerId, aiProfileId])
      : _recipientEpoch([
          'vision',
          target.providerId,
          target.model,
          target.baseUrl,
          '${target.localPort}',
        ]);
  int chatEpoch;
  try {
    final binding = await BindingMatrix.forOwner(
      ownerId,
      database,
    ).resolve(AiId.parse(aiProfileId), ProviderCapability.chat);
    chatEpoch = binding.isOk
        ? _recipientEpoch(['chat', binding.value.providerId, binding.value.model])
        : _recipientEpoch(['chat-none', ownerId, aiProfileId]);
  } on Object {
    chatEpoch = _recipientEpoch(['chat-none', ownerId, aiProfileId]);
  }
  return ImageRecipient(
    visionEpoch: visionEpoch,
    chatEpoch: chatEpoch,
    label: label,
    remote: remote,
    available: target != null,
  );
};

/// 图片描述端口（可带 T4 计量身份）：授权/字节校验已由图片模块完成；这里只
/// 解析目标并再次拒绝未经独立授权的远程目标，保证没有授权时**零出站**。
typedef ImageDescribeCall =
    Future<Result<String>> Function({
      required String ownerId,
      required String aiProfileId,
      required List<int> bytes,
      required String mime,
      required bool allowRemote,
      required String? remoteRecipient,
      ImageVisionUsage? usage,
    });

/// P5/T4：图片描述端口。带 [ImageVisionUsage] 且注入了 [usageRecorderFor]
/// 时在适配器出站边界计量；不带的旧调用保持未计量。
ImageDescribeCall imageDescribeFor({
  required Database database,
  required ColumnCipher cipher,
  required UrlGuard urlGuard,
  required Clock clock,
  MediaHttpRequest? request,
  MediaUsageRecorderResolver? usageRecorderFor,
}) =>
    ({
      required ownerId,
      required aiProfileId,
      required bytes,
      required mime,
      required allowRemote,
      required remoteRecipient,
      ImageVisionUsage? usage,
    }) async {
      final resolved = await visionTargetsFor(
        database: database,
        cipher: cipher,
        urlGuard: urlGuard,
        clock: clock,
      )(owner: AccountId.parse(ownerId), ai: AiId.parse(aiProfileId));
      if (resolved case Err<VisionModelTarget>(:final failure)) {
        return Err<String>(failure);
      }
      final target = resolved.value;
      if (target.localPort == null) {
        final label = 'cloud:${target.providerId}';
        if (!allowRemote || remoteRecipient != label) {
          return err<String>(FailureCode.forbidden, '远程视觉未授权');
        }
      }
      final adapter = OpenAiCompatibleVisionAdapter.withRequest(
        _requestFor((
          providerId: target.providerId,
          baseUrl: target.baseUrl,
          apiKey: target.apiKey,
          localPort: target.localPort,
        ), request),
      );
      MediaCallMeter? meter;
      if (usage != null && usageRecorderFor != null) {
        final recorder = usageRecorderFor(
          ownerId: ownerId,
          ai: AiId.parse(aiProfileId),
        );
        meter = _mediaCallMeter(
          recorder: recorder,
          clock: clock,
          requestId: usage.requestId,
          taskId: usage.taskId,
          capability: 'vision',
          origin: usage.origin,
          budgetLayer: usage.budgetLayer,
          allowDegradedLayer: usage.allowDegradedLayer,
          backend: target.localPort == null ? 'cloud' : 'hostLocal',
          providerId: target.providerId,
          model: target.model,
          digestContent: _visionDigestContent(
            providerId: target.providerId,
            model: target.model,
            mime: mime,
            imageBytes: bytes,
          ),
          bounds: <UsageBound>[_visionImagesBound()],
        );
      }
      return adapter.describe(
        baseUrl: Uri.parse(target.baseUrl),
        apiKey: target.apiKey,
        model: target.model,
        imageBytes: bytes,
        mime: mime,
        usage: meter,
      );
    };

/// TTS 绑定接缝：有绑定 → 该 Provider 的真适配器；无绑定 → `Ok(null)` 走旧路径。
TtsBindingResolver ttsBindingResolverFor({
  required Database database,
  required ColumnCipher cipher,
  required UrlGuard urlGuard,
  required Clock clock,
  MediaHttpRequest? request,
}) => (ai) async {
  final owner = await _ownerOfAi(database, ai);
  if (owner == null) return const Ok<TtsAdapterBinding?>(null);
  final binding = await BindingMatrix.forOwner(
    owner,
    database,
  ).resolve(ai, ProviderCapability.tts);
  if (binding case Err<ResolvedBinding>(:final failure)) {
    if (failure.code == FailureCode.notFound) {
      return const Ok<TtsAdapterBinding?>(null);
    }
    return Err<TtsAdapterBinding?>(failure);
  }
  final resolved = await _credentialFor(
    owner: owner,
    providerId: binding.value.providerId,
    database: database,
    cipher: cipher,
    urlGuard: urlGuard,
    clock: clock,
    capabilityLabel: '语音合成',
  );
  if (resolved case Err<_MediaTarget>(:final failure)) {
    return Err<TtsAdapterBinding?>(failure);
  }
  final target = resolved.value;
  return Ok<TtsAdapterBinding?>(
    TtsAdapterBinding(
      providerId: target.providerId,
      model: binding.value.model,
      backend: target.localPort == null ? 'cloud' : 'hostLocal',
      adapter: OpenAiCompatibleTtsAdapter(
        request: _requestFor(target, request),
        resolveConfig: (_) async => Ok<VoiceVendorConfig>(
          VoiceVendorConfig(baseUrl: target.baseUrl, apiKey: target.apiKey),
        ),
      ),
    ),
  );
};

/// ASR 绑定接缝：有绑定 → 该 Provider 的真适配器；无绑定 → `Ok(null)`。
AsrBindingResolver asrBindingResolverFor({
  required Database database,
  required ColumnCipher cipher,
  required UrlGuard urlGuard,
  required Clock clock,
  MediaHttpRequest? request,
}) => (ai) async {
  final owner = await _ownerOfAi(database, ai);
  if (owner == null) return const Ok<AsrAdapterBinding?>(null);
  final binding = await BindingMatrix.forOwner(
    owner,
    database,
  ).resolve(ai, ProviderCapability.asr);
  if (binding case Err<ResolvedBinding>(:final failure)) {
    if (failure.code == FailureCode.notFound) {
      return const Ok<AsrAdapterBinding?>(null);
    }
    return Err<AsrAdapterBinding?>(failure);
  }
  final resolved = await _credentialFor(
    owner: owner,
    providerId: binding.value.providerId,
    database: database,
    cipher: cipher,
    urlGuard: urlGuard,
    clock: clock,
    capabilityLabel: '语音识别',
  );
  if (resolved case Err<_MediaTarget>(:final failure)) {
    return Err<AsrAdapterBinding?>(failure);
  }
  final target = resolved.value;
  return Ok<AsrAdapterBinding?>(
    AsrAdapterBinding(
      providerId: target.providerId,
      model: binding.value.model,
      backend: target.localPort == null ? 'cloud' : 'hostLocal',
      adapter: OpenAiCompatibleAsrAdapter(
        request: _requestFor(target, request),
        resolveConfig: (_) async => Ok<VoiceVendorConfig>(
          VoiceVendorConfig(baseUrl: target.baseUrl, apiKey: target.apiKey),
        ),
        provider: target.providerId,
        model: binding.value.model,
      ),
    ),
  );
};

/// 远程 embedding 的独立授权：与每 AI 语义开关、embedding 绑定分开，
/// 缺省（null）或返回 false 时绝不把 query/候选正文发给 Provider。
/// 本机登记端口（`localPort != null`）只发本机，不受此授权约束。
typedef RemoteEmbeddingAuthorization =
    Future<bool> Function(String owner, AiId ai);

/// 记忆语义检索：有 embedding 绑定且另有远程授权时走 Provider 向量排序；
/// 无绑定、无授权或失败时回退 [localFallback]（现有本地 Kurolace），都不行
/// 则抛错让上层保持最新优先。云端 Provider 的 query/候选正文是明文外发，
/// 因此**没有独立授权时一律不走云端**；本地 Kurolace 仍是默认路径。
///
/// T4：`OwnerSemanticMemory` 通过 `contextualTaskRanker` 传入由源消息派生的
/// 可信 task/attempt id；注入 [usageRecorderFor] 时在适配器出站边界计量。
/// 预算拒绝/未知（返回 Err）与远端未授权（throw）都走既有本地回退。
ContextualTaskMemorySemanticRanker embeddingRankFor({
  required Database database,
  required ColumnCipher cipher,
  required UrlGuard urlGuard,
  required Clock clock,
  MediaHttpRequest? request,
  RemoteEmbeddingAuthorization? remoteAuthorized,
  Future<List<int>> Function(String query, List<String> candidates)?
  localFallback,
  MediaUsageRecorderResolver? usageRecorderFor,
}) {
  Future<Result<List<List<double>>>> embedTexts({
    required String owner,
    required AiId ai,
    required List<String> texts,
    String? taskId,
    String? requestId,
  }) async {
    final binding = await BindingMatrix.forOwner(
      owner,
      database,
    ).resolve(ai, ProviderCapability.embedding);
    if (binding case Err<ResolvedBinding>()) {
      return err<List<List<double>>>(FailureCode.modelUnavailable, '嵌入模型未配置');
    }
    final resolved = await _credentialFor(
      owner: owner,
      providerId: binding.value.providerId,
      database: database,
      cipher: cipher,
      urlGuard: urlGuard,
      clock: clock,
      capabilityLabel: '嵌入',
    );
    if (resolved case Err<_MediaTarget>(:final failure)) {
      return Err<List<List<double>>>(failure);
    }
    final target = resolved.value;
    // 云端 embedding 会把记忆/查询正文以明文发给第三方；必须另有独立
    // 授权。未授权时抛给 rank 的 catch，走本地 Kurolace 或最新优先。
    if (target.localPort == null) {
      final authorized = remoteAuthorized;
      if (authorized == null || !await authorized(owner, ai)) {
        throw StateError('remote embedding not authorized');
      }
    }
    MediaCallMeter? meter;
    if (usageRecorderFor != null && taskId != null && requestId != null) {
      final recorder = usageRecorderFor(ownerId: owner, ai: ai);
      // Conservative provable upper bound for input tokens: every byte-level
      // BPE token covers at least one UTF-8 byte, so tokens <= input bytes.
      var totalBytes = 0;
      for (final text in texts) {
        totalBytes += utf8.encode(text).length;
      }
      meter = _mediaCallMeter(
        recorder: recorder,
        clock: clock,
        requestId: requestId,
        taskId: taskId,
        capability: 'embedding',
        origin: 'owner',
        budgetLayer: BudgetLayer.b2DeepChat.name,
        allowDegradedLayer: true,
        backend: target.localPort == null ? 'cloud' : 'hostLocal',
        providerId: target.providerId,
        model: binding.value.model,
        digestContent: <String, Object?>{
          'v': 1,
          'capability': 'embedding',
          'provider': target.providerId,
          'model': binding.value.model,
          'textHashes': <String>[for (final text in texts) _sha256Hex(text)],
        },
        bounds: <UsageBound>[
          UsageBound(
            itemKey: 'total_tokens',
            metric: 'tokens',
            unit: 'token',
            maxQuantity: BigInt.from(totalBytes),
            proofKind: 'request_bytes',
            proofVersion: 'embedding-utf8-bytes-v1',
          ),
        ],
      );
    }
    return OpenAiCompatibleEmbeddingAdapter.withRequest(
      _requestFor(target, request),
    ).embed(
      baseUrl: Uri.parse(target.baseUrl),
      apiKey: target.apiKey,
      model: binding.value.model,
      texts: texts,
      usage: meter,
    );
  }

  final provider = EmbeddingMemoryRanker(
    embedTexts: ({required owner, required ai, required texts}) =>
        embedTexts(owner: owner, ai: ai, texts: texts),
    embedTextsWithTask:
        ({
          required owner,
          required ai,
          required texts,
          String? taskId,
          String? requestId,
        }) => embedTexts(
          owner: owner,
          ai: ai,
          texts: texts,
          taskId: taskId,
          requestId: requestId,
        ),
  );
  return (owner, ai, query, candidates, {String? taskId, String? requestId}) async {
    try {
      return await provider.rank(
        owner,
        ai,
        query,
        candidates,
        taskId: taskId,
        requestId: requestId,
      );
    } on Object {
      final fallback = localFallback;
      if (fallback == null) rethrow;
      return fallback(query, candidates);
    }
  };
}
