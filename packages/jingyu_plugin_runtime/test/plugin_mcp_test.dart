import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/src/plugin_loader.dart';
import 'package:jingyu_plugin_runtime/src/plugin_mcp.dart';
import 'package:test/test.dart';

LoadedPluginEntry _entry({
  PluginRuntime runtime = PluginRuntime.declarative,
  Set<String> permissions = const <String>{'mcp'},
  String network = 'host-gateway',
  String? entry = 'mcp.json',
}) {
  return LoadedPluginEntry(
    id: 'com.example.mcp',
    runtime: runtime,
    entry: entry,
    permissions: permissions,
    network: network,
  );
}

Map<String, List<int>> _files(Object? value) => <String, List<int>>{
  'mcp.json': utf8.encode(jsonEncode(value)),
};

Map<String, Object?> _stdioJson({
  String? command,
  String? workingDirectory,
  List<String> arguments = const <String>['server.dart'],
  Map<String, String> environment = const <String, String>{},
}) => <String, Object?>{
  'type': 'stdio',
  'command': command ?? Platform.resolvedExecutable,
  'args': arguments,
  'env': environment,
  'workingDirectory': workingDirectory ?? Directory.current.path,
};

Map<String, Object?> _httpJson([String url = 'http://127.0.0.1:8080/mcp']) =>
    <String, Object?>{'type': 'streamable-http', 'url': url};

List<McpServerConfig> _parse(Object? json, {LoadedPluginEntry? entry}) =>
    parseDeclarativeMcpConfig(entry: entry ?? _entry(), files: _files(json));

McpServerConfig _stdioConfig({
  String name = 'local',
  String? executable,
  String? workingDirectory,
  List<String> arguments = const <String>['server.dart'],
  Map<String, String> environment = const <String, String>{},
}) => McpServerConfig.fromJson(name, <String, Object?>{
  'type': 'stdio',
  'command': executable ?? Platform.resolvedExecutable,
  'args': arguments,
  'env': environment,
  'workingDirectory': workingDirectory ?? Directory.current.path,
});

McpServerConfig _httpConfig({
  String name = 'remote',
  String url = 'http://127.0.0.1:8080/mcp',
}) => McpServerConfig.fromJson(name, _httpJson(url));

McpSecurityPolicy _httpPolicy() =>
    const McpSecurityPolicy(grantedPermissions: <String>{'mcp'});

McpSecurityPolicy _stdioPolicy({
  String? executable,
  String? workingDirectory,
  List<String> arguments = const <String>['server.dart'],
  Map<String, String> environment = const <String, String>{},
}) => McpSecurityPolicy(
  grantedPermissions: const <String>{'mcp', 'process.spawn'},
  allowedProcesses: <McpAllowedProcess>[
    McpAllowedProcess(
      executable: executable ?? Platform.resolvedExecutable,
      workingDirectory: workingDirectory ?? Directory.current.path,
      arguments: arguments,
      environment: environment,
    ),
  ],
);

final class _Request {
  const _Request(this.method, this.params);

  final String method;
  final Map<String, Object?> params;
}

final class _FakeTransport implements McpTransport {
  Future<Map<String, Object?>> Function(
    String method,
    Map<String, Object?> params,
  )?
  onRequest;
  Future<void> Function()? onClose;
  final List<_Request> requests = <_Request>[];
  final List<_Request> notifications = <_Request>[];
  final List<String> events = <String>[];
  int closeCalls = 0;

  @override
  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    requests.add(_Request(method, params));
    events.add('request:$method');
    final handler = onRequest;
    if (handler != null) return handler(method, params);
    if (method == 'initialize') {
      return <String, Object?>{
        'protocolVersion': mcpProtocolVersion,
        'serverInfo': <String, Object?>{'name': 'untrusted', 'version': '0'},
        'capabilities': <String, Object?>{'tools': <String, Object?>{}},
      };
    }
    throw StateError('Unexpected request: $method');
  }

  @override
  Future<void> notify(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    notifications.add(_Request(method, params));
    events.add('notification:$method');
  }

  @override
  Future<void> close() async {
    closeCalls++;
    events.add('close');
    final handler = onClose;
    if (handler != null) await handler();
  }
}

Future<McpClient> _connect(
  _FakeTransport transport, {
  McpClientLimits limits = const McpClientLimits(),
}) => McpClient.connect(
  entry: _entry(),
  config: _httpConfig(),
  policy: _httpPolicy(),
  transportFactory: (_) async => transport,
  limits: limits,
);

Map<String, Object?> _toolResult(
  List<Map<String, Object?>> tools, {
  String? nextCursor,
}) => <String, Object?>{'tools': tools, 'nextCursor': ?nextCursor};

Map<String, Object?> _tool(String name) => <String, Object?>{
  'name': name,
  'description': 'Untrusted description',
  'inputSchema': <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{},
  },
};

Matcher _mcpError(McpIssueCode code) =>
    isA<McpException>().having((error) => error.code, 'code', code);

void main() {
  group('strict declarative MCP config', () {
    test('parses bounded stdio and streamable HTTP server configs', () {
      final configs = _parse(<String, Object?>{
        'mcpServers': <String, Object?>{
          'local': _stdioJson(
            arguments: const <String>['server.dart', '--readonly'],
            environment: const <String, String>{'MODE': 'readonly'},
          ),
          'remote': _httpJson('https://example.com/mcp?tenant=public'),
        },
      });

      expect(configs, hasLength(2));
      final local = configs[0] as McpStdioConfig;
      expect(local.name, 'local');
      expect(local.kind, McpTransportKind.stdio);
      expect(local.executable, Platform.resolvedExecutable);
      expect(local.workingDirectory, Directory.current.path);
      expect(local.arguments, <String>['server.dart', '--readonly']);
      expect(local.environment, <String, String>{'MODE': 'readonly'});
      expect(() => local.arguments.add('unexpected'), throwsUnsupportedError);
      final remote = configs[1] as McpHttpConfig;
      expect(remote.kind, McpTransportKind.streamableHttp);
      expect(remote.uri.scheme, 'https');
      expect(remote.uri.query, 'tenant=public');
    });

    test('rejects non-declarative entries and missing entry files', () {
      expect(
        () => parseDeclarativeMcpConfig(
          entry: _entry(runtime: PluginRuntime.webview),
          files: _files(<String, Object?>{'mcpServers': <String, Object?>{}}),
        ),
        throwsA(_mcpError(McpIssueCode.invalidConfig)),
      );
      expect(
        () => parseDeclarativeMcpConfig(
          entry: _entry(),
          files: const <String, List<int>>{},
        ),
        throwsA(_mcpError(McpIssueCode.invalidConfig)),
      );
    });

    test('rejects unknown fields, transports, names, and empty config', () {
      final invalid = <Object?>[
        <String, Object?>{},
        <String, Object?>{'mcpServers': <String, Object?>{}},
        <String, Object?>{
          'mcpServers': <String, Object?>{'local': _stdioJson()},
          'unexpected': true,
        },
        <String, Object?>{
          'mcpServers': <String, Object?>{
            'local': <String, Object?>{
              'type': 'sse',
              'url': 'http://localhost',
            },
          },
        },
        <String, Object?>{
          'mcpServers': <String, Object?>{'bad__name': _stdioJson()},
        },
        <String, Object?>{
          'mcpServers': <String, Object?>{
            'local': <String, Object?>{..._stdioJson(), 'unexpected': true},
          },
        },
      ];

      for (final json in invalid) {
        expect(
          () => _parse(json),
          throwsA(_mcpError(McpIssueCode.invalidConfig)),
          reason: 'Expected strict rejection for $json',
        );
      }
    });

    test('rejects malformed JSON without echoing sensitive content', () {
      const secret = 'sensitive-config-value';
      final entry = _entry();
      Object? error;
      try {
        parseDeclarativeMcpConfig(
          entry: entry,
          files: <String, List<int>>{
            'mcp.json': utf8.encode('{"mcpServers":"$secret"}'),
          },
        );
      } on Object catch (caught) {
        error = caught;
      }
      expect(error, isA<McpException>());
      expect(error.toString(), isNot(contains(secret)));
    });

    test('rejects HTTP credentials, fragments, and non-HTTP schemes', () {
      for (final url in <String>[
        'file:///tmp/server',
        'http://user:password@example.com/mcp',
        'http://example.com/mcp#fragment',
        '/relative',
      ]) {
        expect(
          () => _httpConfig(url: url),
          throwsA(_mcpError(McpIssueCode.invalidConfig)),
        );
      }
    });

    test('enforces config byte and JSON nesting bounds', () {
      expect(
        () => parseDeclarativeMcpConfig(
          entry: _entry(),
          files: <String, List<int>>{
            'mcp.json': List<int>.filled(65 * 1024, 0x20),
          },
        ),
        throwsA(_mcpError(McpIssueCode.invalidConfig)),
      );
      Object? deep = 'sensitive-deep-value';
      for (var depth = 0; depth < 40; depth++) {
        deep = <String, Object?>{'nested': deep};
      }
      final nested = <String, Object?>{
        'mcpServers': <String, Object?>{
          'remote': <String, Object?>{
            'type': 'streamable-http',
            'url': 'http://127.0.0.1/mcp',
            'unexpected': deep,
          },
        },
      };
      Object? error;
      try {
        _parse(nested);
      } on Object catch (caught) {
        error = caught;
      }
      expect(error, isA<McpException>());
      expect((error! as McpException).code, McpIssueCode.tooLarge);
      expect(error.toString(), isNot(contains('sensitive-deep-value')));
    });
  });

  group('MCP security policy', () {
    test('default policy denies both HTTP and process configs', () {
      const policy = McpSecurityPolicy();
      expect(
        () => policy.authorize(_entry(), _httpConfig()),
        throwsA(_mcpError(McpIssueCode.permissionDenied)),
      );
      expect(
        () => policy.authorize(
          _entry(
            permissions: const <String>{'mcp', 'process.spawn'},
            network: 'deny',
          ),
          _stdioConfig(),
        ),
        throwsA(_mcpError(McpIssueCode.permissionDenied)),
      );
    });

    test('requires declared and granted mcp permission', () {
      const policy = McpSecurityPolicy(grantedPermissions: <String>{'mcp'});
      expect(
        () => policy.authorize(
          _entry(permissions: const <String>{}),
          _httpConfig(),
        ),
        throwsA(_mcpError(McpIssueCode.permissionDenied)),
      );
      expect(
        () => const McpSecurityPolicy().authorize(_entry(), _httpConfig()),
        throwsA(_mcpError(McpIssueCode.permissionDenied)),
      );
    });

    test('HTTP requires host-gateway even with mcp permission', () {
      expect(
        () => _httpPolicy().authorize(_entry(network: 'deny'), _httpConfig()),
        throwsA(_mcpError(McpIssueCode.networkDenied)),
      );
      expect(
        () => _httpPolicy().authorize(_entry(), _httpConfig()),
        returnsNormally,
      );
    });

    test('stdio requires exact approved executable, args, and environment', () {
      final entry = _entry(
        permissions: const <String>{'mcp', 'process.spawn'},
        network: 'deny',
      );
      final policy = _stdioPolicy(
        arguments: const <String>['safe.dart'],
        environment: const <String, String>{'MODE': 'safe'},
      );
      expect(
        () => policy.authorize(
          entry,
          _stdioConfig(
            arguments: const <String>['safe.dart'],
            environment: const <String, String>{'MODE': 'safe'},
          ),
        ),
        returnsNormally,
      );
      for (final config in <McpServerConfig>[
        _stdioConfig(arguments: const <String>['attacker.dart']),
        _stdioConfig(
          arguments: const <String>['safe.dart'],
          environment: const <String, String>{'MODE': 'unsafe'},
        ),
        _stdioConfig(
          executable: '${Platform.resolvedExecutable}.other',
          arguments: const <String>['safe.dart'],
          environment: const <String, String>{'MODE': 'safe'},
        ),
      ]) {
        expect(
          () => policy.authorize(entry, config),
          throwsA(_mcpError(McpIssueCode.processDenied)),
        );
      }
    });

    test('stdio requires declared and granted high-risk process scope', () {
      final config = _stdioConfig();
      final policy = _stdioPolicy();
      expect(
        () => policy.authorize(
          _entry(permissions: const <String>{'mcp'}, network: 'deny'),
          config,
        ),
        throwsA(_mcpError(McpIssueCode.permissionDenied)),
      );
      expect(
        () =>
            McpSecurityPolicy(
              grantedPermissions: const <String>{'mcp'},
              allowedProcesses: <McpAllowedProcess>[
                McpAllowedProcess(
                  executable: Platform.resolvedExecutable,
                  workingDirectory: Directory.current.path,
                  arguments: const <String>['server.dart'],
                ),
              ],
            ).authorize(
              _entry(
                permissions: const <String>{'mcp', 'process.spawn'},
                network: 'deny',
              ),
              config,
            ),
        throwsA(_mcpError(McpIssueCode.permissionDenied)),
      );
    });
    test('stdio rejects relative and batch-file executable paths', () {
      for (final executable in <String>[
        'dart',
        '${Platform.resolvedExecutable}.bat',
        '${Platform.resolvedExecutable}.cmd',
      ]) {
        expect(
          () => McpServerConfig.fromJson('local', <String, Object?>{
            'type': 'stdio',
            'command': executable,
            'args': const <String>[],
            'env': const <String, String>{},
            'workingDirectory': Directory.current.path,
          }),
          throwsA(_mcpError(McpIssueCode.invalidConfig)),
        );
      }
    });

    test('stdio policy binds the exact absolute working directory', () {
      final entry = _entry(
        permissions: const <String>{'mcp', 'process.spawn'},
        network: 'deny',
      );
      McpServerConfig config(String workingDirectory) =>
          McpServerConfig.fromJson('local', <String, Object?>{
            'type': 'stdio',
            'command': Platform.resolvedExecutable,
            'args': const <String>['server.dart'],
            'env': const <String, String>{},
            'workingDirectory': workingDirectory,
          });
      final policy = McpSecurityPolicy(
        grantedPermissions: const <String>{'mcp', 'process.spawn'},
        allowedProcesses: <McpAllowedProcess>[
          McpAllowedProcess(
            executable: Platform.resolvedExecutable,
            arguments: const <String>['server.dart'],
            workingDirectory: Directory.current.path,
          ),
        ],
      );
      expect(
        () => policy.authorize(entry, config(Directory.current.path)),
        returnsNormally,
      );
      expect(
        () => policy.authorize(entry, config(Directory.current.parent.path)),
        throwsA(_mcpError(McpIssueCode.processDenied)),
      );
    });
  });

  group('MCP client', () {
    test('initializes protocol 2025-06-18 then sends initialized', () async {
      final transport = _FakeTransport();
      final client = await _connect(transport);
      addTearDown(client.close);

      expect(transport.requests.single.method, 'initialize');
      expect(transport.requests.single.params, <String, Object?>{
        'protocolVersion': '2025-06-18',
        'capabilities': <String, Object?>{},
        'clientInfo': <String, Object?>{
          'name': 'jingyu-plugin-runtime',
          'version': '0.1.0',
        },
      });
      expect(
        transport.notifications.single.method,
        'notifications/initialized',
      );
      expect(transport.notifications.single.params, isEmpty);
      expect(transport.events, <String>[
        'request:initialize',
        'notification:notifications/initialized',
      ]);
    });

    test('rejects protocol mismatch and closes transport', () async {
      final transport = _FakeTransport()
        ..onRequest = (_, _) async => <String, Object?>{
          'protocolVersion': '2024-11-05',
          'serverInfo': <String, Object?>{'name': 'untrusted', 'version': '0'},
          'capabilities': <String, Object?>{'tools': <String, Object?>{}},
        };
      await expectLater(
        _connect(transport),
        throwsA(_mcpError(McpIssueCode.malformedResponse)),
      );
      expect(transport.closeCalls, 1);
    });

    test('rejects missing serverInfo and non-string instructions', () async {
      final responses = <Map<String, Object?>>[
        <String, Object?>{
          'protocolVersion': mcpProtocolVersion,
          'capabilities': <String, Object?>{'tools': <String, Object?>{}},
        },
        <String, Object?>{
          'protocolVersion': mcpProtocolVersion,
          'capabilities': <String, Object?>{'tools': <String, Object?>{}},
          'serverInfo': <String, Object?>{'name': 'untrusted', 'version': '0'},
          'instructions': <Object?>[],
        },
      ];
      for (final response in responses) {
        final transport = _FakeTransport()
          ..onRequest = (_, _) async => response;
        await expectLater(
          _connect(transport),
          throwsA(_mcpError(McpIssueCode.malformedResponse)),
        );
        expect(transport.closeCalls, 1);
      }
    });

    test(
      'absent tools capability returns no tools without a list request',
      () async {
        var listCalls = 0;
        final transport = _FakeTransport()
          ..onRequest = (method, _) async {
            if (method == 'initialize') {
              return <String, Object?>{
                'protocolVersion': mcpProtocolVersion,
                'serverInfo': <String, Object?>{
                  'name': 'untrusted',
                  'version': '0',
                },
                'capabilities': <String, Object?>{},
              };
            }
            listCalls++;
            return _toolResult(<Map<String, Object?>>[_tool('unexpected')]);
          };
        final client = await _connect(transport);
        addTearDown(client.close);

        expect(await client.listTools(), isEmpty);
        expect(listCalls, 0);
        await expectLater(
          client.callTool('unexpected', const <String, Object?>{}),
          throwsA(_mcpError(McpIssueCode.unknownTool)),
        );
        expect(transport.requests.map((request) => request.method), <String>[
          'initialize',
        ]);
      },
    );

    test('times out a hung factory and closes its late transport', () async {
      final lateTransport = _FakeTransport();
      final closed = Completer<void>();
      lateTransport.onClose = () async {
        if (!closed.isCompleted) closed.complete();
      };
      final factoryResult = Completer<McpTransport>();
      final connecting = McpClient.connect(
        entry: _entry(),
        config: _httpConfig(),
        policy: _httpPolicy(),
        transportFactory: (_) => factoryResult.future,
        limits: const McpClientLimits(
          requestTimeout: Duration(milliseconds: 30),
        ),
      );
      await expectLater(
        connecting.timeout(const Duration(milliseconds: 500)),
        throwsA(_mcpError(McpIssueCode.timeout)),
      );
      expect(lateTransport.closeCalls, 0);
      factoryResult.complete(lateTransport);
      await closed.future.timeout(const Duration(milliseconds: 500));
      expect(lateTransport.closeCalls, 1);
    });

    test(
      'does not spawn transport when exact argument policy rejects',
      () async {
        var factoryCalls = 0;
        await expectLater(
          McpClient.connect(
            entry: _entry(
              permissions: const <String>{'mcp', 'process.spawn'},
              network: 'deny',
            ),
            config: _stdioConfig(arguments: const <String>['unapproved.dart']),
            policy: _stdioPolicy(arguments: const <String>['approved.dart']),
            transportFactory: (_) async {
              factoryCalls++;
              return _FakeTransport();
            },
          ),
          throwsA(_mcpError(McpIssueCode.processDenied)),
        );
        expect(factoryCalls, 0);
      },
    );

    test('lists all tool pages and derives canonical mcp names', () async {
      final transport = _FakeTransport();
      transport.onRequest = (method, params) async {
        if (method == 'initialize') {
          return <String, Object?>{
            'protocolVersion': mcpProtocolVersion,
            'serverInfo': <String, Object?>{
              'name': 'untrusted',
              'version': '0',
            },
            'capabilities': <String, Object?>{'tools': <String, Object?>{}},
          };
        }
        if (method == 'tools/list' && !params.containsKey('cursor')) {
          return _toolResult(<Map<String, Object?>>[
            _tool('echo'),
          ], nextCursor: 'page-2');
        }
        if (method == 'tools/list' && params['cursor'] == 'page-2') {
          return _toolResult(<Map<String, Object?>>[_tool('sum')]);
        }
        throw StateError('Unexpected $method');
      };
      final client = await _connect(transport);
      addTearDown(client.close);

      final tools = await client.listTools();
      expect(tools.map((tool) => tool.qualifiedName), <String>[
        'mcp__remote__echo',
        'mcp__remote__sum',
      ]);
      expect(tools.first.serverName, 'remote');
      expect(tools.first.name, 'echo');
      expect(tools.first.inputSchema['type'], 'object');
      expect(() => tools.first.inputSchema['x'] = true, throwsUnsupportedError);
      expect(transport.requests.map((request) => request.method), <String>[
        'initialize',
        'tools/list',
        'tools/list',
      ]);
    });

    test('rejects duplicate tools and repeated pagination cursors', () async {
      for (final repeatedCursor in <bool>[false, true]) {
        final transport = _FakeTransport();
        var calls = 0;
        transport.onRequest = (method, params) async {
          if (method == 'initialize') {
            return <String, Object?>{
              'protocolVersion': mcpProtocolVersion,
              'serverInfo': <String, Object?>{
                'name': 'untrusted',
                'version': '0',
              },
              'capabilities': <String, Object?>{'tools': <String, Object?>{}},
            };
          }
          if (method == 'tools/list') {
            calls++;
            return _toolResult(
              <Map<String, Object?>>[
                _tool(repeatedCursor ? 'tool-$calls' : 'echo'),
              ],
              nextCursor: repeatedCursor
                  ? 'same'
                  : calls == 1
                  ? 'next'
                  : null,
            );
          }
          throw StateError('Unexpected $method');
        };
        final client = await _connect(transport);
        addTearDown(client.close);
        await expectLater(
          client.listTools(),
          throwsA(_mcpError(McpIssueCode.malformedResponse)),
        );
      }
    });

    test('rejects unsafe tool names and enforces tool count bound', () async {
      final transport = _FakeTransport();
      transport.onRequest = (method, _) async {
        if (method == 'initialize') {
          return <String, Object?>{
            'protocolVersion': mcpProtocolVersion,
            'serverInfo': <String, Object?>{
              'name': 'untrusted',
              'version': '0',
            },
            'capabilities': <String, Object?>{'tools': <String, Object?>{}},
          };
        }
        return _toolResult(<Map<String, Object?>>[
          _tool('bad/name'),
          _tool('other'),
        ]);
      };
      final client = await _connect(
        transport,
        limits: const McpClientLimits(maxTools: 1),
      );
      addTearDown(client.close);
      await expectLater(
        client.listTools(),
        throwsA(_mcpError(McpIssueCode.malformedResponse)),
      );

      transport.onRequest = (method, _) async {
        if (method == 'initialize') {
          return <String, Object?>{
            'protocolVersion': mcpProtocolVersion,
            'serverInfo': <String, Object?>{
              'name': 'untrusted',
              'version': '0',
            },
            'capabilities': <String, Object?>{'tools': <String, Object?>{}},
          };
        }
        return _toolResult(<Map<String, Object?>>[_tool('one'), _tool('two')]);
      };
      final bounded = await McpClient.connect(
        entry: _entry(),
        config: _httpConfig(name: 'bounded'),
        policy: _httpPolicy(),
        transportFactory: (_) async => transport,
        limits: const McpClientLimits(maxTools: 1),
      );
      addTearDown(bounded.close);
      await expectLater(
        bounded.listTools(),
        throwsA(_mcpError(McpIssueCode.limitExceeded)),
      );
    });

    test('calls a tool with arguments and returns its JSON object', () async {
      final transport = _FakeTransport();
      final client = await _connect(transport);
      addTearDown(client.close);
      transport.onRequest = (method, params) async {
        if (method == 'tools/call') {
          return <String, Object?>{
            'content': <Object?>[
              <String, Object?>{'type': 'text', 'text': 'ok'},
            ],
            'isError': false,
          };
        }
        throw StateError('Unexpected $method');
      };

      final result = await client.callTool('echo', <String, Object?>{
        'value': 1,
      });
      expect(transport.requests.last.method, 'tools/call');
      expect(transport.requests.last.params, <String, Object?>{
        'name': 'echo',
        'arguments': <String, Object?>{'value': 1},
      });
      expect(result['isError'], false);
      expect(
        () => (result['content']! as List<Object?>).add(null),
        throwsUnsupportedError,
      );
    });

    test('times out hung operations and bounds close', () async {
      final transport = _FakeTransport();
      transport.onRequest = (method, _) {
        if (method == 'initialize') {
          return Future<Map<String, Object?>>.value(<String, Object?>{
            'protocolVersion': mcpProtocolVersion,
            'serverInfo': <String, Object?>{
              'name': 'untrusted',
              'version': '0',
            },
            'capabilities': <String, Object?>{'tools': <String, Object?>{}},
          });
        }
        return Completer<Map<String, Object?>>().future;
      };
      final client = await _connect(
        transport,
        limits: const McpClientLimits(
          requestTimeout: Duration(milliseconds: 20),
        ),
      );
      await expectLater(
        client.listTools(),
        throwsA(_mcpError(McpIssueCode.timeout)),
      );
      transport.onClose = () => Completer<void>().future;
      await expectLater(
        client.close().timeout(const Duration(seconds: 1)),
        throwsA(_mcpError(McpIssueCode.timeout)),
      );
      await expectLater(
        client.callTool('echo', const <String, Object?>{}),
        throwsA(_mcpError(McpIssueCode.closed)),
      );
    });
  });

  group('MCP tool registry', () {
    test(
      'registers and dispatches canonical tools to their owning server',
      () async {
        final first = _FakeTransport();
        final second = _FakeTransport();
        final configs = <McpServerConfig>[
          _httpConfig(name: 'first'),
          _httpConfig(name: 'second'),
        ];
        for (final transport in <_FakeTransport>[first, second]) {
          transport.onRequest = (method, params) async {
            if (method == 'initialize') {
              return <String, Object?>{
                'protocolVersion': mcpProtocolVersion,
                'serverInfo': <String, Object?>{
                  'name': 'untrusted',
                  'version': '0',
                },
                'capabilities': <String, Object?>{'tools': <String, Object?>{}},
              };
            }
            if (method == 'tools/list') {
              return _toolResult(<Map<String, Object?>>[
                _tool(transport == first ? 'echo' : 'sum'),
              ]);
            }
            if (method == 'tools/call') {
              return <String, Object?>{
                'content': <Object?>[],
                'owner': params['name'],
              };
            }
            throw StateError('Unexpected $method');
          };
        }
        final registry = await McpToolRegistry.connect(
          entry: _entry(),
          configs: configs,
          policy: _httpPolicy(),
          transportFactory: (config) async =>
              config.name == 'first' ? first : second,
        );
        addTearDown(registry.close);

        expect(registry.tools.map((tool) => tool.qualifiedName), <String>[
          'mcp__first__echo',
          'mcp__second__sum',
        ]);
        final result = await registry.call(
          'mcp__second__sum',
          <String, Object?>{'a': 1, 'b': 2},
        );
        expect(result['owner'], 'sum');
        expect(second.requests.last.params['arguments'], <String, Object?>{
          'a': 1,
          'b': 2,
        });
        expect(
          first.requests.where((request) => request.method == 'tools/call'),
          isEmpty,
        );
      },
    );

    test(
      'rejects reserved-name and cross-server conflicts and cleans up',
      () async {
        final first = _FakeTransport()
          ..onRequest = (method, _) async {
            if (method == 'initialize') {
              return <String, Object?>{
                'protocolVersion': mcpProtocolVersion,
                'serverInfo': <String, Object?>{
                  'name': 'untrusted',
                  'version': '0',
                },
                'capabilities': <String, Object?>{'tools': <String, Object?>{}},
              };
            }
            return _toolResult(<Map<String, Object?>>[_tool('echo')]);
          };
        await expectLater(
          McpToolRegistry.connect(
            entry: _entry(),
            configs: <McpServerConfig>[_httpConfig(name: 'first')],
            policy: _httpPolicy(),
            transportFactory: (_) async => first,
            reservedToolNames: const <String>{'mcp__first__echo'},
          ),
          throwsA(_mcpError(McpIssueCode.conflict)),
        );
        expect(first.closeCalls, 1);

        final second = _FakeTransport();
        await expectLater(
          McpToolRegistry.connect(
            entry: _entry(),
            configs: <McpServerConfig>[
              _httpConfig(name: 'same'),
              _httpConfig(name: 'SAME'),
            ],
            policy: _httpPolicy(),
            transportFactory: (_) async => second,
          ),
          throwsA(_mcpError(McpIssueCode.conflict)),
        );
        expect(second.closeCalls, 0);
      },
    );

    test('rechecks live grants before every registry tool call', () async {
      final grants = <String>{'mcp'};
      final transport = _FakeTransport()
        ..onRequest = (method, _) async {
          if (method == 'initialize') {
            return <String, Object?>{
              'protocolVersion': mcpProtocolVersion,
              'serverInfo': <String, Object?>{
                'name': 'untrusted',
                'version': '0',
              },
              'capabilities': <String, Object?>{'tools': <String, Object?>{}},
            };
          }
          if (method == 'tools/list') {
            return _toolResult(<Map<String, Object?>>[_tool('echo')]);
          }
          if (method == 'tools/call') {
            return <String, Object?>{'content': <Object?>[]};
          }
          throw StateError('Unexpected $method');
        };
      final registry = await McpToolRegistry.connect(
        entry: _entry(),
        configs: <McpServerConfig>[_httpConfig(name: 'first')],
        policy: McpSecurityPolicy(grantedPermissions: grants),
        transportFactory: (_) async => transport,
      );
      addTearDown(registry.close);
      final requestsBeforeRevocation = transport.requests.length;

      grants.clear();

      await expectLater(
        registry.call('mcp__first__echo', const <String, Object?>{}),
        throwsA(_mcpError(McpIssueCode.permissionDenied)),
      );
      expect(transport.requests, hasLength(requestsBeforeRevocation));
    });

    test(
      'rejects unknown tools and closes every client on cleanup failure',
      () async {
        final first = _FakeTransport();
        final second = _FakeTransport();
        for (final transport in <_FakeTransport>[first, second]) {
          transport.onRequest = (method, _) async {
            if (method == 'initialize') {
              return <String, Object?>{
                'protocolVersion': mcpProtocolVersion,
                'serverInfo': <String, Object?>{
                  'name': 'untrusted',
                  'version': '0',
                },
                'capabilities': <String, Object?>{'tools': <String, Object?>{}},
              };
            }
            if (method == 'tools/list') {
              return _toolResult(<Map<String, Object?>>[]);
            }
            throw StateError('Unexpected $method');
          };
        }
        final registry = await McpToolRegistry.connect(
          entry: _entry(),
          configs: <McpServerConfig>[
            _httpConfig(name: 'first'),
            _httpConfig(name: 'second'),
          ],
          policy: _httpPolicy(),
          transportFactory: (config) async =>
              config.name == 'first' ? first : second,
        );
        await expectLater(
          registry.call('mcp__first__missing', const <String, Object?>{}),
          throwsA(_mcpError(McpIssueCode.unknownTool)),
        );
        first.onClose = () => throw StateError('sensitive close failure');
        await expectLater(
          registry.close(),
          throwsA(_mcpError(McpIssueCode.transport)),
        );
        expect(first.closeCalls, 1);
        expect(second.closeCalls, 1);
        expect(registry.tools, isEmpty);
      },
    );
  });
}
