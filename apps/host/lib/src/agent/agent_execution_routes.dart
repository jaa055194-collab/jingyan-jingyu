import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_execution_lease.dart';

/// R3/G7 PR2 — owner-scoped execution-right control routes.
///
/// All routes follow the agent control-plane rules: the owner comes from the
/// authenticated principal only, every mutating request carries an explicit
/// `holderId` / `expectedGeneration` CAS pair and re-checks authentication
/// before touching the lease. The lease is opt-in per (owner, ai): an
/// unprovisioned lease reads as `{provisioned: false}` and mutations refuse.
///
/// * `GET    /api/v1/agent-execution/lease?aiId=` — read the lease (empty
///   when unprovisioned; bodyless).
/// * `GET    /api/v1/agent-execution/operations?aiId=` — the operation ledger
///   for one AI (bodyless).
/// * `POST   /api/v1/agent-execution/claim` — `{"aiId","holderKind","holderId",
///   "expectedGeneration"}`.
/// * `POST   /api/v1/agent-execution/renew` — `{"aiId","holderId",
///   "expectedGeneration"}`.
/// * `POST   /api/v1/agent-execution/freeze` — `{"aiId","holderId",
///   "expectedGeneration"}`.
/// * `POST   /api/v1/agent-execution/reconcile` — `{"aiId","holderId",
///   "expectedGeneration"}`.
/// * `POST   /api/v1/agent-execution/switch` — `{"aiId","fromHolderId",
///   "expectedGeneration","toHolderKind","toHolderId"}`.
/// * `POST   /api/v1/agent-execution/release` — `{"aiId","holderId",
///   "expectedGeneration"}`.
/// * `POST   /api/v1/agent-execution/revoke` — `{"aiId","expectedGeneration"}`.
/// * `POST   /api/v1/agent-execution/operations/{key}/late-receipt` —
///   `{"holderGeneration", ...evidence}`; evidence-only, never re-opens claims.
const agentExecutionLeaseRoute = '/api/v1/agent-execution/lease';
const agentExecutionOperationsRoute = '/api/v1/agent-execution/operations';
const agentExecutionClaimRoute = '/api/v1/agent-execution/claim';
const agentExecutionRenewRoute = '/api/v1/agent-execution/renew';
const agentExecutionFreezeRoute = '/api/v1/agent-execution/freeze';
const agentExecutionReconcileRoute = '/api/v1/agent-execution/reconcile';
const agentExecutionSwitchRoute = '/api/v1/agent-execution/switch';
const agentExecutionReleaseRoute = '/api/v1/agent-execution/release';
const agentExecutionRevokeRoute = '/api/v1/agent-execution/revoke';
const agentExecutionLateReceiptRoute =
    '/api/v1/agent-execution/operations/{operationKey}/late-receipt';

final _aiIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
final _holderIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
final _operationKeyPattern = RegExp(r'^[A-Za-z0-9_:@|#.,/-]{1,256}$');

HostResponse _invalidExecution(String detail) => HostResponse.failure(
  Failure(FailureCode.invalidArgument, 'Invalid agent execution input: $detail'),
);

/// Mounts the execution-right routes.
void mountAgentExecutionRoutes(
  Router router, {
  required AgentExecutionLease lease,
  required Authenticator authenticate,
}) {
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

  String? aiId(HostRequest request, {bool required = true}) {
    final raw = request.query['aiId'] ?? (request.body is Map ? (request.body as Map)['aiId'] : null);
    if (raw == null) return required ? null : null;
    final value = raw is String ? raw : null;
    if (value == null || !_aiIdPattern.hasMatch(value)) return null;
    return value;
  }

  String? stringField(HostRequest request, String field, {bool optional = false}) {
    final body = request.body;
    if (body is! Map) return null;
    final raw = body[field];
    if (raw == null) return optional ? '' : null;
    if (raw is! String) return null;
    if (!_holderIdPattern.hasMatch(raw) && field != 'operationKey') return null;
    return raw;
  }

  int? intField(HostRequest request, String field) {
    final body = request.body;
    if (body is! Map) return null;
    final raw = body[field];
    if (raw is int && raw >= 0) return raw;
    return null;
  }

  HostResponse denied(AgentExecutionLeaseDenied e) {
    final code = switch (e.code) {
      AgentExecutionLeaseDeniedCode.frozen => FailureCode.conflict,
      AgentExecutionLeaseDeniedCode.stale => FailureCode.conflict,
      AgentExecutionLeaseDeniedCode.holderMismatch => FailureCode.forbidden,
      AgentExecutionLeaseDeniedCode.holderRequired => FailureCode.invalidArgument,
      AgentExecutionLeaseDeniedCode.reconcileRequired => FailureCode.conflict,
    };
    return HostResponse.failure(Failure(code, e.code.wire));
  }

  router.get(agentExecutionLeaseRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    if (request.body != null ||
        request.query.keys.any((key) => key != 'aiId') ||
        request.query['aiId'] == null ||
        !_aiIdPattern.hasMatch(request.query['aiId']!)) {
      return _invalidExecution('lease read is bodyless with aiId');
    }
    final owner = request.principal!.accountId;
    final row = await lease.read(owner, request.query['aiId']!);
    return HostResponse(
      200,
      json: {
        'lease': row?.toJson(),
        'provisioned': row != null,
      },
      headers: const {'Cache-Control': 'no-store'},
    );
  });

  router.get(agentExecutionOperationsRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    if (request.body != null ||
        request.query.keys.any((key) => key != 'aiId') ||
        request.query['aiId'] == null ||
        !_aiIdPattern.hasMatch(request.query['aiId']!)) {
      return _invalidExecution('operations read is bodyless with aiId');
    }
    final owner = request.principal!.accountId;
    final rows = await lease.operations(owner, request.query['aiId']!);
    return HostResponse(
      200,
      json: {'operations': [for (final row in rows) row.toJson()]},
      headers: const {'Cache-Control': 'no-store'},
    );
  });

  router.post(agentExecutionClaimRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = aiId(request);
    final holderKindRaw = request.body is Map
        ? (request.body as Map)['holderKind']
        : null;
    final holderKind = AgentExecutionHolderKind.tryParse(holderKindRaw);
    final holder = stringField(request, 'holderId');
    final generation = intField(request, 'expectedGeneration');
    if (request.query.isNotEmpty ||
        ai == null ||
        holderKind == null ||
        holderKind == AgentExecutionHolderKind.none ||
        holder == null ||
        generation == null ||
        generation < 1) {
      return _invalidExecution('claim');
    }
    try {
      final row = await lease.claimExecution(
        ownerId: request.principal!.accountId,
        aiId: ai,
        holderKind: holderKind,
        holderId: holder,
        expectedGeneration: generation,
      );
      return HostResponse(200, json: {'lease': row.toJson()});
    } on AgentExecutionLeaseDenied catch (e) {
      return denied(e);
    }
  });

  router.post(agentExecutionRenewRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = aiId(request);
    final holder = stringField(request, 'holderId');
    final generation = intField(request, 'expectedGeneration');
    if (request.query.isNotEmpty || ai == null || holder == null || generation == null) {
      return _invalidExecution('renew');
    }
    try {
      final row = await lease.renewExecution(
        ownerId: request.principal!.accountId,
        aiId: ai,
        holderId: holder,
        expectedGeneration: generation,
      );
      return HostResponse(200, json: {'lease': row.toJson()});
    } on AgentExecutionLeaseDenied catch (e) {
      return denied(e);
    }
  });

  router.post(agentExecutionFreezeRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = aiId(request);
    final holder = stringField(request, 'holderId');
    final generation = intField(request, 'expectedGeneration');
    if (request.query.isNotEmpty || ai == null || holder == null || generation == null) {
      return _invalidExecution('freeze');
    }
    try {
      final row = await lease.beginHandover(
        ownerId: request.principal!.accountId,
        aiId: ai,
        holderId: holder,
        expectedGeneration: generation,
      );
      return HostResponse(200, json: {'lease': row.toJson()});
    } on AgentExecutionLeaseDenied catch (e) {
      return denied(e);
    }
  });

  router.post(agentExecutionReconcileRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = aiId(request);
    final holder = stringField(request, 'holderId');
    final generation = intField(request, 'expectedGeneration');
    if (request.query.isNotEmpty || ai == null || holder == null || generation == null) {
      return _invalidExecution('reconcile');
    }
    try {
      final report = await lease.reconcileHandover(
        ownerId: request.principal!.accountId,
        aiId: ai,
        holderId: holder,
        expectedGeneration: generation,
      );
      return HostResponse(200, json: report.toJson());
    } on AgentExecutionLeaseDenied catch (e) {
      return denied(e);
    }
  });

  router.post(agentExecutionSwitchRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = aiId(request);
    final fromHolder = stringField(request, 'fromHolderId');
    final generation = intField(request, 'expectedGeneration');
    final toHolderKindRaw = request.body is Map
        ? (request.body as Map)['toHolderKind']
        : null;
    final toHolderKind = AgentExecutionHolderKind.tryParse(toHolderKindRaw);
    final toHolder = stringField(request, 'toHolderId');
    if (request.query.isNotEmpty ||
        ai == null ||
        fromHolder == null ||
        generation == null ||
        toHolderKind == null ||
        toHolderKind == AgentExecutionHolderKind.none ||
        toHolder == null) {
      return _invalidExecution('switch');
    }
    try {
      final row = await lease.switchExecution(
        ownerId: request.principal!.accountId,
        aiId: ai,
        fromHolderId: fromHolder,
        expectedGeneration: generation,
        toHolderKind: toHolderKind,
        toHolderId: toHolder,
      );
      return HostResponse(200, json: {'lease': row.toJson()});
    } on AgentExecutionLeaseDenied catch (e) {
      return denied(e);
    }
  });

  router.post(agentExecutionReleaseRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = aiId(request);
    final holder = stringField(request, 'holderId');
    final generation = intField(request, 'expectedGeneration');
    if (request.query.isNotEmpty || ai == null || holder == null || generation == null) {
      return _invalidExecution('release');
    }
    try {
      final row = await lease.releaseExecution(
        ownerId: request.principal!.accountId,
        aiId: ai,
        holderId: holder,
        expectedGeneration: generation,
      );
      return HostResponse(200, json: {'lease': row.toJson()});
    } on AgentExecutionLeaseDenied catch (e) {
      return denied(e);
    }
  });

  router.post(agentExecutionRevokeRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = aiId(request);
    final generation = intField(request, 'expectedGeneration');
    if (request.query.isNotEmpty || ai == null || generation == null) {
      return _invalidExecution('revoke');
    }
    try {
      final row = await lease.revokeExecution(
        ownerId: request.principal!.accountId,
        aiId: ai,
        expectedGeneration: generation,
      );
      return HostResponse(200, json: {'lease': row.toJson()});
    } on AgentExecutionLeaseDenied catch (e) {
      return denied(e);
    }
  });

  router.post(agentExecutionLateReceiptRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final rawKey = request.pathParams['operationKey'];
    final key = rawKey == null ? '' : Uri.decodeComponent(rawKey);
    if (request.query.isNotEmpty ||
        !_operationKeyPattern.hasMatch(key)) {
      return _invalidExecution('late-receipt key');
    }
    final body = request.body;
    final generation = body is Map && body['holderGeneration'] is int
        ? body['holderGeneration'] as int
        : null;
    if (generation == null || generation < 1) {
      return _invalidExecution('late-receipt generation');
    }
    final evidence = <String, Object?>{};
    if (body is Map) {
      final raw = body['evidence'];
      if (raw is Map) evidence.addAll(raw.cast<String, Object?>());
    }
    try {
      final row = await lease.recordLateReceipt(
        key,
        holderGeneration: generation,
        evidence: evidence,
      );
      return HostResponse(200, json: {'operation': row.toJson()});
    } on ArgumentError {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'operation not found'),
      );
    }
  });
}
