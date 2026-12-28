package com.jingyu.client_flutter.official

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Android kills the app when a service started with `startForegroundService()` is
 * stopped before it enters the foreground. A quick install/start failure can
 * change the coordinator from INSTALLING to OFF/FAILED before `onStartCommand`
 * reads it, so every command path must enter the foreground before it can stop.
 */
class OfficialRuntimeServiceContractTest {
    @Test
    fun onStartCommandEntersForegroundBeforeAnyStop() {
        val source = serviceSource()
        val onStartCommand = source.substringAfter("override fun onStartCommand(")
            .substringBefore("private fun readTaskId(")
        val foreground = onStartCommand.indexOf("startForegroundCompat(")
        val stop = onStartCommand.indexOf("stopSelf(startId)")

        assertTrue(
            "onStartCommand must call startForegroundCompat for every foreground-service start",
            foreground >= 0,
        )
        assertTrue(
            "onStartCommand must enter the foreground before it can stop the service",
            stop < 0 || foreground < stop,
        )
        assertFalse(
            "a bare stopSelf() can cancel a newer queued foreground start",
            onStartCommand.contains("stopSelf()"),
        )
        assertTrue(
            "only a foreground-service start is unconditional; other commands keep the active guard",
            onStartCommand.contains("if (foregroundStart || isActive(initialStatus))"),
        )
        val gateRecorded = onStartCommand.indexOf("launchGate.recordCommandStarted()")
        val statusReread = onStartCommand.indexOf("val currentStatus = host.coordinator.status()")
        assertTrue(
            "a foreground entry must release its pending-start slot even when startForeground throws",
            gateRecorded > 0 && onStartCommand.substring(0, gateRecorded).contains("finally"),
        )
        assertTrue(
            "the stop decision must re-read status after releasing the pending-start slot",
            statusReread > gateRecorded,
        )
        assertTrue(
            "an inactive status observed after the gate release must stop the command",
            onStartCommand.contains("if (!isActive(currentStatus)) stopSelf(startId)"),
        )
    }

    @Test
    fun pendingForegroundStartsAreNeverCancelledByAnInactiveStatus() {
        val type = Class.forName(
            "com.jingyu.client_flutter.official.OfficialForegroundServiceLaunchGate",
        )
        val gate = type.getDeclaredConstructor().newInstance()
        val recordStart = type.getDeclaredMethod("recordStartRequest")
        val recordFailure = type.getDeclaredMethod("recordStartFailure")
        val recordCommand = type.getDeclaredMethod("recordCommandStarted")
        val shouldStop = type.getDeclaredMethod("shouldStopWhenInactive")

        recordStart.invoke(gate)
        assertFalse(
            "an inactive status must not cancel a queued foreground-service start",
            shouldStop.invoke(gate) as Boolean,
        )

        recordCommand.invoke(gate)
        assertTrue(
            "once every queued start has entered the foreground, an inactive status may stop",
            shouldStop.invoke(gate) as Boolean,
        )

        recordStart.invoke(gate)
        recordFailure.invoke(gate)
        assertTrue(
            "a failed start request is not pending and must not block stopping",
            shouldStop.invoke(gate) as Boolean,
        )

        recordStart.invoke(gate)
        recordStart.invoke(gate)
        recordCommand.invoke(gate)
        assertFalse(
            "one command must not hide a second queued foreground start",
            shouldStop.invoke(gate) as Boolean,
        )
        recordCommand.invoke(gate)
        assertTrue(shouldStop.invoke(gate) as Boolean)
    }

    private fun serviceSource(): String {
        var directory: File? = File("").absoluteFile
        while (directory != null) {
            val candidate = File(
                directory,
                "src/main/kotlin/com/jingyu/client_flutter/official/OfficialRuntimeService.kt",
            )
            if (candidate.isFile) return candidate.readText()
            directory = directory.parentFile
        }
        throw AssertionError("OfficialRuntimeService.kt was not found from the test working directory")
    }
}
