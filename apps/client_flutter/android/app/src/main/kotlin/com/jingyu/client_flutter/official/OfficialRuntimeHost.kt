package com.jingyu.client_flutter.official

import android.content.Context
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Driver used until the private DSH runtime build injects its own implementation.
 * It never pretends to be running: enable fails with a readable error and every
 * inspect reports an empty native state, so the coordinator settles in FAILED.
 */
class UnavailableOfficialRuntimeDriver : OfficialRuntimeDriver {
    override fun inspect(): OfficialRuntimeSnapshot = OfficialRuntimeSnapshot()

    override fun install(generation: Int, onDone: (OfficialInstallOutcome) -> Unit) {
        onDone(
            OfficialInstallOutcome(
                ok = false,
                runtimeVersion = null,
                error = OfficialRuntimeError("runtime_unavailable", "本机 DSH 运行时尚未接入，无法开启 Agent 能力"),
            ),
        )
    }

    override fun start(
        generation: Int,
        account: String,
        runtimeVersion: String,
        onReady: (OfficialReadyInfo) -> Unit,
        onFailed: (OfficialRuntimeError) -> Unit,
    ) {
        onFailed(OfficialRuntimeError("runtime_unavailable", "本机 DSH 运行时尚未接入，无法开启 Agent 能力"))
    }

    override fun requestStop(request: OfficialStopRequest) {
        // Nothing is running; exit evidence is already clean.
    }

    override fun bindAgentMaterial(
        material: OfficialAgentMaterial,
        onDone: (OfficialAgentBindingOutcome) -> Unit,
    ) {
        // No private runtime means no place to deliver persona material: fail
        // honestly and never echo the material in the reason.
        onDone(
            OfficialAgentBindingOutcome(
                accepted = false,
                reason = OfficialAgentBindingReason.RUNTIME_UNAVAILABLE,
            ),
        )
    }

    override fun revokeAgentBinding(account: String, aiId: String?) {
        // Nothing was ever delivered, so there is nothing to withdraw.
    }
}

private class SwitchableOfficialRuntimeDriver : OfficialRuntimeDriver {
    @Volatile
    var delegate: OfficialRuntimeDriver = UnavailableOfficialRuntimeDriver()

    override fun standaloneHomeCapability(): OfficialStandaloneHomeCapability =
        delegate.standaloneHomeCapability()

    override fun inspect(): OfficialRuntimeSnapshot = delegate.inspect()

    override fun install(generation: Int, onDone: (OfficialInstallOutcome) -> Unit) =
        delegate.install(generation, onDone)

    override fun start(
        generation: Int,
        account: String,
        runtimeVersion: String,
        onReady: (OfficialReadyInfo) -> Unit,
        onFailed: (OfficialRuntimeError) -> Unit,
    ) = delegate.start(generation, account, runtimeVersion, onReady, onFailed)

    override fun blockAdmission(generation: Int) = delegate.blockAdmission(generation)

    override fun cancelPendingStart(generation: Int) = delegate.cancelPendingStart(generation)

    override fun requestStop(request: OfficialStopRequest) = delegate.requestStop(request)

    override fun releasePage(generation: Int) = delegate.releasePage(generation)

    override fun attachPage(generation: Int) = delegate.attachPage(generation)

    override fun stopPhoneTask(taskId: Long): Boolean = delegate.stopPhoneTask(taskId)

    override fun bindAgentMaterial(
        material: OfficialAgentMaterial,
        onDone: (OfficialAgentBindingOutcome) -> Unit,
    ) = delegate.bindAgentMaterial(material, onDone)

    override fun revokeAgentBinding(account: String, aiId: String?) =
        delegate.revokeAgentBinding(account, aiId)

    override fun inspectSession(
        request: OfficialSessionInspectRequest,
        onDone: (OfficialSessionInspection) -> Unit,
    ) = delegate.inspectSession(request, onDone)

    override fun createSeededSession(
        request: OfficialSessionCreateRequest,
        onDone: (OfficialSessionCreateOutcome) -> Unit,
    ) = delegate.createSeededSession(request, onDone)

    override fun attachSession(
        request: OfficialSessionAttachRequest,
        onDone: (OfficialSessionAttachOutcome) -> Unit,
    ) = delegate.attachSession(request, onDone)

    override fun retireSession(
        request: OfficialSessionRetireRequest,
        onDone: (OfficialSessionRetireOutcome) -> Unit,
    ) = delegate.retireSession(request, onDone)

    override fun appendSeededEvents(
        request: OfficialSessionAppendRequest,
        onDone: (OfficialSessionAppendOutcome) -> Unit,
    ) = delegate.appendSeededEvents(request, onDone)
}

/**
 * Process-wide owner of the single runtime coordinator (one serial actor, one
 * durable record, one foreground notification shell). The DSH runtime driver is
 * provided by the private integration build through [installDriver]; everything
 * else (persistence, generation, ordering, exit evidence, bridge) lives here.
 */
class OfficialRuntimeHost private constructor(context: Context) {
    private val app = context.applicationContext
    private val scheduler = HandlerThreadScheduler()
    private val driver = SwitchableOfficialRuntimeDriver()
    private val listeners = CopyOnWriteArrayList<(OfficialRuntimeStatus) -> Unit>()

    val coordinator: OfficialRuntimeCoordinator

    init {
        coordinator = OfficialRuntimeCoordinator(
            driver = driver,
            store = SharedPreferencesOfficialRuntimeStore(app),
            scheduler = scheduler,
            onStatus = { status ->
                for (listener in listeners) {
                    runCatching { listener(status) }
                }
            },
        )
        addListener { status -> runCatching { OfficialRuntimeService.sync(app, status) } }
        coordinator.start()
    }

    /** Injects the real DSH runtime driver; the private integration calls this once. */
    fun installDriver(implementation: OfficialRuntimeDriver) {
        driver.delegate = implementation
        // Re-evaluate from the real native state instead of merely emitting the
        // stale one: adopt a matching live instance, seal a stale one, and never
        // let a closed intent stay un-cleaned.
        coordinator.reconcileFromNative()
    }

    fun addListener(listener: (OfficialRuntimeStatus) -> Unit) {
        listeners.add(listener)
    }

    fun removeListener(listener: (OfficialRuntimeStatus) -> Unit) {
        listeners.remove(listener)
    }

    companion object {
        @Volatile
        private var instance: OfficialRuntimeHost? = null

        fun get(context: Context): OfficialRuntimeHost = instance ?: synchronized(this) {
            instance ?: OfficialRuntimeHost(context.applicationContext).also { instance = it }
        }

        /** Hook for the private integration build to provide its DSH runtime driver. */
        fun installDriver(context: Context, implementation: OfficialRuntimeDriver) {
            get(context).installDriver(implementation)
        }
    }
}
