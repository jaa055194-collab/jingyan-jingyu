import 'package:client_flutter/features/official_agent/official_web_scripts.dart';
import 'package:flutter_test/flutter_test.dart';

/// Patterns that would mean the page script simulates input, presses a
/// control, submits a composer, sends a message or triggers a model call.
///
/// Every injected script is audited against this list: locating a session
/// only calls the documented open hooks; it must never type, click, dispatch
/// events or talk to the network.
final List<RegExp> _forbidden = <RegExp>[
  RegExp(r'dispatchEvent'),
  RegExp(r'execCommand'),
  RegExp(r'insertText'),
  RegExp(r'\bpaste\b', caseSensitive: false),
  RegExp(r'ClipboardEvent'),
  RegExp(r'KeyboardEvent'),
  RegExp(r'InputEvent'),
  RegExp(r'keydown|keyup|keypress'),
  RegExp(r'\.click\s*\('),
  RegExp(r'\bsubmit\s*\('),
  RegExp(r'form\.submit'),
  RegExp(r'\bsend\s*\('),
  RegExp(r'sendBeacon'),
  RegExp(r'new\s+MessageEvent'),
  RegExp(r'createEvent'),
  RegExp(r'fetch\s*\('),
  RegExp(r'XMLHttpRequest'),
  RegExp(r'WebSocket'),
  RegExp(r'localStorage\s*\.\s*setItem'),
  RegExp(r'localStorage\s*\.\s*removeItem'),
  RegExp(r'localStorage\s*\['),
  RegExp(r'sessionStorage'),
  RegExp(r'location\s*\.\s*href\s*='),
  RegExp(r'location\s*\.\s*assign'),
  RegExp(r'location\s*\.\s*replace\s*\('),
  RegExp(r'window\s*\.\s*open\s*\('),
  RegExp(r'history\s*\.\s*back\s*\('),
  RegExp(r'history\s*\.\s*go\s*\('),
];

/// The old state channel name is gone: everything reports on
/// `JingyuOfficialWebState`. `__jingyuOfficialWeb` (the trusted extension
/// object) is fine and distinct.
final RegExp _oldStateChannel = RegExp(r'JingyuOfficialWeb(?!State)');

List<String> _allScripts(OfficialWebScripts scripts) => <String>[
  scripts.pageContextScript(requestId: 'req-1', pageGeneration: 3),
  scripts.standaloneDocumentProbeScript(
    origin: 'http://127.0.0.1:9000',
    requestId: 'req-1',
    pageGeneration: 3,
  ),
  scripts.standaloneHomeProbeScript(localSessionId: 'local-1'),
  scripts.probeCapabilitiesScript(),
  scripts.probeStateScript(),
  scripts.openSessionScript('sess-1', requestId: 'req-1'),
  scripts.goBridgeOpenSessionScript('sess-1', requestId: 'req-1'),
  scripts.cleanUrlScript(),
  scripts.backProbeScript(),
  scripts.injectBridgeScript(),
];

void main() {
  const OfficialWebScripts scripts = OfficialWebScripts();

  group('safety audit: no input, no send, no model trigger', () {
    test('every script is an IIFE with no forbidden call', () {
      final List<String> all = _allScripts(scripts);
      expect(all, hasLength(10));
      for (final String script in all) {
        expect(script.trimLeft(), startsWith('(function(){'));
        expect(script.trimRight(), endsWith('})();'));
        for (final RegExp pattern in _forbidden) {
          expect(
            script.contains(pattern),
            isFalse,
            reason: 'script matched forbidden pattern ${pattern.pattern}:\n$script',
          );
        }
      }
    });

    test('no script uses the removed JingyuOfficialWeb channel', () {
      for (final String script in _allScripts(scripts)) {
        expect(_oldStateChannel.hasMatch(script), isFalse, reason: script);
      }
    });

    test('reports use the JingyuOfficialWebState JS bridge', () {
      for (final String script in <String>[
        scripts.probeCapabilitiesScript(),
        scripts.probeStateScript(),
        scripts.openSessionScript('sess-1', requestId: 'req-1'),
        scripts.goBridgeOpenSessionScript('sess-1', requestId: 'req-1'),
      ]) {
        expect(script.contains('window.JingyuOfficialWebState'), isTrue);
        expect(script.contains('postMessage'), isTrue);
        expect(script.contains('JSON.stringify'), isTrue);
      }
    });
  });

  group('pageContextScript', () {
    test('writes requestId and pageGeneration into window.__jingyuPage', () {
      final String script = scripts.pageContextScript(
        requestId: 'req-7',
        pageGeneration: 4,
      );
      expect(script, contains('window.__jingyuPage'));
      expect(script, contains('requestId: "req-7"'));
      expect(script, contains('pageGeneration: 4'));
      expect(script, isNot(contains('localStorage')));
    });

    test('escapes a hostile requestId instead of breaking out of the literal', () {
      final String script = scripts.pageContextScript(
        requestId: 'r"e\\q\n\u2028</script>',
        pageGeneration: 1,
      );
      expect(script, contains(r'"r\"e\\q\n'));
      expect(script, isNot(contains('</script>\n')));
      // The raw quote never appears unescaped inside the JS string literal.
      expect(script, isNot(contains('requestId: "r"e')));
    });
  });

  group('probeCapabilitiesScript', () {
    final String script = scripts.probeCapabilitiesScript();

    test('reports openSession and goBridge capabilities on the state channel', () {
      expect(script, contains("kind: 'capabilities'"));
      expect(script, contains('openSession: openSession'));
      expect(script, contains('goBridge: goBridge'));
      expect(script, contains('typeof ext.openSession'));
      expect(script, contains('typeof window.__dshAppOpen'));
      expect(script, contains('requestId: ctx.requestId'));
      expect(script, contains('pageGeneration: ctx.pageGeneration'));
    });

    test('only inspects the hooks; it never calls them', () {
      expect(script, isNot(contains('openSession(')));
      expect(script, isNot(contains('__dshAppOpen(')));
      expect(script, isNot(contains('openSession(sessionId')));
      expect(script, isNot(contains('localStorage')));
    });
  });

  group('probeStateScript', () {
    final String script = scripts.probeStateScript();

    test('prefers the trusted extension requestState/state hooks', () {
      expect(script, contains('window.__jingyuOfficialWeb'));
      expect(script, contains("typeof ext.requestState === 'function'"));
      expect(script, contains("typeof ext.state === 'function'"));
      expect(script, contains('request.call(ext)'));
      expect(script, contains('typeof result.then === \'function\''));
    });

    test('normalizes only the evidence fields from the extension', () {
      for (final String field in <String>[
        'requestId',
        'pageGeneration',
        'actualSessionId',
        'sessionGeneration',
        'workspaceReady',
        'historyReady',
        'observedBoundary',
      ]) {
        expect(script, contains(field), reason: field);
      }
      expect(script, contains("kind: 'state'"));
    });

    test('read-only fallback reads dsh.sessions.current and never claims readiness', () {
      expect(script, contains("window.localStorage.getItem('dsh.sessions.current')"));
      expect(script, contains('workspaceReady: false'));
      expect(script, contains('historyReady: false'));
      expect(script, contains('observedBoundary: 0'));
      // No DOM message counting and no composer/input probing.
      expect(script, isNot(contains('querySelector')));
      expect(script, isNot(contains('textarea')));
      expect(script, isNot(contains('contenteditable')));
      expect(script, isNot(contains('observedBoundary: 1')));
    });

    test('falls back only when the extension hooks are absent', () {
      final int hook = script.indexOf('if (request) {');
      final int fallback = script.indexOf('__jyPost(__jyFallbackState())');
      expect(hook, greaterThan(0));
      expect(fallback, greaterThan(hook));
      // The no-hook fallback runs after the `if (request)` branch closes-
      // specifically the defensive JSON-shaped read plus the final post.
      expect(script, contains('function __jyFallbackState()'));
    });

    test('extension state must carry its own ids and match the captured context', () {
      // The extension result is validated against the context captured when
      // the request was issued; it is never re-stamped from the page context.
      expect(script, contains('function __jyNormalizeState(value, ctx)'));
      expect(
        script,
        contains("if (typeof rid !== 'string' || rid !== ctx.requestId) return null;"),
      );
      expect(
        script,
        contains("if (typeof pg !== 'number' || !isFinite(pg)) return null;"),
      );
      expect(script, contains('if (pg !== ctx.pageGeneration) return null;'));
      expect(script, isNot(contains('? rid : ctx.requestId')));
      expect(script, isNot(contains('? Math.trunc(pg) : ctx.pageGeneration')));
      // A present-but-wrong id is dropped (null), not patched.
      expect(script, isNot(contains('__jyNormalizeState(value)')));
      expect(script, isNot(contains('__jyNormalizeState(result)')));
    });

    test('a late Promise result keeps the context captured when it was requested', () {
      final int report = script.indexOf('function __jyReportState()');
      final int captured = script.indexOf(
        'var ctx = __jyPageContext();',
        report,
      );
      final int called = script.indexOf('request.call(ext)');
      final int promise = script.indexOf('__jyNormalizeState(value, ctx)', called);
      final int sync = script.indexOf('__jyNormalizeState(result, ctx)', called);
      expect(report, greaterThan(0));
      expect(captured, greaterThan(report));
      expect(called, greaterThan(captured));
      expect(promise, greaterThan(called));
      expect(sync, greaterThan(called));
      // A missing/mistyped result is dropped outright: no fallback snapshot is
      // posted in its place (neither on resolve nor on reject).
      expect(script, isNot(contains('__jyPost(normalized || __jyFallbackState())')));
      expect(script, isNot(contains('function() { __jyPost(__jyFallbackState()); }')));
      expect(script, contains('if (normalized) __jyPost(normalized);'));
    });

    test('the read-only fallback still uses the current page context', () {
      final int fallback = script.indexOf('function __jyFallbackState()');
      final int report = script.indexOf('function __jyReportState()');
      expect(fallback, greaterThan(0));
      expect(report, greaterThan(fallback));
      final String body = script.substring(fallback, report);
      expect(body, contains('var ctx = __jyPageContext();'));
      expect(body, contains('requestId: ctx.requestId'));
      expect(body, contains('pageGeneration: ctx.pageGeneration'));
      expect(body, contains('workspaceReady: false'));
      expect(body, contains('historyReady: false'));
    });
  });

  group('openSessionScript', () {
    final String script = scripts.openSessionScript(
      'sess-1',
      requestId: 'req-2',
    );

    test('calls only the trusted extension openSession(id, requestId)', () {
      expect(script, contains('ext.openSession(sessionId, requestId)'));
      expect(script, contains('var sessionId = "sess-1";'));
      expect(script, contains('var requestId = "req-2";'));
      expect(script, contains('window.__jingyuOfficialWeb'));
    });

    test('reports failures and success on the state channel with the request id', () {
      expect(script, contains("kind: 'openResult'"));
      expect(script, contains('ok: false'));
      expect(script, contains("step: 'session'"));
      expect(script, contains("via: 'openSession'"));
      expect(script, contains('ok: true'));
      expect(script, contains('requestId: requestId'));
      expect(script, contains("failed('session')"));
      expect(script, contains("failed('unavailable')"));
    });

    test('never takes the Go bridge path and never writes storage', () {
      expect(script, isNot(contains('__dshAppOpen')));
      expect(script, isNot(contains('DshAppOpen')));
      expect(script, isNot(contains('DshAppState')));
      expect(script, isNot(contains('localStorage')));
    });

    test('falls back to the page context requestId when none is passed', () {
      final String defaulted = scripts.openSessionScript('sess-1');
      expect(defaulted, contains('var requestId = "";'));
      expect(
        defaulted,
        contains('if (!requestId) { requestId = __jyPageContext().requestId; }'),
      );
    });

    test('escapes session ids with quotes, newlines and backslashes', () {
      final String hostile = scripts.openSessionScript(
        'a"b\nc\\d</script>',
        requestId: 'req"1',
      );
      expect(hostile, contains(r'"a\"b\nc\\d</script>"'));
      expect(hostile, isNot(contains('\na"b')));
      expect(hostile, contains(r'"req\"1"'));
    });
  });

  group('goBridgeOpenSessionScript', () {
    final String script = scripts.goBridgeOpenSessionScript(
      'sess-1',
      requestId: 'req-3',
    );

    test('calls only window.__dshAppOpen({session})', () {
      expect(script, contains('window.__dshAppOpen'));
      expect(script, contains('open({ session: sessionId })'));
      expect(script, contains('var sessionId = "sess-1";'));
      expect(script, contains('var requestId = "req-3";'));
      // The Go bridge performs its own hop: no direct storage edit.
      expect(script, isNot(contains('localStorage')));
    });

    test('never calls the trusted extension openSession', () {
      expect(script, isNot(contains('__jingyuOfficialWeb')));
      expect(script, isNot(contains('openSession(')));
      expect(script, isNot(contains('.openSession')));
      expect(script, isNot(contains('via: \'openSession\'')));
    });

    test('reports missing/exception/failed results with via goBridge', () {
      expect(script, contains("kind: 'openResult'"));
      expect(script, contains('ok: false'));
      expect(script, contains("step: 'bridge'"));
      expect(script, contains("via: 'goBridge'"));
      expect(script, contains("failed('bridge')"));
      expect(script, contains("failed('unavailable')"));
      expect(script, contains('value === false'));
    });

    test('lets the bridge report its own success on DshAppOpen', () {
      // No success openResult from this script: DshAppOpen is authoritative,
      // so a Go-bridge selection never looks like readiness evidence.
      expect(script, isNot(contains('ok: true')));
    });
  });

  test('standalone probe keeps stale roster labels and unrelated ids private', () {
    final script = scripts.standaloneHomeProbeScript(localSessionId: 'local-1');
    expect(script, contains('!staleRoster'));
    expect(script, contains('label.length === 71'));
    final report = script.substring(script.lastIndexOf('__jyPost({'));
    expect(report, contains('hasBoundMain: hasBoundMain'));
    expect(report, contains('visibleSessionId: visibleSessionId'));
    expect(report, isNot(contains('label')));
    expect(report, isNot(contains('staleRoster')));
    expect(report, isNot(contains('textContent')));
    expect(report, isNot(contains('bound,')));
  });

  group('cleanUrlScript', () {
    final String script = scripts.cleanUrlScript();

    test('removes only the token query parameter with replaceState', () {
      expect(script, contains('window.history.replaceState'));
      expect(script, contains("name === 'token'"));
      expect(script, contains('loc.pathname'));
      expect(script, contains('loc.hash'));
      expect(script, contains('loc.search'));
      expect(script, isNot(contains("name === 'tab'")));
    });

    test('does not navigate, reload or touch storage', () {
      expect(script, isNot(contains('location.href')));
      expect(script, isNot(contains('location.replace')));
      expect(script, isNot(contains('location.reload')));
      expect(script, isNot(contains('localStorage')));
      expect(script, isNot(contains('history.back')));
    });
  });

  group('backProbeScript', () {
    final String script = scripts.backProbeScript();

    test('only calls the optional extension handleBack hook', () {
      expect(script, contains('window.__jingyuOfficialWeb'));
      expect(script, contains("typeof ext.handleBack !== 'function'"));
      expect(script, contains('ext.handleBack() === true'));
      expect(script, contains('return false;'));
    });

    test('does not use Web history or input', () {
      expect(script, isNot(contains('history')));
      expect(script, isNot(contains('localStorage')));
    });
  });

  group('injectBridgeScript', () {
    final String script = scripts.injectBridgeScript();

    test('installs a read-only watcher that re-runs the state probe', () {
      expect(script, contains('__jyBridgeWatchInstalled'));
      expect(script, contains("addEventListener('storage'"));
      expect(script, contains("addEventListener('popstate'"));
      expect(script, contains("addEventListener('hashchange'"));
      expect(script, contains('MutationObserver'));
      expect(script, contains('window.__jyProbeState'));
      expect(script, contains('setTimeout'));
    });

    test('never listens for typing/clicking or posts user messages', () {
      expect(script, isNot(contains('keydown')));
      expect(script, isNot(contains('input')));
      expect(script, isNot(contains('click')));
      expect(script, isNot(contains('__jyPost')));
      expect(script, isNot(contains('postMessage')));
    });
  });

  group('locate scripts stay on one path per request', () {
    test('no script calls both openSession and __dshAppOpen', () {
      final String open = scripts.openSessionScript('sess-1', requestId: 'r');
      final String bridge = scripts.goBridgeOpenSessionScript(
        'sess-1',
        requestId: 'r',
      );
      final bool openCallsExtension = open.contains('ext.openSession(');
      final bool openCallsBridge = open.contains('__dshAppOpen');
      final bool bridgeCallsExtension = bridge.contains('ext.openSession(');
      final bool bridgeCallsBridge = bridge.contains('__dshAppOpen');
      expect(openCallsExtension, isTrue);
      expect(openCallsBridge, isFalse);
      expect(bridgeCallsExtension, isFalse);
      expect(bridgeCallsBridge, isTrue);
    });

    test('no script writes localStorage or opens a network request', () {
      for (final String script in _allScripts(scripts)) {
        expect(script, isNot(contains('setItem')));
        expect(script, isNot(contains('removeItem')));
        expect(script, isNot(contains('clear(')));
        expect(script, isNot(contains('fetch(')));
        expect(script, isNot(contains('XMLHttpRequest')));
        expect(script, isNot(contains('WebSocket')));
        expect(script, isNot(contains('sendBeacon')));
      }
    });
  });

  group('generated scripts are syntactically balanced', () {
    test('braces and parentheses balance and every catch closes a try', () {
      // The scripts only run inside the page, where a missing brace surfaces
      // as a runtime SyntaxError ("Unexpected token 'catch'") and silently
      // skips the probe. Guard the shape of every generated script here.
      for (final String script in _allScripts(scripts)) {
        int braces = 0;
        int parens = 0;
        // Braces inside string literals (`text.charAt(0) === '{'`) are not code.
        String? quote;
        bool escaped = false;
        for (final int unit in script.codeUnits) {
          final String ch = String.fromCharCode(unit);
          if (quote != null) {
            if (escaped) {
              escaped = false;
            } else if (ch == r'\') {
              escaped = true;
            } else if (ch == quote) {
              quote = null;
            }
            continue;
          }
          if (ch == "'" || ch == '"' || ch == '`') {
            quote = ch;
            continue;
          }
          if (ch == '{') {
            braces++;
          } else if (ch == '}') {
            braces--;
          } else if (ch == '(') {
            parens++;
          } else if (ch == ')') {
            parens--;
          }
          expect(braces, greaterThanOrEqualTo(0));
          expect(parens, greaterThanOrEqualTo(0));
        }
        expect(quote, isNull, reason: 'unterminated string literal');
        expect(braces, 0, reason: 'unbalanced braces');
        expect(parens, 0, reason: 'unbalanced parentheses');

        int index = script.indexOf('catch');
        while (index >= 0) {
          final String before = script.substring(0, index).trimRight();
          expect(
            before.endsWith('}'),
            isTrue,
            reason: 'every catch must close a try block',
          );
          index = script.indexOf('catch', index + 5);
        }
      }
    });
  });
}
