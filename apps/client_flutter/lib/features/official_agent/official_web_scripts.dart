import 'dart:convert';

/// JavaScript injected into the official DSH page shell (R3/G2).
///
/// Host-bound scripts are read-only or call one documented open hook: the
/// trusted client extension `window.__jingyuOfficialWeb.openSession(id,
/// requestId)` (preferred) or the Go bridge `window.__dshAppOpen({session})`
/// (fallback, only chosen when the extension is confirmed absent). Nothing
/// here types into the page, dispatches input/keyboard events, submits a
/// composer, creates a user message or triggers a model request. The page
/// reports back over the `JingyuOfficialWebState` JS bridge object; the Go
/// bridge reports over `DshAppOpen` / `DshAppState`.
///
/// The private integration (trusted extension + Go bridge) is not part of
/// this repository. The isolated local web build also supports DSH Go's
/// single stored-selection navigation, without its general-purpose hooks.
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

  /// A slow subresource can delay Android's PageFinished even after the DSH
  /// shell has mounted. This probe only starts the normal document checks.
  /// It cannot make a page ready or release the mask.
  String standaloneDocumentProbeScript({
    required String origin,
    required String requestId,
    required int pageGeneration,
  }) {
    final expectedOrigin = jsonEncode(origin);
    final request = jsonEncode(requestId);
    return '''
(function(){
$_postHelper
  try {
    var url = new URL(window.location.href);
    if (url.origin !== $expectedOrigin || url.searchParams.has('token') ||
        window.__jingyuPage || document.readyState === 'loading') return;
    var root = document.getElementById('root');
    if (!root || !root.querySelector('[data-slot="sidebar"], [data-conversation-content], [data-slot="main"]')) return;
    __jyPost({ kind: 'standaloneDocument', requestId: $request,
      pageGeneration: $pageGeneration });
  } catch (e) {}
})();
''';
  }

  /// Read-only proof for a standalone local-only DSH home page. It reports
  /// structural facts only (loaded document, enabled interactive controls and
  /// whether the launch token was removed); no page text, URL, storage value
  /// or unrelated session id is included. For an explicit local selection,
  /// only the matching visible conversation can confirm the target.
  /// The controller maps these facts onto the
  /// common page readiness evidence only after the current runtime/token have
  /// already been verified.
  String standaloneHomeProbeScript({String? localSessionId}) {
    final requested = jsonEncode(localSessionId);
    return '''
(function(){
$_postHelper$_pageContextHelper
  function report() {
    var ctx = __jyPageContext();
    var root = null;
    try {
      root = document.getElementById('root') || document.querySelector('main') || document.body;
    } catch (e) { root = null; }
    var loaded = false;
    try {
      loaded = document.readyState === 'interactive' || document.readyState === 'complete';
    } catch (e) { loaded = false; }
    var interactive = false;
    try {
      interactive = !!(root && root.children && root.children.length > 0 && root.querySelector(
        'textarea:not([disabled]), input:not([disabled]), [contenteditable="true"], button:not([disabled]), a[href], [role="button"]:not([aria-disabled="true"])'
      ));
    } catch (e) { interactive = false; }
    var tokenCleared = false;
    try {
      var url = new URL(window.location.href);
      tokenCleared = !url.searchParams.has('token');
    } catch (e) { tokenCleared = false; }
    var target = $requested;
    var visibleSessionId = null;
    var hasBoundMain = false;
    if (target && root) {
      try {
        // The first-run notice is portaled outside #root and temporarily
        // marks the entire app inert. Leave it for the user to acknowledge.
        // Only the inert flag on the root may be explained by that notice. An
        // inactive conversation, another modal or a hidden tab is not proof.
        var notice = false;
        if (root.id === 'root' && root.inert) {
          var dialogs = document.querySelectorAll('[role="dialog"][aria-modal="true"]');
          var dialog = dialogs.length === 1 ? dialogs[0] : null;
          notice = !!(dialog && dialog.matches('body > [role="presentation"] > [role="dialog"]') &&
            !dialog.closest('[hidden], [inert], [aria-hidden="true"]') &&
            dialog.getClientRects().length && getComputedStyle(dialog).visibility === 'visible' &&
            dialog.querySelector('h2[tabindex="-1"]') && dialog.querySelector('p') &&
            dialog.querySelectorAll('button').length === 1 && dialog.querySelector('button:enabled') &&
            !dialog.querySelector('input, textarea, select, [contenteditable], [role="textbox"]'));
        }
        var views = root.querySelectorAll('[data-conversation-content][data-conversation-variant="main"]');
        var visible = [];
        for (var i = 0; i < views.length; ++i) {
          var view = views[i];
          var inert = view.closest('[inert]');
          if ((inert && !(inert === root && notice)) ||
              view.closest('[hidden], [aria-hidden="true"]') ||
              !view.getClientRects().length || getComputedStyle(view).visibility !== 'visible') continue;
          visible.push(view);
        }
        if (visible.length === 1) {
          var bound = visible[0].getAttribute('data-conversation-session');
          hasBoundMain = !!(bound && bound.trim());
          if (bound === target) {
            // A retained home can receive the repaired selection before it
            // knows the newly registered name. Use the same one-shot restore
            // to refresh that roster. No label or preset id leaves the page.
            var staleRoster = Array.prototype.some.call(
              visible[0].querySelectorAll('button'), function(button) {
                if (!button.getClientRects().length || button.closest('[hidden], [aria-hidden="true"]') ||
                    getComputedStyle(button).visibility !== 'visible') return false;
                var label = (button.textContent || '').trim();
                return label.length === 71 && /^jingyu-[a-f0-9]{64}/.test(label);
              });
            if (!staleRoster) visibleSessionId = target;
          }
        }
      } catch (e) {}
    }
    __jyPost({
      kind: 'standaloneHome',
      requestId: ctx.requestId,
      pageGeneration: ctx.pageGeneration,
      pageLoaded: loaded,
      interactive: interactive,
      tokenCleared: tokenCleared,
      hasBoundMain: hasBoundMain,
      visibleSessionId: visibleSessionId
    });
  }
  window.__jyProbeStandaloneHome = report;
  report();
})();
''';
  }

  /// The web distribution does not include the Go app's __dshAppOpen hook.
  /// Its workspace service restores {sessionId} from dsh.sessions.current at
  /// boot. Follow the Go app's one-hop protocol only for a verified local
  /// selection. No session id or launch credential goes into the URL.
  String restoreLocalSessionScript(
    String sessionId, {
    required String requestId,
    required int pageGeneration,
    required String origin,
  }) {
    final id = jsonEncode(sessionId);
    final request = jsonEncode(requestId);
    final expectedOrigin = jsonEncode(origin);
    return '''
(function(){
$_postHelper$_pageContextHelper
  var sessionId = $id;
  var ctx = __jyPageContext();
  if (ctx.requestId !== $request || ctx.pageGeneration !== $pageGeneration) return;
  try {
    var url = new URL(window.location.href);
    if (url.origin !== $expectedOrigin || url.searchParams.has('token')) return;
    window.localStorage.setItem('dsh.sessions.current', JSON.stringify({ sessionId: sessionId }));
    url.searchParams.set('dsh-go-hop', String(Date.now()));
    window.location.replace(url.toString());
  } catch (e) {
    __jyPost({ kind: 'openResult', via: 'localRestore', ok: false,
      requestId: ctx.requestId, pageGeneration: ctx.pageGeneration });
  }
})();
''';
  }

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

  /// R3/G7 official-settings allowlist enforcement injected into the page.
  ///
  /// The [policy] map is the machine-readable snapshot produced by
  /// `OfficialSettingsPolicy.toJson()` (entries with `visibility`
  /// `hidden`/`disabled` + `deepLink`, and the `routes` decision table). The
  /// script is self-contained and idempotent:
  ///
  ///  * page elements tagged with `data-settings-id` / `data-settings-entry`
  ///    of a managed entry are hidden (`hidden`, `aria-hidden`,
  ///    `display:none`) or disabled (`aria-disabled`, `tabindex=-1`,
  ///    `pointer-events:none`) per the policy visibility; the data attributes
  ///    are the DOM contract the trusted/private wrapper exposes (the private
  ///    DOM is not part of this repository);
  ///  * click on a managed entry or on a link/`data-settings-route` control of
  ///    a `/settings/...` route that the policy does not allow is cancelled and
  ///    reported as `settingsBlocked`; SPA `history.pushState` /
  ///    `replaceState` and `popstate` navigations to a managed or unknown
  ///    `/settings/...` route are refused (the previous allowed URL is
  ///    restored) and reported;
  ///  * a `MutationObserver` re-applies the rules to later DOM (list rendered
  ///    after load); re-evaluating this script after a page reload only updates
  ///    the policy and re-applies it (listeners installed once via
  ///    `window.__jingyuSettingsPolicyInstalled`);
  ///  * every report goes over the existing `JingyuOfficialWebState` bridge
  ///    with the current `window.__jingyuPage` request/page context so the
  ///    controller can drop stale reports;
  ///  * it never touches the composer, keyboard or any input, never writes
  ///    storage and never makes a network request.
  ///
  /// Known limitations (reported, not silently skipped): a direct
  /// `location.assign`/`location.href` navigation and a `window.open` popup to
  /// a managed route cannot be intercepted from injected JS without touching
  /// the forbidden-input surface; markup that exposes no `data-settings-*`
  /// attribute and no link/`data-settings-route` for an entry cannot be
  /// hidden/disabled from the public side. The native `OfficialWebRules.kt`
  /// shouldOverrideUrlLoading policy and the trusted extension stay the
  /// enforcement for those paths; the controller additionally refuses any
  /// `settingsBlocked` report and any direct-route request through
  /// [OfficialWebScripts.settingsRouteIsAllowed].
  String settingsPolicyScript(Map<String, Object?> policy) {
    final policyJson = jsonEncode(policy);
    return '''
(function(){
$_postHelper$_pageContextHelper
  var root = window;
  var doc = document;
  var SETTINGS_PREFIX = '/settings';
  root.__jingyuOfficialSettingsPolicy = $policyJson;
  function currentPolicy() {
    var value = root.__jingyuOfficialSettingsPolicy;
    return value && typeof value === 'object' ? value : {};
  }
  function withPageContext(payload) {
    var ctx = __jyPageContext();
    if (ctx && typeof ctx.requestId === 'string' && ctx.requestId.length > 0) {
      payload.requestId = ctx.requestId;
    }
    if (ctx && typeof ctx.pageGeneration === 'number' && isFinite(ctx.pageGeneration)) {
      payload.pageGeneration = ctx.pageGeneration;
    }
    return payload;
  }
  function report(kind, route, entryId, reason) {
    var payload = { kind: kind };
    if (typeof route === 'string' && route.length > 0) payload.route = route;
    if (typeof entryId === 'string' && entryId.length > 0) payload.entryId = entryId;
    if (typeof reason === 'string' && reason.length > 0) payload.reason = reason;
    __jyPost(withPageContext(payload));
  }
  function normalizePath(value) {
    if (typeof value !== 'string' || value.length === 0) return null;
    var path = value;
    while (path.length > 1 && path.charAt(path.length - 1) === '/') path = path.slice(0, -1);
    return path;
  }
  function isSettingsPath(path) {
    return path === SETTINGS_PREFIX ||
      (typeof path === 'string' && path.indexOf(SETTINGS_PREFIX + '/') === 0);
  }
  function settingsPathFromUrl(raw) {
    if (typeof raw !== 'string' || raw.length === 0) return null;
    try {
      var resolved = new URL(raw, root.location.origin);
      if (resolved.hostname !== root.location.hostname ||
          resolved.protocol !== root.location.protocol ||
          (resolved.port || '') !== (root.location.port || '')) return null;
      var path = normalizePath(resolved.pathname);
      return isSettingsPath(path) ? path : null;
    } catch (e) {
      return null;
    }
  }
  function routeDecision(path) {
    var routes = currentPolicy().routes;
    if (!routes || typeof routes !== 'object') return null;
    var decision = Object.prototype.hasOwnProperty.call(routes, path)
      ? routes[path]
      : null;
    if (!decision || typeof decision.kind !== 'string') return null;
    return decision;
  }
  function blockForPath(path, source) {
    if (!isSettingsPath(path)) return null;
    var decision = routeDecision(path);
    if (decision && decision.kind === 'allowed') return null;
    return {
      route: path,
      reason: source,
      kind: decision ? decision.kind : 'unknown',
      deepLink: decision && typeof decision.deepLink === 'string' ? decision.deepLink : null
    };
  }
  function entryById(id) {
    if (typeof id !== 'string' || id.length === 0) return null;
    var entries = currentPolicy().entries;
    if (!entries || typeof entries.length !== 'number') return null;
    for (var i = 0; i < entries.length; i++) {
      var entry = entries[i];
      if (entry && entry.id === id &&
          (entry.visibility === 'hidden' || entry.visibility === 'disabled')) {
        return entry;
      }
    }
    return null;
  }
  function cssEscape(value) {
    if (root.CSS && typeof root.CSS.escape === 'function') {
      try { return root.CSS.escape(value); } catch (e) {}
    }
    return String(value).replace(/[^A-Za-z0-9_-]/g, function(ch) {
      return '\\\\' + ch.charCodeAt(0).toString(16) + ' ';
    });
  }
  function attr(el, name) {
    if (!el || typeof el.getAttribute !== 'function') return null;
    var raw = el.getAttribute(name);
    return typeof raw === 'string' && raw.length > 0 ? raw : null;
  }
  function routeOf(el) {
    return settingsPathFromUrl(attr(el, 'data-settings-route') || attr(el, 'data-route') || '') ||
      settingsPathFromUrl(attr(el, 'href') || '');
  }
  function applyEntry(el, entry) {
    if (!el || typeof el.setAttribute !== 'function') return;
    var mode = entry.visibility === 'hidden' ? 'hidden' : 'disabled';
    if (attr(el, 'data-jingyu-settings-blocked') === mode) return;
    el.setAttribute('data-jingyu-settings-blocked', mode);
    if (mode === 'hidden') {
      el.setAttribute('hidden', '');
      el.setAttribute('aria-hidden', 'true');
      el.setAttribute('tabindex', '-1');
      if (el.style) el.style.display = 'none';
      return;
    }
    el.setAttribute('aria-disabled', 'true');
    el.setAttribute('tabindex', '-1');
    try { if ('disabled' in el) el.disabled = true; } catch (e) {}
    if (el.style) el.style.pointerEvents = 'none';
  }
  function applyPolicy() {
    try {
      var entries = currentPolicy().entries || [];
      for (var i = 0; i < entries.length; i++) {
        var entry = entries[i];
        if (!entry || typeof entry.id !== 'string') continue;
        if (entry.visibility !== 'hidden' && entry.visibility !== 'disabled') continue;
        var selector = '[data-settings-id="' + cssEscape(entry.id) + '"],' +
          '[data-settings-entry="' + cssEscape(entry.id) + '"]';
        var nodes;
        try { nodes = doc.querySelectorAll(selector); } catch (e) { continue; }
        for (var j = 0; j < nodes.length; j++) applyEntry(nodes[j], entry);
      }
      var links;
      try { links = doc.querySelectorAll('a[href]'); } catch (e) { links = []; }
      for (var k = 0; k < links.length; k++) {
        var link = links[k];
        var path = settingsPathFromUrl(attr(link, 'href') || '');
        if (path && blockForPath(path, 'apply')) {
          link.setAttribute('data-jingyu-settings-blocked', 'route');
          link.setAttribute('aria-disabled', 'true');
          link.setAttribute('tabindex', '-1');
        }
      }
    } catch (e) {}
  }
  function blockedTarget(target) {
    var node = target;
    while (node && node !== doc) {
      if (typeof node.getAttribute === 'function') {
        var entryId = attr(node, 'data-settings-entry') || attr(node, 'data-settings-id');
        var entry = entryById(entryId);
        if (entry) {
          return {
            route: routeOf(node),
            entryId: entry.id,
            kind: entry.visibility,
            deepLink: typeof entry.deepLink === 'string' ? entry.deepLink : null
          };
        }
        var path = routeOf(node);
        if (path) {
          var block = blockForPath(path, 'click');
          if (block) return block;
        }
      }
      node = node.parentElement;
    }
    return null;
  }
  function onClick(event) {
    var block = null;
    try { block = blockedTarget(event.target); } catch (e) { block = null; }
    if (!block) return;
    if (event && typeof event.preventDefault === 'function') event.preventDefault();
    if (event && typeof event.stopPropagation === 'function') event.stopPropagation();
    if (event && typeof event.stopImmediatePropagation === 'function') {
      event.stopImmediatePropagation();
    }
    report('settingsBlocked', block.route, block.entryId, block.reason || block.kind);
  }
  var lastAllowedHref = root.location.href;
  var originalPushState = root.history && typeof root.history.pushState === 'function'
    ? root.history.pushState
    : null;
  var originalReplaceState = root.history && typeof root.history.replaceState === 'function'
    ? root.history.replaceState
    : null;
  function restoreLastAllowed() {
    if (!originalReplaceState) return;
    try { originalReplaceState.call(root.history, null, '', lastAllowedHref); } catch (e) {}
  }
  function refuseUrl(raw, source) {
    var path = settingsPathFromUrl(raw);
    if (!path) return false;
    var block = blockForPath(path, source);
    if (!block) return false;
    report('settingsBlocked', block.route, null, source);
    restoreLastAllowed();
    return true;
  }
  function afterNavigationAllowed() {
    var current = settingsPathFromUrl(root.location.href);
    if (!current || !blockForPath(current, 'navigation')) {
      lastAllowedHref = root.location.href;
    }
  }
  function onPopState() {
    refuseUrl(root.location.href, 'popstate');
    afterNavigationAllowed();
  }
  var firstInstall = root.__jingyuSettingsPolicyInstalled !== true;
  if (firstInstall) {
    root.__jingyuSettingsPolicyInstalled = true;
    doc.addEventListener('click', onClick, true);
    root.addEventListener('popstate', onPopState);
    // History wrappers are installed once (a re-evaluation must not stack
    // wrappers); they read the current policy dynamically so a policy update
    // is honoured without reinstalling.
    if (originalPushState) {
      root.history.pushState = function(state, title, url) {
        if (typeof url === 'string' && url.length > 0 &&
            refuseUrl(url, 'pushState')) {
          return undefined;
        }
        var result = originalPushState.apply(root.history, arguments);
        afterNavigationAllowed();
        return result;
      };
    }
    if (originalReplaceState) {
      root.history.replaceState = function(state, title, url) {
        if (typeof url === 'string' && url.length > 0 &&
            refuseUrl(url, 'replaceState')) {
          return undefined;
        }
        var result = originalReplaceState.apply(root.history, arguments);
        afterNavigationAllowed();
        return result;
      };
    }
  }
  root.__jyApplySettingsPolicy = function() { applyPolicy(); };
  if (typeof root.MutationObserver === 'function' && doc.documentElement) {
    if (root.__jySettingsPolicyObserver && typeof root.__jySettingsPolicyObserver.disconnect === 'function') {
      try { root.__jySettingsPolicyObserver.disconnect(); } catch (e) {}
    }
    var pending = null;
    root.__jySettingsPolicyObserver = new root.MutationObserver(function() {
      if (pending !== null) return;
      pending = root.setTimeout(function() {
        pending = null;
        applyPolicy();
      }, 50);
    });
    try {
      root.__jySettingsPolicyObserver.observe(doc.documentElement, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ['data-settings-id', 'data-settings-entry', 'data-settings-route', 'data-route', 'href']
      });
    } catch (e) {}
  }
  var initialPath = settingsPathFromUrl(root.location.href);
  if (initialPath && blockForPath(initialPath, 'initial')) {
    lastAllowedHref = root.location.origin + '/';
    report('settingsBlocked', initialPath, null, 'initial');
  }
  applyPolicy();
  report('settingsApplied', null, null, firstInstall ? 'install' : 'reapply');
})();
''';
  }

  /// Route-level allowlist check for callers outside the page (controller
  /// guards, entry wiring). [policy] is the same snapshot as in
  /// [settingsPolicyScript]; only routes whose decision is exactly
  /// `allowed` pass. Malformed input fails closed.
  static bool settingsRouteIsAllowed(Map<String, Object?> policy, String route) {
    final normalized = normalizeSettingsRoute(route);
    if (normalized == null) return false;
    final routes = policy['routes'];
    if (routes is! Map) return false;
    final decision = routes[normalized];
    if (decision is! Map) return false;
    return decision['kind'] == 'allowed';
  }

  /// Normalizes a settings route for policy comparison: strips a trailing
  /// slash and rejects anything that is not an absolute `/settings...` path
  /// (a full URL is accepted when it is same-path). Null for invalid input.
  static String? normalizeSettingsRoute(String route) {
    var value = route.trim();
    if (value.isEmpty) return null;
    final uri = Uri.tryParse(value);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      value = uri.path;
    } else if (uri != null && uri.path.isNotEmpty && !value.startsWith('/')) {
      return null;
    }
    if (uri != null && !uri.hasEmptyPath) {
      value = uri.path.isNotEmpty ? uri.path : value;
    }
    while (value.length > 1 && value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    if (value != '/settings' && !value.startsWith('/settings/')) return null;
    return value;
  }

  /// R3/G7: posts one identity-guard result back on the existing state
  /// channel, echoing the caller's `guardId` and the captured page context so
  /// a late answer can never settle a newer request. The JSON payload is
  /// produced by `OfficialWebGuardResult.toJson()` and contains only stable
  /// codes, session ids and structured plan fields — never page content.
  String identityGuardResultScript(Map<String, Object?> result) {
    final resultJson = jsonEncode(result);
    return '''
(function(){
$_postHelper$_pageContextHelper
  var result = $resultJson;
  var ctx = __jyPageContext();
  if (ctx && typeof ctx.requestId === 'string' && ctx.requestId.length > 0) {
    result.requestId = ctx.requestId;
  }
  if (ctx && typeof ctx.pageGeneration === 'number' && isFinite(ctx.pageGeneration)) {
    result.pageGeneration = ctx.pageGeneration;
  }
  __jyPost(result);
})();
''';
  }
}
