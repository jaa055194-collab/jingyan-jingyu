import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'owner_visibility.dart';

/// Owner-only, read-only visibility and health projection.
///
/// Only GET routes are mounted and the read path writes nothing. Every
/// response is `Cache-Control: no-store`. A foreign or unknown AI is 404; the
/// page never returns entries, only switch states, reasons and byte counts.
final class OwnerVisibilityModule extends HostModule {
  OwnerVisibilityModule(this.visibility, this.authenticate);
  final OwnerVisibility visibility;
  final Authenticator authenticate;

  @override
  String get name => 'owner_visibility';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  Future<HostResponse> _handle(HostRequest request, bool health) async {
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
    final length = request.headers['content-length'];
    if (request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding') ||
        request.query.isNotEmpty) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'Invalid visibility input'),
      );
    }
    final String aiId;
    try {
      aiId = validateId(request.pathParams['aiId'] ?? '', kind: 'ai');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'Invalid visibility input'),
      );
    }
    final result = health
        ? await visibility.health(owner: current.accountId, aiId: aiId)
        : await visibility.switches(owner: current.accountId, aiId: aiId);
    return result.isOk
        ? HostResponse(
            200,
            json: result.value,
            headers: const {'Cache-Control': 'no-store'},
          )
        : HostResponse.failure(result.failureOrNull!);
  }

  @override
  void mount(Router router) {
    router.get(
      Routes.aiVisibility,
      (request) => _handle(request, false),
    );
    router.get(
      Routes.aiVisibilityHealth,
      (request) => _handle(request, true),
    );
  }
}
