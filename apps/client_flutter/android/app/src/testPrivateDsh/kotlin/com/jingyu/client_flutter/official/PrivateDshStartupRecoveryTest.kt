package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PrivateDshStartupRecoveryTest {
    private val base = "http://127.0.0.1:4317"
    private val line = "dsh web: $base/?token=test_ready"

    @Test
    fun acceptedSignalPreventsTheOldTimerFromInterruptingThePortProbe() {
        val gate = PrivateDshReadyGate()
        assertEquals(base, gate.accept(line, base)?.baseUrl)
        assertFalse(gate.expire())
        assertNull(gate.accept(line, base))
    }

    @Test
    fun mismatchedAndUntrustedSignalsCannotExtendTheStartupDeadline() {
        val gate = PrivateDshReadyGate()
        assertNull(gate.accept(line, "http://127.0.0.1:4318"))
        assertNull(gate.accept("dsh web: https://example.test/?token=test_ready", base))
        assertNull(gate.accept("booting", base))
        assertTrue(gate.expire())
        assertNull(gate.accept(line, base))
        assertFalse(gate.expire())
    }

    @Test
    fun processExitBeforeReadyIsDistinctFromADeadlineAndFromALaterExit() {
        val failures = PrivateDshStartupFailures
        val early = failures.exit(137, ready = false, hint = null)
        assertEquals("engine_start_exited", early.code)
        assertTrue(early.message.contains("137"))
        assertEquals("engine_exited_before_ready", failures.exit(0, false, null).code)
        assertEquals("engine_exited", failures.exit(137, true, failures.hint("EADDRINUSE")).code)
    }

    @Test
    fun startupHintsNeverExposeUntrustedProcessOutput() {
        val failures = PrivateDshStartupFailures
        val signatures = mapOf(
            "CANNOT LINK EXECUTABLE" to "native_link_failed",
            "proot error: ptrace(TRACEME): Operation not permitted" to "runtime_device_restricted",
            "No space left on device" to "storage_insufficient",
            "heap out of memory" to "runtime_memory_low",
            "EADDRINUSE" to "runtime_port_busy",
        )
        for ((signature, code) in signatures) {
            val hint = failures.hint("$signature /fixture/private/test-value")
            val report = failures.exit(1, ready = false, hint = hint)
            assertEquals(code, report.code)
            assertFalse(report.message.contains("test-value"))
            assertFalse(report.message.contains("/fixture"))
            assertTrue(report.message.contains("退出码 1"))
        }
        assertNull(failures.hint("unrecognized diagnostic /fixture/private/test-value"))
    }

    @Test
    fun launchStagesNeverForwardTheExceptionText() {
        for (stage in PrivateDshStartStage.values()) {
            val report = stage.failure(java.io.IOException("/fixture/private/test-value"))
            assertEquals(stage.code, report.code)
            assertFalse(report.message.contains("test-value"))
        }
        assertEquals("runtime_memory_low", PrivateDshStartStage.SPAWN.failure(OutOfMemoryError()).code)
        assertEquals("runtime_access_denied", PrivateDshStartStage.LAUNCHER.failure(SecurityException()).code)
        val blocked = PrivateDshInstallException("unsupported_abi", "当前设备不兼容")
        assertEquals("unsupported_abi", PrivateDshStartStage.VERIFY.failure(blocked).code)
    }

    @Test
    fun lowHeapUsesTheStreamingDecoderRatherThanReservingTwoParallelBlocks() {
        val mib = 1024L * 1024L
        assertFalse(useParallelDshXz(0L))
        assertFalse(useParallelDshXz(128 * mib))
        assertTrue(useParallelDshXz(136 * mib))
        assertTrue(useParallelDshXz(256 * mib))
    }
}
