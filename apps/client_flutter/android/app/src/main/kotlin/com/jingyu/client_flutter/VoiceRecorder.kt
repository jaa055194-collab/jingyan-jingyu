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
        const val SAMPLE_RATE = 16000
        const val MAX_DURATION_MS = 60000L
        private const val CHANNEL = AudioFormat.CHANNEL_IN_MONO
        private const val ENCODING = AudioFormat.ENCODING_PCM_16BIT
        private const val READ_BUFFER_MS = 100
        private const val WAV_HEADER_BYTES = 44
        // 16 kHz * 60 s = 960 000 samples, kept as Int for array indexing.
        private const val MAX_SAMPLES = SAMPLE_RATE * 60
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
            var samples = pcm.size() / 2
            if (samples > MAX_SAMPLES) samples = MAX_SAMPLES
            data = pcm.toByteArray().copyOf(samples * 2)
            pcm.reset()
        }
        if (data.isEmpty()) return null
        val durationMs = (data.size / 2) * 1000 / SAMPLE_RATE
        if (durationMs < 1) return null
        return mapOf(
            "bytes" to wave(data),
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

    private fun wave(pcm: ByteArray): ByteArray {
        val out = ByteArray(WAV_HEADER_BYTES + pcm.size)
        writeAscii(out, 0, "RIFF")
        writeInt(out, 4, 36 + pcm.size)
        writeAscii(out, 8, "WAVE")
        writeAscii(out, 12, "fmt ")
        writeInt(out, 16, 16)
        writeShort(out, 20, 1) // PCM
        writeShort(out, 22, 1) // mono
        writeInt(out, 24, SAMPLE_RATE)
        writeInt(out, 28, SAMPLE_RATE * 2) // byte rate
        writeShort(out, 32, 2) // block align
        writeShort(out, 34, 16) // bits per sample
        writeAscii(out, 36, "data")
        writeInt(out, 40, pcm.size)
        pcm.copyInto(out, WAV_HEADER_BYTES)
        return out
    }

    private fun writeAscii(out: ByteArray, offset: Int, value: String) {
        for (index in value.indices) {
            out[offset + index] = value[index].code.toByte()
        }
    }

    private fun writeInt(out: ByteArray, offset: Int, value: Int) {
        out[offset] = (value and 0xff).toByte()
        out[offset + 1] = ((value ushr 8) and 0xff).toByte()
        out[offset + 2] = ((value ushr 16) and 0xff).toByte()
        out[offset + 3] = ((value ushr 24) and 0xff).toByte()
    }

    private fun writeShort(out: ByteArray, offset: Int, value: Int) {
        out[offset] = (value and 0xff).toByte()
        out[offset + 1] = ((value ushr 8) and 0xff).toByte()
    }
}