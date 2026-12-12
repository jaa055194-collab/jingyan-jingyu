import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _hostPolicy({
  bool enabled = false,
  bool privateChat = false,
  bool planning = false,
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
  },
  'toolGrants': toolGrants,
  'budgets': budgets,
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
}
