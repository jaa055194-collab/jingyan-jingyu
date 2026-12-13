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
const _redactedQueryValue = '[redacted]';

/// How deep nested URLs are sanitized before a value is masked outright.
const _maxNestedUrlDepth = 8;

/// How many percent-decoding layers are peeled before giving up.
const _maxDecodeRounds = 4;

/// Whether [unit] may continue a URL scheme (RFC 3986: ALPHA / DIGIT / +-. ).
bool _isSchemeUnit(int unit) =>
    (unit >= 0x41 && unit <= 0x5A) ||
    (unit >= 0x61 && unit <= 0x7A) ||
    (unit >= 0x30 && unit <= 0x39) ||
    unit == 0x2B ||
    unit == 0x2E ||
    unit == 0x2D;

/// Whether [unit] may start a URL scheme (RFC 3986: ALPHA).
bool _isSchemeLetter(int unit) =>
    (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A);

/// Whether [unit] may appear inside a URL-shaped run in prose.
bool _isUrlUnit(int unit) =>
    (unit >= 0x21 && unit <= 0x7E && !_isUrlDelimiter(unit)) || unit > 0x7F;

/// Characters that delimit a URL in surrounding prose. Square brackets and
/// parentheses are handled as balanced pairs by [_urlCandidateEnd], because
/// IPv6 literals and RFC 3986 paths legitimately contain them.
bool _isUrlDelimiter(int unit) =>
    unit == 0x22 || // "
    unit == 0x27 || // '
    unit == 0x3C || // <
    unit == 0x3E || // >
    unit == 0x5C || // \
    unit == 0x5E || // ^
    unit == 0x60 || // `
    unit == 0x7B || // {
    unit == 0x7D || // }
    unit == 0x7C; // |

/// Query keys whose value is a credential rather than search state.
///
/// Matching is on the normalized key (lowercase, punctuation removed), so
/// `access_token`, `X-Api-Key` and `clientSecret` all match, while words that
/// merely contain a key name (`tokenizer`, `monkey`) keep their value.
const _secretQueryKeys = {
  'token',
  'secret',
  'password',
  'passwd',
  'pwd',
  'apikey',
  'key',
  'auth',
  'authorization',
  'signature',
  'sig',
  'credentials',
  'code',
  'otp',
  'jwt',
  'bearer',
  'session',
  'sessionid',
};

/// Key suffixes that mark a secret even with a provider prefix.
const _secretQuerySuffixes = [
  'token',
  'secret',
  'password',
  'passwd',
  'apikey',
  'signature',
];

/// Whether [name] is one of the policy-gated web tools.
bool isAgentWebTool(String name) => name == 'web_search' || name == 'web_fetch';

/// Replaces every URL-shaped run in [text] with a redacted but still usable URL.
///
/// A requested URL can reach the model through harness text the tool did not
/// write — a page notice, a search snippet or a failure reason such as
/// `Failed to fetch <url>: HTTP 404`. The destination has to stay usable (a
/// search result reduced to its host cannot be fetched), so the scheme, host,
/// port, path and non-secret query parameters survive. The userinfo is
/// dropped, secret-shaped query values become `[redacted]` and the fragment is
/// removed, because a credential can ride in any of the three. A URL nested in
/// a path or a non-secret query value is sanitized again, so
/// `?url=https://evil/?token=secret` cannot hide behind an innocuous outer key.
String agentWebToolSafeText(String text, {int depth = 0}) {
  final buffer = StringBuffer();
  var copied = 0;
  var searchFrom = 0;
  while (true) {
    // Locate each `://` in one forward pass, then walk back over the scheme.
    // A regex over a long non-URL run would backtrack quadratically, and a
    // 64 KiB tool result must stay bounded.
    final schemeEnd = text.indexOf('://', searchFrom);
    if (schemeEnd < 0) {
      buffer.write(text.substring(copied));
      return buffer.toString();
    }
    var start = schemeEnd;
    while (start > 0 && _isSchemeUnit(text.codeUnitAt(start - 1))) {
      start--;
    }
    while (start < schemeEnd && !_isSchemeLetter(text.codeUnitAt(start))) {
      start++;
    }
    if (start >= schemeEnd) {
      searchFrom = schemeEnd + 3;
      continue;
    }
    final end = _urlCandidateEnd(text, schemeEnd + 3);
    final raw = text.substring(start, end);
    final url = _trimUrlTail(raw);
    final tail = raw.substring(url.length);
    buffer.write(text.substring(copied, start));
    buffer.write(_safeWebUrl(url, depth));
    buffer.write(tail);
    copied = end;
    searchFrom = end;
  }
}

/// The end of the URL-shaped run beginning after `://` at [authorityStart]:
/// the next hard delimiter. An unmatched `)` or `]` inside a path or query
/// cannot cut the run short — [_trimUrlTail] removes the sentence tail after
/// the whole run has been seen, so no secret query value escapes.
int _urlCandidateEnd(String text, int authorityStart) {
  var index = authorityStart;
  while (index < text.length && _isUrlUnit(text.codeUnitAt(index))) {
    index++;
  }
  return index;
}

/// Trims what belongs to the sentence around a URL from the end of [raw].
/// Trailing sentence punctuation always goes; a closing bracket goes only when
/// the candidate has more closers than openers, so balanced brackets (IPv6
/// hosts, RFC 3986 paths) stay inside the URL while a prose `)` or `]` at the
/// end of a sentence stays outside it.
String _trimUrlTail(String raw) {
  var end = raw.length;
  while (end > 0 && _isSentencePunctuation(raw.codeUnitAt(end - 1))) {
    end--;
  }
  var round = _countUnit(raw, 0x28) - _countUnit(raw, 0x29);
  var square = _countUnit(raw, 0x5B) - _countUnit(raw, 0x5D);
  while (end > 0) {
    final unit = raw.codeUnitAt(end - 1);
    if (unit == 0x29 && round < 0) {
      round++;
      end--;
    } else if (unit == 0x5D && square < 0) {
      square++;
      end--;
    } else {
      break;
    }
  }
  return raw.substring(0, end);
}

/// Whether [unit] is punctuation that ends the sentence around a URL.
bool _isSentencePunctuation(int unit) =>
    unit == 0x2E || // .
    unit == 0x2C || // ,
    unit == 0x3B || // ;
    unit == 0x3A || // :
    unit == 0x21 || // !
    unit == 0x3F; // ?

/// How often [unit] occurs in [text].
int _countUnit(String text, int unit) {
  var count = 0;
  for (var index = 0; index < text.length; index++) {
    if (text.codeUnitAt(index) == unit) count++;
  }
  return count;
}

/// Rewrites one absolute URL into its model-safe form.
String _safeWebUrl(String url, int depth) {
  final schemeEnd = url.indexOf('://');
  if (schemeEnd <= 0) return '[redacted-url]';
  final rest = url.substring(schemeEnd + 3);
  final authorityEnd = _authorityEnd(rest);
  final authority = rest.substring(0, authorityEnd);
  final remainder = rest.substring(authorityEnd);
  // The userinfo is everything before the last `@`; the host and port stay.
  final hostPort = authority.substring(authority.lastIndexOf('@') + 1);
  if (hostPort.isEmpty) return '[redacted-url]';
  final host = hostPort.length <= _maxHostChars
      ? hostPort
      : hostPort.substring(0, _maxHostChars);
  // A fragment can carry a token and never helps a fetch, so it is dropped.
  final fragmentStart = remainder.indexOf('#');
  final withoutFragment = fragmentStart < 0
      ? remainder
      : remainder.substring(0, fragmentStart);
  final queryStart = withoutFragment.indexOf('?');
  // A path can itself carry a nested URL (`/redirect/https://evil/?token=…`).
  final path = _safeNestedText(
    queryStart < 0 ? withoutFragment : withoutFragment.substring(0, queryStart),
    depth,
  );
  final query = queryStart < 0
      ? ''
      : _safeQuery(withoutFragment.substring(queryStart + 1), depth);
  return '${url.substring(0, schemeEnd)}://$host$path$query';
}

/// The index where the authority of [rest] ends and the path/query begins.
int _authorityEnd(String rest) {
  for (var index = 0; index < rest.length; index++) {
    final unit = rest.codeUnitAt(index);
    if (unit == 0x2F /* / */ || unit == 0x3F /* ? */ || unit == 0x23 /* # */) {
      return index;
    }
  }
  return rest.length;
}

/// Keeps the query, masking the values of credential-shaped keys and
/// sanitizing nested URLs inside the values that are kept.
String _safeQuery(String raw, int depth) {
  final kept = <String>[];
  for (final part in raw.split('&')) {
    if (part.isEmpty) continue;
    final equals = part.indexOf('=');
    if (equals < 0) {
      kept.add(_safeNestedText(part, depth));
      continue;
    }
    final key = part.substring(0, equals);
    if (!_isSecretQueryKey(key)) {
      kept.add('$key=${_safeNestedText(part.substring(equals + 1), depth)}');
    } else {
      // Idempotent: an already-masked value stays masked once, so a second
      // pass (wrapper + afterToolCall gate) cannot stack [redacted] markers.
      final value = part.substring(equals + 1);
      kept.add(
        value == _redactedQueryValue ? part : '$key=$_redactedQueryValue',
      );
    }
  }
  return kept.isEmpty ? '' : '?${kept.join('&')}';
}

/// Sanitizes text nested inside a URL: raw and percent-encoded nested URLs
/// alike, including double-encoded ones. Every decoding layer is peeled from
/// the ORIGINAL text and sanitized, so one value can carry plaintext, single-
/// and double-encoded URLs at once. A deeper layer that actually changed
/// supersedes the outer one, because it also covers what the outer layer could
/// not see. At the depth limit the whole run is masked instead of trusted.
String _safeNestedText(String text, int depth) {
  if (depth >= _maxNestedUrlDepth) return _redactedQueryValue;
  var output = agentWebToolSafeText(text, depth: depth + 1);
  var current = text;
  for (var round = 0; round < _maxDecodeRounds; round++) {
    if (!current.contains('%')) break;
    final String decoded;
    try {
      decoded = Uri.decodeComponent(current);
    } catch (_) {
      // An undecodable value cannot be shown to the model safely: mask it
      // rather than letting the raw (possibly secret) text through.
      return _redactedQueryValue;
    }
    if (decoded == current) break;
    current = decoded;
    final layerSafe = agentWebToolSafeText(current, depth: depth + 1);
    // Only a real change justifies showing the deeper decoded form, which
    // keeps the URL's slashes and path structure.
    if (layerSafe != current) output = layerSafe;
  }
  // Encoding still present after the peeling budget: fail closed instead of
  // trusting a value that may hide a further encoded secret.
  return current.contains('%') ? _redactedQueryValue : output;
}

/// Whether a query key names a credential, decoding every encoding layer.
bool _isSecretQueryKey(String rawKey) {
  var key = rawKey;
  for (var round = 0; round < _maxDecodeRounds; round++) {
    final String decoded;
    try {
      decoded = Uri.decodeComponent(key);
    } catch (_) {
      // An undecodable key cannot be shown to the model safely.
      return true;
    }
    if (decoded == key) break;
    key = decoded;
  }
  // A key that still carries escapes after the budget is not a normal key:
  // treat it as a credential rather than guessing it is safe to expose.
  if (key.contains('%')) return true;
  final normalized = key.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
  if (normalized.isEmpty) return false;
  if (_secretQueryKeys.contains(normalized)) return true;
  return _secretQuerySuffixes.any(normalized.endsWith);
}

/// The model-boundary gate for web tool results, composed as an
/// `afterToolCall` hook: every text block a web tool would hand the model is
/// sanitized, and the overrides an earlier hook already set (content, error
/// flag, early-termination hint) are preserved.
///
/// This mirrors the harness's own hook composition (`attachSpillHooks`,
/// `attachRedactionHooks`): an omitted field silently drops the prior hook's
/// verdict, so both flags are forwarded even when this gate rewrites content.
AfterToolCallResult? agentWebToolAfterResult(
  AfterToolCallContext context,
  AfterToolCallResult? prior,
) {
  if (!isAgentWebTool(context.toolCall.name)) return prior;
  return AfterToolCallResult(
    content: [
      for (final block in prior?.content ?? context.result.content)
        block is TextContent
            ? TextContent(text: agentWebToolSafeText(block.text))
            : block,
    ],
    isError: prior?.isError,
    terminate: prior?.terminate,
  );
}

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
      // Harness notices and snippets can quote the requested URL back, so every
      // URL-shaped run loses its userinfo, secret query values and fragment
      // before the model sees it.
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
