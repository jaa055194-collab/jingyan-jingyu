/// CR-01 灵魂画布值对象与可选 AI 参与端口。
///
/// 本片只提供同步源和可信内部 AI 笔画写入口；端口默认未装配，不自动调用，
/// 不代表已经接入模型或工具，也不伪造 AI 作画结果。
library;

import 'package:jingyu_core/jingyu_core.dart';

/// 一个画布坐标点。有限数值校验由服务层统一执行。
final class CanvasPoint {
  const CanvasPoint({required this.x, required this.y});

  final num x;
  final num y;
}

/// 一笔待写入的内容；服务层负责校验后再加密落库。
final class CanvasStrokeInput {
  const CanvasStrokeInput({
    required this.clientStrokeId,
    required this.color,
    required this.tool,
    required this.points,
  });

  final String clientStrokeId;
  final String color;
  final String tool;
  final List<CanvasPoint> points;
}

/// 可选 AI 参与者所需的只读上下文。
final class CanvasAiParticipationRequest {
  const CanvasAiParticipationRequest({
    required this.ownerAccountId,
    required this.aiAccountId,
    required this.sessionId,
    required this.participation,
    required this.recentStrokes,
  });

  final String ownerAccountId;
  final String aiAccountId;
  final String sessionId;
  final String participation;
  final List<Map<String, Object?>> recentStrokes;
}

/// 真正作画所需的模型/工具端口，由上层显式注入。
///
/// 服务不会在人写笔画后自动调用此端口；perStroke/turn 只是供未来桥接层
/// 决定调用时机的设置，可信内部调用仍须通过 recordAiStroke 落笔。
abstract interface class CanvasAiParticipant {
  Future<Result<List<CanvasStrokeInput>>> participate(
    CanvasAiParticipationRequest request,
  );
}

/// 显式不可用实现，供需要非空端口的装配方使用；不会生成伪笔画。
final class UnavailableCanvasAiParticipant implements CanvasAiParticipant {
  const UnavailableCanvasAiParticipant();

  @override
  Future<Result<List<CanvasStrokeInput>>> participate(
    CanvasAiParticipationRequest request,
  ) async => err(FailureCode.unavailable, 'Canvas AI participant unavailable');
}
