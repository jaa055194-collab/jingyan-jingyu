package com.jingyu.client_flutter

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.ImageFormat
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.PointF
import android.graphics.Rect
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.params.StreamConfigurationMap
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.FaceDetector
import android.media.Image
import android.media.ImageReader
import android.media.MediaRecorder
import android.os.Handler
import android.os.HandlerThread
import android.util.Size
import android.view.Surface
import android.view.WindowManager
import java.io.ByteArrayOutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt

// 采集（16 kHz 单声道 PCM16）与 VAD 参数。
private const val SAMPLE_RATE = 16_000
private const val FRAME_SAMPLES = 960 // 60 ms
private const val BYTES_PER_SAMPLE = 2
private const val MAX_UTTERANCE_BYTES = 2 * 1024 * 1024
private const val MAX_UTTERANCE_MS = 30_000
private const val MIN_UTTERANCE_MS = 500
private const val MIN_SPEECH_MS = 250
private const val SILENCE_MS = 600
private const val PREROLL_MS = 500

// 画面（1280 长边、≤1 MiB、去 EXIF 的 JPEG）。
private const val MAX_IMAGE_BYTES = 1024 * 1024
private const val MAX_IMAGE_EDGE = 1280
private const val JPEG_QUALITY = 85
private const val CAMERA_TIMEOUT_MS = 8_000L

/**
 * 通话原生媒体（阶段七，FR-32/33）。
 *
 * - [startCapture]/[stopCapture]：`AudioRecord`（16 kHz 单声道 PCM16，
 *   `VOICE_COMMUNICATION`）持续采集，按 60 ms 帧能量 VAD 分句：
 *   ≥250 ms 语音开始、≥600 ms 静音结束、单句 0.5–30 s、≤2 MiB，
 *   每句以内存 WAV bytes 通过 [event] 的 `onUtterance` 回调；
 * - [captureVisionFrame]：Camera2 单帧（后摄优先，长边 ≤1280），
 *   `android.media.FaceDetector` 人脸框外扩 1.25× 像素化（无人脸时整帧
 *   像素化，隐私优先），重编码 JPEG 去 EXIF，返回 ≤1 MiB bytes 与长边；
 * - **不播放任何声音**；没有文件写入（全部内存 Bitmap/JPEG/WAV）。
 *
 * 权限请求与 Activity Result 由 MainActivity 负责；本类只做媒体与诚实失败
 * 映射（`permission_denied` 由 MainActivity 返回）。
 */
internal class VoiceCallMedia(
    private val context: Context,
    private val event: (String, Map<String, Any?>) -> Unit,
) {
    private val lock = Any()
    private var capture: AudioCapture? = null
    private val visionBusy = AtomicBoolean(false)

    /** 开始持续采集；返回 false 表示设备/通道不可用（权限在 Activity 层）。 */
    fun startCapture(): Boolean {
        synchronized(lock) {
            if (capture != null) return true
            val started = AudioCapture()
            if (!started.begin()) {
                started.shutdown()
                return false
            }
            capture = started
            return true
        }
    }

    /** 立即停止并释放 `AudioRecord`；重复调用安全。 */
    fun stopCapture() {
        val current = synchronized(lock) {
            val value = capture
            capture = null
            value
        }
        current?.shutdown()
    }

    /** 抓取一张脱敏画面帧；回调结果只会有一个 `ok` 或 `reason`。 */
    fun captureVisionFrame(callback: (Map<String, Any?>) -> Unit) {
        if (!visionBusy.compareAndSet(false, true)) {
            callback(mapOf("ok" to false, "reason" to "busy"))
            return
        }
        val worker = Thread({
            val result = try {
                VisionCapture(context).capture()
            } catch (_: Throwable) {
                // 异常里可能带设备/URI 信息：只回稳定原因。
                mapOf("ok" to false, "reason" to "camera_unavailable")
            }
            visionBusy.set(false)
            callback(result)
        }, "jingyu-vision-frame")
        worker.start()
    }

    /** Activity 销毁时释放全部原生资源。 */
    fun release() {
        stopCapture()
    }

    /**
     * 能量 VAD 采集线程。
     */
    private inner class AudioCapture : Thread("jingyu-audio-capture") {
        private val running = AtomicBoolean(true)
        @Volatile
        private var record: AudioRecord? = null

        private val frameBytes = FRAME_SAMPLES * BYTES_PER_SAMPLE
        private val minSpeechFrames = ceil(MIN_SPEECH_MS / 60.0).toInt()
        private val silenceFrames = ceil(SILENCE_MS / 60.0).toInt()
        private val prerollFrames = ceil(PREROLL_MS / 60.0).toInt()

        fun begin(): Boolean {
            val minBuffer = AudioRecord.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
            )
            if (minBuffer <= 0) return false
            val recorder = try {
                AudioRecord(
                    MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    max(minBuffer, frameBytes * 16),
                )
            } catch (_: Exception) {
                return false
            }
            if (recorder.state != AudioRecord.STATE_INITIALIZED) {
                recorder.release()
                return false
            }
            record = recorder
            try {
                recorder.startRecording()
            } catch (_: Exception) {
                recorder.release()
                record = null
                return false
            }
            start()
            return true
        }

        fun shutdown() {
            running.set(false)
            val recorder = record
            try {
                recorder?.stop()
            } catch (_: Exception) {
                // 已停止/未初始化时忽略。
            }
        }

        override fun run() {
            val recorder = record ?: return
            val frame = ShortArray(FRAME_SAMPLES)
            val preRoll = ArrayDeque<ByteArray>()
            val utterance = ByteArrayOutputStream()
            var noiseFloor = 220.0
            var voicedRun = 0
            var silentRun = 0
            var speechStarted = false
            var utteranceFrames = 0
            try {
                while (running.get()) {
                    val read = recorder.read(frame, 0, frame.size)
                    if (read <= 0) {
                        if (read == AudioRecord.ERROR_INVALID_OPERATION ||
                            read == AudioRecord.ERROR_BAD_VALUE
                        ) {
                            break
                        }
                        continue
                    }
                    val chunk = pcmBytes(frame, read)
                    val level = rms(frame, read)
                    if (!speechStarted) {
                        preRoll.addLast(chunk)
                        while (preRoll.size > prerollFrames) preRoll.removeFirst()
                        if (level >= threshold(noiseFloor)) {
                            voicedRun++
                            if (voicedRun >= minSpeechFrames) {
                                utterance.reset()
                                for (item in preRoll) utterance.write(item)
                                utteranceFrames = preRoll.size
                                preRoll.clear()
                                speechStarted = true
                                silentRun = 0
                            }
                        } else {
                            voicedRun = 0
                            noiseFloor = adapt(noiseFloor, level)
                        }
                        continue
                    }
                    utterance.write(chunk)
                    utteranceFrames++
                    if (level >= threshold(noiseFloor)) {
                        silentRun = 0
                    } else {
                        silentRun++
                        noiseFloor = adapt(noiseFloor, level)
                    }
                    when {
                        utterance.size() >= MAX_UTTERANCE_BYTES ||
                            utteranceFrames * 60 >= MAX_UTTERANCE_MS -> {
                            emit(utterance.toByteArray())
                            speechStarted = false
                            voicedRun = 0
                            silentRun = 0
                            utterance.reset()
                            utteranceFrames = 0
                        }
                        silentRun >= silenceFrames -> {
                            if (utteranceFrames * 60 >= MIN_UTTERANCE_MS) {
                                emit(utterance.toByteArray())
                            }
                            speechStarted = false
                            voicedRun = 0
                            silentRun = 0
                            utterance.reset()
                            utteranceFrames = 0
                        }
                    }
                }
            } finally {
                try {
                    recorder.stop()
                } catch (_: Exception) {
                    // 已停止。
                }
                recorder.release()
                record = null
                preRoll.clear()
                utterance.reset()
            }
        }

        private fun emit(pcm: ByteArray) {
            if (!running.get() || pcm.isEmpty()) return
            val wav = wavOf(pcm)
            if (wav.size > MAX_UTTERANCE_BYTES) return
            val bytes = pcm.size
            val durationMs = bytes * 1000 / (SAMPLE_RATE * BYTES_PER_SAMPLE)
            event(
                "onUtterance",
                mapOf(
                    "bytes" to wav,
                    "sampleRate" to SAMPLE_RATE,
                    "channels" to 1,
                    "durationMs" to durationMs,
                ),
            )
        }
    }

    private fun threshold(noiseFloor: Double): Double = max(420.0, noiseFloor * 2.4)

    private fun adapt(noiseFloor: Double, level: Double): Double =
        (noiseFloor * 0.95 + level * 0.05).coerceIn(80.0, 2600.0)

    private fun rms(frame: ShortArray, count: Int): Double {
        var sum = 0.0
        for (index in 0 until count) {
            val value = frame[index].toDouble()
            sum += value * value
        }
        return sqrt(sum / count.coerceAtLeast(1))
    }

    private fun pcmBytes(frame: ShortArray, count: Int): ByteArray {
        val out = ByteArray(count * BYTES_PER_SAMPLE)
        for (index in 0 until count) {
            val value = frame[index].toInt()
            out[index * 2] = (value and 0xFF).toByte()
            out[index * 2 + 1] = ((value shr 8) and 0xFF).toByte()
        }
        return out
    }

    /**
     * 相机单帧抓取。全部在内存完成，不写文件、不写 EXIF。
     */
    private class VisionCapture(private val context: Context) {
        fun capture(): Map<String, Any?> {
            val manager = context.getSystemService(CameraManager::class.java)
                ?: return failure("camera_unavailable")
            val cameraId = pickCamera(manager) ?: return failure("camera_unavailable")
            val characteristics = try {
                manager.getCameraCharacteristics(cameraId)
            } catch (_: Exception) {
                return failure("camera_unavailable")
            }
            val map = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
                ?: return failure("camera_unavailable")
            val size = pickJpegSize(map) ?: return failure("camera_unavailable")
            val rotation = rotationDegrees(characteristics)
            val thread = HandlerThread("jingyu-camera-frame").also { it.start() }
            val handler = Handler(thread.looper)
            val reader = ImageReader.newInstance(size.width, size.height, ImageFormat.JPEG, 1)
            val imageReady = CountDownLatch(1)
            val captured = AtomicReference<Image?>()
            var device: CameraDevice? = null
            var session: CameraCaptureSession? = null
            try {
                reader.setOnImageAvailableListener({ source ->
                    try {
                        val image = source.acquireNextImage()
                        if (image != null && captured.compareAndSet(null, image)) {
                            imageReady.countDown()
                        } else {
                            image?.close()
                        }
                    } catch (_: Exception) {
                        imageReady.countDown()
                    }
                }, handler)
                val opened = CountDownLatch(1)
                try {
                    manager.openCamera(cameraId, object : CameraDevice.StateCallback() {
                        override fun onOpened(camera: CameraDevice) {
                            device = camera
                            opened.countDown()
                        }

                        override fun onDisconnected(camera: CameraDevice) {
                            camera.close()
                            opened.countDown()
                        }

                        override fun onError(camera: CameraDevice, error: Int) {
                            camera.close()
                            opened.countDown()
                        }
                    }, handler)
                } catch (_: Exception) {
                    return failure("camera_unavailable")
                }
                if (!opened.await(5, TimeUnit.SECONDS)) return failure("timeout")
                val camera = device ?: return failure("camera_unavailable")
                val configured = CountDownLatch(1)
                try {
                    camera.createCaptureSession(
                        listOf(reader.surface),
                        object : CameraCaptureSession.StateCallback() {
                            override fun onConfigured(created: CameraCaptureSession) {
                                session = created
                                configured.countDown()
                            }

                            override fun onConfigureFailed(created: CameraCaptureSession) {
                                configured.countDown()
                            }
                        },
                        handler,
                    )
                } catch (_: Exception) {
                    return failure("camera_unavailable")
                }
                if (!configured.await(5, TimeUnit.SECONDS)) return failure("timeout")
                val activeSession = session ?: return failure("camera_unavailable")
                val request = try {
                    camera.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE).apply {
                        addTarget(reader.surface)
                        set(
                            CaptureRequest.CONTROL_AF_MODE,
                            CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE,
                        )
                        set(
                            CaptureRequest.CONTROL_AE_MODE,
                            CaptureRequest.CONTROL_AE_MODE_ON,
                        )
                        // 像素由本类旋转成正立后再重编码，输出不带 EXIF。
                        set(CaptureRequest.JPEG_ORIENTATION, 0)
                    }.build()
                } catch (_: Exception) {
                    return failure("camera_unavailable")
                }
                try {
                    activeSession.capture(request, null, handler)
                } catch (_: Exception) {
                    return failure("camera_unavailable")
                }
                if (!imageReady.await(CAMERA_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
                    return failure("timeout")
                }
                val image = captured.getAndSet(null) ?: return failure("camera_unavailable")
                val jpeg = try {
                    val buffer = image.planes[0].buffer
                    ByteArray(buffer.remaining()).also { buffer.get(it) }
                } finally {
                    image.close()
                }
                return process(jpeg, rotation) ?: failure("invalid_result")
            } finally {
                try {
                    session?.close()
                } catch (_: Exception) {
                    // 已关闭。
                }
                try {
                    device?.close()
                } catch (_: Exception) {
                    // 已关闭。
                }
                reader.close()
                thread.quitSafely()
            }
        }

        private fun process(jpeg: ByteArray, rotationDegrees: Int): Map<String, Any?>? {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
            var sample = 1
            while (bounds.outWidth / (sample * 2) >= 1600 ||
                bounds.outHeight / (sample * 2) >= 1600
            ) {
                sample *= 2
            }
            val options = BitmapFactory.Options().apply {
                inSampleSize = sample
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }
            val decoded = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, options)
                ?: return null
            var oriented = decoded
            if (rotationDegrees != 0) {
                val matrix = Matrix().apply { postRotate(rotationDegrees.toFloat()) }
                oriented = Bitmap.createBitmap(
                    decoded,
                    0,
                    0,
                    decoded.width,
                    decoded.height,
                    matrix,
                    true,
                )
                if (oriented !== decoded) decoded.recycle()
            }
            var sized = oriented
            val longEdge = max(oriented.width, oriented.height)
            if (longEdge > MAX_IMAGE_EDGE) {
                val scale = MAX_IMAGE_EDGE.toFloat() / longEdge
                sized = Bitmap.createScaledBitmap(
                    oriented,
                    max(1, (oriented.width * scale).roundToInt()),
                    max(1, (oriented.height * scale).roundToInt()),
                    true,
                )
                if (sized !== oriented) oriented.recycle()
            }
            val blurred = pixelate(sized) ?: run {
                sized.recycle()
                return null
            }
            val encoded = encodeBounded(blurred)
            val edge = max(blurred.width, blurred.height)
            blurred.recycle()
            if (sized !== blurred) sized.recycle()
            if (encoded == null) return null
            return mapOf(
                "ok" to true,
                "mime" to "image/jpeg",
                "bytes" to encoded,
                "longEdge" to edge,
            )
        }

        /**
         * 人脸框外扩 1.25× 像素化。未检测到人脸时整帧像素化（隐私优先：
         * 不用“尽量发送原图”换取画面理解）。
         */
        private fun pixelate(source: Bitmap): Bitmap? {
            val rgb = try {
                source.copy(Bitmap.Config.RGB_565, false)
            } catch (_: Exception) {
                null
            } ?: return null
            val detector = FaceDetector(source.width, source.height, 3)
            val faces = arrayOfNulls<FaceDetector.Face>(3)
            val found = try {
                detector.findFaces(rgb, faces)
            } catch (_: Exception) {
                0
            } finally {
                // FaceDetector 没有公开 release()：交给 GC。
                rgb.recycle()
            }
            val output = try {
                source.copy(Bitmap.Config.ARGB_8888, true)
            } catch (_: Exception) {
                null
            } ?: return null
            val canvas = Canvas(output)
            val paint = Paint().apply {
                isFilterBitmap = false
                isAntiAlias = false
            }
            if (found <= 0) {
                block(canvas, paint, Rect(0, 0, source.width, source.height), source, 32)
                return output
            }
            for (index in 0 until found) {
                val face = faces[index] ?: continue
                val midpoint = PointF()
                face.getMidPoint(midpoint)
                val eyeDistance = face.eyesDistance()
                if (eyeDistance <= 0f) continue
                // FaceDetector 不直接给框：以两眼中点为中心、边长≈3×眼距近似，
                // 再按契约外扩 1.25×。
                val half = eyeDistance * 1.5f * 1.25f
                val left = (midpoint.x - half).toInt().coerceIn(0, source.width - 1)
                val top = (midpoint.y - half).toInt().coerceIn(0, source.height - 1)
                val right = (midpoint.x + half).toInt().coerceIn(left + 1, source.width)
                val bottom = (midpoint.y + half).toInt().coerceIn(top + 1, source.height)
                block(
                    canvas,
                    paint,
                    Rect(left, top, right, bottom),
                    source,
                    min(24, max(8, right - left)),
                )
            }
            return output
        }

        private fun block(
            canvas: Canvas,
            paint: Paint,
            rect: Rect,
            source: Bitmap,
            blockSize: Int,
        ) {
            if (rect.width() <= 0 || rect.height() <= 0) return
            val region = try {
                Bitmap.createBitmap(source, rect.left, rect.top, rect.width(), rect.height())
            } catch (_: Exception) {
                return
            }
            val smallWidth = max(1, rect.width() / blockSize)
            val smallHeight = max(1, rect.height() / blockSize)
            val small = Bitmap.createScaledBitmap(region, smallWidth, smallHeight, true)
            region.recycle()
            canvas.drawBitmap(small, null, rect, paint)
            small.recycle()
        }

        private fun encodeBounded(bitmap: Bitmap): ByteArray? {
            var quality = JPEG_QUALITY
            var encoded = encode(bitmap, quality)
            if (encoded != null && encoded.size <= MAX_IMAGE_BYTES) return encoded
            val reduced = try {
                Bitmap.createScaledBitmap(
                    bitmap,
                    max(1, (bitmap.width * 0.75f).roundToInt()),
                    max(1, (bitmap.height * 0.75f).roundToInt()),
                    true,
                )
            } catch (_: Exception) {
                null
            } ?: return null
            quality = 70
            encoded = encode(reduced, quality)
            if (reduced !== bitmap) reduced.recycle()
            return if (encoded != null && encoded.size <= MAX_IMAGE_BYTES) encoded else null
        }

        private fun encode(bitmap: Bitmap, quality: Int): ByteArray? {
            val stream = ByteArrayOutputStream()
            return try {
                if (!bitmap.compress(Bitmap.CompressFormat.JPEG, quality, stream)) {
                    null
                } else {
                    stream.toByteArray()
                }
            } catch (_: Exception) {
                null
            } finally {
                try {
                    stream.close()
                } catch (_: Exception) {
                    // 内存流关闭失败无影响。
                }
            }
        }

        private fun pickCamera(manager: CameraManager): String? {
            return try {
                val ids = manager.cameraIdList
                if (ids.isEmpty()) return null
                var back: String? = null
                var front: String? = null
                for (id in ids) {
                    val facing = manager.getCameraCharacteristics(id)
                        .get(CameraCharacteristics.LENS_FACING)
                    if (facing == CameraCharacteristics.LENS_FACING_BACK) back = id
                    if (facing == CameraCharacteristics.LENS_FACING_FRONT) front = id
                }
                back ?: front ?: ids.first()
            } catch (_: Exception) {
                null
            }
        }

        private fun pickJpegSize(map: StreamConfigurationMap): Size? {
            val sizes = try {
                map.getOutputSizes(ImageFormat.JPEG) ?: return null
            } catch (_: Exception) {
                return null
            }
            if (sizes.isEmpty()) return null
            val preferred = sizes.filter {
                val edge = max(it.width, it.height)
                edge in (MAX_IMAGE_EDGE / 2)..1920
            }
            if (preferred.isNotEmpty()) {
                return preferred.maxByOrNull { it.width.toLong() * it.height }
            }
            val bounded = sizes.filter { max(it.width, it.height) <= 1920 }
            if (bounded.isNotEmpty()) {
                return bounded.maxByOrNull { it.width.toLong() * it.height }
            }
            return sizes.minByOrNull { it.width.toLong() * it.height }
        }

        private fun rotationDegrees(characteristics: CameraCharacteristics): Int {
            val sensor = characteristics.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 0
            val facing = characteristics.get(CameraCharacteristics.LENS_FACING)
            val display = displayRotation()
            return if (facing == CameraCharacteristics.LENS_FACING_FRONT) {
                (sensor + display) % 360
            } else {
                (sensor - display + 360) % 360
            }
        }

        @Suppress("DEPRECATION")
        private fun displayRotation(): Int {
            val manager = context.getSystemService(WindowManager::class.java) ?: return 0
            return when (manager.defaultDisplay.rotation) {
                Surface.ROTATION_90 -> 90
                Surface.ROTATION_180 -> 180
                Surface.ROTATION_270 -> 270
                else -> 0
            }
        }

        private fun failure(reason: String): Map<String, Any?> =
            mapOf("ok" to false, "reason" to reason)
    }
}

/** PCM16 小端 + 44 字节 RIFF/WAVE 头；只在内存里生成。 */
private fun wavOf(pcm: ByteArray): ByteArray {
    val out = ByteArray(44 + pcm.size)
    writeAscii(out, 0, "RIFF")
    writeInt(out, 4, 36 + pcm.size)
    writeAscii(out, 8, "WAVE")
    writeAscii(out, 12, "fmt ")
    writeInt(out, 16, 16)
    writeShort(out, 20, 1) // PCM
    writeShort(out, 22, 1) // mono
    writeInt(out, 24, SAMPLE_RATE)
    writeInt(out, 28, SAMPLE_RATE * BYTES_PER_SAMPLE)
    writeShort(out, 32, BYTES_PER_SAMPLE)
    writeShort(out, 34, 16)
    writeAscii(out, 36, "data")
    writeInt(out, 40, pcm.size)
    pcm.copyInto(out, 44)
    return out
}

private fun writeAscii(target: ByteArray, offset: Int, text: String) {
    for (index in text.indices) {
        target[offset + index] = text[index].code.toByte()
    }
}

private fun writeInt(target: ByteArray, offset: Int, value: Int) {
    target[offset] = (value and 0xFF).toByte()
    target[offset + 1] = ((value shr 8) and 0xFF).toByte()
    target[offset + 2] = ((value shr 16) and 0xFF).toByte()
    target[offset + 3] = ((value shr 24) and 0xFF).toByte()
}

private fun writeShort(target: ByteArray, offset: Int, value: Int) {
    target[offset] = (value and 0xFF).toByte()
    target[offset + 1] = ((value shr 8) and 0xFF).toByte()
}
