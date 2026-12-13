import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'owner_history_backfill.dart';

/// Owner-only route for the one-time, bounded history backfill authorization.
///
/// GET reads the current grant. POST carries exactly one `action`
/// (`estimate` / `create` / `consume` / `revoke`) and rejects unknown keys, so
/// the route never accepts message text, memory or model output.
final class OwnerHistoryBackfillModule extends HostModule {
  OwnerHistoryBackfillModule(this.backfill, this.authenticate);
  final OwnerHistoryBackfill backfill;
  final Authenticator authenticate;

  @override
  String get name => 'owner_history_backfill';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid history backfill input'),
  );

  static const _estimateKeys = {
    'action',
    'rangeDays',
    'maxMessages',
    'maxBytes',
  };
  static const _createKeys = {
    'action',
    'expectedRevision',
    'rangeDays',
    'maxMessages',
    'maxBytes',
    'confirmAllHistory',
    'requestKey',
  };
  static const _revisionKeys = {'action', 'expectedRevision'};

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
        await backfill.status(owner: owner, aiId: aiId),
      );
    }

    final body = request.jsonObject().valueOrNull;
    if (body == null || body['action'] is! String) return _invalid();
    final action = body['action']! as String;
    switch (action) {
      case 'estimate':
        if (!_hasOnly(body, _estimateKeys)) return _invalid();
        final rangeDays = body['rangeDays'];
        if (rangeDays != null && rangeDays is! int) return _invalid();
        if (body['maxMessages'] is! int || body['maxBytes'] is! int) {
          return _invalid();
        }
        return _response(
          await backfill.estimate(
            owner: owner,
            aiId: aiId,
            rangeDays: rangeDays as int?,
            maxMessages: body['maxMessages']! as int,
            maxBytes: body['maxBytes']! as int,
          ),
        );
      case 'create':
        if (!_hasOnly(body, _createKeys)) return _invalid();
        final rangeDays = body['rangeDays'];
        if (rangeDays != null && rangeDays is! int) return _invalid();
        if (body['expectedRevision'] is! int ||
            (body['expectedRevision']! as int) < 0 ||
            body['maxMessages'] is! int ||
            body['maxBytes'] is! int) {
          return _invalid();
        }
        final confirm = body['confirmAllHistory'];
        if (confirm != null && confirm is! bool) return _invalid();
        final requestKey = body['requestKey'];
        if (requestKey != null && requestKey is! String) return _invalid();
        return _response(
          await backfill.create(
            owner: owner,
            aiId: aiId,
            expectedRevision: body['expectedRevision']! as int,
            rangeDays: rangeDays as int?,
            maxMessages: body['maxMessages']! as int,
            maxBytes: body['maxBytes']! as int,
            confirmAllHistory: confirm == true,
            requestKey: requestKey as String?,
          ),
        );
      case 'consume':
      case 'revoke':
        if (!_hasOnly(body, _revisionKeys)) return _invalid();
        if (body['expectedRevision'] is! int ||
            (body['expectedRevision']! as int) < 0) {
          return _invalid();
        }
        final expected = body['expectedRevision']! as int;
        return _response(
          action == 'consume'
              ? await backfill.consume(
                  owner: owner,
                  aiId: aiId,
                  expectedRevision: expected,
                )
              : await backfill.revoke(
                  owner: owner,
                  aiId: aiId,
                  expectedRevision: expected,
                ),
        );
      default:
        return _invalid();
    }
  }

  static bool _hasOnly(Map<String, Object?> body, Set<String> allowed) =>
      body.keys.every(allowed.contains);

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
      Routes.aiOwnerHistoryBackfill,
      (r) => _handle(r, write: false),
    );
    router.post(
      Routes.aiOwnerHistoryBackfill,
      (r) => _handle(r, write: true),
    );
  }
}
