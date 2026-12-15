import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'owner_recall_authorization.dart';

/// Owner-only CAS settings for the per-AI recall authorisation. No message
/// text, evidence or model output is accepted by this route: it only reads and
/// flips the switch.
final class OwnerRecallAuthorizationModule extends HostModule {
  OwnerRecallAuthorizationModule(this.recallAuthorization, this.authenticate);
  final OwnerRecallAuthorization recallAuthorization;
  final Authenticator authenticate;

  @override
  String get name => 'owner_recall_authorization';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  HostResponse _invalid() => HostResponse.failure(
    const Failure(
      FailureCode.invalidArgument,
      'Invalid recall authorization input',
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
      return _response(
        await recallAuthorization.settings(owner: owner, aiId: aiId),
      );
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null ||
        (body.length != 2 && body.length != 3) ||
        body['expectedRevision'] is! int ||
        (body['expectedRevision'] as int) < 0 ||
        body['enabled'] is! bool) {
      return _invalid();
    }
    final hasPreset = body.containsKey('preset');
    final presetValue = body['preset'];
    if (hasPreset && presetValue is! String) return _invalid();
    final preset = hasPreset ? RecallPreset.parse(presetValue as String) : null;
    if (hasPreset && preset == null) return _invalid();
    return _response(
      await recallAuthorization.settings(
        owner: owner,
        aiId: aiId,
        write: (
          expectedRevision: body['expectedRevision'] as int,
          enabled: body['enabled'] as bool,
          preset: preset,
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
      Routes.aiOwnerRecallAuthorization,
      (r) => _handle(r, write: false),
    );
    router.put(
      Routes.aiOwnerRecallAuthorization,
      (r) => _handle(r, write: true),
    );
  }
}
