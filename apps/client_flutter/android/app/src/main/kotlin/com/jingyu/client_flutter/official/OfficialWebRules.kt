package com.jingyu.client_flutter.official

import java.net.URI

/**
 * R3/G2 pure-JVM rules for the official loopback WebView.
 *
 * The official DSH page is served by a local runtime on a loopback address
 * with a dynamically chosen port. Nothing here hardcodes a port or a token:
 * the allowed origin is always derived from the URL the Flutter controller
 * passed to `load`, and it must stay on loopback http(s) with the same
 * scheme, host and effective port.
 *
 * These rules mirror the Dart side (`OfficialUiUrl` in
 * `official_web_models.dart`): only loopback `http`/`https`, same origin,
 * never credentials in the URL, never external links, never custom schemes.
 * The implementation deliberately uses `java.net.URI` (not `android.net.Uri`)
 * so it is exercised by plain JVM unit tests without Robolectric.
 *
 * Nothing here logs; callers must never log raw URLs, tokens or page content.
 */
object OfficialWebRules {
    /** Status / locate result / capability channel posted by the trusted page. */
    const val CHANNEL_OFFICIAL_WEB_STATE = "JingyuOfficialWebState"

    /** Go bridge open result channel. */
    const val CHANNEL_GO_APP_OPEN = "DshAppOpen"

    /** Go bridge current-session channel. */
    const val CHANNEL_GO_APP_STATE = "DshAppState"

    /** The only JS bridge channels the official page may post on. */
    val BRIDGE_CHANNELS: Set<String> = setOf(
        CHANNEL_OFFICIAL_WEB_STATE,
        CHANNEL_GO_APP_OPEN,
        CHANNEL_GO_APP_STATE,
    )

    /** Rendered for any target that is not a plain http(s) URL. */
    const val BLOCKED_TARGET = "(blocked)"

    /**
     * Reads the trusted page extension's optional back hook
     * (`window.__jingyuOfficialWeb.handleBack()`). Only an explicit boolean
     * `true` means the page closed a modal/popup and consumed the back press.
     *
     * It is a single expression so `WebView.evaluateJavascript` returns its
     * JSON result (`true` / `false`). It never presses history back keys or
     * synthesises input.
     */
    const val BACK_PROBE_SCRIPT =
        "(function(){try{var b=window.__jingyuOfficialWeb;" +
            "if(!b||typeof b.handleBack!=='function'){return false;}" +
            "return b.handleBack()===true;}catch(_){return false;}})()"

    /** The back probe script under the camel-case name from the design contract. */
    val backProbeScript: String
        get() = BACK_PROBE_SCRIPT

    /**
     * Best-effort clear of the *current document's* web storage. It must only
     * be evaluated while the allowed origin's document is still loaded: it
     * clears nothing outside that document's origin and never touches other
     * WebViews' data.
     *
     * `localStorage` and `sessionStorage` are cleared synchronously and decide
     * the boolean result (`true` when both succeeded, `false` on exception), so
     * the native `clearStorage` command can confirm the clear whenever a
     * same-origin document is live (any API level): `WebStorage.deleteOrigin` is
     * skipped while a renderer holds the origin because it kills that renderer,
     * API < 33 has no per-origin WebStorage deletion API at all (global
     * `deleteAllData()` would wipe plugin/Live2D/VRM origins), and
     * `sessionStorage` is not covered by `deleteOrigin` either.
     *
     * Cache Storage and service-worker registrations are cleared best effort
     * (asynchronous; not part of the result). IndexedDB cannot be enumerated
     * from script; it is only removed by `WebStorage.deleteOrigin`, which runs
     * only when no same-origin document is live (API 33+) — a documented
     * limitation of the platform's per-origin cleanup.
     */
    const val CLEAR_DOCUMENT_STORAGE_SCRIPT =
        "(function(){try{window.localStorage.clear();window.sessionStorage.clear();" +
            "try{if(window.caches&&typeof window.caches.keys==='function'){" +
            "var c=window.caches.keys().then(function(k){return Promise.all(k.map(" +
            "function(n){return window.caches.delete(n);}));});" +
            "if(c&&typeof c.catch==='function'){c.catch(function(){});}}}catch(_){}" +
            "try{if(navigator.serviceWorker&&typeof navigator.serviceWorker.getRegistrations==='function'){" +
            "var s=navigator.serviceWorker.getRegistrations().then(function(r){return Promise.all(" +
            "r.map(function(x){return x.unregister();}));});" +
            "if(s&&typeof s.catch==='function'){s.catch(function(){});}}}catch(_){}" +
            "return true;}catch(_){return false;}})()"

    /** Check the executing document again, since navigation can race evaluation. */
    internal fun documentStorageClearScript(url: String): String {
        val origin = originOf(url) ?: return "false"
        return "(window.location.origin===new URL('$origin').origin)&&$CLEAR_DOCUMENT_STORAGE_SCRIPT"
    }

    // A busy renderer can take longer than 500 ms to service an evaluation at startup.
    internal const val CLEAR_STORAGE_JS_TIMEOUT_MS = 5_000L

    /** Captures a single evaluation. A same-URL reload still replaces the document. */
    internal class DocumentClear(
        private val request: Any,
        private val view: Any,
        private val document: Long,
        private val origin: String,
        private val startedAtMs: Long,
    ) {
        /** Null means the call was superseded or already settled. Only true confirms a clear. */
        fun confirmed(
            pending: Any?,
            currentView: Any?,
            currentDocument: Long,
            currentOrigin: String?,
            frame: String?,
            nowMs: Long,
            value: String?,
        ): Boolean? {
            if (pending !== request) return null
            return currentView === view && currentDocument == document &&
                currentOrigin == origin && frame != null && isAllowedNavigation(origin, frame) &&
                nowMs - startedAtMs in 0L until CLEAR_STORAGE_JS_TIMEOUT_MS && isJsResultTrue(value)
        }
    }

    /**
     * Structured reply of the native `clearStorage` command.
     *
     * - `cleared=true, needsDocumentClear=false`: the official origin's
     *   storage was removed per-origin (API 33+ `deleteOrigin`, or API < 33 a
     *   confirmed document JS clear); nothing else is needed. Also used for a
     *   brand-new WebView that has never loaded the official origin: it holds
     *   no old document data of its own, and an unconfirmed clear of a
     *   previous surface is tracked by the controller's dirty flag.
     * - `cleared=false, needsDocumentClear=true`: this view did load the
     *   official origin, but no same-origin document is available to clear the
     *   old `localStorage`/`sessionStorage` from inside the page (API < 33
     *   after the renderer dropped the page). The controller must not treat
     *   this as cleared; a document-side clear is needed once a same-origin
     *   document is loaded again.
     *
     * A critical failure is reported separately as `clear_storage_failed`.
     */
    fun clearStorageResult(cleared: Boolean): Map<String, Any> = mapOf(
        "cleared" to cleared,
        "needsDocumentClear" to !cleared,
    )

    /**
     * HTTP token characters allowed in a cookie name (RFC 6265 `token`). The
     * result of [cookieNamesFromHeader] is reflected into a `Set-Cookie`
     * expiry header, so names are validated to make header injection
     * impossible even if a cookie store ever returned a malformed name.
     */
    private val COOKIE_NAME = Regex("[A-Za-z0-9!#$%&'*+.^_`|~-]+")

    /** Upper bound for a cookie name we are willing to reflect into a header. */
    private const val MAX_COOKIE_NAME_LENGTH = 256

    private val LOOPBACK_HOSTS = setOf("127.0.0.1", "localhost", "::1")

    /**
     * One parsed loopback-capable http(s) URL.
     *
     * [host] is lowercased and has IPv6 brackets removed; [port] is the
     * explicit port or `null`; [userInfo] is non-null whenever the URL carried
     * credentials (even an empty user name) so they can be rejected/redacted.
     */
    private data class ParsedUrl(
        val scheme: String,
        val host: String,
        val port: Int?,
        val userInfo: String?,
    ) {
        val effectivePort: Int
            get() = port ?: if (scheme == "https") 443 else 80

        val hostForOrigin: String
            get() = if (host.contains(':')) "[$host]" else host

        /** `scheme://host[:port]`, never a path/query/fragment/credentials. */
        val origin: String
            get() = buildString {
                append(scheme).append("://").append(hostForOrigin)
                if (port != null) append(':').append(port)
            }
    }

    /**
     * Hosts allowed to serve the official page (mirrors
     * `OfficialUiUrl.isLoopbackHost`): exact loopback names only. IPv6
     * brackets are tolerated.
     */
    fun isLoopbackHost(host: String): Boolean {
        val normalized = host.lowercase().removeSurrounding("[", "]")
        return normalized in LOOPBACK_HOSTS
    }

    /**
     * Normalized `scheme://host[:port]` of a loadable loopback http(s) URL, or
     * `null` for anything else (external host, credentials, custom scheme,
     * malformed URL, out-of-range port). The launch token in the query is
     * ignored here and never part of the origin.
     */
    fun originOf(raw: String): String? {
        val url = parse(raw) ?: return null
        if (url.userInfo != null) return null
        if (!isLoopbackHost(url.host)) return null
        return url.origin
    }

    /**
     * Same scheme, loopback host and effective port, with no credentials on
     * either side. Non-loopback origins are never "same origin" for the
     * official page.
     */
    fun isSameOrigin(origin: String, candidate: String): Boolean {
        val a = parse(origin) ?: return false
        val b = parse(candidate) ?: return false
        if (a.userInfo != null || b.userInfo != null) return false
        if (!isLoopbackHost(a.host) || !isLoopbackHost(b.host)) return false
        return a.scheme == b.scheme &&
            a.host == b.host &&
            a.effectivePort == b.effectivePort
    }

    /**
     * Whether `load(url)` may navigate the official WebView at all: loopback
     * http(s) only, no credentials, any port and any path (the controller
     * builds the authenticated root page; the platform never assumes a port).
     */
    fun isAllowedLoadUrl(raw: String): Boolean {
        val url = parse(raw) ?: return false
        return url.userInfo == null && isLoopbackHost(url.host)
    }

    /**
     * Main-frame navigation policy: only the same loopback origin may load.
     * External links, `file:`, `javascript:`, `data:`, custom schemes and
     * credentials in the URL are blocked; no auth material is ever forwarded.
     */
    fun isAllowedNavigation(origin: String, candidate: String): Boolean {
        val from = parse(origin) ?: return false
        if (from.userInfo != null || !isLoopbackHost(from.host)) return false
        return isSameOrigin(origin, candidate)
    }

    /**
     * A URL safe for events/logs/error text: origin only, credentials, path,
     * query and fragment removed. Invalid or non-http(s) input never echoes the
     * raw value.
     */
    fun redact(raw: String): String {
        val url = parse(raw) ?: return BLOCKED_TARGET
        return buildString {
            append(url.scheme).append("://").append(url.hostForOrigin)
            if (url.port != null) append(':').append(url.port)
            append('/')
        }
    }

    // --- per-origin cookie expiry ------------------------------------------------

    /** True for a non-empty cookie name that is safe in a `Set-Cookie` header. */
    fun isSafeCookieName(name: String): Boolean =
        name.isNotEmpty() &&
            name.length <= MAX_COOKIE_NAME_LENGTH &&
            COOKIE_NAME.matches(name)

    /**
     * Cookie names from a `CookieManager.getCookie(origin)` header, in order
     * and without duplicates. Only the name before the first `=` is kept (the
     * value is never needed and never echoed); malformed parts and names that
     * are not HTTP tokens are dropped.
     *
     * The result is used to expire *only* the official origin's cookies:
     * `CookieManager` has no delete-by-origin API, so each name is rewritten
     * as an expired cookie on that origin via [expireCookieHeader]. No other
     * origin's cookies are read or modified.
     */
    fun cookieNamesFromHeader(header: String?): List<String> {
        if (header.isNullOrEmpty()) return emptyList()
        val names = LinkedHashSet<String>()
        for (part in header.split(';')) {
            val trimmed = part.trim()
            if (trimmed.isEmpty()) continue
            val equals = trimmed.indexOf('=')
            if (equals <= 0) continue
            val name = trimmed.substring(0, equals).trim()
            if (!isSafeCookieName(name)) continue
            names.add(name)
        }
        return names.toList()
    }

    /**
     * A `Set-Cookie` value that expires [name] on the URL it is set for:
     * `name=; Max-Age=0; path=/`. Returns `null` for a name that is not a
     * safe HTTP token, so nothing unsafe is ever reflected into a header.
     */
    fun expireCookieHeader(name: String): String? {
        val trimmed = name.trim()
        if (!isSafeCookieName(trimmed)) return null
        return "$trimmed=; Max-Age=0; path=/"
    }

    /**
     * Whether a JS bridge call may be forwarded to Flutter.
     *
     * The preferred bridge is `WebViewCompat.addWebMessageListener`: the
     * callback reports the real `isMainFrame` flag and `sourceOrigin`, so the
     * native host forwards only main-frame messages whose source origin is
     * same-origin with the allowed origin. The 4-argument overload encodes
     * exactly that check for the listener path.
     *
     * The 3-argument overload is used by the `addJavascriptInterface` fallback
     * (for WebViews without the WebMessageListener feature) and by the
     * listener path after `isMainFrame` was verified. `addJavascriptInterface`
     * is visible to every frame and cannot report the caller, so the fallback
     * can only check the current main-frame URL. Fallback limitation:
     * a cross-origin iframe cannot read the main frame's `window.__jingyuPage`
     * (`requestId`/`pageGeneration`), and the controller strictly validates
     * those ids on capabilities/state/openResult and drops messages without
     * them, so a cross-origin frame's forged message is discarded there; a
     * same-origin (e.g. `srcdoc`) iframe, however, is equivalent to the page
     * itself being compromised and is not mitigated by this check. This is
     * why `addJavascriptInterface` is only the fallback and the preferred
     * bridge relies on the WebView-reported `isMainFrame` + `sourceOrigin`.
     */
    fun shouldAcceptBridgeMessage(
        channel: String,
        allowedOrigin: String?,
        currentMainFrameUrl: String?,
        isMainFrame: Boolean,
    ): Boolean = isMainFrame && shouldAcceptBridgeMessage(channel, allowedOrigin, currentMainFrameUrl)

    /** See the 4-argument overload; this is the origin/URL check itself. */
    fun shouldAcceptBridgeMessage(
        channel: String,
        allowedOrigin: String?,
        currentMainFrameUrl: String?,
    ): Boolean {
        if (channel !in BRIDGE_CHANNELS) return false
        if (allowedOrigin == null || currentMainFrameUrl == null) return false
        return isAllowedNavigation(allowedOrigin, currentMainFrameUrl)
    }

    /**
     * Interprets the JSON value returned by `evaluateJavascript` for
     * [CLEAR_DOCUMENT_STORAGE_SCRIPT] (or any script that returns a boolean):
     * only the JSON boolean `true` counts as confirmed success.
     */
    fun isJsResultTrue(evaluated: String?): Boolean = evaluated?.trim() == "true"

    /**
     * Interprets the JSON value returned by `evaluateJavascript` for
     * [BACK_PROBE_SCRIPT]: only a boolean `true` consumes the back press.
     */
    fun isBackProbeTrue(evaluated: String?): Boolean = isJsResultTrue(evaluated)

    /**
     * Parses an absolute http(s) URL. Rejects whitespace/control characters,
     * non-http(s) schemes, opaque URIs, URLs without a host, and ports outside
     * 1..65535. Credentials are captured (not rejected) so callers can decide:
     * every allow rule rejects them and [redact] drops them.
     */
    private fun parse(raw: String): ParsedUrl? {
        val text = raw.trim()
        if (text.isEmpty()) return null
        if (text.any { it.isWhitespace() || it.isISOControl() }) return null
        val uri = try {
            URI(text)
        } catch (_: Exception) {
            return null
        }
        val scheme = uri.scheme?.lowercase() ?: return null
        if (scheme != "http" && scheme != "https") return null
        if (uri.isOpaque) return null
        val host = uri.host?.lowercase()?.removeSurrounding("[", "]")
        if (host.isNullOrEmpty()) return null
        val port = uri.port
        if (port != -1 && port !in 1..65535) return null
        val userInfo = uri.rawUserInfo
            ?: if (uri.rawAuthority?.contains('@') == true) "" else null
        return ParsedUrl(
            scheme = scheme,
            host = host,
            port = if (port == -1) null else port,
            userInfo = userInfo,
        )
    }
}
