import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_policy_store.dart';

const agentPolicyRoute = '/api/v1/ai-profiles/{aiId}/agent-policy';

/// Owner-only policy routes with a second live bearer check inside the handler.
void mountAgentPolicyRoutes(
  Router router, {
  required AgentPolicyStore store,
  required Authenticator authenticate,
}) {
  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid agent policy input'),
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

  AiId? profile(HostRequest request) {
    try {
      return AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return null;
    }
  }

  router.get(agentPolicyRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = profile(request);
    final length = request.headers['content-length'];
    if (ai == null ||
        request.query.isNotEmpty ||
        request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding')) {
      return invalid();
    }
    return HostResponse.fromResult(
      await store.read(ownerId: request.principal!.accountId, ai: ai),
      // The v1 response shape is closed for the shipped Android switch centre;
      // additive P2 capability keys stay inside the encrypted payload.
      (policy) => policy.toWireJson(),
    );
  });

  router.put(agentPolicyRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = profile(request);
    final body = request.body;
    if (ai == null || request.query.isNotEmpty || body is! Map) {
      return invalid();
    }
    final expected = body['expectedRevision'];
    final rawPolicy = <String, Object?>{
      for (final entry in body.entries)
        if (entry.key != 'expectedRevision') entry.key as String: entry.value,
    };
    if (expected is! int ||
        expected < 0 ||
        body.length != AgentPolicy.defaults().toJson().length + 1) {
      return invalid();
    }
    final AgentPolicy policy;
    try {
      policy = AgentPolicy.parse(rawPolicy);
      if (policy.revision != expected) return invalid();
    } on FormatException {
      return invalid();
    } on TypeError {
      return invalid();
    } on ArgumentError {
      return invalid();
    }
    return HostResponse.fromResult(
      await store.write(
        ownerId: request.principal!.accountId,
        ai: ai,
        expectedRevision: expected,
        policy: policy,
      ),
      (saved) => saved.toWireJson(),
    );
  });
}
