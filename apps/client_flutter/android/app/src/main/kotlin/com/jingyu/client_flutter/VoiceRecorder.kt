package com.jingyu.client_flutter

import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import java.io.ByteArrayOutputStream

/**
 * Foreground-only voice recorder: 16 kHz mono 16-bit PCM, capped at 60 s and
 * emitted as a self-contained WAV (44-byte header). One recording at a time.
 * Reads happen on a dedicated thread; [stop] joins it and then builds the WAV,
 * [cancel] releases the microphone without producing media.
 */
internal class VoiceRecorder {
    companion object {
        const val SAMPLE_RATE = VoiceWaveEncoder.SAMPLE_RATE
        const val MAX_DURATION_MS = VoiceWaveEncoder.MAX_DURATION_MS
        private const val CHANNEL = AudioFormat.CHANNEL_IN_MONO
        private const val ENCODING = AudioFormat.ENCODING_PCM_16BIT
        private const val READ_BUFFER_MS = 100
    }

    private val lock = Any()
    private val pcm = ByteArrayOutputStream()
    private val running = java.util.concurrent.atomic.AtomicBoolean(false)
    private var worker: Thread? = null
    private var startedAt = 0L

    fun start(): Boolean {
        synchronized(lock) {
            if (worker != null) return false
            val minBuffer = AudioRecord.getMinBufferSize(SAMPLE_RATE, CHANNEL, ENCODING)
            if (minBuffer <= 0) return false
            val readBytes = maxOf(minBuffer, SAMPLE_RATE * 2 * READ_BUFFER_MS / 1000)
            val recorder = try {
                AudioRecord(
                    MediaRecorder.AudioSource.MIC,
                    SAMPLE_RATE,
                    CHANNEL,
                    ENCODING,
                    readBytes * 2
                )
            } catch (_: Exception) {
                return false
            }
            if (recorder.state != AudioRecord.STATE_INITIALIZED) {
                recorder.release()
                return false
            }
            pcm.reset()
            startedAt = System.currentTimeMillis()
            running.set(true)
            val thread = Thread(Runnable {
                val buffer = ByteArray(readBytes)
                try {
                    recorder.startRecording()
                    while (running.get()) {
                        val read = recorder.read(buffer, 0, buffer.size)
                        if (read > 0) {
                            synchronized(lock) {
                                if (running.get()) pcm.write(buffer, 0, read)
                            }
                            if (System.currentTimeMillis() - startedAt >= MAX_DURATION_MS) {
                                running.set(false)
                            }
                        } else if (read < 0) {
                            running.set(false)
                        }
                    }
                } catch (_: Exception) {
                    // A failed read ends this attempt; stop() still returns the
                    // bounded partial audio (or null when nothing was captured).
                } finally {
                    try {
                        recorder.stop()
                    } catch (_: Exception) {
                        // Recorder may never have started; release still runs.
                    }
                    recorder.release()
                }
            }, "jingyu-voice-recorder")
            worker = thread
            thread.start()
            return true
        }
    }

    /** Returns {bytes, durationMs, sampleRate} or null when nothing was captured. */
    fun stop(): Map<String, Any>? {
        val thread: Thread?
        synchronized(lock) {
            if (worker == null) return null
            running.set(false)
            thread = worker
        }
        try {
            thread?.join(2000)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        val data: ByteArray
        synchronized(lock) {
            worker = null
            data = VoiceWaveEncoder.capToMaxDurationBytes(pcm.toByteArray())
            pcm.reset()
        }
        if (data.isEmpty()) return null
        val durationMs = VoiceWaveEncoder.durationMs(data).toInt()
        if (durationMs < 1) return null
        return mapOf(
            "bytes" to VoiceWaveEncoder.encode(data),
            "durationMs" to durationMs,
            "sampleRate" to SAMPLE_RATE
        )
    }

    fun cancel() {
        val thread: Thread?
        synchronized(lock) {
            if (worker == null) {
                pcm.reset()
                return
            }
            running.set(false)
            thread = worker
            worker = null
        }
        try {
            thread?.join(2000)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        synchronized(lock) { pcm.reset() }
    }

}