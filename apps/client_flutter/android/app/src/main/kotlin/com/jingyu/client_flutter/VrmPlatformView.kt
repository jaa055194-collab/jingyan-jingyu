package com.jingyu.client_flutter

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color
import android.view.View
import android.view.ViewGroup
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.webkit.WebViewAssetLoader
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.ByteArrayInputStream

/**
 * A deliberately small, local-only WebView for the default VRM fallback.
 *
 * Unlike the Live2D platform view it has no model-serving channel: the default
 * synthetic VRM is a bundled asset and the page never fetches network data or
 * creates audio. It is created only after the Live2D card reports failure.
 */
internal class VrmPlatformView(context: Context) : PlatformView {
    private val container = FrameLayout(context)
    private var webView: WebView? = null

    private val assetLoader = WebViewAssetLoader.Builder()
        .setDomain(Live2DViewerRoutes.DOMAIN)
        .addPathHandler(Live2DViewerRoutes.VIEWER_PREFIX) { path ->
            when (val route = Live2DViewerRoutes.viewer(path)) {
                is Live2DViewerRoutes.Route.Asset -> {
                    try {
                        WebResourceResponse(
                            route.mimeType,
                            null,
                            context.assets.open(route.assetPath),
                        )
                    } catch (_: Exception) {
                        forbidden()
                    }
                }
                else -> forbidden()
            }
        }
        .build()

    private val client = object : WebViewClient() {
        override fun shouldInterceptRequest(
            view: WebView,
            request: WebResourceRequest,
        ): WebResourceResponse = assetLoader.shouldInterceptRequest(request.url) ?: forbidden()

        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
            true
    }

    init {
        container.setBackgroundColor(Color.TRANSPARENT)
        val view = WebView(context)
        @SuppressLint("SetJavaScriptEnabled")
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
        webView = view
        container.addView(
            view,
            ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        view.loadUrl(Live2DViewerRoutes.VRM_VIEWER_URL)
    }

    override fun getView(): View = container

    override fun dispose() {
        webView?.stopLoading()
        webView?.destroy()
        webView = null
        container.removeAllViews()
    }

    private fun forbidden(): WebResourceResponse =
        WebResourceResponse("text/plain", "utf-8", ByteArrayInputStream(ByteArray(0)))

    internal class Factory : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
        override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
            VrmPlatformView(context)
    }

    companion object {
        const val VIEW_TYPE = "jingyu/vrm_view"
    }
}
