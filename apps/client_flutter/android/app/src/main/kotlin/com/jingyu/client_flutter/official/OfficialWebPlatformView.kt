package com.jingyu.client_flutter.official

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Rect
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.inputmethod.InputMethodManager
import android.webkit.ConsoleMessage
import android.webkit.CookieManager
import android.webkit.GeolocationPermissions
import android.webkit.JavascriptInterface
import android.webkit.PermissionRequest
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.webkit.WebMessageCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * Registers the `jingyu/official_web_view` PlatformView used by
 * `OfficialWebAndroidView` (R3/G2).
 *
 * The hosting Flutter app registers this class in `MainActivity`, so no
 * Android manifest permission, Gradle dependency or generated plugin entry is
 * added by this feature. `INTERNET` already exists for the runtime itself.
 */
class OfficialWebViewPlugin : FlutterPlugin {
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        binding.platformViewRegistry.registerViewFactory(
            VIEW_TYPE,
            OfficialWebViewFactory(binding.binaryMessenger),
        )
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        // Flutter disposes each view; nothing is held per engine.
    }

    companion object {
        const val VIEW_TYPE = "jingyu/official_web_view"
    }
}

internal class OfficialWebViewFactory(
    private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
        OfficialWebPlatformView(context, viewId, messenger)
}

/**
 * One official DSH page in a hardened WebView (R3/G2).
 *
 * - Loads only loopback http(s) URLs without credentials (`load`). The allowed
 *   origin is derived from the loaded URL; no port is ever hardcoded.
 * - Main-frame navigation stays on that origin; external links, custom
 *   schemes and credentialed URLs are blocked and reported as
 *   `navigationBlocked(redacted)`.
 * - The page talks to Dart through three JS objects
 *   (`JingyuOfficialWebState`, `DshAppOpen`, `DshAppState`), each exposing
 *   `postMessage(String)`.
 *   - Preferred bridge: `WebViewCompat.addWebMessageListener`, registered in
 *     `load` once the allowed origin is known. The WebView injects the object
 *     only into frames of that origin, and the callback reports the real
 *     `isMainFrame` flag and `sourceOrigin`; only main-frame messages whose
 *     source origin is same-origin with the allowed origin are forwarded (on
 *     the main thread).
 *   - Fallback (WebViews without `WEB_MESSAGE_LISTENER`):
 *     `addJavascriptInterface`, which is visible to every frame and cannot
 *     report the caller, so only the current main-frame URL can be checked.
 *     Limitation: a cross-origin iframe cannot read the main frame's
 *     `window.__jingyuPage` (`requestId`/`pageGeneration`) and the controller
 *     drops messages without matching ids; a same-origin (`srcdoc`) iframe is
 *     equivalent to the page being compromised. This is why it is the fallback
 *     only.
 * - `clearStorage` / `dispose` only touch the official origin: API 33+
 *   `WebStorage.deleteOrigin`, this WebView's cache/history/form data, cookies
 *   of the official origin expired by name, and a same-origin JS clear of the
 *   loaded document's `localStorage`/`sessionStorage` (plus best-effort Cache
 *   Storage and service workers). Global `deleteAllData()` /
 *   `removeAllCookies()` are never called, so plugin / Live2D / VRM WebViews
 *   keep their storage and cookies. `clearStorage` replies a structured result
 *   (`cleared` / `needsDocumentClear`) and fails with `clear_storage_failed`
 *   on a critical failure, so an unconfirmed clear is never reported as done.
 * - Dart drives the view over `jingyu/official_web_view_<id>`:
 *   `load(url)`, `reload`, `evaluate(script)`, `pause`, `resume`,
 *   `clearStorage`, `handleSystemBack`, `dispose`.
 * - Native callbacks: `pageStarted(url)`, `pageFinished(url)`,
 *   `pageFailed(code, description, url?)`, `bridgeMessage(channel, raw)`,
 *   `rendererGone(crashed)`, `navigationBlocked(redacted)`.
 * - Nothing here logs a URL, the launch token or page content.
 * - Every asynchronous `MethodChannel.Result` is completed on the main thread
 *   exactly once; a missing/gone WebView never crashes the host.
 */
internal class OfficialWebPlatformView(
    context: Context,
    viewId: Int,
    messenger: BinaryMessenger,
) : PlatformView, MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL_PREFIX + viewId)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val container = FrameLayout(context)

    private var webView: WebView? = null

    /** `scheme://host[:port]` of the launch URL; `null` until a valid load. */
    private var allowedOrigin: String? = null

    /** URL of the current main frame; `null` until the page starts. */
    @Volatile
    private var currentMainFrameUrl: String? = null

    private var documentSequence = 0L

    @Volatile
    private var disposed = false

    /** At most one layered-back probe is in flight; completed on the main thread. */
    private var pendingBack: MethodChannel.Result? = null
    private var pendingBackTimeout: Runnable? = null

    /** At most one Dart `clearStorage` call waits for the document JS clear. */
    private var pendingClearStorage: MethodChannel.Result? = null
    private var pendingClearStorageTimeout: Runnable? = null

    /**
     * Whether the WebView supports `WebViewCompat.addWebMessageListener`, the
     * preferred page -> native bridge (real source origin + main-frame flag).
     * Must be initialized before [init] runs `configure`.
     */
    private val useWebMessageBridge: Boolean = try {
        WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)
    } catch (_: Exception) {
        false
    }

    /** `WebMessageListener`s are added for [webMessageOrigin] (one per channel). */
    private var webMessageListenersAdded = false
    private var webMessageOrigin: String? = null

    /** `addJavascriptInterface` fallback objects were added to this WebView. */
    private var fallbackBridgesAdded = false

    init {
        // The official page carries session content; never expose it to remote
        // WebView debugging.
        WebView.setWebContentsDebuggingEnabled(false)
        val view = WebView(context)
        configure(view)
        container.addView(
            view,
            ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        webView = view
        channel.setMethodCallHandler(this)
    }

    @SuppressLint("SetJavaScriptEnabled")
    @Suppress("DEPRECATION")
    private fun configure(view: WebView) {
        with(view.settings) {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            allowFileAccessFromFileURLs = false
            allowUniversalAccessFromFileURLs = false
            databaseEnabled = false
            setGeolocationEnabled(false)
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            setSupportZoom(false)
            builtInZoomControls = false
            displayZoomControls = false
            setSupportMultipleWindows(false)
            javaScriptCanOpenWindowsAutomatically = false
            mediaPlaybackRequiresUserGesture = true
            setSaveFormData(false)
        }
        // Cookies are accepted for the loopback runtime's launch handshake, but
        // never as third-party cookies.
        CookieManager.getInstance().apply {
            setAcceptCookie(true)
            setAcceptThirdPartyCookies(view, false)
        }
        view.setBackgroundColor(Color.TRANSPARENT)
        view.setDownloadListener { _, _, _, _, _ -> }
        view.webViewClient = OfficialWebClient()
        view.webChromeClient = OfficialChromeClient()
        if (!useWebMessageBridge) {
            // No WebMessageListener on this System WebView: fall back to
            // addJavascriptInterface. Those objects are visible to every frame
            // and cannot report the caller, so the fallback only verifies the
            // current main-frame URL (see OfficialJsBridge). The preferred
            // bridge is attached in `load` with the real allowed origin.
            addFallbackBridges(view)
        }
    }

    override fun getView(): View = container

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "load" -> load(call.arguments as? String, result)
                "reload" -> reload(result)
                "evaluate" -> evaluate(call.arguments as? String, result)
                "pause" -> {
                    webView?.onPause()
                    result.success(null)
                }
                "resume" -> {
                    webView?.onResume()
                    result.success(null)
                }
                "clearStorage" -> clearStorageForDart(result)
                "handleSystemBack" -> handleSystemBack(result)
                "dispose" -> {
                    disposeView()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            // A platform call must never crash the host.
            fail(result, "platform_error", "Official web view operation failed.")
        }
    }

    override fun dispose() {
        disposeView()
    }

    // --- Dart -> native commands -------------------------------------------------

    private fun load(raw: String?, result: MethodChannel.Result) {
        val url = raw?.trim().orEmpty()
        if (!OfficialWebRules.isAllowedLoadUrl(url)) {
            fail(result, "bad_url", "Only loopback http(s) URLs without credentials may be loaded.")
            return
        }
        val origin = OfficialWebRules.originOf(url)
        val view = webView
        if (origin == null) {
            fail(result, "bad_url", "Only loopback http(s) URLs without credentials may be loaded.")
            return
        }
        if (view == null || disposed) {
            fail(result, "renderer_gone", "The official web view is gone.")
            return
        }
        invalidateDocumentClear()
        allowedOrigin = origin
        currentMainFrameUrl = null
        // Register the page -> native bridge for this origin before the page
        // loads, so the JS objects exist from the first script (preferred:
        // WebMessageListener restricted to the allowed origin; fallback:
        // addJavascriptInterface).
        attachBridge(view, origin)
        // Never log the URL: it carries the in-memory launch token.
        view.loadUrl(url)
        result.success(null)
    }

    private fun reload(result: MethodChannel.Result) {
        val view = webView
        if (view == null || disposed) {
            fail(result, "renderer_gone", "The official web view is gone.")
            return
        }
        invalidateDocumentClear()
        view.reload()
        result.success(null)
    }

    private fun evaluate(script: String?, result: MethodChannel.Result) {
        if (script.isNullOrBlank()) {
            fail(result, "bad_args", "evaluate takes one non-empty script string.")
            return
        }
        val view = webView
        if (view == null || disposed) {
            fail(result, "renderer_gone", "The official web view is gone.")
            return
        }
        view.evaluateJavascript(script, null)
        result.success(null)
    }

    /**
     * Synchronous per-origin cleanup, shared by the Dart `clearStorage` command
     * and [disposeView]. Clears only the official origin's data, never another
     * WebView's:
     *
     * - DOM storage: API 33+ `WebStorage.deleteOrigin(origin)`, but only when
     *   [deleteOrigin] is requested. It is deliberately skipped while a
     *   same-origin document is live: deleting the origin of a running renderer
     *   kills that renderer (`onRenderProcessGone`), which would tear down the
     *   page the caller is still using. A live document is cleared from inside
     *   the page instead (see [OfficialWebRules.CLEAR_DOCUMENT_STORAGE_SCRIPT]).
     *   API < 33 has no per-origin WebStorage API; `deleteAllData()` would wipe
     *   the storage of every WebView in the app (plugin / Live2D / VRM pages),
     *   so it is deliberately not used. `removeAllCookies()` is never called
     *   either.
     * - This WebView's cache, history and form data only (best effort).
     * - Cookies of the official origin only: names from
     *   `CookieManager.getCookie("<origin>/")` are expired with
     *   `name=; Max-Age=0; path=/` on that origin, then flushed.
     *
     * Returns `false` when a critical step failed: API 33+
     * `WebStorage.deleteOrigin` threw, or reading/expiring/flushing the
     * origin's cookies threw. The Dart command then fails with
     * `clear_storage_failed`, so the controller refuses to load the next page
     * on dirty storage. A failed WebView cache/history clear is not critical
     * (the WebView is disposed right after). Never throws.
     */
    @Suppress("DEPRECATION")
    private fun clearOriginData(origin: String?, deleteOrigin: Boolean): Boolean {
        var ok = true
        if (deleteOrigin && origin != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            try {
                WebStorage.getInstance().deleteOrigin(origin)
            } catch (_: Exception) {
                ok = false
            }
        }
        val view = webView
        if (view != null) {
            try {
                view.clearCache(true)
                view.clearHistory()
                view.clearFormData()
            } catch (_: Exception) {
                // Best effort: this WebView is disposed right after.
            }
        }
        if (origin != null && !clearOriginCookies(origin)) ok = false
        return ok
    }

    /**
     * Expires the cookies visible on the official origin (root path) by name;
     * `CookieManager` has no delete-by-origin API, so each cookie is replaced
     * with an expired one on the same origin. Never touches other origins.
     * Returns `false` when reading, expiring or flushing threw; an origin
     * without cookies is a success.
     * Limitation: cookies set with a non-root `path` are not returned by
     * `getCookie("<origin>/")` and are not expired here.
     */
    private fun clearOriginCookies(origin: String): Boolean {
        try {
            val cookies = CookieManager.getInstance()
            val url = "$origin/"
            val names = OfficialWebRules.cookieNamesFromHeader(cookies.getCookie(url))
            if (names.isEmpty()) return true
            for (name in names) {
                val expired = OfficialWebRules.expireCookieHeader(name) ?: continue
                cookies.setCookie(url, expired)
            }
            cookies.flush()
            return true
        } catch (_: Exception) {
            return false
        }
    }

    /** True when the loaded main frame is still a same-origin official document. */
    private fun hasSameOriginDocument(): Boolean {
        val origin = allowedOrigin ?: return false
        val frame = currentMainFrameUrl ?: return false
        return webView != null && OfficialWebRules.isAllowedNavigation(origin, frame)
    }

    /**
     * Fire-and-forget document storage clear used by [disposeView]. The script
     * clears `localStorage`/`sessionStorage` (deciding its boolean result) and
     * best-effort Cache Storage and service-worker registrations; IndexedDB
     * cannot be enumerated from script (see
     * [OfficialWebRules.CLEAR_DOCUMENT_STORAGE_SCRIPT]). Only the loaded
     * same-origin document is touched.
     */
    private fun clearDocumentStorageBestEffort() {
        val view = webView ?: return
        val origin = allowedOrigin ?: return
        if (!hasSameOriginDocument()) return
        try {
            view.evaluateJavascript(OfficialWebRules.documentStorageClearScript(origin), null)
        } catch (_: Exception) {
            // Best effort; dispose cannot report a failure anyway.
        }
    }

    /**
     * Dart `clearStorage` command. Replies with the structured
     * [OfficialWebRules.clearStorageResult] (`cleared` / `needsDocumentClear`)
     * or `clear_storage_failed` on a critical failure.
     *
     * 1. [clearOriginData] clears this WebView's cache/history/form data and the
     *    origin's cookies, and (API 33+, only when no same-origin document is
     *    live) the origin's DOM storage via `WebStorage.deleteOrigin`. A
     *    critical failure replies `clear_storage_failed` so the controller does
     *    not load a new page on dirty data.
     * 2. A same-origin document is live (any API level): the in-page clear is
     *    what decides the result, because `deleteOrigin` is skipped while a
     *    renderer holds the origin (it would kill that renderer). Its boolean
     *    result is awaited (bounded) so the controller's following `dispose()`
     *    cannot destroy the page before the clear ran: `true` -> `cleared=true`,
     *    `false` / exception / no confirmed result -> `clear_storage_failed`.
     * 3. API 33+ with a known origin but no live same-origin document:
     *    `WebStorage.deleteOrigin` already removed the origin's DOM storage, so
     *    the reply is `cleared=true`.
     * 4. No origin known yet (this WebView never loaded the official origin):
     *    `cleared=true, needsDocumentClear=false`. A brand-new WebView holds no
     *    old document data of its own; an unconfirmed clear of a previous
     *    surface is tracked by the controller's dirty flag.
     * 5. API < 33 with a known origin but no same-origin document (e.g. the
     *    renderer dropped the page): `cleared=false, needsDocumentClear=true`.
     *    The old document's `localStorage`/`sessionStorage` may still exist and
     *    only a loaded same-origin document can clear them, so this is not
     *    reported as cleared. (IndexedDB cannot be enumerated from script; it is
     *    only removed by `deleteOrigin`, which never runs while a document is
     *    live: documented limitation instead of using the global
     *    `deleteAllData()`.)
     *
     * The result is completed on the main thread exactly once.
     */
    private fun clearStorageForDart(result: MethodChannel.Result) {
        // Supersede the old request even if this one completes synchronously.
        finishPendingClearStorage()
        val origin = allowedOrigin
        val view = webView
        val hasDocument = view != null && hasSameOriginDocument()
        // `deleteOrigin` only when no same-origin document is live: deleting
        // the origin of a running renderer kills that renderer. A live
        // document is cleared from inside the page below instead.
        if (!clearOriginData(origin, deleteOrigin = origin != null && !hasDocument)) {
            fail(result, "clear_storage_failed", "Official origin data could not be cleared.")
            return
        }
        if (origin == null) {
            // `allowedOrigin` is only set by a valid `load`, so a null origin
            // means this WebView never loaded the official origin: no old
            // document data of its own to clear (a brand-new surface starts
            // empty; the controller tracks any unconfirmed clear of the
            // previous surface).
            safeSuccess(result, OfficialWebRules.clearStorageResult(cleared = true))
            return
        }
        if (view == null || !hasDocument) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                // No live document, and `deleteOrigin` already removed the
                // origin's DOM storage.
                safeSuccess(result, OfficialWebRules.clearStorageResult(cleared = true))
                return
            }
            // This view did load the official origin, but its document is gone
            // (renderer dropped) or not on the allowed origin: only a loaded
            // same-origin document can clear its localStorage/sessionStorage on
            // API < 33, so this is not a cleared reply.
            safeSuccess(result, OfficialWebRules.clearStorageResult(cleared = false))
            return
        }
        // A same-origin document is live: the in-page clear decides the result
        // on every API level (it also covers `sessionStorage`, which
        // `deleteOrigin` does not reach). Its boolean result is awaited
        // (bounded) so the controller's following `dispose()` cannot destroy
        // the page before the clear ran: `true` -> `cleared=true`, `false` /
        // exception / no confirmed result -> `clear_storage_failed`.
        val clear = OfficialWebRules.DocumentClear(
            result, view, documentSequence, origin, SystemClock.uptimeMillis(),
        )
        pendingClearStorage = result
        val timeout = Runnable {
            if (pendingClearStorage === result) {
                finishPendingClearStorage(failed = true)
            }
        }
        pendingClearStorageTimeout = timeout
        if (!mainHandler.postDelayed(timeout, OfficialWebRules.CLEAR_STORAGE_JS_TIMEOUT_MS)) {
            finishPendingClearStorage(failed = true)
            return
        }
        try {
            view.evaluateJavascript(OfficialWebRules.documentStorageClearScript(origin)) { value ->
                val complete = Runnable {
                    val confirmed = clear.confirmed(
                        pendingClearStorage, webView, documentSequence, allowedOrigin,
                        currentMainFrameUrl, SystemClock.uptimeMillis(), value,
                    ) ?: return@Runnable
                    finishPendingClearStorage(failed = !confirmed, cleared = confirmed)
                }
                // WebView normally delivers on main. Posting again can put a valid
                // reply behind the timeout. Off-main callers retain the same deadline.
                if (Looper.myLooper() == mainHandler.looper) {
                    complete.run()
                } else {
                    mainHandler.post(complete)
                }
            }
        } catch (_: Exception) {
            if (pendingClearStorage === result) {
                finishPendingClearStorage(failed = true)
            }
        }
    }

    /** A navigation invalidates the old receipt even when the URL is identical. */
    private fun invalidateDocumentClear() {
        documentSequence++
        finishPendingClearStorage(failed = true)
    }

    /**
     * Completes the pending Dart `clearStorage` call on the main thread exactly
     * once. [failed] replies `clear_storage_failed`; otherwise the structured
     * result is sent for [cleared] (an unconfirmed in-flight clear is settled
     * as `cleared=false`, never as a successful clear).
     */
    private fun finishPendingClearStorage(failed: Boolean = false, cleared: Boolean = false) {
        val pending = pendingClearStorage ?: return
        pendingClearStorage = null
        pendingClearStorageTimeout?.let { mainHandler.removeCallbacks(it) }
        pendingClearStorageTimeout = null
        if (failed) {
            fail(pending, "clear_storage_failed", "Official origin data could not be cleared.")
        } else {
            safeSuccess(pending, OfficialWebRules.clearStorageResult(cleared))
        }
    }

    /** Synchronous cleanup used by [disposeView]; failures cannot be reported there. */
    private fun clearStorage() {
        clearOriginData(allowedOrigin, deleteOrigin = !hasSameOriginDocument())
        clearDocumentStorageBestEffort()
    }

    /**
     * Layered system back, in order:
     * 1. soft keyboard visible -> hide it and report `imeHidden`;
     * 2. the page extension's `handleBack() === true` -> `webLayerClosed`;
     * 3. otherwise -> `unhandled` (the shell returns to 鲸言).
     *
     * The WebView history is never traversed. The result is completed on the
     * main thread, exactly once, with a short bound so a hung page cannot
     * swallow the back press.
     */
    private fun handleSystemBack(result: MethodChannel.Result) {
        if (disposed) {
            safeSuccess(result, OUTCOME_UNHANDLED)
            return
        }
        if (isImeVisible()) {
            hideIme()
            safeSuccess(result, OUTCOME_IME_HIDDEN)
            return
        }
        val view = webView
        if (view == null) {
            safeSuccess(result, OUTCOME_UNHANDLED)
            return
        }
        // Only one probe at a time: settle a previous one as unhandled.
        finishPendingBack(OUTCOME_UNHANDLED)
        pendingBack = result
        val timeout = Runnable {
            if (pendingBack === result) finishPendingBack(OUTCOME_UNHANDLED)
        }
        pendingBackTimeout = timeout
        mainHandler.postDelayed(timeout, BACK_PROBE_TIMEOUT_MS)
        try {
            view.evaluateJavascript(OfficialWebRules.BACK_PROBE_SCRIPT) { value ->
                val delivered = mainHandler.post {
                    if (pendingBack === result) {
                        finishPendingBack(
                            if (OfficialWebRules.isBackProbeTrue(value)) {
                                OUTCOME_WEB_LAYER_CLOSED
                            } else {
                                OUTCOME_UNHANDLED
                            },
                        )
                    }
                }
                if (!delivered && pendingBack === result) {
                    finishPendingBack(OUTCOME_UNHANDLED)
                }
            }
        } catch (_: Exception) {
            if (pendingBack === result) finishPendingBack(OUTCOME_UNHANDLED)
        }
    }

    private fun finishPendingBack(outcome: String) {
        val pending = pendingBack ?: return
        pendingBack = null
        pendingBackTimeout?.let { mainHandler.removeCallbacks(it) }
        pendingBackTimeout = null
        safeSuccess(pending, outcome)
    }

    private fun isImeVisible(): Boolean {
        val anchor = webView ?: container
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val insets = anchor.rootWindowInsets
            if (insets != null) return insets.isVisible(WindowInsets.Type.ime())
        }
        // API 26-29 (or before the insets are available): the root window's
        // visible frame excludes the IME.
        return try {
            val root = anchor.rootView ?: return false
            val height = root.height
            if (height <= 0) return false
            val visible = Rect()
            root.getWindowVisibleDisplayFrame(visible)
            height - visible.bottom > (height * IME_MIN_FRACTION).toInt()
        } catch (_: Exception) {
            false
        }
    }

    private fun hideIme() {
        try {
            val anchor = webView ?: container
            val imm = anchor.context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
                ?: return
            anchor.windowToken?.let { imm.hideSoftInputFromWindow(it, 0) }
            anchor.rootView?.windowToken?.let { imm.hideSoftInputFromWindow(it, 0) }
        } catch (_: Exception) {
            // Hiding the IME is best effort; the back press still reports imeHidden.
        }
    }

    /**
     * Releases the native page. Called on close and when the generation/account
     * changes, never on a plain return to 鲸言. The official origin's storage,
     * cookies, cache and history are cleared here as a last line of defence so
     * no old session can survive a rebuild even if `clearStorage` was skipped
     * or raced with `dispose`; only the official origin is touched (see
     * [clearStorage]). Bridge listeners / JS interfaces are removed before the
     * WebView is destroyed.
     */
    private fun disposeView() {
        if (disposed) return
        disposed = true
        channel.setMethodCallHandler(null)
        finishPendingBack(OUTCOME_UNHANDLED)
        // An in-flight clearStorage reply is settled as `cleared=false`
        // (needsDocumentClear) — dispose must not leave a Dart future hanging,
        // and an unconfirmed clear is never reported as a successful one.
        finishPendingClearStorage()
        try {
            clearStorage()
        } catch (_: Exception) {
            // Best effort.
        }
        dropWebView()
    }

    /** Drops the WebView after its renderer died; the container stays empty. */
    private fun dropWebView() {
        val view = webView ?: return
        webView = null
        currentMainFrameUrl = null
        finishPendingBack(OUTCOME_UNHANDLED)
        finishPendingClearStorage()
        try {
            // Remove the bridge first: no callback may fire after the drop.
            if (webMessageListenersAdded) removeBridgeListeners(view)
            removeFallbackBridges(view)
        } catch (_: Exception) {
            // Best effort; the WebView is being destroyed anyway.
        }
        try {
            container.removeView(view)
            view.destroy()
        } catch (_: Exception) {
            // The renderer may already be gone; nothing else to release.
        }
    }

    // --- page -> native bridge ---------------------------------------------------

    /**
     * Attaches the bridge for [origin] before the page loads.
     *
     * Preferred: `WebViewCompat.addWebMessageListener` — the JS objects are
     * only injected into frames of [origin] and each callback reports the real
     * source origin and main-frame flag, so only main-frame messages from the
     * allowed origin are forwarded. The listeners are re-armed if a later
     * `load` uses a different origin; repeated loads on the same origin keep
     * the existing listeners (never two listeners for one channel).
     *
     * Fallback (no `WEB_MESSAGE_LISTENER` support, or the listener could not be
     * added): `addJavascriptInterface`. The objects are visible to every frame
     * and cannot report the caller, so the fallback only checks the current
     * main-frame URL. Documented limitation: a cross-origin iframe cannot read
     * the main frame's `window.__jingyuPage` (`requestId`/`pageGeneration`),
     * and the controller strictly validates those ids on capabilities/state/
     * openResult and drops messages without them — so a cross-origin frame's
     * forged message is discarded there. A same-origin (e.g. `srcdoc`) iframe
     * is equivalent to the page itself being compromised and is not mitigated;
     * the preferred path exists precisely to close that gap.
     */
    private fun attachBridge(view: WebView, origin: String) {
        if (useWebMessageBridge) {
            try {
                if (webMessageListenersAdded && webMessageOrigin != origin) {
                    removeBridgeListeners(view)
                }
                if (!webMessageListenersAdded) {
                    for (channel in OfficialWebRules.BRIDGE_CHANNELS) {
                        WebViewCompat.addWebMessageListener(
                            view,
                            channel,
                            setOf(origin),
                        ) { webView, message, sourceOrigin, isMainFrame, _ ->
                            onWebMessage(channel, webView, message, sourceOrigin, isMainFrame)
                        }
                    }
                    webMessageListenersAdded = true
                    webMessageOrigin = origin
                }
                // Never keep both bridges on one WebView (would deliver twice
                // and re-open the weaker trust boundary).
                removeFallbackBridges(view)
                return
            } catch (_: Exception) {
                // Advertised but refused: drop any partially added listeners
                // and use the JS-interface fallback for this WebView.
                removeBridgeListeners(view)
            }
        }
        addFallbackBridges(view)
    }

    private fun removeBridgeListeners(view: WebView) {
        for (channel in OfficialWebRules.BRIDGE_CHANNELS) {
            try {
                WebViewCompat.removeWebMessageListener(view, channel)
            } catch (_: Exception) {
                // Best effort; the WebView is being destroyed anyway.
            }
        }
        webMessageListenersAdded = false
        webMessageOrigin = null
    }

    private fun addFallbackBridges(view: WebView) {
        if (fallbackBridgesAdded) return
        for (channel in OfficialWebRules.BRIDGE_CHANNELS) {
            view.addJavascriptInterface(OfficialJsBridge(channel), channel)
        }
        fallbackBridgesAdded = true
    }

    private fun removeFallbackBridges(view: WebView) {
        if (!fallbackBridgesAdded) return
        for (channel in OfficialWebRules.BRIDGE_CHANNELS) {
            try {
                view.removeJavascriptInterface(channel)
            } catch (_: Exception) {
                // Best effort.
            }
        }
        fallbackBridgesAdded = false
    }

    /**
     * `WebMessageListener` callback for one channel. The listener is invoked on
     * the UI thread; the main-frame and source-origin checks use the values the
     * WebView reports (not page-controlled strings), and the allowed origin is
     * re-checked when the message is delivered in case a navigation happened.
     */
    private fun onWebMessage(
        channel: String,
        view: WebView,
        message: WebMessageCompat,
        sourceOrigin: Uri?,
        isMainFrame: Boolean,
    ) {
        if (disposed || view !== webView) return
        if (message.type != WebMessageCompat.TYPE_STRING) return
        val raw = message.data ?: return
        val source = sourceOrigin?.toString() ?: return
        if (Looper.myLooper() == Looper.getMainLooper()) {
            deliverBridgeMessage(channel, raw, source, isMainFrame)
        } else {
            mainHandler.post { deliverBridgeMessage(channel, raw, source, isMainFrame) }
        }
    }

    /**
     * Forwards one page message to Dart on the main thread when
     * [candidateOriginOrMainFrameUrl] is still same-origin with the allowed
     * origin and (listener path) [isMainFrame] is true. [notify] drops events
     * after dispose, so a late callback cannot reach Dart. The fallback path
     * passes `true` because it cannot report the caller frame; its weaker
     * boundary is documented in [attachBridge].
     */
    private fun deliverBridgeMessage(
        channel: String,
        raw: String,
        candidateOriginOrMainFrameUrl: String,
        isMainFrame: Boolean = true,
    ) {
        if (disposed || webView == null) return
        if (!OfficialWebRules.shouldAcceptBridgeMessage(
                channel,
                allowedOrigin,
                candidateOriginOrMainFrameUrl,
                isMainFrame,
            )
        ) {
            return
        }
        notify("bridgeMessage", mapOf("channel" to channel, "raw" to raw))
    }

    // --- native -> Dart callbacks ------------------------------------------------

    private fun notify(method: String, argument: Any?) {
        if (disposed) return
        try {
            channel.invokeMethod(method, argument)
        } catch (_: Exception) {
            // The Dart side is gone; drop the event.
        }
    }

    private fun fail(result: MethodChannel.Result, code: String, message: String) {
        try {
            result.error(code, message, null)
        } catch (_: Exception) {
            // Already completed or the engine is gone.
        }
    }

    private fun safeSuccess(result: MethodChannel.Result, value: Any?) {
        try {
            result.success(value)
        } catch (_: Exception) {
            // Already completed or the engine is gone.
        }
    }

    private fun redactedUrlOrNull(raw: String?): String? {
        if (raw == null) return null
        return OfficialWebRules.redact(raw).takeIf { it != OfficialWebRules.BLOCKED_TARGET }
    }

    /**
     * Fallback JS bridge object injected as `window.<channelName>` when
     * `WebMessageListener` is unavailable.
     *
     * Limitation (documented in [attachBridge]): `addJavascriptInterface` is
     * visible to every frame and cannot report the caller's origin or whether
     * it is the main frame; the only check possible here is that the current
     * main-frame URL is still same-origin with the allowed origin. A
     * cross-origin iframe cannot read `window.__jingyuPage`
     * (`requestId`/`pageGeneration`), and the controller drops messages whose
     * ids do not match; a same-origin (`srcdoc`) iframe is equivalent to the
     * page being compromised and is not mitigated here. Calls arrive on the
     * WebView's JavaBridge thread; the check and the Dart callback run on the
     * main thread.
     */
    private inner class OfficialJsBridge(private val channelName: String) {
        @JavascriptInterface
        fun postMessage(raw: String?) {
            if (raw == null || disposed) return
            mainHandler.post {
                if (disposed) return@post
                // Fallback only: verify the main-frame URL is still the allowed
                // origin. (The preferred WebMessageListener path also verifies
                // isMainFrame and the real source origin.)
                val frame = currentMainFrameUrl ?: return@post
                deliverBridgeMessage(channelName, raw, frame)
            }
        }
    }

    private inner class OfficialWebClient : WebViewClient() {
        override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
            if (view !== webView) return
            invalidateDocumentClear()
            currentMainFrameUrl = url
            if (url != null) notify("pageStarted", url)
        }

        override fun onPageFinished(view: WebView, url: String?) {
            if (view !== webView) return
            currentMainFrameUrl = url
            if (url != null) notify("pageFinished", url)
        }

        override fun shouldOverrideUrlLoading(
            view: WebView,
            request: WebResourceRequest,
        ): Boolean {
            if (view !== webView) return true
            val url = request.url?.toString() ?: return true
            val origin = allowedOrigin
            if (origin != null && OfficialWebRules.isAllowedNavigation(origin, url)) {
                return false
            }
            // External link, custom scheme or credentials in the URL: never
            // navigated. Only a blocked main-frame navigation is reported (and
            // only its origin is passed on).
            if (request.isForMainFrame) {
                notify("navigationBlocked", OfficialWebRules.redact(url))
            }
            return true
        }

        override fun onReceivedError(
            view: WebView,
            request: WebResourceRequest,
            error: WebResourceError,
        ) {
            if (view !== webView || !request.isForMainFrame) return
            val payload = mutableMapOf<String, Any?>(
                "code" to "net_${error.errorCode}",
                "description" to (error.description?.toString()?.takeIf { it.isNotBlank() } ?: "load error"),
            )
            redactedUrlOrNull(request.url?.toString())?.let { payload["url"] = it }
            notify("pageFailed", payload)
        }

        override fun onReceivedHttpError(
            view: WebView,
            request: WebResourceRequest,
            errorResponse: WebResourceResponse,
        ) {
            if (view !== webView || !request.isForMainFrame) return
            val status = errorResponse.statusCode
            if (status < 400) return
            val payload = mutableMapOf<String, Any?>(
                "code" to "http_$status",
                "description" to "HTTP $status",
            )
            redactedUrlOrNull(request.url?.toString())?.let { payload["url"] = it }
            notify("pageFailed", payload)
        }

        // Returning true keeps the app alive; this WebView is unusable afterwards.
        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            if (view === webView) {
                dropWebView()
                notify("rendererGone", mapOf("crashed" to detail.didCrash()))
            }
            return true
        }
    }

    /**
     * Permissions, geolocation, file choosers and JS dialogs are refused;
     * console output is dropped entirely (it can contain page content or URLs).
     */
    private inner class OfficialChromeClient : WebChromeClient() {
        override fun onConsoleMessage(message: ConsoleMessage): Boolean = true

        override fun onPermissionRequest(request: PermissionRequest) {
            request.deny()
        }

        override fun onGeolocationPermissionsShowPrompt(
            origin: String,
            callback: GeolocationPermissions.Callback,
        ) {
            callback.invoke(origin, false, false)
        }

        override fun onShowFileChooser(
            webView: WebView,
            filePathCallback: android.webkit.ValueCallback<Array<Uri>>?,
            fileChooserParams: FileChooserParams?,
        ): Boolean = false

        override fun onCreateWindow(
            view: WebView?,
            isDialog: Boolean,
            isUserGesture: Boolean,
            resultMsg: android.os.Message?,
        ): Boolean = false

        override fun onJsAlert(
            view: WebView?,
            url: String?,
            message: String?,
            result: android.webkit.JsResult?,
        ): Boolean {
            result?.cancel()
            return true
        }

        override fun onJsConfirm(
            view: WebView?,
            url: String?,
            message: String?,
            result: android.webkit.JsResult?,
        ): Boolean {
            result?.cancel()
            return true
        }

        override fun onJsPrompt(
            view: WebView?,
            url: String?,
            message: String?,
            defaultValue: String?,
            result: android.webkit.JsPromptResult?,
        ): Boolean {
            result?.cancel()
            return true
        }
    }

    companion object {
        private const val CHANNEL_PREFIX = "jingyu/official_web_view_"
        private const val BACK_PROBE_TIMEOUT_MS = 1_200L
        private const val IME_MIN_FRACTION = 0.15f
        private const val OUTCOME_IME_HIDDEN = "imeHidden"
        private const val OUTCOME_WEB_LAYER_CLOSED = "webLayerClosed"
        private const val OUTCOME_UNHANDLED = "unhandled"
    }
}
