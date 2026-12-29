package com.jingyu.client_flutter.official

/**
 * Pure-JVM contract for the R3/G1 official DSH runtime layer.
 *
 * Nothing in this file imports Android: the coordinator, persistence record,
 * exit evidence and native driver boundary are all unit-testable on the JVM.
 * Android adapters (SharedPreferences store, HandlerThread scheduler, MethodChannel
 * bridge and foreground service) live in the sibling Android files.
 *
 * The coordinator is the single serial actor that owns the persisted user intent,
 * account, run generation and installed runtime version. The native driver owns
 * everything that actually installs, starts, stops and reports the DSH runtime;
 * every report it makes must carry the generation it belongs to.
 */

enum class OfficialPhase {
    /** Desired off, no active session, no native residue. */
    OFF,
    /** Desired on; the runtime package is being installed/unpacked/verified. */
    INSTALLING,
    /** Runtime installed; the engine process is starting. */
    STARTING,
    /** `onReady` + service available + launch authentication all confirmed. */
    RUNNING,
    /** Closing or revoking; waiting for the safe boundary or verified exit. */
    STOPPING,
    /** Desired on, but the previous instance is not running after reclaim/force-stop. */
    INTERRUPTED,
    /** Enable failed with a readable error; wait for retry or close. */
    FAILED,
}

enum class OfficialCloseMode {
    /** Default: persist progress, block admission, then stop the engine. */
    SAVE_PROGRESS,

    /** Immediate cancel of in-flight tasks before stopping the engine. */
    CANCEL_TASKS,
}

enum class OfficialStopReason {
    CLOSE,
    SWITCH_ACCOUNT,
    REVOKE,
    RECONCILE,

    /**
     * Starting failed with a half-started instance: admission is blocked and the
     * remaining resources are stopped/verified before the failure is final.
     */
    FAILURE,
}

/** Priority used when a newer intent escalates a stop already in flight (never downgrades). */
internal fun stopReasonPriority(reason: OfficialStopReason): Int = when (reason) {
    OfficialStopReason.REVOKE -> 3
    OfficialStopReason.SWITCH_ACCOUNT -> 2
    OfficialStopReason.CLOSE -> 1
    OfficialStopReason.RECONCILE -> 0
    OfficialStopReason.FAILURE -> 0
}

internal fun higherStopReason(
    current: OfficialStopReason?,
    candidate: OfficialStopReason,
): OfficialStopReason {
    if (current == null) return candidate
    return if (stopReasonPriority(candidate) > stopReasonPriority(current)) candidate else current
}

/** Machine-readable error. [message] must be safe to show and never contains secrets. */
data class OfficialRuntimeError(val code: String, val message: String)

/** B1 contract receipt: generation the call settled in and whether the instance is active. */
data class ServiceReceipt(val generation: Int, val enabled: Boolean)

/** B1 contract receipts for official UI routing (page only; never engine state). */
data class OpenUiReceipt(val open: Boolean)

data class LeaveUiReceipt(val open: Boolean)

/**
 * Durable switch record. `desiredEnabled` + `account` are the persisted user
 * intent; `generation` is the last allocated run generation; `installedVersion`
 * is the last verified runtime version, kept across failures and closes so a
 * later enable can reuse it and an install failure never erases it.
 */
data class OfficialRuntimeRecord(
    val desiredEnabled: Boolean = false,
    val account: String? = null,
    val generation: Int = 0,
    val installedVersion: String? = null,
)

/** Identity of the native service instance currently reported by the driver. */
data class OfficialRuntimeSnapshot(
    val installing: Boolean = false,
    val serviceRunning: Boolean = false,
    val processAlive: Boolean = false,
    val listenerOpen: Boolean = false,
    val launchGrantValid: Boolean = false,
    val notificationVisible: Boolean = false,
    val pageAttached: Boolean = false,
    val runningSubtasks: Int = 0,
    val ready: Boolean = false,
    val authenticated: Boolean = false,
    val activeGeneration: Int? = null,
    val activeAccount: String? = null,
    val runtimeVersion: String? = null,
    val baseUrl: String? = null,
    val launchToken: String? = null,
    val runningTasks: Int = 0,
    val pendingApprovals: Int = 0,
    /**
     * R3/G5: real pending-approval references (run id, original session, the
     * approval object's maximum revision). Empty while the native DSH port does
     * not report them: the count alone is never turned into a fabricated id.
     */
    val pendingApprovalRefs: List<AgentApprovalRef> = emptyList(),
    val queuedTasks: Int = 0,
    val installProgress: Double? = null,
    val lastError: OfficialRuntimeError? = null,
)

/**
 * Evidence that the previous instance has actually exited. A stop request is
 * not a stop: all seven resources must be released before the switch may show
 * "closed". DshService semantics are preserved: stopping one phone task does
 * not stop the engine; stopping the engine releases every resource, including
 * the foreground notification and the page.
 */
data class OfficialExitEvidence(
    val serviceStopped: Boolean,
    val notificationRemoved: Boolean,
    val processExited: Boolean,
    val subtasksDrained: Boolean,
    val portClosed: Boolean,
    val launchGrantRevoked: Boolean,
    val pageReleased: Boolean,
) {
    val complete: Boolean
        get() = serviceStopped &&
            notificationRemoved &&
            processExited &&
            subtasksDrained &&
            portClosed &&
            launchGrantRevoked &&
            pageReleased

    /** Deterministic list of still-held resources, for an honest stopping UI. */
    val pending: List<String>
        get() = buildList {
            if (!serviceStopped) add("service")
            if (!notificationRemoved) add("notification")
            if (!processExited) add("process")
            if (!subtasksDrained) add("subtasks")
            if (!portClosed) add("port")
            if (!launchGrantRevoked) add("launch_grant")
            if (!pageReleased) add("page")
        }

    fun toMap(): Map<String, Any?> = mapOf(
        "serviceStopped" to serviceStopped,
        "notificationRemoved" to notificationRemoved,
        "processExited" to processExited,
        "subtasksDrained" to subtasksDrained,
        "portClosed" to portClosed,
        "launchGrantRevoked" to launchGrantRevoked,
        "pageReleased" to pageReleased,
        "complete" to complete,
        "pending" to pending,
    )

    companion object {
        private val verifier = OfficialExitVerifier()

        /** Delegates to [OfficialExitVerifier]; kept for callers holding a snapshot only. */
        fun from(snapshot: OfficialRuntimeSnapshot): OfficialExitEvidence = verifier.evaluate(snapshot)
    }
}

/** Explicit driver declarations; defaults never infer support from a running port. */
data class OfficialStandaloneHomeCapability(
    val standaloneHome: Boolean = false,
    val standaloneHomeIsolation: Boolean = false,
)

/** Public status projection of the runtime layer. Never persisted as a whole. */
data class OfficialRuntimeStatus(
    val phase: OfficialPhase,
    val desiredEnabled: Boolean,
    val account: String?,
    val generation: Int,
    val activeGeneration: Int?,
    val installedVersion: String?,
    /** In-memory launch origin of the current instance; supplied by the instance. */
    val baseUrl: String?,
    /** In-memory launch grant of the current instance; never persisted or logged. */
    val launchToken: String?,
    val pageOpen: Boolean,
    val pageTarget: String?,
    val error: OfficialRuntimeError?,
    val exitEvidence: OfficialExitEvidence?,
    val stopTimedOut: Boolean,
    val installProgress: Double?,
    val runningTasks: Int,
    val pendingApprovals: Int,
    val queuedTasks: Int,
    val updatedAtMs: Long,
    /**
     * R3/G5: real pending-approval references reported by the native DSH port.
     * Empty for an older driver; the N1 task notification then falls back to the
     * neutral count on the task page and never invents a run id.
     */
    val pendingApprovalRefs: List<AgentApprovalRef> = emptyList(),
    val standaloneHomeCapability: OfficialStandaloneHomeCapability =
        OfficialStandaloneHomeCapability(),
) {
    /**
     * B1 `ServiceReceipt` projection: active until the exit is verified, so
     * `stopping` still reports enabled=true; only `off`/failed/interrupted is false.
     */
    val receipt: ServiceReceipt
        get() = ServiceReceipt(
            generation = activeGeneration ?: generation,
            enabled = phase == OfficialPhase.RUNNING || phase == OfficialPhase.STOPPING,
        )

    fun toMap(): Map<String, Any?> = mapOf(
        "phase" to phase.name.lowercase(),
        "desiredEnabled" to desiredEnabled,
        "account" to account,
        "generation" to generation,
        "activeGeneration" to activeGeneration,
        "installedVersion" to installedVersion,
        "baseUrl" to baseUrl,
        "launchToken" to launchToken,
        "pageOpen" to pageOpen,
        "pageTarget" to pageTarget,
        "error" to error?.let { mapOf("code" to it.code, "message" to it.message) },
        "exitEvidence" to exitEvidence?.toMap(),
        "stopTimedOut" to stopTimedOut,
        "installProgress" to installProgress,
        "runningTasks" to runningTasks,
        "pendingApprovals" to pendingApprovals,
        "pendingApprovalRefs" to pendingApprovalRefs.map {
            mapOf(
                "runId" to it.runId,
                "sessionId" to (it.sessionId ?: ""),
                "revision" to it.revision,
            )
        },
        "queuedTasks" to queuedTasks,
        "updatedAtMs" to updatedAtMs,
        "capabilities" to mapOf(
            "standaloneHome" to standaloneHomeCapability.standaloneHome,
            "standaloneHomeIsolation" to standaloneHomeCapability.standaloneHomeIsolation,
        ),
    )
}

data class OfficialInstallOutcome(
    val ok: Boolean,
    val runtimeVersion: String? = null,
    val error: OfficialRuntimeError? = null,
)

data class OfficialReadyInfo(
    val generation: Int,
    val baseUrl: String,
    val launchToken: String,
    val serviceAvailable: Boolean,
    val authenticated: Boolean,
)

data class OfficialStopRequest(
    val generation: Int,
    val cancelTasks: Boolean,
    val reason: OfficialStopReason,
)

/**
 * Native runtime boundary. The private DSH runtime build implements this with
 * dsh-go style RuntimeInstaller/RuntimeController/DshProcess; tests use a
 * controllable fake. `inspect()` is a synchronous read of the actual native
 * state; callbacks may arrive on any thread and must be treated as stale when
 * their generation no longer matches.
 */
interface OfficialRuntimeDriver : OfficialSessionNativeDriver {
    /** Explicit standalone-home and data-isolation declaration; false by default. */
    fun standaloneHomeCapability(): OfficialStandaloneHomeCapability =
        OfficialStandaloneHomeCapability()

    fun inspect(): OfficialRuntimeSnapshot

    fun install(generation: Int, onDone: (OfficialInstallOutcome) -> Unit)

    fun start(
        generation: Int,
        account: String,
        runtimeVersion: String,
        onReady: (OfficialReadyInfo) -> Unit,
        onFailed: (OfficialRuntimeError) -> Unit,
    )

    /** Stops accepting new tasks/wakeups for [generation]. Idempotent. */
    fun blockAdmission(generation: Int) {}

    /** Withdraws a pending start/install intent; the engine must not start later. Idempotent. */
    fun cancelPendingStart(generation: Int) {}

    /** Submits an engine stop request. Submission is not exit; observe [inspect]. */
    fun requestStop(request: OfficialStopRequest)

    /** Releases UI page resources for [generation] (WebView/page). Idempotent. */
    fun releasePage(generation: Int) {}

    /** Detaches/tracks a page attached for [generation]. Optional adapter hook. */
    fun attachPage(generation: Int) {}

    /**
     * DshService "停止操作": stops exactly [taskId] (a phone task) and never the
     * engine. Returns whether the task was found and stopped.
     */
    fun stopPhoneTask(taskId: Long): Boolean = false

    /**
     * R3/G3a: delivers [material] (the `jingyu-persona` binding, persona prompt,
     * T1 time snapshot and memory-source annotation) to the running instance.
     * The coordinator has already checked engine state, account, preset and
     * generation freshness; a driver may still refuse with a reason from
     * [OfficialAgentBindingReason] (for example `stale_generation`).
     *
     * The default is an honest failure: until the private DSH driver overrides
     * this, nothing is installed and the call settles as `runtime_unavailable`
     * (`accepted=false`). Invoke [onDone] exactly once, from any thread. The
     * material contains persona text: never log it or copy it into errors.
     */
    fun bindAgentMaterial(
        material: OfficialAgentMaterial,
        onDone: (OfficialAgentBindingOutcome) -> Unit,
    ) {
        onDone(
            OfficialAgentBindingOutcome(
                accepted = false,
                reason = OfficialAgentBindingReason.RUNTIME_UNAVAILABLE,
            ),
        )
    }

    /**
     * R3/G3a: withdraws agent bindings for [account] (only [aiId]'s when not
     * null; `aiId` may match `aiProfileId` or `aiAccountId`) and clears any
     * credentials/material derived from them. Called for explicit revocations,
     * `revokeAccount` cascade and account switches; never for plain stops.
     * Default: no bindings exist, so no-op. A throwing driver is tolerated by
     * the coordinator: the visible settlement stays idempotent and accepted.
     */
    fun revokeAgentBinding(account: String, aiId: String?) {}
}

/** Durable store for the switch record. Writes must be durable before side effects. */
interface OfficialRuntimeStore {
    fun read(): OfficialRuntimeRecord?

    fun write(record: OfficialRuntimeRecord)
}

fun interface OfficialCancellable {
    fun cancel()
}

/**
 * Single serial actor queue + timers. Production implementations post to one
 * HandlerThread; tests use a manual scheduler so slow exits, timeouts and
 * reclaim can be driven deterministically.
 */
interface OfficialRuntimeScheduler {
    fun execute(block: () -> Unit)

    fun schedule(delayMs: Long, block: () -> Unit): OfficialCancellable

    fun nowMs(): Long
}

data class OfficialRuntimeConfig(
    val stopTimeoutMs: Long = 10_000L,
    val stopPollIntervalMs: Long = 100L,
    /** Slower poll while a timed-out stop is still tracked in the background. */
    val stopTimeoutPollIntervalMs: Long = 1_000L,
) {
    init {
        require(stopTimeoutMs > 0) { "stopTimeoutMs must be positive" }
        require(stopPollIntervalMs > 0) { "stopPollIntervalMs must be positive" }
        require(stopTimeoutPollIntervalMs > 0) { "stopTimeoutPollIntervalMs must be positive" }
    }
}
