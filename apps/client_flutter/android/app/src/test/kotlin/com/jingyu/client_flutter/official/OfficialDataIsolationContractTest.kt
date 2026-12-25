package com.jingyu.client_flutter.official

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/G7 PR1: pure-JVM tests for the on-device isolation path policy, the
 * telemetry-off validator and the migration bundle path policy.
 *
 * NOTE: this project has no Gradle wrapper in the ticket checkout, so these
 * tests are written for `android-jvm` CI and are UNVERIFIED locally until the
 * Android JVM job runs them.
 */
class OfficialDataIsolationContractTest {
    private val dataDir = File("/tmp/jingyu-g7-data")
    private val identity = OfficialProfileIdentity("local_dev1", "ai-1")

    @Test
    fun identityRootIsPerAccountAndPerAi() {
        val root = OfficialIsolationPaths.identityRoot(dataDir, identity)!!
        assertTrue(root.path.endsWith("official${File.separator}local_dev1${File.separator}ai-1"))
        val dirs = OfficialIsolationPaths.areaDirectories(dataDir, identity)!!
        assertEquals(setOf("sessions", "logs", "indexes", "workspace"), dirs.values.map { it.name }.toSet())
        // Two AIs / two accounts never share a root.
        val otherAi = OfficialProfileIdentity("local_dev1", "ai-2")
        val otherAccount = OfficialProfileIdentity("local_dev2", "ai-1")
        assertTrue(OfficialIsolationPaths.rootsAreDistinct(dataDir, identity, otherAi))
        assertTrue(OfficialIsolationPaths.rootsAreDistinct(dataDir, identity, otherAccount))
        // A shared "local" owner is not accepted for two different AIs as the same root.
        assertFalse(
            OfficialIsolationPaths.identityRoot(dataDir, identity) ==
                OfficialIsolationPaths.identityRoot(dataDir, otherAi),
        )
    }

    @Test
    fun unsafeIdentitySegmentsAreRejected() {
        assertNull(OfficialIsolationPaths.identityRoot(dataDir, OfficialProfileIdentity("..", "ai-1")))
        assertNull(OfficialIsolationPaths.identityRoot(dataDir, OfficialProfileIdentity("a/b", "ai-1")))
        assertNull(OfficialIsolationPaths.identityRoot(dataDir, OfficialProfileIdentity("a\\b", "ai-1")))
        assertNull(OfficialIsolationPaths.identityRoot(dataDir, OfficialProfileIdentity("", "ai-1")))
        assertNull(OfficialIsolationPaths.identityRoot(dataDir, OfficialProfileIdentity("a", "..")))
        assertFalse(OfficialIsolationPaths.isSafeSegment("."))
        assertTrue(OfficialIsolationPaths.isSafeSegment("local_abc-123"))
        assertTrue(OfficialIsolationPaths.isSafeSegment("ai-1"))
    }

    @Test
    fun localOwnerUsesStableSyntheticPrefix() {
        assertEquals("local_device-1", OfficialProfileIdentity.localOwner("device-1"))
        assertNull(OfficialProfileIdentity.localOwner("../x"))
        assertNull(OfficialProfileIdentity.localOwner(" "))
    }

    @Test
    fun pathsOutsideTheIdentityRootAreRefused() {
        val root = OfficialIsolationPaths.identityRoot(dataDir, identity)!!
        assertTrue(OfficialIsolationPaths.isInsideIdentity(dataDir, identity, File(root, "sessions/s.jsonl")))
        assertTrue(OfficialIsolationPaths.isInsideIdentity(dataDir, identity, root))
        // Sibling AI, sibling account, dataDir itself and traversal are outside.
        val otherAi = OfficialProfileIdentity("local_dev1", "ai-2")
        assertFalse(
            OfficialIsolationPaths.isInsideIdentity(
                dataDir, identity, File(OfficialIsolationPaths.identityRoot(dataDir, otherAi)!!, "sessions/s.jsonl"),
            ),
        )
        assertFalse(OfficialIsolationPaths.isInsideIdentity(dataDir, identity, dataDir))
        assertFalse(
            OfficialIsolationPaths.isInsideIdentity(
                dataDir, identity, File(root, "sessions/../../ai-2/sessions/s.jsonl"),
            ),
        )
    }

    @Test
    fun telemetryOffRequiresAllFlagsOffAndNoUploadAfterDisable() {
        val logs = File(OfficialIsolationPaths.identityRoot(dataDir, identity)!!, "logs")
        val compliant = OfficialTelemetryState(
            flags = OfficialTelemetryKind.entries.associateWith { false },
            backlogPath = File(logs, "backlog.ring").path,
            backlogBytes = 1024,
            lastUploadAtMs = 100,
            telemetryDisabledAtMs = 200,
        )
        assertTrue(OfficialTelemetryPolicy.validate(compliant, identity, dataDir).isEmpty())

        val enabled = compliant.copy(
            flags = mapOf(
                OfficialTelemetryKind.SESSION_UPLOAD to false,
                OfficialTelemetryKind.FEEDBACK to false,
                OfficialTelemetryKind.STATS to true,
            ),
        )
        assertEquals(
            listOf("telemetry_flag_on:stats"),
            OfficialTelemetryPolicy.validate(enabled, identity, dataDir),
        )

        val missing = compliant.copy(flags = mapOf(OfficialTelemetryKind.STATS to false))
        assertTrue(
            OfficialTelemetryPolicy.validate(missing, identity, dataDir).containsAll(
                listOf("telemetry_flag_missing:sessionUpload", "telemetry_flag_missing:feedback"),
            ),
        )

        val uploadAfterDisable = compliant.copy(lastUploadAtMs = 300)
        assertEquals(
            listOf("upload_after_disable"),
            OfficialTelemetryPolicy.validate(uploadAfterDisable, identity, dataDir),
        )

        val outsideBacklog = compliant.copy(
            backlogPath = File(dataDir, "shared/backlog.ring").path,
        )
        assertEquals(
            listOf("backlog_outside_identity"),
            OfficialTelemetryPolicy.validate(outsideBacklog, identity, dataDir),
        )

        val hugeBacklog = compliant.copy(backlogBytes = OfficialTelemetryPolicy.MAX_BACKLOG_BYTES + 1)
        assertEquals(
            listOf("backlog_unbounded"),
            OfficialTelemetryPolicy.validate(hugeBacklog, identity, dataDir),
        )
    }

    @Test
    fun migrationBundleDomainsExcludeCredentialsLeasesApprovalsAndQueues() {
        val violations = OfficialMigrationBundlePolicy.validateManifestDomains(
            domains = listOf("mappings", "deviceCredentials", "executionLeases", "pendingApprovals", "outboundQueues", "mystery"),
            excluded = listOf("deviceCredentials"),
        )
        assertTrue(violations.contains("forbidden_domain:deviceCredentials"))
        assertTrue(violations.contains("forbidden_domain:executionLeases"))
        assertTrue(violations.contains("forbidden_domain:pendingApprovals"))
        assertTrue(violations.contains("forbidden_domain:outboundQueues"))
        assertTrue(violations.contains("unknown_domain:mystery"))
        assertTrue(violations.contains("excluded_missing:executionLeases"))
        assertTrue(
            OfficialMigrationBundlePolicy.validateManifestDomains(
                domains = listOf("mappings", "taskCheckpoints"),
                excluded = OfficialMigrationBundlePolicy.REQUIRED_EXCLUDED_DOMAINS,
            ).isEmpty(),
        )
        assertTrue(OfficialMigrationBundlePolicy.isAllowedDomain("sessionArchives"))
        assertFalse(OfficialMigrationBundlePolicy.isAllowedDomain("deviceCredentials"))
        assertFalse(OfficialMigrationBundlePolicy.isForbiddenDomain("mappings"))
    }

    @Test
    fun migrationBundlePathsAreFixedAndCannotEscape() {
        assertEquals("mappings", OfficialMigrationBundlePolicy.domainForPath("mappings/mappings.json"))
        assertEquals("taskCheckpoints", OfficialMigrationBundlePolicy.domainForPath("tasks/checkpoints.json"))
        assertEquals("unresolvedOperations", OfficialMigrationBundlePolicy.domainForPath("tasks/unresolved_operations.json"))
        assertEquals("approvedMemories", OfficialMigrationBundlePolicy.domainForPath("memories/approved.json"))
        assertEquals("fileIndex", OfficialMigrationBundlePolicy.domainForPath("indexes/files.json"))
        assertEquals("modelIndex", OfficialMigrationBundlePolicy.domainForPath("indexes/models.json"))
        assertEquals("sessionArchives", OfficialMigrationBundlePolicy.domainForPath("archives/index.json"))
        assertEquals("sessionArchives", OfficialMigrationBundlePolicy.domainForPath("archives/a1.jsonl"))
        assertNull(OfficialMigrationBundlePolicy.domainForPath("../evil.json"))
        assertNull(OfficialMigrationBundlePolicy.domainForPath("/abs/path.json"))
        assertNull(OfficialMigrationBundlePolicy.domainForPath("archives/../x.jsonl"))
        assertNull(OfficialMigrationBundlePolicy.domainForPath("archives/..jsonl"))
        assertNull(OfficialMigrationBundlePolicy.domainForPath("manifest.json"))
        assertNull(OfficialMigrationBundlePolicy.domainForPath("SHA256SUMS"))

        val bundleDir = File("/tmp/jingyu-g7-bundle")
        assertTrue(OfficialMigrationBundlePolicy.resolvePayloadFile(bundleDir, "mappings/mappings.json") != null)
        assertNull(OfficialMigrationBundlePolicy.resolvePayloadFile(bundleDir, "archives/../x.jsonl"))
        assertNull(OfficialMigrationBundlePolicy.resolvePayloadFile(bundleDir, "deviceCredentials/token.json"))
    }
}
