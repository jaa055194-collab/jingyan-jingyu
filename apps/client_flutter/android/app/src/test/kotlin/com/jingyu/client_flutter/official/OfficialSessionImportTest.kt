package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G3b PR1 JVM tests: session-import coordinator fence and channel argument
 * validation. The private DSH Host driver is faked; no session is really
 * created, no tool is executed and no seed content is logged.
 */
class OfficialSessionImportTest {

    private fun runningRig(account: String = "p1"): CoordinatorRig {
        val rig = CoordinatorRig()
        rig.start()
        rig.coordinator.setEnabled(true, account) {}
        rig.driver.completeInstall(1, ok = true, runtimeVersion = "runtime-1")
        rig.driver.completeReady(1)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
        return rig
    }

    private fun createRequest(
        account: String = "p1",
        sessionId: String = "sess-1",
        authGeneration: Int = 1,
        sessionGeneration: Int = 1,
        seedDigest: String = "a".repeat(64),
        eventCount: Int = 2,
        boundary: Int = 2,
    ) = OfficialSessionCreateRequest(
        account = account,
        sessionId = sessionId,
        authGeneration = authGeneration,
        sessionGeneration = sessionGeneration,
        seedJson = """{"metadata":{},"boundary":2,"events":[]}""",
        seedDigest = seedDigest,
        eventCount = eventCount,
        boundary = boundary,
        aiProfileId = "ai-profile-1",
        aiAccountId = "ai-account-1",
        importBatchId = "batch-1",
    )

    @Test
    fun inspectCreateAttachAndRetirePassTypedRequestsAndReturnDriverOutcomes() {
        val rig = runningRig()
        rig.driver.sessionInspection = OfficialSessionInspection(
            exists = true,
            persistedComplete = true,
            attached = true,
            workspaceReady = true,
            listed = true,
            followReady = true,
            firstScreenReady = true,
            eventCount = 12,
            boundary = 12,
            seedDigest = "b".repeat(64),
        )
        var inspection: OfficialSessionInspection? = null
        rig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p1", "sess-1", authGeneration = 1, sessionGeneration = 2),
        ) { inspection = it }
        assertNotNull(inspection)
        assertTrue(inspection!!.exists)
        assertTrue(inspection!!.persistedComplete)
        assertTrue(inspection!!.attached)
        assertEquals(12, inspection!!.eventCount)
        assertEquals("p1", rig.driver.inspectSessionCalls.single().account)
        assertEquals("sess-1", rig.driver.inspectSessionCalls.single().sessionId)
        assertEquals(1, rig.driver.inspectSessionCalls.single().authGeneration)
        assertEquals(2, rig.driver.inspectSessionCalls.single().sessionGeneration)

        rig.driver.sessionCreateOutcome = OfficialSessionCreateOutcome(
            accepted = true,
            persisted = true,
            eventCount = 2,
            boundary = 2,
            seedDigest = "a".repeat(64),
        )
        var created: OfficialSessionCreateOutcome? = null
        rig.coordinator.createSeededSession(createRequest()) { created = it }
        assertNotNull(created)
        assertTrue(created!!.accepted)
        assertTrue(created!!.persisted)
        assertEquals("a".repeat(64), created!!.seedDigest)
        assertEquals("sess-1", rig.driver.createSessionCalls.single().sessionId)
        assertEquals("a".repeat(64), rig.driver.createSessionCalls.single().seedDigest)

        rig.driver.sessionAttachOutcome = OfficialSessionAttachOutcome(
            accepted = true,
            workspaceReady = true,
            listed = true,
            followReady = true,
            firstScreenReady = true,
        )
        var attached: OfficialSessionAttachOutcome? = null
        rig.coordinator.attachSession(
            OfficialSessionAttachRequest("p1", "sess-1", 1, 1, "ws-1"),
        ) { attached = it }
        assertNotNull(attached)
        assertTrue(attached!!.fullyReady)
        assertEquals("ws-1", rig.driver.attachSessionCalls.single().workspaceId)

        var retired: OfficialSessionRetireOutcome? = null
        rig.coordinator.retireSession(
            OfficialSessionRetireRequest("p1", "sess-1", 1, 1, "revoked"),
        ) { retired = it }
        assertNotNull(retired)
        assertTrue(retired!!.accepted)
        assertEquals(1, rig.driver.retireSessionCalls.size)

        // Retire is idempotent: a second call is accepted without hitting the driver.
        rig.coordinator.retireSession(
            OfficialSessionRetireRequest("p1", "sess-1", 1, 1, "revoked"),
        ) { retired = it }
        assertTrue(retired!!.accepted)
        assertEquals(1, rig.driver.retireSessionCalls.size)

        // A retired session ID is fenced for every later operation.
        rig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p1", "sess-1", 1, 1),
        ) { inspection = it }
        assertFalse(inspection!!.exists)
        assertEquals(OfficialSessionReason.STALE_GENERATION, inspection!!.reason)
        assertEquals(1, rig.driver.inspectSessionCalls.size)
        var createdAfterRetire: OfficialSessionCreateOutcome? = null
        rig.coordinator.createSeededSession(createRequest()) { createdAfterRetire = it }
        assertFalse(createdAfterRetire!!.accepted)
        assertEquals(OfficialSessionReason.STALE_GENERATION, createdAfterRetire!!.reason)
        assertEquals(1, rig.driver.createSessionCalls.size)
        var attachAfterRetire: OfficialSessionAttachOutcome? = null
        rig.coordinator.attachSession(
            OfficialSessionAttachRequest("p1", "sess-1", 1, 1, null),
        ) { attachAfterRetire = it }
        assertFalse(attachAfterRetire!!.accepted)
        assertEquals(OfficialSessionReason.STALE_GENERATION, attachAfterRetire!!.reason)
        assertEquals(1, rig.driver.attachSessionCalls.size)
    }

    @Test
    fun notRunningAccountMismatchAndInvalidSeedAreRejectedBeforeTheDriver() {
        val offRig = CoordinatorRig()
        offRig.start()
        var inspection: OfficialSessionInspection? = null
        offRig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p1", "sess-1", 1, 1),
        ) { inspection = it }
        assertFalse(inspection!!.exists)
        assertEquals(OfficialSessionReason.ENGINE_NOT_RUNNING, inspection!!.reason)
        assertTrue(offRig.driver.inspectSessionCalls.isEmpty())

        val rig = runningRig("p1")
        rig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p2", "sess-1", 1, 1),
        ) { inspection = it }
        assertEquals(OfficialSessionReason.ACCOUNT_MISMATCH, inspection!!.reason)
        rig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p1", " ", 1, 1),
        ) { inspection = it }
        assertEquals(OfficialSessionReason.INVALID_SESSION, inspection!!.reason)

        var created: OfficialSessionCreateOutcome? = null
        rig.coordinator.createSeededSession(createRequest(seedDigest = "abc")) { created = it }
        assertFalse(created!!.accepted)
        assertEquals(OfficialSessionReason.INVALID_SEED, created!!.reason)
        rig.coordinator.createSeededSession(createRequest(eventCount = 2, boundary = 3)) { created = it }
        assertFalse(created!!.accepted)
        assertEquals(OfficialSessionReason.INVALID_SEED, created!!.reason)
        rig.coordinator.createSeededSession(createRequest(sessionId = "")) { created = it }
        assertFalse(created!!.accepted)
        assertEquals(OfficialSessionReason.INVALID_SESSION, created!!.reason)
        assertTrue(rig.driver.createSessionCalls.isEmpty())

        var attached: OfficialSessionAttachOutcome? = null
        rig.coordinator.attachSession(
            OfficialSessionAttachRequest("p1", "sess-1", 1, 1, null),
        ) { attached = it }
        // No import driver outcome configured => default fake says rejected by default.
        assertFalse(attached!!.accepted)
        assertEquals(1, rig.driver.attachSessionCalls.size)
    }

    @Test
    fun lateCreateCallbackAfterStopIsRejectedAsEngineNotRunning() {
        val rig = runningRig("p1")
        rig.driver.holdCreateSession = true
        var created: OfficialSessionCreateOutcome? = null
        rig.coordinator.createSeededSession(createRequest()) { created = it }
        assertNull(created)
        assertEquals(1, rig.driver.createSessionCalls.size)

        rig.coordinator.setEnabled(false, "p1") {}
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)

        rig.driver.sessionCreateOutcome = OfficialSessionCreateOutcome(
            accepted = true,
            persisted = true,
            boundary = 2,
            seedDigest = "a".repeat(64),
        )
        rig.driver.completeHeldCreateSession()
        assertNotNull(created)
        assertFalse(created!!.accepted)
        assertFalse(created!!.persisted)
        assertEquals(OfficialSessionReason.ENGINE_NOT_RUNNING, created!!.reason)
    }

    @Test
    fun lateInspectCallbackAfterRevokeBindingIsRejectedAsStale() {
        val rig = runningRig("p1")
        rig.driver.holdInspectSession = true
        rig.driver.sessionInspection = OfficialSessionInspection(
            exists = true,
            persistedComplete = true,
            eventCount = 2,
            boundary = 2,
        )
        var inspection: OfficialSessionInspection? = null
        rig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p1", "sess-1", 1, 1),
        ) { inspection = it }
        assertNull(inspection)

        rig.coordinator.revokeAgentBinding("p1") {}
        rig.driver.completeHeldInspectSession()
        assertNotNull(inspection)
        assertFalse(inspection!!.exists)
        assertFalse(inspection!!.persistedComplete)
        assertEquals(OfficialSessionReason.STALE_GENERATION, inspection!!.reason)
    }

    @Test
    fun targetedRevokeWithoutBindingRecordStillFencesSessionOpsAndLateCallbacks() {
        val rig = runningRig("p1")
        // Arbitrary generations cannot be claimed without a published binding.
        var inspection: OfficialSessionInspection? = null
        rig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p1", "sess-1", 2, 1),
        ) { inspection = it }
        assertFalse(inspection!!.exists)
        assertEquals(OfficialSessionReason.STALE_GENERATION, inspection!!.reason)
        assertTrue(rig.driver.inspectSessionCalls.isEmpty())

        rig.driver.holdInspectSession = true
        rig.driver.sessionInspection = OfficialSessionInspection(
            exists = true,
            persistedComplete = true,
            eventCount = 2,
            boundary = 2,
        )
        inspection = null
        rig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p1", "sess-1", 1, 1),
        ) { inspection = it }
        assertNull(inspection)

        // Targeted revoke for a specific AI with no in-memory record must still
        // bump the fence epoch and require a fresh binding.
        rig.coordinator.revokeAgentBinding("p1", "ai-does-not-exist") {}
        rig.driver.completeHeldInspectSession()
        assertNotNull(inspection)
        assertFalse(inspection!!.exists)
        assertEquals(OfficialSessionReason.STALE_GENERATION, inspection!!.reason)

        var created: OfficialSessionCreateOutcome? = null
        rig.coordinator.createSeededSession(createRequest()) { created = it }
        assertFalse(created!!.accepted)
        assertEquals(OfficialSessionReason.STALE_GENERATION, created!!.reason)
        assertTrue(rig.driver.createSessionCalls.isEmpty())
        rig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p1", "sess-1", 1, 1),
        ) { inspection = it }
        assertEquals(OfficialSessionReason.STALE_GENERATION, inspection!!.reason)
        assertTrue(rig.driver.inspectSessionCalls.size == 1)
    }

    @Test
    fun driverThrowsAndUnknownReasonsNormalizeToRuntimeUnavailable() {
        val rig = runningRig("p1")
        rig.driver.sessionInspectError = IllegalStateException("driver down")
        var inspection: OfficialSessionInspection? = null
        rig.coordinator.inspectSession(
            OfficialSessionInspectRequest("p1", "sess-1", 1, 1),
        ) { inspection = it }
        assertNotNull(inspection)
        assertFalse(inspection!!.exists)
        assertEquals(OfficialSessionReason.RUNTIME_UNAVAILABLE, inspection!!.reason)

        rig.driver.sessionCreateOutcome = OfficialSessionCreateOutcome(
            accepted = false,
            persisted = false,
            reason = "some_new_unmapped_code",
        )
        var created: OfficialSessionCreateOutcome? = null
        rig.coordinator.createSeededSession(createRequest()) { created = it }
        assertFalse(created!!.accepted)
        assertEquals(OfficialSessionReason.RUNTIME_UNAVAILABLE, created!!.reason)

        rig.driver.sessionCreateOutcome = OfficialSessionCreateOutcome(
            accepted = false,
            persisted = false,
            reason = OfficialSessionReason.STALE_GENERATION,
        )
        rig.coordinator.createSeededSession(createRequest()) { created = it }
        assertEquals(OfficialSessionReason.STALE_GENERATION, created!!.reason)

        rig.driver.sessionAttachError = IllegalStateException("attach down")
        var attached: OfficialSessionAttachOutcome? = null
        rig.coordinator.attachSession(
            OfficialSessionAttachRequest("p1", "sess-1", 1, 1, null),
        ) { attached = it }
        assertFalse(attached!!.accepted)
        assertEquals(OfficialSessionReason.RUNTIME_UNAVAILABLE, attached!!.reason)

        rig.driver.sessionRetireError = IllegalStateException("retire down")
        var retired: OfficialSessionRetireOutcome? = null
        rig.coordinator.retireSession(
            OfficialSessionRetireRequest("p1", "sess-1", 1, 1, "revoked"),
        ) { retired = it }
        assertFalse(retired!!.accepted)
        assertEquals(OfficialSessionReason.RUNTIME_UNAVAILABLE, retired!!.reason)
    }

    @Test
    fun appendUnsupportedIsHonestAndBoundaryIsValidated() {
        val rig = runningRig("p1")
        var appended: OfficialSessionAppendOutcome? = null
        rig.coordinator.appendSeededEvents(
            OfficialSessionAppendRequest(
                account = "p1",
                sessionId = "sess-1",
                authGeneration = 1,
                sessionGeneration = 1,
                expectedBoundary = 6,
                eventsJson = "[]",
                eventCount = 1,
            ),
        ) { appended = it }
        assertNotNull(appended)
        assertFalse(appended!!.accepted)
        assertFalse(appended.supported)
        assertEquals(OfficialSessionReason.RUNTIME_UNAVAILABLE, appended.reason)
        assertEquals(1, rig.driver.appendSessionCalls.size)

        rig.coordinator.appendSeededEvents(
            OfficialSessionAppendRequest(
                account = "p1",
                sessionId = "sess-1",
                authGeneration = 1,
                sessionGeneration = 1,
                expectedBoundary = -1,
                eventsJson = "[]",
                eventCount = 1,
            ),
        ) { appended = it }
        assertFalse(appended!!.accepted)
        assertEquals(OfficialSessionReason.INVALID_SEED, appended.reason)
        assertEquals(1, rig.driver.appendSessionCalls.size)
    }

    @Test
    fun channelArgumentDecodersValidateShapeWithoutEchoingContent() {
        assertNotNull(
            OfficialSessionArgs.decodeInspect(
                mapOf(
                    "account" to "p1",
                    "sessionId" to "sess-1",
                    "authGeneration" to 1,
                    "sessionGeneration" to 1,
                ),
            ),
        )
        assertNull(
            OfficialSessionArgs.decodeInspect(
                mapOf("account" to "p1", "sessionId" to "sess-1", "authGeneration" to -1, "sessionGeneration" to 1),
            ),
        )
        assertNull(
            OfficialSessionArgs.decodeInspect(
                mapOf("account" to "p1", "sessionId" to "", "authGeneration" to 1, "sessionGeneration" to 1),
            ),
        )

        val validCreate = mapOf(
            "account" to "p1",
            "sessionId" to "sess-1",
            "authGeneration" to 1,
            "sessionGeneration" to 1,
            "seedJson" to "{}",
            "seedDigest" to "a".repeat(64),
            "eventCount" to 2,
            "boundary" to 2,
            "aiProfileId" to "ai-profile-1",
            "aiAccountId" to "ai-account-1",
            "importBatchId" to "batch-1",
        )
        assertNotNull(OfficialSessionArgs.decodeCreate(validCreate))
        assertNull(OfficialSessionArgs.decodeCreate(validCreate + ("seedDigest" to "ABC")))
        assertNull(OfficialSessionArgs.decodeCreate(validCreate + ("boundary" to 3)))
        assertNull(OfficialSessionArgs.decodeCreate(validCreate + ("seedJson" to " ")))
        assertNull(OfficialSessionArgs.decodeCreate(validCreate - "importBatchId"))
        assertNull(OfficialSessionArgs.decodeCreate(validCreate + ("eventCount" to 2.5)))

        assertNotNull(
            OfficialSessionArgs.decodeAttach(
                mapOf(
                    "account" to "p1",
                    "sessionId" to "sess-1",
                    "authGeneration" to 1,
                    "sessionGeneration" to 1,
                    "workspaceId" to "ws-1",
                ),
            ),
        )
        assertNotNull(
            OfficialSessionArgs.decodeAttach(
                mapOf("account" to "p1", "sessionId" to "sess-1", "authGeneration" to 1, "sessionGeneration" to 1),
            ),
        )
        assertNull(
            OfficialSessionArgs.decodeAttach(
                mapOf(
                    "account" to "p1",
                    "sessionId" to "sess-1",
                    "authGeneration" to 1,
                    "sessionGeneration" to 1,
                    "workspaceId" to 7,
                ),
            ),
        )
        assertNotNull(
            OfficialSessionArgs.decodeRetire(
                mapOf(
                    "account" to "p1",
                    "sessionId" to "sess-1",
                    "authGeneration" to 1,
                    "sessionGeneration" to 1,
                    "reason" to "revoked",
                ),
            ),
        )
        assertNull(
            OfficialSessionArgs.decodeRetire(
                mapOf("account" to "p1", "sessionId" to "sess-1", "authGeneration" to 1, "sessionGeneration" to 1),
            ),
        )
        assertNotNull(
            OfficialSessionArgs.decodeAppend(
                mapOf(
                    "account" to "p1",
                    "sessionId" to "sess-1",
                    "authGeneration" to 1,
                    "sessionGeneration" to 1,
                    "expectedBoundary" to 0,
                    "eventsJson" to "[]",
                    "eventCount" to 1,
                ),
            ),
        )
        assertNull(
            OfficialSessionArgs.decodeAppend(
                mapOf(
                    "account" to "p1",
                    "sessionId" to "sess-1",
                    "authGeneration" to 1,
                    "sessionGeneration" to 1,
                    "expectedBoundary" to 0,
                    "eventsJson" to "[]",
                    "eventCount" to 0,
                ),
            ),
        )
    }
}
