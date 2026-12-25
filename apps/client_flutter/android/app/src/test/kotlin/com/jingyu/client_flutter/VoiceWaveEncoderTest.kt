package com.jingyu.client_flutter

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * JVM tests for the pure-Kotlin WAV encoding and 60 s capping used by
 * [VoiceRecorder] (R3/V1 P2-13, H-01 WAV format, H-02 60 s bound).
 *
 * The production path stays identical to the inline header writer these tests
 * pin down: 16 kHz mono 16-bit PCM, standard 44-byte RIFF/WAVE header,
 * 960 000-sample (60 s) cap at the sample boundary, no header for empty input.
 * Expected byte values are derived by hand from the RIFF/WAVE spec and the
 * recorder contract, never computed through the code under test.
 */
class VoiceWaveEncoderTest {

    @Test
    fun headerDescribesThreeHundredMillisecondsOfMonoSixteenBitPcm() {
        // 300 ms at 16 kHz mono 16-bit = 4800 samples = 9600 PCM bytes.
        val pcm = ByteArray(9600)
        val wave = VoiceWaveEncoder.encode(pcm)

        assertEquals(44 + 9600, wave.size)
        assertAscii(wave, 0, "RIFF")
        assertEquals(36 + 9600, littleEndianInt(wave, 4))
        assertAscii(wave, 8, "WAVE")
        assertAscii(wave, 12, "fmt ")
        assertEquals(16, littleEndianInt(wave, 16))   // fmt chunk size
        assertEquals(1, littleEndianShort(wave, 20))  // audio format: PCM
        assertEquals(1, littleEndianShort(wave, 22))  // channels: mono
        assertEquals(16000, littleEndianInt(wave, 24))
        assertEquals(32000, littleEndianInt(wave, 28)) // byte rate: 16000 * 2
        assertEquals(2, littleEndianShort(wave, 32))   // block align
        assertEquals(16, littleEndianShort(wave, 34))  // bits per sample
        assertAscii(wave, 36, "data")
        assertEquals(9600, littleEndianInt(wave, 40))
        // PCM payload follows the header unchanged.
        assertArrayEquals(pcm, wave.copyOfRange(44, wave.size))
    }

    @Test
    fun sixtySecondRecordingYieldsTheFullNineteenHundredTwentyThousandFourHundredFortyFourByteFile() {
        // Exactly 60 s: 960000 samples * 2 bytes = 1920000 PCM bytes.
        val pcm = ByteArray(1920000)
        val wave = VoiceWaveEncoder.encode(pcm)

        assertEquals(1920044, wave.size)
        assertAscii(wave, 0, "RIFF")
        assertEquals(36 + 1920000, littleEndianInt(wave, 4))
        assertAscii(wave, 8, "WAVE")
        assertAscii(wave, 12, "fmt ")
        assertEquals(16, littleEndianInt(wave, 16))
        assertEquals(1, littleEndianShort(wave, 20))
        assertEquals(1, littleEndianShort(wave, 22))
        assertEquals(16000, littleEndianInt(wave, 24))
        assertEquals(32000, littleEndianInt(wave, 28))
        assertEquals(2, littleEndianShort(wave, 32))
        assertEquals(16, littleEndianShort(wave, 34))
        assertAscii(wave, 36, "data")
        assertEquals(1920000, littleEndianInt(wave, 40))
    }

    @Test
    fun inputLongerThanSixtySecondsIsTruncatedToExactlyNinetySixtyThousandSamples() {
        // 960001 samples would be 1920002 bytes; the cap must cut at the
        // sample boundary, never emit a half sample.
        val pcm = ByteArray(1920002) { (it % 251).toByte() }
        val capped = VoiceWaveEncoder.capToMaxDurationBytes(pcm)

        assertEquals(1920000, capped.size)
        assertArrayEquals(pcm.copyOf(1920000), capped)
        assertEquals(1920044, VoiceWaveEncoder.encode(pcm).size)
        assertEquals(60000L, VoiceWaveEncoder.durationMs(pcm))
    }

    @Test
    fun oddTrailingByteIsDroppedByTheSampleBoundaryCap() {
        val withinCap = VoiceWaveEncoder.capToMaxDurationBytes(byteArrayOf(1, 2, 3, 4, 5))
        assertEquals(4, withinCap.size)
        assertArrayEquals(byteArrayOf(1, 2, 3, 4), withinCap)

        val atCap = VoiceWaveEncoder.capToMaxDurationBytes(ByteArray(1920001))
        assertEquals(1920000, atCap.size)
    }

    @Test
    fun capToMaxDurationBytesNeverGrowsInput() {
        assertEquals(0, VoiceWaveEncoder.capToMaxDurationBytes(ByteArray(0)).size)
        val withinCap = ByteArray(12345)
        val capped = VoiceWaveEncoder.capToMaxDurationBytes(withinCap)
        assertEquals(12344, capped.size)
        assertArrayEquals(ByteArray(12344), capped)
    }

    @Test
    fun emptyInputProducesNoWavHeader() {
        // VoiceRecorder.stop() treats empty audio as null (no clip); the
        // encoder mirrors that by emitting nothing at all, not a 44-byte stub.
        assertEquals(0, VoiceWaveEncoder.encode(ByteArray(0)).size)
        assertEquals(0L, VoiceWaveEncoder.durationMs(ByteArray(0)))
    }

    @Test
    fun durationIsWholeMillisecondsOfSixteenKilohertzMonoAudio() {
        assertEquals(0L, VoiceWaveEncoder.durationMs(ByteArray(0)))
        // 300 ms = 4800 samples = 9600 bytes.
        assertEquals(300L, VoiceWaveEncoder.durationMs(ByteArray(9600)))
        // 60 s = 1920000 bytes.
        assertEquals(60000L, VoiceWaveEncoder.durationMs(ByteArray(1920000)))
        // Odd trailing byte cannot form a sample and must not round up.
        assertEquals(300L, VoiceWaveEncoder.durationMs(ByteArray(9601)))
    }

    @Test
    fun constantsPinTheRecorderFormatAndSixtySecondBound() {
        assertEquals(16000, VoiceWaveEncoder.SAMPLE_RATE)
        assertEquals(60000L, VoiceWaveEncoder.MAX_DURATION_MS)
        assertEquals(960000, VoiceWaveEncoder.MAX_SAMPLES)
        assertEquals(44, VoiceWaveEncoder.WAV_HEADER_BYTES)
    }

    private fun assertAscii(wave: ByteArray, offset: Int, value: String) {
        assertEquals(value, String(wave, offset, value.length, Charsets.US_ASCII))
    }

    private fun littleEndianInt(wave: ByteArray, offset: Int): Int =
        (wave[offset].toInt() and 0xff) or
            ((wave[offset + 1].toInt() and 0xff) shl 8) or
            ((wave[offset + 2].toInt() and 0xff) shl 16) or
            ((wave[offset + 3].toInt() and 0xff) shl 24)

    private fun littleEndianShort(wave: ByteArray, offset: Int): Int =
        (wave[offset].toInt() and 0xff) or ((wave[offset + 1].toInt() and 0xff) shl 8)
}