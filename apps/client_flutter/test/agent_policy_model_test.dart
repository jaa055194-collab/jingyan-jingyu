import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _hostPolicy({
  bool enabled = false,
  bool privateChat = false,
  bool planning = false,
  Map<String, Object?>? additive,
  Map<String, Object?> toolGrants = const {'bash': 'ask'},
  Map<String, Object?> budgets = const {
    'maxSteps': 8,
    'maxToolCalls': 8,
    'maxTokens': 32768,
    'maxCostMicros': 1000000,
    'maxDurationSeconds': 600,
    'dailyTokens': 100000,
    'dailyCostMicros': 5000000,
    'toolCountCap': 16,
  },
}) => {
  'version': 1,
  'revision': 0,
  'enabled': enabled,
  'scenarios': {
    'privateChat': privateChat,
    'groupChat': false,
    'voice': false,
    'proactive': false,
    'schedule': false,
  },
  'capabilities': {
    'planning': planning,
    'subagents': false,
    'skills': false,
    'memoryRead': false,
    'memoryWrite': false,
    'fileRead': false,
    'fileWrite': false,
    'shell': true,
    'web': false,
    'appRead': false,
    'appWrite': false,
    'externalMcp': false,
    ...?additive,
  },
  'toolGrants': toolGrants,
  'budgets': budgets,
};

/// The nine additive P2 family keys, all armed, as the extended host
/// projection carries them.
const _additiveArmed = <String, Object?>{
  'appReadConversations': true,
  'appReadMessages': true,
  'appReadGroups': true,
  'appReadProfile': true,
  'appReadSearch': true,
  'appReadFavorites': true,
  'appReadSchedule': true,
  'appReadMoments': true,
  'appReadPersona': true,
};

/// The three P3 write families projected only by `caps=additive-write`.
const _writeArmed = <String, Object?>{
  'appWriteMessage': true,
  'appWriteSchedule': true,
  'appWriteMoment': false,
};

void main() {
  test('default policy is private-chat-only, off, shell ask, no subagents', () {
    final policy = AgentPolicy.initial();

    expect(policy.masterEnabled, isFalse);
    expect(policy.privateChatEnabled, isFalse);
    expect(policy.groupChatEnabled, isFalse);
    expect(policy.voiceEnabled, isFalse);
    expect(policy.proactiveEnabled, isFalse);
    expect(policy.scheduleEnabled, isFalse);
    expect(policy.planningEnabled, isFalse);
    expect(policy.skillsEnabled, isFalse);
    expect(policy.memoryReadEnabled, isFalse);
    expect(policy.memoryWriteEnabled, isFalse);
    expect(policy.fileReadEnabled, isFalse);
    expect(policy.fileWriteEnabled, isFalse);
    expect(policy.webEnabled, isFalse);
    expect(policy.appReadEnabled, isFalse);
    expect(policy.appWriteEnabled, isFalse);
    expect(policy.externalMcpEnabled, isFalse);
    expect(policy.parallelSubagentsEnabled, isFalse);
    expect(policy.shellEnabled, isTrue);
    expect(policy.grantFor('bash'), AgentGrant.ask);
    expect(policy.auditDetail, AgentAuditDetail.metadata);
  });

  test('grant safety follows host read/ls and per-invocation write rules', () {
    final policy = AgentPolicy.initial();

    expect(
      policy.withToolGrant('read', AgentGrant.always).grantFor('read'),
      AgentGrant.always,
    );
    expect(
      policy.withToolGrant('ls', AgentGrant.sessionAllow).grantFor('ls'),
      AgentGrant.sessionAllow,
    );
    for (final tool in ['write', 'web_fetch', 'external_mcp', 'bash']) {
      expect(
        () => policy.withToolGrant(tool, AgentGrant.always),
        throwsArgumentError,
        reason: tool,
      );
      expect(
        () => policy.withToolGrant(tool, AgentGrant.sessionAllow),
        throwsArgumentError,
        reason: tool,
      );
    }
  });

  test('private chat requires both L0 and L1 switches', () {
    final off = AgentPolicy.initial();
    final masterOnly = off.copyWith(masterEnabled: true);
    final both = masterOnly.copyWith(privateChatEnabled: true);

    expect(off.allowsPrivateChat, isFalse);
    expect(masterOnly.allowsPrivateChat, isFalse);
    expect(both.allowsPrivateChat, isTrue);
  });

  test('host policy JSON round-trips capabilities and micros budgets', () {
    final raw = _hostPolicy(
      enabled: true,
      privateChat: true,
      planning: true,
      toolGrants: const {'read': 'always', 'bash': 'ask'},
      budgets: const {
        'maxSteps': 12,
        'maxToolCalls': 8,
        'maxTokens': 24000,
        'maxCostMicros': 3000000,
        'maxDurationSeconds': 480,
        'dailyTokens': 160000,
        'dailyCostMicros': 12000000,
        'toolCountCap': 24,
      },
    );

    final decoded = AgentPolicy.fromJson(raw);
    expect(decoded.toJson(), raw);
    expect(decoded.allowsPrivateChat, isTrue);
    expect(decoded.planningEnabled, isTrue);
    expect(decoded.budgets.maxSteps, 12);
    expect(decoded.budgets.maxCostMicros, 3000000);
    expect(decoded.budgets.dailyCostMicros, 12000000);
    expect(decoded.budgets.toolCountCap, 24);
  });

  test('malformed or unsafe host policy fails closed', () {
    expect(
      () => AgentPolicy.fromJson(_hostPolicy()..['enabled'] = 'yes'),
      throwsFormatException,
    );
    expect(
      () => AgentPolicy.fromJson(
        _hostPolicy()
          ..['scenarios'] = {
            ..._hostPolicy()['scenarios']! as Map,
            'groupChat': true,
          },
      ),
      throwsFormatException,
    );
    expect(
      () => AgentPolicy.fromJson(
        _hostPolicy()
          ..['capabilities'] = {
            ..._hostPolicy()['capabilities']! as Map,
            'subagents': true,
          },
      ),
      throwsFormatException,
    );
    expect(
      () => AgentPolicy.fromJson(
        _hostPolicy(toolGrants: const {'write': 'always'}),
      ),
      throwsFormatException,
    );
    expect(
      () => AgentPolicy.fromJson(
        _hostPolicy(
          budgets: const {
            'maxSteps': 0,
            'maxToolCalls': 8,
            'maxTokens': 32768,
            'maxCostMicros': 1000000,
            'maxDurationSeconds': 600,
            'dailyTokens': 100000,
            'dailyCostMicros': 5000000,
            'toolCountCap': 16,
          },
        ),
      ),
      throwsFormatException,
    );
  });

  test('initial policy keeps all nine additive families off and unknown', () {
    final policy = AgentPolicy.initial();
    expect(policy.knowsAdditiveCapabilities, isFalse);
    expect(policy.appReadConversationsEnabled, isFalse);
    expect(policy.appReadMessagesEnabled, isFalse);
    expect(policy.appReadGroupsEnabled, isFalse);
    expect(policy.appReadProfileEnabled, isFalse);
    expect(policy.appReadSearchEnabled, isFalse);
    expect(policy.appReadFavoritesEnabled, isFalse);
    expect(policy.appReadScheduleEnabled, isFalse);
    expect(policy.appReadMomentsEnabled, isFalse);
    expect(policy.appReadPersonaEnabled, isFalse);
    // The legacy PUT body stays the closed 12-capability v1 document.
    expect(
      (policy.toJson()['capabilities']! as Map).keys.toSet(),
      (_hostPolicy()['capabilities']! as Map).keys.toSet(),
    );
  });

  test('v1 host document parses with additive families unknown and off', () {
    final decoded = AgentPolicy.fromJson(_hostPolicy(enabled: true));
    expect(decoded.knowsAdditiveCapabilities, isFalse);
    expect(decoded.appReadConversationsEnabled, isFalse);
    expect(decoded.appReadPersonaEnabled, isFalse);
    expect(decoded.toJson(), _hostPolicy(enabled: true));
  });

  test('extended host document parses all nine additive families', () {
    final raw = _hostPolicy(enabled: true, additive: _additiveArmed);
    final decoded = AgentPolicy.fromJson(raw);
    expect(decoded.knowsAdditiveCapabilities, isTrue);
    expect(decoded.appReadConversationsEnabled, isTrue);
    expect(decoded.appReadMessagesEnabled, isTrue);
    expect(decoded.appReadGroupsEnabled, isTrue);
    expect(decoded.appReadProfileEnabled, isTrue);
    expect(decoded.appReadSearchEnabled, isTrue);
    expect(decoded.appReadFavoritesEnabled, isTrue);
    expect(decoded.appReadScheduleEnabled, isTrue);
    expect(decoded.appReadMomentsEnabled, isTrue);
    expect(decoded.appReadPersonaEnabled, isTrue);
    // The extended save body carries all nine bits explicitly.
    expect(decoded.toExtendedJson(), raw);
    // The legacy body never grows the additive keys.
    expect(
      (decoded.toJson()['capabilities']! as Map).containsKey(
        'appReadConversations',
      ),
      isFalse,
    );
  });

  test('additive families are independently editable and survive copyWith', () {
    final decoded = AgentPolicy.fromJson(
      _hostPolicy(enabled: true, additive: _additiveArmed),
    );
    final edited = decoded.copyWith(appReadMessagesEnabled: false);
    expect(edited.knowsAdditiveCapabilities, isTrue);
    expect(edited.appReadMessagesEnabled, isFalse);
    expect(edited.appReadConversationsEnabled, isTrue);
    expect(edited.appReadPersonaEnabled, isTrue);
    expect(
      (edited.toExtendedJson()['capabilities']! as Map)['appReadMessages'],
      isFalse,
    );
    // A v1 draft cannot fabricate server knowledge of the families.
    final legacy = AgentPolicy.initial().copyWith(appReadMessagesEnabled: true);
    expect(legacy.knowsAdditiveCapabilities, isFalse);
  });

  test('partial, unknown or malformed additive documents fail closed', () {
    final full = _hostPolicy(additive: _additiveArmed);
    final caps = full['capabilities']! as Map;
    // Missing one of the nine bits is not a valid extended document.
    final partial = Map<String, Object?>.from(caps)..remove('appReadMessages');
    expect(
      () => AgentPolicy.fromJson({...full, 'capabilities': partial}),
      throwsFormatException,
    );
    // An unknown capability key still throws, even alongside valid bits.
    expect(
      () => AgentPolicy.fromJson({
        ...full,
        'capabilities': {...caps, 'appReadUnknown': false},
      }),
      throwsFormatException,
    );
    // A non-boolean additive bit throws.
    expect(
      () => AgentPolicy.fromJson({
        ...full,
        'capabilities': {...caps, 'appReadMessages': 'yes'},
      }),
      throwsFormatException,
    );
    // Only some additive keys (not all nine) is rejected, not defaulted.
    expect(
      () => AgentPolicy.fromJson(
        _hostPolicy(additive: const {'appReadConversations': true}),
      ),
      throwsFormatException,
    );
  });

  test(
    'additive families map to real host tool ids, not synthetic aliases',
    () {
      final families = AgentPolicy.additiveFamilies;
      expect(families, hasLength(9));
      expect(families.map((family) => family.toolId).toSet(), {
        'list_conversations',
        'read_messages',
        'list_groups',
        'get_own_profile',
        'search_messages',
        'list_favorites',
        'list_scheduled_messages',
        'list_moments',
        'read_persona',
      });
      // read_memory is gated by the existing memoryRead capability, not a new
      // additive family.
      expect(
        families.map((family) => family.capability).contains('memoryRead'),
        isFalse,
      );
      for (final family in families) {
        expect(family.capability, startsWith('appRead'));
        expect(family.label, isNotEmpty);
      }
    },
  );

  test('write projection parses from the 24-key capability document', () {
    final raw = _hostPolicy(
      enabled: true,
      additive: {..._additiveArmed, ..._writeArmed},
    );
    expect((raw['capabilities']! as Map), hasLength(24));

    final decoded = AgentPolicy.fromJson(raw);
    expect(decoded.knowsAdditiveCapabilities, isTrue);
    // The write save body carries all 24 bits explicitly; the legacy closed
    // body never grows any of them.
    expect(decoded.toWriteJson(), raw);
    expect((decoded.toJson()['capabilities']! as Map), hasLength(12));
    final saved = decoded.toWriteJson()['capabilities']! as Map;
    expect(saved['appWriteMessage'], isTrue);
    expect(saved['appWriteSchedule'], isTrue);
    expect(saved['appWriteMoment'], isFalse);
    // The additive save body stays at its published 21 keys.
    expect((decoded.toExtendedJson()['capabilities']! as Map), hasLength(21));
  });

  test('the 12- and 21-key documents stay closed with write bits unknown', () {
    final v1 = AgentPolicy.fromJson(_hostPolicy(enabled: true));
    expect(v1.toJson(), _hostPolicy(enabled: true));
    expect((v1.toJson()['capabilities']! as Map), hasLength(12));

    final additive = AgentPolicy.fromJson(
      _hostPolicy(enabled: true, additive: _additiveArmed),
    );
    expect(additive.toExtendedJson(), _hostPolicy(
      enabled: true,
      additive: _additiveArmed,
    ));
    expect((additive.toJson()['capabilities']! as Map), hasLength(12));
  });

  test('partial, unknown or malformed write documents fail closed', () {
    final full = _hostPolicy(
      additive: {..._additiveArmed, ..._writeArmed},
    );
    final caps = full['capabilities']! as Map;
    // A 24-key document missing one write bit is not a 21-key additive
    // document either: it must fail closed, never default.
    final missingWrite = Map<String, Object?>.from(caps)
      ..remove('appWriteMoment');
    expect(
      () => AgentPolicy.fromJson({...full, 'capabilities': missingWrite}),
      throwsFormatException,
    );
    final missingRead = Map<String, Object?>.from(caps)
      ..remove('appReadMessages');
    expect(
      () => AgentPolicy.fromJson({...full, 'capabilities': missingRead}),
      throwsFormatException,
    );
    final unknown = {...caps, 'appWriteUnknown': false};
    expect(
      () => AgentPolicy.fromJson({...full, 'capabilities': unknown}),
      throwsFormatException,
    );
    final malformed = {...caps, 'appWriteMessage': 'yes'};
    expect(
      () => AgentPolicy.fromJson({...full, 'capabilities': malformed}),
      throwsFormatException,
    );
    // A 25-key document is not a projection the host ever sends.
    final extra = {...caps, 'appWriteUnknown': false, 'appReadUnknown': false};
    expect(
      () => AgentPolicy.fromJson({...full, 'capabilities': extra}),
      throwsFormatException,
    );
  });
}
