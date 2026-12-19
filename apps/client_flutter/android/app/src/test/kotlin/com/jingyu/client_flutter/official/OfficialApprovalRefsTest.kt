package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G5: real pending-approval references must survive the native snapshot ->
 * coordinator status -> bridge map projection, so the N1 task row can recall the
 * same run/session with its own maximum revision. An older driver that reports
 * only a count keeps an empty list: nothing is ever fabricated.
 */
class OfficialApprovalRefsTest {
    @Test
    fun `status carries the real approval references reported by the native driver`() {
        val rig = CoordinatorRig()
        rig.start()
        rig.coordinator.setEnabled(true, "p1") {}
        rig.driver.pendingApprovals = 2
        rig.driver.pendingApprovalRefs = listOf(
            AgentApprovalRef(runId = "run-42", sessionId = "session-9", revision = 3),
            AgentApprovalRef(runId = "run-43", sessionId = null, revision = 1),
        )

        rig.coordinator.onNativeStateChanged()

        val status = rig.coordinator.status()
        assertEquals(2, status.pendingApprovals)
        assertEquals(
            listOf(
                AgentApprovalRef(runId = "run-42", sessionId = "session-9", revision = 3),
                AgentApprovalRef(runId = "run-43", sessionId = null, revision = 1),
            ),
            status.pendingApprovalRefs,
        )

        @Suppress("UNCHECKED_CAST")
        val projected = status.toMap()["pendingApprovalRefs"] as List<Map<String, Any?>>
        assertEquals(2, projected.size)
        assertEquals("run-42", projected[0]["runId"])
        assertEquals("session-9", projected[0]["sessionId"])
        assertEquals(3, projected[0]["revision"])
        assertEquals("", projected[1]["sessionId"])
    }

    @Test
    fun `an older driver without references projects an empty list and never invents ids`() {
        val rig = CoordinatorRig()
        rig.start()
        rig.driver.pendingApprovals = 2

        rig.coordinator.onNativeStateChanged()

        val status = rig.coordinator.status()
        assertEquals(2, status.pendingApprovals)
        assertTrue(status.pendingApprovalRefs.isEmpty())

        @Suppress("UNCHECKED_CAST")
        val projected = status.toMap()["pendingApprovalRefs"] as List<Map<String, Any?>>
        assertTrue(projected.isEmpty())
    }

    @Test
    fun `the recovery planner recalls a real reference and leaves a count-only runtime unidentified`() {
        val withRefs = AgentTaskRecoveryPlanner.plan(
            record = OfficialRuntimeRecord(desiredEnabled = true, account = "acc-1", generation = 7),
            snapshot = AgentRecoverySnapshot(
                accountId = "acc-1",
                sessionAccountId = "acc-1",
                phase = OfficialPhase.RUNNING,
                runningTasks = 0,
                pendingApprovals = 2,
                queuedTasks = 0,
                agentNotificationsEnabled = true,
                approvals = listOf(
                    AgentApprovalRef(runId = "run-42", sessionId = "session-9", revision = 3),
                    AgentApprovalRef(runId = "run-43", sessionId = null, revision = 0),
                ),
            ),
        ) { AgentTaskRowState(active = false, dismissedRevision = null) }

        assertEquals(1, withRefs.post.size)
        val notice = withRefs.post.single()
        assertEquals("task:run:run-42", notice.rowKey)
        assertEquals("session-9", notice.sessionId)
        assertEquals(3, notice.revision)
        assertEquals(1, withRefs.unidentifiedApprovalCount)

        val countOnly = AgentTaskRecoveryPlanner.plan(
            record = OfficialRuntimeRecord(desiredEnabled = true, account = "acc-1", generation = 7),
            snapshot = AgentRecoverySnapshot(
                accountId = "acc-1",
                sessionAccountId = "acc-1",
                phase = OfficialPhase.RUNNING,
                runningTasks = 0,
                pendingApprovals = 2,
                queuedTasks = 0,
                agentNotificationsEnabled = true,
            ),
        ) { AgentTaskRowState(active = false, dismissedRevision = null) }

        assertTrue(countOnly.post.isEmpty())
        assertEquals(2, countOnly.unidentifiedApprovalCount)
    }
}
