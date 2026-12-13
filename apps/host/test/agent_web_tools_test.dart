import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_web_tools.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:test/test.dart';

const _page = 'http://public.example/private-path?section=sensitive-query';
const _search = 'private search question';
const _body = 'Private page body';
const _snippet = 'Private search snippet';

// Only replace the socket (including the search endpoint's TLS connection).
// The real transport still checks DNS, pins the address and handles HTTP.
final class _FixtureConnector implements PinnedConnector {
  _FixtureConnector(this.port);
  final int port;
  final addresses = <String>[];

  @override
  Future<ConnectionTask<Socket>> startConnect(
    InternetAddress address,
    int port, {
    String? secureHost,
    SecurityContext? context,
  }) {
    addresses.add(address.address);
    return Socket.startConnect(InternetAddress.loopbackIPv4, this.port);
  }
}

void main() {
  late Directory workspace;
  late AgentPolicy policy;
  late InMemoryAuditLog audit;
  late List<AgentApprovalPrompt> approvals;
  late List<Map<String, Object?>> events;
  late List<String> hosts;
  late List<HttpRequest> requests;
  late _FixtureConnector connector;
  late _Model model;
  late String searchForm;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('agent-web-');
    policy = AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
      capabilities: const {AgentCapability.web: true, AgentCapability.shell: false},
    );
    audit = InMemoryAuditLog(clock: FakeClock(DateTime.utc(2026, 12, 13)));
    approvals = [];
    events = [];
    hosts = [];
    requests = [];
    searchForm = '';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await workspace.delete(recursive: true);
    });
    connector = _FixtureConnector(server.port);
    server.listen((request) async {
      requests.add(request);
      final response = request.response;
      response.headers.contentType = ContentType.html;
      switch (request.uri.path) {
        case '/html/':
          searchForm = await utf8.decoder.bind(request).join();
          response.write('<div class="result"><a class="result__a" '
              'href="https://public.example/page">Example Page</a>'
              '<span class="result__snippet">$_snippet</span></div>');
        case '/private-path':
          response.write('<h1>Example</h1><p>$_body</p>');
        case '/long':
          response.write('<p>${'a' * 65536}end-of-page</p>');
        case '/empty':
          response.contentLength = 0;
        case '/redirect':
          response.statusCode = HttpStatus.found;
          response.headers.set('location', 'http://127.0.0.1/secret');
        default:
          response.statusCode = HttpStatus.notFound;
          response.write('private-error-body');
      }
      await response.close();
    });
  });

  Future<AgentRunOutcome> run(
    List<ToolCall> calls, {
    AgentApprovalDecision Function()? decide,
  }) async {
    model = _Model(calls);
    final supervisor = AgentCoreSupervisor(
      workspaceRoot: workspace,
      webTransport: GuardedHttpTransport(
        connector: connector,
        resolver: (host) async {
          hosts.add(host);
          return [
            InternetAddress('203.0.113.9'),
            if (host == 'mixed.example') InternetAddress.loopbackIPv4,
          ];
        },
      ),
      audit: audit,
      resolveModel: (_) async => AgentModelConnection(
        model: const Model(
          id: 'fake-model',
          api: 'openai-completions',
          provider: 'fake',
          baseUrl: 'https://models.example/v1',
          contextWindow: 32768,
          maxTokens: 1024,
        ),
        stream: model.call,
        keyResolver: HostKeyResolver(envRead: (_) => null),
      ),
    );
    final session = await supervisor.create(AgentRunLaunch(
      id: 'web-run',
      ownerId: 'owner',
      ai: AiId.parse('agent-ai'),
      aiAccountId: 'ai-account',
      conversationId: 'direct',
      sourceMessageId: 'source-message',
      text: 'use the available tools',
      policy: policy,
      startedAt: DateTime.utc(2026, 12, 13),
      hooks: AgentRunHooks(
        emit: (type, payload) async => events.add({'type': type, ...payload}),
        requestApproval: (prompt) async {
          approvals.add(prompt);
          return decide?.call() ?? AgentApprovalDecision.once;
        },
        readPolicy: () async => policy,
        isSessionAllowed: (_) => false,
        isCancellationRequested: () => false,
      ),
    ));
    return session.run();
  }

  ToolCall fetch(String url, {String id = 'fetch'}) =>
      ToolCall(id: id, name: 'web_fetch', arguments: {'url': url});
  ToolCall search() => ToolCall(
    id: 'search', name: 'web_search', arguments: {'query': _search},
  );

  group('agentWebToolSafeText', () {
    test('keeps the destination and masks only secret-shaped parts', () {
      expect(
        agentWebToolSafeText(
          'see http://user:pw@public.example/empty?token=private-marker'
          '&section=weather#private-fragment.',
        ),
        'see http://public.example/empty?token=[redacted]&section=weather.',
      );
    });

    test('provider-prefixed secret keys are masked, ordinary keys kept', () {
      // Assembled at runtime so the assertion never depends on how a literal
      // secret-looking value is stored in this source file.
      const query =
          'access_token=one&X-Api-Key=two&client_secret=three'
          '&monkey=4&tokenizer=5';
      final safe = agentWebToolSafeText('https://public.example/page?$query');
      expect(
        safe,
        'https://public.example/page?access_token=[redacted]'
        '&X-Api-Key=[redacted]&client_secret=[redacted]&monkey=4&tokenizer=5',
      );
    });

    test('the port survives and userinfo is dropped without a path', () {
      expect(
        agentWebToolSafeText('http://user:pw@public.example:8080'),
        'http://public.example:8080',
      );
    });

    test('a URL without an authority is replaced outright', () {
      expect(
        agentWebToolSafeText('open file:///etc/passwd now'),
        'open [redacted-url] now',
      );
    });
  });

  test('IPv6 literals keep the destination and mask the token', () {
    expect(
      agentWebToolSafeText(
        'see https://[2606:4700:4700::1111]/path?token=private-marker.',
      ),
      'see https://[2606:4700:4700::1111]/path?token=[redacted].',
    );
  });

  test('userinfo before an IPv6 host cannot leak the token', () {
    expect(
      agentWebToolSafeText(
        'https://private-marker:pw@[2606:4700:4700::1111]/path'
        '?token=private-marker',
      ),
      'https://[2606:4700:4700::1111]/path?token=[redacted]',
    );
  });

  test('parentheses in a URL path do not expose the token', () {
    expect(
      agentWebToolSafeText(
        'https://public.example/foo(bar)/page?token=private-marker',
      ),
      'https://public.example/foo(bar)/page?token=[redacted]',
    );
  });

  test('sentence parentheses stay outside the URL', () {
    expect(
      agentWebToolSafeText(
        '(see https://public.example/page?token=private-marker)',
      ),
      '(see https://public.example/page?token=[redacted])',
    );
  });

  test('an unpaired closing parenthesis cannot hide a secret query', () {
    expect(
      agentWebToolSafeText(
        'https://public.example/page?x=a)&token=private-marker',
      ),
      'https://public.example/page?x=a)&token=[redacted]',
    );
  });

  test('an unpaired closing bracket cannot hide a secret query', () {
    expect(
      agentWebToolSafeText(
        'https://public.example/a]b?token=private-marker',
      ),
      'https://public.example/a]b?token=[redacted]',
    );
  });

  test('a nested URL in a non-secret query value cannot hide a secret', () {
    expect(
      agentWebToolSafeText(
        'https://public.example/page'
        '?url=https://evil.example/?token=private-marker',
      ),
      'https://public.example/page'
      '?url=https://evil.example/?token=[redacted]',
    );
  });

  test('a percent-encoded nested URL cannot hide a secret', () {
    final safe = agentWebToolSafeText(
      'https://public.example/page'
      '?next=https%3A%2F%2Fevil.example%2F%3Ftoken%3Dprivate-marker',
    );
    expect(safe, isNot(contains('private-marker')));
    expect(safe, contains('next='));
  });

  test('a nested URL in a path cannot hide a secret', () {
    final safe = agentWebToolSafeText(
      'https://public.example/redirect/https://evil.example/?token=private-marker',
    );
    expect(safe, isNot(contains('private-marker')));
  });

  test('plaintext and encoded nested URLs in one value are both sanitized', () {
    final safe = agentWebToolSafeText(
      'https://public.example/page'
      '?next=https://u:p@safe.example/path,'
      'https%3A%2F%2Fevil.example%2F%3Ftoken%3Dprivate-marker',
    );
    expect(safe, isNot(contains('private-marker')));
  });

  test('a percent-encoded nested URL in a path cannot hide a secret', () {
    final safe = agentWebToolSafeText(
      'https://public.example/redirect/'
      'https%3A%2F%2Fevil.example%2F%3Ftoken%3Dprivate-marker',
    );
    expect(safe, isNot(contains('private-marker')));
  });

  test('a double-encoded nested URL cannot hide a secret', () {
    final safe = agentWebToolSafeText(
      'https://public.example/page'
      '?next=https%253A%2F%2Fevil.example%2F%253Ftoken%253Dprivate-marker',
    );
    expect(safe, isNot(contains('private-marker')));
  });

  test('a double-encoded secret query key cannot hide a secret', () {
    final safe = agentWebToolSafeText(
      'https://public.example/page?%2574oken=private-marker',
    );
    expect(safe, isNot(contains('private-marker')));
  });

  test('an invalid percent escape fails closed instead of leaking', () {
    final safe = agentWebToolSafeText(
      'https://public.example/page?next=abc%ZZtoken%3Dprivate-marker',
    );
    expect(safe, isNot(contains('private-marker')));
  });

  test('encoding beyond the peeling budget fails closed', () {
    var nested = 'https://evil.example/?token=private-marker';
    for (var round = 0; round < 5; round++) {
      nested = Uri.encodeComponent(nested);
    }
    final safe = agentWebToolSafeText(
      'https://public.example/page?next=$nested',
    );
    expect(safe, isNot(contains('private-marker')));
  });

  test('redaction is idempotent', () {
    const input =
        'see https://private-marker@public.example/foo(bar)/page'
        '?token=private-marker&section=weather#private-fragment.';
    final once = agentWebToolSafeText(input);
    expect(agentWebToolSafeText(once), once);
  });

  test('a long non-URL run cannot make redaction quadratic', () {
    // An unterminated scheme-looking prefix plus non-URL text must stay linear.
    final input = 'a' * 65536;
    final stopwatch = Stopwatch()..start();
    expect(agentWebToolSafeText(input), input);
    stopwatch.stop();
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('many links in one snippet are all redacted', () {
    final links = [
      for (var index = 0; index < 200; index++)
        'https://public.example/page$index?token=private-marker',
    ].join(' ');
    final safe = agentWebToolSafeText(links);
    expect(safe, isNot(contains('private-marker')));
    expect(RegExp(r'token=\[redacted\]').allMatches(safe), hasLength(200));
  });

  // A minimal afterToolCall context: only the tool name and the result text
  // matter to the model-boundary gate.
  AfterToolCallContext afterContext(String tool, String text) =>
      AfterToolCallContext(
        assistantMessage: AssistantMessage(
          content: const [],
          api: 'openai-completions',
          provider: 'fake',
          model: 'fake-model',
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.utc(2026, 12, 13),
        ),
        toolCall: ToolCall(id: 'call-1', name: tool, arguments: const {}),
        result: ToolExecutionResult.text(text),
        isError: false,
        context: Context(messages: const []),
      );

  test('the afterToolCall gate keeps an earlier hook\'s verdicts', () {
    final gate = agentWebToolAfterResult(
      afterContext(
        'web_fetch',
        'Failed to fetch http://private-marker@public.example/path?token=value',
      ),
      const AfterToolCallResult(isError: true, terminate: true),
    );
    expect(gate, isNotNull);
    final text = gate!.content!
        .whereType<TextContent>()
        .map((block) => block.text)
        .join();
    expect(
      text,
      'Failed to fetch http://public.example/path?token=[redacted]',
    );
    // A prior hook's error flag and termination hint survive the rewrite.
    expect(gate.isError, isTrue);
    expect(gate.terminate, isTrue);
  });

  test('the afterToolCall gate leaves non-web tools to the earlier hook', () {
    const prior = AfterToolCallResult(isError: true);
    expect(
      agentWebToolAfterResult(afterContext('bash', 'ok'), prior),
      same(prior),
    );
    expect(agentWebToolAfterResult(afterContext('bash', 'ok'), null), isNull);
  });

  test('web off removes both schemas and rejects a stale call', () async {
    policy = policy.copyWith(capabilities: const {AgentCapability.web: false});
    await run([fetch(_page)]);
    expect(model.tools.first, isEmpty);
    expect(approvals, isEmpty);
    expect(events.where((e) => e['type'] == 'tool_running'), isEmpty);
    expect(hosts, isEmpty);
  });

  test('web on: approved keyless search and fetch reach the model only', () async {
    final outcome = await run([search(), fetch(_page)]);
    expect(outcome.status, AgentRunStatus.completed);
    expect(model.tools.first, unorderedEquals(['web_search', 'web_fetch']));
    expect(approvals.map((p) => (p.toolName, p.tier)), [
      ('web_search', 'read'), ('web_fetch', 'read'),
    ]);
    expect(hosts, ['html.duckduckgo.com', 'public.example']);
    expect(requests.map((r) => r.method), ['POST', 'GET']);
    expect(Uri.splitQueryString(searchForm)['q'], _search);
    for (final request in requests) {
      expect(request.headers['authorization'], isNull);
      expect(request.headers['cookie'], isNull);
    }
    expect(model.results['search'], contains(_snippet));
    // A result URL keeps its scheme, host and path: a host-only rendering
    // would leave the model unable to fetch the page it was told about.
    expect(model.results['search'], contains('https://public.example/page'));
    expect(model.results['fetch'], contains(_body));
    expect(audit.entries.where((e) => e.meta['toolName'] == 'web_fetch'), isNotEmpty);
    final logs = jsonEncode([
      events,
      for (final row in audit.entries) [row.action, row.targetId, row.meta],
    ]);
    for (final marker in [_body, _snippet, _search, 'private-path', 'sensitive-query']) {
      expect(logs, isNot(contains(marker)));
    }
  });

  test('guard blocks literal or mixed DNS private targets before connection', () async {
    await run([fetch('http://169.254.169.254/'), fetch('http://mixed.example/', id: 'mixed')]);
    expect(hosts, ['mixed.example']);
    expect(connector.addresses, isEmpty);
    expect(model.errors, {'fetch', 'mixed'});
  });

  test('redirects and failed requests never echo sensitive URL or body', () async {
    await run([
      fetch('http://public.example/redirect'),
      fetch('http://private-marker@public.example/path', id: 'userinfo'),
      fetch('http://public.example/missing?token=private-marker', id: 'error'),
    ]);
    expect(requests.first.uri.path, '/redirect');
    expect(requests.any((r) => r.uri.path == '/secret'), isFalse);
    expect(model.errors, {'fetch', 'userinfo', 'error'});
    final exposed = '${model.results}${jsonEncode(events)}${audit.entries.map((row) => row.meta)}';
    expect(exposed, isNot(contains('private-marker')));
    expect(exposed, isNot(contains('private-error-body')));
  });

  test('a harness notice cannot echo the requested URL', () async {
    await run([fetch('http://public.example/empty?token=private-marker')]);
    expect(requests.single.uri.path, '/empty');
    expect(model.errors, isEmpty);
    // The harness renders "[No readable content at <url>]" for an empty page.
    // The notice keeps the destination usable but masks the secret value.
    expect(
      model.results['fetch'],
      contains('http://public.example/empty?token=[redacted]'),
    );
    final exposed = '${model.results}${jsonEncode(events)}${audit.entries.map((row) => row.meta)}';
    expect(exposed, isNot(contains('private-marker')));
  });

  test('a rejected web call cannot echo its raw arguments', () async {
    await run([
      ToolCall(id: 'invalid', name: 'web_fetch', arguments: {
        'url': ['http://private-marker@public.example/path'],
      }),
    ]);
    expect(model.errors, contains('invalid'));
    expect(hosts, isEmpty);
    // The validator's error still shows the destination, without the userinfo.
    expect(model.results['invalid'], contains('http://public.example/path'));
    final exposed = '${model.results}${jsonEncode(events)}${audit.entries.map((row) => row.meta)}';
    expect(exposed, isNot(contains('private-marker')));
  });

  test('fetch is bounded and cannot opt into file capture', () async {
    await run([
      fetch('http://public.example/long'),
      ToolCall(id: 'capture', name: 'web_fetch', arguments: {'url': _page, 'full': 'zip'}),
    ]);
    expect(model.results['fetch'], startsWith('aaaa'));
    expect(model.results['fetch']!.length, lessThanOrEqualTo(16500));
    expect(model.results['fetch'], isNot(contains('end-of-page')));
    expect(model.errors, contains('capture'));
    expect(requests, hasLength(1));
  });

  test('one spare slot cannot expose a two-tool family', () async {
    policy = policy.copyWith(
      capabilities: const {AgentCapability.shell: true, AgentCapability.fileRead: true},
      budgets: AgentBudgets.parse({...policy.budgets.toJson(), 'toolCountCap': 4}),
    );
    await run([]);
    expect(model.tools.first, unorderedEquals(['bash', 'read', 'ls']));
  });

  test('web calls share the per-run tool-call budget', () async {
    policy = policy.copyWith(
      budgets: AgentBudgets.parse({...policy.budgets.toJson(), 'maxToolCalls': 1}),
    );
    final outcome = await run([fetch(_page), search()]);
    expect(outcome.errorCode, 'budget_exhausted');
    expect(approvals, hasLength(1));
    expect(hosts, ['public.example']);
  });

  test('approval denial prevents search egress', () async {
    await run([search()], decide: () => AgentApprovalDecision.deny);
    expect(approvals, hasLength(1));
    expect(model.errors, contains('search'));
    expect(hosts, isEmpty);
  });

  test('switch revocation during approval stops an already queued fetch', () async {
    final outcome = await run([fetch(_page)], decide: () {
      policy = policy.copyWith(capabilities: const {AgentCapability.web: false});
      return AgentApprovalDecision.once;
    });
    expect(outcome.errorCode, 'policy_revoked');
    expect(events.where((e) => e['type'] == 'tool_running'), isEmpty);
    expect(hosts, isEmpty);
  });
}

class _Model {
  _Model(this.calls);
  final List<ToolCall> calls;
  final tools = <List<String>>[];
  final results = <String, String>{};
  final errors = <String>{};

  AssistantMessageEventStream call(Model model, Context context, {CancelToken? cancelToken}) {
    for (final result in context.messages.whereType<ToolResultMessage>()) {
      results[result.toolCallId] = result.content.whereType<TextContent>().map((b) => b.text).join();
      if (result.isError) errors.add(result.toolCallId);
    }
    final next = tools.length < calls.length ? calls[tools.length] : null;
    tools.add([for (final tool in context.tools ?? const <Tool>[]) tool.name]);
    final reason = next == null ? StopReason.stop : StopReason.toolUse;
    final message = AssistantMessage(
      content: [next ?? TextContent(text: 'done')],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: const Usage(input: 2, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 3, cost: UsageCost()),
      stopReason: reason,
      timestamp: DateTime.utc(2026, 12, 13),
    );
    final stream = AssistantMessageEventStream()..push(StartEvent(partial: message));
    if (next != null) {
      stream.push(ToolCallStartEvent(contentIndex: 0, partial: message));
      stream.push(ToolCallEndEvent(contentIndex: 0, toolCall: next, partial: message));
    } else {
      stream.push(TextDeltaEvent(contentIndex: 0, delta: 'done', partial: message));
    }
    return stream..push(DoneEvent(reason: reason, message: message))..end();
  }
}
