import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'image_vision_service.dart';

/// Owner-only route for the P5 per-conversation image understanding grant.
///
/// GET reads the current safe state. POST carries exactly one `action`
/// (`set` / `revoke`) with the revision CAS and the disclosure acknowledgement;
/// it never accepts image bytes, captions or model output.
final class OwnerImageVisionModule extends HostModule {
  OwnerImageVisionModule(this.service, this.authenticate);
  final ImageVisionService service;
  final Authenticator authenticate;

  @override
  String get name => 'owner_image_vision';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  static const _setKeys = {
    'action',
    'expectedRevision',
    'enabled',
    'allowRemote',
    'remoteRecipient',
    'acknowledgeDisclosure',
  };
  static const _revokeKeys = {'action', 'expectedRevision'};

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid image vision input'),
  );

  Future<HostResponse> _handle(HostRequest request, {required bool write}) async {
    final current = await authenticate(request);
    final header = request.headers['authorization'];
    final bearer = header != null && header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if (current == null ||
        bearer.isEmpty ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final String aiId;
    try {
      aiId = validateId(request.pathParams['aiId'] ?? '', kind: 'ai');
    } on FormatException {
      return _invalid();
    }
    final owner = current.accountId;
    if (!write) {
      final length = request.headers['content-length'];
      if (request.body != null ||
          (length != null && int.tryParse(length) != 0) ||
          request.headers.containsKey('transfer-encoding')) {
        return _invalid();
      }
      return _response(await service.status(owner: owner, aiId: aiId));
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null || body['action'] is! String) return _invalid();
    final action = body['action']! as String;
    switch (action) {
      case 'set':
        if (!body.keys.every(_setKeys.contains)) return _invalid();
        final expected = body['expectedRevision'];
        final enabled = body['enabled'];
        final allowRemote = body['allowRemote'];
        final acknowledge = body['acknowledgeDisclosure'];
        final remoteRecipient = body['remoteRecipient'];
        if (expected is! int ||
            expected < 0 ||
            enabled is! bool ||
            allowRemote is! bool ||
            acknowledge is! bool ||
            (remoteRecipient != null && remoteRecipient is! String)) {
          return _invalid();
        }
        return _response(
          await service.configure(
            owner: owner,
            aiId: aiId,
            expectedRevision: expected,
            enabled: enabled,
            allowRemote: allowRemote,
            remoteRecipient: remoteRecipient as String?,
            acknowledgeDisclosure: acknowledge,
          ),
        );
      case 'revoke':
        if (!body.keys.every(_revokeKeys.contains)) return _invalid();
        final expected = body['expectedRevision'];
        if (expected is! int || expected < 0) return _invalid();
        return _response(
          await service.revoke(
            owner: owner,
            aiId: aiId,
            expectedRevision: expected,
          ),
        );
      default:
        return _invalid();
    }
  }

  HostResponse _response(Result<Map<String, Object?>> result) => result.isOk
      ? HostResponse(
          200,
          json: result.value,
          headers: const {'Cache-Control': 'no-store'},
        )
      : HostResponse.failure(result.failureOrNull!);

  @override
  void mount(Router router) {
    router.get(Routes.aiOwnerImageVision, (r) => _handle(r, write: false));
    router.post(Routes.aiOwnerImageVision, (r) => _handle(r, write: true));
  }
}
