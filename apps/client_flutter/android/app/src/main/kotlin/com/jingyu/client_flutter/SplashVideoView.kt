package com.jingyu.client_flutter

import android.content.Context
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Surface
import android.view.TextureView
import android.widget.FrameLayout
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.platform.PlatformView

/**
 * The native side of the first-launch film: a TextureView that plays the bundled main
 * film once and then loops the silent loop clip, talking to the Dart SplashVideoScreen
 * over the method channel `jingyu/splash_video/<viewId>`.
 *
 * Channel protocol (fixed; the Dart screen and its tests implement the other side):
 * - Dart to native: `ready` (no arguments) releases the events queued before Dart was
 *   listening; `pause` and `resume` follow the app lifecycle.
 * - Native to Dart: `ended` when the main film has finished and the loop has started,
 *   `tapped` when the user taps after that, and `error` (a string) when the film cannot
 *   be played. Taps before the main film has ended are not forwarded: the film plays once
 *   in full.
 *
 * Only the two bundled clips are ever opened; nothing is taken from the caller.
 */
internal class SplashVideoView(
    context: Context,
    viewId: Int,
    messenger: BinaryMessenger,
) : PlatformView {
    private val appContext = context.applicationContext
    private val channel = MethodChannel(messenger, "${SplashVideoPlugin.VIEW_TYPE}/$viewId")
    private val container = FrameLayout(context)
    private val texture = TextureView(context)
    private val handler = Handler(Looper.getMainLooper())
    private val pending = ArrayList<Pair<String, Any?>>()

    private var surface: Surface? = null
    private var player: MediaPlayer? = null
    private var videoWidth = 0
    private var videoHeight = 0
    private var ended = false
    private var paused = false
    private var dartReady = false
    private var disposed = false

    init {
        container.addView(
            texture,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        texture.isClickable = true
        texture.setOnClickListener {
            if (ended) {
                Log.i(TAG, "tap after the main film")
                send("tapped", null)
            }
        }
        texture.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
            override fun onSurfaceTextureAvailable(
                surfaceTexture: SurfaceTexture,
                width: Int,
                height: Int,
            ) {
                surface = Surface(surfaceTexture)
                startMain()
            }

            override fun onSurfaceTextureSizeChanged(
                surfaceTexture: SurfaceTexture,
                width: Int,
                height: Int,
            ) = fit()

            override fun onSurfaceTextureDestroyed(surfaceTexture: SurfaceTexture): Boolean {
                releasePlayer()
                surface?.release()
                surface = null
                return true
            }

            override fun onSurfaceTextureUpdated(surfaceTexture: SurfaceTexture) = Unit
        }
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "ready" -> {
                    dartReady = true
                    flush()
                    result.success(null)
                }
                "pause" -> {
                    paused = true
                    player?.takeIf { it.isPlaying }?.pause()
                    result.success(null)
                }
                "resume" -> {
                    paused = false
                    if (!ended) player?.start()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun getView(): FrameLayout = container

    override fun dispose() {
        disposed = true
        releasePlayer()
        surface?.release()
        surface = null
        channel.setMethodCallHandler(null)
        pending.clear()
    }

    /** Starts the main film, or the loop when the main film has already ended. */
    private fun startMain() {
        if (disposed || surface == null) return
        if (ended) play(LOOP_ASSET, looping = true) else play(MAIN_ASSET, looping = false)
    }

    private fun play(asset: String, looping: Boolean) {
        releasePlayer()
        try {
            val descriptor = appContext.assets.openFd(asset)
            val next = MediaPlayer()
            next.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                    .build(),
            )
            next.setDataSource(descriptor.fileDescriptor, descriptor.startOffset, descriptor.length)
            descriptor.close()
            next.setSurface(surface)
            next.isLooping = looping
            next.setOnVideoSizeChangedListener { _, width, height ->
                videoWidth = width
                videoHeight = height
                fit()
            }
            next.setOnPreparedListener { if (!paused) it.start() }
            next.setOnCompletionListener { onMainEnded() }
            next.setOnErrorListener { _, what, extra ->
                Log.w(TAG, "MediaPlayer error what=$what extra=$extra")
                send("error", "MediaPlayer error what=$what extra=$extra")
                true
            }
            next.prepareAsync()
            player = next
            Log.i(TAG, "playing $asset")
        } catch (error: Exception) {
            Log.w(TAG, "cannot open $asset", error)
            send("error", error.message ?: "cannot open $asset")
        }
    }

    private fun onMainEnded() {
        if (ended) return
        ended = true
        Log.i(TAG, "main film ended")
        send("ended", null)
        if (!disposed && surface != null) play(LOOP_ASSET, looping = true)
    }

    /** Letterboxes the film inside the view (the film is 9:16, the box may differ). */
    private fun fit() {
        val width = videoWidth.toFloat()
        val height = videoHeight.toFloat()
        val viewWidth = texture.width.toFloat()
        val viewHeight = texture.height.toFloat()
        if (width <= 0f || height <= 0f || viewWidth <= 0f || viewHeight <= 0f) return
        val scale = minOf(viewWidth / width, viewHeight / height)
        val matrix = Matrix()
        matrix.setScale(scale, scale)
        matrix.postTranslate((viewWidth - width * scale) / 2f, (viewHeight - height * scale) / 2f)
        texture.setTransform(matrix)
    }

    private fun releasePlayer() {
        player?.setOnCompletionListener(null)
        player?.setOnErrorListener(null)
        player?.setOnPreparedListener(null)
        player?.release()
        player = null
    }

    private fun send(method: String, payload: Any?) {
        if (disposed) return
        if (!dartReady) {
            pending.add(method to payload)
            return
        }
        handler.post {
            if (!disposed) channel.invokeMethod(method, payload)
        }
    }

    private fun flush() {
        val queued = pending.toList()
        pending.clear()
        queued.forEach { (method, payload) -> send(method, payload) }
    }

    private companion object {
        const val TAG = "SplashVideo"
        // Flutter assets are packaged under flutter_assets/ inside the APK.
        const val MAIN_ASSET = "flutter_assets/assets/splash/splash_main.mp4"
        const val LOOP_ASSET = "flutter_assets/assets/splash/splash_loop.mp4"
    }
}
