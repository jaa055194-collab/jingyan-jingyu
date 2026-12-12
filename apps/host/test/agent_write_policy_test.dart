import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_app_tools.dart';
import 'package:jingyu_host/src/agent/agent_policy_routes.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

/// The P3 write families. They are armed through the trusted store only: the
/// shipped v1 parser accepts exactly 12 capability keys and the shipped
/// `caps=additive` parser exactly 21, so neither wire projection may grow.
const _writeBits = ['appWriteMessage', 'appWriteSchedule', 'appWriteMoment'];

/// The closed v1 capability keys the shipped Android switch centre parses.
const _v1Keys = [
  'planning',
  'subagents',
  'skills',
  'memoryRead',
  'memoryWrite',
  'fileRead',
  'fileWrite',
  'shell',
  'web',
  'appRead',
  'appWrite',
  'externalMcp',
];

/// The nine additive P2 read families projected by `caps=additive`.
const _additiveKeys = [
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

void main() {
  group('write capability mappings and body-free summaries', () {
    test('the four write tools map to their capability families', () {
      const gates = {
        'send_message': 'appWriteMessage',
        'create_scheduled_message': 'appWriteSchedule',
        'write_memory': 'memoryWrite',
        'publish_moment': 'appWriteMoment',
      };
      for (final entry in gates.entries) {
        expect(toolAvailabilityIdOf(entry.key), isNull, reason: entry.key);
        expect(
          agentAppToolCapability(entry.key)?.name,
          entry.value,
          reason: entry.key,
        );
      }
      expect(agentAppToolCapability('bash'), isNull);
    });

    test('write families default off and parse as optional-false', () {
      final defaults = AgentPolicy.defaults();
      for (final name in _writeBits) {
        expect(defaults.capabilities[AgentCapability.values.byName(name)],
            isFalse, reason: name);
      }
      // A legacy v1 payload carries none of the new keys and still parses.
      final legacy = <String, Object?>{
        ...defaults.toJson(),
        'capabilities': {
          for (final key in _v1Keys) key: key == 'shell',
        },
      };
      final parsed = AgentPolicy.parse(legacy);
      for (final name in _writeBits) {
        expect(parsed.capabilities[AgentCapability.values.byName(name)],
            isFalse, reason: name);
      }
      expect(parsed.capabilities[AgentCapability.shell], isTrue);
      expect(
        () => AgentPolicy.parse({
          ...legacy,
          'capabilities': {
            ...legacy['capabilities']! as Map,
            'appWriteUnknown': false,
          },
        }),
        throwsFormatException,
      );
    });

    test('neither wire projection grows with the write families', () {
      final armed = AgentPolicy.defaults().copyWith(
        enabled: true,
        capabilities: {
          for (final name in [..._additiveKeys, ..._writeBits])
            AgentCapability.values.byName(name): true,
        },
      );
      final v1 = armed.toWireJson();
      expect((v1['capabilities']! as Map).keys.toSet(), _v1Keys.toSet());
      final extended = armed.toExtendedWireJson();
      expect(
        (extended['capabilities']! as Map).keys.toSet(),
        {..._v1Keys, ..._additiveKeys},
      );
      // The write posture survives the encrypted payload round trip.
      final roundTrip = AgentPolicy.parse(armed.toJson());
      for (final name in _writeBits) {
        expect(roundTrip.capabilities[AgentCapability.values.byName(name)],
            isTrue, reason: name);
      }
    });

    test('send_message summary projects the id and hides the body', () {
      final summary = jsonDecode(
        agentAppToolArgumentsSummary('send_message', {
          'conversationId': 'conv-1',
          'text': 'osmanthus secret body',
        }),
      ) as Map;
      expect(summary, {'conversationId': 'conv-1', 'text': '[provided]'});
      expect(jsonEncode(summary), isNot(contains('osmanthus')));
      final invalid = jsonDecode(
        agentAppToolArgumentsSummary('send_message', {
          'conversationId': 'not a valid id',
          'text': 'osmanthus secret body',
        }),
      ) as Map;
      expect(invalid['conversationId'], '[invalid]');
    });

    test('create_scheduled_message summary keeps a validated timestamp', () {
      final summary = jsonDecode(
        agentAppToolArgumentsSummary('create_scheduled_message', {
          'conversationId': 'conv-1',
          'text': 'later body',
          'deliverAt': '2026-12-13T09:00:00.000Z',
        }),
      ) as Map;
      expect(summary, {
        'conversationId': 'conv-1',
        'text': '[provided]',
        'deliverAt': '2026-12-13T09:00:00.000Z',
      });
      final malformed = jsonDecode(
        agentAppToolArgumentsSummary('create_scheduled_message', {
          'conversationId': 'conv-1',
          'text': 'later body',
          'deliverAt': 'tomorrow please',
        }),
      ) as Map;
      expect(malformed['deliverAt'], '[invalid]');
      expect(jsonEncode(summary), isNot(contains('later body')));
    });

    test('write_memory summary never carries the note body', () {
      final summary = jsonDecode(
        agentAppToolArgumentsSummary('write_memory', {
          'text': 'owner likes osmanthus',
        }),
      ) as Map;
      expect(summary, {'text': '[provided]'});
      expect(jsonEncode(summary), isNot(contains('osmanthus')));
    });

    test('publish_moment summary projects only the bounded visibility', () {
      final summary = jsonDecode(
        agentAppToolArgumentsSummary('publish_moment', {
          'text': 'tea day body',
          'visibility': 'friends',
          'topic': 'tea',
        }),
      ) as Map;
      expect(summary, {
        'text': '[provided]',
        'visibility': 'friends',
        'topic': '[provided]',
      });
      final invalid = jsonDecode(
        agentAppToolArgumentsSummary('publish_moment', {
          'text': 'tea day body',
          'visibility': 'public',
        }),
      ) as Map;
      expect(invalid['visibility'], '[invalid]');
      expect(jsonEncode(summary), isNot(contains('tea day body')));
    });

    test('write grants can never be persisted as always', () {
      for (final name in [
        'send_message',
        'create_scheduled_message',
        'write_memory',
        'publish_moment',
      ]) {
        expect(
          () => AgentPolicy.defaults().copyWith(
            toolGrants: {name: AgentToolGrant.always},
          ),
          throwsFormatException,
          reason: name,
        );
      }
    });
  });

  group('trusted store and policy routes', () {
    late Directory directory;
    late SqliteDatabase db;
    late AesGcmColumnCipher cipher;
    late FakeClock clock;
    late SqliteAgentPolicyStore policies;
    late Router router;
    final ai = AiId.parse('agent-ai');
    const path = '/api/v1/ai-profiles/agent-ai/agent-policy';

    Future<Principal?> authenticate(HostRequest request) async =>
        request.headers['authorization'] == 'Bearer good'
        ? const Principal(accountId: 'owner', deviceId: 'device')
        : null;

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

    Map<String, Object?> v1Caps() => {for (final key in _v1Keys) key: false};

    /// Arms the three write families through the trusted store API.
    Future<AgentPolicy> armWrites() async {
      final armed = AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
        capabilities: {
          for (final name in _writeBits)
            AgentCapability.values.byName(name): true,
        },
      );
      final saved = await policies.write(
        ownerId: 'owner',
        ai: ai,
        expectedRevision: 0,
        policy: armed,
      );
      expect(saved.isOk, isTrue, reason: '${saved.failureOrNull}');
      return saved.value;
    }

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('agent-write-policy-');
      db = await SqliteDatabase.open(
        '${directory.path}/host.sqlite',
        migrations: defaultMigrationPlan(),
      );
      cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
      clock = FakeClock(DateTime.utc(2026, 12, 12, 9));
      policies = SqliteAgentPolicyStore(
        database: db,
        cipher: cipher,
        clock: clock,
      );
      for (final (id, kind) in [('owner', 'human'), ('ai-account', 'ai')]) {
        await db.execute(
          'INSERT INTO account '
          '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
          'VALUES (?,?,?,0,0,?,0,0)',
          [id, id, kind, kind == 'ai' ? null : 'hash'],
        );
      }
      await db.execute(
        "INSERT INTO ai_operator(ai_id,operator_id) VALUES ('ai-account','owner')",
      );
      await db.execute(
        "INSERT INTO ai_profile VALUES ('agent-ai', 'ai-account')",
      );
      router = Router();
      mountAgentPolicyRoutes(router, store: policies, authenticate: authenticate);
    });

    tearDown(() async {
      await db.close();
      cipher.dispose();
      if (await directory.exists()) await directory.delete(recursive: true);
    });

    test('write bits round-trip encrypted and stay out of both wires', () async {
      final saved = await armWrites();
      final loaded = await policies.read(ownerId: 'owner', ai: ai);
      expect(loaded.isOk, isTrue);
      for (final name in _writeBits) {
        expect(
          loaded.value.capabilities[AgentCapability.values.byName(name)],
          isTrue,
          reason: name,
        );
      }
      final rows = await db.query('SELECT payload FROM agent_policies');
      expect(rows.single['payload'], isNot(contains('appWriteMessage')));
      expect(
        (saved.toWireJson()['capabilities']! as Map).keys.toSet(),
        _v1Keys.toSet(),
      );
      expect(
        (saved.toExtendedWireJson()['capabilities']! as Map).keys.toSet(),
        {..._v1Keys, ..._additiveKeys},
      );
    });

    test('v1 GET stays closed even with write bits armed', () async {
      await armWrites();
      final response = await call('GET');
      expect(response.status, 200);
      expect(
        ((response.json! as Map)['capabilities']! as Map).keys.toSet(),
        _v1Keys.toSet(),
      );
    });

    test('extended GET stays at the published 21-key contract', () async {
      await armWrites();
      final response = await call('GET', query: {'caps': 'additive'});
      expect(response.status, 200);
      expect(
        ((response.json! as Map)['capabilities']! as Map).keys.toSet(),
        {..._v1Keys, ..._additiveKeys},
      );
    });

    test('a 21-key extended save succeeds and preserves the write bits', () async {
      final armed = await armWrites();
      final body = {
        ...AgentPolicy.defaults().toWireJson(),
        'capabilities': {
          ...v1Caps(),
          for (final key in _additiveKeys) key: false,
          'planning': true,
        },
        'revision': armed.revision,
        'expectedRevision': armed.revision,
      };
      final response = await call(
        'PUT',
        body: body,
        query: {'caps': 'additive'},
      );
      expect(response.status, 200, reason: '${response.json}');
      expect(
        ((response.json! as Map)['capabilities']! as Map).keys.toSet(),
        {..._v1Keys, ..._additiveKeys},
      );
      final loaded = await policies.read(ownerId: 'owner', ai: ai);
      expect(loaded.value.capabilities[AgentCapability.planning], isTrue);
      for (final name in _writeBits) {
        expect(
          loaded.value.capabilities[AgentCapability.values.byName(name)],
          isTrue,
          reason: '$name must survive an extended save that cannot name it',
        );
      }
    });

    test('a 24-key extended body naming the write bits is rejected', () async {
      final armed = await armWrites();
      final response = await call(
        'PUT',
        query: {'caps': 'additive'},
        body: {
          ...AgentPolicy.defaults().toWireJson(),
          'capabilities': {
            ...v1Caps(),
            for (final key in _additiveKeys) key: false,
            for (final name in _writeBits) name: true,
          },
          'revision': armed.revision,
          'expectedRevision': armed.revision,
        },
      );
      expect(response.status, 400);
      final loaded = await policies.read(ownerId: 'owner', ai: ai);
      expect(loaded.value.revision, armed.revision);
    });

    test('write opt-in GET projects 24 keys and a 24-key PUT round-trips', () async {
      final armed = await armWrites();
      final fetched = await call('GET', query: {'caps': 'additive-write'});
      expect(fetched.status, 200);
      expect(
        ((fetched.json! as Map)['capabilities']! as Map).keys.toSet(),
        {..._v1Keys, ..._additiveKeys, ..._writeBits},
      );
      final saved = await call(
        'PUT',
        query: {'caps': 'additive-write'},
        body: {
          ...AgentPolicy.defaults().toJson(),
          'capabilities': {
            ...v1Caps(),
            for (final key in _additiveKeys) key: true,
            'appWriteMessage': false,
            'appWriteSchedule': true,
            'appWriteMoment': true,
          },
          'revision': armed.revision,
          'expectedRevision': armed.revision,
        },
      );
      expect(saved.status, 200, reason: '${saved.json}');
      expect(
        ((saved.json! as Map)['capabilities']! as Map).keys.toSet(),
        {..._v1Keys, ..._additiveKeys, ..._writeBits},
      );
      final loaded = await policies.read(ownerId: 'owner', ai: ai);
      expect(loaded.isOk, isTrue);
      expect(loaded.value.revision, armed.revision + 1);
      expect(
        loaded.value.capabilities[AgentCapability.appWriteMessage],
        isFalse,
      );
      expect(
        loaded.value.capabilities[AgentCapability.appWriteSchedule],
        isTrue,
      );
      expect(loaded.value.capabilities[AgentCapability.appWriteMoment], isTrue);
      for (final key in _additiveKeys) {
        expect(
          loaded.value.capabilities[AgentCapability.values.byName(key)],
          isTrue,
          reason: key,
        );
      }
    });

    test('a 21-key body on the write opt-in is rejected without a write', () async {
      final armed = await armWrites();
      final response = await call(
        'PUT',
        query: {'caps': 'additive-write'},
        body: {
          ...AgentPolicy.defaults().toJson(),
          'capabilities': {
            ...v1Caps(),
            for (final key in _additiveKeys) key: false,
          },
          'revision': armed.revision,
          'expectedRevision': armed.revision,
        },
      );
      expect(response.status, 400);
      final loaded = await policies.read(ownerId: 'owner', ai: ai);
      expect(loaded.value.revision, armed.revision);
    });

    test('a v1 save preserves the write bits under the same CAS', () async {
      final armed = await armWrites();
      final response = await call(
        'PUT',
        body: {
          ...AgentPolicy.defaults().toWireJson(),
          'capabilities': {...v1Caps(), 'planning': true},
          'revision': armed.revision,
          'expectedRevision': armed.revision,
        },
      );
      expect(response.status, 200, reason: '${response.json}');
      expect(
        ((response.json! as Map)['capabilities']! as Map).keys.toSet(),
        _v1Keys.toSet(),
      );
      final loaded = await policies.read(ownerId: 'owner', ai: ai);
      expect(loaded.value.capabilities[AgentCapability.planning], isTrue);
      for (final name in _writeBits) {
        expect(
          loaded.value.capabilities[AgentCapability.values.byName(name)],
          isTrue,
          reason: '$name must survive a legacy save',
        );
      }
    });

    test('a v1 body naming the write bits is still rejected', () async {
      final armed = await armWrites();
      final response = await call(
        'PUT',
        body: {
          ...AgentPolicy.defaults().toWireJson(),
          'capabilities': {
            ...v1Caps(),
            for (final name in _writeBits) name: true,
          },
          'revision': armed.revision,
          'expectedRevision': armed.revision,
        },
      );
      expect(response.status, 400);
    });
  });
}
