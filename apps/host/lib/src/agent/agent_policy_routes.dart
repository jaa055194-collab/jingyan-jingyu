import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_policy_store.dart';

const agentPolicyRoute = '/api/v1/ai-profiles/{aiId}/agent-policy';

/// The exact opt-in query that unlocks the extended policy projection. Any
/// other query string keeps the byte-identical v1 behaviour, because the
/// shipped Android switch centre parses capabilities as a closed map.
const additiveCapabilitiesQuery = <String, String>{'caps': 'additive'};

/// Owner-only policy routes with a second live bearer check inside the handler.
void mountAgentPolicyRoutes(
  Router router, {
  required AgentPolicyStore store,
  required Authenticator authenticate,
}) {
  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid agent policy input'),
  );

  // Both wire capability sets are pinned explicit constants, never derived
  // from AgentCapability.values: internal families added after the published
  // client (the P3 write bits) must not widen either closed-map contract.
  final legacyCapabilityNames = requiredAgentCapabilities
      .map((capability) => capability.name)
      .toSet();
  final extendedCapabilityNames = extendedWireAgentCapabilities
      .map((capability) => capability.name)
      .toSet();
  final v1BodyLength = AgentPolicy.defaults().toJson().length + 1;

  bool optedIn(HostRequest request) =>
      request.query.length == additiveCapabilitiesQuery.length &&
      request.query['caps'] == additiveCapabilitiesQuery['caps'];

  /// Extended bodies must carry the exact 21-key capability object; v1 bodies
  /// the exact 12-key closed set. Anything else fails closed before parse.
  bool capabilitiesExact(Map<String, Object?> policy, Set<String> expected) {
    final capabilities = policy['capabilities'];
    if (capabilities is! Map) return false;
    final keys = capabilities.keys.toSet();
    return keys.length == expected.length && keys.containsAll(expected);
  }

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
    final extended = optedIn(request);
    if (ai == null ||
        (request.query.isNotEmpty && !extended) ||
        request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding')) {
      return invalid();
    }
    return HostResponse.fromResult(
      await store.read(ownerId: request.principal!.accountId, ai: ai),
      // The v1 response shape is closed for the shipped Android switch centre;
      // additive P2 capability keys stay inside the encrypted payload unless
      // the client explicitly opts in through caps=additive.
      (policy) => extended ? policy.toExtendedWireJson() : policy.toWireJson(),
    );
  });

  router.put(agentPolicyRoute, (request) async {
    final failure = await recheck(request);
    if (failure != null) return failure;
    final ai = profile(request);
    final body = request.body;
    final extended = optedIn(request);
    if (ai == null || (request.query.isNotEmpty && !extended) || body is! Map) {
      return invalid();
    }
    final expected = body['expectedRevision'];
    final rawPolicy = <String, Object?>{
      for (final entry in body.entries)
        if (entry.key != 'expectedRevision') entry.key as String: entry.value,
    };
    if (expected is! int || expected < 0 || body.length != v1BodyLength) {
      return invalid();
    }
    // An extended PUT must carry all nine additive bits explicitly; a v1 PUT
    // must stay inside the closed capability set, so an extended body can
    // never slip in without the opt-in. A body naming the trusted-store-only
    // P3 write families matches neither closed set and fails here.
    if (!capabilitiesExact(
      rawPolicy,
      extended ? extendedCapabilityNames : legacyCapabilityNames,
    )) {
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
    // Neither wire document can name every stored family: a v1 save cannot
    // name any additive or write family, and an extended save cannot name the
    // P3 write families. Preserve the posture of exactly those keys from the
    // current snapshot under the same CAS instead of silently resetting it.
    // The strict capability check above guarantees the submitted document
    // carries none of the preserved keys.
    final current = await store.read(
      ownerId: request.principal!.accountId,
      ai: ai,
    );
    if (current.isErr) return HostResponse.fromResult(current);
    final preserved = extended
        ? writeAgentCapabilities
        : optionalAgentCapabilities;
    final toStore = policy.copyWith(
      capabilities: {
        for (final capability in preserved)
          capability: current.value.capabilities[capability] == true,
      },
    );
    return HostResponse.fromResult(
      await store.write(
        ownerId: request.principal!.accountId,
        ai: ai,
        expectedRevision: expected,
        policy: toStore,
      ),
      (saved) => extended ? saved.toExtendedWireJson() : saved.toWireJson(),
    );
  });
}
