package com.jingyu.client_flutter.official

/**
 * R3/G5 recovery pass shared by the WorkManager compensation worker and the
 * live foreground/service path.
 *
 * One pass:
 * 1. runs the durable slot ledger with the authoritative G1 switch record and
 *    the given proven phase (`null` for a background pass that cannot prove
 *    the runtime state — it then never dispatches);
 * 2. plans task rows from the last known snapshot (approvals / resume offer /
 *    pending local slots);
 * 3. either posts/cancels the rows natively (WorkManager compensation) or
 *    returns them to Dart so the N1 notification center applies foreground,
 *    permission and account policy first (live path).
 *
 * The pass has no runtime port and never starts DSH. It emits reminders only:
 * a notice is never evidence that a task ran.
 */

/** Durable last-known snapshot used by the background pass. Never the switch authority. */
interface AgentRecoverySnapshotStore {
    fun read(): AgentRecoverySnapshot?

    fun write(snapshot: AgentRecoverySnapshot?)
}

/**
 * Task-row bookkeeping: which rows this device may have posted, which are still
 * active, and the revision the user dismissed. A dismissed revision is not
 * re-posted until a strictly newer revision arrives.
 */
interface AgentTaskRowStore {
    fun trackedRowKeys(): Set<String>

    fun activeRowKeys(): Set<String>

    fun dismissedRevision(rowKey: String): Int?

    fun markActive(notice: AgentTaskNotice)

    fun markCancelled(rowKey: String)

    fun markDismissed(rowKey: String, revision: Int, intentKey: String)
}

/** Native task-row surface (Android notification manager). */
interface AgentTaskNotifier {
    fun show(notice: AgentTaskNotice): Boolean

    fun cancel(rowKey: String)
}

data class AgentRecoveryPassResult(
    val plan: AgentRecoveryPlan,
    val tick: AgentLocalSlotTick,
    /** Notices offered to Dart when `postNotices == false`, or actually posted. */
    val shown: List<AgentTaskNotice>,
    val cancelled: List<String>,
    /** True only when the real execution port accepted a hand-off in this pass. */
    val slotDispatched: Boolean,
)

class AgentRecoveryPass(
    private val snapshotStore: AgentRecoverySnapshotStore,
    private val slotEngine: AgentLocalSlotEngine,
    private val rowStore: AgentTaskRowStore,
    private val notifier: AgentTaskNotifier,
    private val now: () -> Long = { System.currentTimeMillis() },
) {
    /** Slots currently parked on DSH; reported to Dart for honest pending state. */
    fun pendingSlots(): List<AgentLocalSlot> = slotEngine.pendingSlots()

    /**
     * [authorizationValid] must be an explicit proof from the real binding /
     * session validation. It defaults to `false`: the background worker and any
     * unverified caller can never hand a slot off, even if a snapshot claimed a
     * running phase.
     */
    fun run(
        record: OfficialRuntimeRecord?,
        phase: OfficialPhase?,
        postNotices: Boolean,
        dispatcher: AgentLocalSlotDispatcher = UnavailableAgentLocalSlotDispatcher(),
        authorizationValid: Boolean = false,
    ): AgentRecoveryPassResult {
        val tick = slotEngine.tick(
            now(),
            AgentLocalRuntimeView.from(record, phase, authorizationValid = authorizationValid),
            dispatcher,
        )
        val plan = AgentTaskRecoveryPlanner.plan(
            record = record,
            snapshot = snapshotStore.read(),
            pendingSlots = slotEngine.pendingSlots(),
            trackedRowKeys = rowStore.trackedRowKeys(),
        ) { key ->
            AgentTaskRowState(
                active = key in rowStore.activeRowKeys(),
                dismissedRevision = rowStore.dismissedRevision(key),
            )
        }

        var shown: List<AgentTaskNotice> = plan.post
        var cancelled: List<String> = plan.cancelRowKeys
        if (postNotices) {
            val posted = mutableListOf<AgentTaskNotice>()
            for (notice in plan.post) {
                if (notifier.show(notice)) {
                    rowStore.markActive(notice)
                    posted += notice
                }
            }
            val cleared = mutableListOf<String>()
            for (rowKey in plan.cancelRowKeys) {
                notifier.cancel(rowKey)
                rowStore.markCancelled(rowKey)
                cleared += rowKey
            }
            shown = posted
            cancelled = cleared
        }
        return AgentRecoveryPassResult(
            plan = plan,
            tick = tick,
            shown = shown,
            cancelled = cancelled,
            slotDispatched = tick.dispatched.isNotEmpty(),
        )
    }
}
