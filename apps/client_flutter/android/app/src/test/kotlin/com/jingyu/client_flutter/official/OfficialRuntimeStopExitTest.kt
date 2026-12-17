package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G1 (2/2) stop & exit verification tests.
 *
 * Acceptance coverage: verified actual exit across all seven resources (service,
 * notification, process, subtasks, port, launch grant, page), slow exit, timeout
 * with honest "still stopping" and retry, save-progress vs cancel-tasks, DshService
 * phone-task stop vs engine stop separation, reclaim (live service adopted or
 * stale one cleaned), and force-stop (closed stays closed; running is not silently
 * revived; re-enable uses a new generation).
 */
class OfficialRuntimeStopExitTest {

    private fun runningRig(account: String = "p1"): CoordinatorRig {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = account,
                generation = 0,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()
        rig.coordinator.setEnabled(true, account)
        rig.driver.completeReady(1)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
        return rig
    }

    @Test
    fun timeoutThenEnableThenDisableResolvesAllWaiters() {
        val rig = runningRig()
        rig.driver.stopExitDelayMs = null
        var firstClose: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { firstClose = it }
        rig.scheduler.advanceBy(100L)
        assertEquals(ServiceReceipt(1, true), firstClose)
        assertTrue(rig.coordinator.status().stopTimedOut)

        var reopen: ServiceReceipt? = null
        var secondClose: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { reopen = it }
        assertNull(reopen)
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        rig.coordinator.setEnabled(false, "p1") { secondClose = it }

        // The pending reopen is superseded by the newer close and must not hang.
        assertEquals(ServiceReceipt(1, false), reopen)
        assertNull(secondClose)

        rig.scheduler.advanceBy(100L)
        assertEquals(ServiceReceipt(1, true), secondClose)
        assertTrue(rig.coordinator.status().stopTimedOut)

        rig.driver.forceExit()
        rig.scheduler.advanceBy(50L)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertEquals("no new generation may start while desired is off", 1, rig.driver.startCalls.size)
    }

    @Test
    fun enableWhileStoppingCancelledByNewerDisableResolvesBothWaiters() {
        val rig = runningRig()
        rig.driver.stopExitDelayMs = 50L
        var close: ServiceReceipt? = null
        var reopen: ServiceReceipt? = null
        var closeAgain: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { close = it }
        rig.coordinator.setEnabled(true, "p1") { reopen = it }
        rig.coordinator.setEnabled(false, "p1") { closeAgain = it }

        assertEquals(ServiceReceipt(1, false), reopen)
        assertNull(close)
        assertNull(closeAgain)

        rig.scheduler.advanceBy(60L)
        assertEquals(ServiceReceipt(1, false), close)
        assertEquals(ServiceReceipt(1, false), closeAgain)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertEquals("no new generation may start after the newer close", 1, rig.driver.startCalls.size)
        assertFalse(rig.store.record!!.desiredEnabled)
    }

    @Test
    fun newAccountIntentWhileStoppingCancelsOldAccountEnableWaiter() {
        val rig = runningRig("A")
        rig.driver.stopExitDelayMs = 50L
        var close: ServiceReceipt? = null
        var reopenA: ServiceReceipt? = null
        var openB: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "A") { close = it }
        rig.coordinator.setEnabled(true, "A") { reopenA = it }
        rig.coordinator.setEnabled(true, "B") { openB = it }

        // The queued reopen for A is superseded by the switch to B.
        assertEquals(ServiceReceipt(1, false), reopenA)
        assertNull(openB)
        // The in-flight stop is escalated to cancelTasks with SWITCH_ACCOUNT.
        assertEquals(2, rig.driver.stopCalls.size)
        assertTrue(rig.driver.stopCalls.last().cancelTasks)
        assertEquals(OfficialStopReason.SWITCH_ACCOUNT, rig.driver.stopCalls.last().reason)

        rig.scheduler.advanceBy(60L)
        assertEquals(ServiceReceipt(1, false), close)
        assertEquals(2, rig.coordinator.status().generation)
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertEquals("B", rig.coordinator.status().account)
        assertEquals(Triple(2, "B", "runtime-1"), rig.driver.startCalls.last())

        rig.driver.completeReady(2)
        assertEquals(ServiceReceipt(2, true), openB)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
    }

    @Test
    fun exitVerifierReportsEachMissingResource() {
        val verifier = OfficialExitVerifier()
        assertTrue(verifier.isComplete(OfficialRuntimeSnapshot()))
        val cases = listOf(
            "service" to OfficialRuntimeSnapshot(serviceRunning = true),
            "notification" to OfficialRuntimeSnapshot(notificationVisible = true),
            "process" to OfficialRuntimeSnapshot(processAlive = true),
            "subtasks" to OfficialRuntimeSnapshot(runningSubtasks = 1),
            "port" to OfficialRuntimeSnapshot(listenerOpen = true),
            "launch_grant" to OfficialRuntimeSnapshot(launchGrantValid = true),
            "page" to OfficialRuntimeSnapshot(pageAttached = true),
        )
        for ((pending, snapshot) in cases) {
            val evidence = verifier.evaluate(snapshot)
            assertFalse("$pending must block exit", evidence.complete)
            assertEquals(listOf(pending), evidence.pending)
            assertEquals(evidence, OfficialExitEvidence.from(snapshot))
        }
    }

    @Test
    fun closeWaitsForEveryExitResourceBeforeReportingOff() {
        val rig = runningRig()
        rig.coordinator.openOfficialUi("session-1")
        rig.driver.phoneTasks.add(701L)
        rig.driver.childSubtasks = 1
        rig.driver.stopExitDelayMs = 0L
        val allResources = listOf("service", "notification", "process", "subtasks", "port", "grant", "page")
        rig.driver.holdOnExit.addAll(allResources)

        var closeReceipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { closeReceipt = it }

        // Stop was requested, but nothing is closed while every resource is still held.
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertNull(closeReceipt)
        assertEquals(1, rig.driver.stopCalls.size)
        val initialPending = rig.coordinator.status().exitEvidence?.pending
        assertEquals(
            listOf("service", "notification", "process", "subtasks", "port", "launch_grant", "page"),
            initialPending,
        )
        assertFalse(rig.coordinator.status().exitEvidence!!.complete)

        val released = mutableListOf<String>()
        for (key in allResources) {
            rig.driver.releaseHeld(key)
            released.add(key)
            rig.scheduler.advanceBy(10L)
            val status = rig.coordinator.status()
            if (key != allResources.last()) {
                assertEquals("still stopping after releasing $key", OfficialPhase.STOPPING, status.phase)
                assertNull("must not report off while resources remain (after $key)", closeReceipt)
                val still = status.exitEvidence!!.pending
                assertFalse("$key must no longer be pending", still.contains(pendingName(key)))
                assertTrue(status.exitEvidence!!.pending.isNotEmpty())
            }
        }

        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertEquals(ServiceReceipt(1, false), closeReceipt)
        assertEquals(emptyList<String>(), rig.coordinator.status().exitEvidence?.pending)
        assertTrue(rig.coordinator.status().exitEvidence!!.complete)
        assertFalse(rig.store.record!!.desiredEnabled)
    }

    private fun pendingName(key: String): String = when (key) {
        "service" -> "service"
        "notification" -> "notification"
        "process" -> "process"
        "subtasks" -> "subtasks"
        "port" -> "port"
        "grant" -> "launch_grant"
        "page" -> "page"
        else -> error("unknown key $key")
    }

    @Test
    fun stopTimeoutReportsStillStoppingAndLateExitSettlesOff() {
        val rig = runningRig()
        rig.driver.stopExitDelayMs = null

        var closeReceipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { closeReceipt = it }
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertNull(closeReceipt)

        rig.scheduler.advanceBy(100L)

        var status = rig.coordinator.status()
        assertEquals(OfficialPhase.STOPPING, status.phase)
        assertTrue(status.stopTimedOut)
        assertEquals("stop_timeout", status.error?.code)
        assertEquals("timeout must resolve the close request honestly as still active", ServiceReceipt(1, true), closeReceipt)
        assertEquals(ServiceReceipt(1, true), status.receipt)
        assertFalse(status.exitEvidence!!.complete)

        // Resources are released later; slow background polling settles off even
        // after the timeout, without a second close callback.
        rig.driver.forceExit()
        rig.scheduler.advanceBy(50L)

        status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.stopTimedOut)
        assertNull(status.error)
        assertTrue(status.exitEvidence!!.complete)
        assertEquals(ServiceReceipt(1, false), status.receipt)
        // The close waiter was already resolved at timeout and is not called twice.
        assertEquals(ServiceReceipt(1, true), closeReceipt)
    }

    @Test
    fun retryStopReissuesStopAndSettlesAfterVerifiedExit() {
        val rig = runningRig()
        rig.driver.stopExitDelayMs = null

        var firstClose: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { firstClose = it }
        rig.scheduler.advanceBy(100L)
        assertEquals(ServiceReceipt(1, true), firstClose)
        assertEquals(1, rig.driver.stopCalls.size)

        // Retry while still blocked: re-issues stop and gets a fresh timeout window.
        var retryOne: ServiceReceipt? = null
        rig.coordinator.retryStop { retryOne = it }
        assertEquals(2, rig.driver.stopCalls.size)
        assertEquals(1, rig.driver.stopCalls.last().generation)
        assertFalse(rig.coordinator.status().stopTimedOut)
        assertNull(rig.coordinator.status().error)
        assertNull(retryOne)
        rig.scheduler.advanceBy(100L)
        assertEquals(ServiceReceipt(1, true), retryOne)
        assertTrue(rig.coordinator.status().stopTimedOut)

        // Once the engine can actually exit, retry verifies the exit and settles off.
        rig.driver.stopExitDelayMs = 0L
        var retryTwo: ServiceReceipt? = null
        rig.coordinator.retryStop { retryTwo = it }
        assertEquals(3, rig.driver.stopCalls.size)
        assertEquals(ServiceReceipt(1, false), retryTwo)
        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.stopTimedOut)
        assertNull(status.error)
        assertTrue(status.exitEvidence!!.complete)
    }

    @Test
    fun saveProgressAndCancelTasksArePassedToTheStopRequest() {
        val rig = runningRig()

        var saveClose: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { saveClose = it }
        assertEquals(ServiceReceipt(1, false), saveClose)
        assertEquals(1, rig.driver.stopCalls.size)
        assertFalse(rig.driver.stopCalls[0].cancelTasks)
        assertEquals(OfficialStopReason.CLOSE, rig.driver.stopCalls[0].reason)

        rig.coordinator.setEnabled(true, "p1")
        rig.driver.completeReady(2)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)

        var cancelClose: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1", OfficialCloseMode.CANCEL_TASKS) { cancelClose = it }
        assertEquals(ServiceReceipt(2, false), cancelClose)
        assertEquals(2, rig.driver.stopCalls.size)
        assertTrue(rig.driver.stopCalls[1].cancelTasks)
        assertEquals(OfficialStopReason.CLOSE, rig.driver.stopCalls[1].reason)
        assertEquals(2, rig.driver.stopCalls[1].generation)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
    }

    @Test
    fun phoneTaskStopOnlyStopsThatTaskAndKeepsEngineRunning() {
        val rig = runningRig()
        rig.driver.phoneTasks.addAll(listOf(101L, 102L))
        rig.driver.childSubtasks = 1
        rig.driver.runningTasks = 3

        var accepted: Boolean? = null
        rig.coordinator.stopPhoneTask(101L) { accepted = it }
        assertEquals(true, accepted)
        assertEquals(setOf(102L), rig.driver.phoneTasks)
        var status = rig.coordinator.status()
        assertEquals(OfficialPhase.RUNNING, status.phase)
        assertEquals(1, status.generation)
        assertEquals(1, status.activeGeneration)
        assertTrue(status.desiredEnabled)
        assertEquals(ServiceReceipt(1, true), status.receipt)
        assertTrue("phone-task stop must not stop the engine", rig.driver.stopCalls.isEmpty())

        var unknown: Boolean? = null
        rig.coordinator.stopPhoneTask(999L) { unknown = it }
        assertEquals(false, unknown)
        assertEquals(setOf(102L), rig.driver.phoneTasks)

        var second: Boolean? = null
        rig.coordinator.stopPhoneTask(102L) { second = it }
        assertEquals(true, second)
        assertTrue(rig.driver.phoneTasks.isEmpty())
        status = rig.coordinator.status()
        assertEquals(OfficialPhase.RUNNING, status.phase)
        assertEquals(1, status.activeGeneration)
        assertTrue(rig.driver.stopCalls.isEmpty())

        // Closing the engine is the separate path and drains the remaining subtask.
        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { close = it }
        assertEquals(ServiceReceipt(1, false), close)
        assertEquals(1, rig.driver.stopCalls.size)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
    }

    @Test
    fun notificationActionsSeparateStopPhoneTaskFromStopEngine() {
        val actions = OfficialRuntimeActions
        assertEquals(
            OfficialRuntimeActions.Command.StopPhoneTask(42L),
            actions.parse(actions.ACTION_STOP_PHONE_TASK, 42L),
        )
        assertEquals(
            OfficialRuntimeActions.Command.StopEngine,
            actions.parse(actions.ACTION_STOP_ENGINE, null),
        )
        // Even if an id is attached, the engine-stop action only closes the engine.
        assertEquals(
            OfficialRuntimeActions.Command.StopEngine,
            actions.parse(actions.ACTION_STOP_ENGINE, 42L),
        )
        assertEquals(
            OfficialRuntimeActions.Command.Invalid,
            actions.parse(actions.ACTION_STOP_PHONE_TASK, null),
        )
        assertEquals(
            OfficialRuntimeActions.Command.Sync,
            actions.parse(actions.ACTION_SYNC, null),
        )
        assertEquals(OfficialRuntimeActions.Command.Invalid, actions.parse("other", null))
        assertEquals(OfficialRuntimeActions.Command.Invalid, actions.parse(null, null))
        assertTrue(actions.ACTION_STOP_ENGINE != actions.ACTION_STOP_PHONE_TASK)
    }

    @Test
    fun reclaimWithLiveMatchingServiceAdoptsRunningInstance() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = true,
                account = "A",
                generation = 3,
                installedVersion = "runtime-1",
            ),
        )
        rig.driver.goLive(3, "A", pageAttached = true)

        rig.start()

        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.RUNNING, status.phase)
        assertEquals(3, status.generation)
        assertEquals(3, status.activeGeneration)
        assertEquals("A", status.account)
        assertEquals("runtime-1", status.installedVersion)
        assertEquals("http://127.0.0.1:4517/", status.baseUrl)
        assertEquals("launch-3", status.launchToken)
        assertTrue(status.pageOpen)
        assertEquals(ServiceReceipt(3, true), status.receipt)
        assertTrue(rig.statuses.any { it.phase == OfficialPhase.RUNNING && it.receipt == ServiceReceipt(3, true) })
        // Adoption must not restart or stop the live instance nor rewrite the record.
        assertTrue(rig.driver.installCalls.isEmpty())
        assertTrue(rig.driver.startCalls.isEmpty())
        assertTrue(rig.driver.stopCalls.isEmpty())
        assertTrue(rig.store.writes.isEmpty())

        // Leaving the page never stops the adopted engine.
        var left: LeaveUiReceipt? = null
        rig.coordinator.leaveOfficialUi { left = it }
        assertEquals(LeaveUiReceipt(false), left)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
        assertTrue(rig.driver.stopCalls.isEmpty())

        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "A") { close = it }
        assertEquals(ServiceReceipt(3, false), close)
        assertEquals(1, rig.driver.stopCalls.size)
        assertEquals(3, rig.driver.stopCalls.single().generation)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertFalse(rig.store.record!!.desiredEnabled)
    }

    @Test
    fun reclaimWithStaleGenerationCleansItAndWaitsForExplicitReenable() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = true,
                account = "A",
                generation = 3,
                installedVersion = "runtime-1",
            ),
        )
        // A live instance from an older generation survived the app-process reclaim.
        rig.driver.goLive(2, "A", pageAttached = true)
        rig.driver.stopExitDelayMs = 50L

        rig.start()

        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        val stop = rig.driver.stopCalls.single()
        assertEquals(2, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.RECONCILE, stop.reason)
        assertEquals(listOf(2), rig.driver.blockedAdmission)
        assertEquals(listOf(2), rig.driver.cancelledStarts)
        assertEquals(listOf(2), rig.driver.releasedPages)
        assertTrue(rig.driver.startCalls.isEmpty())

        rig.scheduler.advanceBy(60L)

        // Desired is still "on", but the stale instance is gone: report interrupted,
        // never auto-start, keep the last allocated generation for the next enable.
        var status = rig.coordinator.status()
        assertEquals(OfficialPhase.INTERRUPTED, status.phase)
        assertTrue(status.desiredEnabled)
        assertEquals(3, status.generation)
        assertNull(status.activeGeneration)
        assertEquals("interrupted", status.error?.code)
        assertEquals("runtime-1", status.installedVersion)
        assertNull(status.baseUrl)
        assertNull(status.launchToken)
        assertTrue(rig.driver.startCalls.isEmpty())
        assertTrue(rig.store.writes.isEmpty())

        // Explicit re-enable uses a new run generation.
        var reopened: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "A") { reopened = it }
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertEquals(4, rig.coordinator.status().generation)
        assertEquals(listOf(Triple(4, "A", "runtime-1")), rig.driver.startCalls)
        rig.driver.completeReady(4)
        assertEquals(ServiceReceipt(4, true), reopened)
        status = rig.coordinator.status()
        assertEquals(OfficialPhase.RUNNING, status.phase)
        assertEquals(4, status.activeGeneration)
    }

    @Test
    fun forceStopWhileClosedCleansResidualInstanceAndNeverStarts() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "A",
                generation = 2,
                installedVersion = "runtime-1",
            ),
        )
        // The app was force-stopped while closed, but a stale native instance remained.
        rig.driver.goLive(2, "A", pageAttached = true)
        rig.driver.phoneTasks.add(55L)
        rig.driver.stopExitDelayMs = 50L

        rig.start()

        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertFalse(rig.coordinator.status().desiredEnabled)
        val stop = rig.driver.stopCalls.single()
        assertEquals(2, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.RECONCILE, stop.reason)
        assertEquals(listOf(2), rig.driver.releasedPages)

        rig.scheduler.advanceBy(60L)

        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
        assertEquals(2, status.generation)
        assertEquals(emptyList<String>(), status.exitEvidence?.pending)
        assertTrue("closed intent must never start the engine", rig.driver.startCalls.isEmpty())
        assertTrue(rig.driver.installCalls.isEmpty())
        assertTrue(rig.driver.phoneTasks.isEmpty())
        assertFalse(rig.store.record!!.desiredEnabled)
    }

    @Test
    fun forceStopWhileRunningWithDeadServiceDoesNotAutoRevive() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = true,
                account = "A",
                generation = 2,
                installedVersion = "runtime-1",
            ),
        )
        // Force-stop killed both the service and the engine: the real state is empty.
        assertTrue(rig.driver.inspect().let { !it.serviceRunning && !it.processAlive && it.activeGeneration == null })

        rig.start()

        var status = rig.coordinator.status()
        assertEquals(OfficialPhase.INTERRUPTED, status.phase)
        assertTrue(status.desiredEnabled)
        assertEquals(2, status.generation)
        assertNull(status.activeGeneration)
        assertEquals("interrupted", status.error?.code)
        assertEquals(ServiceReceipt(2, false), status.receipt)
        assertTrue("must not auto-start after force-stop", rig.driver.startCalls.isEmpty())
        assertTrue(rig.driver.stopCalls.isEmpty())
        assertTrue(rig.store.writes.isEmpty())

        rig.scheduler.advanceBy(500L)
        assertEquals(OfficialPhase.INTERRUPTED, rig.coordinator.status().phase)

        // Explicit re-enable starts a new generation.
        var reopened: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "A") { reopened = it }
        assertEquals(3, rig.coordinator.status().generation)
        assertEquals(listOf(Triple(3, "A", "runtime-1")), rig.driver.startCalls)
        rig.driver.completeReady(3)
        assertEquals(ServiceReceipt(3, true), reopened)
        status = rig.coordinator.status()
        assertEquals(OfficialPhase.RUNNING, status.phase)
        assertEquals(3, status.activeGeneration)
    }

    @Test
    fun coldStartPageRoutingIsSeparatedFromEngine() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "p1",
                generation = 0,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()

        // No page while the engine is off.
        var opened = true
        rig.coordinator.openOfficialUi("s0") { opened = it.open }
        assertFalse(opened)
        assertFalse(rig.coordinator.status().pageOpen)
        assertTrue(rig.driver.attachedPages.isEmpty())

        rig.coordinator.setEnabled(true, "p1")
        rig.driver.completeReady(1)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)

        rig.coordinator.openOfficialUi("s-1") { opened = it.open }
        assertTrue(opened)
        var status = rig.coordinator.status()
        assertTrue(status.pageOpen)
        assertEquals("s-1", status.pageTarget)
        assertEquals(listOf(1), rig.driver.attachedPages)
        assertTrue(rig.driver.pageAttached)

        // Leaving only leaves the page: engine, desired and generation are untouched.
        var leftOpen = true
        rig.coordinator.leaveOfficialUi { leftOpen = it.open }
        assertFalse(leftOpen)
        status = rig.coordinator.status()
        assertFalse(status.pageOpen)
        assertNull(status.pageTarget)
        assertEquals(OfficialPhase.RUNNING, status.phase)
        assertTrue(status.desiredEnabled)
        assertEquals(1, status.activeGeneration)
        assertTrue(rig.driver.stopCalls.isEmpty())
        assertEquals(1, rig.driver.startCalls.size)

        // Re-open, then close while the page has not been released yet.
        rig.coordinator.openOfficialUi(null)
        assertTrue(rig.coordinator.status().pageOpen)
        rig.driver.holdOnExit.add("page")
        rig.driver.stopExitDelayMs = 0L
        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { close = it }
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertEquals(listOf("page"), rig.coordinator.status().exitEvidence?.pending)
        assertFalse(rig.coordinator.status().pageOpen)
        assertNull(close)

        // The held page resource must time out honestly; releasing it lets retry settle off.
        rig.scheduler.advanceBy(100L)
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertTrue(rig.coordinator.status().stopTimedOut)
        assertEquals(ServiceReceipt(1, true), close)

        rig.driver.releaseHeld("page")
        var retried: ServiceReceipt? = null
        rig.coordinator.retryStop { retried = it }
        assertEquals(ServiceReceipt(1, false), retried)
        status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.stopTimedOut)
        assertTrue(status.exitEvidence!!.complete)
        assertTrue(rig.driver.releasedPages.contains(1))
    }

    @Test
    fun revokeWhileStoppingEscalatesStopWithCancelAndRevokeReason() {
        val rig = runningRig("A")
        rig.driver.stopExitDelayMs = 50L
        rig.coordinator.setEnabled(false, "A")
        assertEquals(1, rig.driver.stopCalls.size)
        assertFalse(rig.driver.stopCalls[0].cancelTasks)
        assertEquals(OfficialStopReason.CLOSE, rig.driver.stopCalls[0].reason)

        var revoked: ServiceReceipt? = null
        rig.coordinator.revokeAccount("A") { revoked = it }

        // Revocation escalates the in-flight save-progress stop: cancelTasks + REVOKE.
        assertEquals(2, rig.driver.stopCalls.size)
        val stop = rig.driver.stopCalls.last()
        assertEquals(1, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.REVOKE, stop.reason)
        assertFalse(rig.store.record!!.desiredEnabled)

        rig.scheduler.advanceBy(60L)
        assertEquals(ServiceReceipt(1, false), revoked)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
    }

    @Test
    fun disableWhileStoppingDoesNotDowngradeCancelTasks() {
        val rig = runningRig()
        rig.driver.stopExitDelayMs = 50L
        rig.coordinator.setEnabled(false, "p1", OfficialCloseMode.CANCEL_TASKS)
        assertEquals(1, rig.driver.stopCalls.size)
        assertTrue(rig.driver.stopCalls.single().cancelTasks)

        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { close = it }

        // A later save-progress disable must not rewrite or reissue a weaker stop.
        assertEquals(1, rig.driver.stopCalls.size)
        assertTrue(rig.driver.stopCalls.single().cancelTasks)

        rig.scheduler.advanceBy(60L)
        assertEquals(ServiceReceipt(1, false), close)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
    }

    @Test
    fun retryAfterTimeoutWithRevokedAccountUsesRevokeReasonAndCancel() {
        val rig = runningRig("A")
        rig.driver.stopExitDelayMs = null
        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "A") { close = it }
        rig.scheduler.advanceBy(100L)
        assertEquals(ServiceReceipt(1, true), close)
        assertTrue(rig.coordinator.status().stopTimedOut)

        var revoked: ServiceReceipt? = null
        rig.coordinator.revokeAccount("A") { revoked = it }
        assertEquals(2, rig.driver.stopCalls.size)
        val stop = rig.driver.stopCalls.last()
        assertEquals(1, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.REVOKE, stop.reason)
        assertNull(revoked)

        rig.scheduler.advanceBy(100L)
        assertEquals(ServiceReceipt(1, true), revoked)
        assertTrue(rig.coordinator.status().stopTimedOut)

        rig.driver.forceExit()
        rig.scheduler.advanceBy(50L)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertFalse(rig.coordinator.status().stopTimedOut)
    }

    @Test
    fun closeDuringInstallWithoutCallbackStillSettlesAtSafeBoundary() {
        val rig = CoordinatorRig()
        rig.start()
        var enable: ServiceReceipt? = null
        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { enable = it }
        rig.coordinator.setEnabled(false, "p1") { close = it }
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertEquals(ServiceReceipt(1, false), enable)
        assertNull(close)
        assertTrue(rig.driver.stopCalls.isEmpty())

        // The driver finishes/aborts install without invoking the onDone callback.
        rig.driver.installing = false
        rig.driver.runtimeVersion = "runtime-1"
        rig.scheduler.advanceBy(10L)

        assertEquals(ServiceReceipt(1, false), close)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertEquals("runtime-1", rig.store.record?.installedVersion)
        assertTrue(rig.driver.startCalls.isEmpty())
        val stop = rig.driver.stopCalls.single()
        assertEquals(1, stop.generation)
        assertFalse(stop.cancelTasks)
        assertEquals(OfficialStopReason.CLOSE, stop.reason)
    }

    @Test
    fun installCancelTimeoutThenInstallCompletesSettlesOff() {
        val rig = CoordinatorRig()
        rig.start()
        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1")
        rig.coordinator.setEnabled(false, "p1") { close = it }

        // The install wait itself hits the deadline before any stop can be issued.
        rig.scheduler.advanceBy(100L)
        assertEquals(ServiceReceipt(1, true), close)
        assertTrue(rig.coordinator.status().stopTimedOut)
        assertTrue(rig.driver.stopCalls.isEmpty())

        // Reaching the safe boundary afterwards issues cleanup with a fresh window.
        rig.driver.completeInstall(1, ok = true, runtimeVersion = "runtime-1")

        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.stopTimedOut)
        assertNull(status.error)
        assertTrue(rig.driver.startCalls.isEmpty())
        assertEquals("runtime-1", status.installedVersion)
        assertEquals(1, rig.driver.stopCalls.size)
    }

    @Test
    fun startFailureBlocksAdmissionAndVerifiesExitBeforeFailure() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "p1",
                generation = 0,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()
        var enable: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { enable = it }
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        rig.driver.holdOnExit.add("process")

        rig.driver.completeStartFailure(1, OfficialRuntimeError("start_failed", "引擎启动失败"))

        // Enable fails fast, but admission is sealed and remaining resources are
        // stopped and verified before the failure becomes final.
        assertEquals(ServiceReceipt(1, false), enable)
        assertEquals(listOf(1), rig.driver.blockedAdmission)
        assertEquals(listOf(1), rig.driver.cancelledStarts)
        val stop = rig.driver.stopCalls.single()
        assertEquals(1, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.FAILURE, stop.reason)
        var status = rig.coordinator.status()
        assertEquals(OfficialPhase.STOPPING, status.phase)
        assertEquals("start_failed", status.error?.code)
        assertEquals(listOf("process"), status.exitEvidence?.pending)

        rig.driver.releaseHeld("process")
        rig.scheduler.advanceBy(10L)

        status = rig.coordinator.status()
        assertEquals(OfficialPhase.FAILED, status.phase)
        assertEquals("start_failed", status.error?.code)
        assertNull(status.activeGeneration)
        assertFalse(status.receipt.enabled)
        assertEquals("no restart after a failed start", 1, rig.driver.startCalls.size)
    }

    @Test
    fun reclaimDuringInstallWaitsForInstallBoundaryBeforeOff() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "A",
                generation = 2,
                installedVersion = null,
            ),
        )
        rig.driver.installing = true
        rig.driver.activeGeneration = 2
        rig.driver.installProgress = 0.4
        rig.driver.stopExitDelayMs = 0L

        rig.start()

        // An orphan install is not a completed exit: nothing is stopped/settled yet.
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertTrue(rig.driver.stopCalls.isEmpty())

        rig.scheduler.advanceBy(20L)
        assertEquals(OfficialPhase.STOPPING, rig.coordinator.status().phase)
        assertTrue(rig.driver.stopCalls.isEmpty())

        // Only after the safe boundary is observed does cleanup stop and off settle.
        rig.driver.installing = false
        rig.driver.runtimeVersion = "runtime-2"
        rig.scheduler.advanceBy(10L)

        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertEquals("runtime-2", rig.store.record?.installedVersion)
        assertTrue(rig.driver.startCalls.isEmpty())
        val stop = rig.driver.stopCalls.single()
        assertEquals(2, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.RECONCILE, stop.reason)
    }

    @Test
    fun reconcileFromNativeAdoptsMatchingLiveInstance() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = true,
                account = "A",
                generation = 3,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()
        assertEquals(OfficialPhase.INTERRUPTED, rig.coordinator.status().phase)

        rig.driver.goLive(3, "A", pageAttached = true)
        rig.coordinator.reconcileFromNative()

        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.RUNNING, status.phase)
        assertEquals(3, status.generation)
        assertEquals(3, status.activeGeneration)
        assertEquals("http://127.0.0.1:4517/", status.baseUrl)
        assertEquals("launch-3", status.launchToken)
        assertTrue(status.pageOpen)
        assertTrue(rig.driver.startCalls.isEmpty())
        assertTrue(rig.driver.stopCalls.isEmpty())
        assertTrue(rig.store.writes.isEmpty())
    }

    @Test
    fun reconcileFromNativeCleansResidueWhenClosed() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = false,
                account = "A",
                generation = 2,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)

        rig.driver.goLive(2, "A", pageAttached = true)
        rig.coordinator.reconcileFromNative()

        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
        val stop = rig.driver.stopCalls.single()
        assertEquals(2, stop.generation)
        assertTrue(stop.cancelTasks)
        assertEquals(OfficialStopReason.RECONCILE, stop.reason)
        assertEquals(listOf(2), rig.driver.releasedPages)
        assertTrue(rig.driver.startCalls.isEmpty())
        assertTrue(rig.driver.installCalls.isEmpty())
    }

    @Test
    fun revokeAccountWhileInterruptedPersistsOff() {
        val rig = CoordinatorRig(
            initialRecord = OfficialRuntimeRecord(
                desiredEnabled = true,
                account = "A",
                generation = 2,
                installedVersion = "runtime-1",
            ),
        )
        rig.start()
        assertEquals(OfficialPhase.INTERRUPTED, rig.coordinator.status().phase)

        var revoked: ServiceReceipt? = null
        rig.coordinator.revokeAccount("A") { revoked = it }

        assertEquals(ServiceReceipt(2, false), revoked)
        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
        assertFalse(rig.store.record!!.desiredEnabled)
        assertNull(status.error)
        assertTrue(rig.driver.startCalls.isEmpty())
    }

    @Test
    fun revokeAccountWhileStartFailedPersistsOff() {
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
        rig.driver.completeStartFailure(1, OfficialRuntimeError("start_failed", "引擎启动失败"))
        assertEquals(OfficialPhase.FAILED, rig.coordinator.status().phase)

        var revoked: ServiceReceipt? = null
        rig.coordinator.revokeAccount("A") { revoked = it }

        assertEquals(ServiceReceipt(1, false), revoked)
        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
        assertNull(status.error)
        assertFalse(rig.store.record!!.desiredEnabled)
    }

    @Test
    fun enablePersistFailureDoesNotInstallOrChangeIntent() {
        val rig = CoordinatorRig()
        rig.store.failWrites = true

        var receipt: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { receipt = it }

        assertEquals(ServiceReceipt(0, false), receipt)
        val status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertEquals("persist_failed", status.error?.code)
        assertTrue(rig.driver.installCalls.isEmpty())
        assertTrue(rig.driver.startCalls.isEmpty())
        assertNull(rig.store.record)
    }

    @Test
    fun closePersistFailureLeavesRunningIntentAndRuntimeUntouched() {
        val rig = runningRig()
        rig.store.failWrites = true

        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { close = it }

        // Persistence failure must not stop the engine or pretend the close happened.
        assertEquals(ServiceReceipt(1, true), close)
        var status = rig.coordinator.status()
        assertEquals(OfficialPhase.RUNNING, status.phase)
        assertTrue(status.desiredEnabled)
        assertEquals("persist_failed", status.error?.code)
        assertTrue(rig.driver.stopCalls.isEmpty())
        assertTrue(rig.store.record!!.desiredEnabled)

        rig.store.failWrites = false
        var closeAfter: ServiceReceipt? = null
        rig.coordinator.setEnabled(false, "p1") { closeAfter = it }
        assertEquals(ServiceReceipt(1, false), closeAfter)
        status = rig.coordinator.status()
        assertEquals(OfficialPhase.OFF, status.phase)
        assertFalse(status.desiredEnabled)
    }

    @Test
    fun lateInstallCallbackAfterSafeBoundaryAdoptsRuntimeVersion() {
        val rig = CoordinatorRig()
        rig.start()
        var close: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1")
        rig.coordinator.setEnabled(false, "p1") { close = it }

        // The driver reports installing=false through inspect() before its callback
        // and does not carry the version in the snapshot yet.
        rig.driver.installing = false
        rig.scheduler.advanceBy(10L)
        assertEquals(ServiceReceipt(1, false), close)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertNull(rig.store.record?.installedVersion)
        assertTrue(rig.driver.startCalls.isEmpty())

        // The late callback carries the verified version: adopt it without starting.
        rig.driver.completeInstall(1, ok = true, runtimeVersion = "runtime-late")
        assertEquals("runtime-late", rig.store.record?.installedVersion)
        assertEquals("runtime-late", rig.coordinator.status().installedVersion)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertTrue(rig.driver.startCalls.isEmpty())

        // A later enable starts directly from the adopted version.
        var reopened: ServiceReceipt? = null
        rig.coordinator.setEnabled(true, "p1") { reopened = it }
        assertEquals(OfficialPhase.STARTING, rig.coordinator.status().phase)
        assertEquals(2, rig.coordinator.status().generation)
        assertEquals(listOf(1), rig.driver.installCalls)
        assertEquals(Triple(2, "p1", "runtime-late"), rig.driver.startCalls.single())
        rig.driver.completeReady(2)
        assertEquals(ServiceReceipt(2, true), reopened)
    }
}
