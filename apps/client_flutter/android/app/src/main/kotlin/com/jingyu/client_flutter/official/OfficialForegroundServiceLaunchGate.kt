package com.jingyu.client_flutter.official

import java.util.concurrent.atomic.AtomicInteger

/**
 * Tracks foreground-service start requests that Android has accepted but whose
 * `onStartCommand` has not run yet.
 *
 * An OFF/FAILED status may arrive in that window. Calling `stopService` then
 * cancels the queued launch while Android still enforces the foreground-start
 * deadline, killing the app. The inactive status must wait for the queued
 * command to enter the foreground and stop itself instead.
 */
internal class OfficialForegroundServiceLaunchGate {
    private val pendingStarts = AtomicInteger(0)

    fun recordStartRequest() {
        pendingStarts.incrementAndGet()
    }

    fun recordStartFailure() {
        decrementPending()
    }

    fun recordCommandStarted() {
        decrementPending()
    }

    fun shouldStopWhenInactive(): Boolean = pendingStarts.get() == 0

    private fun decrementPending() {
        while (true) {
            val current = pendingStarts.get()
            if (current == 0) return
            if (pendingStarts.compareAndSet(current, current - 1)) return
        }
    }
}
