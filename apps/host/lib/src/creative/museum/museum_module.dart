/// CR-10 记忆博物馆认证 HTTP 模块。
///
/// HTTP 只提供 owner 视角：POST 展品固定走 `proposeByOwner`，请求体不能伪造
/// proposedBy=ai；AI 提议只能经可信内部服务方法进入。墙面 viewer 不接受客户端
/// 参数，避免以 `viewer=owner` 越权读取 ownerOnly 之外的语义或伪装 AI。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'museum_service.dart';

/// 挂载博物馆管理、墙面、批准与撤下路由。
final class MuseumModule extends HostModule {
  MuseumModule({required this.service, required this.authenticate});

  final MuseumService service;
  final Authenticator authenticate;

  @override
  String get name => 'museum';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<MuseumService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(
      Routes.museumExhibits,
      (request) => _handle(request, _Action.list),
    );
    router.post(
      Routes.museumExhibits,
      (request) => _handle(request, _Action.propose),
    );
    router.get(Routes.museumWall, (request) => _handle(request, _Action.wall));
    router.post(
      Routes.museumExhibitApprove,
      (request) => _handle(request, _Action.approve),
    );
    router.post(
      Routes.museumExhibitRemove,
      (request) => _handle(request, _Action.remove),
    );
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid museum input'),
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
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final aiAccountId = request.pathParams['aiId'] ?? '';
    final exhibitId = request.pathParams['exhibitId'] ?? '';
    switch (action) {
      case _Action.list:
        if (!_bodyless(request)) return _invalid();
        return _listResponse(
          await service.listExhibits(
            ownerAccountId: owner,
            aiAccountId: aiAccountId,
          ),
        );
      case _Action.propose:
        final body = request.jsonObject().valueOrNull;
        const fields = {
          'sourceKind',
          'sourceId',
          'sourceConfirmed',
          'caption',
          'privacy',
        };
        if (body == null ||
            body.length != fields.length ||
            body.keys.any((key) => !fields.contains(key)) ||
            body['sourceKind'] is! String ||
            body['sourceId'] is! String ||
            body['sourceConfirmed'] is! bool ||
            body['caption'] is! String ||
            body['privacy'] is! String) {
          return _invalid();
        }
        return _exhibitResponse(
          await service.proposeByOwner(
            ownerAccountId: owner,
            aiAccountId: aiAccountId,
            sourceKind: body['sourceKind']! as String,
            sourceId: body['sourceId']! as String,
            sourceConfirmed: body['sourceConfirmed']! as bool,
            caption: body['caption']! as String,
            privacy: body['privacy']! as String,
          ),
        );
      case _Action.wall:
        if (!_bodyless(request)) return _invalid();
        return _listResponse(
          await service.listWallFor(
            ownerAccountId: owner,
            aiAccountId: aiAccountId,
            viewer: MuseumViewer.owner,
          ),
        );
      case _Action.approve:
        if (!_bodyless(request)) return _invalid();
        return _exhibitResponse(
          await service.approve(ownerAccountId: owner, exhibitId: exhibitId),
        );
      case _Action.remove:
        if (!_bodyless(request)) return _invalid();
        return _exhibitResponse(
          await service.remove(ownerAccountId: owner, exhibitId: exhibitId),
        );
    }
  }

  HostResponse _listResponse(Result<List<Map<String, Object?>>> result) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return _success({'items': result.value});
  }

  HostResponse _exhibitResponse(Result<Map<String, Object?>> result) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return _success({'exhibit': result.value});
  }

  HostResponse _success(Map<String, Object?> json) => HostResponse(
    200,
    json: json,
    headers: const {'Cache-Control': 'no-store'},
  );
}

enum _Action { list, propose, wall, approve, remove }
