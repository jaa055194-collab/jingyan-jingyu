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
    required Map<String, AgentGrant> toolGrants,
    required this.budgets,
    required this.auditDetail,
  }) : _toolGrants = toolGrants;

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
  final Map<String, AgentGrant> _toolGrants;
  final AgentBudget budgets;
  final AgentAuditDetail auditDetail;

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
    final capabilities = object('capabilities', capabilityNames);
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
      toolGrants: grants,
      budgets: AgentBudget.fromJson(json['budgets']),
    );
  }
}
