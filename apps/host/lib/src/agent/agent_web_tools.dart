/// P4-w1: the policy-gated harness web tools for the private-chat agent.
///
/// `AgentCapability.web` is the only switch. When it is armed the supervisor
/// registers the two harness tools that need no third-party search key —
/// `web_search` over the keyless DuckDuckGo HTML endpoint, and `web_fetch` for
/// one page — and when it is off it registers neither.
///
/// Every outbound byte still rides `GuardedHttpTransport`: per-request DNS
/// resolution, private/loopback/link-local rejection, redirects refused, a
/// response byte cap and a fixed timeout. The tools are given no
/// `SecretsStore`, so the keyed Brave/Tavily providers can never be selected
/// and no new credential path exists. Results are capped at
/// [_maxResultChars]; the supervisor keeps their bodies and arguments out of
/// run events and audit rows.
library;

import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

import '../security/guarded_http.dart';

const _maxResponseBytes = 1024 * 1024;
const _maxResultChars = 16 * 1024;
const _maxHostChars = 128;

/// An absolute URL-shaped run: a scheme, `://`, then everything up to the
/// first character that cannot appear inside a URL.
final _urlPattern = RegExp(
  r'''[A-Za-z][A-Za-z0-9+.\-]*://[^\s<>"'`\[\]{}()\\^|]+''',
);

/// Punctuation that ends the sentence around a URL rather than the URL.
final _urlTrailingPunctuation = RegExp(r'[.,;:!?]+$');

/// Whether [name] is one of the policy-gated web tools.
bool isAgentWebTool(String name) => name == 'web_search' || name == 'web_fetch';

/// Replaces every URL-shaped run in [text] with its bare, bounded host.
///
/// A requested URL can reach the model through harness text the tool did not
/// write — a page notice, a search snippet or a failure reason such as
/// `Failed to fetch <url>: HTTP 404`. Reducing each run to its host drops the
/// userinfo, path, query and fragment, so no secret carried in a URL survives
/// the model boundary.
String agentWebToolSafeText(String text) => text.replaceAllMapped(
  _urlPattern,
  (match) {
    final raw = match[0]!;
    final url = raw.replaceFirst(_urlTrailingPunctuation, '');
    final tail = raw.substring(url.length);
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) return '[redacted-url]$tail';
    final bounded = host.length <= _maxHostChars
        ? host
        : host.substring(0, _maxHostChars);
    return '$bounded$tail';
  },
);

/// Body-free argument projection. Fetch keeps only the destination host, the
/// egress decision the owner approves; search keeps only the query length.
String agentWebToolArgumentsSummary(String tool, Map<String, dynamic> args) {
  if (tool == 'web_fetch') {
    final raw = args['url'];
    final host = raw is String ? Uri.tryParse(raw)?.host : null;
    return jsonEncode({
      'tool': tool,
      'host': host == null || host.isEmpty ? '[invalid]' : host.toLowerCase(),
    });
  }
  final query = args['query'];
  return jsonEncode({
    'tool': tool,
    'queryChars': query is String ? query.length : 0,
  });
}

/// Body-free result projection: tool, error flag and character count only.
String agentWebToolResultSummary(
  String tool,
  ToolExecutionResult result,
  bool isError,
) {
  var chars = 0;
  for (final block in result.content) {
    if (block is TextContent) chars += block.text.length;
  }
  return jsonEncode({'tool': tool, 'isError': isError, 'resultChars': chars});
}

/// Use the harness factories without a file environment: the built-in bundle
/// otherwise gives the read-tier fetch tool a full HTML/ZIP capture path.
List<AgentTool> agentWebTools({GuardedHttpTransport? transport}) {
  final config = WebSearchConfig(
    providers: const ['duckduckgo'], // Brave and Tavily require separate keys.
    httpClient: _GuardedWebClient(
      transport ?? GuardedHttpTransport(maxResponseBytes: _maxResponseBytes),
    ),
    maxFetchBytes: _maxResponseBytes,
    maxFetchChars: _maxResultChars,
    // One approved fetch is one request to the approved destination.
    siteHandlers: const [],
  );
  return [
    _readOnly(webSearchTool(config: config)),
    _readOnly(webFetchTool(config: config)),
  ];
}

AgentTool _readOnly(AgentTool tool) {
  final fetch = tool.name == 'web_fetch';
  return AgentTool(
    name: tool.name,
    label: tool.label,
    tier: tool.tier,
    description: fetch
        ? 'Fetch a public HTTP(S) page as untrusted Markdown or text.'
        : 'Search DuckDuckGo for untrusted titles, URLs and snippets.',
    parameters: fetch
        ? const {
            'type': 'object',
            'properties': {'url': {'type': 'string'}},
            'required': ['url'],
            'additionalProperties': false,
          }
        : tool.parameters,
    execute: (arguments, cancelToken, _) async {
      if (fetch && arguments.containsKey('full')) {
        throw StateError('Full page capture is unavailable');
      }
      final ToolExecutionResult result;
      try {
        result = await tool.execute(arguments, cancelToken, null);
      } catch (_) {
        cancelToken?.throwIfCancelled();
        // The upstream errors can include URL userinfo, queries or bodies.
        throw StateError('Web request blocked or unavailable');
      }
      cancelToken?.throwIfCancelled();
      // Harness notices and snippets can quote the requested URL back, so the
      // URL-shaped runs are reduced to their host before the model sees them.
      final text = agentWebToolSafeText(
        result.content.whereType<TextContent>().map((b) => b.text).join(),
      );
      // Search limits result count, not title or URL size; fetch may append
      // notices after truncation. Bound both at the model boundary.
      if (text.length <= _maxResultChars) return ToolExecutionResult.text(text);
      return ToolExecutionResult.text(
        '${String.fromCharCodes(text.runes.take(_maxResultChars - 20))}\n[truncated]',
      );
    },
  );
}

/// Adapt the harness's package:http client to the host's DNS-pinned transport.
/// It rejects mixed/private DNS answers and all redirects before returning.
final class _GuardedWebClient extends http.BaseClient {
  _GuardedWebClient(this._transport);
  final GuardedHttpTransport _transport;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final search =
        request.method == 'POST' && request.url == Uri.parse(duckDuckGoHtmlUrl);
    if ((!search && request.method != 'GET') ||
        _transport.allowedLocalPorts.isNotEmpty) {
      throw http.ClientException('Web request blocked');
    }
    final body = await request.finalize().toBytes();
    final result = await _transport.request(
      request.method,
      request.url,
      headers: {
        for (final header in request.headers.entries)
          if (const {
            'user-agent',
            'accept',
            'accept-language',
            'content-type',
            'referer',
          }.contains(header.key.toLowerCase()))
            header.key: header.value,
      },
      body: search ? body : null,
    );
    final response = result.valueOrNull;
    if (response == null ||
        response.statusCode < 200 ||
        response.statusCode >= 300 ||
        response.body.length > _maxResponseBytes) {
      throw http.ClientException('Web request blocked or unavailable');
    }
    return http.StreamedResponse(
      Stream.value(response.body),
      response.statusCode,
      request: request,
      headers: {
        if (response.headers['content-type'] case final types?)
          'content-type': types.join(', '),
      },
    );
  }
}
