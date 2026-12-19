package com.jingyu.client_flutter.official

/**
 * Deterministic test doubles for the G1 runtime coordinator.
 *
 * [ManualScheduler] is a reentrant-safe serial actor queue plus manual timers:
 * `execute` drains when not already draining, so driver callbacks posted from a
 * test run synchronously, while timers fire only inside [advanceBy]. This lets
 * tests drive slow exits, deadline timeouts, reclaim and force-stop without
 * sleeping or depending on wall-clock time.
 */
class ManualScheduler(startMs: Long = 1_000L) : OfficialRuntimeScheduler {
    var now: Long = startMs
        private set

    private val tasks = ArrayDeque<() -> Unit>()
    private var draining = false

    private class Timer(val at: Long, val seq: Long, val block: () -> Unit) {
        var cancelled = false
    }

    private val timers = mutableListOf<Timer>()
    private var timerSeq = 0L

    override fun execute(block: () -> Unit) {
        tasks.addLast(block)
        drain()
    }

    private fun drain() {
        if (draining) return
        draining = true
        try {
            while (tasks.isNotEmpty()) {
                tasks.removeFirst().invoke()
            }
        } finally {
            draining = false
        }
    }

    override fun schedule(delayMs: Long, block: () -> Unit): OfficialCancellable {
        val timer = Timer(now + delayMs.coerceAtLeast(0L), timerSeq++, block)
        timers.add(timer)
        return OfficialCancellable { timer.cancelled = true }
    }

    override fun nowMs(): Long = now

    /** Fires every remaining timer due up to now + [ms], in (time, schedule order). */
    fun advanceBy(ms: Long) {
        val target = now + ms
        while (true) {
            drain()
            val next = timers
                .filter { !it.cancelled && it.at <= target }
                .minWithOrNull(compareBy<Timer>({ it.at }, { it.seq }))
                ?: break
            timers.remove(next)
            now = next.at
            next.block()
            drain()
        }
        now = target
        drain()
    }

    fun pendingTimers(): Int = timers.count { !it.cancelled }
}

class InMemoryOfficialRuntimeStore(
    initial: OfficialRuntimeRecord? = null,
    private val log: MutableList<String>? = null,
) : OfficialRuntimeStore {
    var record: OfficialRuntimeRecord? = initial
        private set
    val writes = mutableListOf<OfficialRuntimeRecord>()

    /** Simulates a durable-write failure; `read()` still returns the old record. */
    var failWrites = false

    override fun read(): OfficialRuntimeRecord? = record

    override fun write(record: OfficialRuntimeRecord) {
        if (failWrites) throw IllegalStateException("simulated durable-write failure")
        this.record = record
        writes.add(record)
        log?.add("persist:${record.desiredEnabled}:${record.account}:${record.generation}:${record.installedVersion}")
    }
}

/**
 * Controllable native runtime. Nothing happens until the test calls the
 * `complete*`, `fail*` or `forceExit` helpers; `stopExitDelayMs` schedules the
 * partial exit itself through [ManualScheduler].
 */
class FakeOfficialRuntimeDriver(
    private val scheduler: ManualScheduler,
    val log: MutableList<String> = mutableListOf(),
) : OfficialRuntimeDriver {
    var installing = false
    var serviceRunning = false
    var processAlive = false
    var listenerOpen = false
    var launchGrantValid = false
    var notificationVisible = false
    var pageAttached = false
    var ready = false
    var authenticated = false
    var activeGeneration: Int? = null
    var activeAccount: String? = null
    var runtimeVersion: String? = null
    var baseUrl: String? = null
    var launchToken: String? = null
    var runningTasks = 0
    var pendingApprovals = 0
    /** R3/G5: real approval references an integrated DSH port would report. */
    var pendingApprovalRefs: List<AgentApprovalRef> = emptyList()
    var queuedTasks = 0
    var installProgress: Double? = null
    var lastError: OfficialRuntimeError? = null

    val phoneTasks = mutableSetOf<Long>()
    var childSubtasks = 0

    // R3/G3a agent binding hooks (additive; G1 tests never call these).
    /** Explicit verdict; `null` mirrors the interface default (`runtime_unavailable`). */
    var agentBindingHandler: ((OfficialAgentMaterial) -> OfficialAgentBindingOutcome)? = null

    /** When true, bind callbacks wait for [completeAgentBinding] instead of running inline. */
    var deferAgentBinding = false
    val agentBindingCalls = mutableListOf<OfficialAgentMaterial>()
    val agentRevokeCalls = mutableListOf<Pair<String, String?>>()

    /** When set, [revokeAgentBinding] throws it after recording the call. */
    var revokeAgentBindingError: Throwable? = null

    // R3/G3b session hooks (additive; earlier tests never call these).
    var sessionInspection: OfficialSessionInspection =
        OfficialSessionInspection(exists = false, persistedComplete = false)
    var sessionCreateOutcome: OfficialSessionCreateOutcome =
        OfficialSessionCreateOutcome(
            accepted = false,
            persisted = false,
            reason = OfficialSessionReason.RUNTIME_UNAVAILABLE,
        )
    var sessionAttachOutcome: OfficialSessionAttachOutcome =
        OfficialSessionAttachOutcome(
            accepted = false,
            reason = OfficialSessionReason.RUNTIME_UNAVAILABLE,
        )
    var sessionRetireOutcome: OfficialSessionRetireOutcome =
        OfficialSessionRetireOutcome(accepted = true)
    var sessionAppendOutcome: OfficialSessionAppendOutcome =
        OfficialSessionAppendOutcome(
            accepted = false,
            supported = false,
            reason = OfficialSessionReason.RUNTIME_UNAVAILABLE,
        )
    val inspectSessionCalls = mutableListOf<OfficialSessionInspectRequest>()
    val createSessionCalls = mutableListOf<OfficialSessionCreateRequest>()
    val attachSessionCalls = mutableListOf<OfficialSessionAttachRequest>()
    val retireSessionCalls = mutableListOf<OfficialSessionRetireRequest>()
    val appendSessionCalls = mutableListOf<OfficialSessionAppendRequest>()
    var holdInspectSession = false
    var holdCreateSession = false
    var sessionInspectError: Throwable? = null
    var sessionCreateError: Throwable? = null
    var sessionAttachError: Throwable? = null
    var sessionRetireError: Throwable? = null
    private var heldInspectSession: (() -> Unit)? = null
    private var heldCreateSession: (() -> Unit)? = null

    fun completeHeldInspectSession() {
        val callback = heldInspectSession
        heldInspectSession = null
        callback?.invoke()
    }

    fun completeHeldCreateSession() {
        val callback = heldCreateSession
        heldCreateSession = null
        callback?.invoke()
    }
    private val pendingAgentBindingCallbacks =
        mutableListOf<Pair<OfficialAgentMaterial, (OfficialAgentBindingOutcome) -> Unit>>()

    /**
     * The material the fake driver currently "holds" (applied). A deferred bind
     * applies at call time and reports later; a throwing revoke leaves the
     * held material untouched, so tests can assert the driver's FINAL state
     * (latest accepted generation or revoked), not just receipts.
     */
    var appliedAgentGeneration: Int? = null
        private set
    var appliedAgentDigest: String? = null
        private set
    var appliedAgentAccount: String? = null
        private set
    var appliedAgentAiProfileId: String? = null
        private set
    var appliedAgentAiAccountId: String? = null
        private set
    val appliedAgentHistory = mutableListOf<Int?>()

    /** `null` means the engine never releases resources until [forceExit]; `0` exits inside requestStop. */
    var stopExitDelayMs: Long? = 0L

    /**
     * Exit resources deliberately held back on stop, for partial-evidence tests.
     * Keys: service, notification, process, subtasks, port, grant, page.
     */
    val holdOnExit = mutableSetOf<String>()

    val installCalls = mutableListOf<Int>()
    val startCalls = mutableListOf<Triple<Int, String, String>>()
    val stopCalls = mutableListOf<OfficialStopRequest>()
    val blockedAdmission = mutableListOf<Int>()
    val cancelledStarts = mutableListOf<Int>()
    val releasedPages = mutableListOf<Int>()
    val attachedPages = mutableListOf<Int>()
    val stoppedPhoneTasks = mutableListOf<Long>()

    private val installCallbacks = mutableMapOf<Int, (OfficialInstallOutcome) -> Unit>()
    private val readyCallbacks = mutableMapOf<Int, (OfficialReadyInfo) -> Unit>()
    private val failedCallbacks = mutableMapOf<Int, (OfficialRuntimeError) -> Unit>()
    private val recordedReadyCallbacks = mutableMapOf<Int, (OfficialReadyInfo) -> Unit>()

    var inspectCalls = 0
        private set

    override fun inspect(): OfficialRuntimeSnapshot {
        inspectCalls++
        return OfficialRuntimeSnapshot(
            installing = installing,
            serviceRunning = serviceRunning,
            processAlive = processAlive,
            listenerOpen = listenerOpen,
            launchGrantValid = launchGrantValid,
            notificationVisible = notificationVisible,
            pageAttached = pageAttached,
            runningSubtasks = phoneTasks.size + childSubtasks,
            ready = ready,
            authenticated = authenticated,
            activeGeneration = activeGeneration,
            activeAccount = activeAccount,
            runtimeVersion = runtimeVersion,
            baseUrl = baseUrl,
            launchToken = launchToken,
            runningTasks = runningTasks,
            pendingApprovals = pendingApprovals,
            pendingApprovalRefs = pendingApprovalRefs,
            queuedTasks = queuedTasks,
            installProgress = installProgress,
            lastError = lastError,
        )
    }

    override fun install(generation: Int, onDone: (OfficialInstallOutcome) -> Unit) {
        log.add("install:$generation")
        installCalls.add(generation)
        installing = true
        activeGeneration = generation
        activeAccount = null
        installCallbacks[generation] = onDone
    }

    override fun start(
        generation: Int,
        account: String,
        runtimeVersion: String,
        onReady: (OfficialReadyInfo) -> Unit,
        onFailed: (OfficialRuntimeError) -> Unit,
    ) {
        log.add("start:$generation:$account:$runtimeVersion")
        startCalls.add(Triple(generation, account, runtimeVersion))
        activeGeneration = generation
        activeAccount = account
        this.runtimeVersion = runtimeVersion
        installing = false
        // A launch attempt already owns the foreground service, process, grant
        // and notification; it is not "exited" until those are released.
        serviceRunning = true
        processAlive = true
        notificationVisible = true
        launchGrantValid = true
        ready = false
        authenticated = false
        readyCallbacks[generation] = onReady
        failedCallbacks[generation] = onFailed
        recordedReadyCallbacks[generation] = onReady
    }

    override fun blockAdmission(generation: Int) {
        log.add("blockAdmission:$generation")
        blockedAdmission.add(generation)
    }

    override fun cancelPendingStart(generation: Int) {
        log.add("cancelPendingStart:$generation")
        cancelledStarts.add(generation)
    }

    override fun requestStop(request: OfficialStopRequest) {
        log.add("requestStop:${request.generation}:${request.cancelTasks}:${request.reason}")
        stopCalls.add(request)
        when (val delay = stopExitDelayMs) {
            null -> Unit
            0L -> applyExit()
            else -> scheduler.schedule(delay) { applyExit() }
        }
    }

    override fun releasePage(generation: Int) {
        log.add("releasePage:$generation")
        releasedPages.add(generation)
        if ("page" !in holdOnExit) pageAttached = false
    }

    override fun attachPage(generation: Int) {
        log.add("attachPage:$generation")
        attachedPages.add(generation)
        pageAttached = true
    }

    override fun stopPhoneTask(taskId: Long): Boolean {
        log.add("stopPhoneTask:$taskId")
        stoppedPhoneTasks.add(taskId)
        return phoneTasks.remove(taskId)
    }

    override fun bindAgentMaterial(
        material: OfficialAgentMaterial,
        onDone: (OfficialAgentBindingOutcome) -> Unit,
    ) {
        log.add("bindAgentMaterial:${material.binding.authGeneration}:${material.binding.aiProfileId}")
        agentBindingCalls.add(material)
        if (deferAgentBinding) {
            // Deferred driver: applies now, reports only when the test completes it.
            applyAgentMaterial(material)
            pendingAgentBindingCallbacks.add(material to onDone)
            return
        }
        val outcome = agentBindingHandler?.invoke(material)
            ?: OfficialAgentBindingOutcome(
                accepted = false,
                reason = OfficialAgentBindingReason.RUNTIME_UNAVAILABLE,
            )
        if (outcome.accepted) applyAgentMaterial(material)
        onDone(outcome)
    }

    override fun revokeAgentBinding(account: String, aiId: String?) {
        log.add("revokeAgentBinding:$account:${aiId ?: "*"}")
        agentRevokeCalls.add(account to aiId)
        // A throwing driver fails to clear what it holds, so tests can tell an
        // honest failure from a silent one.
        revokeAgentBindingError?.let { throw it }
        if (appliedAgentAccount == account &&
            (aiId == null || appliedAgentAiProfileId == aiId || appliedAgentAiAccountId == aiId)
        ) {
            clearAppliedAgent()
        }
    }

    override fun inspectSession(
        request: OfficialSessionInspectRequest,
        onDone: (OfficialSessionInspection) -> Unit,
    ) {
        log.add("inspectSession:${request.sessionId}:${request.authGeneration}:${request.sessionGeneration}")
        inspectSessionCalls.add(request)
        sessionInspectError?.let { throw it }
        val deliver = { onDone(sessionInspection) }
        if (holdInspectSession) heldInspectSession = deliver else deliver()
    }

    override fun createSeededSession(
        request: OfficialSessionCreateRequest,
        onDone: (OfficialSessionCreateOutcome) -> Unit,
    ) {
        log.add("createSeededSession:${request.sessionId}:${request.authGeneration}:${request.sessionGeneration}")
        createSessionCalls.add(request)
        sessionCreateError?.let { throw it }
        val deliver = { onDone(sessionCreateOutcome) }
        if (holdCreateSession) heldCreateSession = deliver else deliver()
    }

    override fun attachSession(
        request: OfficialSessionAttachRequest,
        onDone: (OfficialSessionAttachOutcome) -> Unit,
    ) {
        log.add("attachSession:${request.sessionId}:${request.authGeneration}:${request.sessionGeneration}")
        attachSessionCalls.add(request)
        sessionAttachError?.let { throw it }
        onDone(sessionAttachOutcome)
    }

    override fun retireSession(
        request: OfficialSessionRetireRequest,
        onDone: (OfficialSessionRetireOutcome) -> Unit,
    ) {
        log.add("retireSession:${request.sessionId}:${request.authGeneration}:${request.sessionGeneration}")
        retireSessionCalls.add(request)
        sessionRetireError?.let { throw it }
        onDone(sessionRetireOutcome)
    }

    override fun appendSeededEvents(
        request: OfficialSessionAppendRequest,
        onDone: (OfficialSessionAppendOutcome) -> Unit,
    ) {
        log.add("appendSeededEvents:${request.sessionId}:${request.authGeneration}:${request.sessionGeneration}")
        appendSessionCalls.add(request)
        onDone(sessionAppendOutcome)
    }

    private fun applyAgentMaterial(material: OfficialAgentMaterial) {
        appliedAgentGeneration = material.binding.authGeneration
        appliedAgentDigest = material.binding.bindingDigest
        appliedAgentAccount = material.account
        appliedAgentAiProfileId = material.binding.aiProfileId
        appliedAgentAiAccountId = material.binding.aiAccountId
        appliedAgentHistory.add(material.binding.authGeneration)
    }

    private fun clearAppliedAgent() {
        appliedAgentGeneration = null
        appliedAgentDigest = null
        appliedAgentAccount = null
        appliedAgentAiProfileId = null
        appliedAgentAiAccountId = null
    }

    // ---------------------------------------------------------------- test controls

    /** Completes the oldest deferred bind callback (FIFO) with [outcome]. */
    fun completeAgentBinding(outcome: OfficialAgentBindingOutcome = OfficialAgentBindingOutcome(accepted = true)) {
        val (material, callback) = pendingAgentBindingCallbacks.removeAt(0)
        if (!outcome.accepted) {
            // A rejecting verdict means the driver did not keep the provisionally
            // applied material.
            if (appliedAgentDigest == material.binding.bindingDigest &&
                appliedAgentGeneration == material.binding.authGeneration
            ) {
                clearAppliedAgent()
            }
        }
        callback(outcome)
    }

    fun pendingAgentBindingCount(): Int = pendingAgentBindingCallbacks.size

    fun completeInstall(
        generation: Int,
        ok: Boolean = true,
        runtimeVersion: String? = null,
        error: OfficialRuntimeError? = null,
    ) {
        installing = false
        if (ok && runtimeVersion != null) this.runtimeVersion = runtimeVersion
        if (!ok && error != null) lastError = error
        val callback = installCallbacks.remove(generation) ?: return
        callback(OfficialInstallOutcome(ok = ok, runtimeVersion = runtimeVersion, error = error))
    }

    fun completeReady(
        generation: Int,
        serviceAvailable: Boolean = true,
        authenticated: Boolean = true,
        baseUrl: String = "http://127.0.0.1:4517/",
        launchToken: String = "launch-$generation",
    ) {
        if (serviceAvailable) {
            serviceRunning = true
            processAlive = true
            listenerOpen = true
            launchGrantValid = true
            notificationVisible = true
        }
        if (authenticated) {
            this.authenticated = true
            ready = serviceAvailable && authenticated
        }
        this.baseUrl = baseUrl
        this.launchToken = launchToken
        activeGeneration = generation
        val callback = readyCallbacks.remove(generation) ?: return
        callback(
            OfficialReadyInfo(
                generation = generation,
                baseUrl = baseUrl,
                launchToken = launchToken,
                serviceAvailable = serviceAvailable,
                authenticated = authenticated,
            ),
        )
    }

    /** Replays a previously captured onReady for a stale generation without mutating the fake state. */
    fun replayReady(
        generation: Int,
        baseUrl: String = "http://127.0.0.1:4517/",
        launchToken: String = "launch-$generation",
    ) {
        val callback = recordedReadyCallbacks[generation] ?: return
        callback(
            OfficialReadyInfo(
                generation = generation,
                baseUrl = baseUrl,
                launchToken = launchToken,
                serviceAvailable = true,
                authenticated = true,
            ),
        )
    }

    fun completeStartFailure(generation: Int, error: OfficialRuntimeError) {
        val callback = failedCallbacks.remove(generation) ?: return
        callback(error)
    }

    /** Simulates a service instance that survived an app-process reclaim. */
    fun goLive(
        generation: Int,
        account: String,
        runtimeVersion: String = "runtime-1",
        baseUrl: String = "http://127.0.0.1:4517/",
        launchToken: String = "launch-$generation",
        pageAttached: Boolean = false,
    ) {
        installing = false
        serviceRunning = true
        processAlive = true
        listenerOpen = true
        launchGrantValid = true
        notificationVisible = true
        ready = true
        authenticated = true
        activeGeneration = generation
        activeAccount = account
        this.runtimeVersion = runtimeVersion
        this.baseUrl = baseUrl
        this.launchToken = launchToken
        this.pageAttached = pageAttached
    }

    /** Releases one held exit resource and re-applies the exit, leaving the rest held. */
    fun releaseHeld(key: String) {
        holdOnExit.remove(key)
        applyExit()
    }

    fun forceExit() {
        holdOnExit.clear()
        applyExit()
    }

    private fun applyExit() {
        if ("service" !in holdOnExit) serviceRunning = false
        if ("notification" !in holdOnExit) notificationVisible = false
        if ("process" !in holdOnExit) processAlive = false
        if ("subtasks" !in holdOnExit) {
            phoneTasks.clear()
            childSubtasks = 0
            runningTasks = 0
            pendingApprovals = 0
            queuedTasks = 0
        }
        if ("port" !in holdOnExit) listenerOpen = false
        if ("grant" !in holdOnExit) launchGrantValid = false
        if ("page" !in holdOnExit) pageAttached = false
        if (holdOnExit.isEmpty()) {
            ready = false
            authenticated = false
            activeGeneration = null
            activeAccount = null
            baseUrl = null
            launchToken = null
            installing = false
        }
    }
}

/** Shared rig bundling the scheduler, store, fake driver and coordinator. */
class CoordinatorRig(
    initialRecord: OfficialRuntimeRecord? = null,
    val config: OfficialRuntimeConfig = OfficialRuntimeConfig(
        stopTimeoutMs = 100L,
        stopPollIntervalMs = 10L,
        stopTimeoutPollIntervalMs = 50L,
    ),
) {
    val log = mutableListOf<String>()
    val scheduler = ManualScheduler()
    val store = InMemoryOfficialRuntimeStore(initialRecord, log)
    val driver = FakeOfficialRuntimeDriver(scheduler, log)
    val statuses = mutableListOf<OfficialRuntimeStatus>()
    val coordinator = OfficialRuntimeCoordinator(
        driver = driver,
        store = store,
        scheduler = scheduler,
        config = config,
        onStatus = { statuses.add(it) },
    )

    fun start() = coordinator.start()
}
