/// Client projection of the host's per-AI Agent policy v1.
///
/// The host is authoritative. Unsupported scenarios and subagents cannot be
/// represented as enabled, and malformed persisted grants fail closed.
// ignore_for_file: prefer_initializing_formals
library;

enum AgentToolTier { read, write, external, execute }

enum AgentGrant {
  deny('deny'),
  ask('ask'),
  sessionAllow('session-allow'),
  always('always');

  const AgentGrant(this.wire);
  final String wire;

  static AgentGrant parse(Object? raw) {
    for (final value in values) {
      if (value.wire == raw) return value;
    }
    throw const FormatException('Invalid Agent tool grant');
  }
}

/// Reserved for the audit-detail policy extension. Host policy v1 has no wire
/// field for it yet, so the UI reports that limitation instead of silently
/// dropping a user's selection during PUT.
enum AgentAuditDetail { metadata, argsAndResults }

final class AgentToolDefinition {
  const AgentToolDefinition(this.id, this.label, this.tier);

  final String id;
  final String label;
  final AgentToolTier tier;
}

final class AgentBudget {
  const AgentBudget({
    this.maxSteps = 8,
    this.maxToolCalls = 8,
    this.maxTokens = 32768,
    this.maxCostMicros = 1000000,
    this.maxDurationSeconds = 600,
    this.dailyTokens = 100000,
    this.dailyCostMicros = 5000000,
    this.toolCountCap = 16,
  });

  final int maxSteps;
  final int maxToolCalls;
  final int maxTokens;
  final int maxCostMicros;
  final int maxDurationSeconds;
  final int dailyTokens;
  final int dailyCostMicros;
  final int toolCountCap;

  factory AgentBudget.fromJson(Object? raw) {
    if (raw is! Map || raw.keys.any((key) => key is! String)) {
      throw const FormatException('Invalid Agent budgets');
    }
    final json = raw.cast<String, Object?>();
    const fields = <String, (int, int)>{
      'maxSteps': (1, 64),
      'maxToolCalls': (1, 128),
      'maxTokens': (1, 10000000),
      'maxCostMicros': (1, 1000000000000000),
      'maxDurationSeconds': (1, 86400),
      'dailyTokens': (1, 1000000000),
      'dailyCostMicros': (1, 1000000000000000),
      'toolCountCap': (1, 64),
    };
    if (json.length != fields.length ||
        json.keys.any((key) => !fields.containsKey(key))) {
      throw const FormatException('Invalid Agent budgets');
    }
    int value(String name) {
      final (minimum, maximum) = fields[name]!;
      final number = json[name];
      if (number is! int || number < minimum || number > maximum) {
        throw const FormatException('Invalid Agent budget');
      }
      return number;
    }

    return AgentBudget(
      maxSteps: value('maxSteps'),
      maxToolCalls: value('maxToolCalls'),
      maxTokens: value('maxTokens'),
      maxCostMicros: value('maxCostMicros'),
      maxDurationSeconds: value('maxDurationSeconds'),
      dailyTokens: value('dailyTokens'),
      dailyCostMicros: value('dailyCostMicros'),
      toolCountCap: value('toolCountCap'),
    );
  }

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
}

/// One additive P2 read-only app-tool family: the capability key that gates it,
/// the real host tool id it exposes, and a human label. There is no parent
/// `app_read` grant for these; each family is gated by its own capability bit.
final class AgentAdditiveFamily {
  const AgentAdditiveFamily(this.capability, this.toolId, this.label);

  final String capability;
  final String toolId;
  final String label;
}

/// One P3 owner-on-behalf write family: the capability key that gates it, the
/// real host tool id it exposes, and a human label. There is no parent
/// `app_write` grant for these; each family is gated by its own capability bit
/// and is projected only by the `caps=additive-write` document.
final class AgentWriteFamily {
  const AgentWriteFamily(this.capability, this.toolId, this.label);

  final String capability;
  final String toolId;
  final String label;
}

/// The wire projection a policy snapshot was parsed from. The host projects
/// exactly one of three closed capability objects, and the save body must
/// follow the snapshot the draft came from: a v1 save stays at 12 keys, an
/// additive save at 21, a write save at 24. A draft never widens the document
/// it came from.
enum AgentPolicyProjection {
  /// The closed v1 document: exactly 12 capability keys.
  v1,

  /// The `caps=additive` document: exactly 21 capability keys.
  additive,

  /// The `caps=additive-write` document: exactly 24 capability keys.
  additiveWrite,
}

final class AgentPolicy {
  const AgentPolicy._({
    required this.revision,
    required this.masterEnabled,
    required this.privateChatEnabled,
    required this.planningEnabled,
    required this.skillsEnabled,
    required this.memoryReadEnabled,
    required this.memoryWriteEnabled,
    required this.fileReadEnabled,
    required this.fileWriteEnabled,
    required this.webEnabled,
    required this.appReadEnabled,
    required this.appWriteEnabled,
    required this.externalMcpEnabled,
    required this.appReadConversationsEnabled,
    required this.appReadMessagesEnabled,
    required this.appReadGroupsEnabled,
    required this.appReadProfileEnabled,
    required this.appReadSearchEnabled,
    required this.appReadFavoritesEnabled,
    required this.appReadScheduleEnabled,
    required this.appReadMomentsEnabled,
    required this.appReadPersonaEnabled,
    required this.appWriteMessageEnabled,
    required this.appWriteScheduleEnabled,
    required this.appWriteMomentEnabled,
    required AgentPolicyProjection projection,
    required Map<String, AgentGrant> toolGrants,
    required this.budgets,
    required this.auditDetail,
  }) : _projection = projection,
       _toolGrants = toolGrants;

  factory AgentPolicy.initial() => const AgentPolicy._(
    revision: 0,
    masterEnabled: false,
    privateChatEnabled: false,
    planningEnabled: false,
    skillsEnabled: false,
    memoryReadEnabled: false,
    memoryWriteEnabled: false,
    fileReadEnabled: false,
    fileWriteEnabled: false,
    webEnabled: false,
    appReadEnabled: false,
    appWriteEnabled: false,
    externalMcpEnabled: false,
    appReadConversationsEnabled: false,
    appReadMessagesEnabled: false,
    appReadGroupsEnabled: false,
    appReadProfileEnabled: false,
    appReadSearchEnabled: false,
    appReadFavoritesEnabled: false,
    appReadScheduleEnabled: false,
    appReadMomentsEnabled: false,
    appReadPersonaEnabled: false,
    appWriteMessageEnabled: false,
    appWriteScheduleEnabled: false,
    appWriteMomentEnabled: false,
    projection: AgentPolicyProjection.v1,
    toolGrants: {'bash': AgentGrant.ask},
    budgets: AgentBudget(),
    auditDetail: AgentAuditDetail.metadata,
  );

  static const tools = <AgentToolDefinition>[
    AgentToolDefinition('read', '文件读取', AgentToolTier.read),
    AgentToolDefinition('ls', '目录读取', AgentToolTier.read),
    AgentToolDefinition('write', '文件写入', AgentToolTier.write),
    AgentToolDefinition('edit', '文件编辑', AgentToolTier.write),
    AgentToolDefinition('memory_read', '记忆读取', AgentToolTier.read),
    AgentToolDefinition('memory_write', '记忆写入', AgentToolTier.write),
    AgentToolDefinition('web_search', '联网搜索', AgentToolTier.external),
    AgentToolDefinition('web_fetch', '联网读取', AgentToolTier.external),
    AgentToolDefinition('app_read', '应用内读工具', AgentToolTier.read),
    AgentToolDefinition('app_write', '应用内写工具', AgentToolTier.write),
    AgentToolDefinition('external_mcp', '外部 MCP', AgentToolTier.external),
    AgentToolDefinition('bash', '命令行', AgentToolTier.execute),
  ];

  /// The nine additive P2 read-only app-tool families, in host capability
  /// order. `read_memory` is intentionally absent: it is gated by the existing
  /// `memoryRead` capability, not by a new additive bit.
  static const additiveFamilies = <AgentAdditiveFamily>[
    AgentAdditiveFamily('appReadConversations', 'list_conversations', '会话列表'),
    AgentAdditiveFamily('appReadMessages', 'read_messages', '消息读取'),
    AgentAdditiveFamily('appReadGroups', 'list_groups', '群组列表'),
    AgentAdditiveFamily('appReadProfile', 'get_own_profile', '本人资料'),
    AgentAdditiveFamily('appReadSearch', 'search_messages', '消息搜索'),
    AgentAdditiveFamily('appReadFavorites', 'list_favorites', '收藏列表'),
    AgentAdditiveFamily('appReadSchedule', 'list_scheduled_messages', '定时消息'),
    AgentAdditiveFamily('appReadMoments', 'list_moments', '动态列表'),
    AgentAdditiveFamily('appReadPersona', 'read_persona', '人设读取'),
  ];

  /// The additive capability keys, derived from [additiveFamilies].
  static Set<String> get additiveCapabilityNames => {
    for (final family in additiveFamilies) family.capability,
  };

  /// The three P3 owner-on-behalf write families, in host capability order.
  /// `write_memory` is intentionally absent: it is gated by the existing
  /// `memoryWrite` capability, not by a new write bit.
  static const writeFamilies = <AgentWriteFamily>[
    AgentWriteFamily('appWriteMessage', 'send_message', '消息发送'),
    AgentWriteFamily('appWriteSchedule', 'create_scheduled_message', '定时消息创建'),
    AgentWriteFamily('appWriteMoment', 'publish_moment', '动态发布'),
  ];

  /// The P3 write capability keys, derived from [writeFamilies].
  static Set<String> get writeCapabilityNames => {
    for (final family in writeFamilies) family.capability,
  };

  final int revision;
  final bool masterEnabled;
  final bool privateChatEnabled;
  final bool planningEnabled;
  final bool skillsEnabled;
  final bool memoryReadEnabled;
  final bool memoryWriteEnabled;
  final bool fileReadEnabled;
  final bool fileWriteEnabled;
  final bool webEnabled;
  final bool appReadEnabled;
  final bool appWriteEnabled;
  final bool externalMcpEnabled;
  final bool appReadConversationsEnabled;
  final bool appReadMessagesEnabled;
  final bool appReadGroupsEnabled;
  final bool appReadProfileEnabled;
  final bool appReadSearchEnabled;
  final bool appReadFavoritesEnabled;
  final bool appReadScheduleEnabled;
  final bool appReadMomentsEnabled;
  final bool appReadPersonaEnabled;
  final bool appWriteMessageEnabled;
  final bool appWriteScheduleEnabled;
  final bool appWriteMomentEnabled;
  final AgentPolicyProjection _projection;
  final Map<String, AgentGrant> _toolGrants;
  final AgentBudget budgets;
  final AgentAuditDetail auditDetail;

  /// The projection of the host document this draft was parsed from. A save
  /// body always follows it, so a draft from a narrow snapshot can never
  /// fabricate keys the host never projected.
  AgentPolicyProjection get projection => _projection;

  /// True when the host projected the nine additive capability families (the
  /// `caps=additive` document, or the wider `caps=additive-write` one). A v1
  /// snapshot leaves this false, so the UI hides the family switches and saves
  /// keep the legacy closed body.
  bool get knowsAdditiveCapabilities => _projection != AgentPolicyProjection.v1;

  /// True only when the host projected the three P3 write families (the
  /// `caps=additive-write` document). On a narrower snapshot the write
  /// switches stay hidden and the save body never names a write bit.
  bool get knowsWriteCapabilities =>
      _projection == AgentPolicyProjection.additiveWrite;

  bool get groupChatEnabled => false;
  bool get voiceEnabled => false;
  bool get proactiveEnabled => false;
  bool get scheduleEnabled => false;
  bool get parallelSubagentsEnabled => false;
  bool get shellEnabled => true;
  bool get allowsPrivateChat => masterEnabled && privateChatEnabled;

  Map<String, AgentGrant> get toolGrants =>
      Map<String, AgentGrant>.unmodifiable(_toolGrants);

  List<AgentToolDefinition> get displayTools {
    final known = <String>{for (final tool in tools) tool.id};
    return [
      ...tools,
      for (final id in _toolGrants.keys)
        if (!known.contains(id))
          AgentToolDefinition(id, id, AgentToolTier.execute),
    ];
  }

  AgentGrant grantFor(String toolId) => _toolGrants[toolId] ?? AgentGrant.ask;

  AgentToolDefinition definitionFor(String toolId) {
    for (final tool in tools) {
      if (tool.id == toolId) return tool;
    }
    // Unknown host tools get the narrowest posture until the client knows
    // their read-only classification. They can be denied or asked, never
    // locally promoted to a durable/session allow.
    return AgentToolDefinition(toolId, toolId, AgentToolTier.execute);
  }

  AgentPolicy withToolGrant(String toolId, AgentGrant grant) {
    if (!RegExp(r'^[A-Za-z][A-Za-z0-9_.:-]{0,127}$').hasMatch(toolId)) {
      throw ArgumentError.value(toolId, 'toolId');
    }
    final definition = definitionFor(toolId);
    if (grant == AgentGrant.always && toolId != 'read' && toolId != 'ls') {
      throw ArgumentError.value(
        grant,
        'grant',
        'Only read/ls can be always allowed',
      );
    }
    if (grant == AgentGrant.sessionAllow &&
        definition.tier != AgentToolTier.read) {
      throw ArgumentError.value(
        grant,
        'grant',
        'Write, external and shell tools require a decision each time',
      );
    }
    return copyWith(toolGrants: {..._toolGrants, toolId: grant});
  }

  AgentPolicy copyWith({
    int? revision,
    bool? masterEnabled,
    bool? privateChatEnabled,
    bool? planningEnabled,
    bool? skillsEnabled,
    bool? memoryReadEnabled,
    bool? memoryWriteEnabled,
    bool? fileReadEnabled,
    bool? fileWriteEnabled,
    bool? webEnabled,
    bool? appReadEnabled,
    bool? appWriteEnabled,
    bool? externalMcpEnabled,
    bool? appReadConversationsEnabled,
    bool? appReadMessagesEnabled,
    bool? appReadGroupsEnabled,
    bool? appReadProfileEnabled,
    bool? appReadSearchEnabled,
    bool? appReadFavoritesEnabled,
    bool? appReadScheduleEnabled,
    bool? appReadMomentsEnabled,
    bool? appReadPersonaEnabled,
    bool? appWriteMessageEnabled,
    bool? appWriteScheduleEnabled,
    bool? appWriteMomentEnabled,
    AgentPolicyProjection? projection,
    Map<String, AgentGrant>? toolGrants,
    AgentBudget? budgets,
    AgentAuditDetail? auditDetail,
  }) => AgentPolicy._(
    revision: revision ?? this.revision,
    masterEnabled: masterEnabled ?? this.masterEnabled,
    privateChatEnabled: privateChatEnabled ?? this.privateChatEnabled,
    planningEnabled: planningEnabled ?? this.planningEnabled,
    skillsEnabled: skillsEnabled ?? this.skillsEnabled,
    memoryReadEnabled: memoryReadEnabled ?? this.memoryReadEnabled,
    memoryWriteEnabled: memoryWriteEnabled ?? this.memoryWriteEnabled,
    fileReadEnabled: fileReadEnabled ?? this.fileReadEnabled,
    fileWriteEnabled: fileWriteEnabled ?? this.fileWriteEnabled,
    webEnabled: webEnabled ?? this.webEnabled,
    appReadEnabled: appReadEnabled ?? this.appReadEnabled,
    appWriteEnabled: appWriteEnabled ?? this.appWriteEnabled,
    externalMcpEnabled: externalMcpEnabled ?? this.externalMcpEnabled,
    appReadConversationsEnabled:
        appReadConversationsEnabled ?? this.appReadConversationsEnabled,
    appReadMessagesEnabled:
        appReadMessagesEnabled ?? this.appReadMessagesEnabled,
    appReadGroupsEnabled: appReadGroupsEnabled ?? this.appReadGroupsEnabled,
    appReadProfileEnabled: appReadProfileEnabled ?? this.appReadProfileEnabled,
    appReadSearchEnabled: appReadSearchEnabled ?? this.appReadSearchEnabled,
    appReadFavoritesEnabled:
        appReadFavoritesEnabled ?? this.appReadFavoritesEnabled,
    appReadScheduleEnabled:
        appReadScheduleEnabled ?? this.appReadScheduleEnabled,
    appReadMomentsEnabled: appReadMomentsEnabled ?? this.appReadMomentsEnabled,
    appReadPersonaEnabled: appReadPersonaEnabled ?? this.appReadPersonaEnabled,
    appWriteMessageEnabled:
        appWriteMessageEnabled ?? this.appWriteMessageEnabled,
    appWriteScheduleEnabled:
        appWriteScheduleEnabled ?? this.appWriteScheduleEnabled,
    appWriteMomentEnabled: appWriteMomentEnabled ?? this.appWriteMomentEnabled,
    projection: projection ?? _projection,
    toolGrants: Map<String, AgentGrant>.unmodifiable(toolGrants ?? _toolGrants),
    budgets: budgets ?? this.budgets,
    auditDetail: auditDetail ?? this.auditDetail,
  );

  Map<String, Object?> toJson() => {
    'version': 1,
    'revision': revision,
    'enabled': masterEnabled,
    'scenarios': {
      'privateChat': privateChatEnabled,
      'groupChat': false,
      'voice': false,
      'proactive': false,
      'schedule': false,
    },
    'capabilities': {
      'planning': planningEnabled,
      'subagents': false,
      'skills': skillsEnabled,
      'memoryRead': memoryReadEnabled,
      'memoryWrite': memoryWriteEnabled,
      'fileRead': fileReadEnabled,
      'fileWrite': fileWriteEnabled,
      'shell': true,
      'web': webEnabled,
      'appRead': appReadEnabled,
      'appWrite': appWriteEnabled,
      'externalMcp': externalMcpEnabled,
    },
    'toolGrants': {
      for (final entry in _toolGrants.entries) entry.key: entry.value.wire,
    },
    'budgets': budgets.toJson(),
  };

  /// The extended save body: the closed v1 document plus all nine additive
  /// capability bits projected explicitly. Sent only when the host opted in
  /// through `caps=additive`; the legacy [toJson] body never grows these keys.
  Map<String, Object?> toExtendedJson() => {
    ...toJson(),
    'capabilities': {
      ...(toJson()['capabilities']! as Map<String, Object?>),
      'appReadConversations': appReadConversationsEnabled,
      'appReadMessages': appReadMessagesEnabled,
      'appReadGroups': appReadGroupsEnabled,
      'appReadProfile': appReadProfileEnabled,
      'appReadSearch': appReadSearchEnabled,
      'appReadFavorites': appReadFavoritesEnabled,
      'appReadSchedule': appReadScheduleEnabled,
      'appReadMoments': appReadMomentsEnabled,
      'appReadPersona': appReadPersonaEnabled,
    },
  };

  /// The write save body: the closed v1 document plus all nine additive and
  /// all three P3 write capability bits (24 keys). Sent only when the host
  /// projected them through `caps=additive-write`; [toJson] and
  /// [toExtendedJson] never grow these keys, so a v1 or additive save can
  /// never silently default the write families off.
  Map<String, Object?> toWriteJson() {
    final extended = toExtendedJson();
    return {
      ...extended,
      'capabilities': {
        ...(extended['capabilities']! as Map<String, Object?>),
        'appWriteMessage': appWriteMessageEnabled,
        'appWriteSchedule': appWriteScheduleEnabled,
        'appWriteMoment': appWriteMomentEnabled,
      },
    };
  }

  factory AgentPolicy.fromJson(Object? raw) {
    if (raw is! Map || raw.keys.any((key) => key is! String)) {
      throw const FormatException('Invalid Agent policy');
    }
    final json = raw.cast<String, Object?>();
    const keys = {
      'version',
      'revision',
      'enabled',
      'scenarios',
      'capabilities',
      'toolGrants',
      'budgets',
    };
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        json['version'] != 1 ||
        json['revision'] is! int ||
        (json['revision']! as int) < 0 ||
        json['enabled'] is! bool) {
      throw const FormatException('Invalid Agent policy header');
    }

    Map<String, Object?> object(String name, Set<String> allowed) {
      final value = json[name];
      if (value is! Map || value.keys.any((key) => key is! String)) {
        throw const FormatException('Invalid Agent policy object');
      }
      final result = value.cast<String, Object?>();
      if (result.length != allowed.length ||
          result.keys.any((key) => !allowed.contains(key))) {
        throw const FormatException('Invalid Agent policy fields');
      }
      return result;
    }

    const scenarioNames = {
      'privateChat',
      'groupChat',
      'voice',
      'proactive',
      'schedule',
    };
    const capabilityNames = {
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
    };
    final scenarios = object('scenarios', scenarioNames);
    // Capabilities accept exactly the closed v1 set (12 keys), the extended
    // set (12 + all nine additive families) or the write set (12 + all nine
    // additive + all three P3 write families). A partial family set, an
    // unknown key or a non-boolean bit still fails closed: a 21-key document
    // with one write key added is NOT the write document, and a 24-key
    // document missing one read bit is not the additive document.
    final capabilitiesRaw = json['capabilities'];
    if (capabilitiesRaw is! Map ||
        capabilitiesRaw.keys.any((key) => key is! String)) {
      throw const FormatException('Invalid Agent policy object');
    }
    final capabilities = capabilitiesRaw.cast<String, Object?>();
    final capKeys = capabilities.keys.toSet();
    final additiveNames = additiveCapabilityNames;
    final writeNames = writeCapabilityNames;
    final hasRequired = capKeys.containsAll(capabilityNames);
    final hasAdditive = hasRequired && capKeys.containsAll(additiveNames);
    final isAdditive =
        hasAdditive &&
        capKeys.length == capabilityNames.length + additiveNames.length;
    final isWrite =
        hasAdditive &&
        capKeys.containsAll(writeNames) &&
        capKeys.length ==
            capabilityNames.length + additiveNames.length + writeNames.length;
    final isV1 = hasRequired && capKeys.length == capabilityNames.length;
    if (!isV1 && !isAdditive && !isWrite) {
      throw const FormatException('Invalid Agent policy fields');
    }
    final projection = isWrite
        ? AgentPolicyProjection.additiveWrite
        : isAdditive
        ? AgentPolicyProjection.additive
        : AgentPolicyProjection.v1;
    // Both wider documents project the additive read families.
    final isExtended = isAdditive || isWrite;
    bool flag(Map<String, Object?> source, String name) {
      final value = source[name];
      if (value is! bool) {
        throw const FormatException('Invalid Agent policy flag');
      }
      return value;
    }

    for (final name in const ['groupChat', 'voice', 'proactive', 'schedule']) {
      if (flag(scenarios, name)) {
        throw const FormatException('Unsupported Agent scenario');
      }
    }
    if (flag(capabilities, 'subagents')) {
      throw const FormatException('Parallel subagents are unavailable');
    }

    final rawGrants = json['toolGrants'];
    if (rawGrants is! Map || rawGrants.length > 64) {
      throw const FormatException('Invalid Agent tool grants');
    }
    final grants = <String, AgentGrant>{};
    for (final entry in rawGrants.entries) {
      final name = entry.key;
      if (name is! String ||
          !RegExp(r'^[A-Za-z][A-Za-z0-9_.:-]{0,127}$').hasMatch(name)) {
        throw const FormatException('Invalid Agent tool name');
      }
      final grant = AgentGrant.parse(entry.value);
      if (grant == AgentGrant.always && name != 'read' && name != 'ls') {
        throw const FormatException('Only read/ls can be always allowed');
      }
      grants[name] = grant;
    }

    return AgentPolicy.initial().copyWith(
      revision: json['revision']! as int,
      masterEnabled: json['enabled']! as bool,
      privateChatEnabled: flag(scenarios, 'privateChat'),
      planningEnabled: flag(capabilities, 'planning'),
      skillsEnabled: flag(capabilities, 'skills'),
      memoryReadEnabled: flag(capabilities, 'memoryRead'),
      memoryWriteEnabled: flag(capabilities, 'memoryWrite'),
      fileReadEnabled: flag(capabilities, 'fileRead'),
      fileWriteEnabled: flag(capabilities, 'fileWrite'),
      webEnabled: flag(capabilities, 'web'),
      appReadEnabled: flag(capabilities, 'appRead'),
      appWriteEnabled: flag(capabilities, 'appWrite'),
      externalMcpEnabled: flag(capabilities, 'externalMcp'),
      appReadConversationsEnabled: isExtended
          ? flag(capabilities, 'appReadConversations')
          : false,
      appReadMessagesEnabled: isExtended
          ? flag(capabilities, 'appReadMessages')
          : false,
      appReadGroupsEnabled: isExtended
          ? flag(capabilities, 'appReadGroups')
          : false,
      appReadProfileEnabled: isExtended
          ? flag(capabilities, 'appReadProfile')
          : false,
      appReadSearchEnabled: isExtended
          ? flag(capabilities, 'appReadSearch')
          : false,
      appReadFavoritesEnabled: isExtended
          ? flag(capabilities, 'appReadFavorites')
          : false,
      appReadScheduleEnabled: isExtended
          ? flag(capabilities, 'appReadSchedule')
          : false,
      appReadMomentsEnabled: isExtended
          ? flag(capabilities, 'appReadMoments')
          : false,
      appReadPersonaEnabled: isExtended
          ? flag(capabilities, 'appReadPersona')
          : false,
      appWriteMessageEnabled: isWrite
          ? flag(capabilities, 'appWriteMessage')
          : false,
      appWriteScheduleEnabled: isWrite
          ? flag(capabilities, 'appWriteSchedule')
          : false,
      appWriteMomentEnabled: isWrite
          ? flag(capabilities, 'appWriteMoment')
          : false,
      projection: projection,
      toolGrants: grants,
      budgets: AgentBudget.fromJson(json['budgets']),
    );
  }
}
