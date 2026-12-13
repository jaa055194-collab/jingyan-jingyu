import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'owner_conversation_summary.dart';

/// Owner-only summary routes: read-only list/detail plus the explicit per-AI
/// switch and the explicit local consolidation trigger.
///
/// Reads never write; every response is `Cache-Control: no-store`. The module
/// never registers a route that deletes or edits a summary: invalidation is
/// driven by the migration triggers (recall / edit / delete / grant / binding).
final class OwnerConversationSummaryModule extends HostModule {
  OwnerConversationSummaryModule(this.summaries, this.authenticate);
  final OwnerConversationSummary summaries;
  final Authenticator authenticate;

  @override
  String get name => 'owner_conversation_summary';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid summary input'),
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

  bool _hasBody(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding');
  }

  HostResponse _respond(Result<Map<String, Object?>> result) => result.isOk
      ? HostResponse(
          200,
          json: result.value,
          headers: const {'Cache-Control': 'no-store'},
        )
      : HostResponse.failure(result.failureOrNull!);

  Future<HostResponse> _list(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (_hasBody(request)) return _invalid();
    if (request.query.keys.any((key) => key != 'after' && key != 'limit')) {
      return _invalid();
    }
    final rawAfter = request.query['after'];
    if (rawAfter != null && rawAfter.length > 200) return _invalid();
    final rawLimit = request.query['limit'];
    int? limit;
    if (rawLimit != null) {
      final parsed = int.tryParse(rawLimit);
      if (parsed == null ||
          parsed < 1 ||
          parsed > OwnerConversationSummary.maxLimit) {
        return _invalid();
      }
      limit = parsed;
    }
    return _respond(
      await summaries.summaries(
        owner: identity.owner,
        aiId: identity.aiId,
        after: rawAfter,
        limit: limit,
      ),
    );
  }

  Future<HostResponse> _detail(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (_hasBody(request) || request.query.isNotEmpty) return _invalid();
    final id = request.pathParams['summaryId'] ?? '';
    if (id.isEmpty || id.length > 80) return _invalid();
    return _respond(
      await summaries.summary(owner: identity.owner, aiId: identity.aiId, id: id),
    );
  }

  Future<HostResponse> _readSettings(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (_hasBody(request) || request.query.isNotEmpty) return _invalid();
    return _respond(
      await summaries.readSettings(owner: identity.owner, aiId: identity.aiId),
    );
  }

  Future<HostResponse> _writeSettings(HostRequest request) async {
    final identity = await _identity(request);
    if (identity == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final body = request.body;
    if (body is! Map ||
        body.length != 2 ||
        body['enabled'] is! bool ||
        body['expectedRevision'] is! int) {
      return _invalid();
    }
    return _respond(
      await summaries.setEnabled(
        owner: identity.owner,
        aiId: identity.aiId,
        expectedRevision: body['expectedRevision']! as int,
        enabled: body['enabled']! as bool,
      ),
    );
  }

  Future<HostResponse> _consolidate(HostRequest request) async {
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
      await summaries.consolidate(
        owner: identity.owner,
        aiId: identity.aiId,
      ),
    );
  }

  @override
  void mount(Router router) {
    router.get(Routes.aiOwnerSummarySettings, _readSettings);
    router.put(Routes.aiOwnerSummarySettings, _writeSettings);
    router.post(Routes.aiOwnerSummaryConsolidate, _consolidate);
    router.get(Routes.aiOwnerSummaries, _list);
    router.get(Routes.aiOwnerSummaryItem, _detail);
  }
}
