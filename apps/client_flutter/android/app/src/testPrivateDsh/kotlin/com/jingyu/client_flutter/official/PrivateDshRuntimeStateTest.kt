package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PrivateDshRuntimeStateTest {
    @Test
    fun `state reports install progress and publishes installed version only after verification`() {
        // Break caught: publishing an installed version before archive SHA-256
        // and activation complete would let a corrupted staging tree start as if
        // it were the pinned runtime.
        val state = PrivateDshRuntimeState("runtime-v1")

        state.beginInstall(generation = 9)
        state.installProgress(done = 100, total = 200)
        assertTrue(state.snapshot().installing)
        assertEquals(0.5, state.snapshot().installProgress!!, 0.0001)
        assertNull(state.snapshot().runtimeVersion)

        state.completeInstall("runtime-v1")
        val snapshot = state.snapshot()
        assertFalse(snapshot.installing)
        assertNull(snapshot.installProgress)
        assertEquals("runtime-v1", snapshot.runtimeVersion)
    }

    @Test
    fun `ready state is generation scoped and stop submission clears all driver owned resources`() {
        // Break caught: leaking a ready grant from an older generation or leaving
        // the loopback listener/open page marked alive would block the public
        // coordinator's seven-resource exit verification.
        val state = PrivateDshRuntimeState("runtime-v1")
        state.completeInstall("runtime-v1")
        state.beginStart(generation = 9, account = "owner")
        state.markReady(
            generation = 9,
            baseUrl = "http://127.0.0.1:4317",
            token = "secret-token",
        )
        state.attachPage(generation = 9)
        assertTrue(state.snapshot().ready)
        assertTrue(state.snapshot().launchGrantValid)
        assertTrue(state.snapshot().pageAttached)
        assertEquals(9, state.snapshot().activeGeneration)
        assertEquals("owner", state.snapshot().activeAccount)

        state.markReady(generation = 8, baseUrl = "http://127.0.0.1:9999", token = "stale")
        assertEquals("http://127.0.0.1:4317", state.snapshot().baseUrl)
        assertEquals("secret-token", state.snapshot().launchToken)

        state.submitStop(generation = 9)
        state.processExited(generation = 9)
        state.releasePage(generation = 9)
        val stopped = state.snapshot()
        assertFalse(stopped.processAlive)
        assertFalse(stopped.listenerOpen)
        assertFalse(stopped.launchGrantValid)
        assertFalse(stopped.ready)
        assertFalse(stopped.authenticated)
        assertFalse(stopped.pageAttached)
        assertNull(stopped.baseUrl)
        assertNull(stopped.launchToken)
    }
}
