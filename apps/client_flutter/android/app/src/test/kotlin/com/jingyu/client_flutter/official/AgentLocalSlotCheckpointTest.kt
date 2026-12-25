package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G7 PR1: pure-JVM tests for the on-device checkpoint export/import rules on
 * the G5 slot ledger (`AgentLocalSlotEngine.checkpointSlots` /
 * `importCheckpoint`).
 *
 * These run under the `android-jvm` CI job. The ticket checkout has no Gradle
 * wrapper, so they are UNVERIFIED locally until that job runs them.
 */
class AgentLocalSlotCheckpointTest {
    private class MemoryStore(initial: List<AgentLocalSlot> = emptyList()) : AgentLocalSlotStore {
        var rows: List<AgentLocalSlot> = initial.toList()
        var writes = 0

        override fun read(): List<AgentLocalSlot> = rows.toList()

        override fun write(slots: List<AgentLocalSlot>) {
            writes++
            rows = slots.toList()
        }
    }

    private fun slot(
        id: String,
        account: String = "owner-a",
        state: AgentLocalSlotState = AgentLocalSlotState.PENDING,
        sessionId: String? = "sess-1",
        revision: Int = 2,
        requiresResume: Boolean = true,
        dueAtMs: Long = 100L,
        validUntilMs: Long = 9000L,
    ) = AgentLocalSlot(
        slotId = id,
        accountId = account,
        sessionId = sessionId,
        dueAtMs = dueAtMs,
        validUntilMs = validUntilMs,
        revision = revision,
        state = state,
        pendingReason = if (state == AgentLocalSlotState.PENDING) {
            AgentLocalSlotPendingReason.EXECUTION_UNKNOWN
        } else {
            null
        },
        claimedRevision = 1,
        claimedRuntimeGeneration = 5,
        leaseUntilMs = 5000L,
        attemptCount = 1,
        requiresResumeConfirmation = requiresResume,
        resumeConfirmed = AgentResumeConfirmation(revision = 2, runtimeGeneration = 5, confirmedAtMs = 400L),
    )

    @Test
    fun checkpointSlotsExportsOnlyThatOwner() {
        val store = MemoryStore(
            listOf(
                slot("a1"),
                slot("a2", account = "owner-b"),
                slot("a3", account = "owner-a"),
            ),
        )
        val engine = AgentLocalSlotEngine(store)
        val exported = engine.checkpointSlots("owner-a")
        assertEquals(setOf("a1", "a3"), exported.map { it.slotId }.toSet())
        assertTrue(engine.checkpointSlots("nobody").isEmpty())
    }

    @Test
    fun importCheckpointStripsLeasesAndConfirmationsAndParksAsPending() {
        val store = MemoryStore()
        val engine = AgentLocalSlotEngine(store)
        val claimed = slot("slot-1", state = AgentLocalSlotState.CLAIMED, requiresResume = false)
        assertTrue(engine.importCheckpoint(claimed))

        val imported = engine.slots().single()
        assertEquals(AgentLocalSlotState.PENDING, imported.state)
        assertEquals(AgentLocalSlotPendingReason.EXECUTION_UNKNOWN, imported.pendingReason)
        assertTrue(imported.requiresResumeConfirmation)
        assertNull(imported.claimedRevision)
        assertNull(imported.claimedRuntimeGeneration)
        assertNull(imported.leaseUntilMs)
        assertNull(imported.resumeConfirmed)
        assertEquals(2, imported.revision)
        assertEquals("sess-1", imported.sessionId)
        assertEquals(1, imported.attemptCount)
    }

    @Test
    fun importCheckpointNeverOverwritesAnExistingSlot() {
        val store = MemoryStore()
        val engine = AgentLocalSlotEngine(store)
        assertTrue(engine.register(slot("slot-1", state = AgentLocalSlotState.PENDING)).accepted)
        val before = engine.slots().single()
        // A migrated checkpoint with the same id must not reset the local slot.
        assertFalse(engine.importCheckpoint(slot("slot-1", revision = 9)))
        assertEquals(before, engine.slots().single())
    }

    @Test
    fun expiredAndCancelledStayTerminalAndNeverResume() {
        val store = MemoryStore()
        val engine = AgentLocalSlotEngine(store)
        assertTrue(engine.importCheckpoint(slot("expired-1", state = AgentLocalSlotState.EXPIRED)))
        assertTrue(engine.importCheckpoint(slot("cancelled-1", state = AgentLocalSlotState.CANCELLED)))

        val expired = engine.slots().first { it.slotId == "expired-1" }
        assertEquals(AgentLocalSlotState.EXPIRED, expired.state)
        assertFalse(expired.requiresResumeConfirmation)
        assertNull(expired.resumeConfirmed)

        val cancelled = engine.slots().first { it.slotId == "cancelled-1" }
        assertEquals(AgentLocalSlotState.CANCELLED, cancelled.state)
        assertFalse(cancelled.requiresResumeConfirmation)
        assertNull(cancelled.resumeConfirmed)

        // Terminal rows are never offered as pending work.
        assertTrue(engine.pendingSlots().isEmpty())
    }

    @Test
    fun importedPendingSlotNeedsAnExplicitConfirmationAgainstANewRunningGeneration() {
        val store = MemoryStore()
        val engine = AgentLocalSlotEngine(store)
        assertTrue(engine.importCheckpoint(slot("slot-1", revision = 2)))
        val imported = engine.slots().single()
        // It is parked as pending: no claim exists before the explicit confirmation.
        assertNull(engine.slots().single().claimedRuntimeGeneration)

        val running = AgentLocalRuntimeView(
            desiredEnabled = true,
            accountId = "owner-a",
            generation = 9,
            phase = OfficialPhase.RUNNING,
            authorizationValid = true,
        )
        val permit = engine.confirmResume(
            slotId = "slot-1",
            runtime = running,
            sessionId = "sess-1",
            authorizationValid = true,
            nowMs = 500L,
            expectedRevision = imported.revision,
        )
        assertTrue(permit != null)
        assertEquals(2, permit!!.revision)
        assertEquals("owner-a", permit.accountId)
        // Authorization is re-checked: a revoked confirmation is refused.
        val revoked = engine.confirmResume(
            slotId = "slot-1",
            runtime = running,
            sessionId = "sess-1",
            authorizationValid = false,
            nowMs = 500L,
            expectedRevision = 2,
        )
        assertNull(revoked)
    }

    @Test
    fun importRejectsInvalidWindowAccountOrBlankId() {
        val store = MemoryStore()
        val engine = AgentLocalSlotEngine(store)
        assertFalse(engine.importCheckpoint(slot("")))
        assertFalse(engine.importCheckpoint(slot("bad-window", dueAtMs = 9000L, validUntilMs = 100L)))
        assertTrue(engine.slots().isEmpty())
    }
}
