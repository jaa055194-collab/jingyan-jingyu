package com.jingyu.client_flutter

/**
 * Android-independent WAV encoding and 60 s capping for [VoiceRecorder].
 *
 * The recorder captures 16 kHz mono 16-bit PCM; this object owns the pure
 * transformations that used to live inline in VoiceRecorder so they can be
 * exercised by plain JVM unit tests without AudioRecord or a microphone:
 *   - capping PCM at 960 000 samples (60 s), always on a 2-byte sample
 *     boundary (an odd trailing byte is not a sample and is dropped);
 *   - wrapping PCM in a standard 44-byte RIFF/WAVE header;
 *   - whole-millisecond duration from the capped sample count.
 * Empty input stays empty (no header), matching VoiceRecorder's no-clip
 * semantics. Behavior is byte-for-byte identical to the old inline code.
 */
internal object VoiceWaveEncoder {
    const val SAMPLE_RATE = 16000
    const val MAX_DURATION_MS = 60000L
    const val WAV_HEADER_BYTES = 44

    private const val BYTES_PER_SAMPLE = 2

    // 16 kHz * 60 s = 960 000 samples, kept as Int for array indexing.
    const val MAX_SAMPLES = SAMPLE_RATE * 60

    /**
     * Truncates [pcm] to at most [MAX_SAMPLES] whole 16-bit samples. Input
     * already within the cap is returned with its bytes unchanged (an odd
     * trailing byte is dropped because it cannot form a sample).
     */
    fun capToMaxDurationBytes(pcm: ByteArray): ByteArray {
        val samples = (pcm.size / BYTES_PER_SAMPLE).coerceAtMost(MAX_SAMPLES)
        return pcm.copyOf(samples * BYTES_PER_SAMPLE)
    }

    /**
     * Returns a self-contained WAV: a 44-byte RIFF/WAVE header plus the
     * capped PCM payload. Empty (or sub-sample) input produces no output at
     * all, never a header-only clip.
     */
    fun encode(pcm: ByteArray): ByteArray {
        val data = capToMaxDurationBytes(pcm)
        if (data.isEmpty()) return data
        val out = ByteArray(WAV_HEADER_BYTES + data.size)
        writeAscii(out, 0, "RIFF")
        writeInt(out, 4, 36 + data.size)
        writeAscii(out, 8, "WAVE")
        writeAscii(out, 12, "fmt ")
        writeInt(out, 16, 16)
        writeShort(out, 20, 1) // PCM
        writeShort(out, 22, 1) // mono
        writeInt(out, 24, SAMPLE_RATE)
        writeInt(out, 28, SAMPLE_RATE * BYTES_PER_SAMPLE) // byte rate
        writeShort(out, 32, BYTES_PER_SAMPLE) // block align
        writeShort(out, 34, 16) // bits per sample
        writeAscii(out, 36, "data")
        writeInt(out, 40, data.size)
        data.copyInto(out, WAV_HEADER_BYTES)
        return out
    }

    /** Whole milliseconds of capped 16 kHz mono audio in [pcm]. */
    fun durationMs(pcm: ByteArray): Long {
        val samples = (pcm.size / BYTES_PER_SAMPLE).coerceAtMost(MAX_SAMPLES)
        return samples * 1000L / SAMPLE_RATE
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
