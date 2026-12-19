package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G5 durable on-device slot rules (T2 occurrence window + lease generation).
 *
 * The engine owns scheduling truth only. It never starts DSH, never treats a
 * notification as scheduling, and DISPATCHED only ever means "the execution
 * port accepted this occurrence", never "the task finished".
 */
class AgentLocalSlotEngineTest {
    private class MemoryStore : AgentLocalSlotStore {
        var rows: List<AgentLocalSlot> = emptyList()
        val history = mutableListOf<List<AgentLocalSlot>>()
        var failNextWrite = false

        override fun read(): List<AgentLocalSlot> = rows

        override fun write(slots: List<AgentLocalSlot>) {
            if (failNextWrite) {
                failNextWrite = false
                throw IllegalStateException("simulated crash before the dispatch receipt was persisted")
            }
            rows = slots
            history += slots
        }
    }

    /** Idempotent fake execution port keyed by the stable occurrence identity. */
    private class RecordingDispatcher(
        var mode: AgentLocalSlotDispatchResult = AgentLocalSlotDispatchResult.ACCEPTED,
        private val store: MemoryStore? = null,
    ) : AgentLocalSlotDispatcher {
        val tasks = mutableListOf<AgentLocalSlotDispatch>()
        val createdTasks = mutableSetOf<String>()
        var stateAtDispatch: AgentLocalSlotState? = null

        override fun dispatch(task: AgentLocalSlotDispatch): AgentLocalSlotDispatchResult {
            tasks += task
            stateAtDispatch = store?.rows?.firstOrNull { it.slotId == task.slotId }?.state
            if (mode == AgentLocalSlotDispatchResult.REFUSED ||
                mode == AgentLocalSlotDispatchResult.UNKNOWN
            ) {
                return mode
            }
            val occurrence = "${task.slotId}:${task.revision}"
            return if (createdTasks.add(occurrence)) {
                AgentLocalSlotDispatchResult.ACCEPTED
            } else {
                AgentLocalSlotDispatchResult.ALREADY_DISPATCHED
            }
        }
    }

    private fun slot(
        id: String = "s1",
        account: String = "acc-1",
        session: String? = "session-1",
        due: Long = 1_000L,
        validUntil: Long = 10_000L,
        enabled: Boolean = true,
    ) = AgentLocalSlot(
        slotId = id,
        accountId = account,
        sessionId = session,
        dueAtMs = due,
        validUntilMs = validUntil,
        enabled = enabled,
    )

    private fun runtime(
        desired: Boolean = true,
        account: String? = "acc-1",
        generation: Int = 7,
        phase: OfficialPhase? = OfficialPhase.RUNNING,
        authorizationValid: Boolean = true,
    ) = AgentLocalRuntimeView(
        desiredEnabled = desired,
        accountId = account,
        generation = generation,
        phase = phase,
        authorizationValid = authorizationValid,
    )

    private fun engine(store: MemoryStore = MemoryStore(), leaseMs: Long = 60_000L) =
        AgentLocalSlotEngine(store, leaseMs = leaseMs)

    @Test
    fun `register rejects a blank identity and an inverted window`() {
        val engine = engine()
        assertFalse(engine.register(slot(id = "  ")).accepted)
        assertFalse(engine.register(slot(account = "")).accepted)
        assertFalse(engine.register(slot(due = 5_000L, validUntil = 4_000L)).accepted)
        assertFalse(engine.register(slot(due = -1L)).accepted)
        assertTrue(engine.register(slot()).accepted)
        assertEquals(1, engine.slots().size)
    }

    @Test
    fun `registering the same occurrence is idempotent and never resets a terminal slot`() {
        val store = MemoryStore()
        val engine = engine(store)
        val dispatcher = RecordingDispatcher()
        engine.register(slot())
        engine.register(slot())
        assertEquals(1, engine.slots().size)
        assertEquals(1, engine.slots().single().revision)

        engine.tick(2_000L, runtime(), dispatcher)
        assertEquals(AgentLocalSlotState.DISPATCHED, engine.slots().single().state)

        // A duplicate registration after the hand-off must not revive the slot.
        val again = engine.register(slot())
        assertTrue(again.accepted)
        assertEquals(AgentLocalSlotState.DISPATCHED, engine.slots().single().state)
        assertEquals(1, engine.slots().single().revision)
        engine.tick(3_000L, runtime(), dispatcher)
        assertEquals(1, dispatcher.createdTasks.size)
    }

    @Test
    fun `a due slot while DSH is closed becomes pending and never reaches the execution port`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher()

        val tick = engine.tick(2_000L, runtime(desired = false, phase = OfficialPhase.OFF), dispatcher)

        assertTrue(tick.claimed.isEmpty())
        assertTrue(dispatcher.tasks.isEmpty())
        val stored = engine.slots().single()
        assertEquals(AgentLocalSlotState.PENDING, stored.state)
        assertEquals(AgentLocalSlotPendingReason.DSH_CLOSED, stored.pendingReason)
        assertEquals(0, stored.attemptCount)
    }

    @Test
    fun `a due slot after an interruption waits for an explicit resume confirmation`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher()

        engine.tick(2_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)

        val stored = engine.slots().single()
        assertEquals(AgentLocalSlotState.PENDING, stored.state)
        assertEquals(AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION, stored.pendingReason)
        assertTrue(dispatcher.tasks.isEmpty())
    }

    @Test
    fun `installing starting and stopping only wait and never demand a resume confirmation`() {
        for (phase in listOf(OfficialPhase.INSTALLING, OfficialPhase.STARTING, OfficialPhase.STOPPING)) {
            val engine = engine()
            engine.register(slot())
            val dispatcher = RecordingDispatcher()

            engine.tick(2_000L, runtime(phase = phase), dispatcher)

            assertEquals("phase $phase", AgentLocalSlotState.PENDING, engine.slots().single().state)
            assertEquals(
                "phase $phase",
                AgentLocalSlotPendingReason.RUNTIME_NOT_READY,
                engine.slots().single().pendingReason,
            )

            // Once the runtime is really running this is fresh work, not a resume.
            engine.tick(3_000L, runtime(phase = OfficialPhase.RUNNING), dispatcher)
            assertEquals("phase $phase", 1, dispatcher.createdTasks.size)
        }
    }

    @Test
    fun `an unprovable background pass never dispatches and never fabricates a confirmation state`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher()

        engine.tick(2_000L, runtime(phase = null), dispatcher)

        val stored = engine.slots().single()
        assertTrue(dispatcher.tasks.isEmpty())
        assertEquals(AgentLocalSlotState.PENDING, stored.state)
        assertEquals(AgentLocalSlotPendingReason.EXECUTION_UNKNOWN, stored.pendingReason)
        assertFalse(stored.requiresResumeConfirmation)
        assertNull(stored.claimedRuntimeGeneration)
    }

    @Test
    fun `an unconfirmed pending slot never dispatches even once the runtime runs`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher()
        engine.tick(2_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)
        assertEquals(AgentLocalSlotState.PENDING, engine.slots().single().state)

        // Service start / notification tap / repeated running ticks are not a
        // confirmation: nothing may execute.
        val tick = engine.tick(3_000L, runtime(), dispatcher)
        engine.tick(4_000L, runtime(), dispatcher)

        assertTrue(tick.claimed.isEmpty())
        assertTrue(tick.dispatched.isEmpty())
        assertTrue(dispatcher.tasks.isEmpty())
        assertEquals(AgentLocalSlotState.PENDING, engine.slots().single().state)
        assertEquals(0, engine.slots().single().attemptCount)
    }

    @Test
    fun `a future pending slot is not silently cleared back to scheduled`() {
        val engine = engine()
        engine.register(slot(due = 5_000L, validUntil = 20_000L))
        val dispatcher = RecordingDispatcher()
        engine.tick(6_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)
        assertEquals(AgentLocalSlotState.PENDING, engine.slots().single().state)

        engine.tick(4_000L, runtime(), dispatcher)

        assertEquals(AgentLocalSlotState.PENDING, engine.slots().single().state)
        assertTrue(dispatcher.tasks.isEmpty())
    }

    @Test
    fun `an explicit resume confirmation dispatches the original session exactly once`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher()
        engine.tick(2_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)

        assertNull(engine.confirmResume("s1", runtime(), sessionId = "other", authorizationValid = true, nowMs = 3_000L))
        assertNull(engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = false, nowMs = 3_000L))
        assertNull(
            engine.confirmResume("s1", runtime(phase = OfficialPhase.STARTING), sessionId = "session-1", authorizationValid = true, nowMs = 3_000L),
        )
        assertTrue(dispatcher.tasks.isEmpty())

        val permit = engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 3_000L)
        assertNotNull(permit)
        assertEquals("s1", permit!!.slotId)
        assertEquals("acc-1", permit.accountId)
        assertEquals("session-1", permit.sessionId)
        assertEquals(1, permit.revision)
        assertEquals(7, permit.runtimeGeneration)

        val tick = engine.tick(4_000L, runtime(), dispatcher)

        assertEquals(1, tick.dispatched.size)
        assertEquals("session-1", dispatcher.tasks.single().sessionId)
        assertEquals(AgentLocalSlotState.DISPATCHED, engine.slots().single().state)
        engine.tick(5_000L, runtime(), dispatcher)
        assertEquals(1, dispatcher.createdTasks.size)
    }

    @Test
    fun `a permit dies on reschedule on a new runtime generation and on account purge`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher()
        engine.tick(2_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)
        assertNotNull(engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 3_000L))

        engine.reschedule("s1", dueAtMs = 8_000L, validUntilMs = 20_000L, nowMs = 3_500L)
        engine.tick(8_500L, runtime(), dispatcher)
        assertTrue("reschedule must fence the permit", dispatcher.tasks.isEmpty())

        assertNotNull(engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 9_000L))
        engine.tick(9_500L, runtime(generation = 8), dispatcher)
        assertTrue("a new runtime generation must fence the permit", dispatcher.tasks.isEmpty())

        assertNotNull(engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 10_000L))
        engine.purgeAccount("acc-1")
        assertTrue(engine.slots().isEmpty())
        engine.tick(11_000L, runtime(), dispatcher)
        assertTrue(dispatcher.tasks.isEmpty())
    }

    @Test
    fun `cancelling a pending resume stops the occurrence for good`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher()
        engine.tick(2_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)
        assertNotNull(engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 3_000L))

        assertTrue(engine.cancelResume("s1"))

        assertEquals(AgentLocalSlotState.CANCELLED, engine.slots().single().state)
        engine.tick(4_000L, runtime(), dispatcher)
        assertTrue(dispatcher.tasks.isEmpty())
        assertNull(engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 5_000L))
    }

    @Test
    fun `the claim is persisted before the hand-off and the acceptance after it`() {
        val store = MemoryStore()
        val engine = engine(store)
        val dispatcher = RecordingDispatcher(store = store)
        engine.register(slot())
        val claims = store.history.size

        engine.tick(2_000L, runtime(), dispatcher)

        assertEquals(AgentLocalSlotState.CLAIMED, dispatcher.stateAtDispatch)
        val states = store.history.drop(claims).map { it.single().state }
        assertEquals(
            listOf(AgentLocalSlotState.CLAIMED, AgentLocalSlotState.DISPATCHED),
            states,
        )
    }

    @Test
    fun `a crash after acceptance is reconciled by an idempotent re-hand-off, not a second task`() {
        val store = MemoryStore()
        val dispatcher = RecordingDispatcher()
        val gate = object : AgentLocalSlotStore {
            var writes = 0
            var failAt = Int.MAX_VALUE

            override fun read(): List<AgentLocalSlot> = store.read()

            override fun write(slots: List<AgentLocalSlot>) {
                writes++
                if (writes == failAt) throw IllegalStateException("crash after the port accepted")
                store.write(slots)
            }
        }
        val engine = AgentLocalSlotEngine(gate, leaseMs = 1_000L)
        engine.register(slot())
        // tick: the CLAIMED write succeeds, the acceptance write crashes.
        gate.failAt = gate.writes + 2

        val failure = runCatching { engine.tick(2_000L, runtime(), dispatcher) }
        assertTrue(failure.isFailure)
        assertEquals(AgentLocalSlotState.CLAIMED, store.rows.single().state)
        assertEquals(1, dispatcher.createdTasks.size)

        // Recovered engine: the lease expired, so the same occurrence is handed
        // off again with the SAME revision; the port dedupes it.
        val recovered = AgentLocalSlotEngine(store, leaseMs = 1_000L)
        recovered.tick(3_500L, runtime(), dispatcher)

        assertEquals(1, dispatcher.createdTasks.size)
        assertEquals(2, dispatcher.tasks.size)
        assertEquals(AgentLocalSlotState.DISPATCHED, store.rows.single().state)
    }

    @Test
    fun `an unknown hand-off result stays claimed for reconciliation and is never reported as done`() {
        val engine = engine(MemoryStore(), leaseMs = 1_000L)
        engine.register(slot())
        val dispatcher = RecordingDispatcher(mode = AgentLocalSlotDispatchResult.UNKNOWN)

        val tick = engine.tick(2_000L, runtime(), dispatcher)

        assertTrue(tick.dispatched.isEmpty())
        val stored = engine.slots().single()
        assertEquals(AgentLocalSlotState.CLAIMED, stored.state)
        assertEquals(AgentLocalSlotPendingReason.EXECUTION_UNKNOWN, stored.pendingReason)
        assertEquals(1, stored.attemptCount)
    }

    @Test
    fun `an unknown or not-ready pass never rewrites a claimed occurrence identity or lease`() {
        val engine = engine(MemoryStore(), leaseMs = 10_000L)
        engine.register(slot())
        val dispatcher = RecordingDispatcher(mode = AgentLocalSlotDispatchResult.UNKNOWN)
        engine.tick(2_000L, runtime(), dispatcher)
        val claimed = engine.slots().single()
        assertEquals(AgentLocalSlotState.CLAIMED, claimed.state)
        assertEquals(12_000L, claimed.leaseUntilMs)

        val unknown = engine.tick(4_000L, runtime(phase = null), dispatcher)
        val notReady = engine.tick(5_000L, runtime(phase = OfficialPhase.STARTING), dispatcher)

        assertTrue(unknown.claimed.isEmpty() && notReady.claimed.isEmpty())
        val after = engine.slots().single()
        assertEquals(claimed.revision, after.revision)
        assertEquals(claimed.leaseUntilMs, after.leaseUntilMs)
        assertEquals(claimed.state, after.state)
        assertEquals(claimed.claimedRevision, after.claimedRevision)
        assertEquals(claimed.claimedRuntimeGeneration, after.claimedRuntimeGeneration)
        assertEquals(1, dispatcher.tasks.size)
    }

    @Test
    fun `revoking authorization between confirmation and hand-off clears the permit and never dispatches`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher()
        engine.tick(2_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)
        assertNotNull(engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 3_000L))

        val revoked = engine.tick(4_000L, runtime(authorizationValid = false), dispatcher)

        assertTrue(revoked.claimed.isEmpty())
        assertTrue(dispatcher.tasks.isEmpty())
        val parked = engine.slots().single()
        assertEquals(AgentLocalSlotState.PENDING, parked.state)
        assertEquals(AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION, parked.pendingReason)
        assertTrue(parked.requiresResumeConfirmation)

        // Without a fresh confirmation the restored runtime must not execute.
        engine.tick(5_000L, runtime(), dispatcher)
        assertTrue(dispatcher.tasks.isEmpty())
        assertNull(engine.confirmResume("s1", runtime(authorizationValid = false), sessionId = "session-1", authorizationValid = true, nowMs = 5_500L))

        assertNotNull(engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 6_000L))
        engine.tick(7_000L, runtime(), dispatcher)
        assertEquals(1, dispatcher.createdTasks.size)
    }

    @Test
    fun `a persisted resume confirmation survives an engine restart and dispatches once`() {
        val store = MemoryStore()
        val first = engine(store)
        first.register(slot())
        val dispatcher = RecordingDispatcher()
        first.tick(2_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)
        assertNotNull(
            first.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 3_000L),
        )

        // A new process/channel call rebuilds the engine from the durable store.
        val restarted = engine(store)
        val tick = restarted.tick(4_000L, runtime(), dispatcher)

        assertEquals(1, tick.dispatched.size)
        assertEquals(AgentLocalSlotState.DISPATCHED, restarted.slots().single().state)
        assertEquals(1, dispatcher.createdTasks.size)
    }

    @Test
    fun `a persisted confirmation is fenced by a new runtime generation and by revocation`() {
        val store = MemoryStore()
        val first = engine(store)
        first.register(slot())
        val dispatcher = RecordingDispatcher()
        first.tick(2_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)
        assertNotNull(
            first.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 3_000L),
        )

        // New runtime generation: the persisted confirmation belongs to gen 7.
        val restarted = engine(store)
        restarted.tick(4_000L, runtime(generation = 8), dispatcher)
        assertTrue(dispatcher.tasks.isEmpty())
        val parked = restarted.slots().single()
        assertEquals(AgentLocalSlotState.PENDING, parked.state)
        assertNull(parked.resumeConfirmed)

        assertNotNull(
            restarted.confirmResume("s1", runtime(generation = 8), sessionId = "session-1", authorizationValid = true, nowMs = 5_000L),
        )
        // Revocation between confirmation and hand-off clears the persisted
        // confirmation and never calls the execution port.
        restarted.tick(6_000L, runtime(generation = 8, authorizationValid = false), dispatcher)
        assertTrue(dispatcher.tasks.isEmpty())
        assertNull(restarted.slots().single().resumeConfirmed)

        // Restored authorization still needs a fresh explicit confirmation.
        restarted.tick(7_000L, runtime(generation = 8), dispatcher)
        assertTrue(dispatcher.tasks.isEmpty())

        assertNotNull(
            restarted.confirmResume("s1", runtime(generation = 8), sessionId = "session-1", authorizationValid = true, nowMs = 8_000L),
        )
        restarted.tick(9_000L, runtime(generation = 8), dispatcher)
        assertEquals(1, dispatcher.createdTasks.size)
    }

    @Test
    fun `a confirmation is refused when the occurrence revision no longer matches the permit`() {
        val engine = engine()
        engine.register(slot())
        engine.tick(2_000L, runtime(phase = OfficialPhase.INTERRUPTED), RecordingDispatcher())
        val revision = engine.slots().single().revision

        assertNull(
            engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 3_000L, expectedRevision = 99),
        )
        assertNotNull(
            engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 3_000L, expectedRevision = revision),
        )

        // A queued reschedule bumps the revision, so a permit for the old
        // occurrence can never be persisted again.
        engine.reschedule("s1", dueAtMs = 8_000L, validUntilMs = 20_000L, nowMs = 3_500L)
        assertNull(
            engine.confirmResume("s1", runtime(), sessionId = "session-1", authorizationValid = true, nowMs = 9_000L, expectedRevision = revision),
        )
    }

    @Test
    fun `an explicit interruption fences a claimed occurrence with a new revision`() {
        val engine = engine(MemoryStore(), leaseMs = 10_000L)
        engine.register(slot())
        val dispatcher = RecordingDispatcher(mode = AgentLocalSlotDispatchResult.UNKNOWN)
        engine.tick(2_000L, runtime(), dispatcher)
        val claimed = engine.slots().single()

        engine.tick(3_000L, runtime(phase = OfficialPhase.INTERRUPTED), dispatcher)

        val parked = engine.slots().single()
        assertTrue(parked.revision > claimed.revision)
        assertEquals(AgentLocalSlotState.PENDING, parked.state)
        assertEquals(AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION, parked.pendingReason)
        assertNull(parked.claimedRevision)
        assertFalse(engine.isCurrentClaim("s1", claimed.revision, 7, nowMs = 3_100L))
    }

    @Test
    fun `the occurrence window is due inclusive and validUntil exclusive`() {
        val engine = engine()
        engine.register(slot(due = 1_000L, validUntil = 2_000L))
        val dispatcher = RecordingDispatcher()

        engine.tick(2_000L, runtime(), dispatcher)

        assertTrue(dispatcher.tasks.isEmpty())
        assertEquals(AgentLocalSlotState.EXPIRED, engine.slots().single().state)

        val second = engine()
        second.register(slot(due = 1_000L, validUntil = 2_000L))
        second.tick(1_999L, runtime(), dispatcher)
        assertEquals(1, dispatcher.createdTasks.size)
    }

    @Test
    fun `a claim is only current inside its lease`() {
        val engine = engine(MemoryStore(), leaseMs = 1_000L)
        engine.register(slot())
        val dispatcher = RecordingDispatcher(mode = AgentLocalSlotDispatchResult.UNKNOWN)
        engine.tick(2_000L, runtime(), dispatcher)
        val revision = engine.slots().single().revision

        assertTrue(engine.isCurrentClaim("s1", revision, 7, nowMs = 2_500L))
        assertFalse(engine.isCurrentClaim("s1", revision, 7, nowMs = 3_000L))
        assertFalse(engine.isCurrentClaim("s1", revision, 6, nowMs = 2_500L))
        assertFalse(engine.isCurrentClaim("unknown", revision, 7, nowMs = 2_500L))
    }

    @Test
    fun `an expired lease is reclaimed with the same occurrence identity so the port can dedupe`() {
        val engine = engine(MemoryStore(), leaseMs = 1_000L)
        engine.register(slot())
        val dispatcher = RecordingDispatcher(mode = AgentLocalSlotDispatchResult.UNKNOWN)
        engine.tick(2_000L, runtime(), dispatcher)
        val first = engine.slots().single()
        assertEquals(2_000L + 1_000L, first.leaseUntilMs)

        dispatcher.mode = AgentLocalSlotDispatchResult.ACCEPTED
        engine.tick(3_500L, runtime(), dispatcher)

        val reclaimed = engine.slots().single()
        assertEquals(first.revision, reclaimed.revision)
        assertEquals(2, reclaimed.attemptCount)
        assertEquals(1, dispatcher.createdTasks.size)
        assertEquals(AgentLocalSlotState.DISPATCHED, reclaimed.state)
    }

    @Test
    fun `rescheduling a claimed slot fences the old claim and the old time cannot fire`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher(mode = AgentLocalSlotDispatchResult.UNKNOWN)
        engine.tick(2_000L, runtime(), dispatcher)
        val claimedRevision = engine.slots().single().revision

        engine.reschedule("s1", dueAtMs = 8_000L, validUntilMs = 20_000L, nowMs = 3_000L)
        val rescheduled = engine.slots().single()
        assertTrue(rescheduled.revision > claimedRevision)
        assertFalse(engine.isCurrentClaim("s1", claimedRevision, 7, nowMs = 3_000L))

        engine.tick(4_000L, runtime(), dispatcher)
        assertEquals(1, dispatcher.tasks.size)

        dispatcher.mode = AgentLocalSlotDispatchResult.ACCEPTED
        engine.tick(8_500L, runtime(), dispatcher)
        assertEquals(2, dispatcher.tasks.size)
        assertEquals(rescheduled.revision, dispatcher.tasks.last().revision)
    }

    @Test
    fun `disabling a claimed slot revokes its claim so a late callback is rejected`() {
        val engine = engine()
        engine.register(slot())
        val dispatcher = RecordingDispatcher(mode = AgentLocalSlotDispatchResult.UNKNOWN)
        engine.tick(2_000L, runtime(), dispatcher)
        val revision = engine.slots().single().revision
        assertTrue(engine.isCurrentClaim("s1", revision, 7, nowMs = 2_100L))

        engine.setEnabled("s1", false, nowMs = 3_000L)

        assertFalse(engine.isCurrentClaim("s1", revision, 7, nowMs = 3_100L))
        assertFalse(engine.slots().single().enabled)
        engine.tick(4_000L, runtime(), dispatcher)
        assertEquals(1, dispatcher.tasks.size)
    }

    @Test
    fun `an account mismatch is reported separately from a closed agent`() {
        val engine = engine()
        engine.register(slot(account = "acc-other"))
        val dispatcher = RecordingDispatcher()

        engine.tick(2_000L, runtime(account = "acc-1"), dispatcher)

        assertEquals(
            AgentLocalSlotPendingReason.ACCOUNT_MISMATCH,
            engine.slots().single().pendingReason,
        )
        assertTrue(dispatcher.tasks.isEmpty())
    }

    @Test
    fun `purging an account removes only that account slots`() {
        val engine = engine()
        engine.register(slot(id = "a", account = "acc-1"))
        engine.register(slot(id = "b", account = "acc-2"))

        engine.purgeAccount("acc-1")

        assertEquals(listOf("b"), engine.slots().map { it.slotId })
    }

    @Test
    fun `slot state survives a store round trip without losing the revision fence`() {
        val store = MemoryStore()
        val engine = engine(store)
        engine.register(slot())
        engine.tick(2_000L, runtime(desired = false, phase = OfficialPhase.OFF), RecordingDispatcher())

        val restored = AgentLocalSlotEngine(store)
        val slot = restored.slots().single()
        assertEquals(AgentLocalSlotState.PENDING, slot.state)
        assertEquals(AgentLocalSlotPendingReason.DSH_CLOSED, slot.pendingReason)
        assertTrue(slot.requiresResumeConfirmation)
        assertEquals(1, slot.revision)
        assertNull(slot.claimedRuntimeGeneration)
        assertNotNull(slot.sessionId)
    }
}
