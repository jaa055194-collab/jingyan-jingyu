import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'owner_noreply.dart';

/// Owner-scoped per-item unanswered counters and per-item pause.
///
/// The read route is GET only; the three POST routes are the explicit
/// recording and resume entry points. Every response is
/// `Cache-Control: no-store` and nothing here touches a global switch.
final class OwnerNoReplyModule extends HostModule {
  OwnerNoReplyModule(this.noreply, this.authenticate);
  final OwnerNoReply noreply;
  final Authenticator authenticate;

  @override
  String get name => 'owner_noreply';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  static final _itemId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid no-reply input'),
  );

  Future<({String owner, String aiId})?> _identity(HostRequest request) async {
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
    try {
      return (
        owner: current.accountId,
        aiId: validateId(request.pathParams['aiId'] ?? '', kind: 'ai'),
      );
    } on FormatException {
      return null;
    }
  }

  bool _bodyless(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body == null &&
        (length == null || int.tryParse(length) == 0) &&
        !request.headers.containsKey('transfer-encoding');
  }

  HostResponse _respond(Result<Map<String, Object?>> result) => result.isOk
      ? HostResponse(
          200,
          json: result.value,
          headers: const {'Cache-Control': 'no-store'},
        )
      : HostResponse.failure(result.failureOrNull!);

  ({String sourceKind, String itemId})? _itemBody(HostRequest request) {
    final body = request.body;
    if (body is! Map ||
        body.length != 2 ||
        body['sourceKind'] is! String ||
        body['itemId'] is! String) {
      return null;
    }
    final itemId = body['itemId']! as String;
    if (!_itemId.hasMatch(itemId)) return null;
    return (sourceKind: body['sourceKind']! as String, itemId: itemId);
  }

  Future<HostResponse> _read(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (!_bodyless(request) || request.query.isNotEmpty) return _invalid();
    return _respond(
      await noreply.state(owner: identity.owner, aiId: identity.aiId),
    );
  }

  Future<HostResponse> _delivery(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final item = _itemBody(request);
    if (item == null) return _invalid();
    return _respond(
      await noreply.recordDelivery(
        owner: identity.owner,
        aiId: identity.aiId,
        sourceKind: item.sourceKind,
        itemId: item.itemId,
      ),
    );
  }

  Future<HostResponse> _response(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final body = request.body;
    if (body != null && (body is! Map || body.isNotEmpty)) return _invalid();
    return _respond(
      await noreply.recordResponse(owner: identity.owner, aiId: identity.aiId),
    );
  }

  Future<HostResponse> _resume(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final item = _itemBody(request);
    if (item == null) return _invalid();
    return _respond(
      await noreply.resume(
        owner: identity.owner,
        aiId: identity.aiId,
        sourceKind: item.sourceKind,
        itemId: item.itemId,
      ),
    );
  }

  @override
  void mount(Router router) {
    router.get(Routes.aiOwnerNoReply, _read);
    router.post(Routes.aiOwnerNoReplyDelivery, _delivery);
    router.post(Routes.aiOwnerNoReplyResponse, _response);
    router.post(Routes.aiOwnerNoReplyResume, _resume);
  }
}
