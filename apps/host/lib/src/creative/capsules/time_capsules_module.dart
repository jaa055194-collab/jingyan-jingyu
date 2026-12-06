import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../runtime/single_flight_tick.dart';
import 'time_capsule_service.dart';

/// 时间胶囊模块：登记服务、挂载认证 HTTP 路由、驱动 30s 到期投递 tick。
///
/// 认证策略：Pipeline 先填 principal；每个 handler 再用 [Authenticator] 复核
/// token 对应账号/设备仍然有效，且与 principal 一致；owner/actor 一律取自认证
/// 主体，绝不信任请求体。
///
/// 路由（全部需登录、按 owner 隔离）：
/// * `GET /time-capsules` → 本人列表（仅元数据，无正文）
/// * `POST /time-capsules` → 新建
/// * `DELETE /time-capsules/{capsuleId}` → 取消（仅未到期 sealed）
/// * `GET /time-capsules/{capsuleId}/content` → 到期后本人解密读取
class TimeCapsulesModule extends HostModule {
  TimeCapsulesModule({
    required this.service,
    required this.authenticate,
    this.tickInterval = const Duration(seconds: 30),
    this.enableTimer = true,
  });

  final TimeCapsuleService service;
  final Authenticator authenticate;

  /// 投递 tick 间隔；默认 30s。测试用 FakeClock 直接调用投递，不依赖真实时间。
  final Duration tickInterval;

  /// 默认装配启用；模块单测可关掉，避免真实计时器干扰。
  final bool enableTimer;
  Timer? _timer;
  final SingleFlightTick _deliveryTick = SingleFlightTick(
    'time_capsules.deliverDue',
  );

  @override
  String get name => 'time_capsules';

  @override
  List<String> get dependsOn => const ['storage', 'messages', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<TimeCapsuleService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.timeCapsules, _list);
    router.post(Routes.timeCapsules, _create);
    router.delete(Routes.timeCapsule, _cancel);
    router.get(Routes.timeCapsuleContent, _content);
  }

  @override
  Future<void> start() async {
    if (!enableTimer) return;
    _timer = Timer.periodic(tickInterval, (_) {
      unawaited(_deliveryTick.run(service.deliverDue));
    });
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
  }

  /// 复核 bearer 仍有效且与 Pipeline principal 一致；否则 401。
  Future<Principal?> _current(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return null;
    final current = await authenticate(request);
    if (current == null ||
        current.accountId != principal.accountId ||
        current.deviceId != principal.deviceId) {
      return null;
    }
    return current;
  }

  static HostResponse _bad(String message) =>
      HostResponse.failure(Failure(FailureCode.invalidArgument, message));

  static HostResponse _unauthorized() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  static bool _noExtras(HostRequest request) =>
      request.body == null && request.query.isEmpty;

  static bool _validId(String value) {
    try {
      validateId(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  Future<HostResponse> _list(HostRequest request) async {
    final current = await _current(request);
    if (current == null) return _unauthorized();
    if (!_noExtras(request)) return _bad('Invalid query');
    final result = await service.list(ownerAccountId: current.accountId);
    return HostResponse.fromResult(
      result,
      (capsules) => {
        'capsules': capsules,
        'now': service.clock.now().toUtc().toIso8601String(),
      },
    );
  }

  Future<HostResponse> _create(HostRequest request) async {
    final current = await _current(request);
    if (current == null) return _unauthorized();
    if (request.query.isNotEmpty || request.body == null) {
      return _bad('Invalid body');
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    const fields = {'aiAccountId', 'content', 'openAt'};
    if (json.length != fields.length ||
        json.keys.any((key) => !fields.contains(key)) ||
        json['aiAccountId'] is! String ||
        json['content'] is! String ||
        json['openAt'] is! String) {
      return _bad('Invalid capsule input');
    }
    final openAt = DateTime.tryParse(json['openAt']! as String);
    if (openAt == null) return _bad('Invalid openAt');
    final result = await service.create(
      ownerAccountId: current.accountId,
      aiAccountId: json['aiAccountId']! as String,
      content: json['content']! as String,
      openAt: openAt,
    );
    return HostResponse.fromResult(result, (capsule) => {'capsule': capsule});
  }

  Future<HostResponse> _cancel(HostRequest request) async {
    final current = await _current(request);
    if (current == null) return _unauthorized();
    final capsuleId = request.pathParams['capsuleId'] ?? '';
    if (!_validId(capsuleId)) return _bad('Invalid capsule id');
    if (!_noExtras(request)) return _bad('Invalid query');
    final result = await service.cancel(
      ownerAccountId: current.accountId,
      capsuleId: capsuleId,
    );
    return HostResponse.fromResult(
      result,
      (_) => {'id': capsuleId, 'status': 'cancelled'},
    );
  }

  Future<HostResponse> _content(HostRequest request) async {
    final current = await _current(request);
    if (current == null) return _unauthorized();
    final capsuleId = request.pathParams['capsuleId'] ?? '';
    if (!_validId(capsuleId)) return _bad('Invalid capsule id');
    if (!_noExtras(request)) return _bad('Invalid query');
    final result = await service.readContent(
      ownerAccountId: current.accountId,
      capsuleId: capsuleId,
    );
    return HostResponse.fromResult(result);
  }
}
