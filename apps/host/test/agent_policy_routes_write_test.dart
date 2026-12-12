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

/// The `caps=additive-write` opt-in: a NEW exact value that projects the 24-key
/// capability set (12 required + 9 additive read + 3 P3 write).
///
/// The compatibility invariant is the whole point of this file:
///
/// - the plain v1 document stays byte-identical at exactly 12 capability keys,
/// - `caps=additive` stays byte-identical at exactly 21,
/// - only `caps=additive-write` projects 24, and a write PUT must carry exactly
///   those 24 keys under the existing CAS and live-bearer recheck.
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
  const writeKeys = ['appWriteMessage', 'appWriteSchedule', 'appWriteMoment'];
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

  /// Exactly the three P3 write family keys with one shared value.
  Map<String, Object?> writeCaps(bool value) => {
    for (final key in writeKeys) key: value,
  };

  /// The exact 24-key capability object of the write opt-in.
  Map<String, Object?> writeWireCaps({
    bool additive = false,
    bool write = false,
  }) => {...v1Caps(), ...additiveCaps(additive), ...writeCaps(write)};

  /// Stored posture with readable families and two write families armed.
  Map<AgentCapability, bool> armedCaps() => {
    for (final key in [...additiveKeys, ...writeKeys])
      AgentCapability.values.byName(key): false,
    AgentCapability.appReadConversations: true,
    AgentCapability.appReadMessages: true,
    AgentCapability.appWriteMessage: true,
    AgentCapability.appWriteSchedule: true,
  };

  setUp(() {
    store = _PolicyStore();
    revoked = false;
    router = Router();
    mountAgentPolicyRoutes(router, store: store, authenticate: authenticate);
  });

  test(
    'v1 and caps=additive responses stay byte-identical with write bits stored',
    () async {
      // The stored policy carries the P3 write posture; neither published
      // projection may grow because of it.
      final armed = AgentPolicy.defaults().copyWith(
        enabled: true,
        capabilities: armedCaps(),
      );
      store.policy = armed;

      final plain = await call('GET');
      expect(plain.status, 200);
      expect(_wire(plain.json), _wire(armed.toWireJson()));
      expect(
        ((plain.json! as Map)['capabilities']! as Map).keys.toSet(),
        v1Caps().keys.toSet(),
      );

      final extended = await call('GET', query: {'caps': 'additive'});
      expect(extended.status, 200);
      expect(_wire(extended.json), _wire(armed.toExtendedWireJson()));
      expect(((extended.json! as Map)['capabilities']! as Map).keys.toSet(), {
        ...v1Caps().keys,
        ...additiveKeys,
      });
      final extendedCaps = ((extended.json! as Map)['capabilities']! as Map)
          .cast<String, Object?>();
      for (final key in writeKeys) {
        expect(extendedCaps.containsKey(key), isFalse, reason: key);
      }
      // Top-level shape is identical for all three projections.
      expect(
        (plain.json! as Map).keys.toSet(),
        (extended.json! as Map).keys.toSet(),
      );
    },
  );

  test('caps=additive-write is the only query that projects 24 keys', () async {
    store.policy = AgentPolicy.defaults().copyWith(
      enabled: true,
      capabilities: armedCaps(),
    );
    final write = await call('GET', query: {'caps': 'additive-write'});
    expect(write.status, 200);
    final caps = ((write.json! as Map)['capabilities']! as Map)
        .cast<String, Object?>();
    expect(caps.keys.toSet(), {
      ...v1Caps().keys,
      ...additiveKeys,
      ...writeKeys,
    });
    expect(caps, hasLength(24));
    for (final key in writeKeys) {
      expect(
        caps[key],
        key == 'appWriteMessage' || key == 'appWriteSchedule',
        reason: key,
      );
    }
    for (final key in additiveKeys) {
      expect(
        caps[key],
        key == 'appReadConversations' || key == 'appReadMessages',
        reason: key,
      );
    }
    // Same top-level document shape, only the capabilities map differs.
    final plain = await call('GET');
    expect(
      (write.json! as Map).keys.toSet(),
      (plain.json! as Map).keys.toSet(),
    );
    // A near miss never unlocks the 24-key projection.
    for (final query in [
      {'caps': 'additive-write '},
      {'caps': 'Additive-Write'},
      {'caps': 'additive_write'},
      {'caps': ' additive-write'},
      {'cap': 'additive-write'},
      {'caps': 'additive-write', 'x': '1'},
    ]) {
      expect(
        (await call('GET', query: query)).status,
        400,
        reason: '$query must not unlock the write projection',
      );
    }
    // The additive opt-in still projects exactly 21.
    final extended = await call('GET', query: {'caps': 'additive'});
    expect(((extended.json! as Map)['capabilities']! as Map), hasLength(21));
  });

  test(
    'a 24-key write PUT round-trips all bits under CAS and projects them back',
    () async {
      final stored = await call(
        'PUT',
        query: {'caps': 'additive-write'},
        body: {
          ...AgentPolicy.defaults().toJson(),
          'capabilities': writeWireCaps(additive: true, write: true),
          'expectedRevision': 0,
        },
      );
      expect(stored.status, 200, reason: '${stored.json}');
      final caps = ((stored.json! as Map)['capabilities']! as Map)
          .cast<String, Object?>();
      expect(caps, hasLength(24));
      for (final key in [...additiveKeys, ...writeKeys]) {
        expect(caps[key], isTrue, reason: key);
      }
      expect(store.writes, 1);
      expect(store.policy.revision, 1);
      for (final key in [...additiveKeys, ...writeKeys]) {
        expect(
          store.policy.capabilities[AgentCapability.values.byName(key)],
          isTrue,
          reason: key,
        );
      }
      final readBack = await call('GET', query: {'caps': 'additive-write'});
      expect(
        _wire(((readBack.json! as Map)['capabilities']! as Map)),
        _wire(caps),
      );
      // The v1 projection of the same saved revision stays exactly 12 keys.
      final plain = await call('GET');
      expect(
        ((plain.json! as Map)['capabilities']! as Map).keys.toSet(),
        v1Caps().keys.toSet(),
      );
    },
  );

  test(
    'a write PUT rejects partial, unknown and malformed 21/24-key bodies',
    () async {
      Future<int> attempt(Map<String, Object?> capabilities) => call(
        'PUT',
        query: {'caps': 'additive-write'},
        body: {
          ...AgentPolicy.defaults().toJson(),
          'capabilities': capabilities,
          'expectedRevision': 0,
        },
      ).then((response) => response.status);

      final full = writeWireCaps(additive: false, write: false);
      final missingWrite = {...full}..remove('appWriteMessage');
      expect(await attempt(missingWrite), 400, reason: 'missing write bit');
      final missingAdditive = {...full}..remove('appReadPersona');
      expect(await attempt(missingAdditive), 400, reason: 'missing read bit');
      final unknown = {...full, 'appWriteUnknown': false};
      expect(await attempt(unknown), 400, reason: 'unknown key');
      final malformed = {...full}..['appWriteMoment'] = 'yes';
      expect(await attempt(malformed), 400, reason: 'non-boolean bit');
      // A 21-key additive body (and a 12-key v1 body) on the write opt-in must
      // fail closed instead of silently defaulting the write families off.
      expect(
        await attempt({...v1Caps(), ...additiveCaps(false)}),
        400,
        reason: '21-key body on the write opt-in',
      );
      expect(
        await attempt(v1Caps()),
        400,
        reason: 'v1 body on the write opt-in',
      );
      expect(store.writes, 0);
      expect(store.policy.revision, 0);
    },
  );

  test('a 24-key body on the additive opt-in is still rejected', () async {
    final response = await call(
      'PUT',
      query: {'caps': 'additive'},
      body: {
        ...AgentPolicy.defaults().toJson(),
        'capabilities': writeWireCaps(additive: true, write: true),
        'expectedRevision': 0,
      },
    );
    expect(response.status, 400);
    expect(store.writes, 0);
    // ...and on the plain v1 path too.
    final plain = await call(
      'PUT',
      body: {
        ...AgentPolicy.defaults().toWireJson(),
        'capabilities': writeWireCaps(additive: true, write: true),
        'expectedRevision': 0,
      },
    );
    expect(plain.status, 400);
    expect(store.writes, 0);
  });

  test('mixed v1, additive and write saves keep every stored bit', () async {
    // 1. A write opt-in save arms two write families and one read family.
    final first = await call(
      'PUT',
      query: {'caps': 'additive-write'},
      body: {
        ...AgentPolicy.defaults().toJson(),
        'capabilities': {
          ...writeWireCaps(additive: false, write: false),
          'appWriteMessage': true,
          'appWriteSchedule': true,
          'appReadConversations': true,
        },
        'expectedRevision': 0,
      },
    );
    expect(first.status, 200, reason: '${first.json}');

    // 2. A legacy v1 save cannot name any additive or write bit; every stored
    //    bit outside the 12-key body must survive under the same CAS.
    final legacy = await call(
      'PUT',
      body: {
        ...AgentPolicy.defaults().toWireJson(),
        'capabilities': {...v1Caps(), 'planning': true},
        'revision': 1,
        'expectedRevision': 1,
      },
    );
    expect(legacy.status, 200, reason: '${legacy.json}');
    var caps = store.policy.toJson()['capabilities']! as Map;
    expect(caps['planning'], isTrue);
    expect(caps['appReadConversations'], isTrue);
    expect(caps['appWriteMessage'], isTrue);
    expect(caps['appWriteSchedule'], isTrue);
    expect(caps['appWriteMoment'], isFalse);

    // 3. A 21-key additive save cannot name the write bits either.
    final additive = await call(
      'PUT',
      query: {'caps': 'additive'},
      body: {
        ...AgentPolicy.defaults().toJson(),
        'capabilities': {
          ...v1Caps(),
          ...additiveCaps(false),
          'appReadMessages': true,
        },
        'revision': 2,
        'expectedRevision': 2,
      },
    );
    expect(additive.status, 200, reason: '${additive.json}');
    caps = store.policy.toJson()['capabilities']! as Map;
    expect(caps['appReadConversations'], isFalse);
    expect(caps['appReadMessages'], isTrue);
    expect(caps['appWriteMessage'], isTrue);
    expect(caps['appWriteSchedule'], isTrue);
    expect(caps['appWriteMoment'], isFalse);

    // 4. A 24-key write save owns every bit explicitly.
    final write = await call(
      'PUT',
      query: {'caps': 'additive-write'},
      body: {
        ...AgentPolicy.defaults().toJson(),
        'capabilities': {
          ...writeWireCaps(additive: false, write: false),
          'appWriteSchedule': true,
          'appWriteMoment': true,
        },
        'revision': 3,
        'expectedRevision': 3,
      },
    );
    expect(write.status, 200, reason: '${write.json}');
    caps = store.policy.toJson()['capabilities']! as Map;
    expect(store.policy.revision, 4);
    expect(caps['planning'], isFalse);
    expect(caps['appReadMessages'], isFalse);
    expect(caps['appWriteMessage'], isFalse);
    expect(caps['appWriteSchedule'], isTrue);
    expect(caps['appWriteMoment'], isTrue);
  });

  test(
    'write opt-in honours CAS conflicts and live bearer revocation',
    () async {
      final body = {
        ...AgentPolicy.defaults().toJson(),
        'capabilities': writeWireCaps(additive: true, write: true),
        'expectedRevision': 0,
      };
      expect(
        (await call(
          'PUT',
          query: {'caps': 'additive-write'},
          body: body,
        )).status,
        200,
      );
      final conflict = await call(
        'PUT',
        query: {'caps': 'additive-write'},
        body: body,
      );
      expect(conflict.status, 409);

      revoked = false;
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
          query: const {'caps': 'additive-write'},
        ),
      );
      expect(
        revoked,
        isTrue,
        reason: 'the route must run its second live check',
      );
      expect(liveRevoked.status, 401);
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
