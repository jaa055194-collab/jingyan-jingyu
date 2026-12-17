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
    private data class Waiter(
        val seq: Long,
        val desired: Boolean,
        val account: String,
        val closeMode: OfficialCloseMode,
        val callback: (ServiceReceipt) -> Unit,
        var generation: Int? = null,
        var done: Boolean = false,
    )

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

    // Timers and waiters.
    private var stopDeadlineTimer: OfficialCancellable? = null
    private var stopPollTimer: OfficialCancellable? = null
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

    /** Native may call this when its observable state changed (exit completed, task counts). */
    fun onNativeStateChanged() = post {
        if (!loaded) return@post
        val snap = safeInspectLocked()
        lastSnapshot = snap
        if (phase == OfficialPhase.STOPPING) {
            val gen = stoppingGeneration
            val evidence = OfficialExitEvidence.from(snap)
            if (gen != null && stopRequestedFor == gen && evidence.complete) {
                finishOffAfterStopLocked(gen)
                return@post
            }
            exitEvidence = evidence
        }
        emitLocked()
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
        queuedTasks = lastSnapshot.queuedTasks,
        updatedAtMs = scheduler.nowMs(),
    )

    private fun emitLocked() {
        val next = buildStatusLocked()
        if (next == latestStatus) return
        latestStatus = next
        runCatching { onStatus(next) }
    }

    private fun cancelStopTimersLocked() {
        stopDeadlineTimer?.cancel()
        stopDeadlineTimer = null
        stopPollTimer?.cancel()
        stopPollTimer = null
    }

    private fun armStopDeadlineLocked(gen: Int) {
        stopDeadlineTimer?.cancel()
        stopDeadlineTimer = scheduler.schedule(config.stopTimeoutMs) {
            post { handleStopTimeoutLocked(gen) }
        }
    }

    private fun startPollingLocked(gen: Int) {
        stopPollTimer?.cancel()
        schedulePollLocked(gen)
    }

    private fun schedulePollLocked(gen: Int) {
        stopPollTimer = scheduler.schedule(config.stopPollIntervalMs) {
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
            desiredEnabled = false
            desiredAccount = account
            closeMode = mode
            addWaiterLocked(false, account, mode, onDone)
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
        desiredEnabled = true
        desiredAccount = account
        if (wasDead) {
            clearSessionLocked()
            phase = OfficialPhase.OFF
        }
        val waiter = addWaiterLocked(true, account, mode, onDone)
        val gen = activeGeneration
        if (sameIntent && gen != null && activeAccount == account &&
            (phase == OfficialPhase.INSTALLING || phase == OfficialPhase.STARTING || phase == OfficialPhase.RUNNING)
        ) {
            waiter.generation = gen
        }
        if (phase == OfficialPhase.STOPPING && stopTimedOut) {
            // Rapid on after a timed-out stop: re-arm the stop so the new intent
            // can start a new generation once the previous one actually exited.
            retryStopEngineLocked()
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
        val evidence = OfficialExitEvidence.from(snap)
        exitEvidence = evidence
        if (stopRequestedFor == gen && evidence.complete) {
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
        val ownsRuntime = activeAccount == target || (desiredAccount == target && isRuntimeActiveLocked())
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
        addWaiterLocked(false, target, OfficialCloseMode.CANCEL_TASKS, onDone)
        if (phase == OfficialPhase.STOPPING && stopTimedOut) {
            retryStopEngineLocked()
        } else {
            reconcileLocked(allowAllocate = true)
        }
    }

    // ------------------------------------------------------------------ reconciliation

    private fun reconcileLocked(allowAllocate: Boolean) {
        val snap = safeInspectLocked()
        lastSnapshot = snap
        if (phase == OfficialPhase.STOPPING) return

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
        val adoptedVersion = installedVersion ?: snap.runtimeVersion?.trim()?.takeIf { it.isNotEmpty() }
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
            phase = OfficialPhase.INSTALLING
            installingGeneration = nextGen
            startingGeneration = null
            emitLocked()
            runCatching {
                driver.install(nextGen) { outcome ->
                    post { handleInstallDoneLocked(nextGen, outcome) }
                }
            }.onFailure { throwable ->
                post {
                    handleInstallDoneLocked(
                        nextGen,
                        OfficialInstallOutcome(
                            ok = false,
                            error = OfficialRuntimeError("install_failed", readable(throwable, "运行环境安装失败")),
                        ),
                    )
                }
            }
        }
    }

    private fun startDriverLocked(gen: Int, account: String, runtimeVersion: String) {
        runCatching {
            driver.start(
                gen,
                account,
                runtimeVersion,
                onReady = { info -> post { handleReadyLocked(gen, info) } },
                onFailed = { failure -> post { handleStartFailedLocked(gen, failure) } },
            )
        }.onFailure { throwable ->
            post {
                handleStartFailedLocked(
                    gen,
                    OfficialRuntimeError("start_failed", readable(throwable, "引擎启动失败")),
                )
            }
        }
    }

    private fun readable(throwable: Throwable, fallback: String): String {
        val text = throwable.message?.trim()
        return if (text.isNullOrEmpty()) fallback else "$fallback：$text"
    }

    // ------------------------------------------------------------------ driver events

    private fun handleInstallDoneLocked(gen: Int, outcome: OfficialInstallOutcome) {
        if (installingGeneration != gen) return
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
                    failSessionLocked(gen, OfficialRuntimeError("persist_failed", "运行环境版本保存失败"))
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
            failSessionLocked(gen, failure)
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
        failSessionLocked(gen, failure)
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
        stopTimedOut = false
        pendingStopReason = null
        sealRequestedFor = null
        installProgress = null
    }

    // ------------------------------------------------------------------ stop / exit verification

    private fun effectiveCloseModeLocked(): OfficialCloseMode {
        val account = activeAccount
        val sealed = sealRequestedFor != null && sealRequestedFor == account
        val sameAccount = account != null && desiredAccount == account
        return if (!desiredEnabled && sameAccount && !sealed) closeMode else OfficialCloseMode.CANCEL_TASKS
    }

    private fun effectiveStopReasonLocked(): OfficialStopReason {
        val account = activeAccount
        return when {
            sealRequestedFor != null && sealRequestedFor == account -> OfficialStopReason.REVOKE
            account != null && desiredAccount != account -> OfficialStopReason.SWITCH_ACCOUNT
            !desiredEnabled -> OfficialStopReason.CLOSE
            else -> OfficialStopReason.SWITCH_ACCOUNT
        }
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
        val evidence = OfficialExitEvidence.from(snap)
        exitEvidence = evidence
        if (evidence.complete) {
            finishOffAfterStopLocked(gen)
            return
        }
        if (!stopTimedOut) armStopDeadlineLocked(gen)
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
        val evidence = OfficialExitEvidence.from(snap)
        exitEvidence = evidence
        if (evidence.complete) {
            finishOffAfterStopLocked(gen)
            return
        }
        armStopDeadlineLocked(gen)
        startPollingLocked(gen)
        emitLocked()
    }

    /** Re-arms and re-issues a pending/timed-out stop; no-op while install boundary is pending. */
    private fun retryStopEngineLocked() {
        val gen = stoppingGeneration ?: return
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = OfficialExitEvidence.from(snap)
        exitEvidence = evidence
        if (stopRequestedFor == gen && evidence.complete) {
            finishOffAfterStopLocked(gen)
            return
        }
        stopTimedOut = false
        error = null
        if (stopRequestedFor != gen) {
            // Still installing: re-arm the deadline and wait for the safe boundary.
            armStopDeadlineLocked(gen)
            emitLocked()
            return
        }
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
        val next = safeInspectLocked()
        lastSnapshot = next
        val nextEvidence = OfficialExitEvidence.from(next)
        exitEvidence = nextEvidence
        if (nextEvidence.complete) {
            finishOffAfterStopLocked(gen)
            return
        }
        armStopDeadlineLocked(gen)
        startPollingLocked(gen)
        emitLocked()
    }

    private fun handleStopTimeoutLocked(gen: Int) {
        if (phase != OfficialPhase.STOPPING || stoppingGeneration != gen || stopTimedOut) return
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = OfficialExitEvidence.from(snap)
        exitEvidence = evidence
        if (stopRequestedFor == gen && evidence.complete) {
            finishOffAfterStopLocked(gen)
            return
        }
        stopTimedOut = true
        error = OfficialRuntimeError("stop_timeout", "仍在停止：运行资源尚未全部释放，可重试")
        fulfillTimedOutWaitersLocked(gen)
        emitLocked()
    }

    private fun handleStopPollLocked(gen: Int) {
        stopPollTimer = null
        if (phase != OfficialPhase.STOPPING || stoppingGeneration != gen) return
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = OfficialExitEvidence.from(snap)
        if (stopRequestedFor == gen && evidence.complete) {
            exitEvidence = evidence
            finishOffAfterStopLocked(gen)
            return
        }
        exitEvidence = evidence
        emitLocked()
        schedulePollLocked(gen)
    }

    /** Actual exit is verified (all resources released): settle off, then honor newer intent. */
    private fun finishOffAfterStopLocked(gen: Int) {
        cancelStopTimersLocked()
        val snap = safeInspectLocked()
        lastSnapshot = snap
        val evidence = OfficialExitEvidence.from(snap)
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
                phase = OfficialPhase.INTERRUPTED
                error = interruptedError()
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
        stopRequestedFor = gen
        pendingStopReason = OfficialStopReason.RECONCILE
        closeMode = OfficialCloseMode.CANCEL_TASKS
        stopTimedOut = false
        error = null
        exitEvidence = OfficialExitEvidence.from(snap)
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
        runCatching {
            driver.requestStop(
                OfficialStopRequest(
                    generation = gen,
                    cancelTasks = true,
                    reason = OfficialStopReason.RECONCILE,
                ),
            )
        }
        val next = safeInspectLocked()
        lastSnapshot = next
        val evidence = OfficialExitEvidence.from(next)
        exitEvidence = evidence
        if (evidence.complete) {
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
        exitEvidence = OfficialExitEvidence.from(snap)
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
        val snap = safeInspectLocked()
        lastSnapshot = snap
        if (phase == OfficialPhase.STOPPING) {
            val gen = stoppingGeneration
            val evidence = OfficialExitEvidence.from(snap)
            if (gen != null && stopRequestedFor == gen && evidence.complete) {
                finishOffAfterStopLocked(gen)
                return
            }
            exitEvidence = evidence
        }
        emitLocked()
    }
}
