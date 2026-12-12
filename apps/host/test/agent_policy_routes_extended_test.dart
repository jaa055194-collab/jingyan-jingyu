import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_policy_routes.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

/// Canonical wire bytes of one decoded response body. Both sides of every
/// comparison below come from the same toWireJson construction order, so an
/// encoded equality is the byte-identity claim.
String _wire(Object? value) => jsonEncode(value);

/// Opt-in extended policy wire for the nine additive P2 capability families.
///
/// The shipped Android switch centre parses the v1 document as a closed map,
/// so the plain routes must stay byte-identical and the extension is opt-in
/// via the exact `caps=additive` query. A v1 PUT must never silently reset the
/// stored additive bits and never accepts an extended body; an extended PUT
/// must carry all nine bits under the same CAS discipline.
void main() {
  const path = '/api/v1/ai-profiles/agent-policy-ai/agent-policy';
  const additiveKeys = [
    'appReadConversations',
    'appReadMessages',
    'appReadGroups',
    'appReadProfile',
    'appReadSearch',
    'appReadFavorites',
    'appReadSchedule',
    'appReadMoments',
    'appReadPersona',
  ];
  late _PolicyStore store;
  late Router router;
  bool revoked = false;

  Future<Principal?> authenticate(HostRequest request) async {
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

  /// The closed v1 capability projection the shipped client parses.
  Map<String, Object?> v1Caps() =>
      (AgentPolicy.defaults().toWireJson()['capabilities']! as Map)
          .cast<String, Object?>();

  /// Exactly the nine additive family keys with one shared value.
  Map<String, Object?> additiveCaps(bool value) => {
    for (final key in additiveKeys) key: value,
  };

  /// Stored additive posture with conversations/messages armed.
  Map<AgentCapability, bool> armedCaps() => {
    for (final key in additiveKeys) AgentCapability.values.byName(key): false,
    AgentCapability.appReadConversations: true,
    AgentCapability.appReadMessages: true,
  };

  setUp(() {
    store = _PolicyStore();
    revoked = false;
    router = Router();
    mountAgentPolicyRoutes(router, store: store, authenticate: authenticate);
  });

  test(
    'plain v1 GET and PUT bodies stay byte-identical without the opt-in',
    () async {
      final get = await call('GET');
      expect(get.status, 200);
      final plain = get.json! as Map;
      final baseline = AgentPolicy.defaults().toWireJson();
      expect(_wire(plain), _wire(baseline));

      final requested = AgentPolicy.defaults().copyWith(enabled: true);
      final put = await call(
        'PUT',
        body: {...requested.toWireJson(), 'expectedRevision': 0},
      );
      expect(put.status, 200);
      // The PUT response is the saved document; byte-identity is about the
      // closed shape: same top-level keys, exactly the v1 capability keys.
      final saved = put.json! as Map;
      expect(saved.keys.toSet(), baseline.keys.toSet());
      expect(_wire(saved['capabilities']!), _wire(baseline['capabilities']));
    },
  );

  test(
    'extended GET is opt-in, projects all nine bits and stays closed otherwise',
    () async {
      store.policy = AgentPolicy.defaults().copyWith(
        enabled: true,
        capabilities: armedCaps(),
      );
      final extended = await call('GET', query: {'caps': 'additive'});
      expect(extended.status, 200);
      final caps = ((extended.json! as Map)['capabilities']! as Map)
          .cast<String, Object?>();
      expect(caps.keys.toSet(), {...v1Caps().keys.toSet(), ...additiveKeys});
      for (final key in additiveKeys) {
        expect(
          caps[key],
          key == 'appReadConversations' || key == 'appReadMessages',
          reason: key,
        );
      }
      // The top-level v1 fields do not change shape with the opt-in.
      final plain = await call('GET');
      expect(
        (plain.json! as Map).keys.toSet(),
        (extended.json! as Map).keys.toSet(),
      );
      // Only the exact opt-in string unlocks the projection.
      for (final query in [
        {'caps': 'v1'},
        {'caps': 'Additive'},
        {'Cap': 'additive'},
        {'caps': ''},
        {'caps': 'additive ', 'x': '1'},
      ]) {
        expect(
          (await call('GET', query: query)).status,
          400,
          reason: '$query must not unlock the additive projection',
        );
      }
    },
  );

  test(
    'extended PUT stores all nine bits under CAS and projects them back',
    () async {
      final base = AgentPolicy.defaults().toJson();
      final extendedBody = {
        ...base,
        'capabilities': {...v1Caps(), ...additiveCaps(true)},
        'expectedRevision': 0,
      };
      final stored = await call(
        'PUT',
        body: extendedBody,
        query: {'caps': 'additive'},
      );
      expect(stored.status, 200);
      final caps = ((stored.json! as Map)['capabilities']! as Map)
          .cast<String, Object?>();
      expect(caps.keys.toSet(), {...v1Caps().keys.toSet(), ...additiveKeys});
      for (final key in additiveKeys) {
        expect(caps[key], isTrue, reason: key);
      }
      expect(
        store.policy.toJson()['capabilities']! as Map,
        containsPair('appReadConversations', true),
      );
      final readBack = await call('GET', query: {'caps': 'additive'});
      expect(
        (((readBack.json! as Map)['capabilities']! as Map)['appReadMessages']),
        isTrue,
      );
    },
  );

  test(
    'extended PUT rejects partial, unknown and malformed additive bodies',
    () async {
      final base = AgentPolicy.defaults().toJson();
      final full = <String, Object?>{...v1Caps(), ...additiveCaps(false)};
      Future<int> attempt(Map<String, Object?> capabilities) => call(
        'PUT',
        query: {'caps': 'additive'},
        body: {...base, 'capabilities': capabilities, 'expectedRevision': 0},
      ).then((response) => response.status);

      final partial = {...full}..remove('appReadMessages');
      expect(await attempt(partial), 400, reason: 'missing one of nine bits');
      final unknown = {...full, 'appReadUnknown': false};
      expect(await attempt(unknown), 400, reason: 'unknown capability key');
      final malformed = {...full}..['appReadMessages'] = 'yes';
      expect(await attempt(malformed), 400, reason: 'non-boolean bit');
      // A body that omits every additive key is a v1 body, not an extended one.
      expect(
        await attempt(v1Caps()),
        400,
        reason: 'v1 body on the extended path',
      );
    },
  );

  test(
    'v1 PUT never accepts an extended body and never defaults-expands',
    () async {
      final base = AgentPolicy.defaults().toJson();
      final extended = await call(
        'PUT',
        body: {
          ...base,
          'capabilities': {...v1Caps(), ...additiveCaps(true)},
          'expectedRevision': 0,
        },
      );
      expect(extended.status, 400);
      expect(store.writes, 0);

      final v1 = await call(
        'PUT',
        body: {...AgentPolicy.defaults().toWireJson(), 'expectedRevision': 0},
      );
      expect(v1.status, 200);
      for (final key in additiveKeys) {
        expect((v1.json! as Map)['capabilities']! as Map, isNot(contains(key)));
        expect((store.policy.toJson()['capabilities']! as Map)[key], isFalse);
      }
    },
  );

  test(
    'v1 PUT preserves the stored additive bits under the same CAS',
    () async {
      store.policy = AgentPolicy.defaults()
          .copyWith(enabled: true, capabilities: armedCaps())
          .withRevision(1);
      final storedCaps = store.policy.toJson()['capabilities']! as Map;
      expect(storedCaps['appReadConversations'], isTrue);
      expect(storedCaps['appReadMessages'], isTrue);

      // A legacy v1 client toggles planning and resubmits its closed document.
      final legacy = AgentPolicy.defaults().copyWith(
        enabled: true,
        capabilities: const {AgentCapability.planning: true},
      );
      final saved = await call(
        'PUT',
        body: {...legacy.toWireJson(), 'revision': 1, 'expectedRevision': 1},
      );
      expect(saved.status, 200);
      final capabilities = store.policy.toJson()['capabilities']! as Map;
      expect(capabilities['planning'], isTrue);
      expect(
        capabilities['appReadConversations'],
        isTrue,
        reason: 'stored additive bit must survive a legacy save',
      );
      expect(
        capabilities['appReadMessages'],
        isTrue,
        reason: 'stored additive bit must survive a legacy save',
      );
      expect(capabilities['appReadGroups'], isFalse);
      // The v1 response body still stays closed for the shipped parser.
      expect(
        ((saved.json! as Map)['capabilities']! as Map).keys.toSet(),
        v1Caps().keys.toSet(),
      );

      final revokedRead = await call('GET', query: {'caps': 'additive'});
      final projected = ((revokedRead.json! as Map)['capabilities']! as Map)
          .cast<String, Object?>();
      expect(projected['appReadConversations'], isTrue);
      expect(projected['planning'], isTrue);
    },
  );

  test(
    'mixed old and new saves keep bits and revision cadence intact',
    () async {
      final extendedBody = {
        ...AgentPolicy.defaults().toJson(),
        'capabilities': {...v1Caps(), ...additiveCaps(true)},
        'expectedRevision': 0,
      };
      expect(
        (await call(
          'PUT',
          body: extendedBody,
          query: {'caps': 'additive'},
        )).status,
        200,
      );
      // The legacy save lands between two extended saves.
      final legacy = await call(
        'PUT',
        body: {
          ...AgentPolicy.defaults().toWireJson(),
          'revision': 1,
          'expectedRevision': 1,
        },
      );
      expect(legacy.status, 200);
      for (final key in additiveKeys) {
        expect(
          (store.policy.toJson()['capabilities']! as Map)[key],
          isTrue,
          reason: key,
        );
      }
      final afterLegacy = additiveCaps(false);
      final second = await call(
        'PUT',
        query: {'caps': 'additive'},
        body: {
          ...AgentPolicy.defaults().toJson(),
          'capabilities': {...v1Caps(), ...afterLegacy},
          'revision': 2,
          'expectedRevision': 2,
        },
      );
      expect(second.status, 200);
      final capabilities = store.policy.toJson()['capabilities']! as Map;
      for (final key in additiveKeys) {
        expect(capabilities[key], isFalse, reason: key);
      }
      expect(store.policy.revision, 3);
    },
  );

  test(
    'extended CAS conflicts and authentication revocation fail closed',
    () async {
      final extendedBody = {
        ...AgentPolicy.defaults().toJson(),
        'capabilities': {...v1Caps(), ...additiveCaps(true)},
        'expectedRevision': 0,
      };
      final pipeline = Pipeline(
        router: router,
        authenticate: (request) async {
          final principal = await authenticate(request);
          revoked = true;
          return principal;
        },
      );
      final liveRevoked = await pipeline.handle(
        HostRequest(
          method: 'GET',
          path: path,
          headers: const {'authorization': 'Bearer good'},
          query: const {'caps': 'additive'},
        ),
      );
      expect(
        revoked,
        isTrue,
        reason: 'the route must run its second live check',
      );
      expect(liveRevoked.status, 401);
      revoked = false;

      // A stale expectedRevision conflicts exactly like the v1 path.
      final stored = await call(
        'PUT',
        body: extendedBody,
        query: {'caps': 'additive'},
      );
      expect(stored.status, 200);
      final conflict = await call(
        'PUT',
        query: {'caps': 'additive'},
        body: {...extendedBody, 'expectedRevision': 0},
      );
      expect(conflict.status, 409);
      final conflictOnV1 = await call(
        'PUT',
        body: {...AgentPolicy.defaults().toWireJson(), 'expectedRevision': 0},
      );
      expect(conflictOnV1.status, 409);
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
