package com.jingyu.client_flutter

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color
import android.net.Uri
import android.util.Log
import android.view.View
import android.view.ViewGroup
import android.webkit.ConsoleMessage
import android.webkit.CookieManager
import android.webkit.GeolocationPermissions
import android.webkit.PermissionRequest
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.WebMessageCompat
import androidx.webkit.WebViewAssetLoader
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileInputStream

/**
 * Registers the `jingyu/plugin_view` PlatformView used by
 * `PluginWebViewAndroidView`.
 *
 * The hosting Flutter app registers this class in `MainActivity`, so no
 * Android manifest, Gradle dependency or generated plugin entry is added by a
 * plugin package.
 */
class PluginWebViewPlugin : FlutterPlugin {
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        binding.platformViewRegistry.registerViewFactory(
            VIEW_TYPE,
            PluginWebViewFactory(binding.binaryMessenger),
        )
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        // Flutter disposes each view; nothing is held per engine.
    }

    companion object {
        const val VIEW_TYPE = "jingyu/plugin_view"
    }
}

internal class PluginWebViewFactory(
    private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val params = (args as? Map<*, *>)
            ?.entries
            ?.mapNotNull { (key, value) -> (key as? String)?.let { it to value } }
            ?.toMap()
            .orEmpty()
        return PluginWebViewPlatformView(context, viewId, params, messenger)
    }
}

/**
 * One plugin page in a hardened WebView.
 *
 * - Only the package's staged directory is served, under a unique private
 *   HTTPS host; every other request is answered with 403/404 and navigation
 *   away from the page is blocked.
 * - The page talks to Dart through the object WebViewCompat.addWebMessageListener
 *   injects (`JingyuPluginBridge` by default), on that origin only.
 * - Dart drives the view over `jingyu/plugin_view_<id>` (start, send, pause,
 *   resume); the view reports `message` and `failure`.
 */
internal class PluginWebViewPlatformView(
    private val context: Context,
    viewId: Int,
    params: Map<String, Any?>,
    messenger: BinaryMessenger,
) : PlatformView, MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL_PREFIX + viewId)
    private val config = LaunchConfig.parse(params)

    // The WebView sits in a container so it can be dropped after its renderer is gone.
    private val container = FrameLayout(context)
    private var webView: WebView?
    private var started = false
    private var replyProxy: JavaScriptReplyProxy? = null
    private val pending = java.util.ArrayDeque<String>()

    init {
        val view = WebView(context)
        container.addView(
            view,
            ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT),
        )
        webView = view
        channel.setMethodCallHandler(this)
    }

    override fun getView(): View = container

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> start(result)
            "send" -> {
                val json = call.arguments as? String
                if (json == null) {
                    result.error("bad_args", "send takes one String.", null)
                } else {
                    send(json)
                    result.success(null)
                }
            }
            "pause" -> {
                webView?.onPause()
                result.success(null)
            }
            "resume" -> {
                webView?.onResume()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    override fun dispose() {
        channel.setMethodCallHandler(null)
        dropWebView()
    }

    private fun start(result: MethodChannel.Result) {
        val view = webView
        if (view == null) {
            result.error("crashed", "The plugin page's renderer is gone.", null)
            return
        }
        if (started) {
            result.success(null)
            return
        }
        val launch = config
        if (launch == null) {
            result.error("bad_config", "Plugin page launch parameters are invalid.", null)
            return
        }
        if (!launch.assetRoot.isDirectory) {
            result.error("bad_config", "The staged plugin directory is missing.", null)
            return
        }
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            val version = WebViewCompat.getCurrentWebViewPackage(context)?.versionName ?: "unknown"
            result.error("unsupported", "WebView $version has no WebMessageListener.", null)
            return
        }
        started = true
        configure(view, launch)
        view.loadUrl(launch.entryUrl)
        result.success(null)
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun configure(view: WebView, launch: LaunchConfig) {
        with(view.settings) {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            setGeolocationEnabled(false)
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            setSupportZoom(false)
            setSupportMultipleWindows(false)
            javaScriptCanOpenWindowsAutomatically = false
            mediaPlaybackRequiresUserGesture = true
        }
        CookieManager.getInstance().setAcceptThirdPartyCookies(view, false)
        view.setBackgroundColor(Color.TRANSPARENT)
        view.setDownloadListener { _, _, _, _, _ -> }
        view.webViewClient = PageClient(launch, assetLoader(launch))
        view.webChromeClient = ChromePolicy()
        WebViewCompat.addWebMessageListener(
            view,
            launch.bridgeName,
            setOf(launch.origin),
        ) { _, message, _, isMainFrame, proxy ->
            onPageMessage(message, isMainFrame, proxy)
        }
    }

    private fun assetLoader(launch: LaunchConfig): WebViewAssetLoader = WebViewAssetLoader.Builder()
        .setDomain(launch.originHost)
        .addPathHandler(URL_PREFIX, PluginAssetHandler(launch.assetRoot, launch.csp))
        .build()

    // A reply proxy belongs to the document that posted it. The first message
    // publishes it and releases what Dart sent before the page was ready.
    private fun onPageMessage(message: WebMessageCompat, isMainFrame: Boolean, proxy: JavaScriptReplyProxy) {
        if (!isMainFrame || message.type != WebMessageCompat.TYPE_STRING) return
        val data = message.data ?: return
        val first = replyProxy == null
        replyProxy = proxy
        channel.invokeMethod("message", data)
        if (first) {
            while (true) {
                val held = pending.pollFirst() ?: break
                proxy.postMessage(held)
            }
        }
    }

    private fun send(json: String) {
        val proxy = replyProxy
        if (proxy != null) {
            proxy.postMessage(json)
        } else if (webView != null) {
            if (pending.size >= MAX_PENDING) pending.pollFirst()
            pending.addLast(json)
        }
    }

    private fun fail(kind: String, detail: String) {
        channel.invokeMethod("failure", mapOf("kind" to kind, "detail" to detail))
    }

    private fun dropWebView() {
        val view = webView ?: return
        webView = null
        replyProxy = null
        pending.clear()
        container.removeView(view)
        view.destroy()
    }

    private inner class PageClient(
        private val launch: LaunchConfig,
        private val loader: WebViewAssetLoader,
    ) : WebViewClient() {
        // Runs on a WebView worker thread; it reads only immutable state.
        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
            val url = request.url
            if (url.scheme == "data" || url.scheme == "blob") return null
            val sameOrigin = url.scheme == "https" && url.host == launch.originHost
            if (!sameOrigin) return empty(403, "Forbidden", launch.csp)
            return loader.shouldInterceptRequest(url)
                ?: empty(404, "Not Found", launch.csp)
        }

        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            val url = request.url
            val allowed = url.scheme == "https" && url.host == launch.originHost &&
                url.path.orEmpty().startsWith(URL_PREFIX)
            return !allowed
        }

        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
            if (request.isForMainFrame) fail("loadFailed", "${error.errorCode} ${error.description}")
        }

        override fun onReceivedHttpError(
            view: WebView,
            request: WebResourceRequest,
            errorResponse: WebResourceResponse,
        ) {
            if (request.isForMainFrame && errorResponse.statusCode >= 400) {
                fail("loadFailed", "HTTP ${errorResponse.statusCode}")
            }
        }

        // Returning true keeps the app alive; this WebView is unusable afterwards.
        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            if (view === webView) {
                dropWebView()
                fail(
                    "crashed",
                    if (detail.didCrash()) "The renderer crashed." else "The system stopped the renderer.",
                )
            }
            return true
        }
    }

    /** Page console warnings/errors are reduced to source location and level; message text is not logged. */
    private class ChromePolicy : WebChromeClient() {
        override fun onConsoleMessage(message: ConsoleMessage): Boolean {
            val level = message.messageLevel()
            if (level == ConsoleMessage.MessageLevel.ERROR || level == ConsoleMessage.MessageLevel.WARNING) {
                Log.w(TAG, "${message.sourceId()}:${message.lineNumber()} ${level.name}")
            }
            return true
        }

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
            fileChooserParams: WebChromeClient.FileChooserParams?,
        ): Boolean = false
    }

    /** Serves only plain files below the staged package root. */
    private class PluginAssetHandler(
        private val root: File,
        private val csp: String,
    ) : WebViewAssetLoader.PathHandler {
        private val canonicalRoot = root.canonicalFile

        override fun handle(path: String): WebResourceResponse? {
            val relative = path.removePrefix(URL_PREFIX).removePrefix("/")
            if (!isPlainRelative(relative)) return null
            val target = File(canonicalRoot, relative).canonicalFile
            val prefix = canonicalRoot.path + File.separator
            if (!target.path.startsWith(prefix) || !target.isFile) return null
            val mime = mimeOf(target.name)
            val encoding = if (
                mime.startsWith("text/") || mime == "application/json"
            ) "UTF-8" else null
            val headers = mutableMapOf(
                "Content-Security-Policy" to csp,
                "X-Content-Type-Options" to "nosniff",
                "Referrer-Policy" to "no-referrer",
                "Cache-Control" to "no-store",
            )
            if (encoding != null) headers["Content-Type"] = "$mime; charset=$encoding"
            return WebResourceResponse(
                mime,
                encoding,
                200,
                "OK",
                headers,
                FileInputStream(target),
            )
        }
    }

    private class LaunchConfig(
        val assetRoot: File,
        val originHost: String,
        val entryPath: String,
        val bridgeName: String,
        val csp: String,
    ) {
        val origin: String = "https://$originHost"
        val entryUrl: String = "$origin$entryPath"

        companion object {
            fun parse(params: Map<String, Any?>): LaunchConfig? {
                val rootPath = params["assetRootPath"] as? String ?: return null
                val originHost = params["originHost"] as? String ?: return null
                val entryPath = params["entryPath"] as? String ?: return null
                val bridgeName = params["bridgeName"] as? String ?: return null
                val csp = params["csp"] as? String ?: return null
                if (!HOST.matches(originHost)) return null
                if (!BRIDGE.matches(bridgeName)) return null
                if (!csp.startsWith("default-src 'none';")) return null
                if (!entryPath.startsWith(URL_PREFIX)) return null
                if (!isPlainRelative(entryPath.removePrefix(URL_PREFIX))) return null
                if (rootPath.isEmpty() || rootPath.contains('\u0000')) return null
                return LaunchConfig(File(rootPath), originHost, entryPath, bridgeName, csp)
            }
        }
    }

    companion object {
        private const val TAG = "JingyuPlugin"
        private const val CHANNEL_PREFIX = "jingyu/plugin_view_"
        private const val URL_PREFIX = "/plugin/"
        private const val MAX_PENDING = 64
        private val HOST = Regex("[0-9a-f]{24}\\.plugin\\.jingyu\\.invalid")
        private val BRIDGE = Regex("[A-Za-z_$][A-Za-z0-9_$]*")

        /** A relative path of plain segments: no leading slash, no empty, `.` or `..`. */
        private fun isPlainRelative(path: String): Boolean =
            path.isNotEmpty() && '\\' !in path && '\u0000' !in path &&
                path.split('/').none { it.isEmpty() || it == "." || it == ".." }

        private fun mimeOf(name: String): String = when (name.substringAfterLast('.', "").lowercase()) {
            "html", "htm" -> "text/html"
            "js", "mjs" -> "text/javascript"
            "css" -> "text/css"
            "json" -> "application/json"
            "txt", "md" -> "text/plain"
            "png" -> "image/png"
            "jpg", "jpeg" -> "image/jpeg"
            "webp" -> "image/webp"
            "gif" -> "image/gif"
            "svg" -> "image/svg+xml"
            "ico" -> "image/x-icon"
            "woff" -> "font/woff"
            "woff2" -> "font/woff2"
            "ttf" -> "font/ttf"
            "otf" -> "font/otf"
            "mp3" -> "audio/mpeg"
            "wav" -> "audio/wav"
            "ogg" -> "audio/ogg"
            "mp4" -> "video/mp4"
            "webm" -> "video/webm"
            "wasm" -> "application/wasm"
            else -> "application/octet-stream"
        }

        private fun empty(status: Int, reason: String, csp: String) = WebResourceResponse(
            "text/plain",
            "utf-8",
            status,
            reason,
            mapOf(
                "Content-Security-Policy" to csp,
                "X-Content-Type-Options" to "nosniff",
                "Cache-Control" to "no-store",
            ),
            ByteArrayInputStream(ByteArray(0)),
        )
    }
}