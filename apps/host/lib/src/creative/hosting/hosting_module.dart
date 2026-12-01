/// CR-08 AI 群主持人认证 HTTP 模块。
///
/// GET/PUT 设置及 GET 记录均只允许当前人类群主；行为评估/记录是可信内部
/// 服务入口，不开放“客户端替 AI 记一条主持行为”的写路由。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'hosting_service.dart';

/// 挂载群主持设置与记录路由。
final class HostingModule extends HostModule {
  HostingModule({required this.service, required this.authenticate});

  final HostingService service;
  final Authenticator authenticate;

  @override
  String get name => 'hosting';

  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'social'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<HostingService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.hosting, (request) => _handle(request, _Action.settings));
    router.put(
      Routes.hosting,
      (request) => _handle(request, _Action.updateSettings),
    );
    router.get(
      Routes.hostingRecords,
      (request) => _handle(request, _Action.records),
    );
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid hosting input'),
  );

  bool _bodyless(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body == null &&
        (length == null || int.tryParse(length) == 0) &&
        !request.headers.containsKey('transfer-encoding');
  }

  Future<String?> _currentOwner(HostRequest request) async {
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

  Future<HostResponse> _handle(HostRequest request, _Action action) async {
    final owner = await _currentOwner(request);
    if (owner == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final conversation = request.pathParams['conversationId'] ?? '';
    switch (action) {
      case _Action.settings:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.getSettings(
            ownerAccountId: owner,
            conversationId: conversation,
          ),
        );
      case _Action.updateSettings:
        final body = request.jsonObject().valueOrNull;
        const allowed = {'enabled', 'dailyCap', 'minIntervalSeconds'};
        if (body == null ||
            body.isEmpty ||
            body.keys.any((key) => !allowed.contains(key)) ||
            (body.containsKey('enabled') && body['enabled'] is! bool) ||
            (body.containsKey('dailyCap') && body['dailyCap'] is! int) ||
            (body.containsKey('minIntervalSeconds') &&
                body['minIntervalSeconds'] is! int)) {
          return _invalid();
        }
        return _response(
          await service.updateSettings(
            ownerAccountId: owner,
            conversationId: conversation,
            enabled: body['enabled'] as bool?,
            dailyCap: body['dailyCap'] as int?,
            minIntervalSeconds: body['minIntervalSeconds'] as int?,
          ),
        );
      case _Action.records:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.listRecords(
            ownerAccountId: owner,
            conversationId: conversation,
          ),
        );
    }
  }

  HostResponse _response(Result<Map<String, Object?>> result) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(
      200,
      json: result.value,
      headers: const {'Cache-Control': 'no-store'},
    );
  }
}

enum _Action { settings, updateSettings, records }
