import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/cipher.dart';
import '../audit/audit_log.dart';
import '../storage/database.dart';
import '../storage/sqlite_audit_log.dart';

/// Agent trigger scenarios. Only owner-AI private chat is available in P1.
enum AgentScenario { privateChat, groupChat, voice, proactive, schedule }

/// Independently gated capability families.
enum AgentCapability {
  planning,
  subagents,
  skills,
  memoryRead,
  memoryWrite,
  fileRead,
  fileWrite,
  shell,
  web,
  appRead,
  appWrite,
  externalMcp,

  /// P2 read-only in-process app tools, one switch per tool family. Every one
  /// defaults to false and is additive on the v1 wire: a payload written by an
  /// older client simply omits the key, which parses as disabled.
  appReadConversations,
  appReadMessages,
  appReadGroups,
  appReadProfile,
  appReadSearch,
  appReadFavorites,
  appReadSchedule,
  appReadMoments,
  appReadPersona,

  /// P3 owner-on-behalf write tools, one switch per tool family. Every one
  /// defaults to false, parses as optional-false and is projected by NEITHER
  /// wire document: the shipped v1 parser accepts exactly 12 capability keys
  /// and the shipped `caps=additive` parser exactly 21. They are armed through
  /// the trusted store API until a client that knows those keys ships.
  appWriteMessage,
  appWriteSchedule,
  appWriteMoment,
  appWriteOwnerFiles,

  /// R3/D2 `create_document`: owner-approved binary document deliverables.
  /// Like [appWriteOwnerFiles] this is an internal family: default-off,
  /// optional-false on parse and projected by NO published wire document, so
  /// neither the closed v1 map nor the additive/write opt-in projections grow.
  appWriteDocuments,
}

/// Capability keys added after the first shipped v1 policy document. They are
/// optional on parse (absent means false) so legacy encrypted payloads and
/// legacy client PUTs keep working; unknown keys are still rejected.
const Set<AgentCapability> additiveAgentCapabilities = {
  AgentCapability.appReadConversations,
  AgentCapability.appReadMessages,
  AgentCapability.appReadGroups,
  AgentCapability.appReadProfile,
  AgentCapability.appReadSearch,
  AgentCapability.appReadFavorites,
  AgentCapability.appReadSchedule,
  AgentCapability.appReadMoments,
  AgentCapability.appReadPersona,
};

/// The capability keys every shipped v1 policy document must carry. Pinned
/// explicitly: [AgentCapability.values] grows with internal families that the
/// published closed-map parsers cannot accept.
const Set<AgentCapability> requiredAgentCapabilities = {
  AgentCapability.planning,
  AgentCapability.subagents,
  AgentCapability.skills,
  AgentCapability.memoryRead,
  AgentCapability.memoryWrite,
  AgentCapability.fileRead,
  AgentCapability.fileWrite,
  AgentCapability.shell,
  AgentCapability.web,
  AgentCapability.appRead,
  AgentCapability.appWrite,
  AgentCapability.externalMcp,
};

/// P3 write families: default-off, optional on parse, trusted-store-only.
const Set<AgentCapability> writeAgentCapabilities = {
  AgentCapability.appWriteMessage,
  AgentCapability.appWriteSchedule,
  AgentCapability.appWriteMoment,
};

/// The exact extended (`caps=additive`) wire capability set: the 12 required
/// keys plus the nine additive P2 read families. Pinned explicitly so a new
/// internal family can never widen the published client contract.
const Set<AgentCapability> extendedWireAgentCapabilities = {
  ...requiredAgentCapabilities,
  ...additiveAgentCapabilities,
};

/// The exact `caps=additive-write` wire capability set: the 12 required keys,
/// the nine additive P2 read families and the three P3 write families (24).
/// Pinned explicitly: this is the ONLY wire document that names a write
/// family, and it is served only to a client that asked for it by that exact
/// opt-in value.
const Set<AgentCapability> writeWireAgentCapabilities = {
  ...extendedWireAgentCapabilities,
  ...writeAgentCapabilities,
};

/// Every family a legacy document may omit (absent means false) and that no
/// wire document projects: the P2 read families and the P3 write families.
const Set<AgentCapability> optionalAgentCapabilities = {
  ...additiveAgentCapabilities,
  ...writeAgentCapabilities,
  AgentCapability.appWriteOwnerFiles,
  AgentCapability.appWriteDocuments,
};

/// Durable per-tool posture. Session grants are run-scoped when enforced.
enum AgentToolGrant {
  deny('deny'),
  ask('ask'),
  sessionAllow('session-allow'),
  always('always');

  const AgentToolGrant(this.wire);
  final String wire;

  static AgentToolGrant parse(Object? value) {
    for (final grant in values) {
      if (grant.wire == value) return grant;
    }
    throw const FormatException('Invalid agent tool grant');
  }
}

final class AgentBudgets {
  const AgentBudgets({
    required this.maxSteps,
    required this.maxToolCalls,
    required this.maxTokens,
    required this.maxCostMicros,
    required this.maxDurationSeconds,
    required this.dailyTokens,
    required this.dailyCostMicros,
    required this.toolCountCap,
  });

  factory AgentBudgets.defaults() => const AgentBudgets(
    maxSteps: 8,
    maxToolCalls: 8,
    maxTokens: 32768,
    maxCostMicros: 1000000,
    maxDurationSeconds: 600,
    dailyTokens: 100000,
    dailyCostMicros: 5000000,
    toolCountCap: 16,
  );

  final int maxSteps;
  final int maxToolCalls;
  final int maxTokens;
  final int maxCostMicros;
  final int maxDurationSeconds;
  final int dailyTokens;
  final int dailyCostMicros;
  final int toolCountCap;

  static const _keys = {
    'maxSteps',
    'maxToolCalls',
    'maxTokens',
    'maxCostMicros',
    'maxDurationSeconds',
    'dailyTokens',
    'dailyCostMicros',
    'toolCountCap',
  };

  Map<String, Object?> toJson() => {
    'maxSteps': maxSteps,
    'maxToolCalls': maxToolCalls,
    'maxTokens': maxTokens,
    'maxCostMicros': maxCostMicros,
    'maxDurationSeconds': maxDurationSeconds,
    'dailyTokens': dailyTokens,
    'dailyCostMicros': dailyCostMicros,
    'toolCountCap': toolCountCap,
  };

  factory AgentBudgets.parse(Object? raw) {
    final json = _object(raw, 'budgets', _keys);
    int value(String key, int minimum, int maximum) {
      final number = json[key];
      if (number is! int || number < minimum || number > maximum) {
        throw FormatException('Invalid agent budget $key');
      }
      return number;
    }

    return AgentBudgets(
      maxSteps: value('maxSteps', 1, 64),
      maxToolCalls: value('maxToolCalls', 1, 128),
      maxTokens: value('maxTokens', 1, 10000000),
      maxCostMicros: value('maxCostMicros', 1, 1000000000000000),
      maxDurationSeconds: value('maxDurationSeconds', 1, 86400),
      dailyTokens: value('dailyTokens', 1, 1000000000),
      dailyCostMicros: value('dailyCostMicros', 1, 1000000000000000),
      toolCountCap: value('toolCountCap', 1, 64),
    );
  }
}

/// Immutable, strictly parsed and versioned owner/AI policy.
final class AgentPolicy {
  AgentPolicy._({
    required this.version,
    required this.revision,
    required this.enabled,
    required Map<AgentScenario, bool> scenarios,
    required Map<AgentCapability, bool> capabilities,
    required Map<String, AgentToolGrant> toolGrants,
    required this.budgets,
  }) : scenarios = Map.unmodifiable(scenarios),
       capabilities = Map.unmodifiable(capabilities),
       toolGrants = Map.unmodifiable(toolGrants);

  factory AgentPolicy.defaults() => AgentPolicy._(
    version: 1,
    revision: 0,
    enabled: false,
    scenarios: {for (final value in AgentScenario.values) value: false},
    capabilities: {
      for (final value in AgentCapability.values)
        value:
            value == AgentCapability.shell ||
            value == AgentCapability.appWriteOwnerFiles,
    },
    toolGrants: const {'bash': AgentToolGrant.ask},
    budgets: AgentBudgets.defaults(),
  );

  final int version;
  final int revision;
  final bool enabled;
  final Map<AgentScenario, bool> scenarios;
  final Map<AgentCapability, bool> capabilities;
  final Map<String, AgentToolGrant> toolGrants;
  final AgentBudgets budgets;

  static const _keys = {
    'version',
    'revision',
    'enabled',
    'scenarios',
    'capabilities',
    'toolGrants',
    'budgets',
  };

  AgentToolGrant grantFor(String toolName) =>
      toolGrants[toolName] ?? AgentToolGrant.ask;

  bool capabilityEnabled(AgentCapability capability) =>
      capability == AgentCapability.subagents
      ? false
      : capabilities[capability] == true;

  AgentPolicy copyWith({
    bool? enabled,
    Map<AgentScenario, bool>? scenarios,
    Map<AgentCapability, bool>? capabilities,
    Map<String, AgentToolGrant>? toolGrants,
    AgentBudgets? budgets,
  }) {
    return AgentPolicy._(
      version: version,
      revision: revision,
      enabled: enabled ?? this.enabled,
      scenarios: {...this.scenarios, ...?scenarios},
      capabilities: {...this.capabilities, ...?capabilities},
      toolGrants: {...this.toolGrants, ...?toolGrants},
      budgets: budgets ?? this.budgets,
    ).._validateSafety();
  }

  AgentPolicy withRevision(int value) => AgentPolicy._(
    version: version,
    revision: value,
    enabled: enabled,
    scenarios: scenarios,
    capabilities: capabilities,
    toolGrants: toolGrants,
    budgets: budgets,
  );

  Map<String, Object?> toJson() => {
    'version': version,
    'revision': revision,
    'enabled': enabled,
    'scenarios': {
      for (final entry in scenarios.entries) entry.key.name: entry.value,
    },
    'capabilities': {
      for (final entry in capabilities.entries) entry.key.name: entry.value,
    },
    'toolGrants': {
      for (final entry in toolGrants.entries) entry.key: entry.value.wire,
    },
    'budgets': budgets.toJson(),
  };

  /// HTTP v1 projection of [toJson], used by the policy routes.
  ///
  /// The shipped Android switch centre parses `capabilities` as a CLOSED map:
  /// an unknown key or a changed key count throws in its `fromJson`. The v1
  /// response therefore keeps exactly the pre-P2 capability keys, so existing
  /// clients keep parsing. The additive P2 app-tool families and the P3 write
  /// families stay in the encrypted payload ([toJson]) and are enabled through
  /// the trusted store API until a client that knows those keys ships.
  Map<String, Object?> toWireJson() => {
    ...toJson(),
    'capabilities': {
      for (final entry in capabilities.entries)
        if (!optionalAgentCapabilities.contains(entry.key))
          entry.key.name: entry.value,
    },
  };

  /// Extended wire projection for clients that explicitly opted in through the
  /// `caps=additive` query: identical to [toWireJson] except that the nine
  /// additive P2 capability families are projected explicitly. It is never
  /// served by default, so the shipped closed-map parser keeps working. The
  /// P3 write families are deliberately NOT projected: the shipped extended
  /// parser accepts exactly these 21 keys.
  Map<String, Object?> toExtendedWireJson() {
    final v1 = toWireJson();
    return {
      ...v1,
      'capabilities': {
        ...(v1['capabilities']! as Map<String, Object?>),
        for (final capability in additiveAgentCapabilities)
          capability.name: capabilities[capability] == true,
      },
    };
  }

  /// Write wire projection for clients that explicitly opted in through the
  /// `caps=additive-write` query: identical to [toExtendedWireJson] plus the
  /// three P3 write capability families (24 keys). It is never served by
  /// default and never answers a `caps=additive` GET, so neither published
  /// projection widens. A write PUT carries exactly these 24 keys, so a write
  /// client owns every stored bit explicitly.
  Map<String, Object?> toWriteWireJson() {
    final extended = toExtendedWireJson();
    return {
      ...extended,
      'capabilities': {
        ...(extended['capabilities']! as Map<String, Object?>),
        for (final capability in writeAgentCapabilities)
          capability.name: capabilities[capability] == true,
      },
    };
  }

  factory AgentPolicy.parse(Object? raw) {
    final json = _object(raw, 'policy', _keys);
    final version = json['version'];
    final revision = json['revision'];
    final enabled = json['enabled'];
    if (version != 1 || revision is! int || revision < 0 || enabled is! bool) {
      throw const FormatException('Invalid agent policy header');
    }
    final scenariosRaw = _object(
      json['scenarios'],
      'scenarios',
      AgentScenario.values.map((value) => value.name).toSet(),
    );
    final capabilitiesRaw = _capabilities(json['capabilities']);
    final scenarios = <AgentScenario, bool>{};
    for (final scenario in AgentScenario.values) {
      final value = scenariosRaw[scenario.name];
      if (value is! bool ||
          scenario != AgentScenario.privateChat && value == true) {
        throw FormatException('Invalid agent scenario ${scenario.name}');
      }
      scenarios[scenario] = value;
    }
    final capabilities = <AgentCapability, bool>{};
    for (final capability in AgentCapability.values) {
      final present = capabilitiesRaw.containsKey(capability.name);
      final value = capabilitiesRaw[capability.name];
      if (present && value is! bool ||
          capability == AgentCapability.subagents && value == true) {
        throw FormatException('Invalid agent capability ${capability.name}');
      }
      capabilities[capability] = present ? value as bool : false;
    }
    final grantsRaw = json['toolGrants'];
    if (grantsRaw is! Map || grantsRaw.length > 64) {
      throw const FormatException('Invalid agent tool grants');
    }
    final grants = <String, AgentToolGrant>{};
    for (final entry in grantsRaw.entries) {
      final name = entry.key;
      if (name is! String ||
          !RegExp(r'^[A-Za-z][A-Za-z0-9_.:-]{0,127}$').hasMatch(name)) {
        throw const FormatException('Invalid agent tool name');
      }
      final grant = AgentToolGrant.parse(entry.value);
      if (grant == AgentToolGrant.always && !_alwaysAllowable(name)) {
        throw FormatException('Tool $name cannot be always allowed');
      }
      grants[name] = grant;
    }
    final policy = AgentPolicy._(
      version: 1,
      revision: revision,
      enabled: enabled,
      scenarios: scenarios,
      capabilities: capabilities,
      toolGrants: grants,
      budgets: AgentBudgets.parse(json['budgets']),
    );
    policy._validateSafety();
    return policy;
  }

  void _validateSafety() {
    if (version != 1 || revision < 0) {
      throw const FormatException('Invalid agent policy version');
    }
    if (capabilities[AgentCapability.subagents] == true ||
        AgentScenario.values.any(
          (scenario) =>
              scenario != AgentScenario.privateChat &&
              scenarios[scenario] == true,
        )) {
      throw const FormatException('Unavailable agent capability requested');
    }
    for (final entry in toolGrants.entries) {
      if (entry.value == AgentToolGrant.always &&
          !_alwaysAllowable(entry.key)) {
        throw FormatException('Tool ${entry.key} cannot be always allowed');
      }
    }
  }

  static bool _alwaysAllowable(String toolName) =>
      const {'read', 'ls'}.contains(toolName);
}

abstract interface class AgentPolicyStore {
  Future<Result<AgentPolicy>> read({required String ownerId, required AiId ai});

  Future<Result<AgentPolicy>> write({
    required String ownerId,
    required AiId ai,
    required int expectedRevision,
    required AgentPolicy policy,
  });
}

/// SQLite policy repository. Missing state is a safe default; malformed or
/// undecryptable state never turns into an enabled policy.
final class SqliteAgentPolicyStore implements AgentPolicyStore {
  SqliteAgentPolicyStore({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;

  String _aad(String ownerId, AiId ai) => 'agent_policy:$ownerId:${ai.value}';

  Future<bool> _owns(Tx tx, String ownerId, AiId ai) async => (await tx.query(
    '''
SELECT p.id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
WHERE p.id=? AND o.operator_id=?
''',
    [ai.value, ownerId],
  )).isNotEmpty;

  @override
  Future<Result<AgentPolicy>> read({
    required String ownerId,
    required AiId ai,
  }) async {
    try {
      validateId(ownerId, kind: 'owner');
      final row = await _database.transaction((tx) async {
        if (!await _owns(tx, ownerId, ai)) return null;
        final rows = await tx.query(
          'SELECT revision,schema_version,payload FROM agent_policies WHERE owner_id=? AND ai_id=?',
          [ownerId, ai.value],
        );
        return rows.singleOrNull;
      });
      if (row == null) {
        return await _database.transaction((tx) async {
          if (!await _owns(tx, ownerId, ai)) {
            return err(FailureCode.notFound, 'AI identity not found');
          }
          return Ok(AgentPolicy.defaults());
        });
      }
      if (row['schema_version'] != 1 || row['revision'] is! int) {
        return err(FailureCode.internal, 'Agent policy unavailable');
      }
      final plaintext = _cipher.decrypt(
        row['payload'] as String,
        aad: _aad(ownerId, ai),
      );
      if (plaintext.isErr) {
        return err(FailureCode.internal, 'Agent policy unavailable');
      }
      final decoded = jsonDecode(plaintext.value);
      final policy = AgentPolicy.parse(decoded);
      if (policy.revision != row['revision']) {
        return err(FailureCode.internal, 'Agent policy unavailable');
      }
      return Ok(policy);
    } on FormatException {
      return err(FailureCode.internal, 'Agent policy unavailable');
    } on ArgumentError {
      return err(FailureCode.internal, 'Agent policy unavailable');
    } on TypeError {
      return err(FailureCode.internal, 'Agent policy unavailable');
    }
  }

  @override
  Future<Result<AgentPolicy>> write({
    required String ownerId,
    required AiId ai,
    required int expectedRevision,
    required AgentPolicy policy,
  }) async {
    try {
      validateId(ownerId, kind: 'owner');
      AgentPolicy.parse(policy.toJson());
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid agent policy');
    } on ArgumentError {
      return err(FailureCode.invalidArgument, 'Invalid agent policy');
    }
    if (expectedRevision < 0) {
      return err(FailureCode.invalidArgument, 'Invalid agent policy revision');
    }
    return _database.transaction((tx) async {
      if (!await _owns(tx, ownerId, ai)) {
        return err(FailureCode.notFound, 'AI identity not found');
      }
      final rows = await tx.query(
        'SELECT revision FROM agent_policies WHERE owner_id=? AND ai_id=?',
        [ownerId, ai.value],
      );
      final current = rows.isEmpty ? 0 : rows.single['revision'] as int;
      if (current != expectedRevision) {
        return err(FailureCode.conflict, 'Agent policy changed');
      }
      final next = current + 1;
      final saved = policy.withRevision(next);
      final payload = _cipher.encrypt(
        jsonEncode(saved.toJson()),
        aad: _aad(ownerId, ai),
      );
      await tx.execute(
        '''
INSERT INTO agent_policies(owner_id,ai_id,revision,schema_version,payload,updated_at)
VALUES(?,?,?,1,?,?)
ON CONFLICT(owner_id,ai_id) DO UPDATE SET revision=excluded.revision,
 schema_version=excluded.schema_version,payload=excluded.payload,updated_at=excluded.updated_at
''',
        [
          ownerId,
          ai.value,
          next,
          payload,
          _clock.now().toUtc().toIso8601String(),
        ],
      );
      await SqliteAuditLog.recordInTransaction(
        tx,
        AuditEntry(
          at: _clock.now(),
          actorId: ownerId,
          action: 'agent_policy.update',
          targetKind: 'agent_policy',
          targetId: ai.value,
          meta: {'revision': next, 'enabled': saved.enabled},
        ),
      );
      return Ok(saved);
    });
  }

  /// Non-throwing run gate used at every run/model/tool boundary.
  Future<bool> allowsPrivateRun({
    required String ownerId,
    required AiId ai,
  }) async {
    try {
      final result = await read(ownerId: ownerId, ai: ai);
      return result.isOk &&
          result.value.enabled &&
          result.value.scenarios[AgentScenario.privateChat] == true;
    } catch (_) {
      return false;
    }
  }
}

/// Strict capability object: every pre-P2 key is required, the additive P2
/// read and P3 write keys are optional, unknown keys are rejected. A missing
/// optional key is disabled.
Map<String, Object?> _capabilities(Object? raw) {
  if (raw is! Map) {
    throw const FormatException('Invalid agent capabilities object');
  }
  final known = AgentCapability.values.map((value) => value.name).toSet();
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String || !known.contains(key)) {
      throw const FormatException('Unknown agent capabilities field');
    }
    result[key] = entry.value;
  }
  for (final capability in requiredAgentCapabilities) {
    if (!result.containsKey(capability.name)) {
      throw FormatException('Missing agent capability ${capability.name}');
    }
  }
  return result;
}

Map<String, Object?> _object(Object? raw, String where, Set<String> keys) {
  if (raw is! Map || raw.length != keys.length) {
    throw FormatException('Invalid agent $where object');
  }
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String || !keys.contains(key)) {
      throw FormatException('Unknown agent $where field');
    }
    result[key] = entry.value;
  }
  return result;
}
