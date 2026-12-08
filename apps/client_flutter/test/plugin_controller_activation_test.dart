// 插件控制器接线测试：Agent/MCP 激活生命周期与跨启动信任持久化。
//
// 使用真实 PluginManager / PluginActivationService / PluginTrustState，
// 只把不稳定的外部边界（MCP 传输、包字节、文件）换成内存实现。
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_b4.dart';
import 'package:jingyu_plugin_runtime/plugin_trust.dart';

import 'package:client_flutter/data/plugin_state_store.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';

import 'plugin_production_test_support.dart';
import 'plugin_test_support.dart';

/// 一个最小内存 MCP 传输：只实现初始化、工具列表与工具调用。
final class _FakeMcpTransport implements McpTransport {
  final List<String> calls = <String>[];
  bool closed = false;

  @override
  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    switch (method) {
      case 'initialize':
        return <String, Object?>{
          'protocolVersion': mcpProtocolVersion,
          'capabilities': <String, Object?>{'tools': <String, Object?>{}},
          'serverInfo': <String, Object?>{'name': 'fake', 'version': '1.0.0'},
        };
      case 'tools/list':
        return <String, Object?>{
          'tools': <Object?>[
            <String, Object?>{
              'name': 'echo',
              'description': '测试工具',
              'inputSchema': <String, Object?>{'type': 'object'},
            },
          ],
        };
      case 'tools/call':
        calls.add('${params['name']}');
        return <String, Object?>{
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': 'ok'},
          ],
        };
      default:
        throw McpException(McpIssueCode.unknownTool, 'unexpected method');
    }
  }

  @override
  Future<void> notify(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {}

  @override
  Future<void> close() async {
    closed = true;
  }
}

BuiltPluginPackage _dartAgentPackage({
  String bundleId = 'jingyu.test.agent',
  String version = '1.0.0',
  List<String> permissions = const <String>['agent.tool'],
}) => buildPluginPackage(
  manifest: <String, Object?>{
    'id': bundleId,
    'name': 'Agent 测试插件',
    'version': version,
    'apiVersion': pluginApiVersion,
    'type': 'bundle',
    'platforms': const <String>['android', 'windows'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': '$bundleId.main',
        'runtime': 'dart',
        'entry': 'main.dart',
        'permissions': permissions,
      },
    ],
  },
  files: <String, List<int>>{
    'main.dart': utf8.encode('// trusted host factory key, never executed'),
  },
);

BuiltPluginPackage _mcpPackage({String bundleId = 'jingyu.test.mcp'}) =>
    buildPluginPackage(
      manifest: <String, Object?>{
        'id': bundleId,
        'name': 'MCP 测试插件',
        'version': '1.0.0',
        'apiVersion': pluginApiVersion,
        'type': 'bundle',
        'platforms': const <String>['android', 'windows'],
        'plugins': <Object?>[
          <String, Object?>{
            'id': '$bundleId.main',
            'runtime': 'declarative',
            'entry': 'mcp.json',
            'permissions': <String>['mcp'],
            'network': 'host-gateway',
          },
        ],
      },
      files: <String, List<int>>{
        'mcp.json': utf8.encode(
          jsonEncode(<String, Object?>{
            'mcpServers': <String, Object?>{
              'local': <String, Object?>{
                'type': 'streamable-http',
                'url': 'https://mcp.example/mcp',
              },
            },
          }),
        ),
      },
    );

/// 预注册的受信任 Host 扩展：注册一个回显工具。
PluginHostExtension _agentExtension() => PluginHostExtension(
  apply: (context, config) {
    context.registerTool(
      'agent.echo',
      (input) => <String, Object?>{'echo': input['text'] ?? ''},
    );
  },
);

const Map<String, PluginHostExtension> _noFactories =
    <String, PluginHostExtension>{};

final class _Harness {
  _Harness({
    PluginTrustStore? trustStore,
    Map<String, PluginHostExtension> factories = _noFactories,
    List<McpTransport> mcpTransports = const <McpTransport>[],
  }) : manager = PluginManager(
         store: InMemoryPluginManagerStore(),
         platform: 'windows',
       ),
       market = PrivatePluginMarket(
         store: InMemoryPrivatePluginMarketStore(),
         platform: 'windows',
       ) {
    this.trustStore = trustStore;
    packageFiles = InMemoryPluginPackageStore();
    marketRepository = InMemoryMarketPackageRepository();
    controller = PluginController(
      manager: manager,
      market: market,
      packages: marketRepository,
      packageFiles: packageFiles,
      platform: 'windows',
      trustStore: trustStore,
      activationFactory: (onChanged) {
        var index = 0;
        return PluginActivationService(
          manager: manager,
          platform: 'windows',
          readPackage: (sha256Hex) => packageFiles.readPackage(sha256Hex),
          hostExtensionResolver: PluginHostExtensionCatalog(factories).resolve,
          mcpTransportFactory: (config) async {
            if (index < mcpTransports.length) return mcpTransports[index++];
            return _FakeMcpTransport();
          },
          policy: const PluginActivationPolicy(
            grantedScopes: <String>{
              PluginHostExtensionPermission.tool,
              'mcp',
            },
          ),
          onChanged: (_) => onChanged(),
        );
      },
    );
  }

  final PluginManager manager;
  final PrivatePluginMarket market;
  late final PluginTrustStore? trustStore;
  late final PluginPackageStore packageFiles;
  late final InMemoryMarketPackageRepository marketRepository;
  late final PluginController controller;

  Future<void> initialize() => controller.initialize();

  Future<void> install(BuiltPluginPackage built) async {
    final loaded = loadPluginBundle(built.bytes, platform: 'windows');
    final permissions = <String>{
      for (final entry in loaded.bundle!.entries) ...entry.permissions,
    };
    final outcome = await controller.installPackage(
      built.bytes,
      source: PluginInstallSource.imported,
      grantedPermissions: permissions,
      expectedSha256Hex: built.sha256Hex,
    );
    if (!outcome.ok) {
      throw StateError('测试安装失败：${outcome.issue?.message}');
    }
  }

  Future<void> preinstall(BuiltPluginPackage built) async {
    final loaded = loadPluginBundle(built.bytes, platform: 'windows');
    final permissions = <String>{
      for (final entry in loaded.bundle!.entries) ...entry.permissions,
    };
    final outcome = await manager.install(
      built.bytes,
      source: PluginInstallSource.imported,
      grantedPermissions: permissions,
      userApproved: true,
      expectedSha256Hex: built.sha256Hex,
    );
    if (!outcome.ok) {
      throw StateError('测试安装失败：${outcome.issue?.message}');
    }
    // 管理器只保存元数据；激活按安装记录重新读取真实包字节。
    await packageFiles.writePackage(built.sha256Hex, built.bytes);
  }
}

void main() {
  test('初始化后激活已启用插件并暴露 Agent 工具', () async {
    final harness = _Harness(
      factories: <String, PluginHostExtension>{
        'jingyu.test.agent/jingyu.test.agent.main/main.dart':
            _agentExtension(),
      },
    );
    addTearDown(harness.controller.dispose);
    await harness.preinstall(_dartAgentPackage());
    await harness.initialize();

    final status = harness.controller.activation.forBundle('jingyu.test.agent');
    expect(status, isNotNull);
    expect(status!.state, PluginActivationState.active);
    expect(status.toolCount, 1);
    expect(
      harness.controller.agentTools.map((tool) => tool.name),
      <String>['agent.echo'],
    );
    final call = await harness.controller.callAgentTool(
      'agent.echo',
      <String, Object?>{'text': '你好'},
    );
    expect(call.ok, isTrue);
    expect(call.value, <String, Object?>{'echo': '你好'});
  });

  test('停用插件撤销激活与工具', () async {
    final harness = _Harness(
      factories: <String, PluginHostExtension>{
        'jingyu.test.agent/jingyu.test.agent.main/main.dart':
            _agentExtension(),
      },
    );
    addTearDown(harness.controller.dispose);
    await harness.preinstall(_dartAgentPackage());
    await harness.initialize();
    expect(harness.controller.agentTools, isNotEmpty);

    final outcome = await harness.controller.setEnabled(
      'jingyu.test.agent',
      false,
    );
    expect(outcome.ok, isTrue);
    expect(harness.controller.agentTools, isEmpty);
    final status = harness.controller.activation.forBundle('jingyu.test.agent');
    expect(status!.state, PluginActivationState.inactive);
    // 停用是用户意图，不是失败：不带错误码。
    expect(status.issue, isNull);
  });

  test('卸载插件撤销激活', () async {
    final harness = _Harness(
      factories: <String, PluginHostExtension>{
        'jingyu.test.agent/jingyu.test.agent.main/main.dart':
            _agentExtension(),
      },
    );
    addTearDown(harness.controller.dispose);
    await harness.preinstall(_dartAgentPackage());
    await harness.initialize();
    expect(harness.controller.agentTools, isNotEmpty);

    final outcome = await harness.controller.uninstall('jingyu.test.agent');
    expect(outcome.ok, isTrue);
    expect(harness.controller.agentTools, isEmpty);
  });

  test('安装后按管理器状态自动激活', () async {
    final harness = _Harness(
      factories: <String, PluginHostExtension>{
        'jingyu.test.agent/jingyu.test.agent.main/main.dart':
            _agentExtension(),
      },
    );
    addTearDown(harness.controller.dispose);
    await harness.initialize();
    expect(harness.controller.agentTools, isEmpty);

    await harness.install(_dartAgentPackage());

    final status = harness.controller.activation.forBundle('jingyu.test.agent');
    expect(status!.state, PluginActivationState.active);
    expect(
      harness.controller.agentTools.map((tool) => tool.name),
      <String>['agent.echo'],
    );
  });

  test('没有受信任工厂的 Dart 行以 factoryNotFound 失败', () async {
    final harness = _Harness();
    addTearDown(harness.controller.dispose);
    await harness.preinstall(_dartAgentPackage());
    await harness.initialize();

    final status = harness.controller.activation.forBundle('jingyu.test.agent');
    expect(status!.state, PluginActivationState.failed);
    expect(status.issue?.code, PluginActivationIssueCode.factoryNotFound);
    expect(harness.controller.agentTools, isEmpty);
  });

  test('包文件缺失时激活失败但不影响管理器结果', () async {
    final harness = _Harness(
      factories: <String, PluginHostExtension>{
        'jingyu.test.agent/jingyu.test.agent.main/main.dart':
            _agentExtension(),
      },
    );
    addTearDown(harness.controller.dispose);
    final package = _dartAgentPackage();
    await harness.preinstall(package);
    await harness.initialize();
    await harness.packageFiles.deletePackage(package.sha256Hex);

    // 已激活状态是幂等的；停用再启用才会重新读取真实包字节。
    await harness.controller.setEnabled('jingyu.test.agent', false);
    final outcome = await harness.controller.setEnabled(
      'jingyu.test.agent',
      true,
    );
    expect(outcome.ok, isTrue);
    final status = harness.controller.activation.forBundle('jingyu.test.agent');
    expect(status!.issue?.code, PluginActivationIssueCode.packageMissing);
  });

  test('MCP 声明式插件连接后发布 mcp__ 工具并可调用', () async {
    final transport = _FakeMcpTransport();
    final harness = _Harness(mcpTransports: <McpTransport>[transport]);
    addTearDown(harness.controller.dispose);
    await harness.preinstall(_mcpPackage());
    await harness.initialize();

    final status = harness.controller.activation.forBundle('jingyu.test.mcp');
    expect(status!.state, PluginActivationState.active);
    expect(
      harness.controller.agentTools.map((tool) => tool.name),
      contains('mcp__local__echo'),
    );
    final call = await harness.controller.callAgentTool(
      'mcp__local__echo',
      <String, Object?>{},
    );
    expect(call.ok, isTrue);
    expect(transport.calls, <String>['echo']);
  });

  test('信任配置写入存储并在新控制器恢复（跨启动）', () async {
    final store = InMemoryPluginTrustStore();
    final signed = buildTestPluginPackage(
      bundleId: 'jingyu.test.signed',
      permissions: const <String>[],
    );
    final signature = await signTestPackage(
      signed.bytes,
      'jingyu.test.signed',
      '1.0.0',
    );

    final harness = _Harness(trustStore: store);
    addTearDown(harness.controller.dispose);
    await harness.initialize();
    expect(harness.controller.trust.isEmpty, isTrue);

    final saved = await harness.controller.saveTrust(
      trustedPublicKeys: <List<int>>[signature.key.publicKeyBytes],
      requireSignatures: false,
    );
    expect(saved.ok, isTrue, reason: saved.message);
    expect(store.state?.trustedPublicKeys, hasLength(1));

    // 模拟重启：同一存储构造新控制器并恢复信任，签名包可以安装。
    final restarted = _Harness(trustStore: store);
    addTearDown(restarted.controller.dispose);
    await restarted.initialize();
    expect(restarted.controller.trust.trustedPublicKeys, hasLength(1));
    expect(restarted.controller.trustLoadError, isNull);
    final outcome = await restarted.controller.installPackage(
      signed.bytes,
      source: PluginInstallSource.imported,
      grantedPermissions: const <String>{},
      signatureEnvelope: signature.envelope,
    );
    expect(outcome.ok, isTrue, reason: outcome.issue?.message);
  });

  test('未保存信任时签名包被拒绝，保存后同一进程即可安装', () async {
    final store = InMemoryPluginTrustStore();
    final signed = buildTestPluginPackage(
      bundleId: 'jingyu.test.signed2',
      permissions: const <String>[],
    );
    final signature = await signTestPackage(
      signed.bytes,
      'jingyu.test.signed2',
      '1.0.0',
    );
    final harness = _Harness(trustStore: store);
    addTearDown(harness.controller.dispose);
    await harness.initialize();

    final rejected = await harness.controller.installPackage(
      signed.bytes,
      source: PluginInstallSource.imported,
      grantedPermissions: const <String>{},
      signatureEnvelope: signature.envelope,
    );
    expect(rejected.ok, isFalse);

    final saved = await harness.controller.saveTrust(
      trustedPublicKeys: <List<int>>[signature.key.publicKeyBytes],
      requireSignatures: false,
    );
    expect(saved.ok, isTrue, reason: saved.message);
    final accepted = await harness.controller.installPackage(
      signed.bytes,
      source: PluginInstallSource.imported,
      grantedPermissions: const <String>{},
      signatureEnvelope: signature.envelope,
    );
    expect(accepted.ok, isTrue, reason: accepted.issue?.message);
  });

  test('坏信任文件显示不可读并禁止覆盖写入', () async {
    final store = _ThrowingTrustStore();
    final harness = _Harness(trustStore: store);
    addTearDown(harness.controller.dispose);
    await harness.initialize();

    expect(harness.controller.trustLoadError, isNotNull);
    expect(harness.controller.trust.isEmpty, isTrue);
    final result = await harness.controller.saveTrust(
      trustedPublicKeys: const <List<int>>[],
      requireSignatures: true,
    );
    expect(result.ok, isFalse);
    expect(store.saveCalls, 0);
  });

  test('信任保存失败时返回错误且不改变当前配置', () async {
    final store = InMemoryPluginTrustStore(saveError: StateError('disk full'));
    final harness = _Harness(trustStore: store);
    addTearDown(harness.controller.dispose);
    await harness.initialize();

    final result = await harness.controller.saveTrust(
      trustedPublicKeys: const <List<int>>[],
      requireSignatures: true,
    );
    expect(result.ok, isFalse);
    expect(harness.controller.trust.requireSignatures, isFalse);
  });

  test('关闭控制器撤销激活并关闭 MCP 会话', () async {
    final transport = _FakeMcpTransport();
    final harness = _Harness(mcpTransports: <McpTransport>[transport]);
    await harness.preinstall(_mcpPackage());
    await harness.initialize();
    expect(harness.controller.agentTools, isNotEmpty);
    harness.controller.dispose();
    // dispose 内的清理是异步的，给事件循环一个机会完成。
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(transport.closed, isTrue);
  });
}

final class _ThrowingTrustStore implements PluginTrustStore {
  int saveCalls = 0;

  @override
  Future<PluginTrustState?> load() async =>
      throw const FormatException('模拟信任配置损坏');

  @override
  Future<void> save(PluginTrustState state) async {
    saveCalls++;
  }
}
