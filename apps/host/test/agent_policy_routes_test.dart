import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_policy_routes.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

void main() {
  const path = '/api/v1/ai-profiles/agent-policy-ai/agent-policy';
  late _PolicyStore store;
  late Router router;
  late int authentications;
  late bool revoked;

  Future<Principal?> authenticate(HostRequest request) async {
    authentications++;
    if (revoked || request.headers['authorization'] != 'Bearer good') {
      return null;
    }
    return const Principal(accountId: 'owner', deviceId: 'device');
  }

  Future<HostResponse> call(
    String method, {
    Object? body,
    Map<String, String> query = const {},
  }) => Pipeline(router: router, authenticate: authenticate).handle(
    HostRequest(
      method: method,
      path: path,
      headers: const {'authorization': 'Bearer good'},
      body: body,
      query: query,
    ),
  );

  setUp(() {
    store = _PolicyStore();
    authentications = 0;
    revoked = false;
    router = Router();
    mountAgentPolicyRoutes(router, store: store, authenticate: authenticate);
  });

  test(
    'GET returns default-off policy and rechecks live authentication',
    () async {
      final response = await call('GET');
      expect(response.status, 200);
      expect((response.json! as Map)['revision'], 0);
      expect((response.json! as Map)['enabled'], isFalse);
      expect(authentications, 2);
      expect((await call('GET', query: {'after': '0'})).status, 400);
    },
  );

  test(
    'PUT strictly parses, applies CAS and returns the saved revision',
    () async {
      final requested = AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
      );
      final response = await call(
        'PUT',
        body: {...requested.toWireJson(), 'expectedRevision': 0},
      );
      expect(response.status, 200);
      expect((response.json! as Map)['revision'], 1);
      expect(store.policy.enabled, isTrue);
      expect(
        (await call(
          'PUT',
          body: {...requested.toWireJson(), 'expectedRevision': 0},
        )).status,
        409,
      );
      expect(
        (await call(
          'PUT',
          body: {
            ...requested.toWireJson(),
            'expectedRevision': 1,
            'unexpected': true,
          },
        )).status,
        400,
      );
    },
  );

  test(
    'additive app capabilities persist while the v1 response stays closed',
    () async {
      final requested = AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
        capabilities: const {AgentCapability.appReadConversations: true},
      );
      final response = await call(
        'PUT',
        query: const {'caps': 'additive'},
        // The extended wire body is the closed 21-key projection, never the
        // full internal toJson(): trusted-store-only families (P3 writes)
        // must not ride the published client contract.
        body: {...requested.toExtendedWireJson(), 'expectedRevision': 0},
      );
      expect(response.status, 200);
      expect(response.json, requested.withRevision(1).toExtendedWireJson());
      expect(
        store.policy.capabilities[AgentCapability.appReadConversations],
        isTrue,
      );
      final fetched = await call('GET');
      expect(
        ((fetched.json! as Map)['capabilities']! as Map).containsKey(
          'appReadConversations',
        ),
        isFalse,
      );
      // A legacy client PUT without the additive keys must not silently reset
      // the stored P2 bits: the additive posture saved through the extended
      // contract is preserved under the same CAS.
      final legacy = await call(
        'PUT',
        body: {...requested.toWireJson(), 'revision': 1, 'expectedRevision': 1},
      );
      expect(legacy.status, 200);
      expect(
        store.policy.capabilities[AgentCapability.appReadConversations],
        isTrue,
      );
    },
  );

  test(
    'revocation between pipeline and route authentication fails closed',
    () async {
      final pipeline = Pipeline(
        router: router,
        authenticate: (request) async {
          final principal = await authenticate(request);
          revoked = true;
          return principal;
        },
      );
      final response = await pipeline.handle(
        HostRequest(
          method: 'PUT',
          path: path,
          headers: const {'authorization': 'Bearer good'},
          body: {...AgentPolicy.defaults().toWireJson(), 'expectedRevision': 0},
        ),
      );
      expect(response.status, 401);
      expect(store.writes, 0);
    },
  );
}

final class _PolicyStore implements AgentPolicyStore {
  AgentPolicy policy = AgentPolicy.defaults();
  int writes = 0;

  @override
  Future<Result<AgentPolicy>> read({
    required String ownerId,
    required AiId ai,
  }) async {
    if (ownerId != 'owner' || ai.value != 'agent-policy-ai') {
      return err(FailureCode.notFound, 'AI identity not found');
    }
    return Ok(policy);
  }

  @override
  Future<Result<AgentPolicy>> write({
    required String ownerId,
    required AiId ai,
    required int expectedRevision,
    required AgentPolicy policy,
  }) async {
    if (ownerId != 'owner' || ai.value != 'agent-policy-ai') {
      return err(FailureCode.notFound, 'AI identity not found');
    }
    if (expectedRevision != this.policy.revision) {
      return err(FailureCode.conflict, 'Agent policy changed');
    }
    writes++;
    this.policy = policy.withRevision(expectedRevision + 1);
    return Ok(this.policy);
  }
}
