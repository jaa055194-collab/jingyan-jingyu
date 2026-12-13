import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_schedules.dart';

/// Owner-scoped schedule control plane.
///
/// * `GET    /api/v1/agent-schedules[?aiId=]` — list (body-free request).
/// * `POST   /api/v1/agent-schedules` — create; always stored DISABLED. The
///   optional `deliverToChat` key arms answer delivery for that schedule and
///   defaults to OFF when absent.
/// * `POST   /api/v1/agent-schedules/{scheduleId}/enabled` — the explicit
///   per-schedule opt-in (`{"enabled":true|false}`).
/// * `POST   /api/v1/agent-schedules/{scheduleId}/delivery` — the explicit
///   per-schedule answer-delivery opt-in (`{"deliverToChat":true|false}`).
/// * `DELETE /api/v1/agent-schedules/{scheduleId}` — delete.
const agentSchedulesRoute = '/api/v1/agent-schedules';
const agentScheduleRoute = '/api/v1/agent-schedules/{scheduleId}';
const agentScheduleEnabledRoute = '/api/v1/agent-schedules/{scheduleId}/enabled';
const agentScheduleDeliveryRoute =
    '/api/v1/agent-schedules/{scheduleId}/delivery';

final _scheduleIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
final _aiIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

void mountAgentScheduleRoutes(
  Router router, {
  required AgentScheduleStore store,
  required Clock clock,
  required Authenticator authenticate,
}) {
  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid agent schedule input'),
  );

  Future<HostResponse?> recheck(HostRequest request) async {
    final current = await authenticate(request);
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Authentication required'),
      );
    }
    return null;
  }

  String? scheduleId(HostRequest request) {
    final raw = request.pathParams['scheduleId'];
    final id = raw == null ? '' : Uri.decodeComponent(raw);
    return _scheduleIdPattern.hasMatch(id) ? id : null;
  }

  /// A bodyless request is enforced, not merely ignored: a GET/DELETE that
  /// carries a body or a chunked encoding is a client defect.
  bool bodyless(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body == null &&
        (length == null || int.tryParse(length) == 0) &&
        !request.headers.containsKey('transfer-encoding');
  }

  router.get(agentSchedulesRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final aiId = request.query['aiId'];
    if (request.query.keys.any((key) => key != 'aiId') ||
        !bodyless(request) ||
        (aiId != null && !_aiIdPattern.hasMatch(aiId))) {
      return invalid();
    }
    return HostResponse.fromResult(
      await store.list(ownerId: request.principal!.accountId, aiId: aiId),
      (schedules) => {
        'schedules': [for (final schedule in schedules) schedule.toJson()],
      },
    );
  });

  router.post(agentSchedulesRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    if (request.query.isNotEmpty) return invalid();
    final AgentScheduleDraft draft;
    try {
      draft = AgentScheduleDraft.parse(request.body, now: clock.now());
    } on FormatException {
      return invalid();
    } on TypeError {
      return invalid();
    } on ArgumentError {
      return invalid();
    }
    // The owner always comes from the authenticated principal; the body cannot
    // name one, and a new schedule is never born enabled.
    return HostResponse.fromResult(
      await store.create(
        ownerId: request.principal!.accountId,
        draft: draft,
      ),
      (schedule) => {'schedule': schedule.toJson()},
    );
  });

  router.post(agentScheduleEnabledRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final id = scheduleId(request);
    final body = request.body;
    if (id == null ||
        request.query.isNotEmpty ||
        body is! Map ||
        body.length != 1 ||
        body['enabled'] is! bool) {
      return invalid();
    }
    return HostResponse.fromResult(
      await store.setEnabled(
        ownerId: request.principal!.accountId,
        id: id,
        enabled: body['enabled'] as bool,
      ),
      (schedule) => {'schedule': schedule.toJson()},
    );
  });

  router.post(agentScheduleDeliveryRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final id = scheduleId(request);
    final body = request.body;
    // Same strict body shape as `/enabled`: exactly one key, a real boolean,
    // no query, and the owner still comes from the principal only.
    if (id == null ||
        request.query.isNotEmpty ||
        body is! Map ||
        body.length != 1 ||
        body[AgentScheduleDraft.deliverToChatKey] is! bool) {
      return invalid();
    }
    return HostResponse.fromResult(
      await store.setDelivery(
        ownerId: request.principal!.accountId,
        id: id,
        deliverToChat:
            body[AgentScheduleDraft.deliverToChatKey] as bool,
      ),
      (schedule) => {'schedule': schedule.toJson()},
    );
  });

  router.delete(agentScheduleRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final id = scheduleId(request);
    if (id == null || request.query.isNotEmpty || !bodyless(request)) {
      return invalid();
    }
    return HostResponse.fromResult(
      await store.delete(ownerId: request.principal!.accountId, id: id),
      (_) => {'scheduleId': id, 'deleted': true},
    );
  });
}
