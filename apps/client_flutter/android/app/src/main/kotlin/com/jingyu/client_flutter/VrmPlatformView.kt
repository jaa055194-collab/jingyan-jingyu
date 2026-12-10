package com.jingyu.client_flutter

import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.ApplicationInfo
import android.graphics.Bitmap
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.RenderProcessGoneDetail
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
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap

/**
 * The native side of the `jingyu/vrm_view` platform view: a local-only WebView that shows one
 * VRM. It serves either the bundled synthetic default or exactly one stored model file from
 * `<noBackupFilesDir>/vrm/models/<id>/model.vrm` through a 128-bit token route, and it never loads
 * anything else. The page never fetches the network, creates no audio context and plays no sound.
 *
 * Channel protocol (fixed; the Dart host and its test fake implement the other side):
 * - Native to Dart: `message` (a string the page posted, unquoted), `pageError` (a string) and
 *   `renderProcessGone {didCrash}`. These wait for Dart's first call, so none reaches the channel
 *   before the Dart host has set its handler.
 * - Dart to native: none. The model is fixed when the view is created.
 *
 * The page says `{"event":"ready"}` after its first frame and `{"event":"error","code":...}` when
 * the model cannot be read or decoded; [VrmAvatarView] waits for the first of them.
 */
internal class VrmPlatformView(
    context: Context,
    viewId: Int,
    messenger: BinaryMessenger,
    modelPath: String?,
) : PlatformView {
    private val appContext: Context = context.applicationContext
    private val channel = MethodChannel(messenger, "${VrmViewPlugin.VIEW_TYPE}/$viewId")
    private val container = FrameLayout(context)
    private val handler = Handler(Looper.getMainLooper())

    /** Issued tokens and the canonical model files they serve; read on WebView IO threads. */
    private val tokens = ConcurrentHashMap<String, File>()

    private val pending = ArrayList<Pair<String, Any?>>()
    private var dartReady = false
    private var flushScheduled = false

    private var webView: WebView? = null
    private var listening = false
    private var replyProxy: JavaScriptReplyProxy? = null
    private var gone = false
    private var disposed = false

    private val assetLoader = WebViewAssetLoader.Builder()
        .setDomain(VrmViewerRoutes.DOMAIN)
        .addPathHandler(Live2DViewerRoutes.VIEWER_PREFIX) { path -> respond(VrmViewerRoutes.viewer(path)) }
        .addPathHandler(VrmViewerRoutes.MODEL_PREFIX) { path -> respond(VrmViewerRoutes.model(path, tokens)) }
        .build()

    private val client = object : WebViewClient() {
        override fun shouldInterceptRequest(
            view: WebView,
            request: WebResourceRequest,
        ): WebResourceResponse = assetLoader.shouldInterceptRequest(request.url) ?: forbidden()

        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
            true

        override fun onReceivedError(
            view: WebView,
            request: WebResourceRequest,
            error: WebResourceError,
        ) {
            if (request.isForMainFrame) {
                invoke("pageError", "load_error:${error.errorCode}:${error.description}")
            }
        }

        override fun onReceivedHttpError(
            view: WebView,
            request: WebResourceRequest,
            errorResponse: WebResourceResponse,
        ) {
            if (request.isForMainFrame) invoke("pageError", "http_error:${errorResponse.statusCode}")
        }

        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            if (!gone) {
                gone = true
                destroyWebView()
                invoke("renderProcessGone", mapOf("didCrash" to detail.didCrash()))
            }
            return true
        }
    }

    init {
        // Dart's `attach` is the first call; it only marks the channel ready so held page events
        // (an early boot/ready) can be delivered after Dart installed its handler.
        channel.setMethodCallHandler { _: MethodCall, result: MethodChannel.Result ->
            result.success(null)
            scheduleFlush()
        }
        container.setBackgroundColor(Color.TRANSPARENT)
        start(context, modelPath)
    }

    override fun getView(): View = container

    override fun dispose() {
        if (disposed) return
        disposed = true
        channel.setMethodCallHandler(null)
        handler.removeCallbacksAndMessages(null)
        pending.clear()
        tokens.clear()
        destroyWebView()
    }

    private fun start(context: Context, modelPath: String?) {
        val view = try {
            WebView(context)
        } catch (e: Exception) {
            fail("webview_unavailable")
            return
        }
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            view.destroy()
            fail("web_message_listener_unsupported")
            return
        }
        configure(view)
        val baseUrl = modelBaseUrl(modelPath)
        if (baseUrl == null && modelPath != null) {
            invoke("pageError", "bad_model_path")
        }
        WebViewCompat.addWebMessageListener(view, BRIDGE, setOf(VrmViewerRoutes.ORIGIN)) {
                _, message, sourceOrigin, isMainFrame, proxy ->
            onPageMessage(message, sourceOrigin.toString(), isMainFrame, proxy)
        }
        listening = true
        webView = view
        container.addView(
            view,
            ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT),
        )
        view.loadUrl(VrmViewerRoutes.viewerUrl(baseUrl))
    }

    /**
     * Issues a token for exactly the stored model file [modelPath], or null for the bundled
     * default. A path outside `<noBackupFilesDir>/vrm/models/<id>/model.vrm` gets no token.
     */
    private fun modelBaseUrl(modelPath: String?): String? {
        if (modelPath == null) return null
        val storeRoot = appContext.noBackupFilesDir?.let { VrmViewerRoutes.storeDirectory(it) } ?: return null
        val file = VrmViewerRoutes.persistedModelFile(storeRoot, modelPath) ?: return null
        val token = VrmViewerRoutes.newToken(random)
        tokens[token] = file
        return VrmViewerRoutes.modelBaseUrl(token)
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun configure(view: WebView) {
        view.settings.run {
            javaScriptEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            setGeolocationEnabled(false)
            setSupportMultipleWindows(false)
            javaScriptCanOpenWindowsAutomatically = false
        }
        view.setBackgroundColor(Color.TRANSPARENT)
        view.isVerticalScrollBarEnabled = false
        view.isHorizontalScrollBarEnabled = false
        view.webViewClient = client
        if ((appContext.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0) {
            WebView.setWebContentsDebuggingEnabled(true)
        }
    }

    private fun onPageMessage(
        message: WebMessageCompat,
        origin: String,
        isMainFrame: Boolean,
        proxy: JavaScriptReplyProxy,
    ) {
        if (disposed || gone || !isMainFrame || !Live2DViewerRoutes.isViewerOrigin(origin)) return
        replyProxy = proxy
        invoke("message", if (message.type == WebMessageCompat.TYPE_STRING) message.data else null)
    }

    private fun invoke(method: String, arguments: Any?) {
        if (disposed) return
        if (dartReady) channel.invokeMethod(method, arguments) else pending.add(method to arguments)
    }

    /**
     * After Dart's first call, sends the held calls in order. Posting runs them after the reply
     * to that call and outside its handler, which also suits merged UI and platform threads.
     */
    private fun scheduleFlush() {
        if (dartReady || flushScheduled) return
        flushScheduled = true
        handler.post {
            if (disposed) return@post
            dartReady = true
            val held = pending.toList()
            pending.clear()
            for ((method, arguments) in held) channel.invokeMethod(method, arguments)
        }
    }

    private fun fail(code: String) {
        gone = true
        invoke("pageError", code)
    }

    private fun destroyWebView() {
        val view = webView ?: return
        webView = null
        replyProxy = null
        if (listening) {
            listening = false
            if (!gone) {
                try {
                    WebViewCompat.removeWebMessageListener(view, BRIDGE)
                } catch (e: RuntimeException) {
                    // The WebView is destroyed next anyway.
                }
            }
        }
        container.removeView(view)
        if (!gone) view.stopLoading()
        view.destroy()
    }

    /** Runs on a WebView IO thread. */
    private fun respond(route: VrmViewerRoutes.Route): WebResourceResponse =
        when (route) {
            is VrmViewerRoutes.Route.Asset ->
                ok(route.mimeType) { appContext.assets.open(route.assetPath) }
            is VrmViewerRoutes.Route.Staged ->
                ok(route.mimeType) { FileInputStream(route.file) }
            VrmViewerRoutes.Route.NotFound -> status(404, "Not Found")
            VrmViewerRoutes.Route.Forbidden -> forbidden()
        }

    private fun ok(mimeType: String, open: () -> InputStream): WebResourceResponse {
        val data = try {
            open()
        } catch (e: IOException) {
            return status(404, "Not Found")
        }
        val text = mimeType.startsWith("text/") || mimeType == "application/json"
        return WebResourceResponse(mimeType, if (text) "utf-8" else null, 200, "OK", emptyMap(), data)
    }

    internal class Factory(private val messenger: BinaryMessenger) :
        PlatformViewFactory(StandardMessageCodec.INSTANCE) {
        override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
            val map = (args as? Map<*, *>)?.entries
                ?.mapNotNull { (key, value) -> (key as? String)?.let { it to value } }
                ?.toMap()
                .orEmpty()
            return VrmPlatformView(context, viewId, messenger, map["modelPath"] as? String)
        }
    }

    private companion object {
        const val BRIDGE = "VrmBridge"
        val random = SecureRandom()

        fun status(code: Int, reason: String) = WebResourceResponse(
            "text/plain",
            "utf-8",
            code,
            reason,
            emptyMap(),
            ByteArrayInputStream(ByteArray(0)),
        )

        fun forbidden() = status(403, "Forbidden")
    }
}