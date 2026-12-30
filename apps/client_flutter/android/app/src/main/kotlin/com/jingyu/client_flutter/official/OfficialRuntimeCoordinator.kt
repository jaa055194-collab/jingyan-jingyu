package com.jingyu.client_flutter.official

/**
 * Single serial coordinator for the official DSH runtime switch (R3/G1).
 *
 * All state is confined to one serial actor (see [OfficialRuntimeScheduler]).
 * Public methods only post work to that actor; native callbacks posted back are
 * matched against the active generation and dropped when stale.
 *
 * Closing order (G1): persist desired=false -> block admission/wakeups ->
 * request stop (or, during install, revoke the start intent first and stop only
 * at the safe boundary) -> track actual exit evidence -> settle off only after
 * every resource is released. A stop request alone never counts as closed.
 */
class OfficialRuntimeCoordinator(
    private val driver: OfficialRuntimeDriver,
    private val store: OfficialRuntimeStore,
    private val scheduler: OfficialRuntimeScheduler,
    private val config: OfficialRuntimeConfig = OfficialRuntimeConfig(),
    private val onStatus: (OfficialRuntimeStatus) -> Unit = {},
) {
    private val exitVerifier = OfficialExitVerifier()

    private data class Waiter(
        val seq: Long,
        val desired: Boolean,
        val account: String,
        val closeMode: OfficialCloseMode,
        val callback: (ServiceReceipt) -> Unit,
        var generation: Int? = null,
        var done: Boolean = false,
    )

    /**
     * One accepted agent binding; a binding is identified by account + AI ids.
     * [personaVersion]/[personaDigest] are the authorization-relevant identity
     * of the delivered material: a same-generation material may refresh runtime
     * context fields (runtimeGeneration, sessionId, conversationId, ...) but
     * may never change these without a new authGeneration.
     */
    private data class AgentBindingRecord(
        val account: String,
        val aiProfileId: String,
        val aiAccountId: String,
        val authGeneration: Int,
        val bindingDigest: String,
        val personaVersion: Int,
        val personaDigest: String,
        val runtimeGeneration: Int,
    ) {
        /** [aiId] is matched against either local profile id or stable account id. */
        fun matchesAi(aiId: String?): Boolean =
            aiId == null || aiProfileId == aiId || aiAccountId == aiId

        fun sameBinding(account: String, aiProfileId: String, aiAccountId: String): Boolean =
            this.account == account &&
                this.aiProfileId == aiProfileId &&
                this.aiAccountId == aiAccountId
    }

    /** An in-flight or queued driver delivery; a revoke may cancel it before it settles. */
    private data class PendingAgentBinding(
        val seq: Long,
        val material: OfficialAgentMaterial,
        val account: String,
        val aiProfileId: String,
        val aiAccountId: String,
        val runtimeGeneration: Int,
        val onDone: (OfficialAgentBindingReceipt) -> Unit,
        var settled: Boolean = false,
        var cancelled: Boolean = false,
    ) {
        fun matchesAi(aiId: String?): Boolean =
            aiId == null || aiProfileId == aiId || aiAccountId == aiId
    }

    /**
     * Serial driver lane per account (covers every AI of that owner). Driver
     * bind/revoke calls are executed strictly in queue order and at most one
     * bind is awaiting its driver callback at a time.
     */
    private class AgentDriverLane(val account: String) {
        val queue = ArrayDeque<AgentLaneOp>()
        var inFlight: PendingAgentBinding? = null
    }

    private sealed interface AgentLaneOp

    private class AgentBindOp(val attempt: PendingAgentBinding) : AgentLaneOp

    private class AgentRevokeOp(
        val account: String,
        val aiId: String?,
        val onDone: (OfficialAgentBindingReceipt) -> Unit,
    ) : AgentLaneOp

    private var loaded = false
    private var launched = false

    // Persisted record mirror.
    private var desiredEnabled = false
    private var desiredAccount: String? = null
    private var generation = 0
    private var installedVersion: String? = null

    // Run state.
    private var phase = OfficialPhase.OFF
    private var activeGeneration: Int? = null
    private var activeAccount: String? = null
    private var baseUrl: String? = null
    private var launchToken: String? = null
    private var error: OfficialRuntimeError? = null
    private var exitEvidence: OfficialExitEvidence? = null
    private var stopTimedOut = false
    private var installProgress: Double? = null

    // In-flight driver work, generation-tagged.
    private var installingGeneration: Int? = null
    private var installAttemptedFor: Int? = null
    private var startingGeneration: Int? = null
    private var stoppingGeneration: Int? = null
    private var stopRequestedFor: Int? = null
    private var admissionBlockedFor: Int? = null

    // Intent handling.
    private var closeMode = OfficialCloseMode.SAVE_PROGRESS
    private var sealRequestedFor: String? = null
    private var pendingStopReason: OfficialStopReason? = null
    private var revokedGeneration: Int? = null

    // Page routing is tracked separately from the service lifecycle (G1/G2).
    private var pageOpen = false
    private var pageTarget: String? = null
    private var pageGeneration: Int? = null

    // Agent binding ledger (R3/G3a). In-memory only: the client's local ledger is
    // the durable authority for authGeneration, while this coordinator fences
    // replays for the lifetime of the process. A process restart forgets the
    // accepted/high-water generations here, so the private driver must enforce
    // its own persisted generation fence; the public layer never pretends this
    // ledger is durable and never writes binding material to the switch record.
    // Fence: authGeneration is globally monotonic; within one authGeneration the
    // core canonical bindingDigest may still change with runtime context
    // (runtimeGeneration/sessionId/conversationId/...), which is accepted as a
    // refresh for the same active AI; persona/identity changes at the same
    // generation are rejected (`stale_generation`).
    private val agentBindings = mutableListOf<AgentBindingRecord>()
    private var agentGenerationHighWater: Int? = null
    private val pendingAgentBindings = mutableListOf<PendingAgentBinding>()
    private val agentDriverLanes = mutableMapOf<String, AgentDriverLane>()
    private var nextAgentBindingSeq = 1L
    private var agentBindingDriverFailures = 0

    // G3b session import fence (in-memory; the client local ledger/mapping and
    // the private driver own durable fences). Withdrawn auth generations can
    // never run session operations; retired session IDs are fenced; revoking a
    // binding increments the epoch so late session callbacks are rejected.
    private val revokedAgentAuthGenerations = mutableSetOf<Int>()
    private val sessionRevokedAccounts = mutableSetOf<String>()
    private val retiredSessionIds = mutableSetOf<String>()
    private var sessionFenceEpoch = 0L
    private var sessionDriverFailures = 0

    // Timers and waiters.
    private var stopDeadlineTimer: OfficialCancellable? = null
    private var stopPollTimer: OfficialCancellable? = null
    private var stopDeadlineEpoch = 0L
    private var pendingFailure: OfficialRuntimeError? = null
    private var boundaryInstallGeneration: Int? = null
    private val waiters = mutableListOf<Waiter>()
    private var nextWaiterSeq = 1L

    private var lastSnapshot = OfficialRuntimeSnapshot()

    @Volatile
    private var latestStatus = OfficialRuntimeStatus(
        phase = OfficialPhase.OFF,
        desiredEnabled = false,
        account = null,
        generation = 0,
        activeGeneration = null,
        installedVersion = null,
        baseUrl = null,
        launchToken = null,
        pageOpen = false,
        pageTarget = null,
        error = null,
        exitEvidence = null,
        stopTimedOut = false,
        installProgress = null,
        runningTasks = 0,
        pendingApprovals = 0,
        queuedTasks = 0,
        updatedAtMs = 0L,
    )

    init {
        // Best-effort synchronous projection of the durable record so status() is
        // truthful to callers (foreground service, channel) even before the actor
        // has processed start().
        val persisted = runCatching { store.read() }.getOrNull()
        if (persisted != null) {
            latestStatus = latestStatus.copy(
                desiredEnabled = persisted.desiredEnabled,
                account = persisted.account?.trim()?.takeIf { it.isNotEmpty() },
                generation = persisted.generation.coerceAtLeast(0),
                installedVersion = persisted.installedVersion?.trim()?.takeIf { it.isNotEmpty() },
            )
        }
    }

    // ------------------------------------------------------------------ public API

    /** Loads persisted intent and reconciles once against the real native state. */
    fun start() = post {
        if (launched) return@post
        ensureLoadedLocked()
        launched = true
        launchReconcileLocked()
    }

    /**
     * Persists [desired] for [account] before any side effect, then resolves when
     * the request settled. [onDone] receives the service receipt:
     * - enable: `(generation, true)` once running; `(generation, false)` if the
     *   attempt failed or was superseded before running;
     * - disable: `(generation, false)` once actual exit is verified, or
     *   `(generation, true)` when the stop timed out and the instance is still
     *   stopping (the status stream shows `stopTimedOut`, retry via [retryStop]).
     */
    fun setEnabled(
        desired: Boolean,
        account: String,
        closeMode: OfficialCloseMode = OfficialCloseMode.SAVE_PROGRESS,
        onDone: (ServiceReceipt) -> Unit = {},
    ) = post {
        ensureLoadedLocked()
        handleSetEnabledLocked(desired, account, closeMode, onDone)
    }

    /** Retries a timed-out/unsettled stop; re-issues the stop request and re-arms the deadline. */
    fun retryStop(onDone: (ServiceReceipt) -> Unit = {}) = post {
        ensureLoadedLocked()
        handleRetryStopLocked(onDone)
    }

    /**
     * Seals [account]: if it owns (or intends to own) the runtime, persists off
     * and stops with cancelTasks; another account's runtime is never touched.
     */
    fun revokeAccount(account: String, onDone: (ServiceReceipt) -> Unit = {}) = post {
        ensureLoadedLocked()
        handleRevokeAccountLocked(account, onDone)
    }

    /**
     * DshService "停止操作": stop exactly this phone task; the engine, generation
     * and desired switch stay untouched.
     */
    fun stopPhoneTask(taskId: Long, onDone: (Boolean) -> Unit = {}) = post {
        ensureLoadedLocked()
        val accepted = runCatching { driver.stopPhoneTask(taskId) }.getOrDefault(false)
        refreshSnapshotAndEmitLocked()
        onDone(accepted)
    }

    /** Opens the official UI route for the running generation. Never starts/stops the engine. */
    fun openOfficialUi(target: String? = null, onDone: (OpenUiReceipt) -> Unit = {}) = post {
        ensureLoadedLocked()
        handleOpenOfficialUiLocked(target, onDone)
    }

    /** Leaves the official UI route; the engine and tasks keep running independently. */
    fun leaveOfficialUi(onDone: (LeaveUiReceipt) -> Unit = {}) = post {
        ensureLoadedLocked()
        handleLeaveOfficialUiLocked(onDone)
    }

    /**
     * R3/G3a: delivers agent material for the running instance. The receipt
     * settles as:
     *  - `engine_not_running` unless the runtime is RUNNING;
     *  - `account_mismatch` when the material's account is blank or differs from
     *    the instance's account, or `binding.ownerAccountId` differs from it;
     *  - `invalid_material` for an unsupported schema/preset, non-deliverable
     *    binding state, inconsistent persona or otherwise invalid material;
     *  - `stale_generation` for a revoked/superseded authGeneration, a generation
     *    consumed by another AI, or a persona/identity change that reuses a live
     *    generation (a changed canonical digest at the same generation due only
     *    to runtime context such as runtimeGeneration/sessionId is accepted as a
     *    refresh for the same active AI);
     *  - the driver's verdict otherwise (`runtime_unavailable` for the default
     *    driver), or `accepted=true` + `generation` + `bindingDigest` once the
     *    driver accepts.
     *
     * The binding is delivered only to the runtime generation that was current
     * when the call was accepted; if the runtime stops, restarts or switches
     * account while the driver is settling, the late verdict is rejected.
     */
    fun bindAgentMaterial(
        material: OfficialAgentMaterial,
        onDone: (OfficialAgentBindingReceipt) -> Unit = {},
    ) = post {
        ensureLoadedLocked()
        handleBindAgentMaterialLocked(material, onDone)
    }

    /**
     * R3/G3a: withdraws agent bindings for [account] (only [aiId]'s when not
     * null; [aiId] matches `aiProfileId` or `aiAccountId`) and clears the
     * derived credentials through the driver.
     *
     * The in-memory ledger, the high-water fence and pending deliveries are
     * ALWAYS cleared immediately, so a revoked generation can never be bound
     * again, and the driver call is serialized after any in-flight delivery for
     * the same account. The receipt is `accepted=true` only when the driver was
     * reached and did not throw (the default `UnavailableOfficialRuntimeDriver`
     * holds no material, so its no-op succeeds). If the driver throws, the
     * receipt is `accepted=false, reason=runtime_unavailable` so the caller can
     * retry; the failure is counted internally. A revoke whose target matches
     * nothing is still sent to the driver and settles the same way.
     */
    fun revokeAgentBinding(
        account: String,
        aiId: String? = null,
        onDone: (OfficialAgentBindingReceipt) -> Unit = {},
    ) = post {
        ensureLoadedLocked()
        val target = account.trim()
        if (target.isEmpty()) {
            onDone(agentBindingReceipt(accepted = true, account = target))
            return@post
        }
        val ai = aiId?.trim()?.takeIf { it.isNotEmpty() }
        withdrawAgentBindingsLocked(target, ai, onDone)
    }

    // ------------------------------------------------------------ R3/G3b sessions

    /**
     * G3b: reads back the durable state of one preallocated session. Never
     * creates or repairs anything. Fenced by engine phase, account, auth
     * generation and retired session IDs.
     */
    fun inspectSession(
        request: OfficialSessionInspectRequest,
        onDone: (OfficialSessionInspection) -> Unit = {},
    ) = post {
        ensureLoadedLocked()
        val rejection = sessionArrivalRejectionLocked(
            request.account,
            request.sessionId,
            request.authGeneration,
            request.sessionGeneration,
        )
        if (rejection != null) {
            onDone(OfficialSessionInspection.rejected(rejection))
            return@post
        }
        val runtimeGeneration = activeGeneration
        val epoch = sessionFenceEpoch
        val delivered = runCatching {
            driver.inspectSession(request) { inspection ->
                post {
                    val late = sessionLateRejectionLocked(
                        runtimeGeneration,
                        epoch,
                        request.account,
                        request.authGeneration,
                    )
                    if (late != null) {
                        onDone(OfficialSessionInspection.rejected(late))
                    } else {
                        onDone(
                            if (inspection.reason != null && !inspection.exists) {
                                OfficialSessionInspection.rejected(
                                    OfficialSessionReason.normalize(inspection.reason),
                                )
                            } else {
                                inspection.copy(
                                    reason = inspection.reason?.let {
                                        OfficialSessionReason.normalize(it)
                                    },
                                )
                            },
                        )
                    }
                }
            }
        }
        if (delivered.isFailure) {
            sessionDriverFailures++
            onDone(OfficialSessionInspection.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
        }
    }

    /**
     * G3b: creates/persists a session from a prevalidated seed at the given
     * preallocated session ID. The coordinator never retries blindly: the
     * caller re-inspects to resolve an unknown outcome. A late callback after
     * revoke/stop/account switch is rejected as stale and never reported as
     * accepted.
     */
    fun createSeededSession(
        request: OfficialSessionCreateRequest,
        onDone: (OfficialSessionCreateOutcome) -> Unit = {},
    ) = post {
        ensureLoadedLocked()
        val rejection = sessionArrivalRejectionLocked(
            request.account,
            request.sessionId,
            request.authGeneration,
            request.sessionGeneration,
        ) ?: seedShapeRejection(request)
        if (rejection != null) {
            onDone(OfficialSessionCreateOutcome.rejected(rejection))
            return@post
        }
        val runtimeGeneration = activeGeneration
        val epoch = sessionFenceEpoch
        val delivered = runCatching {
            driver.createSeededSession(request) { outcome ->
                post {
                    val late = sessionLateRejectionLocked(
                        runtimeGeneration,
                        epoch,
                        request.account,
                        request.authGeneration,
                    )
                    if (late != null) {
                        onDone(OfficialSessionCreateOutcome.rejected(late))
                    } else {
                        onDone(normalizeCreateOutcome(outcome))
                    }
                }
            }
        }
        if (delivered.isFailure) {
            sessionDriverFailures++
            onDone(OfficialSessionCreateOutcome.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
        }
    }

    /**
     * G3b: attaches an existing persisted session to its workspace and reports
     * workspace/list/follow/first-screen readiness. Never creates the session.
     */
    fun attachSession(
        request: OfficialSessionAttachRequest,
        onDone: (OfficialSessionAttachOutcome) -> Unit = {},
    ) = post {
        ensureLoadedLocked()
        val rejection = sessionArrivalRejectionLocked(
            request.account,
            request.sessionId,
            request.authGeneration,
            request.sessionGeneration,
        )
        if (rejection != null) {
            onDone(OfficialSessionAttachOutcome.rejected(rejection))
            return@post
        }
        val runtimeGeneration = activeGeneration
        val epoch = sessionFenceEpoch
        val delivered = runCatching {
            driver.attachSession(request) { outcome ->
                post {
                    val late = sessionLateRejectionLocked(
                        runtimeGeneration,
                        epoch,
                        request.account,
                        request.authGeneration,
                    )
                    if (late != null) {
                        onDone(OfficialSessionAttachOutcome.rejected(late))
                    } else {
                        onDone(normalizeAttachOutcome(outcome))
                    }
                }
            }
        }
        if (delivered.isFailure) {
            sessionDriverFailures++
            onDone(OfficialSessionAttachOutcome.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
        }
    }

    /**
     * G3b: retires one session explicitly (old generation / revoke / switch).
     * Retiring is cleanup, so it is allowed for a revoked auth generation while
     * the engine is still running for the same account; the session ID is
     * fenced after the driver accepts. Idempotent for an already-retired ID.
     */
    fun retireSession(
        request: OfficialSessionRetireRequest,
        onDone: (OfficialSessionRetireOutcome) -> Unit = {},
    ) = post {
        ensureLoadedLocked()
        if (request.sessionId.isBlank() || request.authGeneration < 0 || request.sessionGeneration < 1) {
            onDone(OfficialSessionRetireOutcome.rejected(OfficialSessionReason.INVALID_SESSION))
            return@post
        }
        if (phase != OfficialPhase.RUNNING || activeGeneration == null) {
            onDone(OfficialSessionRetireOutcome.rejected(OfficialSessionReason.ENGINE_NOT_RUNNING))
            return@post
        }
        if (request.account != activeAccount) {
            onDone(OfficialSessionRetireOutcome.rejected(OfficialSessionReason.ACCOUNT_MISMATCH))
            return@post
        }
        if (request.sessionId in retiredSessionIds) {
            onDone(OfficialSessionRetireOutcome(accepted = true))
            return@post
        }
        val delivered = runCatching {
            driver.retireSession(request) { outcome ->
                post {
                    if (outcome.accepted) {
                        retiredSessionIds.add(request.sessionId)
                        sessionFenceEpoch++
                    }
                    onDone(
                        OfficialSessionRetireOutcome(
                            accepted = outcome.accepted,
                            reason = if (outcome.accepted) {
                                null
                            } else {
                                OfficialSessionReason.normalize(outcome.reason)
                            },
                        ),
                    )
                }
            }
        }
        if (delivered.isFailure) {
            sessionDriverFailures++
            onDone(OfficialSessionRetireOutcome.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
        }
    }

    /**
     * G3b: optional in-place append for incremental DSH turns. Drivers without
     * durable append support return `supported=false`; the caller must rebuild
     * a new generation instead of pretending the old session changed.
     */
    fun appendSeededEvents(
        request: OfficialSessionAppendRequest,
        onDone: (OfficialSessionAppendOutcome) -> Unit = {},
    ) = post {
        ensureLoadedLocked()
        val rejection = sessionArrivalRejectionLocked(
            request.account,
            request.sessionId,
            request.authGeneration,
            request.sessionGeneration,
        ) ?: if (request.expectedBoundary < 0 || request.eventCount < 1) {
            OfficialSessionReason.INVALID_SEED
        } else {
            null
        }
        if (rejection != null) {
            onDone(OfficialSessionAppendOutcome.rejected(rejection))
            return@post
        }
        val runtimeGeneration = activeGeneration
        val epoch = sessionFenceEpoch
        val delivered = runCatching {
            driver.appendSeededEvents(request) { outcome ->
                post {
                    val late = sessionLateRejectionLocked(
                        runtimeGeneration,
                        epoch,
                        request.account,
                        request.authGeneration,
                    )
                    if (late != null) {
                        onDone(OfficialSessionAppendOutcome.rejected(late))
                    } else {
                        onDone(
                            OfficialSessionAppendOutcome(
                                accepted = outcome.accepted,
                                supported = outcome.supported,
                                boundary = outcome.boundary,
                                seedDigest = outcome.seedDigest,
                                reason = if (outcome.accepted) {
                                    null
                                } else {
                                    OfficialSessionReason.normalize(outcome.reason)
                                },
                            ),
                        )
                    }
                }
            }
        }
        if (delivered.isFailure) {
            sessionDriverFailures++
            onDone(
                OfficialSessionAppendOutcome.rejected(
                    OfficialSessionReason.RUNTIME_UNAVAILABLE,
                    supported = false,
                ),
            )
        }
    }

    private fun seedShapeRejection(request: OfficialSessionCreateRequest): String? {
        if (request.seedJson.isBlank() ||
            !Regex("^[0-9a-f]{64}$").matches(request.seedDigest) ||
            request.eventCount < 0 ||
            request.boundary != request.eventCount ||
            request.aiProfileId.isBlank() ||
            request.aiAccountId.isBlank() ||
            request.importBatchId.isBlank()
        ) {
            return OfficialSessionReason.INVALID_SEED
        }
        return null
    }

    private fun normalizeCreateOutcome(outcome: OfficialSessionCreateOutcome): OfficialSessionCreateOutcome =
        if (outcome.accepted) {
            outcome.copy(reason = null)
        } else {
            OfficialSessionCreateOutcome.rejected(
                OfficialSessionReason.normalize(outcome.reason),
            )
        }

    private fun normalizeAttachOutcome(outcome: OfficialSessionAttachOutcome): OfficialSessionAttachOutcome =
        if (outcome.accepted) {
            outcome.copy(reason = null)
        } else {
            OfficialSessionAttachOutcome.rejected(
                OfficialSessionReason.normalize(outcome.reason),
            )
        }

    private fun sessionArrivalRejectionLocked(
        account: String,
        sessionId: String,
        authGeneration: Int,
        sessionGeneration: Int,
    ): String? {
        if (phase != OfficialPhase.RUNNING || activeGeneration == null) {
            return OfficialSessionReason.ENGINE_NOT_RUNNING
        }
        val owner = account.trim()
        if (owner.isEmpty() || owner != activeAccount) {
            return OfficialSessionReason.ACCOUNT_MISMATCH
        }
        if (sessionId.isBlank() || authGeneration < 0 || sessionGeneration < 1) {
            return OfficialSessionReason.INVALID_SESSION
        }
        if (sessionId in retiredSessionIds) return OfficialSessionReason.STALE_GENERATION
        if (!isSessionAuthCurrentLocked(owner, authGeneration)) {
            return if (authGeneration in revokedAgentAuthGenerations) {
                OfficialSessionReason.REVOKED
            } else {
                OfficialSessionReason.STALE_GENERATION
            }
        }
        return null
    }

    private fun sessionLateRejectionLocked(
        runtimeGeneration: Int?,
        epoch: Long,
        account: String,
        authGeneration: Int,
    ): String? {
        if (phase != OfficialPhase.RUNNING || activeGeneration == null || activeGeneration != runtimeGeneration) {
            return OfficialSessionReason.ENGINE_NOT_RUNNING
        }
        if (activeAccount != account) return OfficialSessionReason.ACCOUNT_MISMATCH
        if (sessionFenceEpoch != epoch || !isSessionAuthCurrentLocked(account, authGeneration)) {
            return if (authGeneration in revokedAgentAuthGenerations) {
                OfficialSessionReason.REVOKED
            } else {
                OfficialSessionReason.STALE_GENERATION
            }
        }
        return null
    }

    private fun isSessionAuthCurrentLocked(account: String, authGeneration: Int): Boolean {
        if (authGeneration < 0 || authGeneration in revokedAgentAuthGenerations) return false
        val active = agentBindings.filter { it.account == account }
        if (active.isNotEmpty()) return active.any { it.authGeneration == authGeneration }
        // No active binding: a revoked account must re-bind first; with no
        // prior binding/high-water only the bootstrap generation 1 is accepted
        // (real flow always publishes the G3a binding before session ops).
        if (account in sessionRevokedAccounts) return false
        val highWater = agentGenerationHighWater
        if (highWater != null) return authGeneration > highWater
        return authGeneration == 1
    }

    /** Native may call this when its observable state changed (exit completed, task counts). */
    fun onNativeStateChanged() = post {
        if (!loaded) return@post
        var snap = safeInspectLocked()
        lastSnapshot = snap
        if (phase == OfficialPhase.STOPPING) {
            val gen = stoppingGeneration
            if (gen != null && handleInstallBoundaryLocked(gen, snap)) return@post
            snap = lastSnapshot
            val evidence = exitVerifier.evaluate(snap)
            if (gen != null && stopRequestedFor == gen && stopCompleteLocked(snap, evidence)) {
                exitEvidence = evidence
                finishOffAfterStopLocked(gen)
                return@post
            }
            exitEvidence = evidence
        }
        emitLocked()
    }

    /**
     * Re-evaluates the real native state after a runtime driver is injected or
     * replaced (`OfficialRuntimeHost.installDriver`). A live instance matching
     * the persisted intent/generation is adopted; residue under a closed intent
     * is cleaned; a live stale generation is sealed. Never auto-starts a run.
     */
    fun reconcileFromNative() = post {
        ensureLoadedLocked()
        lastSnapshot = safeInspectLocked()
        when (phase) {
            OfficialPhase.OFF, OfficialPhase.INTERRUPTED -> {
                if (activeGeneration == null) launchReconcileLocked()
            }
            OfficialPhase.STOPPING -> {
                val gen = stoppingGeneration
                if (gen != null) handleInstallBoundaryLocked(gen, lastSnapshot)
                emitLocked()
            }
            else -> emitLocked()
        }
    }

    /** Last emitted status; safe to read from any thread. */
    fun status(): OfficialRuntimeStatus = latestStatus

    // ------------------------------------------------------------------ actor helpers

    private fun post(block: () -> Unit) {
        scheduler.execute(block)
    }

    private fun safeInspectLocked(): OfficialRuntimeSnapshot =
        runCatching { driver.inspect() }.getOrElse { lastSnapshot }

    private fun ensureLoadedLocked() {
        if (loaded) return
        val record = runCatching { store.read() }.getOrNull() ?: OfficialRuntimeRecord()
        desiredEnabled = record.desiredEnabled
        desiredAccount = record.account?.trim()?.takeIf { it.isNotEmpty() }
        generation = record.generation.coerceAtLeast(0)
        installedVersion = record.installedVersion?.trim()?.takeIf { it.isNotEmpty() }
        loaded = true
    }

    private fun persistRecordLocked(
        desired: Boolean = desiredEnabled,
        account: String? = desiredAccount,
        generation: Int = this.generation,
        installed: String? = installedVersion,
    ): Boolean = try {
        store.write(
            OfficialRuntimeRecord(
                desiredEnabled = desired,
                account = account,
                generation = generation,
                installedVersion = installed,
            ),
        )
        true
    } catch (_: Throwable) {
        error = OfficialRuntimeError("persist_failed", "开关状态保存失败，原设置保持不变")
        emitLocked()
        false
    }

    private fun addWaiterLocked(
        desired: Boolean,
        account: String,
        closeMode: OfficialCloseMode,
        callback: (ServiceReceipt) -> Unit,
    ): Waiter {
        val waiter = Waiter(
            seq = nextWaiterSeq++,
            desired = desired,
            account = account,
            closeMode = closeMode,
            callback = callback,
        )
        waiters.add(waiter)
        return waiter
    }

    private fun invokeCallback(callback: (ServiceReceipt) -> Unit, receipt: ServiceReceipt) {
        runCatching { callback(receipt) }
    }

    private fun assignEnableWaitersLocked(gen: Int, account: String) {
        for (waiter in waiters) {
            if (!waiter.done && waiter.desired && waiter.account == account && waiter.generation == null) {
                waiter.generation = gen
            }
        }
    }

    private fun fulfillRunningWaitersLocked(gen: Int, account: String) {
        for (waiter in waiters) {
            if (!waiter.done && waiter.desired && waiter.generation == gen && waiter.account == account) {
                waiter.done = true
                invokeCallback(waiter.callback, ServiceReceipt(gen, true))
            }
        }
        waiters.removeAll { it.done }
    }

    /** Pending enable waiters that cannot run any more (failure, revoke, supersede). */
    private fun fulfillRevokedWaitersLocked(gen: Int) {
        for (waiter in waiters) {
            if (!waiter.done && waiter.desired && waiter.generation == gen) {
                waiter.done = true
                invokeCallback(waiter.callback, ServiceReceipt(gen, false))
            }
        }
        waiters.removeAll { it.done }
    }

    /**
     * Cancels pending enable waiters that can no longer run: every pending
     * enable when the user disables/revokes, or those for other accounts when
     * the enable intent moves to a new account. Each gets `enabled=false` with
     * its assigned generation (or the current one when none was allocated yet).
     */
    private fun fulfillPendingEnableWaitersLocked(
        generationForUnassigned: Int? = null,
        exceptAccount: String? = null,
    ) {
        val fallback = generationForUnassigned ?: activeGeneration ?: generation
        for (waiter in waiters) {
            if (!waiter.done && waiter.desired && (exceptAccount == null || waiter.account != exceptAccount)) {
                waiter.done = true
                invokeCallback(waiter.callback, ServiceReceipt(waiter.generation ?: fallback, false))
            }
        }
        waiters.removeAll { it.done }
    }

    private fun fulfillOffWaitersLocked(gen: Int) {
        for (waiter in waiters) {
            if (!waiter.done && !waiter.desired) {
                waiter.done = true
                invokeCallback(waiter.callback, ServiceReceipt(gen, false))
            }
        }
        waiters.removeAll { it.done }
    }

    private fun fulfillTimedOutWaitersLocked(gen: Int) {
        for (waiter in waiters) {
            if (!waiter.done && !waiter.desired) {
                waiter.done = true
                invokeCallback(waiter.callback, ServiceReceipt(gen, true))
            }
        }
        waiters.removeAll { it.done }
    }

    private fun hasPendingEnableWaiterLocked(): Boolean = waiters.any { it.desired && !it.done }

    /**
     * A runtime counts as active until verified exit: running, or stopping with
     * resources not yet all released. Installing/starting is not yet enabled;
     * failed/interrupted/off is not active.
     */
    private fun isRuntimeActiveLocked(): Boolean =
        phase == OfficialPhase.RUNNING || phase == OfficialPhase.STOPPING

    private fun currentReceiptLocked(): ServiceReceipt = ServiceReceipt(generation, isRuntimeActiveLocked())

    private fun buildStatusLocked(): OfficialRuntimeStatus = OfficialRuntimeStatus(
        phase = phase,
        desiredEnabled = desiredEnabled,
        account = desiredAccount,
        generation = generation,
        activeGeneration = activeGeneration,
        installedVersion = installedVersion,
        baseUrl = baseUrl,
        launchToken = launchToken,
        pageOpen = pageOpen,
        pageTarget = pageTarget,
        error = error,
        exitEvidence = exitEvidence,
        stopTimedOut = stopTimedOut,
        installProgress = installProgress ?: lastSnapshot.installProgress,
        runningTasks = lastSnapshot.runningTasks,
        pendingApprovals = lastSnapshot.pendingApprovals,
        pendingApprovalRefs = lastSnapshot.pendingApprovalRefs,
        queuedTasks = lastSnapshot.queuedTasks,
        updatedAtMs = scheduler.nowMs(),
        standaloneHomeCapability = runCatching { driver.standaloneHomeCapability() }
            .getOrDefault(OfficialStandaloneHomeCapability()),
    )

    private fun emitLocked() {
        val fresh = buildStatusLocked()
        val previous = latestStatus
        // updatedAtMs alone is not a state change: polling/status refreshes stay quiet.
        if (fresh.copy(updatedAtMs = previous.updatedAtMs) == previous) return
        latestStatus = fresh
        runCatching { onStatus(fresh) }
    }

    private fun cancelStopTimersLocked() {
        stopDeadlineEpoch++
        stopDeadlineTimer?.cancel()
        stopDeadlineTimer = null
        stopPollTimer?.cancel()
        stopPollTimer = null
    }

    private fun armStopDeadlineLocked(gen: Int) {
        stopDeadlineTimer?.cancel()
        // Epoch guards against a deadline runnable that fired just before a retry:
        // its posted block must not mark the freshly retried stop as timed out.
        val epoch = ++stopDeadlineEpoch
        stopDeadlineTimer = scheduler.schedule(config.stopTimeoutMs) {
            post { handleStopTimeoutLocked(gen, epoch) }
        }
    }

    private fun startPollingLocked(gen: Int, intervalMs: Long = config.stopPollIntervalMs) {
        stopPollTimer?.cancel()
        schedulePollLocked(gen, intervalMs)
    }

    private fun schedulePollLocked(gen: Int, intervalMs: Long = config.stopPollIntervalMs) {
        stopPollTimer = scheduler.schedule(intervalMs) {
            post { handleStopPollLocked(gen) }
        }
    }

    // ------------------------------------------------------------------ cold launch

    private fun launchReconcileLocked() {
        if (activeGeneration != null) return
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val account = desiredAccount
        if (desiredEnabled &&
            account != null &&
            snap.ready &&
            snap.serviceRunning &&
            snap.authenticated &&
            snap.activeGeneration == generation &&
            snap.activeAccount == account &&
            !snap.baseUrl.isNullOrBlank() &&
            !snap.launchToken.isNullOrBlank()
        ) {
            // Process was reclaimed while the foreground service kept the same
            // instance alive: adopt it and take launch info from the live instance.
            activeGeneration = generation
            activeAccount = account
            phase = OfficialPhase.RUNNING
            baseUrl = snap.baseUrl
            launchToken = snap.launchToken
            error = null
            exitEvidence = null
            stopTimedOut = false
            if (snap.pageAttached) {
                pageOpen = true
                pageGeneration = generation
            }
            emitLocked()
            return
        }
        reconcileLocked(allowAllocate = false)
    }

    // ------------------------------------------------------------------ intent entry points

    private fun handleSetEnabledLocked(
        desired: Boolean,
        rawAccount: String,
        mode: OfficialCloseMode,
        onDone: (ServiceReceipt) -> Unit,
    ) {
        val account = rawAccount.trim()
        if (account.isEmpty()) {
            onDone(currentReceiptLocked())
            return
        }
        if (!desired) {
            val alreadyTimedOut = phase == OfficialPhase.STOPPING && stopTimedOut
            if (!persistRecordLocked(desired = false, account = account)) {
                onDone(currentReceiptLocked())
                return
            }
            // Never downgrade an escalated stop (cancelTasks) with a later close mode.
            if (mode == OfficialCloseMode.CANCEL_TASKS || phase != OfficialPhase.STOPPING) {
                closeMode = mode
            }
            desiredEnabled = false
            desiredAccount = account
            // A close supersedes every pending enable (including ones waiting for
            // a previous stop): their intent can no longer run.
            fulfillPendingEnableWaitersLocked()
            addWaiterLocked(false, account, mode, onDone)
            // Intent changes during an in-flight stop must be visible immediately.
            emitLocked()
            if (alreadyTimedOut) {
                retryStopEngineLocked()
            } else {
                reconcileLocked(allowAllocate = true)
            }
            return
        }

        // Explicit enable after a failed/interrupted attempt starts a fresh
        // generation once the intent is durable.
        if (!persistRecordLocked(desired = true, account = account)) {
            onDone(currentReceiptLocked())
            return
        }
        val wasDead = phase == OfficialPhase.FAILED || phase == OfficialPhase.INTERRUPTED
        val sameIntent = desiredEnabled && desiredAccount == account && !wasDead
        // R3/G3a: switching to another account retires the previous account's
        // agent bindings and queues a serialized driver revoke so no in-flight
        // delivery can land after it. Re-enabling the same account keeps its
        // ledger so an idempotent/context-refresh rebind still works.
        val retiredAccounts = buildSet {
            desiredAccount?.let { if (it != account) add(it) }
            activeAccount?.let { if (it != account) add(it) }
            for (binding in agentBindings) if (binding.account != account) add(binding.account)
            for (pending in pendingAgentBindings) {
                if (!pending.settled && !pending.cancelled && pending.account != account) add(pending.account)
            }
        }
        desiredEnabled = true
        desiredAccount = account
        for (previous in retiredAccounts) {
            withdrawAgentBindingsLocked(previous, aiId = null)
        }
        if (wasDead) {
            clearSessionLocked()
            phase = OfficialPhase.OFF
        }
        // Enables that were queued for another account are superseded by this switch.
        fulfillPendingEnableWaitersLocked(exceptAccount = account)
        val waiter = addWaiterLocked(true, account, mode, onDone)
        val gen = activeGeneration
        if (sameIntent && gen != null && activeAccount == account &&
            (phase == OfficialPhase.INSTALLING || phase == OfficialPhase.STARTING || phase == OfficialPhase.RUNNING)
        ) {
            waiter.generation = gen
        }
        if (phase == OfficialPhase.STOPPING) {
            emitLocked()
            if (stopTimedOut) {
                // Rapid on after a timed-out stop: re-arm the stop so the new intent
                // can start a new generation once the previous one actually exited.
                retryStopEngineLocked()
            } else {
                // Re-evaluate the stop intent (e.g. switching account escalates it).
                reconcileLocked(allowAllocate = true)
            }
            return
        }
        reconcileLocked(allowAllocate = true)
    }

    private fun handleRetryStopLocked(onDone: (ServiceReceipt) -> Unit) {
        if (phase != OfficialPhase.STOPPING) {
            onDone(currentReceiptLocked())
            return
        }
        val gen = stoppingGeneration ?: generation
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = exitVerifier.evaluate(snap)
        exitEvidence = evidence
        if (stopRequestedFor == gen && stopCompleteLocked(snap, evidence)) {
            finishOffAfterStopLocked(gen)
            onDone(currentReceiptLocked())
            return
        }
        addWaiterLocked(false, desiredAccount ?: activeAccount ?: "", closeMode, onDone)
        retryStopEngineLocked()
    }

    private fun handleRevokeAccountLocked(account: String, onDone: (ServiceReceipt) -> Unit) {
        val target = account.trim()
        if (target.isEmpty()) {
            onDone(currentReceiptLocked())
            return
        }
        // R3/G3a: revoking an account always clears its agent bindings and asks
        // the driver to drop the derived credentials, even when this account
        // does not own the current runtime and even when the driver is
        // unavailable. This runs before any ownership/persist early return. The
        // ledger/high-water fence is cleared regardless of the driver result; a
        // driver failure is counted internally (`agentBindingDriverFailureCount`)
        // and never changes the G1 service receipt.
        withdrawAgentBindingsLocked(target, aiId = null)
        val ownsRuntime = activeAccount == target ||
            (desiredAccount == target && (isRuntimeActiveLocked() || desiredEnabled))
        if (!ownsRuntime) {
            onDone(currentReceiptLocked())
            return
        }
        if (!persistRecordLocked(desired = false, account = target)) {
            onDone(currentReceiptLocked())
            return
        }
        desiredEnabled = false
        desiredAccount = target
        closeMode = OfficialCloseMode.CANCEL_TASKS
        sealRequestedFor = target
        fulfillPendingEnableWaitersLocked()
        addWaiterLocked(false, target, OfficialCloseMode.CANCEL_TASKS, onDone)
        emitLocked()
        if (phase == OfficialPhase.STOPPING && stopTimedOut) {
            retryStopEngineLocked()
        } else {
            reconcileLocked(allowAllocate = true)
        }
    }

    // ------------------------------------------------------------------ agent bindings (R3/G3a)

    private fun invokeAgentBindingCallback(
        callback: (OfficialAgentBindingReceipt) -> Unit,
        receipt: OfficialAgentBindingReceipt,
    ) {
        runCatching { callback(receipt) }
    }

    /**
     * Receipt projection: echo the requested (trimmed) account, use the current
     * run generation, carry `bindingDigest` only on an accepted bind and a
     * known reason code only on a rejection. No material text ever enters it.
     */
    private fun agentBindingReceipt(
        accepted: Boolean,
        account: String,
        bindingDigest: String? = null,
        reason: String? = null,
    ): OfficialAgentBindingReceipt = OfficialAgentBindingReceipt(
        accepted = accepted,
        account = account,
        generation = activeGeneration ?: generation,
        bindingDigest = if (accepted) bindingDigest else null,
        reason = if (accepted) {
            null
        } else {
            OfficialAgentBindingReason.normalize(reason)
        },
    )

    /**
     * Generation fence shared by the arrival check, the pre-delivery check and
     * the late verdict.
     *
     * The client ledger's authGeneration is globally monotonic and never reused,
     * while core's canonical bindingDigest also covers runtime context
     * (runtimeGeneration, sessionId, conversationId, ...) that may legitimately
     * change without minting a new authGeneration (runtime restart, reconnect
     * with a real session id). Hence:
     *  - pending attempts (queued or in-flight) for the same AI also fence
     *    generations: only an exact duplicate of a pending attempt is allowed;
     *    an older generation is a replay; a newer one must still be fresh;
     *  - an active binding for the same AI (account + aiProfileId + aiAccountId)
     *    with the SAME authGeneration is deliverable when its digest matches
     *    (idempotent repeat) or when the authorization-relevant identity matches
     *    (same personaVersion/personaDigest: a runtime-context refresh);
     *  - same AI, older authGeneration than the active one -> replay;
     *  - same AI, newer authGeneration (or no active binding for that AI) is
     *    deliverable only when strictly above the global high-water mark, so a
     *    generation consumed by another AI (or revoked) can never be reused;
     *  - an active binding for another AI never blocks a fresh generation, and
     *    A's new generation does not retire B's active generation.
     */
    private fun isDeliverableGenerationLocked(
        account: String,
        aiProfileId: String,
        aiAccountId: String,
        authGeneration: Int,
        bindingDigest: String,
        personaVersion: Int,
        personaDigest: String,
        exclude: PendingAgentBinding? = null,
    ): Boolean {
        val sameAiPending = pendingAgentBindings.filter {
            it !== exclude &&
                !it.settled &&
                !it.cancelled &&
                it.account == account &&
                it.aiProfileId == aiProfileId &&
                it.aiAccountId == aiAccountId
        }
        val pendingSameGen = sameAiPending.firstOrNull {
            it.material.binding.authGeneration == authGeneration
        }
        if (pendingSameGen != null) {
            val pendingBinding = pendingSameGen.material.binding
            return pendingBinding.bindingDigest == bindingDigest &&
                pendingBinding.personaVersion == personaVersion &&
                pendingBinding.personaDigest == personaDigest
        }
        if (sameAiPending.any { it.material.binding.authGeneration > authGeneration }) {
            return false
        }
        val active = agentBindings.firstOrNull {
            it.sameBinding(account, aiProfileId, aiAccountId)
        }
        if (active != null) {
            if (authGeneration < active.authGeneration) return false
            if (authGeneration == active.authGeneration) {
                if (active.bindingDigest == bindingDigest) return true
                // Same authorization generation with a different canonical digest:
                // allow only a runtime-context refresh, never a persona/identity
                // change that should have minted a new generation.
                return active.personaVersion == personaVersion &&
                    active.personaDigest == personaDigest
            }
            // Newer authGeneration for the same AI: globally fresh only.
            val highWater = agentGenerationHighWater
            return highWater == null || authGeneration > highWater
        }
        val highWater = agentGenerationHighWater
        return highWater == null || authGeneration > highWater
    }

    private fun bumpAgentGenerationHighWaterLocked(authGeneration: Int) {
        val current = agentGenerationHighWater
        if (current == null || authGeneration > current) {
            agentGenerationHighWater = authGeneration
        }
    }

    private fun handleBindAgentMaterialLocked(
        material: OfficialAgentMaterial,
        onDone: (OfficialAgentBindingReceipt) -> Unit,
    ) {
        val account = material.account.trim()
        val binding = material.binding
        fun reject(reason: String) {
            invokeAgentBindingCallback(onDone, agentBindingReceipt(false, account, reason = reason))
        }

        // 1) Only a RUNNING instance can receive material.
        val liveGeneration = activeGeneration
        if (phase != OfficialPhase.RUNNING || liveGeneration == null) {
            reject(OfficialAgentBindingReason.ENGINE_NOT_RUNNING)
            return
        }
        // 2) The material must target the account the running instance belongs to.
        if (account.isEmpty() || account != activeAccount) {
            reject(OfficialAgentBindingReason.ACCOUNT_MISMATCH)
            return
        }
        // 3) Contract checks: schema/preset, owner, state, persona/prompt hash,
        //    canonical binding digest, time snapshot, ranges, memory.
        val rejection = agentMaterialRejection(material, account)
        if (rejection != null) {
            reject(rejection)
            return
        }
        // 4) Generation fence (see isDeliverableGenerationLocked).
        val aiProfileId = binding.aiProfileId.trim()
        val aiAccountId = binding.aiAccountId.trim()
        if (!isDeliverableGenerationLocked(
                account,
                aiProfileId,
                aiAccountId,
                binding.authGeneration,
                binding.bindingDigest,
                binding.personaVersion,
                binding.personaDigest,
            )
        ) {
            reject(OfficialAgentBindingReason.STALE_GENERATION)
            return
        }
        // 5) Queue the delivery on the account's serial driver lane. The lane
        //    keeps the driver's final state equal to the latest accepted binding
        //    or "revoked": a newer bind waits for the in-flight one, and a
        //    superseding/cancelled in-flight delivery is cleaned up before the
        //    next op runs.
        val attempt = PendingAgentBinding(
            seq = nextAgentBindingSeq++,
            material = material,
            account = account,
            aiProfileId = aiProfileId,
            aiAccountId = aiAccountId,
            runtimeGeneration = liveGeneration,
            onDone = onDone,
        )
        pendingAgentBindings.add(attempt)
        val lane = agentLaneLocked(account)
        lane.queue.addLast(AgentBindOp(attempt))
        drainAgentLaneLocked(lane)
    }

    private fun finishAgentBindingLocked(
        lane: AgentDriverLane,
        attempt: PendingAgentBinding,
        outcome: OfficialAgentBindingOutcome,
    ) {
        if (attempt.settled) return
        attempt.settled = true
        pendingAgentBindings.remove(attempt)
        if (lane.inFlight === attempt) lane.inFlight = null
        val binding = attempt.material.binding
        val account = attempt.account
        val aiProfileId = attempt.aiProfileId
        val aiAccountId = attempt.aiAccountId
        fun reject(reason: String) {
            invokeAgentBindingCallback(
                attempt.onDone,
                agentBindingReceipt(false, account, reason = reason),
            )
        }

        // A revoke op queued behind this delivery clears the driver after this
        // finish returns; a superseded/stopped delivery without a queued revoke
        // must be cleaned up directly so the driver never keeps old material.
        val pendingRevoke = lane.queue.any { op ->
            op is AgentRevokeOp && op.matches(account, aiProfileId, aiAccountId)
        }
        val liveGeneration = activeGeneration
        val accepted = outcome.accepted
        var driverNeedsCleanup = false
        var reason: String? = null
        var commit = false
        when {
            attempt.cancelled -> {
                // A revoke/account cascade happened while the driver was settling:
                // the late acceptance must not resurrect the binding.
                reason = OfficialAgentBindingReason.STALE_GENERATION
                driverNeedsCleanup = accepted && !pendingRevoke
            }
            phase != OfficialPhase.RUNNING || liveGeneration == null -> {
                reason = OfficialAgentBindingReason.ENGINE_NOT_RUNNING
                driverNeedsCleanup = accepted
            }
            liveGeneration != attempt.runtimeGeneration -> {
                // The runtime restarted while the delivery was in flight; the
                // driver may just have applied material for a dead run.
                reason = OfficialAgentBindingReason.STALE_GENERATION
                driverNeedsCleanup = accepted
            }
            account != activeAccount -> {
                reason = OfficialAgentBindingReason.ACCOUNT_MISMATCH
                driverNeedsCleanup = accepted
            }
            hasNewerQueuedBindLocked(lane, attempt) -> {
                // A newer generation was queued while this one was in flight:
                // clear what the driver just applied, then let the lane deliver
                // the newer binding (its final state).
                reason = OfficialAgentBindingReason.STALE_GENERATION
                driverNeedsCleanup = accepted
            }
            accepted &&
                outcome.bindingDigest != null &&
                outcome.bindingDigest != binding.bindingDigest -> {
                // A driver acknowledgement echoing a different digest is not
                // trusted: treat it as a driver failure and clear its material.
                reason = OfficialAgentBindingReason.RUNTIME_UNAVAILABLE
                driverNeedsCleanup = true
            }
            !accepted -> {
                reason = outcome.reason ?: OfficialAgentBindingReason.RUNTIME_UNAVAILABLE
            }
            !isDeliverableGenerationLocked(
                account,
                aiProfileId,
                aiAccountId,
                binding.authGeneration,
                binding.bindingDigest,
                binding.personaVersion,
                binding.personaDigest,
                exclude = attempt,
            ) -> {
                reason = OfficialAgentBindingReason.STALE_GENERATION
                driverNeedsCleanup = accepted
            }
            else -> commit = true
        }

        if (driverNeedsCleanup) {
            // Best effort: the receipt below is already a rejection; a failed
            // cleanup is counted and never echoes the driver's exception text.
            val failed = runCatching { driver.revokeAgentBinding(account, aiProfileId) }.isFailure
            if (failed) agentBindingDriverFailures++
        }
        if (commit) {
            // Accepted: supersede every other active binding for the same AI (a
            // changed profile id, a newer generation or a runtime-context
            // refresh replaces the old record).
            agentBindings.removeAll {
                it.account == account &&
                    (it.aiAccountId == aiAccountId || it.aiProfileId == aiProfileId)
            }
            agentBindings.add(
                AgentBindingRecord(
                    account = account,
                    aiProfileId = aiProfileId,
                    aiAccountId = aiAccountId,
                    authGeneration = binding.authGeneration,
                    bindingDigest = binding.bindingDigest,
                    personaVersion = binding.personaVersion,
                    personaDigest = binding.personaDigest,
                    runtimeGeneration = liveGeneration ?: attempt.runtimeGeneration,
                ),
            )
            bumpAgentGenerationHighWaterLocked(binding.authGeneration)
            invokeAgentBindingCallback(
                attempt.onDone,
                agentBindingReceipt(true, account, bindingDigest = binding.bindingDigest),
            )
        } else {
            reject(reason ?: OfficialAgentBindingReason.RUNTIME_UNAVAILABLE)
        }
        drainAgentLaneLocked(lane)
    }

    private fun agentLaneLocked(account: String): AgentDriverLane =
        agentDriverLanes.getOrPut(account) { AgentDriverLane(account) }

    private fun AgentRevokeOp.matches(account: String, aiProfileId: String, aiAccountId: String): Boolean =
        this.account == account &&
            (aiId == null || aiId == aiProfileId || aiId == aiAccountId)

    /** Any still-queued bind for the same AI with a newer authGeneration? */
    private fun hasNewerQueuedBindLocked(lane: AgentDriverLane, attempt: PendingAgentBinding): Boolean =
        lane.queue.any { op ->
            op is AgentBindOp &&
                op.attempt !== attempt &&
                !op.attempt.cancelled &&
                op.attempt.account == attempt.account &&
                op.attempt.aiProfileId == attempt.aiProfileId &&
                op.attempt.aiAccountId == attempt.aiAccountId &&
                op.attempt.material.binding.authGeneration > attempt.material.binding.authGeneration
        }

    /**
     * Withdraws agent material for [account] (only [aiId]'s when not null):
     * clears the in-memory ledger, the high-water fence and pending deliveries
     * immediately, then queues the driver revoke on the account's serial lane
     * so it can never be overtaken by an older in-flight bind. The receipt
     * follows the driver result: `accepted=true` only when the driver was
     * reached without throwing, otherwise `accepted=false, runtime_unavailable`
     * (the default no-op `UnavailableOfficialRuntimeDriver` counts as success).
     */
    private fun withdrawAgentBindingsLocked(
        account: String,
        aiId: String?,
        onDone: (OfficialAgentBindingReceipt) -> Unit = {},
    ) {
        clearAgentBindingsForAccountLocked(account, aiId)
        val lane = agentLaneLocked(account)
        lane.queue.addLast(AgentRevokeOp(account = account, aiId = aiId, onDone = onDone))
        drainAgentLaneLocked(lane)
    }

    /**
     * Clears the in-memory ledger for [account] (only [aiId]'s bindings when
     * not null) and cancels matching pending deliveries. Cleared generations can
     * never be bound again: they stay below the high-water mark. The driver
     * call is NOT made here; [withdrawAgentBindingsLocked] queues it on the
     * serial lane so an in-flight bind can never be applied after the revoke.
     */
    private fun clearAgentBindingsForAccountLocked(account: String, aiId: String?) {
        val removed = agentBindings.filter { it.account == account && it.matchesAi(aiId) }
        if (removed.isNotEmpty()) {
            agentBindings.removeAll(removed)
            for (record in removed) {
                bumpAgentGenerationHighWaterLocked(record.authGeneration)
                revokedAgentAuthGenerations.add(record.authGeneration)
            }
        }
        for (pending in pendingAgentBindings) {
            if (pending.settled || pending.cancelled) continue
            if (pending.account == account && pending.matchesAi(aiId)) {
                pending.cancelled = true
                bumpAgentGenerationHighWaterLocked(pending.material.binding.authGeneration)
                revokedAgentAuthGenerations.add(pending.material.binding.authGeneration)
            }
        }
        // Every revoke — including a targeted revoke with no in-memory binding
        // record — invalidates in-flight session callbacks and requires a fresh
        // accepted binding before any further session operation for the account.
        sessionRevokedAccounts.add(account)
        sessionFenceEpoch++
    }

    /**
     * Serial driver lane pump. Runs ops in FIFO order; at most one bind is
     * awaiting its driver callback at a time. Bind ops that were cancelled,
     * superseded before delivery, or no longer valid never reach the driver.
     * Revoke ops call the driver synchronously and settle accepted=false with
     * `runtime_unavailable` when the driver throws.
     */
    private fun drainAgentLaneLocked(lane: AgentDriverLane) {
        while (true) {
            if (lane.inFlight != null) return
            val op = lane.queue.firstOrNull() ?: return
            when (op) {
                is AgentBindOp -> {
                    val attempt = op.attempt
                    val account = attempt.account
                    val binding = attempt.material.binding
                    val aiProfileId = attempt.aiProfileId
                    val aiAccountId = attempt.aiAccountId
                    fun reject(reason: String) {
                        lane.queue.removeFirst()
                        attempt.settled = true
                        pendingAgentBindings.remove(attempt)
                        invokeAgentBindingCallback(
                            attempt.onDone,
                            agentBindingReceipt(false, account, reason = reason),
                        )
                    }
                    if (attempt.cancelled) {
                        reject(OfficialAgentBindingReason.STALE_GENERATION)
                        continue
                    }
                    if (attempt.settled) {
                        lane.queue.removeFirst()
                        continue
                    }
                    if (hasNewerQueuedBindLocked(lane, attempt)) {
                        // Superseded before the driver ever saw it: never deliver.
                        reject(OfficialAgentBindingReason.STALE_GENERATION)
                        continue
                    }
                    val liveGeneration = activeGeneration
                    if (phase != OfficialPhase.RUNNING || liveGeneration == null) {
                        reject(OfficialAgentBindingReason.ENGINE_NOT_RUNNING)
                        continue
                    }
                    if (attempt.runtimeGeneration != liveGeneration) {
                        reject(OfficialAgentBindingReason.STALE_GENERATION)
                        continue
                    }
                    if (account != activeAccount) {
                        reject(OfficialAgentBindingReason.ACCOUNT_MISMATCH)
                        continue
                    }
                    if (!isDeliverableGenerationLocked(
                            account,
                            aiProfileId,
                            aiAccountId,
                            binding.authGeneration,
                            binding.bindingDigest,
                            binding.personaVersion,
                            binding.personaDigest,
                            exclude = attempt,
                        )
                    ) {
                        reject(OfficialAgentBindingReason.STALE_GENERATION)
                        continue
                    }
                    lane.queue.removeFirst()
                    lane.inFlight = attempt
                    val delivered = runCatching {
                        driver.bindAgentMaterial(attempt.material) { outcome ->
                            post { finishAgentBindingLocked(lane, attempt, outcome) }
                        }
                    }
                    if (delivered.isFailure) {
                        // A throwing driver must not leak its message and must not
                        // leave the attempt pending or the lane blocked.
                        if (!attempt.settled) {
                            attempt.settled = true
                            pendingAgentBindings.remove(attempt)
                            lane.inFlight = null
                            agentBindingDriverFailures++
                            invokeAgentBindingCallback(
                                attempt.onDone,
                                agentBindingReceipt(
                                    false,
                                    account,
                                    reason = OfficialAgentBindingReason.RUNTIME_UNAVAILABLE,
                                ),
                            )
                        }
                        continue
                    }
                    return
                }
                is AgentRevokeOp -> {
                    lane.queue.removeFirst()
                    val failed = runCatching { driver.revokeAgentBinding(op.account, op.aiId) }.isFailure
                    if (failed) agentBindingDriverFailures++
                    invokeAgentBindingCallback(
                        op.onDone,
                        if (failed) {
                            agentBindingReceipt(
                                false,
                                op.account,
                                reason = OfficialAgentBindingReason.RUNTIME_UNAVAILABLE,
                            )
                        } else {
                            agentBindingReceipt(true, op.account)
                        },
                    )
                    continue
                }
            }
        }
    }

    /** R3/G3a diagnostic hook: driver revoke/bind exceptions swallowed so far. */
    internal fun agentBindingDriverFailureCount(): Int = agentBindingDriverFailures

    // ------------------------------------------------------------------ reconciliation

    private fun reconcileLocked(allowAllocate: Boolean) {
        val snap = safeInspectLocked()
        lastSnapshot = snap
        if (phase == OfficialPhase.STOPPING) {
            // A newer intent can escalate an in-flight stop (e.g. revoke/switch),
            // without ever downgrading an already escalated cancelTasks/reason.
            syncStopIntentLocked(issue = true)
            return
        }

        val gen = activeGeneration
        if (gen == null) {
            if (phase == OfficialPhase.FAILED || phase == OfficialPhase.INTERRUPTED) {
                if (desiredEnabled) {
                    if (!hasPendingEnableWaiterLocked()) return
                } else {
                    phase = OfficialPhase.OFF
                    error = null
                }
            }
            if (hasResidue(snap)) {
                beginCleanupLocked(snap)
                return
            }
            if (desiredEnabled && desiredAccount != null) {
                if (allowAllocate || hasPendingEnableWaiterLocked()) {
                    allocateAndStartLocked()
                } else {
                    phase = OfficialPhase.INTERRUPTED
                    error = interruptedError()
                    activeAccount = null
                    baseUrl = null
                    launchToken = null
                    pageOpen = false
                    pageTarget = null
                    pageGeneration = null
                    exitEvidence = null
                    stopTimedOut = false
                    emitLocked()
                }
                return
            }
            settleCleanOffLocked()
            return
        }

        val account = activeAccount
        val revoked = !desiredEnabled || account == null || desiredAccount != account
        when (phase) {
            OfficialPhase.INSTALLING -> if (revoked) beginInstallCancelLocked(gen)
            OfficialPhase.STARTING, OfficialPhase.RUNNING -> {
                if (revoked) {
                    beginStopLocked(gen)
                } else if (phase == OfficialPhase.RUNNING) {
                    assignEnableWaitersLocked(gen, account)
                    fulfillRunningWaitersLocked(gen, account)
                }
            }
            else -> Unit
        }
    }

    private fun hasResidue(snap: OfficialRuntimeSnapshot): Boolean =
        snap.installing ||
            snap.serviceRunning ||
            snap.processAlive ||
            snap.listenerOpen ||
            snap.launchGrantValid ||
            snap.notificationVisible ||
            snap.pageAttached ||
            snap.runningSubtasks > 0 ||
            snap.activeGeneration != null ||
            snap.ready

    private fun interruptedError(): OfficialRuntimeError = OfficialRuntimeError(
        "interrupted",
        "上次运行已停止；重新开启会使用新的运行代次",
    )

    private fun allocateAndStartLocked() {
        val account = desiredAccount ?: run {
            settleCleanOffLocked()
            return
        }
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val nextGen = generation + 1
        val adoptedVersion = snap.runtimeVersion?.trim()?.takeIf { it.isNotEmpty() } ?: installedVersion
        if (!persistRecordLocked(desired = true, account = account, generation = nextGen, installed = adoptedVersion)) {
            phase = OfficialPhase.FAILED
            clearSessionLocked()
            phase = OfficialPhase.FAILED
            fulfillUnassignedEnableWaitersLocked(account)
            emitLocked()
            return
        }
        generation = nextGen
        desiredEnabled = true
        desiredAccount = account
        installedVersion = adoptedVersion
        activeGeneration = nextGen
        activeAccount = account
        revokedGeneration = null
        admissionBlockedFor = null
        stopRequestedFor = null
        pendingStopReason = null
        sealRequestedFor = null
        stopTimedOut = false
        error = null
        exitEvidence = null
        installProgress = null
        pageOpen = false
        pageTarget = null
        pageGeneration = null
        assignEnableWaitersLocked(nextGen, account)

        if (adoptedVersion != null) {
            phase = OfficialPhase.STARTING
            startingGeneration = nextGen
            installingGeneration = null
            emitLocked()
            startDriverLocked(nextGen, account, adoptedVersion)
        } else {
            beginInstallLocked(nextGen)
        }
    }

    private fun beginInstallLocked(gen: Int) {
        installAttemptedFor = gen
        phase = OfficialPhase.INSTALLING
        installingGeneration = gen
        startingGeneration = null
        installProgress = null
        error = null
        emitLocked()
        runCatching {
            driver.install(gen) { outcome ->
                post { handleInstallDoneLocked(gen, outcome) }
            }
        }.onFailure {
            post {
                handleInstallDoneLocked(
                    gen,
                    OfficialInstallOutcome(
                        ok = false,
                        error = OfficialRuntimeError("install_failed", "无法开始安装本机运行环境"),
                    ),
                )
            }
        }
    }

    private fun startDriverLocked(gen: Int, account: String, runtimeVersion: String) {
        // A missing runtime can lead to a second start within this generation.
        // Never accept a late callback from the first attempt as its replacement.
        val settled = java.util.concurrent.atomic.AtomicBoolean(false)
        val onFailed: (OfficialRuntimeError) -> Unit = { failure ->
            if (settled.compareAndSet(false, true)) post { handleStartFailedLocked(gen, failure) }
        }
        runCatching {
            driver.start(
                gen,
                account,
                runtimeVersion,
                onReady = { info ->
                    if (settled.compareAndSet(false, true)) post { handleReadyLocked(gen, info) }
                },
                onFailed = onFailed,
            )
        }.onFailure {
            onFailed(OfficialRuntimeError("start_failed", "无法提交本机引擎启动请求"))
        }
    }

    // ------------------------------------------------------------------ driver events

    private fun handleInstallDoneLocked(gen: Int, outcome: OfficialInstallOutcome) {
        if (installingGeneration != gen) {
            // The safe boundary may already have been observed by polling. If the
            // callback carries a verified version the snapshot did not, adopt it
            // now; never start the engine and never change the user's intent.
            if (boundaryInstallGeneration == gen) {
                boundaryInstallGeneration = null
                if (outcome.ok && !outcome.runtimeVersion.isNullOrBlank()) {
                    val version = outcome.runtimeVersion.trim()
                    if (version != installedVersion &&
                        persistRecordLocked(
                            desired = desiredEnabled,
                            account = desiredAccount,
                            generation = generation,
                            installed = version,
                        )
                    ) {
                        installedVersion = version
                        emitLocked()
                    }
                }
            }
            return
        }
        boundaryInstallGeneration = null
        installingGeneration = null
        val revoked = revokedGeneration == gen ||
            phase == OfficialPhase.STOPPING ||
            !desiredEnabled ||
            desiredAccount != activeAccount

        if (outcome.ok && !outcome.runtimeVersion.isNullOrBlank()) {
            val version = outcome.runtimeVersion.trim()
            if (!persistRecordLocked(
                    desired = desiredEnabled,
                    account = desiredAccount,
                    generation = generation,
                    installed = version,
                )
            ) {
                if (revoked) {
                    beginCleanupAfterInstallCancelLocked(gen)
                } else {
                    failAndCleanupSessionLocked(gen, OfficialRuntimeError("persist_failed", "运行环境版本保存失败"))
                }
                return
            }
            installedVersion = version
            installProgress = null
            if (revoked) {
                // Close/switch arrived during install: safe boundary reached; never start.
                beginCleanupAfterInstallCancelLocked(gen)
                return
            }
            val account = activeAccount
            if (account == null) {
                beginCleanupAfterInstallCancelLocked(gen)
                return
            }
            phase = OfficialPhase.STARTING
            startingGeneration = gen
            error = null
            emitLocked()
            startDriverLocked(gen, account, version)
            return
        }

        val failure = outcome.error ?: OfficialRuntimeError("install_failed", "运行环境安装失败")
        installProgress = null
        if (revoked) {
            // Install failed while closing/switching: settle cleanly, no start.
            beginCleanupAfterInstallCancelLocked(gen)
        } else {
            failAndCleanupSessionLocked(gen, failure)
        }
    }

    private fun handleReadyLocked(gen: Int, info: OfficialReadyInfo) {
        if (activeGeneration != gen || startingGeneration != gen || phase != OfficialPhase.STARTING) return
        if (!info.serviceAvailable) {
            handleStartFailedLocked(gen, OfficialRuntimeError("service_unavailable", "引擎服务不可用，请重试"))
            return
        }
        if (!info.authenticated) {
            handleStartFailedLocked(gen, OfficialRuntimeError("auth_failed", "本机启动认证失败，请重试"))
            return
        }
        if (info.baseUrl.isBlank() || info.launchToken.isBlank()) {
            handleStartFailedLocked(gen, OfficialRuntimeError("start_failed", "引擎未返回有效启动信息"))
            return
        }
        val account = activeAccount ?: return
        startingGeneration = null
        phase = OfficialPhase.RUNNING
        baseUrl = info.baseUrl
        launchToken = info.launchToken
        error = null
        exitEvidence = null
        stopTimedOut = false
        assignEnableWaitersLocked(gen, account)
        emitLocked()
        fulfillRunningWaitersLocked(gen, account)
    }

    private fun handleStartFailedLocked(gen: Int, failure: OfficialRuntimeError) {
        if (activeGeneration != gen || startingGeneration != gen || phase != OfficialPhase.STARTING) return
        startingGeneration = null
        if (!desiredEnabled || desiredAccount != activeAccount) {
            // The close/switch path owns cleanup for this generation.
            return
        }
        if (failure.code == "runtime_not_installed" && installAttemptedFor != gen && revokedGeneration != gen) {
            // A preference can outlive the private runtime directory. Only retry
            // from an observed clean boundary, never from a cached inspection.
            val snap = runCatching { driver.inspect() }.getOrNull()
            if (snap != null && !hasResidue(snap)) {
                lastSnapshot = snap
                if (!persistRecordLocked(installed = null)) {
                    failAndCleanupSessionLocked(gen, OfficialRuntimeError("persist_failed", "无法更新本机运行环境版本记录"))
                    return
                }
                installedVersion = null
                beginInstallLocked(gen)
                return
            }
        }
        failAndCleanupSessionLocked(gen, failure)
    }

    /**
     * A failed install/start must never leave a half-started instance accepting
     * tasks: block admission and revoke the pending start first, then stop and
     * verify any remaining native resources before reporting FAILED.
     */
    private fun failAndCleanupSessionLocked(gen: Int, failure: OfficialRuntimeError) {
        revokedGeneration = gen
        fulfillRevokedWaitersLocked(gen)
        if (admissionBlockedFor != gen) {
            admissionBlockedFor = gen
            runCatching { driver.blockAdmission(gen) }
        }
        runCatching { driver.cancelPendingStart(gen) }
        runCatching { driver.releasePage(gen) }
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = exitVerifier.evaluate(snap)
        if (stopCompleteLocked(snap, evidence)) {
            failSessionLocked(gen, failure)
            return
        }
        // Half-started native resources remain: stop and verify actual exit first.
        beginFailureCleanupLocked(gen, failure, evidence)
    }

    private fun beginFailureCleanupLocked(gen: Int, failure: OfficialRuntimeError, evidence: OfficialExitEvidence) {
        phase = OfficialPhase.STOPPING
        stoppingGeneration = gen
        stopRequestedFor = gen
        pendingStopReason = OfficialStopReason.FAILURE
        closeMode = OfficialCloseMode.CANCEL_TASKS
        stopTimedOut = false
        error = failure
        exitEvidence = evidence
        installingGeneration = null
        startingGeneration = null
        baseUrl = null
        launchToken = null
        pageOpen = false
        pageTarget = null
        pageGeneration = null
        revokedGeneration = gen
        pendingFailure = failure
        runCatching {
            driver.requestStop(
                OfficialStopRequest(
                    generation = gen,
                    cancelTasks = true,
                    reason = OfficialStopReason.FAILURE,
                ),
            )
        }
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val next = exitVerifier.evaluate(snap)
        exitEvidence = next
        if (stopCompleteLocked(snap, next)) {
            finishOffAfterStopLocked(gen)
            return
        }
        armStopDeadlineLocked(gen)
        startPollingLocked(gen)
        emitLocked()
    }

    private fun failSessionLocked(gen: Int, failure: OfficialRuntimeError) {
        clearSessionLocked()
        phase = OfficialPhase.FAILED
        error = failure
        revokedGeneration = gen
        fulfillRevokedWaitersLocked(gen)
        emitLocked()
    }

    private fun clearSessionLocked() {
        cancelStopTimersLocked()
        activeGeneration = null
        activeAccount = null
        installingGeneration = null
        startingGeneration = null
        stoppingGeneration = null
        stopRequestedFor = null
        admissionBlockedFor = null
        baseUrl = null
        launchToken = null
        pageOpen = false
        pageTarget = null
        pageGeneration = null
        exitEvidence = null
        pendingFailure = null
        stopTimedOut = false
        pendingStopReason = null
        sealRequestedFor = null
        installProgress = null
    }

    // ------------------------------------------------------------------ stop / exit verification

    private fun intentCancelTasksLocked(): Boolean =
        closeMode == OfficialCloseMode.CANCEL_TASKS ||
            (activeAccount != null && sealRequestedFor == activeAccount) ||
            (activeAccount != null && desiredAccount != null && desiredAccount != activeAccount)

    private fun effectiveCloseModeLocked(): OfficialCloseMode =
        if (intentCancelTasksLocked()) OfficialCloseMode.CANCEL_TASKS else closeMode

    private fun intentStopReasonLocked(): OfficialStopReason = when {
        activeAccount != null && sealRequestedFor == activeAccount -> OfficialStopReason.REVOKE
        activeAccount != null && desiredAccount != null && desiredAccount != activeAccount -> OfficialStopReason.SWITCH_ACCOUNT
        !desiredEnabled -> OfficialStopReason.CLOSE
        else -> pendingStopReason ?: OfficialStopReason.CLOSE
    }

    private fun effectiveStopReasonLocked(): OfficialStopReason = intentStopReasonLocked()

    /** Settled only when the install boundary is behind us and every exit resource is released. */
    private fun stopCompleteLocked(snap: OfficialRuntimeSnapshot, evidence: OfficialExitEvidence): Boolean =
        !snap.installing && evidence.complete

    private fun currentStopRequestLocked(gen: Int): OfficialStopRequest = OfficialStopRequest(
        generation = gen,
        cancelTasks = closeMode == OfficialCloseMode.CANCEL_TASKS,
        reason = pendingStopReason ?: OfficialStopReason.CLOSE,
    )

    /**
     * A newer intent can escalate a stop that is already in flight: an account
     * switch or revocation upgrades save-progress to cancelTasks and/or raises
     * the reason. It never downgrades. While the install boundary is pending it
     * only updates the flags used when the cleanup stop is issued.
     */
    private fun syncStopIntentLocked(issue: Boolean) {
        val gen = stoppingGeneration ?: return
        val wasCancel = closeMode == OfficialCloseMode.CANCEL_TASKS
        val wasReason = pendingStopReason
        if (intentCancelTasksLocked()) closeMode = OfficialCloseMode.CANCEL_TASKS
        pendingStopReason = higherStopReason(pendingStopReason, intentStopReasonLocked())
        val escalated = (!wasCancel && closeMode == OfficialCloseMode.CANCEL_TASKS) ||
            (wasReason != pendingStopReason)
        if (issue && escalated && stopRequestedFor == gen) {
            runCatching { driver.requestStop(currentStopRequestLocked(gen)) }
        }
    }

    /**
     * A driver may finish/abort the install without invoking the onDone callback.
     * Poll/notify/retry observes installing=false: the safe boundary is reached,
     * adopt any verified runtime version, then issue the cleanup stop (never start).
     */
    private fun handleInstallBoundaryLocked(gen: Int, snap: OfficialRuntimeSnapshot): Boolean {
        if (stopRequestedFor == gen) return false
        if (snap.installing) return false
        installingGeneration = null
        boundaryInstallGeneration = gen
        val version = snap.runtimeVersion?.trim()?.takeIf { it.isNotEmpty() }
        if (version != null && version != installedVersion &&
            persistRecordLocked(
                desired = desiredEnabled,
                account = desiredAccount,
                generation = generation,
                installed = version,
            )
        ) {
            installedVersion = version
        }
        installProgress = null
        revokedGeneration = gen
        beginCleanupAfterInstallCancelLocked(gen)
        return true
    }

    /** Close/switch while the runtime is installing: revoke the start intent now, stop at the safe boundary. */
    private fun beginInstallCancelLocked(gen: Int) {
        if (phase == OfficialPhase.STOPPING && stoppingGeneration == gen) return
        val mode = effectiveCloseModeLocked()
        val reason = effectiveStopReasonLocked()
        phase = OfficialPhase.STOPPING
        stoppingGeneration = gen
        stopRequestedFor = null
        pendingStopReason = reason
        closeMode = mode
        stopTimedOut = false
        error = null
        pendingFailure = null
        exitEvidence = null
        installingGeneration = gen
        baseUrl = null
        launchToken = null
        pageOpen = false
        pageTarget = null
        pageGeneration = null
        revokedGeneration = gen
        if (admissionBlockedFor != gen) {
            admissionBlockedFor = gen
            runCatching { driver.blockAdmission(gen) }
        }
        runCatching { driver.cancelPendingStart(gen) }
        runCatching { driver.releasePage(gen) }
        fulfillRevokedWaitersLocked(gen)
        armStopDeadlineLocked(gen)
        // The safe boundary is observable even without an install onDone callback:
        // poll inspect() until the driver reports installing=false.
        startPollingLocked(gen)
        emitLocked()
    }

    /**
     * Install finished after close/switch revoked it. At this safe boundary the
     * coordinator sends the cleanup stop and never calls start.
     */
    private fun beginCleanupAfterInstallCancelLocked(gen: Int) {
        if (phase != OfficialPhase.STOPPING || stoppingGeneration != gen) {
            phase = OfficialPhase.STOPPING
            stoppingGeneration = gen
            revokedGeneration = gen
            closeMode = effectiveCloseModeLocked()
            pendingStopReason = effectiveStopReasonLocked()
            baseUrl = null
            launchToken = null
            pageOpen = false
            pageTarget = null
            pageGeneration = null
        }
        installingGeneration = null
        runCatching { driver.cancelPendingStart(gen) }
        runCatching { driver.releasePage(gen) }
        if (stopRequestedFor != gen) {
            runCatching { driver.blockAdmission(gen) }
            runCatching {
                driver.requestStop(
                    OfficialStopRequest(
                        generation = gen,
                        cancelTasks = closeMode == OfficialCloseMode.CANCEL_TASKS,
                        reason = pendingStopReason ?: OfficialStopReason.CLOSE,
                    ),
                )
            }
            stopRequestedFor = gen
        }
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = exitVerifier.evaluate(snap)
        exitEvidence = evidence
        if (stopCompleteLocked(snap, evidence)) {
            finishOffAfterStopLocked(gen)
            return
        }
        // The cleanup stop is only now issued: give it a fresh, honest deadline
        // even if the earlier install wait already timed out.
        stopTimedOut = false
        error = pendingFailure
        armStopDeadlineLocked(gen)
        startPollingLocked(gen)
        emitLocked()
    }

    /** Starts stopping an installing/starting/running session after an intent revocation. */
    private fun beginStopLocked(gen: Int) {
        if (phase == OfficialPhase.STOPPING && stoppingGeneration == gen) return
        val mode = effectiveCloseModeLocked()
        val reason = effectiveStopReasonLocked()
        phase = OfficialPhase.STOPPING
        stoppingGeneration = gen
        stopRequestedFor = gen
        pendingStopReason = reason
        closeMode = mode
        stopTimedOut = false
        error = null
        pendingFailure = null
        exitEvidence = null
        installingGeneration = null
        startingGeneration = null
        baseUrl = null
        launchToken = null
        pageOpen = false
        pageTarget = null
        pageGeneration = null
        revokedGeneration = gen
        if (admissionBlockedFor != gen) {
            admissionBlockedFor = gen
            runCatching { driver.blockAdmission(gen) }
        }
        runCatching { driver.cancelPendingStart(gen) }
        runCatching { driver.releasePage(gen) }
        runCatching {
            driver.requestStop(
                OfficialStopRequest(
                    generation = gen,
                    cancelTasks = mode == OfficialCloseMode.CANCEL_TASKS,
                    reason = reason,
                ),
            )
        }
        fulfillRevokedWaitersLocked(gen)
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = exitVerifier.evaluate(snap)
        exitEvidence = evidence
        if (stopCompleteLocked(snap, evidence)) {
            finishOffAfterStopLocked(gen)
            return
        }
        armStopDeadlineLocked(gen)
        startPollingLocked(gen)
        emitLocked()
    }

    /** Re-arms and re-issues a pending/timed-out stop; no-op while install boundary is pending. */
    private fun retryStopEngineLocked() {
        syncStopIntentLocked(issue = false)
        val gen = stoppingGeneration ?: return
        var snap = safeInspectLocked()
        lastSnapshot = snap
        if (stopRequestedFor != gen) {
            // Still installing: settle silently completed installs at the safe boundary,
            // otherwise just re-arm the deadline and keep polling for it.
            if (handleInstallBoundaryLocked(gen, snap)) return
            stopTimedOut = false
            error = null
            armStopDeadlineLocked(gen)
            emitLocked()
            return
        }
        var evidence = exitVerifier.evaluate(snap)
        exitEvidence = evidence
        if (stopCompleteLocked(snap, evidence)) {
            finishOffAfterStopLocked(gen)
            return
        }
        stopTimedOut = false
        error = pendingFailure
        if (admissionBlockedFor != gen) {
            admissionBlockedFor = gen
            runCatching { driver.blockAdmission(gen) }
        }
        runCatching { driver.cancelPendingStart(gen) }
        runCatching { driver.releasePage(gen) }
        runCatching {
            driver.requestStop(
                OfficialStopRequest(
                    generation = gen,
                    cancelTasks = closeMode == OfficialCloseMode.CANCEL_TASKS,
                    reason = pendingStopReason ?: effectiveStopReasonLocked(),
                ),
            )
        }
        snap = safeInspectLocked()
        lastSnapshot = snap
        evidence = exitVerifier.evaluate(snap)
        exitEvidence = evidence
        if (stopCompleteLocked(snap, evidence)) {
            finishOffAfterStopLocked(gen)
            return
        }
        armStopDeadlineLocked(gen)
        startPollingLocked(gen)
        emitLocked()
    }

    private fun handleStopTimeoutLocked(gen: Int, epoch: Long) {
        if (epoch != stopDeadlineEpoch) return
        if (phase != OfficialPhase.STOPPING || stoppingGeneration != gen || stopTimedOut) return
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = exitVerifier.evaluate(snap)
        exitEvidence = evidence
        if (stopRequestedFor == gen && stopCompleteLocked(snap, evidence)) {
            finishOffAfterStopLocked(gen)
            return
        }
        stopTimedOut = true
        error = OfficialRuntimeError("stop_timeout", "仍在停止：运行资源尚未全部释放，可重试")
        fulfillTimedOutWaitersLocked(gen)
        // Keep tracking actual exit in the background, at a slow rate instead of
        // emitting busy polls; retry/native notification can settle immediately.
        stopPollTimer?.cancel()
        schedulePollLocked(gen, config.stopTimeoutPollIntervalMs)
        emitLocked()
    }

    private fun handleStopPollLocked(gen: Int) {
        stopPollTimer = null
        if (phase != OfficialPhase.STOPPING || stoppingGeneration != gen) return
        var snap = safeInspectLocked()
        lastSnapshot = snap
        if (handleInstallBoundaryLocked(gen, snap)) return
        snap = lastSnapshot
        val evidence = exitVerifier.evaluate(snap)
        if (stopRequestedFor == gen && stopCompleteLocked(snap, evidence)) {
            exitEvidence = evidence
            finishOffAfterStopLocked(gen)
            return
        }
        exitEvidence = evidence
        emitLocked()
        schedulePollLocked(
            gen,
            if (stopTimedOut) config.stopTimeoutPollIntervalMs else config.stopPollIntervalMs,
        )
    }

    /** Actual exit is verified (all resources released): settle off, then honor newer intent. */
    private fun finishOffAfterStopLocked(gen: Int) {
        val failure = pendingFailure
        pendingFailure = null
        cancelStopTimersLocked()
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = exitVerifier.evaluate(snap)
        phase = OfficialPhase.OFF
        activeGeneration = null
        activeAccount = null
        installingGeneration = null
        startingGeneration = null
        stoppingGeneration = null
        stopRequestedFor = null
        admissionBlockedFor = null
        revokedGeneration = null
        pendingStopReason = null
        sealRequestedFor = null
        stopTimedOut = false
        error = null
        baseUrl = null
        launchToken = null
        pageOpen = false
        pageTarget = null
        pageGeneration = null
        installProgress = null
        exitEvidence = evidence
        fulfillOffWaitersLocked(generation)
        if (desiredEnabled && desiredAccount != null) {
            if (hasPendingEnableWaiterLocked()) {
                reconcileLocked(allowAllocate = true)
            } else {
                // Failure cleanup keeps the readable failure; reclaim/interrupt is separate.
                phase = if (failure != null) OfficialPhase.FAILED else OfficialPhase.INTERRUPTED
                error = failure ?: interruptedError()
                emitLocked()
            }
        } else {
            emitLocked()
        }
    }

    /** Residue from a previous process/instance without a live session (reclaim/force-stop). */
    private fun beginCleanupLocked(snap: OfficialRuntimeSnapshot) {
        val gen = snap.activeGeneration ?: generation
        phase = OfficialPhase.STOPPING
        stoppingGeneration = gen
        // An orphan install cannot be stopped mid-flight: reach the safe boundary
        // first (poll/notify), then issue the cleanup stop, exactly like close-during-install.
        stopRequestedFor = if (snap.installing) null else gen
        pendingStopReason = OfficialStopReason.RECONCILE
        closeMode = OfficialCloseMode.CANCEL_TASKS
        stopTimedOut = false
        error = null
        pendingFailure = null
        exitEvidence = exitVerifier.evaluate(snap)
        baseUrl = null
        launchToken = null
        pageOpen = false
        pageTarget = null
        pageGeneration = null
        revokedGeneration = gen
        admissionBlockedFor = gen
        runCatching { driver.blockAdmission(gen) }
        runCatching { driver.cancelPendingStart(gen) }
        runCatching { driver.releasePage(gen) }
        if (!snap.installing) {
            runCatching {
                driver.requestStop(
                    OfficialStopRequest(
                        generation = gen,
                        cancelTasks = true,
                        reason = OfficialStopReason.RECONCILE,
                    ),
                )
            }
        }
        val next = safeInspectLocked()
        lastSnapshot = next
        val evidence = exitVerifier.evaluate(next)
        exitEvidence = evidence
        if (stopRequestedFor == gen && stopCompleteLocked(next, evidence)) {
            finishOffAfterStopLocked(gen)
            return
        }
        armStopDeadlineLocked(gen)
        startPollingLocked(gen)
        emitLocked()
    }

    private fun settleCleanOffLocked() {
        cancelStopTimersLocked()
        phase = OfficialPhase.OFF
        activeGeneration = null
        activeAccount = null
        installingGeneration = null
        startingGeneration = null
        stoppingGeneration = null
        stopRequestedFor = null
        admissionBlockedFor = null
        revokedGeneration = null
        pendingStopReason = null
        sealRequestedFor = null
        pendingFailure = null
        stopTimedOut = false
        error = null
        baseUrl = null
        launchToken = null
        pageOpen = false
        pageTarget = null
        pageGeneration = null
        installProgress = null
        val snap = safeInspectLocked()
        lastSnapshot = snap
        exitEvidence = exitVerifier.evaluate(snap)
        fulfillOffWaitersLocked(generation)
        emitLocked()
    }

    private fun fulfillUnassignedEnableWaitersLocked(account: String) {
        for (waiter in waiters) {
            if (!waiter.done && waiter.desired && waiter.generation == null && waiter.account == account) {
                waiter.done = true
                invokeCallback(waiter.callback, ServiceReceipt(generation, false))
            }
        }
        waiters.removeAll { it.done }
    }

    // ------------------------------------------------------------------ page routing / snapshot refresh

    private fun handleOpenOfficialUiLocked(target: String?, onDone: (OpenUiReceipt) -> Unit) {
        val gen = activeGeneration
        if (phase != OfficialPhase.RUNNING || gen == null) {
            onDone(OpenUiReceipt(false))
            return
        }
        val wasOpen = pageOpen && pageGeneration == gen
        pageOpen = true
        pageGeneration = gen
        pageTarget = target?.trim()?.takeIf { it.isNotEmpty() }
        if (!wasOpen) runCatching { driver.attachPage(gen) }
        emitLocked()
        onDone(OpenUiReceipt(true))
    }

    private fun handleLeaveOfficialUiLocked(onDone: (LeaveUiReceipt) -> Unit) {
        val wasOpen = pageOpen
        val gen = pageGeneration ?: activeGeneration
        pageOpen = false
        pageTarget = null
        pageGeneration = null
        if (wasOpen && gen != null) runCatching { driver.releasePage(gen) }
        emitLocked()
        onDone(LeaveUiReceipt(false))
    }

    private fun refreshSnapshotAndEmitLocked() {
        var snap = safeInspectLocked()
        lastSnapshot = snap
        if (phase == OfficialPhase.STOPPING) {
            val gen = stoppingGeneration
            if (gen != null && handleInstallBoundaryLocked(gen, snap)) return
            snap = lastSnapshot
            val evidence = exitVerifier.evaluate(snap)
            if (gen != null && stopRequestedFor == gen && stopCompleteLocked(snap, evidence)) {
                finishOffAfterStopLocked(gen)
                return
            }
            exitEvidence = evidence
        }
        emitLocked()
    }
}
