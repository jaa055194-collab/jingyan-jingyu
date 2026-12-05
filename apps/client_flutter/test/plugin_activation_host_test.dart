import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_b4.dart';
import 'package:jingyu_plugin_runtime/plugin_mcp_io.dart';

import 'package:client_flutter/data/plugin_state_store.dart';
import 'package:client_flutter/features/plugins/plugin_activation_host.dart';

const String _publicIpv4 = '93.184.216.34';
const String _publicIpv6 = '2606:4700:4700::1111';

McpHttpRequest _httpRequest([String url = 'https://plugins.example.test/mcp']) {
  return McpHttpRequest(method: 'POST', uri: Uri.parse(url), sessionId: null);
}

PluginMcpHttpGuard _guardFor(List<InternetAddress> addresses) {
  return PluginMcpHttpGuard(lookup: (_) async => addresses);
}

Future<McpException> _expectDenied(
  Future<McpHttpAuthorization> Function() action,
) async {
  try {
    await action();
  } on McpException catch (error) {
    return error;
  }
  fail('预期的网络拒绝对应 McpException，但授权成功了');
}

/// 记录读取次数的内存包存储。
final class _RecordingPackageStore implements PluginPackageStore {
  _RecordingPackageStore([Map<String, Uint8List>? packages])
    : packages = packages ?? <String, Uint8List>{};

  final Map<String, Uint8List> packages;
  final List<String> reads = <String>[];

  @override
  Future<Uint8List?> readPackage(String sha256Hex) async {
    reads.add(sha256Hex);
    final bytes = packages[sha256Hex];
    return bytes == null ? null : Uint8List.fromList(bytes);
  }

  @override
  Future<bool> hasPackage(String sha256Hex) async =>
      packages.containsKey(sha256Hex);

  @override
  Future<void> writePackage(String sha256Hex, Uint8List bytes) async {
    packages[sha256Hex] = Uint8List.fromList(bytes);
  }

  @override
  Future<void> deletePackage(String sha256Hex) async {
    packages.remove(sha256Hex);
  }
}

/// 内存 JSON-RPC 传输：覆盖 initialize / tools/list / tools/call。
final class _FakeMcpTransport implements McpTransport {
  final List<String> requests = <String>[];
  final List<Map<String, Object?>> calls = <Map<String, Object?>>[];
  bool closed = false;

  @override
  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    requests.add(method);
    switch (method) {
      case 'initialize':
        return <String, Object?>{
          'protocolVersion': mcpProtocolVersion,
          'capabilities': <String, Object?>{'tools': <String, Object?>{}},
          'serverInfo': <String, Object?>{
            'name': 'demo-server',
            'version': '1.0.0',
          },
        };
      case 'tools/list':
        return <String, Object?>{
          'tools': <Object?>[
            <String, Object?>{
              'name': 'echo',
              'description': '测试回显工具',
              'inputSchema': <String, Object?>{'type': 'object'},
            },
          ],
        };
      case 'tools/call':
        calls.add(Map<String, Object?>.unmodifiable(params));
        return <String, Object?>{
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': 'ok'},
          ],
        };
    }
    throw const McpException(McpIssueCode.malformedResponse, '未预期的测试方法');
  }

  @override
  Future<void> notify(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    requests.add(method);
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

final class _Fixture {
  const _Fixture(this.built, this.permissions);

  final BuiltPluginPackage built;
  final Set<String> permissions;
}

const List<String> _hostScopes = <String>[
  'host.service',
  'agent.tool',
  'agent.systemPrompt',
  'agent.sessionProjection',
  'agent.event',
  'agent.command',
];

_Fixture _dartBundleFixture({
  String bundleId = 'jingyu.activation.demo',
  String pluginId = 'jingyu.activation.demo.agent',
  String entry = 'main.dart',
  List<String> permissions = _hostScopes,
}) {
  final BuiltPluginPackage built = buildPluginPackage(
    manifest: <String, Object?>{
      'id': bundleId,
      'name': '激活示例插件',
      'version': '1.0.0',
      'apiVersion': 1,
      'type': 'bundle',
      'platforms': const <String>['android'],
      'plugins': <Object?>[
        <String, Object?>{
          'id': pluginId,
          'runtime': 'dart',
          'entry': entry,
          'permissions': permissions,
        },
      ],
    },
    files: <String, List<int>>{entry: utf8.encode('// 只作为入口声明，不会被求值或加载\n')},
  );
  return _Fixture(built, permissions.toSet());
}

_Fixture _mcpBundleFixture({
  String bundleId = 'jingyu.activation.mcp',
  String pluginId = 'jingyu.activation.mcp.server',
  String entry = 'mcp.json',
  String serverType = 'streamable-http',
  String url = 'https://mcp.example.test/mcp',
  List<String> permissions = const <String>['mcp'],
  String network = 'host-gateway',
  String command = '/usr/bin/true',
  String workingDirectory = '/tmp',
}) {
  final Map<String, Object?> server = serverType == 'stdio'
      ? <String, Object?>{
          'type': 'stdio',
          'command': command,
          'workingDirectory': workingDirectory,
          'args': const <Object?>['--serve'],
        }
      : <String, Object?>{'type': 'streamable-http', 'url': url};
  final BuiltPluginPackage built = buildPluginPackage(
    manifest: <String, Object?>{
      'id': bundleId,
      'name': 'MCP 示例插件',
      'version': '1.0.0',
      'apiVersion': 1,
      'type': 'bundle',
      'platforms': const <String>['android'],
      'plugins': <Object?>[
        <String, Object?>{
          'id': pluginId,
          'runtime': 'declarative',
          'entry': entry,
          'permissions': permissions,
          'network': network,
        },
      ],
    },
    files: <String, List<int>>{
      entry: utf8.encode(
        jsonEncode(<String, Object?>{
          'mcpServers': <String, Object?>{'demo': server},
        }),
      ),
    },
  );
  return _Fixture(built, permissions.toSet());
}

Future<PluginManager> _installAll(List<_Fixture> fixtures) async {
  final PluginManager manager = PluginManager(
    store: InMemoryPluginManagerStore(),
    platform: 'android',
  );
  for (final _Fixture fixture in fixtures) {
    final PluginInstallOutcome outcome = await manager.install(
      fixture.built.bytes,
      source: PluginInstallSource.imported,
      grantedPermissions: fixture.permissions,
      userApproved: true,
      expectedSha256Hex: fixture.built.sha256Hex,
    );
    if (!outcome.ok) {
      throw StateError('测试安装失败：${outcome.issue}');
    }
  }
  return manager;
}

_RecordingPackageStore _packagesFor(List<_Fixture> fixtures) {
  return _RecordingPackageStore(<String, Uint8List>{
    for (final _Fixture fixture in fixtures)
      fixture.built.sha256Hex: fixture.built.bytes,
  });
}

String _hostExtensionKey(String bundleId, String pluginId, String entry) =>
    '$bundleId/$pluginId/$entry'.toLowerCase();

void main() {
  group('PluginHostPackageBytesReader', () {
    test('按 sha256 读取真实包字节，不做缓存', () async {
      final Uint8List bytes = Uint8List.fromList(<int>[1, 2, 3, 4]);
      final String sha = 'a' * 64;
      final _RecordingPackageStore store = _RecordingPackageStore(
        <String, Uint8List>{sha: bytes},
      );
      final PluginHostPackageBytesReader reader = PluginHostPackageBytesReader(
        store,
      );

      expect(await reader(sha), equals(bytes));
      expect(await reader(sha), equals(bytes));
      expect(store.reads, <String>[sha, sha]);
    });

    test('包缺失或空文件返回 null', () async {
      final String sha = 'b' * 64;
      final _RecordingPackageStore store = _RecordingPackageStore(
        <String, Uint8List>{sha: Uint8List(0)},
      );
      final PluginHostPackageBytesReader reader = PluginHostPackageBytesReader(
        store,
      );

      expect(await reader('c' * 64), isNull);
      expect(await reader(sha), isNull);
    });

    test('非法 sha256 直接拒绝，不拼路径也不读文件', () async {
      final _RecordingPackageStore store = _RecordingPackageStore();
      final PluginHostPackageBytesReader reader = PluginHostPackageBytesReader(
        store,
      );

      expect(await reader(''), isNull);
      expect(await reader('A' * 64), isNull);
      expect(await reader('a' * 63), isNull);
      expect(await reader('../../etc/passwd'), isNull);
      expect(store.reads, isEmpty);
    });

    test('不解析包内容：损坏字节原样返回，交给运行时重新校验', () async {
      final Uint8List garbage = Uint8List.fromList(
        utf8.encode('not a plugin zip'),
      );
      final String sha = 'd' * 64;
      final _RecordingPackageStore store = _RecordingPackageStore(
        <String, Uint8List>{sha: garbage},
      );
      final PluginHostPackageBytesReader reader = PluginHostPackageBytesReader(
        store,
      );

      expect(await reader(sha), equals(garbage));
    });
  });

  group('PluginMcpHttpGuard', () {
    test('公网 IPv4 通过并固定首个解析地址', () async {
      final PluginMcpHttpGuard guard = _guardFor(<InternetAddress>[
        InternetAddress(_publicIpv4),
        InternetAddress('203.0.113.10'),
      ]);
      final McpHttpAuthorization authorization = await guard.authorize(
        _httpRequest(),
      );
      expect(authorization.address.address, _publicIpv4);
    });

    test('公网 IPv6 通过并固定首个解析地址', () async {
      final PluginMcpHttpGuard guard = _guardFor(<InternetAddress>[
        InternetAddress(_publicIpv6),
      ]);
      final McpHttpAuthorization authorization = await guard.authorize(
        _httpRequest(),
      );
      expect(authorization.address.address, _publicIpv6);
    });

    test('拒绝 loopback / 私有 / 链路本地 / 组播 / 未指定 IPv4', () async {
      const List<String> denied = <String>[
        '127.0.0.1',
        '10.1.2.3',
        '172.16.0.1',
        '172.31.255.254',
        '192.168.1.1',
        '169.254.1.1',
        '224.0.0.1',
        '239.255.255.250',
        '0.0.0.0',
        '100.64.0.1',
        '240.0.0.1',
      ];
      for (final String address in denied) {
        final McpException error = await _expectDenied(
          () =>
              _guardFor(<InternetAddress>[InternetAddress(address)])
                  .authorize(_httpRequest()),
        );
        expect(error.code, McpIssueCode.networkDenied, reason: address);
      }
    });

    test('拒绝 loopback / ULA / 链路本地 / 组播 / 未指定 IPv6', () async {
      const List<String> denied = <String>[
        '::1',
        '::',
        'fc00::1',
        'fd12:3456:789a::1',
        'fe80::1',
        'ff02::1',
      ];
      for (final String address in denied) {
        final McpException error = await _expectDenied(
          () =>
              _guardFor(<InternetAddress>[InternetAddress(address)])
                  .authorize(_httpRequest()),
        );
        expect(error.code, McpIssueCode.networkDenied, reason: address);
      }
    });

    test('IPv4 映射地址按内嵌 IPv4 分类，不能绕过拒绝', () async {
      for (final String address in <String>[
        '::ffff:127.0.0.1',
        '::ffff:192.168.1.5',
      ]) {
        final McpException error = await _expectDenied(
          () =>
              _guardFor(<InternetAddress>[InternetAddress(address)])
                  .authorize(_httpRequest()),
        );
        expect(error.code, McpIssueCode.networkDenied, reason: address);
      }
      final McpHttpAuthorization authorization = await _guardFor(
        <InternetAddress>[InternetAddress('::ffff:$_publicIpv4')],
      ).authorize(_httpRequest());
      expect(authorization.address.rawAddress.sublist(12), <int>[
        for (final String part in _publicIpv4.split('.')) int.parse(part),
      ]);
    });

    test('混合结果里出现非公网地址也拒绝', () async {
      final McpException error = await _expectDenied(
        () => _guardFor(<InternetAddress>[
          InternetAddress(_publicIpv4),
          InternetAddress('10.0.0.5'),
        ]).authorize(_httpRequest()),
      );
      expect(error.code, McpIssueCode.networkDenied);
    });

    test('DNS 结果为空、解析抛错或被取消都拒绝', () async {
      for (final Future<List<InternetAddress>> Function(String) lookup
          in <Future<List<InternetAddress>> Function(String)>[
            (_) async => const <InternetAddress>[],
            (_) async => throw const SocketException('offline'),
            (_) => Completer<List<InternetAddress>>().future,
          ]) {
        final McpException error = await _expectDenied(
          () => PluginMcpHttpGuard(
            lookup: lookup,
            timeout: const Duration(milliseconds: 20),
          ).authorize(_httpRequest()),
        );
        expect(error.code, McpIssueCode.networkDenied);
      }
    });

    test('非 HTTP(S) 或没有主机名的请求直接拒绝', () async {
      for (final String url in <String>[
        'file:///etc/passwd',
        'https:///mcp',
        'ftp://plugins.example.test/mcp',
      ]) {
        final McpException error = await _expectDenied(
          () =>
              _guardFor(<InternetAddress>[InternetAddress(_publicIpv4)])
                  .authorize(_httpRequest(url)),
        );
        expect(error.code, McpIssueCode.networkDenied);
      }
    });

    test('拒绝信息无正文：不包含主机名或异常文本', () async {
      final McpException error = await _expectDenied(
        () =>
            _guardFor(<InternetAddress>[InternetAddress('127.0.0.1')])
                .authorize(_httpRequest()),
      );
      expect(error.message.contains('example.test'), isFalse);
      expect(error.message.contains('127.0.0.1'), isFalse);
      expect(error.toString().contains('example.test'), isFalse);
    });
  });

  group('buildPluginActivationPolicy', () {
    test('精确授予六个 Host scope 与 mcp，且不授予进程权限', () {
      final PluginActivationPolicy policy = buildPluginActivationPolicy();
      expect(
        policy.grantedScopes,
        equals(<String>{
          'host.service',
          'agent.tool',
          'agent.systemPrompt',
          'agent.sessionProjection',
          'agent.event',
          'agent.command',
          'mcp',
        }),
      );
      expect(policy.grantedScopes.contains('process.spawn'), isFalse);
      expect(policy.allowedProcesses, isEmpty);
      expect(policy.reservedToolNames, isEmpty);
    });
  });

  group('createPluginActivationService', () {
    test('组装后能激活真实 dart 包与 declarative MCP 包并暴露工具箱', () async {
      final _Fixture dartFixture = _dartBundleFixture();
      final _Fixture mcpFixture = _mcpBundleFixture();
      final List<_Fixture> fixtures = <_Fixture>[dartFixture, mcpFixture];
      final PluginManager manager = await _installAll(fixtures);
      final _FakeMcpTransport transport = _FakeMcpTransport();
      var changed = 0;
      final PluginActivationService service = createPluginActivationService(
        manager: manager,
        packages: _packagesFor(fixtures),
        platform: 'android',
        trustedHostExtensions: <String, PluginHostExtension>{
          _hostExtensionKey(
            'jingyu.activation.demo',
            'jingyu.activation.demo.agent',
            'main.dart',
          ): PluginHostExtension(
            apply: (context, config) {
              context.registerTool('demo_tool', (input) {
                return <String, Object?>{'ok': true};
              });
            },
          ),
        },
        onChanged: (_) => changed++,
        mcpTransportFactory: (_) async => transport,
      );
      addTearDown(service.dispose);

      await service.activateAll();

      final PluginActivationSnapshot snapshot = service.snapshot;
      expect(snapshot.failedBundleCount, 0);
      expect(snapshot.activeBundleCount, 2);
      expect(snapshot.toolCount, 2);
      expect(service.tools.map((tool) => tool.name).toSet(), <String>{
        'demo_tool',
        'mcp__demo__echo',
      });
      expect(changed, greaterThan(0));
      expect(transport.requests, contains('initialize'));
      expect(transport.requests, contains('tools/list'));

      final PluginAgentToolCallResult result = await service.callTool(
        'mcp__demo__echo',
        <String, Object?>{'text': '你好'},
      );
      expect(result.ok, isTrue);
      expect(transport.calls, hasLength(1));

      await service.deactivateAll();
      expect(service.snapshot.activeBundleCount, 0);
      expect(service.tools, isEmpty);
    });

    test('损坏的包字节按 sha256Mismatch 失败，不抛出未受控异常', () async {
      final _Fixture fixture = _dartBundleFixture();
      final PluginManager manager = await _installAll(<_Fixture>[fixture]);
      final _RecordingPackageStore store = _RecordingPackageStore(
        <String, Uint8List>{
          fixture.built.sha256Hex: Uint8List.fromList(
            utf8.encode('definitely not a zip'),
          ),
        },
      );
      final PluginActivationService service = createPluginActivationService(
        manager: manager,
        packages: store,
        platform: 'android',
        mcpTransportFactory: (_) async => _FakeMcpTransport(),
      );
      addTearDown(service.dispose);

      await service.activateAll();

      final PluginBundleActivationStatus bundle =
          service.snapshot.bundles.single;
      expect(bundle.state, PluginActivationState.failed);
      expect(bundle.issue?.code, PluginActivationIssueCode.sha256Mismatch);
      expect(service.snapshot.failedBundleCount, 1);
      expect(service.tools, isEmpty);
    });

    test('MCP stdio 在默认策略下被拒绝（declarative 包不会启动进程）', () async {
      final _Fixture fixture = _mcpBundleFixture(
        bundleId: 'jingyu.activation.stdio',
        pluginId: 'jingyu.activation.stdio.server',
        serverType: 'stdio',
        permissions: const <String>['mcp', 'process.spawn'],
      );
      final PluginManager manager = await _installAll(<_Fixture>[fixture]);
      var transportCalls = 0;
      final PluginActivationService service = createPluginActivationService(
        manager: manager,
        packages: _packagesFor(<_Fixture>[fixture]),
        platform: 'android',
        mcpTransportFactory: (_) async {
          transportCalls++;
          return _FakeMcpTransport();
        },
      );
      addTearDown(service.dispose);

      await service.activateAll();

      final PluginBundleActivationStatus bundle =
          service.snapshot.bundles.single;
      expect(bundle.state, PluginActivationState.failed);
      expect(
        bundle.issue?.code,
        anyOf(
          PluginActivationIssueCode.mcpPermissionDenied,
          PluginActivationIssueCode.mcpProcessDenied,
        ),
      );
      expect(transportCalls, 0);
      expect(service.tools, isEmpty);
    });
  });
}
