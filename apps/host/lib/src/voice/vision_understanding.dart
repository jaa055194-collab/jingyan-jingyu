/// 视觉理解（阶段七，FR-33、AC-13；M05 `vision` 能力的真实宿主消费者）。
///
/// 原帧默认不落盘、不外发；只有客户端脱敏（人脸像素化/去元数据/降采样）后的
/// 单帧才进入 [VisionUnderstanding]。画面理解是临时上下文，不落历史、不作事实。
///
/// 分层：本文件只定义端口与纯数据（不 import 其它 host 模块）；绑定/凭据/
/// 出站 URL 解析由 composition 在请求时完成并注入，因此没有任何厂商 key 或
/// 绑定判断跑在语音模块里。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// 一次画面理解结果；[evidence] 固定为“画面理解，未经事实核验”。
class VisionDescription {
  const VisionDescription({
    required this.summary,
    this.evidence = visualEvidence,
  });

  static const String visualEvidence = '视觉理解（未经事实核验）';

  final String summary;
  final String evidence;

  Map<String, Object?> toJson() => {'summary': summary, 'evidence': evidence};
}

/// 画面理解端口；未配置视觉模型时用 [UnavailableVisionUnderstanding]。
abstract interface class VisionUnderstanding {
  Future<Result<VisionDescription>> describe({
    required List<int> imageBytes,
    required String mime,
  });
}

/// 增量上下文端口：真实实现按 owner/AI 解析绑定；旧实现/假实现无需改动。
///
/// [ownerAccountId]/[ai] 是可信调用上下文（通话会话 principal + 目标 AI），
/// 绝不来自请求体。
abstract interface class ContextualVisionUnderstanding
    implements VisionUnderstanding {
  Future<Result<VisionDescription>> describeFor({
    required AccountId ownerAccountId,
    required AiId ai,
    required List<int> imageBytes,
    required String mime,
  });
}

/// 诚实降级：视觉模型未配置/不可用时返回 modelUnavailable，通话仍可纯语音。
class UnavailableVisionUnderstanding implements VisionUnderstanding {
  const UnavailableVisionUnderstanding();

  @override
  Future<Result<VisionDescription>> describe({
    required List<int> imageBytes,
    required String mime,
  }) async => err<VisionDescription>(FailureCode.modelUnavailable, '视觉理解未配置');
}

/// 请求时解析出的厂商接入点；[apiKey] 只在宿主内存里存在，[toString] 永远脱敏。
///
/// [localPort] 非空表示这是已登记的本机模型端口（`http://127.0.0.1:<port>/v1`），
/// 由 composition 用既有 NFR-05 窄例外构造受控传输；云端为 null。
final class VisionModelTarget {
  const VisionModelTarget({
    required this.providerId,
    required this.model,
    required this.baseUrl,
    required this.apiKey,
    this.localPort,
  });

  final String providerId;
  final String model;
  final String baseUrl;
  final String apiKey;
  final int? localPort;

  @override
  String toString() => 'VisionModelTarget($providerId, $model, <redacted>)';
}

/// 可信解析边界：owner/AI 来自会话上下文，返回该 AI 的视觉绑定 + 凭据 +
/// 已通过出站校验的 base URL。由 composition 提供（绑定矩阵 + provider 注册表）。
typedef VisionTargetResolver =
    Future<Result<VisionModelTarget>> Function({
      required AccountId owner,
      required AiId ai,
    });

/// 厂商视觉调用端口（纯回调，不绑定具体适配器实现）。
typedef VisionDescribeCall =
    Future<Result<String>> Function({
      required VisionModelTarget target,
      required List<int> imageBytes,
      required String mime,
    });

/// T4 metering identity for one vision provider attempt. Trusted call-site
/// context (owner, AI, task and attempt ids); never sourced from request text.
final class VisionUsageRequest {
  const VisionUsageRequest({
    required this.ownerId,
    required this.ai,
    required this.requestId,
    required this.taskId,
    required this.origin,
    required this.budgetLayer,
    this.allowDegradedLayer = false,
  });

  final String ownerId;
  final AiId ai;
  final String requestId;
  final String taskId;
  final String origin;
  final String budgetLayer;

  /// Trusted gateway policy: B2 degraded still serves the owner's private chat.
  final bool allowDegradedLayer;
}

/// 计量版厂商视觉调用：composition 在该回调内构建计量计划并交给适配器。
typedef VisionDescribeCallWithUsage =
    Future<Result<String>> Function({
      required VisionModelTarget target,
      required List<int> imageBytes,
      required String mime,
      required VisionUsageRequest usage,
    });

/// 可选计量端口：仅真实 composition 实现；测试 Fake 继续只实现旧接口。
abstract interface class MeteredContextualVisionUnderstanding
    implements ContextualVisionUnderstanding {
  Future<Result<VisionDescription>> describeForMetered({
    required AccountId ownerAccountId,
    required AiId ai,
    required List<int> imageBytes,
    required String mime,
    required VisionUsageRequest usage,
  });
}

/// 真实消费者实现：校验帧边界 → 解析绑定 → 调厂商适配器 → 返回临时描述。
///
/// 兼容既有 [VisionUnderstanding.describe]：没有 AI 上下文时无法解析绑定，
/// 因此诚实返回不可用；通话路径走 [describeFor]。
final class BindingVisionUnderstanding
    implements MeteredContextualVisionUnderstanding {
  BindingVisionUnderstanding({
    required this.targets,
    required this.describeImage,
    this.describeImageMetered,
  });

  final VisionTargetResolver targets;
  final VisionDescribeCall describeImage;

  /// Optional metered vendor call; when omitted, the legacy unmetered callback
  /// is used (keeps fakes/old assemblies working).
  final VisionDescribeCallWithUsage? describeImageMetered;

  static const int maxImageBytes = 2 * 1024 * 1024;

  @override
  Future<Result<VisionDescription>> describe({
    required List<int> imageBytes,
    required String mime,
  }) async =>
      err<VisionDescription>(FailureCode.modelUnavailable, '视觉理解缺少调用上下文');

  @override
  Future<Result<VisionDescription>> describeFor({
    required AccountId ownerAccountId,
    required AiId ai,
    required List<int> imageBytes,
    required String mime,
  }) async {
    if (imageBytes.isEmpty ||
        imageBytes.length > maxImageBytes ||
        !voiceVisionMimeTypes.contains(mime)) {
      return err<VisionDescription>(FailureCode.invalidArgument, '视觉理解请求参数非法');
    }
    final resolved = await targets(owner: ownerAccountId, ai: ai);
    if (resolved case Err<VisionModelTarget>(:final failure)) {
      return Err<VisionDescription>(failure);
    }
    final target = resolved.value;
    final described = await describeImage(
      target: target,
      imageBytes: imageBytes,
      mime: mime,
    );
    if (described case Err<String>(:final failure)) {
      return Err<VisionDescription>(failure);
    }
    final summary = described.value.trim();
    if (summary.isEmpty) {
      return err<VisionDescription>(
        FailureCode.modelUnavailable,
        '视觉理解未返回可用描述',
      );
    }
    return Ok<VisionDescription>(VisionDescription(summary: summary));
  }

  @override
  Future<Result<VisionDescription>> describeForMetered({
    required AccountId ownerAccountId,
    required AiId ai,
    required List<int> imageBytes,
    required String mime,
    required VisionUsageRequest usage,
  }) async {
    if (usage.ownerId != ownerAccountId.value || usage.ai != ai) {
      return err<VisionDescription>(FailureCode.invalidArgument, '视觉理解计量上下文不匹配');
    }
    if (imageBytes.isEmpty ||
        imageBytes.length > maxImageBytes ||
        !voiceVisionMimeTypes.contains(mime)) {
      return err<VisionDescription>(FailureCode.invalidArgument, '视觉理解请求参数非法');
    }
    final resolved = await targets(owner: ownerAccountId, ai: ai);
    if (resolved case Err<VisionModelTarget>(:final failure)) {
      return Err<VisionDescription>(failure);
    }
    final target = resolved.value;
    final metered = describeImageMetered;
    final described = metered == null
        ? await describeImage(
            target: target,
            imageBytes: imageBytes,
            mime: mime,
          )
        : await metered(
            target: target,
            imageBytes: imageBytes,
            mime: mime,
            usage: usage,
          );
    if (described case Err<String>(:final failure)) {
      return Err<VisionDescription>(failure);
    }
    final summary = described.value.trim();
    if (summary.isEmpty) {
      return err<VisionDescription>(
        FailureCode.modelUnavailable,
        '视觉理解未返回可用描述',
      );
    }
    return Ok<VisionDescription>(VisionDescription(summary: summary));
  }
}

/// 默认装配入口：composition 注入绑定解析与厂商调用；未配置时通话仍可纯语音。
VisionUnderstanding buildVisionUnderstanding({
  required VisionTargetResolver targets,
  required VisionDescribeCall describeImage,
  VisionDescribeCallWithUsage? describeImageMetered,
}) => BindingVisionUnderstanding(
  targets: targets,
  describeImage: describeImage,
  describeImageMetered: describeImageMetered,
);
