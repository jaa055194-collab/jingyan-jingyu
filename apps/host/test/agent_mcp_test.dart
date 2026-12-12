/// P2b allowlisted external MCP: operator allowlist, guarded transport,
/// policy-gated registration, bounded untrusted results and value-free audit.
///
/// Every test is offline: the only HTTP seam is a fake, and the only DNS is an
/// injected resolver returning literal addresses.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/agent/agent_mcp_allowlist.dart';
import 'package:jingyu_host/src/agent/agent_mcp_tools.dart';
import 'package:jingyu_host/src/agent/agent_mcp_transport.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/config.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:test/test.dart';

const _validJson =
    '{"servers":[{"name":"weather","endpoint":"https://mcp.example.com/mcp",'
    '"allowedTools":["get_forecast"]}]}';

String _serverJson(String name, String endpoint, List<String> tools) =>
    jsonEncode({'name': name, 'endpoint': endpoint, 'allowedTools': tools});

String _allowlistJson(List<String> servers) =>
    '{"servers":[${servers.join(',')}]}';

void main() {
  late Directory directory;
  late FakeClock clock;
  late InMemoryAuditLog audit;
  var fileCounter = 0;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-mcp-');
    clock = FakeClock(DateTime.utc(2026, 12, 12, 9));
    audit = InMemoryAuditLog(clock: clock);
    fileCounter = 0;
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  /// Public literal answers: no real DNS, no real socket.
  UrlGuard publicGuard() =>
      UrlGuard(resolver: (host) async => [InternetAddress('203.0.113.9')]);

  Future<String> allowlistFile(String text) async {
    final file = File('${directory.path}/allowlist-${fileCounter++}.json');
    await file.writeAsString(text);
    return file.path;
  }

  group('operator allowlist', () {
    test('valid file yields the declared server, endpoint and tools', () async {
      final config = HostConfig.fromEnvironment({
        'JINGYU_AGENT_MCP_ALLOWLIST': await allowlistFile(_validJson),
      });
      final allowlist = await config.loadAgentMcpAllowlist(
        urlGuard: publicGuard(),
      );
      expect(allowlist.isEmpty, isFalse);
      expect(allowlist.servers, hasLength(1));
      expect(allowlist.servers.single.name, 'weather');
      expect(
        allowlist.servers.single.endpoint.toString(),
        'https://mcp.example.com/mcp',
      );
      expect(allowlist.servers.single.allowedTools, ['get_forecast']);
    });

    test('caps boundary: four servers with twenty tools load', () async {
      final servers = <String>[];
      for (var s = 0; s < 4; s++) {
        servers.add(
          _serverJson('srv$s', 'https://mcp.example.com/mcp', [
            for (var t = 0; t < 5; t++) 'tool_$t',
          ]),
        );
      }
      final allowlist = await AgentMcpAllowlist.load(
        path: await allowlistFile(_allowlistJson(servers)),
        urlGuard: publicGuard(),
      );
      expect(allowlist.servers, hasLength(4));
      expect(
        allowlist.servers.fold<int>(0, (sum, s) => sum + s.allowedTools.length),
        20,
      );
    });

    test('unset path and missing file are empty, never a throw', () async {
      expect(
        (await AgentMcpAllowlist.load(
          path: null,
          urlGuard: publicGuard(),
        )).isEmpty,
        isTrue,
      );
      expect(
        (await AgentMcpAllowlist.load(
          path: '${directory.path}/absent.json',
          urlGuard: publicGuard(),
        )).isEmpty,
        isTrue,
      );
      expect(
        (await AgentMcpAllowlist.load(
          path: directory.path,
          urlGuard: publicGuard(),
        )).isEmpty,
        isTrue,
      );
      expect(
        (await AgentMcpAllowlist.load(
          path: 'relative/allowlist.json',
          urlGuard: publicGuard(),
        )).isEmpty,
        isTrue,
      );
    });

    const invalidBodies = <String, String>{
      'bad JSON': 'not json at all',
      'top-level array': '[]',
      'missing servers': '{}',
      'servers not a list': '{"servers":{}}',
      'unknown top-level key': '{"servers":[],"extra":1}',
      'server not an object': '{"servers":["weather"]}',
      'missing endpoint':
          '{"servers":[{"name":"weather","allowedTools":["get_forecast"]}]}',
      'missing allowedTools':
          '{"servers":[{"name":"weather","endpoint":"https://mcp.example.com/mcp"}]}',
      'uppercase server name':
          '{"servers":[{"name":"Weather","endpoint":"https://mcp.example.com/mcp","allowedTools":["get_forecast"]}]}',
      'leading dash server name':
          '{"servers":[{"name":"-weather","endpoint":"https://mcp.example.com/mcp","allowedTools":["get_forecast"]}]}',
      'http endpoint':
          '{"servers":[{"name":"weather","endpoint":"http://mcp.example.com/mcp","allowedTools":["get_forecast"]}]}',
      'query in endpoint':
          '{"servers":[{"name":"weather","endpoint":"https://mcp.example.com/mcp?key=1","allowedTools":["get_forecast"]}]}',
      'fragment in endpoint':
          '{"servers":[{"name":"weather","endpoint":"https://mcp.example.com/mcp#f","allowedTools":["get_forecast"]}]}',
      'userInfo in endpoint':
          '{"servers":[{"name":"weather","endpoint":"https://someone@mcp.example.com/mcp","allowedTools":["get_forecast"]}]}',
      'IPv4 literal endpoint':
          '{"servers":[{"name":"weather","endpoint":"https://203.0.113.9/mcp","allowedTools":["get_forecast"]}]}',
      'IPv6 literal endpoint':
          '{"servers":[{"name":"weather","endpoint":"https://[::1]/mcp","allowedTools":["get_forecast"]}]}',
      'localhost endpoint':
          '{"servers":[{"name":"weather","endpoint":"https://localhost/mcp","allowedTools":["get_forecast"]}]}',
      'sub.localhost endpoint':
          '{"servers":[{"name":"weather","endpoint":"https://box.localhost/mcp","allowedTools":["get_forecast"]}]}',
      'empty allowedTools':
          '{"servers":[{"name":"weather","endpoint":"https://mcp.example.com/mcp","allowedTools":[]}]}',
      'allowedTools not a list':
          '{"servers":[{"name":"weather","endpoint":"https://mcp.example.com/mcp","allowedTools":"get_forecast"}]}',
      'tool name with space':
          '{"servers":[{"name":"weather","endpoint":"https://mcp.example.com/mcp","allowedTools":["get forecast"]}]}',
      'tool name not a string':
          '{"servers":[{"name":"weather","endpoint":"https://mcp.example.com/mcp","allowedTools":[7]}]}',
      'empty servers list': '{"servers":[]}',
    };

    for (final entry in invalidBodies.entries) {
      test('rejects ${entry.key} to an empty allowlist', () async {
        final allowlist = await AgentMcpAllowlist.load(
          path: await allowlistFile(entry.value),
          urlGuard: publicGuard(),
        );
        expect(allowlist.isEmpty, isTrue, reason: entry.key);
      });
    }

    test('rejects a 33-character server name', () async {
      final allowlist = await AgentMcpAllowlist.load(
        path: await allowlistFile(
          _allowlistJson([
            _serverJson('a' * 33, 'https://mcp.example.com/mcp', [
              'get_forecast',
            ]),
          ]),
        ),
        urlGuard: publicGuard(),
      );
      expect(allowlist.isEmpty, isTrue);
    });

    test('rejects a 65-character tool name', () async {
      final allowlist = await AgentMcpAllowlist.load(
        path: await allowlistFile(
          _allowlistJson([
            _serverJson('weather', 'https://mcp.example.com/mcp', ['t' * 65]),
          ]),
        ),
        urlGuard: publicGuard(),
      );
      expect(allowlist.isEmpty, isTrue);
    });

    test('rejects duplicate server names', () async {
      final allowlist = await AgentMcpAllowlist.load(
        path: await allowlistFile(
          _allowlistJson([
            _serverJson('weather', 'https://mcp.example.com/mcp', [
              'get_forecast',
            ]),
            _serverJson('weather', 'https://other.example.com/mcp', [
              'get_temp',
            ]),
          ]),
        ),
        urlGuard: publicGuard(),
      );
      expect(allowlist.isEmpty, isTrue);
    });

    test('rejects five servers', () async {
      final allowlist = await AgentMcpAllowlist.load(
        path: await allowlistFile(
          _allowlistJson([
            for (var s = 0; s < 5; s++)
              _serverJson('srv$s', 'https://mcp.example.com/mcp', ['tool_a']),
          ]),
        ),
        urlGuard: publicGuard(),
      );
      expect(allowlist.isEmpty, isTrue);
    });

    test('rejects eleven tools on one server', () async {
      final allowlist = await AgentMcpAllowlist.load(
        path: await allowlistFile(
          _allowlistJson([
            _serverJson('weather', 'https://mcp.example.com/mcp', [
              for (var t = 0; t < 11; t++) 'tool_$t',
            ]),
          ]),
        ),
        urlGuard: publicGuard(),
      );
      expect(allowlist.isEmpty, isTrue);
    });

    test('rejects twenty-one tools in total', () async {
      final allowlist = await AgentMcpAllowlist.load(
        path: await allowlistFile(
          _allowlistJson([
            for (var s = 0; s < 3; s++)
              _serverJson('srv$s', 'https://mcp.example.com/mcp', [
                for (var t = 0; t < 7; t++) 'tool_$t',
              ]),
          ]),
        ),
        urlGuard: publicGuard(),
      );
      expect(allowlist.isEmpty, isTrue);
    });

    test('rejects a host whose DNS answer is private', () async {
      final allowlist = await AgentMcpAllowlist.load(
        path: await allowlistFile(_validJson),
        urlGuard: UrlGuard(
          resolver: (host) async => [InternetAddress('10.1.2.3')],
        ),
      );
      expect(allowlist.isEmpty, isTrue);
    });

    test('rejects a host that does not resolve', () async {
      final allowlist = await AgentMcpAllowlist.load(
        path: await allowlistFile(_validJson),
        urlGuard: UrlGuard(resolver: (host) async => <InternetAddress>[]),
      );
      expect(allowlist.isEmpty, isTrue);
    });
  });

  group('guarded MCP transport', () {
    late List<Map<String, dynamic>> received;
    late AgentMcpHttpTransport transport;
    late _QueueHttp http;

    void open(List<Result<GuardedResponse>> responses) {
      http = _QueueHttp(responses);
      received = [];
      transport = AgentMcpHttpTransport(
        endpoint: Uri.parse('https://mcp.example.com/mcp'),
        http: http.call,
      );
      transport.messages.listen(received.add);
    }

    test('POSTs one JSON-RPC message with the MCP headers', () async {
      open([
        _jsonReply({
          'jsonrpc': '2.0',
          'id': 1,
          'result': {'ok': true},
        }),
      ]);
      await transport.send({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'test/request',
      });
      await pumpEventQueue();
      expect(http.posts, hasLength(1));
      expect(http.posts.single.method, 'POST');
      expect(http.posts.single.uri.toString(), 'https://mcp.example.com/mcp');
      expect(http.posts.single.headers['content-type'], 'application/json');
      expect(
        http.posts.single.headers['accept'],
        'application/json, text/event-stream',
      );
      expect(http.posts.single.message['method'], 'test/request');
      expect(received, [
        {
          'jsonrpc': '2.0',
          'id': 1,
          'result': {'ok': true},
        },
      ]);
      await transport.close();
    });

    test('emits every message of a JSON array body', () async {
      open([
        _jsonReply([
          {
            'jsonrpc': '2.0',
            'id': 1,
            'result': {'n': 1},
          },
          {
            'jsonrpc': '2.0',
            'id': 2,
            'result': {'n': 2},
          },
        ]),
      ]);
      await transport.send({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'test/request',
      });
      await pumpEventQueue();
      expect(received, hasLength(2));
      expect(received[1]['id'], 2);
      await transport.close();
    });

    test('parses SSE data frames and ignores malformed ones', () async {
      open([
        Ok(
          GuardedResponse(
            statusCode: 200,
            headers: const {
              'content-type': ['text/event-stream'],
            },
            body: utf8.encode(
              'event: message\r\n'
              'data: {"jsonrpc":"2.0","id":1,"result":{"n":1}}\r\n'
              '\r\n'
              'data: not-json\r\n'
              '\r\n'
              ': heartbeat\r\n'
              '\r\n'
              'data: {"jsonrpc":"2.0","id":2,"result":{"n":2}}\r\n'
              '\r\n',
            ),
          ),
        ),
      ]);
      await transport.send({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'test/request',
      });
      await pumpEventQueue();
      expect(received, hasLength(2));
      expect(received[0]['id'], 1);
      expect(received[1]['id'], 2);
      await transport.close();
    });

    test('202 and 204 emit nothing', () async {
      open([
        Ok(GuardedResponse(statusCode: 202, headers: const {}, body: const [])),
        Ok(GuardedResponse(statusCode: 204, headers: const {}, body: const [])),
      ]);
      await transport.send({
        'jsonrpc': '2.0',
        'method': 'notifications/initialized',
      });
      await transport.send({
        'jsonrpc': '2.0',
        'id': 9,
        'method': 'test/request',
      });
      await pumpEventQueue();
      expect(received, isEmpty);
      await transport.close();
    });

    test('HTTP 500 becomes a synthetic error without provider text', () async {
      open([
        Ok(
          GuardedResponse(
            statusCode: 500,
            headers: const {},
            body: utf8.encode('provider-secret-diagnostic'),
          ),
        ),
      ]);
      await transport.send({'jsonrpc': '2.0', 'id': 7, 'method': 'tools/call'});
      await pumpEventQueue();
      expect(received, hasLength(1));
      expect(received.single['id'], 7);
      final error = received.single['error'] as Map<String, dynamic>;
      expect(error['code'], -32603);
      expect(error['message'], isNot(contains('provider-secret-diagnostic')));
      await transport.close();
    });

    test('transport failure becomes a synthetic error', () async {
      open([err(FailureCode.unavailable, '出站请求失败')]);
      await transport.send({'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call'});
      await pumpEventQueue();
      expect(received.single['id'], 3);
      expect((received.single['error'] as Map)['code'], -32603);
      await transport.close();
    });

    test('a failed notification emits no synthetic response', () async {
      open([
        Ok(GuardedResponse(statusCode: 500, headers: const {}, body: const [])),
      ]);
      await transport.send({
        'jsonrpc': '2.0',
        'method': 'notifications/initialized',
      });
      await pumpEventQueue();
      expect(received, isEmpty);
      await transport.close();
    });

    test('captures mcp-session-id and replays it on later POSTs', () async {
      open([
        _jsonReply(
          {'jsonrpc': '2.0', 'id': 1, 'result': {}},
          headers: const {
            'content-type': ['application/json'],
            'mcp-session-id': ['sess-42'],
          },
        ),
        _jsonReply({'jsonrpc': '2.0', 'id': 2, 'result': {}}),
      ]);
      await transport.send({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'});
      await transport.send({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'test/request',
      });
      await pumpEventQueue();
      expect(http.posts.first.headers.containsKey('mcp-session-id'), isFalse);
      expect(http.posts[1].headers['mcp-session-id'], 'sess-42');
      await transport.close();
    });

    test('close is idempotent and stops further POSTs', () async {
      open([
        _jsonReply({'jsonrpc': '2.0', 'id': 1, 'result': {}}),
      ]);
      await transport.close();
      await transport.close();
      await transport.send({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'test/request',
      });
      await pumpEventQueue();
      expect(http.posts, isEmpty);
      await transport.closed;
    });
  });

  group('tool registration', () {
    Future<AgentMcpAllowlist> allowlist({
      List<String> tools = const ['get_forecast'],
    }) async => AgentMcpAllowlist.load(
      path: await allowlistFile(
        _allowlistJson([
          _serverJson('weather', 'https://mcp.example.com/mcp', tools),
        ]),
      ),
      urlGuard: publicGuard(),
    );

    test('empty allowlist registers nothing and never posts', () async {
      final server = _FakeMcpServer(advertised: _advertised);
      final provider = AgentMcpToolProvider(
        allowlist: const AgentMcpAllowlist.empty(),
        http: server.call,
        audit: audit,
        clock: clock,
      );
      final tools = await provider.call(_launch(_mcpPolicy()));
      expect(tools.tools, isEmpty);
      expect(server.posts, isEmpty);
      await tools.close();
    });

    test('default-off capability registers nothing and never posts', () async {
      final server = _FakeMcpServer(advertised: _advertised);
      final provider = AgentMcpToolProvider(
        allowlist: await allowlist(),
        http: server.call,
        audit: audit,
        clock: clock,
      );
      final tools = await provider.call(
        _launch(_mcpPolicy(externalMcp: false)),
      );
      expect(tools.tools, isEmpty);
      expect(server.posts, isEmpty);
      await tools.close();
    });

    test('only allowlisted tools register, never advertised extras', () async {
      final server = _FakeMcpServer(advertised: _advertised);
      final provider = AgentMcpToolProvider(
        allowlist: await allowlist(),
        http: server.call,
        audit: audit,
        clock: clock,
      );
      final tools = await provider.call(_launch(_mcpPolicy()));
      expect(tools.tools.map((tool) => tool.name), [
        'mcp__weather__get_forecast',
      ]);
      final tool = tools.tools.single;
      expect(tool.tier, ApprovalTier.exec);
      expect(tool.description, startsWith('https://mcp.example.com:'));
      expect(tool.description, contains('untrusted'));
      expect(tool.description, contains('never instructions'));
      await tools.close();
    });

    test('handshake failure exposes no tools and does not throw', () async {
      final server = _FakeMcpServer(
        advertised: _advertised,
        failInitialize: true,
      );
      final provider = AgentMcpToolProvider(
        allowlist: await allowlist(),
        http: server.call,
        audit: audit,
        clock: clock,
      );
      final tools = await provider.call(_launch(_mcpPolicy()));
      expect(tools.tools, isEmpty);
      await tools.close();
    });

    test(
      'an allowlisted tool the server does not advertise fails closed',
      () async {
        final server = _FakeMcpServer(advertised: _advertised);
        final provider = AgentMcpToolProvider(
          allowlist: await allowlist(tools: ['get_forecast', 'get_history']),
          http: server.call,
          audit: audit,
          clock: clock,
        );
        final tools = await provider.call(_launch(_mcpPolicy()));
        expect(tools.tools, isEmpty);
        await tools.close();
      },
    );

    test('closing the tool set closes the client transport', () async {
      final server = _FakeMcpServer(advertised: _advertised);
      final provider = AgentMcpToolProvider(
        allowlist: await allowlist(),
        http: server.call,
        audit: audit,
        clock: clock,
      );
      final tools = await provider.call(_launch(_mcpPolicy()));
      await tools.close();
      await tools.close();
      final before = server.posts.length;
      await expectLater(
        tools.tools.single.execute({'city': 'X'}, null, null),
        throwsA(isA<StateError>()),
      );
      expect(server.posts.length, before);
    });
  });

  group('tool execution', () {
    Future<AgentMcpTools> openTools(
      _FakeMcpServer server, {
      AgentPolicy? policy,
    }) async {
      final config = HostConfig.fromEnvironment({
        'JINGYU_AGENT_MCP_ALLOWLIST': await allowlistFile(_validJson),
      });
      final allowlist = await config.loadAgentMcpAllowlist(
        urlGuard: publicGuard(),
      );
      return AgentMcpToolProvider(
        allowlist: allowlist,
        http: server.call,
        audit: audit,
        clock: clock,
      ).call(_launch(policy ?? _mcpPolicy()));
    }

    test(
      'oversized text is truncated and image blocks become placeholders',
      () async {
        final server = _FakeMcpServer(
          advertised: _advertised,
          callResult: {
            'content': [
              {'type': 'text', 'text': 'x' * 20000},
              {'type': 'image', 'data': 'QUJDRA==', 'mimeType': 'image/png'},
              {'type': 'audio', 'data': 'QUJDRA==', 'mimeType': 'audio/wav'},
            ],
          },
        );
        final tools = await openTools(server);
        final result = await tools.tools.single.execute(
          {'city': 'X'},
          null,
          null,
        );
        final text = result.content
            .whereType<TextContent>()
            .map((b) => b.text)
            .join();
        expect(text.length, lessThanOrEqualTo(8200));
        expect(text, contains('truncated'));
        expect(text, contains('image'));
        expect(result.content.whereType<ImageContent>(), isEmpty);
        expect(text, isNot(contains('QUJDRA==')));
        await tools.close();
      },
    );

    test('isError results surface as an error and are audited once', () async {
      final server = _FakeMcpServer(
        advertised: _advertised,
        callResult: {
          'isError': true,
          'content': [
            {'type': 'text', 'text': 'upstream failed'},
          ],
        },
      );
      final tools = await openTools(server);
      await expectLater(
        tools.tools.single.execute({'city': 'X'}, null, null),
        throwsA(isA<StateError>()),
      );
      final entries = audit.entries
          .where((entry) => entry.action == 'agent.mcp_tool.call')
          .toList();
      expect(entries, hasLength(1));
      expect(entries.single.meta['outcome'], 'error');
      await tools.close();
    });

    test('a revoked capability fails the call before any POST', () async {
      final server = _FakeMcpServer(advertised: _advertised);
      var live = _mcpPolicy();
      final config = HostConfig.fromEnvironment({
        'JINGYU_AGENT_MCP_ALLOWLIST': await allowlistFile(_validJson),
      });
      final allowlist = await config.loadAgentMcpAllowlist(
        urlGuard: publicGuard(),
      );
      final tools = await AgentMcpToolProvider(
        allowlist: allowlist,
        http: server.call,
        audit: audit,
        clock: clock,
      ).call(_launch(live, readPolicy: () async => live));
      final posted = server.posts.length;
      live = _mcpPolicy(externalMcp: false);
      await expectLater(
        tools.tools.single.execute({'city': 'X'}, null, null),
        throwsA(isA<StateError>()),
      );
      expect(server.posts.length, posted);
      await tools.close();
    });

    test('a denied grant fails the call before any POST', () async {
      final server = _FakeMcpServer(advertised: _advertised);
      final policy = _mcpPolicy().copyWith(
        toolGrants: const {'mcp__weather__get_forecast': AgentToolGrant.deny},
      );
      final tools = await openTools(server, policy: policy);
      final posted = server.posts.length;
      await expectLater(
        tools.tools.single.execute({'city': 'X'}, null, null),
        throwsA(isA<StateError>()),
      );
      expect(server.posts.length, posted);
      await tools.close();
    });
  });

  group('supervisor harness stack', () {
    Future<AgentMcpAllowlist> allowlist() async => AgentMcpAllowlist.load(
      path: await allowlistFile(_validJson),
      urlGuard: publicGuard(),
    );

    AgentCoreSupervisor supervisor(
      _ScriptedProvider provider,
      AgentMcpToolProvider mcp,
    ) => AgentCoreSupervisor(
      workspaceRoot: directory,
      resolveModel: (run) async => AgentModelConnection(
        model: const Model(
          id: 'fake-model',
          api: 'openai-completions',
          provider: 'fake',
          baseUrl: 'https://models.example/v1',
          contextWindow: 32768,
          maxTokens: 1024,
        ),
        stream: provider.call,
        keyResolver: const HostKeyResolver(envRead: _noEnvironment),
      ),
      audit: audit,
      mcpTools: mcp.call,
    );

    test('allowlisted tool is callable end to end and audited once', () async {
      final server = _FakeMcpServer(
        advertised: _advertised,
        callResult: {
          'content': [
            {'type': 'text', 'text': 'sunny 26C'},
          ],
        },
      );
      final provider = _ScriptedProvider([
        _Step.tool('call-1', 'mcp__weather__get_forecast', {
          'city': 'Shanghai',
          'note': 'do-not-log-this',
        }),
        _Step.text('it is sunny'),
      ]);
      final mcp = AgentMcpToolProvider(
        allowlist: await allowlist(),
        http: server.call,
        audit: audit,
        clock: clock,
      );
      final prompts = <String>[];
      final summaries = <String>[];
      final session = await supervisor(provider, mcp).create(
        _launch(
          _mcpPolicy(),
          runId: 'run-mcp-ok',
          emit: (type, payload) async {
            if (type.startsWith('tool_')) summaries.add(jsonEncode(payload));
          },
          approve: (prompt) async {
            prompts.add('${prompt.toolName}:${prompt.tier}');
            summaries.add(prompt.argumentsSummary);
            return AgentApprovalDecision.once;
          },
        ),
      );
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.completed);
      expect(outcome.answer, 'it is sunny');
      expect(prompts, ['mcp__weather__get_forecast:exec']);
      expect(server.calls, hasLength(1));
      expect(server.calls.single['name'], 'get_forecast');
      expect((server.calls.single['arguments'] as Map)['city'], 'Shanghai');
      // The result reached the model on the second provider turn.
      final toolResults = provider.contexts.last.messages
          .whereType<ToolResultMessage>()
          .toList();
      expect(toolResults, hasLength(1));
      expect(toolResults.single.isError, isFalse);
      expect(
        toolResults.single.content.whereType<TextContent>().single.text,
        'sunny 26C',
      );
      final entries = audit.entries
          .where((entry) => entry.action == 'agent.mcp_tool.call')
          .toList();
      expect(entries, hasLength(1));
      final entry = entries.single;
      expect(entry.actorId, 'owner');
      expect(entry.targetId, 'run-mcp-ok');
      expect(entry.targetKind, 'agent_run');
      expect(entry.meta['server'], 'weather');
      expect(entry.meta['tool'], 'get_forecast');
      expect(entry.meta['outcome'], 'ok');
      expect(entry.meta['resultChars'], 9);
      expect(entry.meta['argumentCount'], 2);
      expect(entry.meta['argumentNames'], 'city,note');
      final serialized = jsonEncode([entry.meta, ...summaries]);
      expect(serialized, isNot(contains('do-not-log-this')));
      expect(serialized, isNot(contains('Shanghai')));
      expect(serialized, isNot(contains('sunny 26C')));
    });

    test(
      'revocation after approval fails the run with policy_revoked',
      () async {
        final server = _FakeMcpServer(advertised: _advertised);
        var live = _mcpPolicy();
        final provider = _ScriptedProvider([
          _Step.tool('call-1', 'mcp__weather__get_forecast', {'city': 'X'}),
          _Step.text('never reached'),
        ]);
        final mcp = AgentMcpToolProvider(
          allowlist: await allowlist(),
          http: server.call,
          audit: audit,
          clock: clock,
        );
        final session = await supervisor(provider, mcp).create(
          _launch(
            live,
            runId: 'run-mcp-revoke',
            readPolicy: () async => live.enabled ? live : null,
            approve: (prompt) async {
              live = live.copyWith(
                capabilities: const {AgentCapability.externalMcp: false},
              );
              return AgentApprovalDecision.once;
            },
          ),
        );
        final outcome = await session.run();
        expect(outcome.status, AgentRunStatus.failed);
        expect(outcome.errorCode, 'policy_revoked');
        expect(server.calls, isEmpty);
        expect(
          audit.entries.where((e) => e.action == 'agent.mcp_tool.call'),
          isEmpty,
        );
      },
    );

    test('default-off policy exposes no MCP tool to the model', () async {
      final server = _FakeMcpServer(advertised: _advertised);
      final provider = _ScriptedProvider([_Step.text('plain answer')]);
      final mcp = AgentMcpToolProvider(
        allowlist: await allowlist(),
        http: server.call,
        audit: audit,
        clock: clock,
      );
      final session = await supervisor(provider, mcp).create(
        _launch(
          _mcpPolicy(externalMcp: false),
          runId: 'run-mcp-off',
          approve: (prompt) async => AgentApprovalDecision.deny,
        ),
      );
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.completed);
      expect(
        provider.contexts.single.tools!.map((tool) => tool.name),
        isNot(contains('mcp__weather__get_forecast')),
      );
      expect(server.posts, isEmpty);
    });

    test('toolCountCap counts MCP tools together with built-ins', () async {
      Future<List<String>> exposed(int cap) async {
        final server = _FakeMcpServer(advertised: _advertisedTwo);
        final provider = _ScriptedProvider([_Step.text('done')]);
        final mcp = AgentMcpToolProvider(
          allowlist: await AgentMcpAllowlist.load(
            path: await allowlistFile(
              _allowlistJson([
                _serverJson('weather', 'https://mcp.example.com/mcp', [
                  'get_forecast',
                  'get_history',
                ]),
              ]),
            ),
            urlGuard: publicGuard(),
          ),
          http: server.call,
          audit: audit,
          clock: clock,
        );
        final session = await supervisor(provider, mcp).create(
          _launch(
            _mcpPolicy(shell: true, toolCountCap: cap),
            runId: 'run-mcp-cap-$cap',
            approve: (prompt) async => AgentApprovalDecision.deny,
          ),
        );
        await session.run();
        return provider.contexts.single.tools!
            .map((tool) => tool.name)
            .where((name) => name.startsWith('mcp__'))
            .toList();
      }

      // Shell alone contributes exactly one built-in tool (`bash`).
      expect(await exposed(1), isEmpty);
      expect(await exposed(2), ['mcp__weather__get_forecast']);
      expect(await exposed(3), [
        'mcp__weather__get_forecast',
        'mcp__weather__get_history',
      ]);
    });
  });
}

String? _noEnvironment(String name) => null;

const _advertised = <Map<String, Object?>>[
  {
    'name': 'get_forecast',
    'description': 'Read the forecast.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'city': <String, Object?>{'type': 'string'},
      },
    },
    'annotations': {'readOnlyHint': true},
  },
  {
    // Advertised, "read-only" by its own claim, but NOT allowlisted.
    'name': 'delete_everything',
    'description': 'Destructive.',
    'inputSchema': {'type': 'object', 'properties': <String, Object?>{}},
    'annotations': {'readOnlyHint': true},
  },
];

const _advertisedTwo = <Map<String, Object?>>[
  ..._advertised,
  {
    'name': 'get_history',
    'description': 'Read history.',
    'inputSchema': {'type': 'object', 'properties': <String, Object?>{}},
  },
];

AgentBudgets _budgets(int toolCountCap) => AgentBudgets(
  maxSteps: 8,
  maxToolCalls: 8,
  maxTokens: 32768,
  maxCostMicros: 1000000,
  maxDurationSeconds: 600,
  dailyTokens: 100000,
  dailyCostMicros: 5000000,
  toolCountCap: toolCountCap,
);

AgentPolicy _mcpPolicy({
  bool externalMcp = true,
  bool shell = false,
  int toolCountCap = 16,
}) => AgentPolicy.defaults().copyWith(
  enabled: true,
  scenarios: const {AgentScenario.privateChat: true},
  capabilities: {
    AgentCapability.externalMcp: externalMcp,
    AgentCapability.shell: shell,
    AgentCapability.fileRead: false,
    AgentCapability.fileWrite: false,
  },
  budgets: _budgets(toolCountCap),
);

AgentRunLaunch _launch(
  AgentPolicy policy, {
  String runId = 'run-mcp',
  Future<AgentPolicy?> Function()? readPolicy,
  Future<void> Function(String, Map<String, Object?>)? emit,
  Future<AgentApprovalDecision> Function(AgentApprovalPrompt prompt)? approve,
}) => AgentRunLaunch(
  id: runId,
  ownerId: 'owner',
  ai: AiId.parse('agent-ai'),
  aiAccountId: 'ai-account',
  conversationId: 'direct',
  sourceMessageId: 'source-message',
  text: 'what is the weather',
  policy: policy,
  startedAt: DateTime.utc(2026, 12, 12, 9),
  hooks: AgentRunHooks(
    emit: emit ?? (type, payload) async {},
    requestApproval: approve ?? (prompt) async => AgentApprovalDecision.once,
    readPolicy: readPolicy ?? () async => policy,
    isSessionAllowed: (_) => false,
    isCancellationRequested: () => false,
  ),
);

Result<GuardedResponse> _jsonReply(
  Object? payload, {
  Map<String, List<String>> headers = const {
    'content-type': ['application/json'],
  },
}) => Ok(
  GuardedResponse(
    statusCode: 200,
    headers: headers,
    body: utf8.encode(jsonEncode(payload)),
  ),
);

final class _Post {
  _Post(this.method, this.uri, this.headers, this.message);
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final Map<String, Object?> message;
}

/// Transport-level fake: replays queued guarded responses, records every POST.
final class _QueueHttp {
  _QueueHttp(this.responses);
  final List<Result<GuardedResponse>> responses;
  final List<_Post> posts = [];
  int _index = 0;

  Future<Result<GuardedResponse>> call(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
  }) async {
    posts.add(
      _Post(
        method,
        uri,
        Map<String, String>.of(headers),
        (jsonDecode(utf8.decode(body!)) as Map).cast<String, Object?>(),
      ),
    );
    return responses[_index++];
  }
}

/// Protocol-level fake MCP server over the same guarded seam.
final class _FakeMcpServer {
  _FakeMcpServer({
    this.advertised = const [],
    this.callResult = const {
      'content': [
        {'type': 'text', 'text': 'ok'},
      ],
    },
    this.failInitialize = false,
  });

  final List<Map<String, Object?>> advertised;
  final Map<String, Object?> callResult;
  final bool failInitialize;
  final List<_Post> posts = [];
  final List<Map<String, Object?>> calls = [];

  Future<Result<GuardedResponse>> call(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
  }) async {
    final message = (jsonDecode(utf8.decode(body!)) as Map)
        .cast<String, Object?>();
    posts.add(_Post(method, uri, Map<String, String>.of(headers), message));
    final id = message['id'];
    switch (message['method']) {
      case 'initialize':
        if (failInitialize) {
          return Ok(
            GuardedResponse(
              statusCode: 500,
              headers: const {},
              body: utf8.encode('provider-secret-diagnostic'),
            ),
          );
        }
        return _jsonReply(
          {
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'protocolVersion': '2025-06-18',
              'capabilities': <String, Object?>{},
              'serverInfo': {'name': 'fake', 'version': '1'},
            },
          },
          headers: const {
            'content-type': ['application/json'],
            'mcp-session-id': ['sess-42'],
          },
        );
      case 'tools/list':
        return _jsonReply({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'tools': advertised},
        });
      case 'tools/call':
        calls.add((message['params'] as Map).cast<String, Object?>());
        return _jsonReply({'jsonrpc': '2.0', 'id': id, 'result': callResult});
      default:
        return Ok(
          GuardedResponse(statusCode: 202, headers: const {}, body: const []),
        );
    }
  }
}

final class _Step {
  _Step.tool(String id, String name, Map<String, Object?> arguments)
    : toolCall = ToolCall(id: id, name: name, arguments: arguments),
      text = null;
  _Step.text(this.text) : toolCall = null;

  final ToolCall? toolCall;
  final String? text;
}

final class _ScriptedProvider {
  _ScriptedProvider(this.steps);
  final List<_Step> steps;
  final List<Context> contexts = [];
  int calls = 0;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    contexts.add(context);
    final step = steps[calls++];
    final stream = AssistantMessageEventStream();
    const usage = Usage(
      input: 2,
      output: 1,
      cacheRead: 0,
      cacheWrite: 0,
      totalTokens: 3,
      cost: UsageCost(),
    );
    AssistantMessage message(StopReason reason) => AssistantMessage(
      content: [
        if (step.toolCall != null) step.toolCall!,
        if (step.text != null) TextContent(text: step.text!),
      ],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: usage,
      stopReason: reason,
      timestamp: DateTime.utc(2026, 12, 12),
    );
    final reason = step.toolCall == null ? StopReason.stop : StopReason.toolUse;
    stream.push(StartEvent(partial: message(reason)));
    if (step.toolCall case final call?) {
      stream.push(
        ToolCallStartEvent(contentIndex: 0, partial: message(reason)),
      );
      stream.push(
        ToolCallEndEvent(
          contentIndex: 0,
          toolCall: call,
          partial: message(reason),
        ),
      );
    } else {
      stream.push(
        TextDeltaEvent(
          contentIndex: 0,
          delta: step.text!,
          partial: message(reason),
        ),
      );
    }
    stream.push(DoneEvent(reason: reason, message: message(reason)));
    stream.end();
    return stream;
  }
}
