package com.jingyu.client_flutter.official

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter bridge for R3/G5 on-device scheduling, notification intent planning
 * and resume confirmation (`jingyu/agent_task_recovery`).
 *
 * The channel never starts or stops DSH. `plan` runs the durable slot ledger
 * with the phase Dart observed (the G1 coordinator owns the real runtime) and
 * returns task notices for the N1 notification center; `showNotification` /
 * `cancelNotification` are the single native posting path shared with the
 * WorkManager worker, so live and compensated rows dedupe on the same row key.
 * A resume permit is only issued by `confirmSlotResume` after the user's
 * explicit second confirmation; no method here enables the runtime.
 */
class AgentTaskRecoveryChannel(
    messenger: BinaryMessenger,
    context: Context,
) : MethodChannel.MethodCallHandler {
    private val app = context.applicationContext
    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    private val snapshotStore = SharedPreferencesAgentRecoverySnapshotStore(app)
    private val rowStore = SharedPreferencesAgentTaskRowStore(app)
    private val slotStore = SharedPreferencesAgentLocalSlotStore(app)
    private val notifier = AndroidAgentTaskNotifier(app)
    private var attached = false

    fun attach() {
        if (attached) return
        attached = true
        channel.setMethodCallHandler(this)
    }

    fun detach() {
        if (!attached) return
        attached = false
        channel.setMethodCallHandler(null)
    }

    private fun reply(result: MethodChannel.Result, value: Any?) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            result.success(value)
        } else {
            main.post { result.success(value) }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "publishSnapshot" -> {
                val snapshot = parseSnapshot(call.arguments)
                if (snapshot == null) {
                    result.error("bad_args", "snapshot is required", null)
                    return
                }
                snapshotStore.write(snapshot)
                // Compensation keeps expiring/parking slots even while Agent
                // notifications are off (the planner then posts nothing).
                AgentTaskRecoveryScheduler.sync(
                    app,
                    enabled = !snapshot.accountId.isNullOrBlank(),
                )
                reply(result, null)
            }
            "plan" -> {
                val phase = parsePhase(call.argument<String>("phase"))
                // Explicit proof only: a missing/false authorization value can
                // never hand a slot off (for example after a revocation).
                val authorized = call.argument<Boolean>("authorizationValid") == true
                val record = SharedPreferencesOfficialRuntimeStore(app).read()
                val pass = AgentRecoveryPass(
                    snapshotStore = snapshotStore,
                    slotEngine = AgentLocalSlotEngine(slotStore),
                    rowStore = rowStore,
                    notifier = notifier,
                )
                val outcome = pass.run(
                    record = record,
                    phase = phase,
                    postNotices = false,
                    dispatcher = AgentLocalSlotExecutionPort.dispatcher,
                    authorizationValid = authorized,
                )
                reply(
                    result,
                    mapOf(
                        "notices" to outcome.plan.post.map(::noticeToMap),
                        "cancelRowKeys" to outcome.plan.cancelRowKeys,
                        "unidentifiedApprovalCount" to outcome.plan.unidentifiedApprovalCount,
                        "pendingSlots" to pass.pendingSlots().map(::slotToMap),
                        "dispatched" to outcome.tick.dispatched.size,
                        "refused" to outcome.tick.refused.size,
                        "expired" to outcome.tick.expired.size,
                    ),
                )
            }
            "showNotification" -> {
                val notice = parseNotice(call.arguments)
                if (notice == null) {
                    result.error("bad_args", "notice is required", null)
                    return
                }
                val shown = notifier.show(notice)
                if (shown) rowStore.markActive(notice)
                reply(result, shown)
            }
            "cancelNotification" -> {
                val rowKey = call.argument<String>("rowKey").orEmpty()
                if (rowKey.isBlank() || rowKey.length > 256) {
                    result.error("bad_args", "rowKey is required", null)
                    return
                }
                notifier.cancel(rowKey)
                rowStore.markCancelled(rowKey)
                reply(result, null)
            }
            "savedResumeReference" -> {
                val record = SharedPreferencesOfficialRuntimeStore(app).read()
                val account = record?.account?.trim()?.takeIf { it.isNotEmpty() }
                val engine = AgentLocalSlotEngine(slotStore)
                val candidate = if (account == null) {
                    null
                } else {
                    engine.slots().firstOrNull {
                        it.accountId == account &&
                            it.requiresResumeConfirmation &&
                            !it.sessionId.isNullOrBlank() &&
                            (it.state == AgentLocalSlotState.PENDING || it.state == AgentLocalSlotState.SCHEDULED)
                    }
                }
                reply(
                    result,
                    candidate?.let {
                        mapOf(
                            "sessionId" to it.sessionId,
                            "slotId" to it.slotId,
                            "revision" to it.revision,
                            "generation" to (record?.generation ?: 0),
                        )
                    },
                )
            }
            "listSlots" -> reply(result, AgentLocalSlotEngine(slotStore).slots().map(::slotToMap))
            "registerSlot" -> {
                val slot = parseSlot(call.arguments)
                if (slot == null) {
                    result.error("bad_args", "slot is required", null)
                    return
                }
                val accepted = AgentLocalSlotEngine(slotStore).register(slot).accepted
                if (accepted) AgentTaskRecoveryScheduler.sync(app, true)
                reply(result, accepted)
            }
            "rescheduleSlot" -> {
                val slotId = call.argument<String>("slotId").orEmpty()
                val due = call.argument<Number>("dueAtMs")?.toLong()
                val validUntil = call.argument<Number>("validUntilMs")?.toLong()
                if (slotId.isBlank() || due == null || validUntil == null) {
                    result.error("bad_args", "slotId, dueAtMs and validUntilMs are required", null)
                    return
                }
                val now = call.argument<Number>("nowMs")?.toLong() ?: System.currentTimeMillis()
                reply(result, AgentLocalSlotEngine(slotStore).reschedule(slotId, due, validUntil, now))
            }
            "cancelSlot" -> {
                val slotId = call.argument<String>("slotId").orEmpty()
                if (slotId.isBlank()) {
                    result.error("bad_args", "slotId is required", null)
                    return
                }
                reply(result, AgentLocalSlotEngine(slotStore).cancel(slotId))
            }
            "confirmSlotResume" -> {
                val slotId = call.argument<String>("slotId").orEmpty()
                if (slotId.isBlank()) {
                    result.error("bad_args", "slotId is required", null)
                    return
                }
                val record = SharedPreferencesOfficialRuntimeStore(app).read()
                val authorized = call.argument<Boolean>("authorizationValid") == true
                val runtime = AgentLocalRuntimeView.from(
                    record,
                    parsePhase(call.argument<String>("phase")),
                    authorizationValid = authorized,
                )
                val now = call.argument<Number>("nowMs")?.toLong() ?: System.currentTimeMillis()
                val permit = AgentLocalSlotEngine(slotStore).confirmResume(
                    slotId = slotId,
                    runtime = runtime,
                    sessionId = call.argument<String>("sessionId"),
                    authorizationValid = authorized,
                    nowMs = now,
                    expectedRevision = call.argument<Number>("expectedRevision")?.toInt(),
                )
                reply(
                    result,
                    permit?.let {
                        mapOf(
                            "slotId" to it.slotId,
                            "accountId" to it.accountId,
                            "sessionId" to it.sessionId,
                            "revision" to it.revision,
                            "runtimeGeneration" to it.runtimeGeneration,
                        )
                    },
                )
            }
            "cancelSlotResume" -> {
                val slotId = call.argument<String>("slotId").orEmpty()
                if (slotId.isBlank()) {
                    result.error("bad_args", "slotId is required", null)
                    return
                }
                reply(result, AgentLocalSlotEngine(slotStore).cancelResume(slotId))
            }
            "setCompensationEnabled" -> {
                AgentTaskRecoveryScheduler.sync(app, call.argument<Boolean>("enabled") == true)
                reply(result, null)
            }
            "exportCheckpoints" -> {
                val owner = call.argument<String>("ownerAccountId")?.trim().orEmpty()
                if (owner.isEmpty()) {
                    result.error("bad_args", "ownerAccountId is required", null)
                    return
                }
                val slots = AgentLocalSlotEngine(slotStore).checkpointSlots(owner)
                reply(result, slots.map(::checkpointToMap))
            }
            "importCheckpoints" -> {
                val owner = call.argument<String>("ownerAccountId")?.trim().orEmpty()
                val batchId = call.argument<String>("batchId")?.trim().orEmpty()
                if (owner.isEmpty() || batchId.isEmpty()) {
                    result.error("bad_args", "ownerAccountId and batchId are required", null)
                    return
                }
                val now = call.argument<Number>("nowMs")?.toLong() ?: System.currentTimeMillis()
                val engine = AgentLocalSlotEngine(slotStore)
                val raw = call.argument<List<*>>("checkpoints").orEmpty()
                var imported = 0
                var invalid = 0
                var existing = 0
                val known = engine.slots().mapTo(HashSet()) { it.slotId }
                for (entry in raw) {
                    val checkpoint = parseCheckpoint(entry, owner) ?: run {
                        invalid++
                        continue
                    }
                    if (checkpoint.slotId in known) {
                        existing++
                        continue
                    }
                    if (engine.importCheckpoint(checkpoint)) {
                        known.add(checkpoint.slotId)
                        imported++
                    } else {
                        invalid++
                    }
                }
                reply(
                    result,
                    mapOf(
                        "imported" to imported,
                        "existing" to existing,
                        "invalid" to invalid,
                    ),
                )
            }
            "purgeCheckpoints" -> {
                val owner = call.argument<String>("ownerAccountId")?.trim().orEmpty()
                if (owner.isEmpty()) {
                    result.error("bad_args", "ownerAccountId is required", null)
                    return
                }
                // The native slot ledger is account-scoped (no AI attribution),
                // so a per-AI revoke cannot narrow the purge: every pending
                // checkpoint of the owner is dropped (safe over-purge; a
                // revoked AI's parked work must never remain resumable). The
                // aiProfileId argument is accepted for protocol symmetry.
                AgentLocalSlotEngine(slotStore).purgeAccount(owner)
                reply(result, null)
            }
            else -> result.notImplemented()
        }
    }

    private fun parseCheckpoint(raw: Any?, owner: String): AgentLocalSlot? {
        val map = raw as? Map<*, *> ?: return null
        val slotId = (map["slotId"] as? String)?.trim().orEmpty()
        val accountId = (map["accountId"] as? String)?.trim().orEmpty()
        if (slotId.isEmpty() || accountId.isEmpty() || accountId != owner) return null
        val due = (map["dueAtMs"] as? Number)?.toLong() ?: return null
        val validUntil = (map["validUntilMs"] as? Number)?.toLong() ?: return null
        val state = (map["state"] as? String)?.uppercase()?.let { name ->
            runCatching { AgentLocalSlotState.valueOf(name) }.getOrNull()
        } ?: return null
        val pending = (map["pendingReason"] as? String)?.takeIf { it.isNotBlank() }?.let { wire ->
            AgentLocalSlotPendingReason.entries.firstOrNull { it.wire == wire }
        }
        val revision = (map["revision"] as? Number)?.toInt() ?: 1
        val attemptCount = (map["attemptCount"] as? Number)?.toInt() ?: 0
        return AgentLocalSlot(
            slotId = slotId,
            accountId = accountId,
            sessionId = (map["sessionId"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
            dueAtMs = due,
            validUntilMs = validUntil,
            enabled = map["enabled"] != false,
            revision = revision,
            state = state,
            pendingReason = pending,
            attemptCount = attemptCount,
            requiresResumeConfirmation = map["requiresResumeConfirmation"] == true,
            // Execution leases/claims and resume confirmations are never
            // accepted from a migration bundle.
        )
    }

    private fun checkpointToMap(slot: AgentLocalSlot): Map<String, Any?> = mapOf(
        "slotId" to slot.slotId,
        "accountId" to slot.accountId,
        "sessionId" to slot.sessionId,
        "dueAtMs" to slot.dueAtMs,
        "validUntilMs" to slot.validUntilMs,
        "enabled" to slot.enabled,
        "revision" to slot.revision,
        "state" to slot.state.name.lowercase(),
        "pendingReason" to slot.pendingReason?.wire,
        "attemptCount" to slot.attemptCount,
        "requiresResumeConfirmation" to slot.requiresResumeConfirmation,
        // Never exported: claimedRevision / claimedRuntimeGeneration /
        // leaseUntilMs / resumeConfirmed (execution rights, not progress).
    )

    private fun parsePhase(raw: String?): OfficialPhase? {
        if (raw.isNullOrBlank()) return null
        return runCatching { OfficialPhase.valueOf(raw.uppercase()) }.getOrNull()
    }

    private fun parseSnapshot(raw: Any?): AgentRecoverySnapshot? {
        val map = raw as? Map<*, *> ?: return null
        val phase = parsePhase(map["phase"] as? String) ?: return null
        val approvals = (map["approvals"] as? List<*>)?.mapNotNull { entry ->
            val row = entry as? Map<*, *> ?: return@mapNotNull null
            val runId = (row["runId"] as? String)?.trim().orEmpty()
            if (runId.isEmpty()) return@mapNotNull null
            AgentApprovalRef(
                runId = runId,
                sessionId = (row["sessionId"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
                revision = (row["revision"] as? Number)?.toInt()?.coerceAtLeast(0) ?: 0,
            )
        }.orEmpty()
        val resumeMap = map["resume"] as? Map<*, *>
        val resume = resumeMap?.let {
            AgentResumeRef(
                sessionId = (it["sessionId"] as? String)?.trim()?.takeIf { v -> v.isNotEmpty() },
                slotId = (it["slotId"] as? String)?.trim()?.takeIf { v -> v.isNotEmpty() },
                revision = (it["revision"] as? Number)?.toInt()?.coerceAtLeast(1) ?: 1,
            )
        }
        return AgentRecoverySnapshot(
            accountId = (map["accountId"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
            sessionAccountId = (map["sessionAccountId"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
            phase = phase,
            runningTasks = (map["runningTasks"] as? Number)?.toInt()?.coerceAtLeast(0) ?: 0,
            pendingApprovals = (map["pendingApprovals"] as? Number)?.toInt()?.coerceAtLeast(0) ?: 0,
            queuedTasks = (map["queuedTasks"] as? Number)?.toInt()?.coerceAtLeast(0) ?: 0,
            agentNotificationsEnabled = map["agentNotificationsEnabled"] != false,
            approvals = approvals,
            resume = resume,
        )
    }

    private fun parseNotice(raw: Any?): AgentTaskNotice? {
        val map = raw as? Map<*, *> ?: return null
        val kind = when (map["kind"] as? String) {
            "approval" -> AgentTaskNoticeKind.APPROVAL
            "resume" -> AgentTaskNoticeKind.RESUME
            "pending_slots" -> AgentTaskNoticeKind.PENDING_SLOTS
            else -> return null
        }
        val accountId = (map["accountId"] as? String)?.trim().orEmpty()
        val title = (map["title"] as? String).orEmpty()
        val body = (map["body"] as? String).orEmpty()
        if (accountId.isEmpty() || title.isBlank() || body.isBlank()) return null
        val runId = (map["runId"] as? String)?.trim()?.takeIf { it.isNotEmpty() }
        val scheduleId = (map["scheduleId"] as? String)?.trim()?.takeIf { it.isNotEmpty() }
        if (runId == null && scheduleId == null) return null
        return AgentTaskNotice(
            kind = kind,
            accountId = accountId,
            revision = (map["revision"] as? Number)?.toInt()?.coerceAtLeast(0) ?: 0,
            title = title,
            body = body,
            runId = runId,
            scheduleId = scheduleId,
            sessionId = (map["sessionId"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
            slotId = (map["slotId"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
        )
    }

    private fun parseSlot(raw: Any?): AgentLocalSlot? {
        val map = raw as? Map<*, *> ?: return null
        val slotId = (map["slotId"] as? String)?.trim().orEmpty()
        val accountId = (map["accountId"] as? String)?.trim().orEmpty()
        val due = (map["dueAtMs"] as? Number)?.toLong() ?: return null
        val validUntil = (map["validUntilMs"] as? Number)?.toLong() ?: return null
        if (slotId.isEmpty() || accountId.isEmpty()) return null
        return AgentLocalSlot(
            slotId = slotId,
            accountId = accountId,
            sessionId = (map["sessionId"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
            dueAtMs = due,
            validUntilMs = validUntil,
            enabled = map["enabled"] != false,
        )
    }

    private fun noticeToMap(notice: AgentTaskNotice): Map<String, Any?> = mapOf(
        "kind" to notice.kind.name.lowercase(),
        "rowKey" to notice.rowKey,
        "intentKey" to notice.intentKey,
        "accountId" to notice.accountId,
        "revision" to notice.revision,
        "runId" to notice.runId,
        "scheduleId" to notice.scheduleId,
        "sessionId" to notice.sessionId,
        "slotId" to notice.slotId,
        "title" to notice.title,
        "body" to notice.body,
    )

    private fun slotToMap(slot: AgentLocalSlot): Map<String, Any?> = mapOf(
        "slotId" to slot.slotId,
        "accountId" to slot.accountId,
        "sessionId" to slot.sessionId,
        "dueAtMs" to slot.dueAtMs,
        "validUntilMs" to slot.validUntilMs,
        "enabled" to slot.enabled,
        "revision" to slot.revision,
        "state" to slot.state.name.lowercase(),
        "pendingReason" to slot.pendingReason?.wire,
        "claimedRevision" to slot.claimedRevision,
        "claimedRuntimeGeneration" to slot.claimedRuntimeGeneration,
        "leaseUntilMs" to slot.leaseUntilMs,
        "attemptCount" to slot.attemptCount,
        "requiresResumeConfirmation" to slot.requiresResumeConfirmation,
    )

    companion object {
        const val CHANNEL = "jingyu/agent_task_recovery"
    }
}
