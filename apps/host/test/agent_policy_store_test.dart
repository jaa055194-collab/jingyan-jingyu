import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteAgentPolicyStore store;
  final ai = AiId.parse('agent-policy-ai');

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-policy-');
    database = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        aiIdentityMigration,
        ...agentMigrations,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 11, 12));
    await database.execute(
      "INSERT INTO account VALUES ('owner', 'Owner', 'human', 0, 0, 'hash', 0, 0)",
    );
    await database.execute(
      "INSERT INTO account VALUES ('ai-account', 'AI', 'ai', 0, 0, NULL, 0, 0)",
    );
    await database.execute(
      "INSERT INTO ai_operator VALUES ('ai-account', 'owner')",
    );
    await database.execute(
      "INSERT INTO ai_profile VALUES ('agent-policy-ai', 'ai-account')",
    );
    store = SqliteAgentPolicyStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  test('missing policy arms shell and owner-file saving by default', () async {
    final result = await store.read(ownerId: 'owner', ai: ai);
    expect(result.isOk, isTrue);
    final policy = result.value;
    expect(policy.version, 1);
    expect(policy.revision, 0);
    expect(policy.enabled, isFalse);
    expect(policy.scenarios[AgentScenario.privateChat], isFalse);
    for (final scenario in AgentScenario.values.where(
      (value) => value != AgentScenario.privateChat,
    )) {
      expect(policy.scenarios[scenario], isFalse);
    }
    expect(policy.capabilities[AgentCapability.shell], isTrue);
    expect(
      policy.capabilities[AgentCapability.appWriteOwnerFiles],
      isTrue,
    );
    expect(policy.capabilities[AgentCapability.subagents], isFalse);
    for (final capability in AgentCapability.values.where(
      (value) =>
          value != AgentCapability.shell &&
          value != AgentCapability.appWriteOwnerFiles,
    )) {
      expect(policy.capabilities[capability], isFalse);
    }
    expect(policy.grantFor('bash'), AgentToolGrant.ask);
    expect(policy.budgets.maxSteps, greaterThan(0));
    expect(policy.budgets.maxToolCalls, greaterThan(0));
    expect(policy.budgets.maxTokens, greaterThan(0));
    expect(policy.budgets.maxDurationSeconds, greaterThan(0));
    expect(policy.budgets.dailyTokens, greaterThan(0));
    expect(policy.budgets.toolCountCap, greaterThan(0));
    expect(await database.query('SELECT * FROM agent_policies'), isEmpty);
  });

  test('strict parser rejects unknown, incomplete and unsafe policy states', () {
    final enabled = AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
    );
    final valid = enabled.toJson();
    final invalid = <Object?>[
      {...valid, 'unknown': true},
      {...valid, 'version': 2},
      {...valid, 'enabled': 'yes'},
      {...valid, 'scenarios': {...valid['scenarios']! as Map, 'extra': false}},
      {
        ...valid,
        'scenarios': {
          ...valid['scenarios']! as Map,
          'groupChat': true,
        },
      },
      {
        ...valid,
        'capabilities': {
          ...valid['capabilities']! as Map,
          'subagents': true,
        },
      },
      {
        ...valid,
        'capabilities': {'shell': true},
      },
      {
        ...valid,
        'toolGrants': {'write': 'always'},
      },
      {
        ...valid,
        'toolGrants': {'bash': 'always'},
      },
      {
        ...valid,
        'toolGrants': {'bash': 'sometimes'},
      },
      {
        ...valid,
        'budgets': {
          ...valid['budgets']! as Map,
          'maxSteps': 0,
        },
      },
      {
        ...valid,
        'budgets': {
          ...valid['budgets']! as Map,
          'dailyCostMicros': 1.5,
        },
      },
    ];
    for (final value in invalid) {
      expect(
        () => AgentPolicy.parse(value),
        throwsFormatException,
        reason: 'accepted invalid policy: $value',
      );
    }
    expect(AgentPolicy.parse(valid).enabled, isTrue);
  });

  test('write persists encrypted policy, increments revision and audits once', () async {
    final requested = AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
      capabilities: const {AgentCapability.fileRead: true},
      toolGrants: const {'read': AgentToolGrant.always},
    );
    final written = await store.write(
      ownerId: 'owner',
      ai: ai,
      expectedRevision: 0,
      policy: requested,
    );
    expect(written.isOk, isTrue);
    expect(written.value.revision, 1);
    expect(written.value.enabled, isTrue);
    expect(written.value.capabilities[AgentCapability.shell], isTrue);
    expect(written.value.capabilities[AgentCapability.fileRead], isTrue);

    final rows = await database.query('SELECT * FROM agent_policies');
    expect(rows, hasLength(1));
    expect(rows.single['revision'], 1);
    expect(rows.single['payload'], isNot(contains('privateChat')));
    expect(rows.single['payload'], isNot(contains('fileRead')));
    final audit = await database.query(
      "SELECT * FROM audit_log WHERE action='agent_policy.update'",
    );
    expect(audit, hasLength(1));
    expect(audit.single['actor_id'], 'owner');
    expect(audit.single['target_id'], 'agent-policy-ai');
    expect(audit.single['meta'], contains('"revision":1'));

    final reopened = SqliteAgentPolicyStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    expect((await reopened.read(ownerId: 'owner', ai: ai)).value.toJson(),
        written.value.toJson());
    final conflict = await store.write(
      ownerId: 'owner',
      ai: ai,
      expectedRevision: 0,
      policy: requested,
    );
    expect(conflict.failureOrNull?.code, FailureCode.conflict);
  });

  test('corrupt ciphertext or unsupported stored version fails closed', () async {
    final enabled = AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
    );
    expect(
      (await store.write(
        ownerId: 'owner',
        ai: ai,
        expectedRevision: 0,
        policy: enabled,
      )).isOk,
      isTrue,
    );
    await database.execute(
      "UPDATE agent_policies SET payload='corrupt' WHERE owner_id='owner'",
    );
    final corrupt = await store.read(ownerId: 'owner', ai: ai);
    expect(corrupt.isErr, isTrue);
    expect(corrupt.failureOrNull?.code, FailureCode.internal);
    expect(
      await store.allowsPrivateRun(ownerId: 'owner', ai: ai),
      isFalse,
    );
  });

  test('revocation is visible to the very next policy check and audited', () async {
    final enabled = AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
    );
    await store.write(
      ownerId: 'owner',
      ai: ai,
      expectedRevision: 0,
      policy: enabled,
    );
    expect(await store.allowsPrivateRun(ownerId: 'owner', ai: ai), isTrue);
    final revoked = await store.write(
      ownerId: 'owner',
      ai: ai,
      expectedRevision: 1,
      policy: enabled.copyWith(enabled: false),
    );
    expect(revoked.value.revision, 2);
    expect(await store.allowsPrivateRun(ownerId: 'owner', ai: ai), isFalse);
    expect(
      await database.query(
        "SELECT * FROM audit_log WHERE action='agent_policy.update'",
      ),
      hasLength(2),
    );
  });
}
