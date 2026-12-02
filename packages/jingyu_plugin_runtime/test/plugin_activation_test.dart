/// 生产激活服务契约测试：真实 bundle 字节、真实加载器/管理器、内存 MCP 传输。
///
/// 测试不接触真实网络/进程：MCP 传输由 [_FakeTransport] 在内存中回答 JSON-RPC；
/// 包字节全部由 `buildPluginPackage` 现场构造，不依赖仓库外 fixture。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_b4.dart';
import 'package:test/test.dart';

Map<String, Object?> _manifest({
  String bundleId = 'com.example.agent',
  String version = '1.0.0',
  required List<Object?> plugins,
}) => <String, Object?>{
  'id': bundleId,
  'name': '插件 $bundleId',
  'version': version,
  'apiVersion': pluginApiVersion,
  'type': 'bundle',
  'plugins': plugins,
  'platforms': <String>['windows', 'android'],
};

Map<String, Object?> _dartPlugin({
  String id = 'com.example.agent.tool',
  String entry = 'main.dart',
  Set<String> permissions = const <String>{'agent.tool'},
}) => <String, Object?>{
  'runtime': 'dart',
  'id': id,
  'entry': entry,
  'permissions': permissions.toList(),
};

Map<String, Object?> _mcpPlugin({
  String id = 'com.example.agent.mcp',
  String entry = 'mcp.json',
  Set<String> permissions = const <String>{'mcp'},
  String network = 'host-gateway',
}) => <String, Object?>{
  'runtime': 'declarative',
  'id': id,
  'entry': entry,
  'permissions': permissions.toList(),
  'network': network,
};

Map<String, Object?> _webviewPlugin({
  String id = 'com.example.agent.page',
  String entry = 'index.html',
}) => <String, Object?>{
  'runtime': 'webview',
  'id': id,
  'entry': entry,
  'permissions': <String>[],
};

Map<String, Object?> _plainDeclarativePlugin({
  String id = 'com.example.agent.data',
}) => <String, Object?>{
  'runtime': 'declarative',
  'id': id,
  'permissions': <String>[],
};

BuiltPluginPackage _package({
  String bundleId = 'com.example.agent',
  String version = '1.0.0',
  List<Object?> plugins = const <Object?>[],
  Map<String, List<int>> files = const <String, List<int>>{},
}) => buildPluginPackage(
  manifest: _manifest(bundleId: bundleId, version: version, plugins: plugins),
  files: <String, List<int>>{
    'main.dart': utf8.encode('// 受信任的宿主编译期入口占位'),
    'index.html': utf8.encode('<html><body>page</body></html>'),
    ...files,
  },
);

List<int> _httpMcpConfig(String serverName) => utf8.encode(
  jsonEncode(<String, Object?>{
    'mcpServers': <String, Object?>{
      serverName: <String, Object?>{
        'type': 'streamable-http',
        'url': 'http://127.0.0.1:8080/mcp',
      },
    },
  }),
);

List<int> _stdioMcpConfig(String serverName) => utf8.encode(
  jsonEncode(<String, Object?>{
    'mcpServers': <String, Object?>{
      serverName: <String, Object?>{
        'type': 'stdio',
        'command': r'C:\jingyu\mcp-server.exe',
        'args': <String>['--readonly'],
        'env': <String, String>{},
        'workingDirectory': r'C:\jingyu',
      },
    },
  }),
);

Future<PluginManager> _newManager([PluginManagerState? initial]) async {
  final manager = PluginManager(
    store: InMemoryPluginManagerStore(initial),
    platform: 'windows',
  );
  await manager.restore();
  return manager;
}

Future<PluginManager> _install(
  PluginManager manager,
  BuiltPluginPackage built, {
  Set<String>? grantedPermissions,
  bool enabled = true,
}) async {
  final loaded = loadPluginBundle(built.bytes, platform: 'windows');
  expect(loaded.ok, isTrue, reason: loaded.issues.join('; '));
  final requested = <String>{
    for (final entry in loaded.bundle!.entries) ...entry.permissions,
  };
  final outcome = await manager.install(
    built.bytes,
    source: PluginInstallSource.imported,
    grantedPermissions: grantedPermissions ?? requested,
    userApproved: true,
    expectedSha256Hex: built.sha256Hex,
  );
  expect(outcome.ok, isTrue, reason: outcome.issue?.message);
  if (!enabled) {
    final disabled = await manager.setEnabled(outcome.bundleId!, false);
    expect(disabled.ok, isTrue, reason: disabled.issue?.message);
  }
  return manager;
}

Map<String, Uint8List> _bytesOf(Iterable<BuiltPluginPackage> packages) =>
    <String, Uint8List>{
      for (final package in packages) package.sha256Hex: package.bytes,
    };

PluginHostExtension? _noExtension(PluginHostExtensionDescriptor descriptor) =>
    null;

Future<McpTransport> _defaultTransport(McpServerConfig config) async =>
    _FakeTransport();

PluginActivationService _service({
  required PluginManager manager,
  required Map<String, Uint8List> bytes,
  PluginHostExtensionResolver? resolver,
  McpTransportFactory? transportFactory,
  PluginActivationPolicy policy = const PluginActivationPolicy(),
  Map<String, Object> hostServices = const <String, Object>{},
  PluginHostExtensionLimits hostLimits = const PluginHostExtensionLimits(),
  McpClientLimits mcpLimits = const McpClientLimits(),
  void Function(PluginActivationSnapshot snapshot)? onChanged,
  void Function(PluginHostExtensionDiagnostic diagnostic)? onDiagnostic,
}) => PluginActivationService(
  manager: manager,
  platform: 'windows',
  readPackage: (sha256Hex) async => bytes[sha256Hex],
  hostExtensionResolver: resolver ?? _noExtension,
  mcpTransportFactory: transportFactory ?? _defaultTransport,
  policy: policy,
  hostServices: hostServices,
  hostLimits: hostLimits,
  mcpLimits: mcpLimits,
  onChanged: onChanged,
  onDiagnostic: onDiagnostic,
);

PluginHostExtensionCatalog _catalog(
  Map<String, PluginHostExtension> factories,
) => PluginHostExtensionCatalog(factories);

PluginHostExtension _extension(
  FutureOr<void> Function(
    PluginHostExtensionContext context,
    Map<String, Object?> config,
  )
  apply, {
  Set<String> inject = const <String>{},
}) => PluginHostExtension(inject: inject, apply: apply);

const String _dartEntryKey =
    'com.example.agent/com.example.agent.tool/main.dart';

final class _FakeTransport implements McpTransport {
  _FakeTransport({
    this.tools = const <String>[],
    this.failClose = false,
  });

  final List<String> tools;
  Future<Map<String, Object?>> Function(
    String name,
    Map<String, Object?> arguments,
  )?
  onCall;
  final bool failClose;
  final List<String> methods = <String>[];
  final List<Map<String, Object?>> calls = <Map<String, Object?>>[];
  Future<void> Function()? onClose;
  int closeCalls = 0;

  @override
  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    methods.add(method);
    switch (method) {
      case 'initialize':
        return <String, Object?>{
          'protocolVersion': mcpProtocolVersion,
          'serverInfo': <String, Object?>{
            'name': 'fake-server',
            'version': '1.0.0',
          },
          'capabilities': <String, Object?>{
            'tools': <String, Object?>{},
          },
        };
      case 'tools/list':
        return <String, Object?>{
          'tools': <Object?>[
            for (final name in tools)
              <String, Object?>{
                'name': name,
                'description': '不可信的工具说明',
                'inputSchema': <String, Object?>{
                  'type': 'object',
                  'properties': <String, Object?>{},
                },
              },
          ],
        };
      case 'tools/call':
        calls.add(params);
        final handler = onCall;
        if (handler != null) {
          return handler(
            params['name']! as String,
            (params['arguments'] as Map<String, Object?>?) ??
                const <String, Object?>{},
          );
        }
        return <String, Object?>{'content': <Object?>[], 'isError': false};
    }
    throw StateError('未预期的 MCP 方法');
  }

  @override
  Future<void> notify(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    methods.add('notify:$method');
  }

  @override
  Future<void> close() async {
    closeCalls++;
    final handler = onClose;
    if (handler != null) await handler();
    if (failClose) {
      throw StateError('关闭异常正文不可泄漏');
    }
  }
}

final class _UnreadableManager extends PluginManager {
  _UnreadableManager()
    : super(store: InMemoryPluginManagerStore(), platform: 'windows');

  @override
  List<InstalledPluginBundle> get installed =>
      throw StateError('安装状态读取失败正文不可泄漏');
}

void main() {
  group('受信任 Host 扩展激活', () {
    test('dart 入口成功激活：配置注入、工具发布与调用', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final manager = await _install(await _newManager(), built);
      final configured = await manager.setConfig(
        'com.example.agent',
        <String, Object?>{'greeting': '你好'},
      );
      expect(configured.ok, isTrue, reason: configured.issue?.message);

      var applies = 0;
      Map<String, Object?>? seenConfig;
      final catalog = _catalog(<String, PluginHostExtension>{
        _dartEntryKey: _extension((context, config) {
          applies++;
          seenConfig = config;
          context.registerTool(
            'agent.echo',
            (input) => <String, Object?>{'echo': input['value']},
          );
        }),
      });
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: catalog.resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.bundleId, 'com.example.agent');
      expect(status.sha256Hex, built.sha256Hex);
      expect(status.enabled, isTrue);
      expect(status.state, PluginActivationState.active);
      expect(status.anyActive, isTrue);
      expect(status.toolCount, 1);
      expect(status.entries, hasLength(1));

      final entry = status.entries.single;
      expect(entry.pluginId, 'com.example.agent.tool');
      expect(entry.runtime, PluginRuntime.dart);
      expect(entry.entry, 'main.dart');
      expect(entry.kind, PluginEntryActivationKind.hostExtension);
      expect(entry.state, PluginActivationState.active);
      expect(entry.toolCount, 1);
      expect(entry.issue, isNull);

      expect(applies, 1);
      expect(seenConfig, <String, Object?>{'greeting': '你好'});
      expect(
        () => seenConfig!['greeting'] = '外部篡改',
        throwsUnsupportedError,
      );

      expect(service.tools.map((tool) => tool.name), <String>['agent.echo']);
      final tool = service.tools.single;
      expect(tool.bundleId, 'com.example.agent');
      expect(tool.pluginId, 'com.example.agent.tool');
      expect(tool.kind, PluginAgentToolKind.hostExtension);
      expect(service.toolsForBundle('com.example.agent'), hasLength(1));
      expect(service.toolsForBundle('COM.EXAMPLE.AGENT'), hasLength(1));
      expect(service.toolsForBundle('com.example.other'), isEmpty);

      final result = await service.callTool(
        'agent.echo',
        <String, Object?>{'value': 7},
      );
      expect(result.ok, isTrue);
      expect(result.value, <String, Object?>{'echo': 7});
      expect(
        () => (result.value! as Map<String, Object?>)['x'] = 1,
        throwsUnsupportedError,
      );
    });

    test('宿主策略未授予声明 scope 时拒绝且不解析工厂', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final manager = await _install(await _newManager(), built);
      var resolutions = 0;
      final catalog = _catalog(<String, PluginHostExtension>{
        _dartEntryKey: _extension((context, config) {
          resolutions++;
          context.registerTool('agent.echo', (_) => 'nope');
        }),
      });
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: (descriptor) {
          resolutions++;
          return catalog.resolve(descriptor);
        },
        policy: const PluginActivationPolicy(),
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.failed);
      expect(status.entries.single.state, PluginActivationState.failed);
      expect(
        status.entries.single.issue?.code,
        PluginActivationIssueCode.permissionDenied,
      );
      expect(status.issue?.code, PluginActivationIssueCode.permissionDenied);
      expect(resolutions, 0);
      expect(service.tools, isEmpty);
    });

    test('未登记受信任工厂时 failed.factoryNotFound', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final manager = await _install(await _newManager(), built);
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(const <String, PluginHostExtension>{}).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.failed);
      expect(
        status.entries.single.issue?.code,
        PluginActivationIssueCode.factoryNotFound,
      );
      expect(service.tools, isEmpty);
    });

    test('inject 缺宿主服务时 missingDependency，注入后成功', () async {
      final built = _package(
        plugins: <Object?>[
          _dartPlugin(
            permissions: const <String>{'host.service', 'agent.tool'},
          ),
        ],
      );
      final manager = await _install(await _newManager(), built);
      final catalog = _catalog(<String, PluginHostExtension>{
        _dartEntryKey: _extension(
          (context, config) {
            expect(context.inject<Object>('host.clock'), isNotNull);
            context.registerTool('agent.clock', (_) => 'tick');
          },
          inject: const <String>{'host.clock'},
        ),
      });
      const policy = PluginActivationPolicy(
        grantedScopes: <String>{'host.service', 'agent.tool'},
      );

      final missing = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: catalog.resolve,
        policy: policy,
      );
      final failed = await missing.activateBundle('com.example.agent');
      expect(failed.state, PluginActivationState.failed);
      expect(
        failed.entries.single.issue?.code,
        PluginActivationIssueCode.missingDependency,
      );
      await missing.dispose();

      final provided = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: catalog.resolve,
        policy: policy,
        hostServices: <String, Object>{'host.clock': Object()},
      );
      addTearDown(provided.dispose);
      final active = await provided.activateBundle('com.example.agent');
      expect(active.state, PluginActivationState.active);
      expect(provided.tools.single.name, 'agent.clock');
    });
  });

  group('包字节与身份核验', () {
    test('未安装 bundle → failed.notInstalled', () async {
      final manager = await _newManager();
      final service = _service(
        manager: manager,
        bytes: const <String, Uint8List>{},
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.missing');
      expect(status.bundleId, 'com.example.missing');
      expect(status.state, PluginActivationState.failed);
      expect(status.issue?.code, PluginActivationIssueCode.notInstalled);
      expect(status.entries, isEmpty);
      expect(service.snapshot.bundles, isEmpty);
    });

    test('包字节缺失 → failed.packageMissing', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final manager = await _install(await _newManager(), built);
      final service = _service(
        manager: manager,
        bytes: const <String, Uint8List>{},
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.failed);
      expect(status.issue?.code, PluginActivationIssueCode.packageMissing);
      expect(status.entries.single.state, PluginActivationState.inactive);
      expect(service.tools, isEmpty);
    });

    test('包字节无效 → failed.packageInvalid', () async {
      final garbage = Uint8List.fromList(<int>[1, 2, 3, 4, 5, 6, 7, 8]);
      final sha = crypto.sha256.convert(garbage).toString();
      final manager = await _newManager(
        PluginManagerState(
          bundles: <InstalledPluginBundle>[
            InstalledPluginBundle(
              bundleId: 'com.example.broken',
              name: '坏包',
              version: '1.0.0',
              entries: <LoadedPluginEntry>[
                const LoadedPluginEntry(
                  id: 'com.example.broken.entry',
                  runtime: PluginRuntime.dart,
                  entry: 'main.dart',
                  permissions: <String>{'agent.tool'},
                ),
              ],
              sha256Hex: sha,
              source: PluginInstallSource.imported,
              installedAt: DateTime.utc(2026, 1, 1),
              enabled: true,
              grantedPermissions: const <String>{'agent.tool'},
            ),
          ],
        ),
      );
      final service = _service(
        manager: manager,
        bytes: <String, Uint8List>{sha: garbage},
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.broken');
      expect(status.state, PluginActivationState.failed);
      expect(status.issue?.code, PluginActivationIssueCode.packageInvalid);
    });

    test('sha256 与安装记录不一致 → failed.sha256Mismatch', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final other = _package(
        bundleId: 'com.example.other',
        version: '2.0.0',
        plugins: <Object?>[_dartPlugin(id: 'com.example.other.entry')],
      );
      final manager = await _install(await _newManager(), built);
      final service = _service(
        manager: manager,
        bytes: <String, Uint8List>{built.sha256Hex: other.bytes},
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.failed);
      expect(status.issue?.code, PluginActivationIssueCode.sha256Mismatch);
    });

    test('bundle 身份与安装记录不一致 → failed.identityMismatch', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final manager = await _newManager(
        PluginManagerState(
          bundles: <InstalledPluginBundle>[
            InstalledPluginBundle(
              bundleId: 'com.example.tampered',
              name: '被篡改的安装记录',
              version: '1.0.0',
              entries: const <LoadedPluginEntry>[
                LoadedPluginEntry(
                  id: 'com.example.agent.tool',
                  runtime: PluginRuntime.dart,
                  entry: 'main.dart',
                  permissions: <String>{'agent.tool'},
                ),
              ],
              sha256Hex: built.sha256Hex,
              source: PluginInstallSource.imported,
              installedAt: DateTime.utc(2026, 1, 1),
              enabled: true,
              grantedPermissions: const <String>{'agent.tool'},
            ),
          ],
        ),
      );
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.tampered');
      expect(status.state, PluginActivationState.failed);
      expect(status.issue?.code, PluginActivationIssueCode.identityMismatch);
    });

    test('停用 bundle → inactive.disabled，重新启用后可激活', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final manager = await _install(await _newManager(), built, enabled: false);
      var applies = 0;
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            applies++;
            context.registerTool('agent.echo', (_) => 'ok');
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
      );
      addTearDown(service.dispose);

      final disabled = await service.activateBundle('com.example.agent');
      expect(disabled.enabled, isFalse);
      expect(disabled.state, PluginActivationState.inactive);
      expect(disabled.issue?.code, PluginActivationIssueCode.disabled);
      expect(applies, 0);
      expect(service.tools, isEmpty);
      expect(
        service.snapshot.forBundle('com.example.agent')?.issue?.code,
        PluginActivationIssueCode.disabled,
      );

      final enabled = await manager.setEnabled('com.example.agent', true);
      expect(enabled.ok, isTrue);
      final active = await service.activateBundle('com.example.agent');
      expect(active.state, PluginActivationState.active);
      expect(applies, 1);
    });

    test('安装状态不可读 → failed.stateUnreadable 且快照不抛出', () async {
      final manager = _UnreadableManager();
      final service = _service(
        manager: manager,
        bytes: const <String, Uint8List>{},
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.failed);
      expect(status.issue?.code, PluginActivationIssueCode.stateUnreadable);
      expect(
        status.issue?.toString(),
        isNot(contains('安装状态读取失败正文不可泄漏')),
      );
      expect(service.snapshot.bundles, isEmpty);
    });
  });

  group('MCP 激活与统一工具箱', () {
    test('streamable-http 连接发布工具并按归属路由调用', () async {
      final built = _package(
        plugins: <Object?>[_mcpPlugin()],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('remote')},
      );
      final manager = await _install(await _newManager(), built);
      final transport = _FakeTransport(tools: const <String>['echo', 'sum'])
        ..onCall = (name, arguments) async => <String, Object?>{
          'tool': name,
          'arguments': arguments,
        };
      final created = <String>[];
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'mcp'},
        ),
        transportFactory: (config) async {
          created.add(config.name);
          return transport;
        },
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.active);
      final entry = status.entries.single;
      expect(entry.kind, PluginEntryActivationKind.mcp);
      expect(entry.state, PluginActivationState.active);
      expect(entry.toolCount, 2);
      expect(created, <String>['remote']);
      expect(service.tools.map((tool) => tool.name), <String>[
        'mcp__remote__echo',
        'mcp__remote__sum',
      ]);
      final tool = service.tools.last;
      expect(tool.kind, PluginAgentToolKind.mcp);
      expect(tool.description, '不可信的工具说明');
      expect(tool.inputSchema['type'], 'object');
      expect(
        () =>
            (tool.inputSchema['properties']! as Map<String, Object?>)['x'] = 1,
        throwsUnsupportedError,
      );

      final result = await service.callTool(
        'mcp__remote__sum',
        <String, Object?>{'a': 1, 'b': 2},
      );
      expect(result.ok, isTrue);
      expect(transport.calls.single['name'], 'sum');
      expect(transport.calls.single['arguments'], <String, Object?>{
        'a': 1,
        'b': 2,
      });
      expect(result.value, <String, Object?>{
        'tool': 'sum',
        'arguments': <String, Object?>{'a': 1, 'b': 2},
      });
    });

    test('保留工具名冲突 → failed.mcpConflict 并关闭传输', () async {
      final built = _package(
        plugins: <Object?>[_mcpPlugin()],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('remote')},
      );
      final manager = await _install(await _newManager(), built);
      final transport = _FakeTransport(tools: const <String>['echo']);
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'mcp'},
          reservedToolNames: <String>{'mcp__remote__echo'},
        ),
        transportFactory: (_) async => transport,
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.failed);
      expect(status.entries.single.issue?.code, PluginActivationIssueCode.mcpConflict);
      expect(status.issue?.code, PluginActivationIssueCode.mcpConflict);
      expect(transport.closeCalls, 1);
      expect(service.tools, isEmpty);
    });

    test('跨 bundle MCP 工具名冲突 fail-closed', () async {
      final first = _package(
        bundleId: 'com.example.first',
        plugins: <Object?>[
          _mcpPlugin(id: 'com.example.first.mcp'),
        ],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('dup')},
      );
      final second = _package(
        bundleId: 'com.example.second',
        plugins: <Object?>[
          _mcpPlugin(id: 'com.example.second.mcp'),
        ],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('dup')},
      );
      final manager = await _newManager();
      await _install(manager, first);
      await _install(manager, second);
      final transports = <_FakeTransport>[];
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[first, second]),
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'mcp'},
        ),
        transportFactory: (_) async {
          final transport = _FakeTransport(tools: const <String>['echo']);
          transports.add(transport);
          return transport;
        },
      );
      addTearDown(service.dispose);

      final active = await service.activateBundle('com.example.first');
      expect(active.state, PluginActivationState.active);
      expect(service.tools.map((tool) => tool.name), <String>[
        'mcp__dup__echo',
      ]);

      final failed = await service.activateBundle('com.example.second');
      expect(failed.state, PluginActivationState.failed);
      expect(
        failed.entries.single.issue?.code,
        PluginActivationIssueCode.mcpConflict,
      );
      expect(transports, hasLength(2));
      expect(transports.last.closeCalls, 1);
      expect(service.tools.map((tool) => tool.name), <String>[
        'mcp__dup__echo',
      ]);
      final routed = await service.callTool(
        'mcp__dup__echo',
        <String, Object?>{},
      );
      expect(routed.ok, isTrue);
      expect(transports.first.calls, hasLength(1));
      expect(transports.last.calls, isEmpty);
    });

    test('stdio 未获精确进程授权 → mcpProcessDenied 且不创建传输', () async {
      final built = _package(
        plugins: <Object?>[
          _mcpPlugin(
            permissions: const <String>{'mcp', 'process.spawn'},
            network: 'deny',
          ),
        ],
        files: <String, List<int>>{'mcp.json': _stdioMcpConfig('local')},
      );
      final manager = await _install(await _newManager(), built);
      var factoryCalls = 0;
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'mcp', 'process.spawn'},
        ),
        transportFactory: (_) async {
          factoryCalls++;
          return _FakeTransport();
        },
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.failed);
      expect(
        status.entries.single.issue?.code,
        PluginActivationIssueCode.mcpProcessDenied,
      );
      expect(factoryCalls, 0);
    });

    test('非法 MCP 配置 → mcpConfigInvalid 且诊断不含配置值', () async {
      const secret = 'sensitive-config-value';
      final built = _package(
        plugins: <Object?>[_mcpPlugin()],
        files: <String, List<int>>{
          'mcp.json': utf8.encode(
            '{"mcpServers":{"remote":{"type":"streamable-http",'
            '"url":"http://127.0.0.1:8080/mcp","$secret":true}}}',
          ),
        },
      );
      final manager = await _install(await _newManager(), built);
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'mcp'},
        ),
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.failed);
      expect(
        status.entries.single.issue?.code,
        PluginActivationIssueCode.mcpConfigInvalid,
      );
      expect(status.toString(), isNot(contains(secret)));
      expect(status.entries.single.issue.toString(), isNot(contains(secret)));
      expect(service.tools, isEmpty);
    });
  });

  group('页面入口与聚合', () {
    test('webview 与普通 declarative 只记录 pageRuntime', () async {
      final built = _package(
        plugins: <Object?>[
          _webviewPlugin(),
          _plainDeclarativePlugin(),
        ],
      );
      final manager = await _install(await _newManager(), built);
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.inactive);
      expect(status.issue, isNull);
      expect(status.anyActive, isFalse);
      expect(status.toolCount, 0);
      expect(
        status.entries.map((entry) => entry.kind),
        everyElement(PluginEntryActivationKind.page),
      );
      expect(
        status.entries.map((entry) => entry.state),
        everyElement(PluginActivationState.inactive),
      );

      final snapshot = service.snapshot;
      expect(snapshot.activeBundleCount, 0);
      expect(snapshot.failedBundleCount, 0);
      expect(snapshot.pageRuntimeEntryCount, 2);
      expect(snapshot.toolCount, 0);
      expect(service.tools, isEmpty);
    });

    test('混合 bundle 由 active 入口聚合为 active', () async {
      final built = _package(
        plugins: <Object?>[
          _dartPlugin(),
          _webviewPlugin(),
        ],
      );
      final manager = await _install(await _newManager(), built);
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            context.registerTool('agent.echo', (_) => 'ok');
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
      );
      addTearDown(service.dispose);

      final status = await service.activateBundle('com.example.agent');
      expect(status.state, PluginActivationState.active);
      expect(status.anyActive, isTrue);
      expect(status.entries, hasLength(2));
      expect(status.entries.first.kind, PluginEntryActivationKind.hostExtension);
      expect(status.entries.first.state, PluginActivationState.active);
      expect(status.entries.last.kind, PluginEntryActivationKind.page);
      expect(status.entries.last.state, PluginActivationState.inactive);
      expect(service.snapshot.pageRuntimeEntryCount, 1);
    });
  });

  group('停用、释放与幂等', () {
    test('重复激活幂等，activateAll 不重复注册', () async {
      final agent = _package(plugins: <Object?>[_dartPlugin()]);
      final page = _package(
        bundleId: 'com.example.page-only',
        plugins: <Object?>[_webviewPlugin(id: 'com.example.page-only.page')],
      );
      final manager = await _newManager();
      await _install(manager, agent);
      await _install(manager, page);
      var applies = 0;
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[agent, page]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            applies++;
            context.registerTool('agent.echo', (_) => 'ok');
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
      );
      addTearDown(service.dispose);

      final first = await service.activateBundle('com.example.agent');
      expect(first.state, PluginActivationState.active);
      final again = await service.activateBundle('com.example.agent');
      expect(again.state, PluginActivationState.active);
      expect(applies, 1);

      await service.activateAll();
      expect(applies, 1);
      expect(service.tools, hasLength(1));
      final pageStatus = service.snapshot.forBundle('com.example.page-only');
      expect(pageStatus?.state, PluginActivationState.inactive);
      expect(service.snapshot.activeBundleCount, 1);

      await service.deactivateAll();
      expect(service.tools, isEmpty);
      expect(
        service.snapshot.forBundle('com.example.agent')?.state,
        PluginActivationState.inactive,
      );
      expect(applies, 1);
    });

    test('deactivate 关闭 MCP 会话并撤销 Host 贡献', () async {
      final built = _package(
        plugins: <Object?>[
          _dartPlugin(),
          _mcpPlugin(
            id: 'com.example.agent.mcp',
            permissions: const <String>{'mcp'},
          ),
        ],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('remote')},
      );
      final manager = await _install(await _newManager(), built);
      final transport = _FakeTransport(tools: const <String>['echo']);
      var cleanups = 0;
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            context.registerTool('agent.echo', (_) => 'ok');
            context.effect(() => cleanups++);
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool', 'mcp'},
        ),
        transportFactory: (_) async => transport,
      );
      addTearDown(service.dispose);

      final active = await service.activateBundle('com.example.agent');
      expect(active.state, PluginActivationState.active);
      expect(service.tools, hasLength(2));

      final deactivated = await service.deactivateBundle('com.example.agent');
      expect(deactivated.state, PluginActivationState.inactive);
      expect(deactivated.issue, isNull);
      expect(deactivated.entries, hasLength(2));
      expect(
        deactivated.entries.map((entry) => entry.state),
        everyElement(PluginActivationState.inactive),
      );
      expect(transport.closeCalls, 1);
      expect(cleanups, 1);
      expect(service.tools, isEmpty);
      final unknown = await service.callTool(
        'agent.echo',
        <String, Object?>{},
      );
      expect(unknown.issue?.code, PluginActivationIssueCode.mcpUnknownTool);
    });

    test('停用先关闭 MCP 会话再撤销 Host 贡献', () async {
      final built = _package(
        plugins: <Object?>[
          _mcpPlugin(id: 'com.example.agent.mcp'),
          _dartPlugin(),
        ],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('remote')},
      );
      final manager = await _install(await _newManager(), built);
      final order = <String>[];
      final transport = _FakeTransport(tools: const <String>['echo']);
      transport.onClose = () async => order.add('mcp:close');
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            context.registerTool('agent.echo', (_) => 'ok');
            context.effect(() => order.add('host:effect'));
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool', 'mcp'},
        ),
        transportFactory: (_) async => transport,
      );
      addTearDown(service.dispose);

      final active = await service.activateBundle('com.example.agent');
      expect(active.state, PluginActivationState.active);
      order.clear();

      await service.deactivateBundle('com.example.agent');
      expect(order, <String>['mcp:close', 'host:effect']);
    });

    test('Host effect 清理失败也报 deactivationFailed', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final manager = await _install(await _newManager(), built);
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            context.registerTool('agent.echo', (_) => 'ok');
            context.effect(() {
              throw StateError('effect 清理异常正文不可泄漏');
            });
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
      );
      addTearDown(service.dispose);

      final active = await service.activateBundle('com.example.agent');
      expect(active.state, PluginActivationState.active);
      expect(service.tools, hasLength(1));

      final deactivated = await service.deactivateBundle('com.example.agent');
      expect(deactivated.state, PluginActivationState.inactive);
      expect(
        deactivated.issue?.code,
        PluginActivationIssueCode.deactivationFailed,
      );
      expect(deactivated.toString(), isNot(contains('effect 清理异常正文不可泄漏')));
      expect(service.tools, isEmpty);
      expect(
        service.snapshot.hostDiagnostics.map((diagnostic) => diagnostic.code),
        contains(PluginHostExtensionDiagnosticCode.cleanupFailed),
      );
    });

    test('停用清理失败报 deactivationFailed 且继续清理其余贡献', () async {
      final built = _package(
        plugins: <Object?>[
          _dartPlugin(),
          _mcpPlugin(id: 'com.example.agent.mcp'),
        ],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('remote')},
      );
      final manager = await _install(await _newManager(), built);
      final transport = _FakeTransport(
        tools: const <String>['echo'],
        failClose: true,
      );
      var cleanups = 0;
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            context.registerTool('agent.echo', (_) => 'ok');
            context.effect(() => cleanups++);
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool', 'mcp'},
        ),
        transportFactory: (_) async => transport,
      );
      addTearDown(service.dispose);

      final active = await service.activateBundle('com.example.agent');
      expect(active.state, PluginActivationState.active);
      final deactivated = await service.deactivateBundle('com.example.agent');
      expect(deactivated.state, PluginActivationState.inactive);
      expect(
        deactivated.issue?.code,
        PluginActivationIssueCode.deactivationFailed,
      );
      expect(deactivated.toString(), isNot(contains('关闭异常正文不可泄漏')));
      expect(transport.closeCalls, 1);
      expect(cleanups, 1);
      expect(service.tools, isEmpty);
    });

    test('dispose 撤销全部贡献并关闭服务边界', () async {
      final built = _package(
        plugins: <Object?>[
          _dartPlugin(),
          _mcpPlugin(id: 'com.example.agent.mcp'),
        ],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('remote')},
      );
      final manager = await _install(await _newManager(), built);
      final transport = _FakeTransport(tools: const <String>['echo']);
      var cleanups = 0;
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            context.registerTool('agent.echo', (_) => 'ok');
            context.effect(() => cleanups++);
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool', 'mcp'},
        ),
        transportFactory: (_) async => transport,
      );

      await service.activateAll();
      expect(service.tools, hasLength(2));
      await service.dispose();
      expect(service.tools, isEmpty);
      expect(transport.closeCalls, 1);
      expect(cleanups, 1);
      expect(
        service.snapshot.bundles.single.state,
        PluginActivationState.inactive,
      );
      expect(service.snapshot.toolCount, 0);

      await service.dispose();
      final result = await service.callTool('agent.echo', <String, Object?>{});
      expect(result.issue?.code, PluginActivationIssueCode.disposed);
      final activated = await service.activateBundle('com.example.agent');
      expect(activated.state, PluginActivationState.failed);
      expect(activated.issue?.code, PluginActivationIssueCode.disposed);
      await service.deactivateAll();
    });

    test('未知工具与未知 MCP 名称 fail-closed', () async {
      final built = _package(
        plugins: <Object?>[_mcpPlugin()],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('remote')},
      );
      final manager = await _install(await _newManager(), built);
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'mcp'},
        ),
        transportFactory: (_) async => _FakeTransport(tools: const <String>['echo']),
      );
      addTearDown(service.dispose);

      await service.activateBundle('com.example.agent');
      final missing = await service.callTool('agent.missing', const <String, Object?>{});
      expect(missing.ok, isFalse);
      expect(missing.value, isNull);
      expect(missing.issue?.code, PluginActivationIssueCode.mcpUnknownTool);
      final missingMcp = await service.callTool(
        'mcp__remote__missing',
        const <String, Object?>{},
      );
      expect(missingMcp.issue?.code, PluginActivationIssueCode.mcpUnknownTool);
    });
  });

  group('快照、诊断与通知', () {
    test('快照深不可变并暴露计数与 forBundle', () async {
      final built = _package(
        plugins: <Object?>[_mcpPlugin()],
        files: <String, List<int>>{'mcp.json': _httpMcpConfig('remote')},
      );
      final manager = await _install(await _newManager(), built);
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'mcp'},
        ),
        transportFactory: (_) async => _FakeTransport(tools: const <String>['echo']),
      );
      addTearDown(service.dispose);
      await service.activateBundle('com.example.agent');

      final snapshot = service.snapshot;
      expect(snapshot.bundles, hasLength(1));
      expect(snapshot.activeBundleCount, 1);
      expect(snapshot.failedBundleCount, 0);
      expect(snapshot.toolCount, 1);
      expect(snapshot.pageRuntimeEntryCount, 0);
      expect(snapshot.forBundle('com.example.agent'), isNotNull);
      expect(snapshot.forBundle('COM.EXAMPLE.AGENT'), isNotNull);
      expect(snapshot.forBundle('com.example.missing'), isNull);
      expect(snapshot.hostDiagnostics, isEmpty);

      expect(() => snapshot.bundles.clear(), throwsUnsupportedError);
      final bundle = snapshot.bundles.single;
      expect(() => bundle.entries.clear(), throwsUnsupportedError);
      expect(bundle.entries.single.pluginId, 'com.example.agent.mcp');
      expect(() => service.tools.add(service.tools.single), throwsUnsupportedError);
      expect(() => snapshot.hostDiagnostics.clear(), throwsUnsupportedError);
    });

    test('诊断有界且不含工具参数、结果或异常正文', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final manager = await _install(await _newManager(), built);
      final diagnostics = <PluginHostExtensionDiagnostic>[];
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            for (final name in const <String>['agent.fail1', 'agent.fail2', 'agent.fail3']) {
              context.registerTool(name, (_) {
                throw StateError('异常正文不可泄漏');
              });
            }
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
        hostLimits: const PluginHostExtensionLimits(maxDiagnostics: 2),
        onDiagnostic: diagnostics.add,
      );
      addTearDown(service.dispose);
      await service.activateBundle('com.example.agent');

      for (final name in const <String>['agent.fail1', 'agent.fail2', 'agent.fail3']) {
        final result = await service.callTool(
          name,
          <String, Object?>{'private': '参数正文不可泄漏'},
        );
        expect(result.issue?.code, PluginActivationIssueCode.callbackFailed);
        expect(
          result.issue.toString(),
          isNot(contains('参数正文不可泄漏')),
        );
        expect(
          result.issue.toString(),
          isNot(contains('异常正文不可泄漏')),
        );
      }
      expect(diagnostics, hasLength(3));
      final snapshot = service.snapshot;
      expect(snapshot.hostDiagnostics, hasLength(2));
      for (final diagnostic in snapshot.hostDiagnostics) {
        expect(
          diagnostic.code,
          PluginHostExtensionDiagnosticCode.callbackFailed,
        );
        expect(diagnostic.toString(), isNot(contains('参数正文不可泄漏')));
        expect(diagnostic.toString(), isNot(contains('异常正文不可泄漏')));
      }
    });

    test('onChanged 通知 activating → active 状态迁移', () async {
      final built = _package(plugins: <Object?>[_dartPlugin()]);
      final manager = await _install(await _newManager(), built);
      final observed = <PluginActivationState>[];
      final service = _service(
        manager: manager,
        bytes: _bytesOf(<BuiltPluginPackage>[built]),
        resolver: _catalog(<String, PluginHostExtension>{
          _dartEntryKey: _extension((context, config) {
            context.registerTool('agent.echo', (_) => 'ok');
          }),
        }).resolve,
        policy: const PluginActivationPolicy(
          grantedScopes: <String>{'agent.tool'},
        ),
        onChanged: (snapshot) {
          final status = snapshot.forBundle('com.example.agent');
          if (status != null) observed.add(status.state);
        },
      );
      addTearDown(service.dispose);

      await service.activateBundle('com.example.agent');
      expect(observed, containsAllInOrder(<PluginActivationState>[
        PluginActivationState.activating,
        PluginActivationState.active,
      ]));
      await service.deactivateBundle('com.example.agent');
      expect(observed.last, PluginActivationState.inactive);
    });
  });
}
