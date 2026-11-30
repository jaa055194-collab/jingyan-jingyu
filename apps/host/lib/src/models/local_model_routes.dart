import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../accounts/db_authenticator.dart';
import '../audit/audit_log.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'local_model_service.dart';

/// 本机小模型设置路由。所有操作都以认证主体验证 owner，路由路径不含 aiId：
/// 取该 owner 名下最早注册的 AI 档案（单 AI 是产品默认形态；多 AI 后续可按
/// 档案扩展路径参数）。注册/切换/卸载只改绑定与登记，不影响人格卡或代码。
void mountLocalModelRoutes(
  Router router, {
  required Database db,
  required ColumnCipher cipher,
  required Clock clock,
  required AccountsDomain accounts,
  required AuditLog audit,
}) {
  HostResponse invalid([String message = 'Invalid local model input']) =>
      HostResponse.failure(Failure(FailureCode.invalidArgument, message));

  Future<HostResponse?> authenticate(HostRequest request) async {
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    final session = await accounts.scope(bearer);
    if (session.isErr) return HostResponse.failure(session.failureOrNull!);
    final current = await accounts.authenticate(bearer);
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Authentication required'),
      );
    }
    return null;
  }

  LocalModelService service(HostRequest request) =>
      LocalModelService.forOwner(
        ownerId: request.principal!.accountId,
        db: db,
        cipher: cipher,
        clock: clock,
      );

  bool noBody(HostRequest request) {
    final length = request.headers['content-length'];
    return request.query.isEmpty &&
        request.body == null &&
        (length == null || int.tryParse(length) == 0) &&
        !request.headers.containsKey('transfer-encoding');
  }

  Future<void> record(
    HostRequest request,
    String action,
    LocalModelStatus status,
  ) => audit.record(
    AuditEntry(
      at: clock.now(),
      actorId: request.principal!.accountId,
      action: action,
      targetKind: 'local_model',
      targetId: status.profile.value,
    ),
  );

  router.get(Routes.modelProviderLocalStatus, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    if (!noBody(request)) return invalid();
    return HostResponse.fromResult(
      await service(request).status(),
      (status) => status.toJson(),
    );
  });

  router.put(Routes.modelProviderLocalSetup, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    final body = request.body;
    if (body is! Map<String, Object?> ||
        body.keys.any(
          (key) => !const {'endpointPort', 'model', 'displayName'}.contains(key),
        ) ||
        body['endpointPort'] is! int ||
        body['model'] is! String ||
        (body.containsKey('displayName') && body['displayName'] is! String)) {
      return invalid();
    }
    final result = await service(request).setup(
      endpointPort: body['endpointPort'] as int,
      model: body['model'] as String,
      displayName: body['displayName'] as String? ?? body['model'] as String,
    );
    if (result case Ok<LocalModelStatus>(:final value)) {
      await record(request, 'local_model.setup', value);
    }
    return HostResponse.fromResult(result, (status) => status.toJson());
  });

  router.post(Routes.modelProviderLocalSwitch, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    final body = request.body;
    if (body is! Map<String, Object?> ||
        body.length != 1 ||
        body['backend'] is! String) {
      return invalid();
    }
    final result = await service(
      request,
    ).switchBackend(body['backend'] as String);
    if (result case Ok<LocalModelStatus>(:final value)) {
      await record(request, 'local_model.switch', value);
    }
    return HostResponse.fromResult(result, (status) => status.toJson());
  });

  router.delete(Routes.modelProviderLocal, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    if (!noBody(request)) return invalid();
    final result = await service(request).uninstall();
    if (result case Ok<LocalModelStatus>(:final value)) {
      await record(request, 'local_model.uninstall', value);
    }
    return HostResponse.fromResult(result, (status) => status.toJson());
  });
}
