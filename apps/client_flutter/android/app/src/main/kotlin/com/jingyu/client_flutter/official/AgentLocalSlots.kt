package com.jingyu.client_flutter.official

/**
 * R3/G5 durable on-device DSH slot ledger.
 *
 * This is the client-side counterpart of the host `agent_scheduler` /
 * `agent_schedules` rules and mirrors the T2 proactive-slot semantics
 * (occurrence window + lease generation), but it is a different domain: these
 * slots belong to on-device DSH work, never to the legacy in-process host Agent.
 *
 * Truth rules:
 * - one occurrence is valid for `dueAtMs <= now < validUntilMs`; at
 *   `now >= validUntilMs` it is EXPIRED and never delivered late;
 * - [AgentLocalSlot.revision] is the occurrence generation. Explicit reschedule,
 *   disable or cancel bump it, so an old queued occurrence or a late callback can
 *   never execute again. Re-registering the same slot id is idempotent: it never
 *   resets a terminal slot and never bumps the revision;
 * - a claim is leased to one DSH runtime generation. [isCurrentClaim] requires
 *   the lease to still be valid, so an expired lease can never confirm a result;
 * - execution eligibility is three-state, never a bare "running" flag. Only a
 *   proven `RUNNING` phase for the same account may hand work to the execution
 *   port. `OFF`/`INTERRUPTED`/`FAILED` park due work as
 *   `awaiting_user_confirmation`; `INSTALLING`/`STARTING`/`STOPPING` only wait
 *   (`runtime_not_ready`); an unprovable background pass (`phase == null`) parks
 *   work as `execution_unknown` without fabricating a user-confirmation state;
 * - a parked occurrence that needs a resume confirmation is handed off only
 *   with a DURABLE [AgentResumeConfirmation] written by an explicit
 *   [confirmResume], bound to slot id + occurrence revision + account +
 *   original session + runtime generation (a rebuilt engine still honours it
 *   exactly once). Cancelling, rescheduling, disabling, a new runtime
 *   generation, revocation, account switch/logout, expiry or the hand-off
 *   itself all clear it. Service start, a notification tap or a running tick is
 *   never a confirmation;
 * - authorization is re-checked at every hand-off, not only when a confirmation
 *   is issued: a revocation between the confirmation and the next pass clears
 *   the confirmation and never calls the execution port;
 * - the CLAIMED state is persisted before the execution port is called and the
 *   acceptance is persisted after it. A crash in between leaves CLAIMED on
 *   disk; the next pass re-hands off the SAME occurrence identity so the port
 *   can dedupe it (idempotent hand-off, no second task). DISPATCHED means the
 *   port accepted the occurrence — it is never a task result; unknown outcomes
 *   stay CLAIMED for reconciliation and are never reported as done;
 * - while DSH is closed (`desiredEnabled == false`) due work becomes
 *   PENDING/`dsh_closed` (or EXPIRED) and the execution port is never called.
 *   Nothing here starts the runtime: a closed Agent cannot be woken by a tick.
 *
 * Pure JVM: persistence is behind [AgentLocalSlotStore], execution behind
 * [AgentLocalSlotDispatcher], so every rule is unit-testable without Android.
 */

enum class AgentLocalSlotState {
    /** Registered and waiting for its due time. */
    SCHEDULED,

    /** Lease held by one runtime generation. */
    CLAIMED,

    /** Waiting on DSH (closed / interrupted / not ready / unverifiable / account mismatch). */
    PENDING,

    /** The validity window passed: no late delivery. */
    EXPIRED,

    /** Explicitly cancelled. */
    CANCELLED,

    /** The real execution port accepted the hand-off (not a task result). */
    DISPATCHED,
}

enum class AgentLocalSlotPendingReason(val wire: String) {
    /** DSH is explicitly closed (`desiredEnabled == false`): work is parked, never woken. */
    DSH_CLOSED("dsh_closed"),

    /** DSH is desired but off/interrupted/failed: needs an explicit resume confirmation. */
    AWAITING_USER_CONFIRMATION("awaiting_user_confirmation"),

    /** INSTALLING/STARTING/STOPPING: only waiting, no confirmation demanded. */
    RUNTIME_NOT_READY("runtime_not_ready"),

    /** A background pass cannot prove the runtime state: never dispatch, never confirm. */
    EXECUTION_UNKNOWN("execution_unknown"),

    /** The slot belongs to another account than the running runtime. */
    ACCOUNT_MISMATCH("account_mismatch"),

    /** The execution port refused the hand-off; the lease is kept for a later retry. */
    RUNTIME_UNAVAILABLE("runtime_unavailable"),
}

/**
 * A durable resume confirmation for exactly one occurrence revision and one
 * runtime generation. Persisted with the slot so a rebuilt engine (a new
 * channel call or an app restart) still honours the user's explicit second
 * confirmation exactly once, and cleared by any fencing event (reschedule,
 * disable, cancel, a new runtime generation, revocation, account switch,
 * expiry or the hand-off itself).
 */
data class AgentResumeConfirmation(
    val revision: Int,
    val runtimeGeneration: Int,
    val confirmedAtMs: Long,
)

data class AgentLocalSlot(
    val slotId: String,
    val accountId: String,
    val sessionId: String? = null,
    val dueAtMs: Long,
    val validUntilMs: Long,
    val enabled: Boolean = true,
    val revision: Int = 1,
    val state: AgentLocalSlotState = AgentLocalSlotState.SCHEDULED,
    val pendingReason: AgentLocalSlotPendingReason? = null,
    val claimedRevision: Int? = null,
    val claimedRuntimeGeneration: Int? = null,
    val leaseUntilMs: Long? = null,
    val attemptCount: Int = 0,
    /** Once true, a hand-off requires an explicit [AgentLocalSlotEngine.confirmResume]. */
    val requiresResumeConfirmation: Boolean = false,
    /** Durable, single-use confirmation for this revision/runtime generation. */
    val resumeConfirmed: AgentResumeConfirmation? = null,
) {
    /** True once the occurrence can no longer be claimed. */
    val terminal: Boolean
        get() = state == AgentLocalSlotState.EXPIRED ||
            state == AgentLocalSlotState.CANCELLED ||
            state == AgentLocalSlotState.DISPATCHED
}

/** The runtime truth a pass is allowed to use; never a guessed state. */
data class AgentLocalRuntimeView(
    val desiredEnabled: Boolean,
    val accountId: String?,
    val generation: Int,
    /** Proven phase; `null` = a background pass that cannot prove the runtime state. */
    val phase: OfficialPhase?,
    /**
     * Whether the authorization that allows this on-device work is still valid.
     * Re-checked at every hand-off, not only when a resume permit is issued: a
     * revocation between the confirmation and the next tick must never execute.
     * A background pass cannot prove it and leaves it `true`, but cannot dispatch
     * anyway because `phase == null`.
     */
    val authorizationValid: Boolean = true,
) {
    val canDispatch: Boolean
        get() = desiredEnabled &&
            authorizationValid &&
            phase == OfficialPhase.RUNNING &&
            !accountId.isNullOrBlank()

    companion object {
        /**
         * Reads the authoritative G1 record. [phase] must come from a live
         * status/native inspection; a background pass that cannot prove it passes
         * `null` and therefore never dispatches.
         */
        fun from(
            record: OfficialRuntimeRecord?,
            phase: OfficialPhase?,
            authorizationValid: Boolean = true,
        ): AgentLocalRuntimeView =
            AgentLocalRuntimeView(
                desiredEnabled = record?.desiredEnabled == true,
                accountId = record?.account?.trim()?.takeIf { it.isNotEmpty() },
                generation = record?.generation ?: 0,
                phase = phase,
                authorizationValid = authorizationValid,
            )
    }
}

/** One leased hand-off to the DSH execution port. */
data class AgentLocalSlotDispatch(
    val slotId: String,
    val revision: Int,
    val accountId: String,
    val sessionId: String?,
    val runtimeGeneration: Int,
) {
    /**
     * Stable occurrence identity the execution port must dedupe on. A revision
     * bump is an explicit reschedule/disable/cancel; a lease retry keeps the
     * same identity, so a re-hand-off after a crash returns "already exists"
     * instead of creating a second task.
     */
    val occurrenceKey: String get() = "$slotId@$revision"
}

/** Outcome reported by the real DSH execution port. */
enum class AgentLocalSlotDispatchResult {
    /** The port accepted the occurrence now. */
    ACCEPTED,

    /** The port already holds this occurrence (idempotent duplicate hand-off). */
    ALREADY_DISPATCHED,

    /** The port refused: no task exists; safe to retry after the lease expires. */
    REFUSED,

    /** The port's outcome could not be confirmed: keep the claim for reconciliation. */
    UNKNOWN,
}

/**
 * The existing DSH execution port. It must be idempotent on
 * [AgentLocalSlotDispatch.occurrenceKey] and must never report ACCEPTED for a
 * task it did not actually accept. The default refuses honestly while the
 * private DSH driver is not installed.
 */
fun interface AgentLocalSlotDispatcher {
    fun dispatch(task: AgentLocalSlotDispatch): AgentLocalSlotDispatchResult
}

/** Honest default while the private DSH driver is not installed: always refuses. */
class UnavailableAgentLocalSlotDispatcher : AgentLocalSlotDispatcher {
    override fun dispatch(task: AgentLocalSlotDispatch): AgentLocalSlotDispatchResult =
        AgentLocalSlotDispatchResult.REFUSED
}

/** Durable whole-ledger store. Each [write] persists one consistent snapshot. */
interface AgentLocalSlotStore {
    fun read(): List<AgentLocalSlot>

    fun write(slots: List<AgentLocalSlot>)
}

data class AgentLocalSlotRegistration(val accepted: Boolean, val slot: AgentLocalSlot? = null)

data class AgentLocalSlotTick(
    val claimed: List<AgentLocalSlotDispatch> = emptyList(),
    val pending: List<AgentLocalSlot> = emptyList(),
    val expired: List<AgentLocalSlot> = emptyList(),
    val dispatched: List<AgentLocalSlotDispatch> = emptyList(),
    val refused: List<AgentLocalSlotDispatch> = emptyList(),
)

/**
 * Explicit, single-use resume confirmation for one parked occurrence. Bound to
 * the slot id, occurrence revision, account, original session and runtime
 * generation; it dies on reschedule, disable, cancel, a new runtime generation,
 * account switch/logout or lease expiry.
 */
data class AgentLocalSlotResumePermit(
    val slotId: String,
    val accountId: String,
    val sessionId: String,
    val revision: Int,
    val runtimeGeneration: Int,
    val issuedAtMs: Long,
)

class AgentLocalSlotEngine(
    private val store: AgentLocalSlotStore,
    private val leaseMs: Long = 60_000L,
) {
    private val rows = store.read().toMutableList()

    init {
        require(leaseMs > 0) { "leaseMs must be positive" }
    }

    fun slots(): List<AgentLocalSlot> = rows.toList()

    /** Slots waiting on DSH; used for honest "pending work" reporting. */
    fun pendingSlots(): List<AgentLocalSlot> =
        rows.filter { it.state == AgentLocalSlotState.PENDING }

    /**
     * Registers one occurrence. Re-registering the same slot id is idempotent:
     * an existing slot (including a terminal one) is returned unchanged, so a
     * replayed registration can never reset history or spawn a second run.
     * Explicit changes go through [reschedule], [setEnabled] and [cancel].
     */
    fun register(slot: AgentLocalSlot): AgentLocalSlotRegistration {
        val id = slot.slotId.trim()
        val account = slot.accountId.trim()
        if (id.isEmpty() || account.isEmpty()) return AgentLocalSlotRegistration(false)
        if (slot.dueAtMs < 0L || slot.validUntilMs < slot.dueAtMs) {
            return AgentLocalSlotRegistration(false)
        }
        val existing = rows.firstOrNull { it.slotId == id }
        if (existing != null) return AgentLocalSlotRegistration(true, existing)
        val next = slot.copy(
            slotId = id,
            accountId = account,
            sessionId = slot.sessionId?.trim()?.takeIf { it.isNotEmpty() },
            revision = slot.revision.coerceAtLeast(1),
            state = AgentLocalSlotState.SCHEDULED,
            pendingReason = null,
            claimedRevision = null,
            claimedRuntimeGeneration = null,
            leaseUntilMs = null,
            requiresResumeConfirmation = false,
        )
        rows += next
        persist()
        return AgentLocalSlotRegistration(true, next)
    }

    /** Pause/resume. Pausing a claimed slot revokes the claim with a new revision. */
    fun setEnabled(slotId: String, enabled: Boolean, nowMs: Long): Boolean {
        val index = rows.indexOfFirst { it.slotId == slotId }
        if (index < 0) return false
        val slot = rows[index]
        if (slot.terminal || slot.enabled == enabled) return false
        val fencing = !enabled && (slot.state == AgentLocalSlotState.CLAIMED || slot.requiresResumeConfirmation)
        rows[index] = slot.copy(
            enabled = enabled,
            revision = if (fencing) slot.revision + 1 else slot.revision,
            state = if (slot.requiresResumeConfirmation) {
                AgentLocalSlotState.PENDING
            } else {
                AgentLocalSlotState.SCHEDULED
            },
            pendingReason = if (slot.requiresResumeConfirmation) {
                AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION
            } else {
                null
            },
            claimedRevision = null,
            claimedRuntimeGeneration = null,
            leaseUntilMs = null,
            resumeConfirmed = null,
        )
        persist()
        return true
    }

    /**
     * Queued reschedule: the old occurrence window is fenced by a new revision,
     * so the old time cannot fire, an in-flight claim cannot complete and a
     * previously issued resume permit is void.
     */
    fun reschedule(slotId: String, dueAtMs: Long, validUntilMs: Long, nowMs: Long): Boolean {
        val index = rows.indexOfFirst { it.slotId == slotId }
        if (index < 0) return false
        val slot = rows[index]
        if (slot.terminal || dueAtMs < 0L || validUntilMs < dueAtMs) return false
        rows[index] = slot.copy(
            dueAtMs = dueAtMs,
            validUntilMs = validUntilMs,
            revision = slot.revision + 1,
            state = if (slot.requiresResumeConfirmation) {
                AgentLocalSlotState.PENDING
            } else {
                AgentLocalSlotState.SCHEDULED
            },
            pendingReason = if (slot.requiresResumeConfirmation) {
                AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION
            } else {
                null
            },
            claimedRevision = null,
            claimedRuntimeGeneration = null,
            leaseUntilMs = null,
            resumeConfirmed = null,
        )
        persist()
        return true
    }

    fun cancel(slotId: String): Boolean {
        val index = rows.indexOfFirst { it.slotId == slotId }
        if (index < 0) return false
        val slot = rows[index]
        if (slot.terminal) return false
        rows[index] = slot.copy(
            revision = slot.revision + 1,
            state = AgentLocalSlotState.CANCELLED,
            pendingReason = null,
            claimedRevision = null,
            claimedRuntimeGeneration = null,
            leaseUntilMs = null,
            resumeConfirmed = null,
        )
        persist()
        return true
    }

    /** Account switch / logout / revocation: only that account's slots are dropped. */
    fun purgeAccount(accountId: String) {
        if (rows.none { it.accountId == accountId }) return
        rows.removeAll { it.accountId == accountId }
        persist()
    }

    // -------------------------------------------------------------------------
    // R3/G7 PR1: device-migration checkpoints.
    //
    // A checkpoint carries only the slot's identity, occurrence window/revision
    // and outcome state — never an execution lease (claim ownership) or a
    // resume confirmation. Importing prepares every non-terminal occurrence as
    // PENDING with execution_unknown and requires an explicit G5 confirmation;
    // expired stays expired; an existing slot is never overwritten.
    // -------------------------------------------------------------------------

    /** All slots of [ownerAccountId], to be exported as migration checkpoints. */
    fun checkpointSlots(ownerAccountId: String): List<AgentLocalSlot> =
        rows.filter { it.accountId == ownerAccountId }

    /**
     * Import one migrated checkpoint (no execution lease / resume confirmation).
     *
     * - rejects blank/overlong ids and an occurrence window that already passed;
     * - refuses to overwrite an existing slot id (an existing local slot is
     *   authoritative; the migration must not reset its outcome);
     * - only terminal `EXPIRED`/`CANCELLED` rows are carried as terminal
     *   markers; every other state is stored as PENDING with
     *   [AgentLocalSlotPendingReason.EXECUTION_UNKNOWN] and
     *   `requiresResumeConfirmation = true`, so nothing auto-resumes and the
     *   next hand-off needs the explicit G5 confirmation against a NEW running
     *   runtime generation.
     */
    fun importCheckpoint(slot: AgentLocalSlot): Boolean {
        val id = slot.slotId.trim()
        val account = slot.accountId.trim()
        if (id.isEmpty() || id.length > 256 || account.isEmpty() || account.length > 256) return false
        if (slot.dueAtMs < 0L || slot.validUntilMs < slot.dueAtMs) return false
        if (rows.any { it.slotId == id }) return false
        val terminal = when (slot.state) {
            AgentLocalSlotState.EXPIRED -> AgentLocalSlotState.EXPIRED
            AgentLocalSlotState.CANCELLED -> AgentLocalSlotState.CANCELLED
            else -> null
        }
        val next = slot.copy(
            slotId = id,
            accountId = account,
            sessionId = slot.sessionId?.trim()?.takeIf { it.isNotEmpty() },
            revision = slot.revision.coerceAtLeast(1),
            state = terminal ?: AgentLocalSlotState.PENDING,
            pendingReason = if (terminal == null) {
                AgentLocalSlotPendingReason.EXECUTION_UNKNOWN
            } else {
                null
            },
            claimedRevision = null,
            claimedRuntimeGeneration = null,
            leaseUntilMs = null,
            attemptCount = slot.attemptCount.coerceAtLeast(0),
            requiresResumeConfirmation = terminal == null,
            resumeConfirmed = null,
        )
        rows += next
        persist()
        return true
    }

    /**
     * Explicit second confirmation for a parked occurrence. It is only issued
     * when the runtime is proven RUNNING for the same account, the authorization
     * is still valid, the original session matches the slot's session and the
     * slot is waiting (or its claim was fenced). It never starts DSH and never
     * dispatches by itself: the next [tick] performs the hand-off once.
     */
    fun confirmResume(
        slotId: String,
        runtime: AgentLocalRuntimeView,
        sessionId: String?,
        authorizationValid: Boolean,
        nowMs: Long,
        /** When set, the confirmation is only issued for this exact occurrence revision. */
        expectedRevision: Int? = null,
    ): AgentLocalSlotResumePermit? {
        if (!authorizationValid || !runtime.authorizationValid) return null
        if (runtime.phase != OfficialPhase.RUNNING) return null
        if (!runtime.desiredEnabled || runtime.accountId.isNullOrBlank()) return null
        val index = rows.indexOfFirst { it.slotId == slotId }
        if (index < 0) return null
        val slot = rows[index]
        if (!slot.enabled || slot.terminal) return null
        if (slot.accountId != runtime.accountId) return null
        if (expectedRevision != null && slot.revision != expectedRevision) return null
        val originalSession = slot.sessionId ?: return null
        if (sessionId != originalSession) return null
        if (nowMs < slot.dueAtMs || nowMs >= slot.validUntilMs) return null
        val waiting = slot.state == AgentLocalSlotState.PENDING ||
            (slot.state == AgentLocalSlotState.SCHEDULED && slot.requiresResumeConfirmation)
        if (!waiting) return null
        val confirmation = AgentResumeConfirmation(
            revision = slot.revision,
            runtimeGeneration = runtime.generation,
            confirmedAtMs = nowMs,
        )
        // Persist the confirmation with the slot: the next tick may run in a
        // newly constructed engine (a new channel call or an app restart).
        rows[index] = slot.copy(
            state = AgentLocalSlotState.PENDING,
            pendingReason = AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION,
            requiresResumeConfirmation = true,
            resumeConfirmed = confirmation,
        )
        persist()
        return AgentLocalSlotResumePermit(
            slotId = slotId,
            accountId = slot.accountId,
            sessionId = originalSession,
            revision = slot.revision,
            runtimeGeneration = runtime.generation,
            issuedAtMs = nowMs,
        )
    }

    /** User declines resume: the parked occurrence is cancelled for good. */
    fun cancelResume(slotId: String): Boolean {
        val index = rows.indexOfFirst { it.slotId == slotId }
        if (index < 0) return false
        val slot = rows[index]
        if (slot.terminal || slot.state != AgentLocalSlotState.PENDING) return false
        rows[index] = slot.copy(
            revision = slot.revision + 1,
            state = AgentLocalSlotState.CANCELLED,
            pendingReason = null,
            claimedRevision = null,
            claimedRuntimeGeneration = null,
            leaseUntilMs = null,
            resumeConfirmed = null,
        )
        persist()
        return true
    }

    /**
     * Whether a DSH callback for (slotId, revision, runtimeGeneration) is still
     * the current claim at [nowMs]. An expired lease is never current, even
     * before the next tick reclaims it.
     */
    fun isCurrentClaim(slotId: String, revision: Int, runtimeGeneration: Int, nowMs: Long): Boolean {
        val slot = rows.firstOrNull { it.slotId == slotId } ?: return false
        val lease = slot.leaseUntilMs ?: return false
        return slot.enabled &&
            slot.state == AgentLocalSlotState.CLAIMED &&
            slot.claimedRevision == revision &&
            slot.claimedRuntimeGeneration == runtimeGeneration &&
            nowMs < lease
    }

    /**
     * One scheduling pass. [runtime] is the authoritative switch plus the proven
     * phase (or `null` when a background pass cannot prove it); [dispatcher] is
     * the real DSH execution port (the default refuses honestly).
     *
     * Work that needs a resume confirmation is never handed off without a valid
     * permit. A hand-off persists CLAIMED first and the acceptance second. Other
     * transitions are persisted once at the end.
     */
    fun tick(
        nowMs: Long,
        runtime: AgentLocalRuntimeView,
        dispatcher: AgentLocalSlotDispatcher = UnavailableAgentLocalSlotDispatcher(),
    ): AgentLocalSlotTick {
        val claimed = mutableListOf<AgentLocalSlotDispatch>()
        val pending = mutableListOf<AgentLocalSlot>()
        val expired = mutableListOf<AgentLocalSlot>()
        val dispatched = mutableListOf<AgentLocalSlotDispatch>()
        val refused = mutableListOf<AgentLocalSlotDispatch>()
        var changed = false

        for (index in rows.indices) {
            var slot = rows[index]
            if (slot.terminal) continue

            // Window: dueAt <= now < validUntil. At validUntil and later the
            // occurrence is expired; no late delivery for a leased claim either.
            if (nowMs >= slot.validUntilMs) {
                rows[index] = slot.copy(
                    state = AgentLocalSlotState.EXPIRED,
                    pendingReason = null,
                    claimedRevision = null,
                    claimedRuntimeGeneration = null,
                    leaseUntilMs = null,
                    resumeConfirmed = null,
                )
                expired += rows[index]
                changed = true
                continue
            }

            if (!slot.enabled) {
                if (slot.state == AgentLocalSlotState.CLAIMED) {
                    rows[index] = slot.copy(
                        revision = slot.revision + 1,
                        state = if (slot.requiresResumeConfirmation) {
                            AgentLocalSlotState.PENDING
                        } else {
                            AgentLocalSlotState.SCHEDULED
                        },
                        pendingReason = if (slot.requiresResumeConfirmation) {
                            AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION
                        } else {
                            null
                        },
                        claimedRevision = null,
                        claimedRuntimeGeneration = null,
                        leaseUntilMs = null,
                        resumeConfirmed = null,
                    )
                    changed = true
                }
                continue
            }

            // Not due yet: never auto-clear a parked occurrence.
            if (nowMs < slot.dueAtMs) continue

            val sameAccount = runtime.accountId == slot.accountId
            val phase = runtime.phase
            val authorized = runtime.authorizationValid
            val desired = runtime.desiredEnabled

            // Only an explicit, proven state may fence an in-flight claim. An
            // unprovable background pass (`phase == null`) and the passive
            // INSTALLING/STARTING/STOPPING phases leave a claim and its lease
            // untouched, so a crash recovery re-hands off the SAME occurrence
            // identity (same revision) and the execution port can dedupe it.
            val passive = phase == OfficialPhase.INSTALLING ||
                phase == OfficialPhase.STARTING ||
                phase == OfficialPhase.STOPPING
            val fenceClaim = phase != null &&
                !passive &&
                (
                    !desired ||
                        !sameAccount ||
                        !authorized ||
                        phase == OfficialPhase.OFF ||
                        phase == OfficialPhase.INTERRUPTED ||
                        phase == OfficialPhase.FAILED
                    )

            if (slot.state == AgentLocalSlotState.CLAIMED) {
                if (fenceClaim) {
                    val reason = when {
                        !desired -> AgentLocalSlotPendingReason.DSH_CLOSED
                        !sameAccount -> AgentLocalSlotPendingReason.ACCOUNT_MISMATCH
                        else -> AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION
                    }
                    val parked = slot.copy(
                        revision = slot.revision + 1,
                        state = AgentLocalSlotState.PENDING,
                        pendingReason = reason,
                        claimedRevision = null,
                        claimedRuntimeGeneration = null,
                        leaseUntilMs = null,
                        requiresResumeConfirmation = true,
                        resumeConfirmed = null,
                    )
                    rows[index] = parked
                    pending += parked
                    changed = true
                    continue
                }
                val lease = slot.leaseUntilMs
                val canReclaim = phase == OfficialPhase.RUNNING &&
                    desired &&
                    sameAccount &&
                    authorized &&
                    lease != null &&
                    nowMs >= lease
                if (!canReclaim) continue
                // Lease expired on a proven RUNNING runtime: reclaim the SAME
                // occurrence identity so the port dedupes a repeated hand-off.
                slot = slot.copy(
                    state = AgentLocalSlotState.SCHEDULED,
                    pendingReason = null,
                    claimedRevision = null,
                    claimedRuntimeGeneration = null,
                    leaseUntilMs = null,
                    resumeConfirmed = null,
                )
                rows[index] = slot
                changed = true
            }

            val ready = desired && sameAccount && authorized && phase == OfficialPhase.RUNNING

            if (!ready) {
                val (reason, needsConfirmation) = when {
                    // An explicit close / account switch is always honoured;
                    // passive start/stop never demands a resume confirmation and
                    // an unprovable background pass never fabricates one.
                    !desired -> AgentLocalSlotPendingReason.DSH_CLOSED to true
                    !sameAccount -> AgentLocalSlotPendingReason.ACCOUNT_MISMATCH to true
                    passive -> AgentLocalSlotPendingReason.RUNTIME_NOT_READY to false
                    phase == null -> AgentLocalSlotPendingReason.EXECUTION_UNKNOWN to false
                    !authorized -> AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION to true
                    phase == OfficialPhase.OFF ||
                        phase == OfficialPhase.INTERRUPTED ||
                        phase == OfficialPhase.FAILED ->
                        AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION to true
                    else -> AgentLocalSlotPendingReason.RUNTIME_NOT_READY to false
                }
                // Never downgrade a confirmation-required park into a passive one.
                val keepConfirmation = slot.requiresResumeConfirmation || needsConfirmation
                val keepReason = if (slot.requiresResumeConfirmation && !needsConfirmation) {
                    slot.pendingReason ?: AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION
                } else {
                    reason
                }
                // Any explicit non-ready state (close, interruption, revocation,
                // account mismatch, passive start/stop) voids a prior
                // confirmation. An unprovable background pass leaves it alone.
                val parked = slot.copy(
                    state = AgentLocalSlotState.PENDING,
                    pendingReason = keepReason,
                    requiresResumeConfirmation = keepConfirmation,
                    resumeConfirmed = if (phase != null) null else slot.resumeConfirmed,
                )
                if (parked != rows[index]) {
                    rows[index] = parked
                    pending += parked
                    changed = true
                }
                continue
            }

            // Proven RUNNING, same account, authorization still valid. A parked
            // occurrence is handed off only with a durable confirmation for this
            // exact revision and runtime generation; the confirmation is
            // consumed by the hand-off and never reused.
            if (slot.requiresResumeConfirmation) {
                val confirmation = slot.resumeConfirmed
                val confirmed = confirmation != null &&
                    confirmation.revision == slot.revision &&
                    confirmation.runtimeGeneration == runtime.generation
                if (!confirmed) {
                    val waiting = slot.copy(
                        state = AgentLocalSlotState.PENDING,
                        pendingReason = AgentLocalSlotPendingReason.AWAITING_USER_CONFIRMATION,
                        claimedRevision = null,
                        claimedRuntimeGeneration = null,
                        leaseUntilMs = null,
                        requiresResumeConfirmation = true,
                        resumeConfirmed = null,
                    )
                    if (waiting != rows[index]) {
                        rows[index] = waiting
                        pending += waiting
                        changed = true
                    }
                    continue
                }
            }

            // Hand-off: persist CLAIMED before calling the port, persist the
            // accepted receipt after it. A crash in between leaves a lease that
            // the next pass re-hands off with the same occurrence identity.
            val task = AgentLocalSlotDispatch(
                slotId = slot.slotId,
                revision = slot.revision,
                accountId = slot.accountId,
                sessionId = slot.sessionId,
                runtimeGeneration = runtime.generation,
            )
            val claim = slot.copy(
                state = AgentLocalSlotState.CLAIMED,
                pendingReason = null,
                claimedRevision = slot.revision,
                claimedRuntimeGeneration = runtime.generation,
                leaseUntilMs = nowMs + leaseMs,
                attemptCount = slot.attemptCount + 1,
                resumeConfirmed = null,
            )
            rows[index] = claim
            persist()
            claimed += task
            val result = runCatching { dispatcher.dispatch(task) }
                .getOrDefault(AgentLocalSlotDispatchResult.UNKNOWN)
            rows[index] = when (result) {
                AgentLocalSlotDispatchResult.ACCEPTED,
                AgentLocalSlotDispatchResult.ALREADY_DISPATCHED,
                -> claim.copy(
                    state = AgentLocalSlotState.DISPATCHED,
                    pendingReason = null,
                    leaseUntilMs = null,
                )
                AgentLocalSlotDispatchResult.REFUSED -> claim.copy(
                    pendingReason = AgentLocalSlotPendingReason.RUNTIME_UNAVAILABLE,
                )
                AgentLocalSlotDispatchResult.UNKNOWN -> claim.copy(
                    pendingReason = AgentLocalSlotPendingReason.EXECUTION_UNKNOWN,
                )
            }
            persist()
            changed = false
            when (result) {
                AgentLocalSlotDispatchResult.ACCEPTED,
                AgentLocalSlotDispatchResult.ALREADY_DISPATCHED,
                -> dispatched += task
                else -> {
                    refused += task
                    pending += rows[index]
                }
            }
        }

        if (changed) persist()
        return AgentLocalSlotTick(
            claimed = claimed,
            pending = pending,
            expired = expired,
            dispatched = dispatched,
            refused = refused,
        )
    }

    private fun persist() = store.write(rows.toList())
}
