package com.jingyu.client_flutter.official

/**
 * R3/G5 task notification planning (approvals, resume offers, pending slots).
 *
 * Pure JVM and free of any runtime side effect: it reads the authoritative G1
 * switch record plus the last known snapshot and returns which task rows may
 * exist. It never starts DSH, never confirms an approval and never turns a
 * notification into evidence that a task ran.
 *
 * Identity rules:
 * - an approval is recalled by its real [AgentApprovalRef.runId] (plus the
 *   original session id) with the approval's own maximum revision — the N1
 *   dedupe/revision semantics. A bare pending-approval *count* is only a
 *   projection for the task page ([AgentRecoveryPlan.unidentifiedApprovalCount])
 *   and never becomes a fabricated run id;
 * - a resume offer is bound to the original session/slot, not to a generation;
 * - a pending local slot recalls its own schedule id, never a synthetic run.
 */

/** Real approval reference reported by the DSH status/native port. */
data class AgentApprovalRef(
    val runId: String,
    val sessionId: String? = null,
    val revision: Int = 0,
)

/** Real resumable work reference: the original session and/or local slot. */
data class AgentResumeRef(
    val sessionId: String? = null,
    val slotId: String? = null,
    val revision: Int = 0,
)

/** Last known runtime status plus the signed-in account and device preference. */
data class AgentRecoverySnapshot(
    val accountId: String?,
    val sessionAccountId: String?,
    val phase: OfficialPhase,
    val runningTasks: Int,
    val pendingApprovals: Int,
    val queuedTasks: Int,
    val agentNotificationsEnabled: Boolean,
    val approvals: List<AgentApprovalRef> = emptyList(),
    val resume: AgentResumeRef? = null,
)

enum class AgentTaskNoticeKind { APPROVAL, RESUME, PENDING_SLOTS }

data class AgentTaskNotice(
    val kind: AgentTaskNoticeKind,
    val accountId: String,
    val revision: Int,
    val title: String,
    val body: String,
    val runId: String? = null,
    val scheduleId: String? = null,
    val sessionId: String? = null,
    val slotId: String? = null,
) {
    /** N1 row key: `task:run:<runId>` or `task:schedule:<scheduleId>`. */
    val rowKey: String
        get() = runId?.let { "task:run:$it" } ?: "task:schedule:$scheduleId"

    /** N1 dedupe key for the same business object (maximum revision wins). */
    val intentKey: String
        get() = runId?.let { "task:$accountId:run:$it" }
            ?: "task:$accountId:schedule:$scheduleId"
}

/** Whether a row is still on screen, or was dismissed at a given revision. */
data class AgentTaskRowState(val active: Boolean, val dismissedRevision: Int?)

data class AgentRecoveryPlan(
    val post: List<AgentTaskNotice> = emptyList(),
    val cancelRowKeys: List<String> = emptyList(),

    /**
     * Approvals the runtime counted but for which no real run reference is
     * available. Task-page only: no system row is fabricated for them.
     */
    val unidentifiedApprovalCount: Int = 0,
)

object AgentTaskRecoveryPlanner {
    fun plan(
        record: OfficialRuntimeRecord?,
        snapshot: AgentRecoverySnapshot?,
        pendingSlots: List<AgentLocalSlot> = emptyList(),
        trackedRowKeys: Set<String> = emptySet(),
        rowState: (rowKey: String) -> AgentTaskRowState,
    ): AgentRecoveryPlan {
        val account = record?.account?.trim().orEmpty()
        // The G1 record is the authority on "closed": no desired runtime means
        // no recall, no resume offer, no pending-slot reminder. Closing DSH
        // parks its work as pending/expired; it never wakes it up again.
        if (record == null || !record.desiredEnabled || account.isEmpty()) {
            return AgentRecoveryPlan(cancelRowKeys = trackedRowKeys.toList())
        }
        if (snapshot == null) return AgentRecoveryPlan()

        val owner = snapshot.accountId?.trim().orEmpty()
        val sessionAccount = snapshot.sessionAccountId?.trim().orEmpty()
        if (!snapshot.agentNotificationsEnabled ||
            owner.isEmpty() ||
            sessionAccount.isEmpty() ||
            owner != sessionAccount ||
            owner != account
        ) {
            return AgentRecoveryPlan(cancelRowKeys = trackedRowKeys.toList())
        }

        val desired = mutableListOf<AgentTaskNotice>()
        var unidentified = 0
        when (snapshot.phase) {
            OfficialPhase.RUNNING -> {
                // Only real references with the object's own positive maximum
                // revision are recalled; a default/zero revision would make a
                // second approval of the same run look like an N1 duplicate.
                val referenced = snapshot.approvals.filter {
                    it.runId.isNotBlank() && it.revision >= 1
                }
                for (approval in referenced) {
                    desired += AgentTaskNotice(
                        kind = AgentTaskNoticeKind.APPROVAL,
                        accountId = owner,
                        runId = approval.runId,
                        sessionId = approval.sessionId,
                        revision = approval.revision,
                        title = "Agent 任务待审批",
                        body = "有 Agent 任务等待你的真实确认；点击回到同一任务，不会自动同意。",
                    )
                }
                unidentified = (snapshot.pendingApprovals - referenced.size).coerceAtLeast(0)
                for (slot in pendingSlots) {
                    if (slot.accountId != owner) continue
                    desired += AgentTaskNotice(
                        kind = AgentTaskNoticeKind.PENDING_SLOTS,
                        accountId = owner,
                        scheduleId = slot.slotId,
                        sessionId = slot.sessionId,
                        slotId = slot.slotId,
                        revision = slot.revision.coerceAtLeast(1),
                        title = "Agent 定时任务待处理",
                        body = "一项本机定时任务尚未被 DSH 执行端口受理；不会自动重跑。",
                    )
                }
            }
            OfficialPhase.INTERRUPTED -> {
                // A resume reminder always names the real local slot (N1
                // taskSchedule target) plus its original session. A session-only
                // reference has no task target of its own: never invent a run id
                // for it — the resume prompt stays in-app.
                val resume = snapshot.resume
                val slotId = resume?.slotId?.trim().orEmpty()
                if (resume != null && slotId.isNotEmpty()) {
                    desired += AgentTaskNotice(
                        kind = AgentTaskNoticeKind.RESUME,
                        accountId = owner,
                        scheduleId = slotId,
                        sessionId = resume.sessionId,
                        slotId = slotId,
                        revision = resume.revision.coerceAtLeast(1),
                        title = "Agent 等待续办确认",
                        body = "上次运行已中断；续办仅限原会话且授权仍有效，由你确认后继续。",
                    )
                }
            }
            else -> Unit
        }

        val wantedRows = desired.map { it.rowKey }.toSet()
        val cancels = trackedRowKeys.filterNot { it in wantedRows }
        val post = desired.filter { notice ->
            val state = rowState(notice.rowKey)
            if (state.active) return@filter false
            val dismissed = state.dismissedRevision
            dismissed == null || notice.revision > dismissed
        }
        return AgentRecoveryPlan(
            post = post,
            cancelRowKeys = cancels,
            unidentifiedApprovalCount = unidentified,
        )
    }
}
