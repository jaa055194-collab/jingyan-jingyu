package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G1 (1/2) runtime coordinator tests.
 *
 * Acceptance coverage: cold start, default-off, persisted intent/generation,
 * same-generation idempotent enable, rapid toggles serialized by generation,
 * close during install (start intent revoked, never starts, cleanup at the
 * safe boundary), close during start (queued stop, late ready dropped),
 * account switch/revoke isolation, readable failures and retry with a new
 * generation.
 */
class OfficialRuntimeCoordinatorTest {

    private fun persistedRuntimeRig(): CoordinatorRig = CoordinatorRig(
        initialRecord = OfficialRuntimeRecord(
            desiredEnabled = false,
            account = "p1",
            generation = 4,
            installedVersion = "old",
        ),
    )

    private fun failPreflight(rig: CoordinatorRig) {
        // The fake normally creates native resources immediately. A real failed
        // installation preflight runs before ProcessBuilder.start().
        rig.driver.forceExit()
        rig.driver.runtimeVersion = null
        rig.driver.completeStartFailure(5, OfficialRuntimeError("runtime_not_installed", "运行环境不存在"))
    }

    @Test
    fun verifiedRuntimeVersionWinsOverAnOlderPreference() {
        val rig = persistedRuntimeRig()
        rig.driver.runtimeVersion = "verified"
        rig.start()
        rig.coordinator.setEnabled(true, "p1") {}

        assertEquals(listOf(Triple(5, "p1", "verified")), rig.driver.startCalls)
        assertEquals("verified", rig.store.record?.installedVersion)
        assertTrue(rig.driver.installCalls.isEmpty())
    }

    @Test
    fun missingRuntimeRecoversInPlaceWithoutLosingTheOriginalEnableReceipt() {
        val rig = persistedRuntimeRig()
        rig.start()
        val receipts = mutableListOf<ServiceReceipt>()
        rig.coordinator.setEnabled(true, "p1") { receipts.add(it) }
        failPreflight(rig)

        assertEquals(OfficialPhase.INSTALLING, rig.coordinator.status().phase)
        assertEquals(listOf(5), rig.driver.installCalls)
        assertNull(rig.store.record?.installedVersion)
        assertTrue(receipts.isEmpty())
        rig.driver.replayReady(5)
        assertEquals(OfficialPhase.INSTALLING, rig.coordinator.status().phase)
        rig.driver.completeInstall(5, runtimeVersion = "verified")
        assertEquals(listOf(Triple(5, "p1", "old"), Triple(5, "p1", "verified")), rig.driver.startCalls)
        assertEquals("verified", rig.store.record?.installedVersion)
        rig.driver.completeReady(5)

        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
        assertEquals(listOf(ServiceReceipt(5, true)), receipts)
    }

    @Test
    fun missingRuntimeAfterRecoveryFailsWithoutAnInstallLoop() {
        val rig = persistedRuntimeRig()
        rig.start()
        var receipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { receipt = it }
        failPreflight(rig)
        rig.driver.completeInstall(5, runtimeVersion = "verified")
        failPreflight(rig)

        assertEquals(listOf(5), rig.driver.installCalls)
        assertEquals(OfficialPhase.FAILED, rig.coordinator.status().phase)
        assertEquals("runtime_not_installed", rig.coordinator.status().error?.code)
        assertEquals(ServiceReceipt(5, false), receipt)
    }

    @Test
    fun missingRuntimeWithNativeResourcesStopsInsteadOfInstallingOverALiveInstance() {
        val rig = persistedRuntimeRig()
        rig.start()
        rig.coordinator.setEnabled(true, "p1") {}
        rig.driver.completeStartFailure(5, OfficialRuntimeError("runtime_not_installed", "运行环境不存在"))

        assertTrue(rig.driver.installCalls.isEmpty())
        assertEquals(5, rig.driver.stopCalls.single().generation)
        assertEquals("old", rig.store.record?.installedVersion)
    }

    @Test
    fun closeDuringRecoveryCannotRestartTheEngineAfterInstall() {
        val rig = persistedRuntimeRig()
        rig.start()
        var receipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { receipt = it }
        failPreflight(rig)
        rig.coordinator.setEnabled(false, "p1") {}
        rig.driver.completeInstall(5, runtimeVersion = "verified")

        assertEquals(listOf(Triple(5, "p1", "old")), rig.driver.startCalls)
        assertEquals(ServiceReceipt(5, false), receipt)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
    }

    @Test
    fun recoveryRespectsInstallerRefusalToReplaceAnExistingRoot() {
        val rig = persistedRuntimeRig()
        rig.start()
        rig.coordinator.setEnabled(true, "p1") {}
        failPreflight(rig)
        rig.driver.completeInstall(
            5,
            ok = false,
            error = OfficialRuntimeError("runtime_upgrade_blocked", "已有运行环境需保留"),
        )

        assertEquals(listOf(Triple(5, "p1", "old")), rig.driver.startCalls)
        assertEquals("runtime_upgrade_blocked", rig.coordinator.status().error?.code)
        assertEquals(OfficialPhase.FAILED, rig.coordinator.status().phase)
    }

    @Test
    fun coldStartDefaultsOffAndDoesNotTouchRuntime() {
        val rig = CoordinatorRig()
        rig.start()

        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
        assertEquals(0, status.generation)
        assertEquals(null, status.account)
        assertEquals(null, status.installedVersion)
        assertTrue(rig.driver.installCalls.isEmpty())
        assertTrue(rig.driver.startCalls.isEmpty())
        assertTrue(rig.driver.stopCalls.isEmpty())
        assertTrue(rig.store.writes.isEmpty())
    }

    @Test
    fun coldStartEnableInstallsStartsAndRunsAsNewGeneration() {
        val rig = CoordinatorRig()
        rig.start()

        var receipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { receipt = it }

        assertEquals(OfficialPhase.INSTALLING, rig.coordinator.status().phase)
        assertEquals(1, rig.coordinator.status().activeGeneration)
        assertEquals(listOf(1), rig.driver.installCalls)
        assertTrue(rig.driver.startCalls.isEmpty())
        assertNull(receipt)
        // Durable intent + generation were written before installing.
        assertEquals(
            OfficialRuntimeRecord(desiredEnabled = true, account = "p1", generation = 1, installedVersion = null),
            rig.store.record,
        )
        // Durable intent is written before allocation, then the generation is
        // persisted before the install side effect starts.
        assertEquals(
            listOf("persist:true:p1:0:null", "persist:true:p1:1:null", "install:1"),
            rig.log,
        )

        rig.driver.completeInstall(1, ok = true, runtimeVersion = "runtime-1")
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertEquals(listOf(Triple(1, "p1", "runtime-1")), rig.driver.startCalls)
        assertEquals("runtime-1", rig.store.record?.installedVersion)
        assertNull(receipt)

        rig.driver.completeReady(1)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
        assertEquals(ServiceReceipt(1, true), receipt)
        val status = rig.coordinator.status()
        assertEquals("http://127.0.0.1:4517/", status.baseUrl)
        assertEquals("launch-1", status.launchToken)
        assertEquals(ServiceReceipt(1, true), status.receipt)
        assertTrue(rig.statuses.any { it.phase == OfficialPhase.RUNNING && it.receipt == ServiceReceipt(1, true) })
    }

    @Test
    fun enableReusesInstalledRuntimeVersionWithoutReinstalling() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "p1",
                generation = 4,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()

        var receipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { receipt = it }

        // Already installed: cold enable goes straight to starting as generation 5.
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertEquals(5, rig.coordinator.status().generation)
        assertTrue(rig.driver.installCalls.isEmpty())
        assertEquals(listOf(Triple(5, "p1", "runtime-1")), rig.driver.startCalls)
        assertEquals(5, rig.store.record?.generation)

        rig.driver.completeReady(5)
        assertEquals(ServiceReceipt(5, true), receipt)
    }

    @Test
    fun duplicateEnableDuringInstallMergesIntoOneRun() {
        val rig = CoordinatorRig()
        rig.start()

        var first: ServiceReceipt? = null
        var second: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { first = it }
        rig.coordinator.setEnabled(true, "p1") { second = it }

        assertEquals(listOf(1), rig.driver.installCalls)
        assertNull(first)
        assertNull(second)

        rig.driver.completeInstall(1, ok = true, runtimeVersion = "runtime-1")
        assertEquals(1, rig.driver.startCalls.size)
        rig.driver.completeReady(1)

        assertEquals(ServiceReceipt(1, true), first)
        assertEquals(ServiceReceipt(1, true), second)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)

        // Same-generation enable while running is idempotent: no second start.
        var third: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { third = it }
        assertEquals(ServiceReceipt(1, true), third)
        assertEquals(1, rig.driver.startCalls.size)
        assertEquals(1, rig.store.record?.generation)
    }

    @Test
    fun closeDuringInstallRevokesStartIntentAndNeverStarts() {
        val rig = CoordinatorRig()
        rig.start()

        var enableReceipt: ServiceReceipt? = null
        var closeReceipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { enableReceipt = it }
        rig.coordinator.setEnabled(false, "p1") { closeReceipt = it }

        // Intent revoked immediately; installing continues to its safe boundary.
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertEquals(ServiceReceipt(1, false), enableReceipt)
        assertNull(closeReceipt)
        assertFalse(rig.coordinator.status().desiredEnabled)
        assertTrue(rig.driver.cancelledStarts.contains(1))
        assertTrue(rig.driver.blockedAdmission.contains(1))
        assertTrue(rig.driver.startCalls.isEmpty())
        assertTrue(rig.driver.stopCalls.isEmpty())

        // Install finishes after the user already closed: it must still not start.
        rig.driver.completeInstall(1, ok = true, runtimeVersion = "runtime-1")

        assertEquals(ServiceReceipt(1, false), closeReceipt)
        assertTrue("engine must never start after close during install", rig.driver.startCalls.isEmpty())
        val stop = rig.driver.stopCalls.single()
        assertEquals(1, stop.generation)
        assertFalse(stop.cancelTasks)
        assertEquals(OfficialStopReason.CLOSE, stop.reason)
        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
        assertEquals("runtime-1", status.installedVersion)
        assertEquals("runtime-1", rig.store.record?.installedVersion)

        // The verified install is reusable: the next enable starts without install.
        var next: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { next = it }
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertEquals(2, rig.coordinator.status().generation)
        assertEquals(listOf(1), rig.driver.installCalls)
        assertEquals(Triple(2, "p1", "runtime-1"), rig.driver.startCalls.single())
        rig.driver.completeReady(2)
        assertEquals(ServiceReceipt(2, true), next)
    }

    @Test
    fun closeDuringInstallWithFailedInstallStillCleansUpToOff() {
        val rig = CoordinatorRig()
        rig.start()

        var closeReceipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1")
        rig.coordinator.setEnabled(false, "p1") { closeReceipt = it }

        rig.driver.completeInstall(1, ok = false, error = OfficialRuntimeError("install_failed", "空间不足"))

        assertEquals(ServiceReceipt(1, false), closeReceipt)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertNull(rig.coordinator.status().error)
        assertTrue(rig.driver.startCalls.isEmpty())
        assertNull(rig.store.record?.installedVersion)
    }

    @Test
    fun closeDuringStartQueuesStopAndIgnoresLateReady() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "p1",
                generation = 0,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()
        rig.driver.stopExitDelayMs = 50L

        var enableReceipt: ServiceReceipt? = null
        var closeReceipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { enableReceipt = it }
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)

        rig.coordinator.setEnabled(false, "p1") { closeReceipt = it }
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertEquals(ServiceReceipt(1, false), enableReceipt)
        val stop = rig.driver.stopCalls.single()
        assertEquals(1, stop.generation)
        assertFalse(stop.cancelTasks)
        assertEquals(OfficialStopReason.CLOSE, stop.reason)
        assertNull(closeReceipt)

        // A late onReady for the revoked generation must not enter running.
        rig.driver.completeReady(1)
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertTrue(rig.statuses.none { it.phase == OfficialPhase.RUNNING })

        rig.scheduler.advanceBy(60L)
        assertEquals(ServiceReceipt(1, false), closeReceipt)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertEquals(ServiceReceipt(1, false), rig.coordinator.status().receipt)
    }

    @Test
    fun rapidOffOnWhileRunningSerializesNextGenerationAfterRealExit() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "p1",
                generation = 0,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()
        var first: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { first = it }
        rig.driver.completeReady(1)
        assertEquals(ServiceReceipt(1, true), first)
        assertEquals(1, rig.store.record?.generation)

        rig.driver.stopExitDelayMs = 50L
        var closeReceipt: ServiceReceipt? = null
        var reopenReceipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { closeReceipt = it }
        rig.coordinator.setEnabled(true, "p1") { reopenReceipt = it }

        // Off must settle before the next generation may start.
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertNull(closeReceipt)
        assertNull(reopenReceipt)
        assertEquals(1, rig.driver.startCalls.size)

        rig.scheduler.advanceBy(60L)
        // Verified exit settles the old request; the new intent starts generation 2.
        assertEquals(ServiceReceipt(1, false), closeReceipt)
        assertNull(reopenReceipt)
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertEquals(2, rig.coordinator.status().generation)
        assertEquals(
            listOf(Triple(1, "p1", "runtime-1"), Triple(2, "p1", "runtime-1")),
            rig.driver.startCalls,
        )
        assertEquals(1, rig.driver.stopCalls.size)
        assertTrue(
            "new generation starts only after the old stop request",
            rig.log.indexOf("requestStop:1:false:CLOSE") < rig.log.indexOf("start:2:p1:runtime-1"),
        )

        rig.driver.completeReady(2)
        assertEquals(ServiceReceipt(2, true), reopenReceipt)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
        assertEquals(2, rig.store.record?.generation)
    }

    @Test
    fun rapidToggleDuringInstallSerializesNextGenerationAfterCleanup() {
        val rig = CoordinatorRig()
        rig.start()

        var first: ServiceReceipt? = null
        var close: ServiceReceipt? = null
        var reopen: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { first = it }
        rig.coordinator.setEnabled(false, "p1") { close = it }
        rig.coordinator.setEnabled(true, "p1") { reopen = it }

        // gen 1 never starts; its install is still in flight.
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertEquals(ServiceReceipt(1, false), first)
        assertNull(close)
        assertNull(reopen)
        assertTrue(rig.driver.startCalls.isEmpty())

        rig.driver.completeInstall(1, ok = true, runtimeVersion = "runtime-1")
        // Safe boundary cleanup of gen 1 happened, then gen 2 starts with the verified runtime.
        assertEquals(ServiceReceipt(1, false), close)
        assertEquals(listOf(1), rig.driver.stopCalls.map { it.generation })
        assertEquals(listOf(Triple(2, "p1", "runtime-1")), rig.driver.startCalls)
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertNull(reopen)

        rig.driver.completeReady(2)
        assertEquals(ServiceReceipt(2, true), reopen)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
        assertEquals(2, rig.coordinator.status().generation)
    }

    @Test
    fun accountSwitchDuringStartingSealsOldGenerationAndStartsNewAccount() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "A",
                generation = 0,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()

        var first: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "A") { first = it }
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)

        var switched: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "B") { switched = it }

        // Switching accounts seals the old generation: stop with cancelTasks.
        assertEquals(ServiceReceipt(1, false), first)
        val stop = rig.driver.stopCalls.single()
        assertEquals(1, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.SWITCH_ACCOUNT, stop.reason)
        assertEquals(listOf(1), rig.driver.blockedAdmission)
        assertEquals(listOf(1), rig.driver.cancelledStarts)
        assertNull(switched)

        // A stale onReady callback replayed for the sealed generation is ignored.
        rig.driver.replayReady(1)
        assertTrue(rig.statuses.none { it.phase == OfficialPhase.RUNNING })

        rig.scheduler.advanceBy(20L)
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertEquals(2, rig.coordinator.status().activeGeneration)
        assertEquals(
            listOf(Triple(1, "A", "runtime-1"), Triple(2, "B", "runtime-1")),
            rig.driver.startCalls,
        )
        assertEquals("B", rig.coordinator.status().account)
        assertEquals("B", rig.store.record?.account)
        assertEquals(2, rig.store.record?.generation)

        rig.driver.completeReady(2)
        assertEquals(ServiceReceipt(2, true), switched)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
    }

    @Test
    fun disableWithDifferentAccountSealsOldRuntimeAndStaysOff() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "A",
                generation = 0,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()
        rig.coordinator.setEnabled(true, "A")
        rig.driver.completeReady(1)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)

        var receipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "B") { receipt = it }

        val stop = rig.driver.stopCalls.single()
        assertEquals(1, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.SWITCH_ACCOUNT, stop.reason)
        assertEquals(ServiceReceipt(1, false), receipt)
        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
        assertEquals("B", status.account)
        assertEquals(1, rig.driver.startCalls.size)
    }

    @Test
    fun revokeAccountIsolatesOtherAccountsAndSealsOwner() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "A",
                generation = 0,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()
        rig.coordinator.setEnabled(true, "A")
        rig.driver.completeReady(1)
        rig.driver.stopExitDelayMs = 50L

        // Another account's revocation never touches the running account.
        var other: ServiceReceipt? = null
        rig.coordinator.revokeAccount("B") { other = it }
        assertEquals(ServiceReceipt(1, true), other)
        assertTrue(rig.driver.stopCalls.isEmpty())
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
        assertEquals(1, rig.coordinator.status().activeGeneration)

        // Revoking the owner seals it with cancelTasks and reason REVOKE.
        var owner: ServiceReceipt? = null
        rig.coordinator.revokeAccount("A") { owner = it }
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        val stop = rig.driver.stopCalls.single()
        assertEquals(1, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.REVOKE, stop.reason)
        assertNull(owner)

        rig.scheduler.advanceBy(60L)
        assertEquals(ServiceReceipt(1, false), owner)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertFalse(rig.coordinator.status().desiredEnabled)
        assertEquals(1, rig.driver.startCalls.size)

        // A replayed stale onReady after revocation must not resurrect the engine.
        rig.driver.replayReady(1)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertEquals(OfficialPhase.OFF, rig.statuses.last().phase)
        assertFalse(rig.coordinator.status().desiredEnabled)
        assertEquals(1, rig.driver.startCalls.size)
    }

    @Test
    fun installFailureKeepsReadableErrorAndRetryUsesNewGeneration() {
        val rig = CoordinatorRig()
        rig.start()

        var first: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { first = it }
        rig.driver.completeInstall(
            1,
            ok = false,
            error = OfficialRuntimeError("install_failed", "存储空间不足"),
        )

        assertEquals(ServiceReceipt(1, false), first)
        var status = rig.coordinator.status()
        assertEquals(OfficialPhase.FAILED, status.phase)
        assertNotNull(status.error)
        assertEquals("install_failed", status.error?.code)
        assertEquals("存储空间不足", status.error?.message)
        assertTrue(rig.driver.startCalls.isEmpty())
        assertNull(rig.store.record?.installedVersion)

        var retry: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { retry = it }
        assertEquals(listOf(1, 2), rig.driver.installCalls)
        assertEquals(OfficialPhase.INSTALLING, rig.coordinator.status().phase)
        assertNull(rig.coordinator.status().error)
        assertEquals(2, rig.coordinator.status().generation)

        rig.driver.completeInstall(2, ok = true, runtimeVersion = "runtime-2")
        rig.driver.completeReady(2)
        assertEquals(ServiceReceipt(2, true), retry)
        status = rig.coordinator.status()
        assertEquals(OfficialPhase.RUNNING, status.phase)
        assertEquals("runtime-2", status.installedVersion)
    }

    @Test
    fun startFailureIsReadableAndCloseAfterFailureSettlesOff() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "p1",
                generation = 0,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()

        var first: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { first = it }
        rig.driver.completeStartFailure(1, OfficialRuntimeError("service_unavailable", "引擎服务不可用"))

        assertEquals(ServiceReceipt(1, false), first)
        var status = rig.coordinator.status()
        assertEquals(OfficialPhase.FAILED, status.phase)
        assertEquals("service_unavailable", status.error?.code)
        assertNull(status.error?.message?.let { if (it.contains("token")) "leak" else null })

        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { close = it }
        assertEquals(ServiceReceipt(1, false), close)
        status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
        assertNull(status.error)
        // Runtime version survives failure for the next try.
        assertEquals("runtime-1", rig.store.record?.installedVersion)
    }

    @Test
    fun previousRuntimeVersionSurvivesStartFailureAndIsReusedOnRetry() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "p1",
                generation = 2,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()

        rig.coordinator.setEnabled(true, "p1")
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        rig.driver.completeStartFailure(3, OfficialRuntimeError("start_failed", "引擎启动失败"))
        assertEquals(OfficialPhase.FAILED, rig.coordinator.status().phase)

        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { close = it }
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertEquals(ServiceReceipt(3, false), close)

        var retry: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { retry = it }
        assertEquals(4, rig.coordinator.status().generation)
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertTrue("installed runtime must not be re-installed", rig.driver.installCalls.isEmpty())
        assertEquals(
            listOf(Triple(3, "p1", "runtime-1"), Triple(4, "p1", "runtime-1")),
            rig.driver.startCalls,
        )
        rig.driver.completeReady(4)
        assertEquals(ServiceReceipt(4, true), retry)
    }

    @Test
    fun persistedIntentAndGenerationSurviveCoordinatorRestart() {
        val rig = CoordinatorRig()
        rig.start()
        var enabled: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { enabled = it }
        rig.driver.completeInstall(1, ok = true, runtimeVersion = "runtime-1")
        rig.driver.completeReady(1)
        assertEquals(ServiceReceipt(1, true), enabled)

        var closed: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { closed = it }
        assertEquals(ServiceReceipt(1, false), closed)
        val persisted = rig.store.record
        assertEquals(
            OfficialRuntimeRecord(desiredEnabled = false, account = "p1", generation = 1, installedVersion = "runtime-1"),
            persisted,
        )

        // New process: same durable record, clean native snapshot.
        val restarted = CoordinatorRig(initialRecord = persisted)
        restarted.start()
        val status = restarted.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
        assertEquals(1, status.generation)
        assertEquals("runtime-1", status.installedVersion)
        assertTrue(restarted.driver.installCalls.isEmpty())

        var reopened: ServiceReceipt? = null
        restarted.coordinator.setEnabled(true, "p1") { reopened = it }
        assertEquals(2, restarted.coordinator.status().generation)
        assertEquals(OfficialPhase.STARTING, restarted.coordinator.status().phase)
        assertTrue(restarted.driver.installCalls.isEmpty())
        assertEquals(Triple(2, "p1", "runtime-1"), restarted.driver.startCalls.single())
        restarted.driver.completeReady(2)
        assertEquals(ServiceReceipt(2, true), reopened)
    }

    @Test
    fun disableWhileAlreadyOffIsIdempotent() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "p1",
                generation = 3,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()

        var receipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { receipt = it }
        assertEquals(ServiceReceipt(3, false), receipt)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertEquals(3, rig.coordinator.status().generation)
        assertTrue(rig.driver.installCalls.isEmpty())
        assertTrue(rig.driver.startCalls.isEmpty())
        assertTrue(rig.driver.stopCalls.isEmpty())
    }
}
