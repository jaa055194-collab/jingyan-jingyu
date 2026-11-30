/// 视觉理解（阶段七，FR-33、AC-13）。
///
/// 原帧默认不落盘、不外发；只有客户端脱敏（人脸像素化/去元数据/降采样）后的
/// 单帧才进入 [VisionUnderstanding]。画面理解是临时上下文，不落历史、不作事实。
library;

import 'package:jingyu_core/jingyu_core.dart';

/// 一次画面理解结果；[evidence] 固定为“画面理解，未经事实核验”。
class VisionDescription {
  const VisionDescription({required this.summary, this.evidence = visualEvidence});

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

/// 诚实降级：视觉模型未配置/不可用时返回 modelUnavailable，通话仍可纯语音。
class UnavailableVisionUnderstanding implements VisionUnderstanding {
  const UnavailableVisionUnderstanding();

  @override
  Future<Result<VisionDescription>> describe({
    required List<int> imageBytes,
    required String mime,
  }) async => err<VisionDescription>(
    FailureCode.modelUnavailable,
    '视觉理解未配置',
  );
}

/// 默认装配入口：本切片视觉理解管线已就绪（guard → describe → 临时上下文），
/// 但宿主尚未配置视觉模型，因此默认装配如实返回不可用实现。
///
/// 未配置时通话仍可纯语音；`call.vision` 会收到
/// `vision{enabled:true,evidence:'unavailable'}`，绝不伪造描述、不外发原始帧。
VisionUnderstanding? buildVisionUnderstanding() =>
    const UnavailableVisionUnderstanding();
