import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/database.dart';
import 'brain_liveness_settings.dart';
import 'owner_reply_liveness.dart';

/// M07 brain module: registers the liveness settings capability and the
/// default-host reply adapter, and exposes the owner-facing switches route.
///
/// The module owns no timer and performs no model call. The automatic reply
/// path is the existing owner-direct observer; this module only supplies the
/// per-AI switches and the curated S1/S2 helpers it uses.
final class BrainLivenessModule extends HostModule {
  BrainLivenessModule({
    required this.database,
    required this.clock,
    required this.settings,
    required this.liveness,
  });

  final Database database;
  final Clock clock;
  final BrainLivenessSettings settings;
  final OwnerReplyLiveness liveness;

  @override
  String get name => 'brain';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<BrainLivenessSettings>(settings, owner: name);
    services.provide<OwnerReplyLiveness>(liveness, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.aiBrainLiveness, (r) => _handle(r, write: false));
    router.put(Routes.aiBrainLiveness, (r) => _handle(r, write: true));
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid liveness settings'),
  );

  Future<HostResponse> _handle(
    HostRequest request, {
    required bool write,
  }) async {
    final principal = request.principal;
    final authorization = request.headers['authorization'];
    if (principal == null ||
        authorization == null ||
        !authorization.startsWith('Bearer ')) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final AiId ai;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return _invalid();
    }
    final caller = (
      owner: principal.accountId,
      device: principal.deviceId,
      bearer: authorization.substring(7).trim(),
    );
    if (!write) {
      final length = request.headers['content-length'];
      if (request.body != null ||
          (length != null && int.tryParse(length) != 0) ||
          request.headers.containsKey('transfer-encoding')) {
        return _invalid();
      }
      return _response(await settings.settings(caller, ai));
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null ||
        body.length != 3 ||
        !const {
          'expectedRevision',
          'paddingEnabled',
          'pacingEnabled',
        }.every(body.containsKey)) {
      return _invalid();
    }
    final revision = body['expectedRevision'];
    final padding = body['paddingEnabled'];
    final pacing = body['pacingEnabled'];
    if (revision is! int || padding is! bool || pacing is! bool) {
      return _invalid();
    }
    return _response(
      await settings.settings(
        caller,
        ai,
        update: (
          expectedRevision: revision,
          paddingEnabled: padding,
          pacingEnabled: pacing,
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
}