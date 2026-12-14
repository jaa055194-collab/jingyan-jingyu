import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'owner_diary_material_settings.dart';

/// Owner-only CAS settings for the per-AI diary material switches. No message
/// text, plan text or model output is accepted by this route: it only reads and
/// flips the two switches.
final class OwnerDiaryMaterialSettingsModule extends HostModule {
  OwnerDiaryMaterialSettingsModule(this.service, this.authenticate);

  final OwnerDiaryMaterialSettings service;
  final Authenticator authenticate;

  @override
  String get name => 'owner_diary_material';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  HostResponse _invalid() => HostResponse.failure(
    const Failure(
      FailureCode.invalidArgument,
      'Invalid diary material input',
    ),
  );

  Future<HostResponse> _handle(
    HostRequest request, {
    required bool write,
  }) async {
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
      return _response(await service.settings(owner: owner, aiId: aiId));
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null ||
        body.length != 3 ||
        body['expectedRevision'] is! int ||
        (body['expectedRevision'] as int) < 0 ||
        body['readItinerary'] is! bool ||
        body['readChat'] is! bool) {
      return _invalid();
    }
    return _response(
      await service.settings(
        owner: owner,
        aiId: aiId,
        write: (
          expectedRevision: body['expectedRevision'] as int,
          readItinerary: body['readItinerary'] as bool,
          readChat: body['readChat'] as bool,
        ),
      ),
    );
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
    router.get(
      Routes.aiOwnerDiaryMaterial,
      (r) => _handle(r, write: false),
    );
    router.put(
      Routes.aiOwnerDiaryMaterial,
      (r) => _handle(r, write: true),
    );
  }
}
