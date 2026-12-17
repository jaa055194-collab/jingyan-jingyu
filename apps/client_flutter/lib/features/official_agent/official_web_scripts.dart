import 'dart:convert';

/// JavaScript injected into the official DSH page shell (R3/G2).
///
/// Every script is read-only or calls exactly one documented open hook: the
/// trusted client extension `window.__jingyuOfficialWeb.openSession(id,
/// requestId)` (preferred) or the Go bridge `window.__dshAppOpen({session})`
/// (fallback, only chosen when the extension is confirmed absent). Nothing
/// here types into the page, dispatches input/keyboard events, submits a
/// composer, creates a user message or triggers a model request. The page
/// reports back over the `JingyuOfficialWebState` JS bridge object; the Go
/// bridge reports over `DshAppOpen` / `DshAppState`.
///
/// The private integration (trusted extension + Go bridge) is not part of
/// this repository: this file is the public contract those scripts plug into.
class OfficialWebScripts {
  const OfficialWebScripts();

  /// JS bridge object / channel for state, locate results and capabilities.
  static const String stateChannel = 'JingyuOfficialWebState';

  /// Go bridge open-result channel.
  static const String goOpenChannel = 'DshAppOpen';

  /// Go bridge current-session channel.
  static const String goStateChannel = 'DshAppState';

  /// Global the controller writes before probing so callbacks can be tied to
  /// the current locate request / page generation.
  static const String pageContextGlobal = '__jingyuPage';

  static const String _postHelper = r'''
  function __jyPost(payload) {
    try {
      var bridge = window.JingyuOfficialWebState;
      if (bridge && typeof bridge.postMessage === 'function') {
        bridge.postMessage(JSON.stringify(payload));
        return true;
      }
    } catch (e) {}
    return false;
  }
''';

  static const String _pageContextHelper = r'''
  function __jyPageContext() {
    try {
      var page = window.__jingyuPage;
      if (page && typeof page === 'object') {
        return {
          requestId: typeof page.requestId === 'string' && page.requestId.length > 0 ? page.requestId : null,
          pageGeneration: typeof page.pageGeneration === 'number' && isFinite(page.pageGeneration) ? Math.trunc(page.pageGeneration) : null
        };
      }
    } catch (e) {}
    return { requestId: null, pageGeneration: null };
  }
''';

  /// Writes `window.__jingyuPage = {requestId, pageGeneration}`. The trusted
  /// extension echoes these on every state / locate result so callbacks from
  /// an older request or page can be ignored as stale.
  String pageContextScript({
    required String requestId,
    required int pageGeneration,
  }) {
    final id = jsonEncode(requestId);
    return '''
(function(){
  try {
    window.$pageContextGlobal = { requestId: $id, pageGeneration: $pageGeneration };
  } catch (e) {}
})();
''';
  }

  /// Reports whether the trusted extension (`openSession`) and the Go bridge
  /// (`__dshAppOpen`) are available on the current page.
  String probeCapabilitiesScript() =>
      '''
(function(){
$_postHelper$_pageContextHelper
  try {
    var ext = window.__jingyuOfficialWeb;
    var ctx = __jyPageContext();
    var openSession = !!(ext && typeof ext.openSession === 'function');
    var goBridge = typeof window.__dshAppOpen === 'function';
    __jyPost({
      kind: 'capabilities',
      openSession: openSession,
      goBridge: goBridge,
      requestId: ctx.requestId,
      pageGeneration: ctx.pageGeneration
    });
  } catch (e) {}
})();
''';

  /// Reports the page's actual state.
  ///
  /// With the trusted extension the script prefers `requestState()` and then
  /// `state()`; the extension may also push its own state on
  /// `JingyuOfficialWebState`. Without the extension the read-only fallback
  /// only reads `localStorage['dsh.sessions.current']`; it never claims
  /// `workspaceReady` / `historyReady` (the shell must stay masked and end in
  /// the retry page instead of revealing an unproven page).
  String probeStateScript() =>
      '''
(function(){
$_postHelper$_pageContextHelper
  // Extension results must carry their own requestId + pageGeneration and
  // match the context captured when the request was issued. A missing,
  // mistyped or foreign id is dropped (null, nothing is posted): the current
  // page context is never used to patch up a state coming from the trusted
  // extension, so a late result from an older request can never be relabelled
  // as if it belonged to the current one.
  function __jyNormalizeState(value, ctx) {
    if (!value || typeof value !== 'object') return null;
    if (!ctx || typeof ctx.requestId !== 'string' || ctx.requestId.length === 0) return null;
    if (typeof ctx.pageGeneration !== 'number' || !isFinite(ctx.pageGeneration)) return null;
    var rid = value.requestId;
    if (typeof rid !== 'string' || rid !== ctx.requestId) return null;
    var pg = value.pageGeneration;
    if (typeof pg !== 'number' || !isFinite(pg)) return null;
    pg = Math.trunc(pg);
    if (pg !== ctx.pageGeneration) return null;
    var out = { kind: 'state', requestId: rid, pageGeneration: pg };
    if (typeof value.actualSessionId === 'string' && value.actualSessionId.trim().length > 0) {
      out.actualSessionId = value.actualSessionId.trim();
    }
    if (typeof value.sessionGeneration === 'number' && isFinite(value.sessionGeneration)) {
      out.sessionGeneration = Math.trunc(value.sessionGeneration);
    }
    out.workspaceReady = value.workspaceReady === true;
    out.historyReady = value.historyReady === true;
    if (typeof value.observedBoundary === 'number' && isFinite(value.observedBoundary)) {
      out.observedBoundary = Math.trunc(value.observedBoundary);
    }
    return out;
  }
  function __jyFallbackState() {
    var ctx = __jyPageContext();
    var out = {
      kind: 'state',
      requestId: ctx.requestId,
      pageGeneration: ctx.pageGeneration,
      workspaceReady: false,
      historyReady: false,
      observedBoundary: 0
    };
    var session = null;
    try {
      var raw = window.localStorage.getItem('dsh.sessions.current');
      if (raw !== null && raw !== undefined) {
        var text = String(raw).trim();
        if (text.charAt(0) === '{') {
          try {
            var parsed = JSON.parse(text);
            if (parsed && typeof parsed.session === 'string') session = parsed.session;
            else if (parsed && typeof parsed.id === 'string') session = parsed.id;
            else if (parsed && typeof parsed.sessionId === 'string') session = parsed.sessionId;
          } catch (e) { session = null; }
        } else if (text.charAt(0) === '"') {
          try {
            var unquoted = JSON.parse(text);
            if (typeof unquoted === 'string') session = unquoted;
          } catch (e) { session = text; }
        } else {
          session = text;
        }
      }
    } catch (e) { session = null; }
    if (typeof session === 'string' && session.trim().length > 0) {
      out.actualSessionId = session.trim();
    }
    return out;
  }
  function __jyReportState() {
    // Capture the page context at call time. A Promise result is validated
    // against this captured context only; a late result from an older request
    // therefore keeps its old ids (and is ignored by the controller as stale)
    // instead of being rewritten as if it belonged to the current request.
    var ctx = __jyPageContext();
    try {
      var ext = window.__jingyuOfficialWeb;
      var request = ext && typeof ext.requestState === 'function'
        ? ext.requestState
        : (ext && typeof ext.state === 'function' ? ext.state : null);
      if (request) {
        var result = request.call(ext);
        if (result && typeof result.then === 'function') {
          result.then(function(value) {
            var normalized = __jyNormalizeState(value, ctx);
            if (normalized) __jyPost(normalized);
          }, function() { /* rejected: nothing trustworthy to report */ });
          return;
        }
        if (result && typeof result === 'object') {
          var normalized = __jyNormalizeState(result, ctx);
          if (normalized) __jyPost(normalized);
          return;
        }
        return;
      }
      __jyPost(__jyFallbackState());
    } catch (e) {
      __jyPost(__jyFallbackState());
    }
  }
  window.__jyProbeState = __jyReportState;
  __jyReportState();
})();
''';

  /// Locates [sessionId] through the trusted extension only. Never touches the
  /// Go bridge, never writes storage and never simulates input.
  String openSessionScript(String sessionId, {String requestId = ''}) {
    final id = jsonEncode(sessionId);
    final rid = jsonEncode(requestId);
    return '''
(function(){
$_postHelper$_pageContextHelper
  var sessionId = $id;
  var requestId = $rid;
  if (!requestId) { requestId = __jyPageContext().requestId; }
  var pageGeneration = __jyPageContext().pageGeneration;
  function failed(reason) {
    __jyPost({ kind: 'openResult', requestId: requestId, pageGeneration: pageGeneration, ok: false, step: 'session', via: 'openSession', reason: reason });
  }
  function done(value) {
    if (value === false || (value && typeof value === 'object' && value.ok === false)) {
      failed('session');
      return;
    }
    __jyPost({ kind: 'openResult', requestId: requestId, pageGeneration: pageGeneration, ok: true, step: 'session', via: 'openSession' });
  }
  try {
    var ext = window.__jingyuOfficialWeb;
    if (!ext || typeof ext.openSession !== 'function') {
      failed('unavailable');
      return;
    }
    var result = ext.openSession(sessionId, requestId);
    if (result && typeof result.then === 'function') {
      result.then(function(v) { done(v); }, function() { failed('session'); });
    } else {
      done(result);
    }
  } catch (e) {
    failed('session');
  }
})();
''';
  }

  /// Fallback locate through the Go bridge only (`window.__dshAppOpen`).
  ///
  /// The script never calls the trusted extension, never writes
  /// `localStorage` (the Go bridge performs its own hop) and never simulates
  /// input. Success is reported by the bridge itself on `DshAppOpen`; only
  /// missing/exception/failure is reported on `JingyuOfficialWebState`.
  String goBridgeOpenSessionScript(String sessionId, {String requestId = ''}) {
    final id = jsonEncode(sessionId);
    final rid = jsonEncode(requestId);
    return '''
(function(){
$_postHelper$_pageContextHelper
  var sessionId = $id;
  var requestId = $rid;
  if (!requestId) { requestId = __jyPageContext().requestId; }
  var pageGeneration = __jyPageContext().pageGeneration;
  function failed(reason) {
    __jyPost({ kind: 'openResult', requestId: requestId, pageGeneration: pageGeneration, ok: false, step: 'bridge', via: 'goBridge', reason: reason });
  }
  function done(value) {
    if (value === false || (value && typeof value === 'object' && value.ok === false)) {
      failed('bridge');
    }
  }
  try {
    var open = window.__dshAppOpen;
    if (typeof open !== 'function') {
      failed('unavailable');
      return;
    }
    var result = open({ session: sessionId });
    if (result && typeof result.then === 'function') {
      result.then(done, function() { failed('bridge'); });
    } else {
      done(result);
    }
  } catch (e) {
    failed('bridge');
  }
})();
''';
  }

  /// Removes the launch `token` query parameter after authentication landed,
  /// keeping the same-origin path, other query parameters and the hash.
  String cleanUrlScript() => r'''
(function(){
  try {
    var loc = window.location;
    if (!loc || !loc.search || loc.search.length < 2) return;
    var parts = loc.search.replace(/^\?/, '').split('&');
    var kept = [];
    var changed = false;
    for (var i = 0; i < parts.length; i++) {
      var part = parts[i];
      if (part.length === 0) continue;
      var name = part.split('=')[0];
      if (name === 'token') {
        changed = true;
        continue;
      }
      kept.push(part);
    }
    if (!changed) return;
    var query = kept.join('&');
    var next = loc.pathname + (query.length > 0 ? '?' + query : '') + loc.hash;
    window.history.replaceState(window.history.state, document.title || '', next);
  } catch (e) {}
})();
''';

  /// Returns `true` when the optional trusted hook consumed one back press
  /// (closed an in-page modal/popup); the native shell consumes the back in
  /// that case. Never navigates history and never simulates input.
  String backProbeScript() => r'''
(function(){
  try {
    var ext = window.__jingyuOfficialWeb;
    if (!ext || typeof ext.handleBack !== 'function') return false;
    return ext.handleBack() === true;
  } catch (e) {
    return false;
  }
})();
''';

  /// Optional read-only watcher: re-reports state when storage, history or the
  /// page DOM changes. It only calls the same state probe as
  /// [probeStateScript] (installed as `window.__jyProbeState`); it never
  /// interacts with the composer, keyboard or any control.
  String injectBridgeScript() => r'''
(function(){
  try {
    if (window.__jyBridgeWatchInstalled) return;
    window.__jyBridgeWatchInstalled = true;
    var timer = null;
    function schedule() {
      if (timer !== null) return;
      timer = setTimeout(function() {
        timer = null;
        try {
          if (typeof window.__jyProbeState === 'function') window.__jyProbeState();
        } catch (e) {}
      }, 250);
    }
    window.addEventListener('storage', schedule);
    window.addEventListener('popstate', schedule);
    window.addEventListener('hashchange', schedule);
    window.addEventListener('pageshow', schedule);
    if (typeof MutationObserver === 'function' && document.documentElement) {
      var observer = new MutationObserver(function() { schedule(); });
      observer.observe(document.documentElement, { childList: true, subtree: true });
    }
  } catch (e) {}
})();
''';
}
