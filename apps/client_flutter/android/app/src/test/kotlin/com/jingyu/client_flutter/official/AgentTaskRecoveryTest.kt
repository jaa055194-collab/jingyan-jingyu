package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G5 recovery/approval notification planning.
 *
 * Notifications only ever name real objects: an approval is recalled by its real
 * run id + session id + approval revision, a resume offer by its original
 * session/slot. A count without a real reference stays a neutral task-page
 * count and never becomes a fabricated taskRun row.
 */
class AgentTaskRecoveryTest {
    private fun record(
        desired: Boolean = true,
        account: String? = "acc-1",
        generation: Int = 7,
    ) = OfficialRuntimeRecord(
        desiredEnabled = desired,
        account = account,
        generation = generation,
    )

    private fun approval(
        runId: String = "run-42",
        sessionId: String? = "session-9",
        revision: Int = 3,
    ) = AgentApprovalRef(runId = runId, sessionId = sessionId, revision = revision)

    private fun snapshot(
        account: String? = "acc-1",
        session: String? = "acc-1",
        phase: OfficialPhase = OfficialPhase.RUNNING,
        approvals: List<AgentApprovalRef> = emptyList(),
        approvalCount: Int = approvals.size,
        resume: AgentResumeRef? = null,
        agentNotifications: Boolean = true,
    ) = AgentRecoverySnapshot(
        accountId = account,
        sessionAccountId = session,
        phase = phase,
        runningTasks = 0,
        pendingApprovals = approvalCount,
        queuedTasks = 0,
        agentNotificationsEnabled = agentNotifications,
        approvals = approvals,
        resume = resume,
    )

    private fun slot(
        id: String = "s1",
        revision: Int = 2,
        session: String? = "session-9",
    ) = AgentLocalSlot(
        slotId = id,
        accountId = "acc-1",
        sessionId = session,
        dueAtMs = 1_000L,
        validUntilMs = 10_000L,
        revision = revision,
        state = AgentLocalSlotState.PENDING,
        pendingReason = AgentLocalSlotPendingReason.RUNTIME_UNAVAILABLE,
    )

    private fun plan(
        record: OfficialRuntimeRecord? = record(),
        snapshot: AgentRecoverySnapshot? = snapshot(),
        pendingSlots: List<AgentLocalSlot> = emptyList(),
        tracked: Set<String> = emptySet(),
        rows: Map<String, AgentTaskRowState> = emptyMap(),
    ) = AgentTaskRecoveryPlanner.plan(
        record = record,
        snapshot = snapshot,
        pendingSlots = pendingSlots,
        trackedRowKeys = tracked,
    ) { key -> rows[key] ?: AgentTaskRowState(active = false, dismissedRevision = null) }

    @Test
    fun `a closed agent never produces a notification and clears every task row`() {
        val tracked = setOf("task:run:run-42", "task:run:resume-s1")
        val plan = plan(
            record = record(desired = false),
            snapshot = snapshot(phase = OfficialPhase.OFF, approvals = listOf(approval())),
            pendingSlots = listOf(slot()),
            tracked = tracked,
        )

        assertTrue(plan.post.isEmpty())
        assertEquals(tracked, plan.cancelRowKeys.toSet())
    }

    @Test
    fun `a missing switch record fails closed`() {
        val plan = plan(record = null, tracked = setOf("task:run:resume-s1"))
        assertTrue(plan.post.isEmpty())
        assertEquals(setOf("task:run:resume-s1"), plan.cancelRowKeys.toSet())
    }

    @Test
    fun `agent notifications off suppresses every task row`() {
        val plan = plan(
            snapshot = snapshot(approvals = listOf(approval()), agentNotifications = false),
            tracked = setOf("task:run:run-42"),
        )
        assertTrue(plan.post.isEmpty())
        assertEquals(setOf("task:run:run-42"), plan.cancelRowKeys.toSet())
    }

    @Test
    fun `an account switch cancels the old account rows and posts nothing`() {
        val plan = plan(
            snapshot = snapshot(account = "acc-old", session = "acc-new", approvals = listOf(approval())),
            tracked = setOf("task:run:run-42"),
        )
        assertTrue(plan.post.isEmpty())
        assertEquals(setOf("task:run:run-42"), plan.cancelRowKeys.toSet())
    }

    @Test
    fun `a pending approval recalls the same run and session with its own revision`() {
        val plan = plan(snapshot = snapshot(approvals = listOf(approval(revision = 3))))

        assertEquals(1, plan.post.size)
        val notice = plan.post.single()
        assertEquals(AgentTaskNoticeKind.APPROVAL, notice.kind)
        assertEquals("run-42", notice.runId)
        assertEquals("session-9", notice.sessionId)
        assertEquals("task:run:run-42", notice.rowKey)
        assertEquals("task:acc-1:run:run-42", notice.intentKey)
        assertEquals(3, notice.revision)
        assertEquals("acc-1", notice.accountId)
        assertTrue(plan.cancelRowKeys.isEmpty())
        assertEquals(0, plan.unidentifiedApprovalCount)
    }

    @Test
    fun `a higher approval revision is admitted while a lower one is stale`() {
        val key = "task:run:run-42"
        val rows = mapOf(key to AgentTaskRowState(active = false, dismissedRevision = 3))

        assertTrue(plan(snapshot = snapshot(approvals = listOf(approval(revision = 3))), rows = rows).post.isEmpty())
        assertTrue(plan(snapshot = snapshot(approvals = listOf(approval(revision = 2))), rows = rows).post.isEmpty())
        assertEquals(1, plan(snapshot = snapshot(approvals = listOf(approval(revision = 4))), rows = rows).post.size)
    }

    @Test
    fun `an approval count without real references never invents a run id`() {
        val plan = plan(snapshot = snapshot(approvals = emptyList(), approvalCount = 2))

        assertTrue(plan.post.isEmpty())
        assertEquals(2, plan.unidentifiedApprovalCount)
    }

    @Test
    fun `a handled approval cancels its row instead of notifying again`() {
        val plan = plan(
            snapshot = snapshot(approvals = emptyList()),
            tracked = setOf("task:run:run-42"),
        )
        assertTrue(plan.post.isEmpty())
        assertEquals(setOf("task:run:run-42"), plan.cancelRowKeys.toSet())
    }

    @Test
    fun `an interrupted runtime recalls the real slot with its original session, never a fake run id`() {
        val plan = plan(
            snapshot = snapshot(
                phase = OfficialPhase.INTERRUPTED,
                approvals = listOf(approval()),
                resume = AgentResumeRef(sessionId = "session-9", slotId = "s1", revision = 5),
            ),
            tracked = setOf("task:run:run-42"),
        )

        assertEquals(1, plan.post.size)
        val notice = plan.post.single()
        assertEquals(AgentTaskNoticeKind.RESUME, notice.kind)
        assertEquals("session-9", notice.sessionId)
        assertEquals("s1", notice.slotId)
        assertEquals("s1", notice.scheduleId)
        assertNull(notice.runId)
        assertEquals("task:schedule:s1", notice.rowKey)
        assertEquals("task:acc-1:schedule:s1", notice.intentKey)
        assertEquals(5, notice.revision)
        assertTrue(plan.cancelRowKeys.contains("task:run:run-42"))
    }

    @Test
    fun `an interruption without a slot slot reference and a session-only reference stay silent`() {
        assertTrue(
            plan(snapshot = snapshot(phase = OfficialPhase.INTERRUPTED, resume = null)).post.isEmpty(),
        )
        // Only a session id has no N1 task target of its own: never fabricate a
        // run id for it; the resume prompt remains an in-app flow.
        assertTrue(
            plan(
                snapshot = snapshot(
                    phase = OfficialPhase.INTERRUPTED,
                    resume = AgentResumeRef(sessionId = "session-9", slotId = null, revision = 5),
                ),
            ).post.isEmpty(),
        )
    }

    @Test
    fun `an approval reference without a positive object revision is never notified`() {
        val plan = plan(
            snapshot = snapshot(approvals = listOf(approval(runId = "run-42", revision = 0)), approvalCount = 1),
        )

        assertTrue(plan.post.isEmpty())
        assertEquals(1, plan.unidentifiedApprovalCount)
    }

    @Test
    fun `installing starting and stopping never notify`() {
        for (phase in listOf(OfficialPhase.INSTALLING, OfficialPhase.STARTING, OfficialPhase.STOPPING)) {
            val plan = plan(
                snapshot = snapshot(phase = phase, approvals = listOf(approval())),
                pendingSlots = listOf(slot()),
            )
            assertTrue("phase $phase", plan.post.isEmpty())
        }
    }

    @Test
    fun `an already visible row is not posted again`() {
        val key = "task:run:run-42"
        val plan = plan(
            snapshot = snapshot(approvals = listOf(approval())),
            rows = mapOf(key to AgentTaskRowState(active = true, dismissedRevision = null)),
        )
        assertTrue(plan.post.isEmpty())
    }

    @Test
    fun `pending local slots recall their own schedule id only while running`() {
        val running = plan(
            snapshot = snapshot(phase = OfficialPhase.RUNNING),
            pendingSlots = listOf(slot()),
        )
        assertEquals(1, running.post.size)
        val notice = running.post.single()
        assertEquals(AgentTaskNoticeKind.PENDING_SLOTS, notice.kind)
        assertEquals("s1", notice.scheduleId)
        assertEquals("session-9", notice.sessionId)
        assertEquals("task:schedule:s1", notice.rowKey)
        assertEquals("task:acc-1:schedule:s1", notice.intentKey)
        assertEquals(2, notice.revision)

        val interrupted = plan(
            snapshot = snapshot(phase = OfficialPhase.INTERRUPTED, resume = null),
            pendingSlots = listOf(slot()),
        )
        assertTrue(interrupted.post.none { it.kind == AgentTaskNoticeKind.PENDING_SLOTS })
    }

    @Test
    fun `a failed runtime never pretends there is work to resume`() {
        val plan = plan(
            snapshot = snapshot(
                phase = OfficialPhase.FAILED,
                approvals = listOf(approval()),
                resume = AgentResumeRef(sessionId = "session-9", slotId = "s1", revision = 5),
            ),
        )
        assertTrue(plan.post.none { it.kind == AgentTaskNoticeKind.RESUME })
        assertNull(plan.post.firstOrNull())
    }
}
