import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_policy_store.dart';

const agentPolicyRoute = '/api/v1/ai-profiles/{aiId}/agent-policy';

/// Exact opt-ins for the closed 21-key and 24-key projections.
const additiveCapabilitiesQuery = <String, String>{'caps': 'additive'};
const additiveWriteCapabilitiesQuery = <String, String>{
  'caps': 'additive-write',
};

enum _PolicyProjection {
  v1(requiredAgentCapabilities),
  additive(extendedWireAgentCapabilities),
  additiveWrite(writeWireAgentCapabilities);

  const _PolicyProjection(this.capabilities);
  final Set<AgentCapability> capabilities;

  Map<String, Object?> encode(AgentPolicy policy) => switch (this) {
    v1 => policy.toWireJson(),
    additive => policy.toExtendedWireJson(),
    additiveWrite => policy.toWriteWireJson(),
  };
}

_PolicyProjection? _projection(HostRequest request) {
  if (request.query.isEmpty) return _PolicyProjection.v1;
  if (request.query.length != 1) return null;
  final caps = request.query['caps'];
  if (caps == additiveCapabilitiesQuery['caps']) {
    return _PolicyProjection.additive;
  }
  if (caps == additiveWriteCapabilitiesQuery['caps']) {
    return _PolicyProjection.additiveWrite;
  }
  return null;
}

/// Owner-only policy routes with a second live bearer check inside the handler.
void mountAgentPolicyRoutes(
  Router router, {
  required AgentPolicyStore store,
  required Authenticator authenticate,
}) {
  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid agent policy input'),
  );

  final v1BodyLength = AgentPolicy.defaults().toJson().length + 1;

  bool capabilitiesExact(Object? capabilities, Set<AgentCapability> expected) =>
      capabilities is Map &&
      capabilities.length == expected.length &&
      expected.every((capability) => capabilities.containsKey(capability.name));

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
    final projection = _projection(request);
    if (ai == null ||
        projection == null ||
        request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding')) {
      return invalid();
    }
    return HostResponse.fromResult(
      await store.read(ownerId: request.principal!.accountId, ai: ai),
      projection.encode,
    );
  });

  router.put(agentPolicyRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = profile(request);
    final body = request.body;
    final projection = _projection(request);
    if (ai == null || projection == null || body is! Map) return invalid();
    final expected = body['expectedRevision'];
    if (expected is! int ||
        expected < 0 ||
        body.length != v1BodyLength ||
        body.keys.any((key) => key is! String) ||
        !capabilitiesExact(body['capabilities'], projection.capabilities)) {
      return invalid();
    }
    final rawPolicy = <String, Object?>{
      for (final entry in body.entries)
        if (entry.key != 'expectedRevision') entry.key as String: entry.value,
    };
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
    // Preserve every stored family the submitted projection cannot name. The
    // write CAS rejects stale revisions, so a concurrent save cannot be lost.
    final current = await store.read(
      ownerId: request.principal!.accountId,
      ai: ai,
    );
    if (current.isErr) return HostResponse.fromResult(current);
    final toStore = policy.copyWith(
      capabilities: {
        for (final entry in current.value.capabilities.entries)
          if (!projection.capabilities.contains(entry.key))
            entry.key: entry.value,
      },
    );
    return HostResponse.fromResult(
      await store.write(
        ownerId: request.principal!.accountId,
        ai: ai,
        expectedRevision: expected,
        policy: toStore,
      ),
      projection.encode,
    );
  });
}
