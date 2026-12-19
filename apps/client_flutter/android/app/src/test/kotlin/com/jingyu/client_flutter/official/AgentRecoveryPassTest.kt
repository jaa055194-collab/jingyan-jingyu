package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G5 WorkManager compensation pass.
 *
 * The background pass may expire or park slots, cancel stale rows and post
 * neutral reminders. It has no runtime port: it cannot start DSH, cannot prove
 * a running phase (it always passes `phase = null`) and therefore never
 * dispatches a slot.
 */
class AgentRecoveryPassTest {
    private class MemorySnapshotStore(var snapshot: AgentRecoverySnapshot? = null) :
        AgentRecoverySnapshotStore {
        override fun read(): AgentRecoverySnapshot? = snapshot

        override fun write(snapshot: AgentRecoverySnapshot?) {
            this.snapshot = snapshot
        }
    }

    private class MemoryRowStore : AgentTaskRowStore {
        val tracked = linkedSetOf<String>()
        val active = linkedSetOf<String>()
        val dismissed = mutableMapOf<String, Int>()
        val revoked = mutableSetOf<String>()

        override fun trackedRowKeys(): Set<String> = tracked

        override fun activeRowKeys(): Set<String> = active

        override fun dismissedRevision(rowKey: String): Int? = dismissed[rowKey]

        override fun markActive(notice: AgentTaskNotice) {
            tracked += notice.rowKey
            active += notice.rowKey
            dismissed.remove(notice.rowKey)
        }

        override fun markCancelled(rowKey: String) {
            tracked -= rowKey
            active -= rowKey
            revoked += rowKey
        }

        override fun markDismissed(rowKey: String, revision: Int, intentKey: String) {
            active -= rowKey
            val previous = dismissed[rowKey]
            if (previous == null || revision > previous) dismissed[rowKey] = revision
        }
    }

    private class RecordingNotifier : AgentTaskNotifier {
        val shown = mutableListOf<AgentTaskNotice>()
        val cancelled = mutableListOf<String>()

        override fun show(notice: AgentTaskNotice): Boolean {
            shown += notice
            return true
        }

        override fun cancel(rowKey: String) {
            cancelled += rowKey
        }
    }

    private class MemorySlotStore : AgentLocalSlotStore {
        var rows: List<AgentLocalSlot> = emptyList()
        override fun read(): List<AgentLocalSlot> = rows
        override fun write(slots: List<AgentLocalSlot>) {
            rows = slots
        }
    }

    private class RecordingDispatcher : AgentLocalSlotDispatcher {
        var calls = 0
        val tasks = mutableListOf<AgentLocalSlotDispatch>()
        val createdTasks = mutableSetOf<String>()

        override fun dispatch(task: AgentLocalSlotDispatch): AgentLocalSlotDispatchResult {
            calls++
            tasks += task
            createdTasks += task.occurrenceKey
            return AgentLocalSlotDispatchResult.ACCEPTED
        }
    }

    private fun slot(due: Long = 1_000L, validUntil: Long = 10_000L) = AgentLocalSlot(
        slotId = "s1",
        accountId = "acc-1",
        sessionId = "session-9",
        dueAtMs = due,
        validUntilMs = validUntil,
    )

    private fun snapshot(
        phase: OfficialPhase = OfficialPhase.RUNNING,
        approvals: List<AgentApprovalRef> = emptyList(),
        resume: AgentResumeRef? = null,
        agentNotifications: Boolean = true,
    ) = AgentRecoverySnapshot(
        accountId = "acc-1",
        sessionAccountId = "acc-1",
        phase = phase,
        runningTasks = 0,
        pendingApprovals = approvals.size,
        queuedTasks = 0,
        agentNotificationsEnabled = agentNotifications,
        approvals = approvals,
        resume = resume,
    )

    private fun pass(
        snapshot: AgentRecoverySnapshot? = null,
        slots: List<AgentLocalSlot> = emptyList(),
        rows: MemoryRowStore = MemoryRowStore(),
        notifier: RecordingNotifier = RecordingNotifier(),
        slotStore: MemorySlotStore = MemorySlotStore().also { it.rows = slots },
    ): Triple<AgentRecoveryPass, MemoryRowStore, RecordingNotifier> {
        val engine = AgentLocalSlotEngine(slotStore)
        return Triple(
            AgentRecoveryPass(
                snapshotStore = MemorySnapshotStore(snapshot),
                slotEngine = engine,
                rowStore = rows,
                notifier = notifier,
                now = { 2_000L },
            ),
            rows,
            notifier,
        )
    }

    private fun record(desired: Boolean = true, account: String = "acc-1") =
        OfficialRuntimeRecord(desiredEnabled = desired, account = account, generation = 7)

    @Test
    fun `a closed agent parks due slots, posts nothing and clears tracked rows`() {
        val rows = MemoryRowStore().apply {
            tracked += "task:run:run-42"
            active += "task:run:run-42"
        }
        val (pass, _, notifier) = pass(
            snapshot = snapshot(approvals = listOf(AgentApprovalRef("run-42", "session-9", 1))),
            slots = listOf(slot()),
            rows = rows,
            // The pass never dispatches; the dispatcher it is given must not be called.
        )

        val result = pass.run(record = record(desired = false), phase = null, postNotices = true)

        assertTrue(notifier.shown.isEmpty())
        assertEquals(listOf("task:run:run-42"), notifier.cancelled)
        assertEquals(AgentLocalSlotState.PENDING, result.tick.pending.single().state)
        assertEquals(AgentLocalSlotPendingReason.DSH_CLOSED, result.tick.pending.single().pendingReason)
        assertFalse(result.slotDispatched)
    }

    @Test
    fun `a background pass with an unprovable phase never hands a slot off even when the snapshot says running`() {
        val dispatcher = RecordingDispatcher()
        val (pass, _, _) = pass(
            snapshot = snapshot(),
            slots = listOf(slot()),
        )
        val engine = AgentLocalSlotEngine(MemorySlotStore().also { it.rows = listOf(slot()) })
        val direct = engine.tick(2_000L, AgentLocalRuntimeView.from(record(), null), dispatcher)

        assertTrue(direct.claimed.isEmpty())
        assertTrue(direct.dispatched.isEmpty())
        assertEquals(0, dispatcher.calls)
        val result = pass.run(record = record(), phase = null, postNotices = true)
        assertFalse(result.slotDispatched)
        assertEquals(AgentLocalSlotState.PENDING, engine.slots().single().state)
        assertEquals(
            AgentLocalSlotPendingReason.EXECUTION_UNKNOWN,
            engine.slots().single().pendingReason,
        )
    }

    @Test
    fun `a worker pass never rewrites a claimed occurrence identity lease or state`() {
        val claimed = AgentLocalSlot(
            slotId = "s1",
            accountId = "acc-1",
            sessionId = "session-9",
            dueAtMs = 1_000L,
            validUntilMs = 10_000L,
            revision = 3,
            state = AgentLocalSlotState.CLAIMED,
            pendingReason = AgentLocalSlotPendingReason.EXECUTION_UNKNOWN,
            claimedRevision = 3,
            claimedRuntimeGeneration = 7,
            leaseUntilMs = 9_000L,
            attemptCount = 1,
            requiresResumeConfirmation = true,
        )
        val slotStore = MemorySlotStore().also { it.rows = listOf(claimed) }
        val engine = AgentLocalSlotEngine(slotStore)
        val notifier = RecordingNotifier()
        val pass = AgentRecoveryPass(
            snapshotStore = MemorySnapshotStore(snapshot()),
            slotEngine = engine,
            rowStore = MemoryRowStore(),
            notifier = notifier,
            now = { 2_000L },
        )

        val result = pass.run(record = record(), phase = null, postNotices = true)

        assertFalse(result.slotDispatched)
        val after = slotStore.rows.single()
        assertEquals(claimed, after)
        assertTrue(notifier.shown.isEmpty())
    }

    @Test
    fun `a pass without an explicit authorization proof never dispatches even when RUNNING`() {
        val slotStore = MemorySlotStore().also { it.rows = listOf(slot()) }
        val engine = AgentLocalSlotEngine(slotStore)
        val dispatcher = RecordingDispatcher()
        val pass = AgentRecoveryPass(
            snapshotStore = MemorySnapshotStore(snapshot()),
            slotEngine = engine,
            rowStore = MemoryRowStore(),
            notifier = RecordingNotifier(),
            now = { 2_000L },
        )

        val result = pass.run(
            record = record(),
            phase = OfficialPhase.RUNNING,
            postNotices = false,
            dispatcher = dispatcher,
        )

        assertFalse(result.slotDispatched)
        assertEquals(0, dispatcher.calls)
        assertEquals(AgentLocalSlotState.PENDING, engine.slots().single().state)
        assertEquals(
            AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION,
            engine.slots().single().pendingReason,
        )
    }

    @Test
    fun `a confirmed slot never dispatches after authorization is revoked before the pass`() {
        val slotStore = MemorySlotStore().also { it.rows = listOf(slot()) }
        val engine = AgentLocalSlotEngine(slotStore)
        val dispatcher = RecordingDispatcher()
        engine.tick(2_000L, AgentLocalRuntimeView.from(record(), OfficialPhase.INTERRUPTED), dispatcher)
        assertNotNull(
            engine.confirmResume(
                "s1",
                AgentLocalRuntimeView.from(record(), OfficialPhase.RUNNING, true),
                "session-9",
                true,
                2_500L,
            ),
        )
        val pass = AgentRecoveryPass(
            snapshotStore = MemorySnapshotStore(snapshot()),
            slotEngine = engine,
            rowStore = MemoryRowStore(),
            notifier = RecordingNotifier(),
            now = { 3_000L },
        )

        val revoked = pass.run(
            record = record(),
            phase = OfficialPhase.RUNNING,
            postNotices = false,
            dispatcher = dispatcher,
            authorizationValid = false,
        )

        assertFalse(revoked.slotDispatched)
        assertTrue(dispatcher.tasks.isEmpty())
        assertNull(engine.slots().single().resumeConfirmed)
    }

    @Test
    fun `a confirmed slot dispatches once with an explicit authorization proof`() {
        val slotStore = MemorySlotStore().also { it.rows = listOf(slot()) }
        val engine = AgentLocalSlotEngine(slotStore)
        val dispatcher = RecordingDispatcher()
        engine.tick(2_000L, AgentLocalRuntimeView.from(record(), OfficialPhase.INTERRUPTED), dispatcher)
        assertNotNull(
            engine.confirmResume(
                "s1",
                AgentLocalRuntimeView.from(record(), OfficialPhase.RUNNING, true),
                "session-9",
                true,
                2_500L,
            ),
        )
        val pass = AgentRecoveryPass(
            snapshotStore = MemorySnapshotStore(snapshot()),
            slotEngine = engine,
            rowStore = MemoryRowStore(),
            notifier = RecordingNotifier(),
            now = { 3_000L },
        )

        val granted = pass.run(
            record = record(),
            phase = OfficialPhase.RUNNING,
            postNotices = false,
            dispatcher = dispatcher,
            authorizationValid = true,
        )

        assertTrue(granted.slotDispatched)
        assertEquals(1, dispatcher.createdTasks.size)
        assertEquals(AgentLocalSlotState.DISPATCHED, engine.slots().single().state)
    }

    @Test
    fun `a pending approval is posted once and a second pass does not duplicate it`() {
        val rowStore = MemoryRowStore()
        val notifier = RecordingNotifier()
        val (pass, rows, _) = pass(
            snapshot = snapshot(approvals = listOf(AgentApprovalRef("run-42", "session-9", 3))),
            rows = rowStore,
            notifier = notifier,
        )

        val first = pass.run(record(), phase = null, postNotices = true)
        val second = pass.run(record(), phase = null, postNotices = true)

        assertEquals(1, first.shown.size)
        assertEquals("task:run:run-42", first.shown.single().rowKey)
        assertTrue(second.shown.isEmpty())
        assertEquals(setOf("task:run:run-42"), rows.active.toSet())
        assertEquals(1, notifier.shown.size)
    }

    @Test
    fun `a handled approval cancels the row and a dismissed row stays quiet until a higher revision`() {
        val rowStore = MemoryRowStore()
        val notifier = RecordingNotifier()
        val (pass, rows, _) = pass(
            snapshot = snapshot(approvals = listOf(AgentApprovalRef("run-42", "session-9", 3))),
            rows = rowStore,
            notifier = notifier,
        )
        pass.run(record(), phase = null, postNotices = true)
        rows.markDismissed("task:run:run-42", 3, "task:acc-1:run:run-42")

        val same = pass.run(record(), phase = null, postNotices = true)
        assertTrue(same.shown.isEmpty())

        // A higher approval revision re-notifies the same run.
        val snapshotStore = MemorySnapshotStore(snapshot(approvals = listOf(AgentApprovalRef("run-42", "session-9", 4))))
        val engine = AgentLocalSlotEngine(MemorySlotStore())
        val upgraded = AgentRecoveryPass(snapshotStore, engine, rows, notifier)
        val higher = upgraded.run(record(), phase = null, postNotices = true)
        assertEquals(1, higher.shown.size)
        assertEquals(4, higher.shown.single().revision)

        // Handling the approval cancels the active row instead of notifying.
        snapshotStore.snapshot = snapshot(approvals = emptyList())
        val handled = upgraded.run(record(), phase = null, postNotices = true)
        assertTrue(handled.shown.isEmpty())
        assertEquals(listOf("task:run:run-42"), notifier.cancelled)
        assertFalse(rows.active.contains("task:run:run-42"))
    }

    @Test
    fun `an interruption without a real reference and with notifications off stays silent`() {
        for (snap in listOf(
            snapshot(phase = OfficialPhase.INTERRUPTED, resume = null),
            snapshot(approvals = listOf(AgentApprovalRef("run-42", "session-9", 1)), agentNotifications = false),
        )) {
            val (pass, _, notifier) = pass(snapshot = snap, slots = listOf(slot()))
            val result = pass.run(record(), phase = null, postNotices = true)
            assertTrue(result.shown.isEmpty())
            assertTrue(notifier.shown.isEmpty())
        }
    }

    @Test
    fun `a live pass returns notices to Dart instead of posting them natively`() {
        val notifier = RecordingNotifier()
        val (pass, rows, _) = pass(
            snapshot = snapshot(approvals = listOf(AgentApprovalRef("run-42", "session-9", 3))),
            notifier = notifier,
        )

        val result = pass.run(record(), phase = OfficialPhase.RUNNING, postNotices = false)

        assertEquals(1, result.shown.size)
        assertTrue(notifier.shown.isEmpty())
        assertTrue(rows.active.isEmpty())
    }

    @Test
    fun `a pending slot reminder names the real schedule id`() {
        val slots = listOf(
            AgentLocalSlot(
                slotId = "s1",
                accountId = "acc-1",
                sessionId = "session-9",
                dueAtMs = 1_000L,
                validUntilMs = 10_000L,
                state = AgentLocalSlotState.PENDING,
                pendingReason = AgentLocalSlotPendingReason.RUNTIME_UNAVAILABLE,
            ),
        )
        val (pass, _, notifier) = pass(snapshot = snapshot(), slots = slots)

        val result = pass.run(record(), phase = null, postNotices = true)

        assertEquals(1, result.shown.size)
        val notice = result.shown.single()
        assertEquals(AgentTaskNoticeKind.PENDING_SLOTS, notice.kind)
        assertEquals("s1", notice.scheduleId)
        assertEquals("task:schedule:s1", notice.rowKey)
        assertEquals(1, notifier.shown.size)
    }
}
