import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/plugin_mcp_io.dart';
import 'package:jingyu_plugin_runtime/src/plugin_loader.dart';
import 'package:test/test.dart';

LoadedPluginEntry _entry({bool process = false}) => LoadedPluginEntry(
  id: 'com.example.mcp.io',
  runtime: PluginRuntime.declarative,
  entry: 'mcp.json',
  permissions: process
      ? const <String>{'mcp', 'process.spawn'}
      : const <String>{'mcp'},
  network: process ? 'deny' : 'host-gateway',
);

McpHttpConfig _httpConfig(HttpServer server) =>
    McpServerConfig.fromJson('remote', <String, Object?>{
          'type': 'streamable-http',
          'url': 'http://localhost:${server.port}/mcp',
        })
        as McpHttpConfig;

McpServerConfig _processConfig(
  String script, {
  Map<String, String> environment = const <String, String>{'MODE': 'expected'},
}) => McpServerConfig.fromJson('local', <String, Object?>{
  'type': 'stdio',
  'command': Platform.resolvedExecutable,
  'args': <String>[script],
  'env': environment,
  'workingDirectory': File(script).parent.path,
});

McpSecurityPolicy _processPolicy(
  String script, {
  Map<String, String> environment = const <String, String>{'MODE': 'expected'},
}) => McpSecurityPolicy(
  grantedPermissions: const <String>{'mcp', 'process.spawn'},
  allowedProcesses: <McpAllowedProcess>[
    McpAllowedProcess(
      executable: Platform.resolvedExecutable,
      workingDirectory: File(script).parent.path,
      arguments: <String>[script],
      environment: environment,
    ),
  ],
);

final class _GuardCall {
  const _GuardCall(this.method, this.uri);

  final String method;
  final Uri uri;
}

final class _LoopbackGuard implements McpHttpGuard {
  _LoopbackGuard(this.server);

  final HttpServer server;
  final List<_GuardCall> calls = <_GuardCall>[];
  Future<McpHttpAuthorization> Function(McpHttpRequest request)? onAuthorize;

  @override
  Future<McpHttpAuthorization> authorize(McpHttpRequest request) async {
    calls.add(_GuardCall(request.method, request.uri));
    final handler = onAuthorize;
    if (handler != null) return handler(request);
    if (request.uri.host != 'localhost' || request.uri.port != server.port) {
      throw const McpException(
        McpIssueCode.permissionDenied,
        'Loopback test guard denied request',
      );
    }
    return McpHttpAuthorization(address: InternetAddress.loopbackIPv4);
  }
}

Matcher _mcpError(McpIssueCode code) =>
    isA<McpException>().having((error) => error.code, 'code', code);

Future<Map<String, Object?>> _readJson(HttpRequest request) async {
  final bytes = await request.fold<BytesBuilder>(
    BytesBuilder(copy: false),
    (builder, chunk) => builder..add(chunk),
  );
  final decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
  return (decoded as Map).cast<String, Object?>();
}

Future<void> _jsonResponse(
  HttpRequest request,
  Map<String, Object?> body, {
  String? sessionId,
}) async {
  final response = request.response;
  response.headers.contentType = ContentType.json;
  if (sessionId != null) {
    response.headers.set('Mcp-Session-Id', sessionId);
  }
  response.write(jsonEncode(body));
  await response.close();
}

Future<String> _writeServer(Directory temp) async {
  final file = File('${temp.path}${Platform.pathSeparator}mcp_server.dart');
  await file.writeAsString(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

void main() {
  final behavior = Platform.environment['MCP_TEST_BEHAVIOR'] ?? 'normal';
  if (behavior == 'stderr') {
    stderr.write('sensitive-stderr-${'x' * 1024}');
  }
  stdin.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
    final request = (jsonDecode(line) as Map).cast<String, Object?>();
    final method = request['method'];
    final id = request['id'];
    if (method == 'notifications/initialized') return;
    if (behavior == 'hang') return;
    Object? result;
    if (method == 'initialize') {
      if (behavior == 'oversize') {
        result = <String, Object?>{
          'protocolVersion': '2025-06-18',
          'capabilities': <String, Object?>{},
          'padding': 'x' * 4096,
        };
      } else {
        result = <String, Object?>{
          'protocolVersion': '2025-06-18',
          'capabilities': <String, Object?>{'tools': <String, Object?>{}},
          'serverInfo': <String, Object?>{'name': 'untrusted', 'version': '0'},
        };
      }
    } else if (method == 'tools/list') {
      final params = (request['params'] as Map).cast<String, Object?>();
      if (params['cursor'] == null) {
        result = <String, Object?>{
          'tools': <Object?>[
            <String, Object?>{
              'name': 'echo',
              'inputSchema': <String, Object?>{'type': 'object'},
            },
          ],
          'nextCursor': 'next',
        };
      } else {
        result = <String, Object?>{
          'tools': <Object?>[
            <String, Object?>{
              'name': 'sum',
              'inputSchema': <String, Object?>{'type': 'object'},
            },
          ],
        };
      }
    } else if (method == 'tools/call') {
      final params = (request['params'] as Map).cast<String, Object?>();
      final arguments = (params['arguments'] as Map).cast<String, Object?>();
      result = <String, Object?>{
        'content': <Object?>[
          <String, Object?>{'type': 'text', 'text': arguments['value']},
        ],
        'mode': Platform.environment['MODE'],
        'parentInherited': Platform.environment.containsKey('PATH'),
      };
    } else {
      stdout.writeln(jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'id': id,
        'error': <String, Object?>{'code': -32601, 'message': 'sensitive remote text'},
      }));
      return;
    }
    stdout.writeln(jsonEncode(<String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'result': result,
    }));
  });
}
''');
  return file.path;
}

final class _BlockingIOSink implements IOSink {
  final firstFlushStarted = Completer<void>();
  final _firstFlushRelease = Completer<void>();
  var addCalls = 0;
  var flushCalls = 0;
  void Function()? onClose;

  @override
  void add(List<int> data) {
    addCalls++;
  }

  @override
  Future<void> flush() {
    flushCalls++;
    if (flushCalls == 1) {
      if (!firstFlushStarted.isCompleted) firstFlushStarted.complete();
      return _firstFlushRelease.future;
    }
    return Future<void>.value();
  }

  void releaseFirstFlush() {
    if (!_firstFlushRelease.isCompleted) _firstFlushRelease.complete();
  }

  @override
  Future<void> close() {
    releaseFirstFlush();
    onClose?.call();
    return Future<void>.value();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ControlledProcess implements Process {
  _ControlledProcess() {
    stdin.onClose = () {
      if (!_exit.isCompleted) _exit.complete(0);
    };
  }

  final _exit = Completer<int>();
  final stdoutController = StreamController<List<int>>();
  final stderrController = StreamController<List<int>>();
  @override
  final _BlockingIOSink stdin = _BlockingIOSink();
  var killCalls = 0;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  Stream<List<int>> get stdout => stdoutController.stream;

  @override
  Stream<List<int>> get stderr => stderrController.stream;

  @override
  int get pid => 424242;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killCalls++;
    if (!_exit.isCompleted) _exit.complete(0);
    return true;
  }

  Future<void> dispose() async {
    stdin.releaseFirstFlush();
    await stdoutController.close();
    await stderrController.close();
  }
}

/// Windows can keep a temp directory handle open for a short tail after the
/// child process exits. Retry deletion with a bounded budget instead of
/// swallowing the failure or leaving the directory behind silently.
Future<void> _deleteTempWithRetry(Directory dir) async {
  const delays = <Duration>[
    Duration(milliseconds: 50),
    Duration(milliseconds: 100),
    Duration(milliseconds: 200),
    Duration(milliseconds: 500),
    Duration(seconds: 1),
    Duration(seconds: 2),
  ];
  for (final delay in delays) {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
      return;
    } on PathAccessException {
      if (!Platform.isWindows) rethrow;
      await Future<void>.delayed(delay);
    }
  }
  if (await dir.exists()) {
    throw StateError('temp retained after bounded cleanup: ${dir.path}');
  }
}

void main() {
  group('real stdio transport', () {
    late Directory temp;
    late String script;
    final children = <Process>[];

    setUp(() async {
      children.clear();
      temp = await Directory.systemTemp.createTemp('plugin_mcp_io_test_');
      script = await _writeServer(temp);
    });

    tearDown(() async {
      // Production close() is intentionally bounded and may return before the
      // OS reports child exit. Wait for the real process here so the temp
      // directory is no longer held when tearDown deletes it.
      for (final child in children) {
        await child.exitCode.timeout(const Duration(seconds: 2));
      }
      await _deleteTempWithRetry(temp);
    });

    McpTransportFactory withCleanup(IoMcpTransportFactory adapter) {
      final McpProcessFactory baseFactory =
          adapter.processFactory ??
          (config) => Process.start(
            config.executable,
            config.arguments,
            workingDirectory: config.workingDirectory,
            environment: config.environment,
            includeParentEnvironment: false,
            runInShell: false,
          );
      final tracking = IoMcpTransportFactory(
        httpGuard: adapter.httpGuard,
        limits: adapter.limits,
        platformName: adapter.platformName,
        processFactory: (config) async {
          final process = await baseFactory(config);
          children.add(process);
          return process;
        },
      );
      return (config) async {
        final transport = await tracking.call(config);
        addTearDown(transport.close);
        return transport;
      };
    }

    test(
      'runs bounded newline JSON-RPC handshake, pages, call, and cleanup',
      () async {
        final adapter = IoMcpTransportFactory();
        final client = await McpClient.connect(
          entry: _entry(process: true),
          config: _processConfig(script),
          policy: _processPolicy(script),
          transportFactory: withCleanup(adapter),
        );
        final tools = await client.listTools();
        expect(tools.map((tool) => tool.qualifiedName), <String>[
          'mcp__local__echo',
          'mcp__local__sum',
        ]);
        final result = await client.callTool('echo', <String, Object?>{
          'value': 'ok',
        });
        expect(result['mode'], 'expected');
        expect(result['parentInherited'], false);
        expect((result['content']! as List<Object?>).single, <String, Object?>{
          'type': 'text',
          'text': 'ok',
        });
        await client.close().timeout(const Duration(seconds: 2));
        await client.close();
      },
    );

    test('rejects unapproved args before any process factory call', () async {
      final adapter = IoMcpTransportFactory();
      var factoryCalls = 0;
      await expectLater(
        McpClient.connect(
          entry: _entry(process: true),
          config: _processConfig(script),
          policy: _processPolicy('$script.unapproved'),
          transportFactory: (config) {
            factoryCalls++;
            return adapter.call(config);
          },
        ),
        throwsA(_mcpError(McpIssueCode.processDenied)),
      );
      expect(factoryCalls, 0);
    });

    test('Android fails explicitly without starting a process', () async {
      final adapter = IoMcpTransportFactory(platformName: 'android');
      await expectLater(
        adapter.call(_processConfig(script)),
        throwsA(_mcpError(McpIssueCode.unsupportedPlatform)),
      );
    });

    test(
      'bounds stdout and omits oversized response content from diagnostics',
      () async {
        final adapter = IoMcpTransportFactory(
          limits: const McpIoLimits(maxResponseBytes: 128),
        );
        Object? error;
        try {
          await McpClient.connect(
            entry: _entry(process: true),
            config: _processConfig(
              script,
              environment: const <String, String>{
                'MCP_TEST_BEHAVIOR': 'oversize',
              },
            ),
            policy: _processPolicy(
              script,
              environment: const <String, String>{
                'MCP_TEST_BEHAVIOR': 'oversize',
              },
            ),
            transportFactory: withCleanup(adapter),
          );
        } on Object catch (caught) {
          error = caught;
        }
        expect(error, isA<McpException>());
        expect((error! as McpException).code, McpIssueCode.tooLarge);
        expect(error.toString(), isNot(contains('xxxx')));
      },
    );

    test(
      'bounds stderr and times out a hung child with bounded cleanup',
      () async {
        final stderrAdapter = IoMcpTransportFactory(
          limits: const McpIoLimits(maxStderrBytes: 32),
        );
        Object? error;
        try {
          await McpClient.connect(
            entry: _entry(process: true),
            config: _processConfig(
              script,
              environment: const <String, String>{
                'MCP_TEST_BEHAVIOR': 'stderr',
              },
            ),
            policy: _processPolicy(
              script,
              environment: const <String, String>{
                'MCP_TEST_BEHAVIOR': 'stderr',
              },
            ),
            transportFactory: withCleanup(stderrAdapter),
          );
        } on Object catch (caught) {
          error = caught;
        }
        expect(error, isA<McpException>());
        expect(error.toString(), isNot(contains('sensitive-stderr')));

        final hungAdapter = IoMcpTransportFactory(
          limits: const McpIoLimits(
            killGracePeriod: Duration(milliseconds: 30),
          ),
        );
        await expectLater(
          McpClient.connect(
            entry: _entry(process: true),
            config: _processConfig(
              script,
              environment: const <String, String>{'MCP_TEST_BEHAVIOR': 'hang'},
            ),
            policy: _processPolicy(
              script,
              environment: const <String, String>{'MCP_TEST_BEHAVIOR': 'hang'},
            ),
            transportFactory: withCleanup(hungAdapter),
            limits: const McpClientLimits(
              requestTimeout: Duration(milliseconds: 30),
            ),
          ).timeout(const Duration(seconds: 2)),
          throwsA(_mcpError(McpIssueCode.timeout)),
        );
      },
    );

    test(
      'queued writes expire without a late sink write or unhandled error',
      () async {
        final process = _ControlledProcess();
        addTearDown(process.dispose);
        final adapter = IoMcpTransportFactory(
          processFactory: (_) async => process,
        );
        final transport = await adapter.call(_processConfig(script));
        final first = transport.request(
          'first',
          const <String, Object?>{},
          timeout: const Duration(seconds: 5),
        );
        final firstOutcome = first.then<McpIssueCode?>(
          (_) => null,
          onError: (Object error) => (error as McpException).code,
        );
        await process.stdin.firstFlushStarted.future.timeout(
          const Duration(seconds: 1),
        );
        final second = transport.request(
          'second',
          const <String, Object?>{},
          timeout: const Duration(milliseconds: 40),
        );
        final secondOutcome = second.then<McpIssueCode?>(
          (_) => null,
          onError: (Object error) => (error as McpException).code,
        );
        try {
          expect(
            await secondOutcome.timeout(const Duration(milliseconds: 500)),
            McpIssueCode.timeout,
          );
          expect(process.stdin.addCalls, 2);
          process.stdin.releaseFirstFlush();
          await Future<void>.delayed(Duration.zero);
          expect(process.stdin.addCalls, 2);
          await transport.close();
          expect(await firstOutcome, McpIssueCode.closed);
        } finally {
          process.stdin.releaseFirstFlush();
          await transport.close();
        }
      },
    );
  });

  group('loopback streamable HTTP transport', () {
    late HttpServer server;
    late _LoopbackGuard guard;
    final subscriptions = <StreamSubscription<HttpRequest>>[];

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      guard = _LoopbackGuard(server);
    });

    tearDown(() async {
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
      subscriptions.clear();
      await server.close(force: true);
    });

    void serve(Future<void> Function(HttpRequest request) handler) {
      subscriptions.add(
        server.listen((request) {
          unawaited(
            handler(request).catchError((Object _) async {
              request.response.statusCode = HttpStatus.internalServerError;
              await request.response.close();
            }),
          );
        }),
      );
    }

    test('requires an injected guard before any socket request', () async {
      var hits = 0;
      serve((request) async {
        hits++;
        await _jsonResponse(request, <String, Object?>{});
      });
      await expectLater(
        const IoMcpTransportFactory().call(_httpConfig(server)),
        throwsA(_mcpError(McpIssueCode.permissionDenied)),
      );

      final transport = await IoMcpTransportFactory(
        httpGuard: guard,
      ).call(_httpConfig(server));
      guard.onAuthorize = (_) => throw const McpException(
        McpIssueCode.permissionDenied,
        'Guard denied request',
      );
      await expectLater(
        transport.request(
          'initialize',
          const <String, Object?>{},
          timeout: const Duration(seconds: 5),
        ),
        throwsA(_mcpError(McpIssueCode.permissionDenied)),
      );
      expect(hits, 0);
      await transport.close();
    });

    test(
      'supports JSON, session headers, notifications, and guarded DELETE',
      () async {
        final methods = <String>[];
        final sessionHeaders = <String?>[];
        final protocolHeaders = <String?>[];
        serve((request) async {
          methods.add(request.method);
          sessionHeaders.add(request.headers.value('Mcp-Session-Id'));
          protocolHeaders.add(request.headers.value('MCP-Protocol-Version'));
          if (request.method == 'DELETE') {
            request.response.statusCode = HttpStatus.noContent;
            await request.response.close();
            return;
          }
          final body = await _readJson(request);
          if (body['id'] == null) {
            request.response.statusCode = HttpStatus.accepted;
            await request.response.close();
            return;
          }
          await _jsonResponse(request, <String, Object?>{
            'jsonrpc': '2.0',
            'id': body['id'],
            'result': <String, Object?>{
              'protocolVersion': mcpProtocolVersion,
              'capabilities': <String, Object?>{},
            },
          }, sessionId: 'loopback-session');
        });
        final transport = await IoMcpTransportFactory(
          httpGuard: guard,
        ).call(_httpConfig(server));
        await transport.request(
          'initialize',
          const <String, Object?>{},
          timeout: const Duration(seconds: 5),
        );
        await transport.notify(
          'notifications/initialized',
          const <String, Object?>{},
          timeout: const Duration(seconds: 5),
        );
        await transport.close();

        expect(methods, <String>['POST', 'POST', 'DELETE']);
        expect(sessionHeaders, <String?>[
          null,
          'loopback-session',
          'loopback-session',
        ]);
        expect(protocolHeaders, everyElement(mcpProtocolVersion));
        expect(guard.calls.map((call) => call.method), methods);
        expect(
          guard.calls.every((call) => call.uri == _httpConfig(server).uri),
          isTrue,
        );
      },
    );

    test('close cancels and awaits a blocked active POST', () async {
      final received = Completer<void>();
      final release = Completer<void>();
      serve((request) async {
        await _readJson(request);
        received.complete();
        await release.future;
        await request.response.close();
      });
      final transport = await IoMcpTransportFactory(
        httpGuard: guard,
        limits: const McpIoLimits(closeTimeout: Duration(milliseconds: 200)),
      ).call(_httpConfig(server));
      final pending = transport.request(
        'initialize',
        const <String, Object?>{},
        timeout: const Duration(seconds: 30),
      );
      final outcome = pending.then<McpIssueCode?>(
        (_) => null,
        onError: (Object error) => (error as McpException).code,
      );
      await received.future.timeout(const Duration(seconds: 5));
      try {
        await transport.close().timeout(const Duration(seconds: 1));
        expect(
          await outcome.timeout(const Duration(milliseconds: 200)),
          McpIssueCode.closed,
        );
      } finally {
        release.complete();
      }
    });

    test('session 404 expires the route and prevents later sockets', () async {
      var hits = 0;
      serve((request) async {
        hits++;
        if (request.method == 'DELETE') {
          request.response.statusCode = HttpStatus.noContent;
          await request.response.close();
          return;
        }
        final body = await _readJson(request);
        if (hits == 2) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        await _jsonResponse(request, <String, Object?>{
          'jsonrpc': '2.0',
          'id': body['id'],
          'result': <String, Object?>{'ok': true},
        }, sessionId: 'session-one');
      });
      final transport = await IoMcpTransportFactory(
        httpGuard: guard,
      ).call(_httpConfig(server));
      await transport.request(
        'initialize',
        const <String, Object?>{},
        timeout: const Duration(seconds: 5),
      );
      await expectLater(
        transport.request(
          'tools/list',
          const <String, Object?>{},
          timeout: const Duration(seconds: 5),
        ),
        throwsA(_mcpError(McpIssueCode.httpFailure)),
      );
      await expectLater(
        transport.request(
          'tools/list',
          const <String, Object?>{},
          timeout: const Duration(seconds: 5),
        ),
        throwsA(_mcpError(McpIssueCode.closed)),
      );
      await transport.close();
      expect(hits, 2);
      expect(guard.calls, hasLength(2));
    });

    test('session replacement outside initialize closes the route', () async {
      var hits = 0;
      serve((request) async {
        hits++;
        final body = await _readJson(request);
        await _jsonResponse(request, <String, Object?>{
          'jsonrpc': '2.0',
          'id': body['id'],
          'result': <String, Object?>{'ok': true},
        }, sessionId: hits == 1 ? 'session-one' : 'session-two');
      });
      final transport = await IoMcpTransportFactory(
        httpGuard: guard,
      ).call(_httpConfig(server));
      await transport.request(
        'initialize',
        const <String, Object?>{},
        timeout: const Duration(seconds: 5),
      );
      await expectLater(
        transport.request(
          'tools/list',
          const <String, Object?>{},
          timeout: const Duration(seconds: 5),
        ),
        throwsA(_mcpError(McpIssueCode.malformedResponse)),
      );
      await expectLater(
        transport.request(
          'tools/list',
          const <String, Object?>{},
          timeout: const Duration(seconds: 5),
        ),
        throwsA(_mcpError(McpIssueCode.closed)),
      );
      await transport.close();
      expect(hits, 2);
      expect(guard.calls, hasLength(2));
    });

    test(
      'parses SSE data and returns without waiting for stream EOF',
      () async {
        final release = Completer<void>();
        serve((request) async {
          final body = await _readJson(request);
          final response = request.response;
          response.headers.contentType = ContentType('text', 'event-stream');
          response.bufferOutput = false;
          response.write('event: message\n');
          response.write('data: {"jsonrpc":"2.0","id":999,"result":{}}\n\n');
          response.write(
            'data: ${jsonEncode(<String, Object?>{
              'jsonrpc': '2.0',
              'id': body['id'],
              'result': <String, Object?>{'transport': 'sse'},
            })}\n\n',
          );
          await response.flush();
          await release.future;
          await response.close();
        });
        final transport = await IoMcpTransportFactory(
          httpGuard: guard,
        ).call(_httpConfig(server));
        try {
          final result = await transport.request(
            'tools/list',
            const <String, Object?>{},
            timeout: const Duration(seconds: 5),
          );
          expect(result, <String, Object?>{'transport': 'sse'});
        } finally {
          release.complete();
          await transport.close();
        }
      },
    );

    test(
      'rejects redirects without following or reauthorizing a target',
      () async {
        var hits = 0;
        serve((request) async {
          hits++;
          request.response.statusCode = HttpStatus.temporaryRedirect;
          request.response.headers.set(HttpHeaders.locationHeader, '/other');
          await request.response.close();
        });
        final transport = await IoMcpTransportFactory(
          httpGuard: guard,
        ).call(_httpConfig(server));
        await expectLater(
          transport.request(
            'initialize',
            const <String, Object?>{},
            timeout: const Duration(seconds: 5),
          ),
          throwsA(_mcpError(McpIssueCode.httpFailure)),
        );
        expect(hits, 1);
        expect(guard.calls, hasLength(1));
        await transport.close();
      },
    );

    test(
      'bounds response bytes and maps timeouts without response content',
      () async {
        const secret = 'sensitive-http-body';
        serve((request) async {
          await _readJson(request);
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            '{"jsonrpc":"2.0","id":1,"result":"$secret${'x' * 256}"}',
          );
          await request.response.close();
        });
        final bounded = await IoMcpTransportFactory(
          httpGuard: guard,
          limits: const McpIoLimits(maxResponseBytes: 32),
        ).call(_httpConfig(server));
        Object? error;
        try {
          await bounded.request(
            'initialize',
            const <String, Object?>{},
            timeout: const Duration(seconds: 5),
          );
        } on Object catch (caught) {
          error = caught;
        }
        expect(error, isA<McpException>());
        expect((error! as McpException).code, McpIssueCode.tooLarge);
        expect(error.toString(), isNot(contains(secret)));
        await bounded.close();
        subscriptions.clear();
        await server.close(force: true);

        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        guard = _LoopbackGuard(server);
        final release = Completer<void>();
        serve((request) async {
          await _readJson(request);
          await release.future;
          await request.response.close();
        });
        final hung = await IoMcpTransportFactory(
          httpGuard: guard,
        ).call(_httpConfig(server));
        try {
          await expectLater(
            hung.request(
              'initialize',
              const <String, Object?>{},
              timeout: const Duration(milliseconds: 30),
            ),
            throwsA(_mcpError(McpIssueCode.timeout)),
          );
        } finally {
          release.complete();
          await hung.close();
        }
      },
    );

    test(
      'rejects a transport response deeper than 32 levels before decode',
      () async {
        const secret = 'sensitive-deep-transport-value';
        Object? deep = secret;
        for (var depth = 0; depth < 40; depth++) {
          deep = <String, Object?>{'nested': deep};
        }
        serve((request) async {
          final body = await _readJson(request);
          await _jsonResponse(request, <String, Object?>{
            'jsonrpc': '2.0',
            'id': body['id'],
            'result': deep,
          });
        });
        final transport = await IoMcpTransportFactory(
          httpGuard: guard,
        ).call(_httpConfig(server));
        Object? error;
        try {
          await transport.request('tools/call', const <String, Object?>{
            'name': 'echo',
            'arguments': <String, Object?>{},
          }, timeout: const Duration(seconds: 5));
        } on Object catch (caught) {
          error = caught;
        }
        expect(error, isA<McpException>());
        expect((error! as McpException).code, McpIssueCode.tooLarge);
        expect(error.toString(), isNot(contains(secret)));
        await transport.close();
      },
    );

    test('omits JSON-RPC remote messages from diagnostics', () async {
      const secret = 'sensitive-remote-message';
      serve((request) async {
        final body = await _readJson(request);
        await _jsonResponse(request, <String, Object?>{
          'jsonrpc': '2.0',
          'id': body['id'],
          'error': <String, Object?>{'code': -32000, 'message': secret},
        });
      });
      final transport = await IoMcpTransportFactory(
        httpGuard: guard,
      ).call(_httpConfig(server));
      Object? error;
      try {
        await transport.request('tools/call', const <String, Object?>{
          'name': 'echo',
          'arguments': <String, Object?>{},
        }, timeout: const Duration(seconds: 5));
      } on Object catch (caught) {
        error = caught;
      }
      expect(error, isA<McpException>());
      expect((error! as McpException).code, McpIssueCode.remoteError);
      expect(error.toString(), isNot(contains(secret)));
      await transport.close();
    });
  });
}
