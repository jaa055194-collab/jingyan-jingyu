package com.jingyu.client_flutter.official

/**
 * Thread-safe, generation-scoped view of the resources owned by this adapter.
 *
 * The foreground service and notification belong to the public host shell, not
 * this private driver, so `serviceRunning` and `notificationVisible` remain
 * false here. Process, loopback listener, launch grant and page are reported
 * only from observed lifecycle transitions. Unknown native task/session fields
 * stay at zero/null instead of inventing engine telemetry.
 */
internal class PrivateDshRuntimeState(initialInstalledVersion: String? = null) {
    private var installing: Boolean = false
    private var installGeneration: Int? = null
    private var progress: Double? = null
    private var installedVersion: String? = initialInstalledVersion
    private var processAlive: Boolean = false
    private var processGeneration: Int? = null
    private var listenerOpen: Boolean = false
    private var launchGrantValid: Boolean = false
    private var ready: Boolean = false
    private var authenticated: Boolean = false
    private var pageAttached: Boolean = false
    private var activeGeneration: Int? = null
    private var activeAccount: String? = null
    private var baseUrl: String? = null
    private var launchToken: String? = null
    private var lastError: OfficialRuntimeError? = null
    private var stopRequested: Boolean = false

    @Synchronized
    fun beginInstall(generation: Int) {
        installing = true
        installGeneration = generation
        progress = null
        // Do not advertise the previous/active marker as the APK's runtime while
        // a different archive is being verified.
        installedVersion = null
        lastError = null
        stopRequested = false
        clearLaunchGrant()
    }

    @Synchronized
    fun installProgress(done: Long, total: Long) {
        if (!installing || total <= 0) return
        progress = (done.toDouble() / total.toDouble()).coerceIn(0.0, 1.0)
    }

    @Synchronized
    fun completeInstall(version: String, generation: Int? = null) {
        if (generation != null && installGeneration != generation) return
        installing = false
        installGeneration = null
        progress = null
        installedVersion = version
        lastError = null
        stopRequested = false
    }

    @Synchronized
    fun failInstall(generation: Int, error: OfficialRuntimeError) {
        if (installGeneration != null && installGeneration != generation) return
        installing = false
        installGeneration = null
        progress = null
        lastError = error
        if (activeGeneration == generation) {
            activeGeneration = null
            activeAccount = null
        }
    }

    @Synchronized
    fun beginStart(generation: Int, account: String) {
        activeGeneration = generation
        activeAccount = account
        processAlive = false
        processGeneration = null
        listenerOpen = false
        pageAttached = false
        stopRequested = false
        lastError = null
        clearLaunchGrant()
    }

    @Synchronized
    fun markProcessStarted(generation: Int) {
        if (activeGeneration != generation || stopRequested) return
        processAlive = true
        processGeneration = generation
    }

    @Synchronized
    fun markReady(generation: Int, baseUrl: String, token: String) {
        if (activeGeneration != generation || stopRequested || token.isEmpty() || baseUrl.isBlank()) return
        processAlive = true
        processGeneration = generation
        listenerOpen = true
        launchGrantValid = true
        ready = true
        authenticated = true
        this.baseUrl = baseUrl
        launchToken = token
        lastError = null
    }

    @Synchronized
    fun attachPage(generation: Int) {
        if (activeGeneration == generation && ready && !stopRequested) pageAttached = true
    }

    @Synchronized
    fun releasePage(generation: Int) {
        if (activeGeneration == generation) {
            pageAttached = false
            clearIdentityIfInactive()
        }
    }

    @Synchronized
    fun submitStop(generation: Int) {
        if (activeGeneration != generation && processGeneration != generation) return
        stopRequested = true
        clearLaunchGrant()
        // Keep processAlive/listenerOpen until processExited confirms them;
        // the public exit verifier must never treat submission as exit.
    }

    @Synchronized
    fun cancelPending(generation: Int) {
        if (installing && installGeneration == generation) {
            installing = false
            installGeneration = null
            progress = null
        }
        if (activeGeneration == generation) {
            clearLaunchGrant()
            if (!processAlive) {
                activeGeneration = null
                activeAccount = null
            }
        }
    }

    @Synchronized
    fun failStart(generation: Int, error: OfficialRuntimeError) {
        if (activeGeneration != generation && processGeneration != generation) return
        clearLaunchGrant()
        lastError = error
        if (activeGeneration == generation && !processAlive) {
            activeGeneration = null
            activeAccount = null
        }
    }

    @Synchronized
    fun processExited(generation: Int, error: OfficialRuntimeError? = null) {
        if (processGeneration != generation) return
        processAlive = false
        processGeneration = null
        listenerOpen = false
        clearLaunchGrant()
        if (activeGeneration == generation) {
            lastError = error
            stopRequested = false
            clearIdentityIfInactive()
        }
    }

    @Synchronized
    fun snapshot(): OfficialRuntimeSnapshot = OfficialRuntimeSnapshot(
        installing = installing,
        // Public OfficialRuntimeService and its notification are owned by the
        // host shell; driver stop/exit completion is reported through process,
        // listener, grant and page below.
        serviceRunning = false,
        processAlive = processAlive,
        listenerOpen = listenerOpen,
        launchGrantValid = launchGrantValid,
        notificationVisible = false,
        pageAttached = pageAttached,
        ready = ready,
        authenticated = authenticated,
        activeGeneration = activeGeneration,
        activeAccount = activeAccount,
        runtimeVersion = if (installing) null else installedVersion,
        baseUrl = baseUrl,
        launchToken = launchToken,
        installProgress = progress,
        lastError = lastError,
    )

    private fun clearLaunchGrant() {
        launchGrantValid = false
        ready = false
        authenticated = false
        if (!processAlive) listenerOpen = false
        baseUrl = null
        launchToken = null
    }

    private fun clearIdentityIfInactive() {
        if (!processAlive && !pageAttached) {
            activeGeneration = null
            activeAccount = null
        }
    }
}
