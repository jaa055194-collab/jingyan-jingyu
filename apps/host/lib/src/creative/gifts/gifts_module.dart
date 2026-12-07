/// CR-09 生成式礼物认证 HTTP 模块。
///
/// owner/recipient 只取认证主体；pipeline 与模块内 [Authenticator] 必须得到同一
/// 账号和设备。请求体不能传 owner、actor、审批状态、投递时间或验证标记，也不能关闭
/// approvalRequired。跨 owner 的状态变更由服务统一按 404 处理。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'gifts_service.dart';

/// 挂载生成式礼物路由，不产生真实图像。
final class GiftsModule extends HostModule {
  GiftsModule({required this.service, required this.authenticate});

  final GiftsService service;
  final Authenticator authenticate;

  @override
  String get name => 'gifts';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<GiftsService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.gifts, (request) => _handle(request, _Action.list));
    router.post(Routes.gifts, (request) => _handle(request, _Action.register));
    router.get(Routes.gift, (request) => _handle(request, _Action.get));
    router.post(
      Routes.giftApprove,
      (request) => _handle(request, _Action.approve),
    );
    router.post(
      Routes.giftReject,
      (request) => _handle(request, _Action.reject),
    );
    router.post(
      Routes.giftTransfer,
      (request) => _handle(request, _Action.transfer),
    );
    router.post(
      Routes.giftAccept,
      (request) => _handle(request, _Action.accept),
    );
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid gift input'),
  );

  HostResponse _unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  bool _bodyless(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body == null &&
        (length == null || int.tryParse(length) == 0) &&
        !request.headers.containsKey('transfer-encoding');
  }

  Future<String?> _currentAccount(HostRequest request) async {
    final current = await authenticate(request);
    final header = request.headers['authorization'];
    final bearer = header != null && header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if (current == null ||
        bearer.isEmpty ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return null;
    }
    return current.accountId;
  }

  Map<String, Object?>? _body(
    HostRequest request, {
    required Set<String> allowed,
    required Set<String> required,
  }) {
    final body = request.jsonObject().valueOrNull;
    if (body == null ||
        body.keys.any((key) => !allowed.contains(key)) ||
        required.any((key) => !body.containsKey(key))) {
      return null;
    }
    return body;
  }

  Future<HostResponse> _handle(HostRequest request, _Action action) async {
    final account = await _currentAccount(request);
    if (account == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final giftId = request.pathParams['giftId'] ?? '';
    switch (action) {
      case _Action.list:
        if (!_bodyless(request)) return _invalid();
        final result = await service.list(accountId: account);
        if (result.isErr) return HostResponse.failure(result.failureOrNull!);
        return _success({
          'items': result.value,
          'generated': true,
          'generatedLabel': GiftsService.generatedLabel,
          'generationVerified':
              result.value.isNotEmpty &&
              result.value.every((gift) => gift['generationVerified'] == true),
          'deliveryVerified': false,
        });
      case _Action.register:
        const required = {'aiAccountId', 'kind', 'payloadRef', 'title'};
        const policyFlags = {
          'realPersonPortrait',
          'publicFigure',
          'minor',
          'impersonation',
        };
        final body = _body(
          request,
          allowed: {...required, ...policyFlags},
          required: required,
        );
        if (body == null ||
            body['aiAccountId'] is! String ||
            body['kind'] is! String ||
            body['payloadRef'] is! String ||
            body['title'] is! String ||
            policyFlags.any(
              (key) => body.containsKey(key) && body[key] is! bool,
            )) {
          return _invalid();
        }
        return _giftResponse(
          await service.register(
            ownerAccountId: account,
            aiAccountId: body['aiAccountId']! as String,
            kind: body['kind']! as String,
            payloadRef: body['payloadRef']! as String,
            title: body['title']! as String,
            realPersonPortrait: (body['realPersonPortrait'] as bool?) ?? false,
            publicFigure: (body['publicFigure'] as bool?) ?? false,
            minor: (body['minor'] as bool?) ?? false,
            impersonation: (body['impersonation'] as bool?) ?? false,
          ),
        );
      case _Action.get:
        if (!_bodyless(request)) return _invalid();
        return _giftResponse(
          await service.get(accountId: account, giftId: giftId),
        );
      case _Action.approve:
        if (!_bodyless(request)) return _invalid();
        return _giftResponse(
          await service.approve(ownerAccountId: account, giftId: giftId),
        );
      case _Action.reject:
        if (!_bodyless(request)) return _invalid();
        return _giftResponse(
          await service.reject(ownerAccountId: account, giftId: giftId),
        );
      case _Action.transfer:
        final body = _body(
          request,
          allowed: const {'toAccountId'},
          required: const {'toAccountId'},
        );
        if (body == null || body['toAccountId'] is! String) return _invalid();
        return _giftResponse(
          await service.transfer(
            ownerAccountId: account,
            giftId: giftId,
            toAccountId: body['toAccountId']! as String,
          ),
        );
      case _Action.accept:
        if (!_bodyless(request)) return _invalid();
        return _giftResponse(
          await service.accept(accountId: account, giftId: giftId),
        );
    }
  }

  HostResponse _giftResponse(Result<Map<String, Object?>> result) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return _success({
      'gift': result.value,
      'generated': true,
      'generatedLabel': GiftsService.generatedLabel,
      'generationVerified': result.value['generationVerified'] == true,
      'deliveryVerified': false,
    });
  }

  HostResponse _success(Map<String, Object?> json) => HostResponse(
    200,
    json: json,
    headers: const {'Cache-Control': 'no-store'},
  );
}

enum _Action { list, register, get, approve, reject, transfer, accept }
