import 'package:client_flutter/features/plugins/plugin_agent_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/plugin_activation.dart';

const _tool = PluginAgentTool(
  name: 'agent.echo',
  bundleId: 'jingyu.test',
  pluginId: 'jingyu.test.main',
  kind: PluginAgentToolKind.hostExtension,
  description: '回显',
  inputSchema: <String, Object?>{'type': 'object'},
);

void main() {
  test('Agent 关闭时不暴露工具且调用 fail-closed', () async {
    var enabled = false;
    var calls = 0;
    final bridge = PluginAgentToolBridge(
      enabled: () => enabled,
      tools: () => const <PluginAgentTool>[_tool],
      confirm: (_) async => true,
      callTool: (_, _) async {
        calls++;
        return const PluginAgentToolCallResult(value: 'ok');
      },
    );

    expect(bridge.tools, isEmpty);
    await expectLater(
      bridge.call('agent.echo', <String, Object?>{'text': '你好'}),
      throwsA(isA<AgentToolAccessException>()),
    );
    expect(calls, 0);
    expect(bridge.audit.single.ok, isFalse);
    expect(bridge.audit.single.toolName, 'agent.echo');
  });

  test('只调用当前已激活快照中的工具并记录无参数审计', () async {
    var enabled = true;
    final bridge = PluginAgentToolBridge(
      enabled: () => enabled,
      tools: () => const <PluginAgentTool>[_tool],
      confirm: (_) async => true,
      callTool: (name, arguments) async {
        expect(name, 'agent.echo');
        expect(arguments, <String, Object?>{'text': '秘密参数'});
        return const PluginAgentToolCallResult(
          value: <String, Object?>{'echo': '秘密结果'},
        );
      },
    );

    expect(bridge.tools.single.name, 'agent.echo');
    expect(bridge.tools.single.description, '回显');
    expect(
      await bridge.call('agent.echo', <String, Object?>{'text': '秘密参数'}),
      <String, Object?>{'echo': '秘密结果'},
    );
    expect(bridge.audit.single.ok, isTrue);
    expect(bridge.audit.single.toString(), isNot(contains('秘密参数')));
    expect(bridge.audit.single.toString(), isNot(contains('秘密结果')));

    await expectLater(
      bridge.call('agent.unregistered', <String, Object?>{}),
      throwsA(isA<AgentToolAccessException>()),
    );
    expect(bridge.audit, hasLength(2));
    expect(bridge.audit.last.ok, isFalse);
  });

  test('工具在调用前停用或返回错误时不放行结果', () async {
    var active = true;
    final bridge = PluginAgentToolBridge(
      enabled: () => true,
      tools: () => active ? const <PluginAgentTool>[_tool] : const [],
      confirm: (_) async => true,
      callTool: (_, _) async => const PluginAgentToolCallResult(
        issue: PluginActivationIssue(
          PluginActivationIssueCode.permissionDenied,
          'permissionDenied',
        ),
      ),
    );

    await expectLater(
      bridge.call('agent.echo', <String, Object?>{}),
      throwsA(isA<AgentToolAccessException>()),
    );
    active = false;
    await expectLater(
      bridge.call('agent.echo', <String, Object?>{}),
      throwsA(isA<AgentToolAccessException>()),
    );
    expect(bridge.audit.map((event) => event.ok), <bool>[false, false]);
  });

  test('确认期间工具被停用时再次检查并拒绝执行', () async {
    var active = true;
    var calls = 0;
    final bridge = PluginAgentToolBridge(
      enabled: () => true,
      tools: () => active ? const <PluginAgentTool>[_tool] : const [],
      confirm: (_) async {
        active = false;
        return true;
      },
      callTool: (_, _) async {
        calls++;
        return const PluginAgentToolCallResult(value: 'must not run');
      },
    );

    await expectLater(
      bridge.call('agent.echo', <String, Object?>{}),
      throwsA(isA<AgentToolAccessException>()),
    );
    expect(calls, 0);
    expect(bridge.audit.single.issueCode, 'toolNotActive');
  });

  test('用户拒绝本次工具调用时不执行插件，并记录拒绝', () async {
    var confirmations = 0;
    var calls = 0;
    final bridge = PluginAgentToolBridge(
      enabled: () => true,
      tools: () => const <PluginAgentTool>[_tool],
      confirm: (name) async {
        confirmations++;
        expect(name, 'agent.echo');
        return false;
      },
      callTool: (_, _) async {
        calls++;
        return const PluginAgentToolCallResult(value: 'must not run');
      },
    );

    await expectLater(
      bridge.call('agent.echo', <String, Object?>{'text': '秘密参数'}),
      throwsA(isA<AgentToolAccessException>()),
    );
    expect(confirmations, 1);
    expect(calls, 0);
    expect(bridge.audit.single.issueCode, 'notApproved');
  });
}
