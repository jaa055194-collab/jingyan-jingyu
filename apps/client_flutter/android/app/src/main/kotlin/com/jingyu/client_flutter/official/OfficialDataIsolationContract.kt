package com.jingyu.client_flutter.official

import java.io.File

/**
 * R3/G7 PR1: on-device data isolation contract for the private DSH runtime.
 *
 * This file is a pure-JVM contract + path policy (no Android imports) so the
 * rules are unit-testable and can be shared with the private integration
 * driver. It does NOT store runtime data itself; the private driver must:
 *
 *  - keep session JSONL, generational logs, derived indexes and the workspace
 *    under `<dataDir>/official/<accountId>/<aiId>/{sessions,logs,indexes,workspace}`
 *    where `<accountId>` is the connected account id in host-bound mode or the
 *    stable synthetic `local_<device-local-id>` owner in local-only mode;
 *  - refuse to read/write across identity roots;
 *  - purge the identity root and its caches on logout / revoke / delete;
 *  - keep telemetry (session upload, feedback, stats) disabled, so an offline
 *    backlog stays local and a reconnect uploads nothing.
 *
 * Everything the private driver implements here is UNVERIFIED in the public
 * repo until that driver exists; the public repo ships the policy, the
 * interface and the recheck steps (docs/r3/g7/isolation-contract.md).
 */

/** One account/local-profile + one AI: the isolation unit. */
data class OfficialProfileIdentity(
    val accountId: String,
    val aiId: String,
) {
    /** Stable synthetic owner id for local-only mode without an account. */
    companion object {
        const val LOCAL_OWNER_PREFIX = "local_"

        fun localOwner(deviceLocalId: String): String? {
            val id = deviceLocalId.trim()
            if (!OfficialIsolationPaths.isSafeSegment(id)) return null
            return "$LOCAL_OWNER_PREFIX$id"
        }
    }
}

/** The four data areas that must be isolated per account + AI. */
enum class OfficialIsolationArea(val dirName: String) {
    SESSIONS("sessions"),
    LOGS("logs"),
    INDEXES("indexes"),
    WORKSPACE("workspace"),
}

/** Path policy for the identity layout. */
object OfficialIsolationPaths {
    const val OFFICIAL_DIR = "official"

    private val SAFE_SEGMENT = Regex("[A-Za-z0-9][A-Za-z0-9._-]{0,127}")

    /** A single path segment: no separators, no traversal, bounded length. */
    fun isSafeSegment(segment: String): Boolean =
        segment != "." && segment != ".." && SAFE_SEGMENT.matches(segment)

    /**
     * `<dataDir>/official/<accountId>/<aiId>`, or null when an identity segment
     * is unsafe (fail closed — never fall back to a shared directory).
     */
    fun identityRoot(dataDir: File, identity: OfficialProfileIdentity): File? {
        if (!isSafeSegment(identity.accountId) || !isSafeSegment(identity.aiId)) return null
        return File(File(File(dataDir, OFFICIAL_DIR), identity.accountId), identity.aiId)
    }

    /** Directory for one area of one identity. */
    fun areaDirectory(dataDir: File, identity: OfficialProfileIdentity, area: OfficialIsolationArea): File? =
        identityRoot(dataDir, identity)?.let { File(it, area.dirName) }

    /** All four area directories (canonical identities only). */
    fun areaDirectories(
        dataDir: File,
        identity: OfficialProfileIdentity,
    ): Map<OfficialIsolationArea, File>? {
        if (!isSafeSegment(identity.accountId) || !isSafeSegment(identity.aiId)) return null
        val root = identityRoot(dataDir, identity)!!
        return OfficialIsolationArea.entries.associateWith { File(root, it.dirName) }
    }

    /**
     * True when [candidate] resolves inside this identity's root (canonical
     * paths, so symlinks/`..` cannot escape). A file that does not exist yet is
     * checked against its normalized canonical parent.
     */
    fun isInsideIdentity(dataDir: File, identity: OfficialProfileIdentity, candidate: File): Boolean {
        val root = identityRoot(dataDir, identity) ?: return false
        val canonicalRoot = runCatching { root.canonicalFile }.getOrNull() ?: return false
        val canonicalCandidate = runCatching { candidate.canonicalFile }.getOrNull() ?: return false
        if (canonicalCandidate == canonicalRoot) return true
        return canonicalCandidate.path.startsWith(canonicalRoot.path + File.separator)
    }

    /**
     * True when two identities resolve to different roots. Used to refuse a
     * driver that collapses two AIs (or two accounts) into one directory.
     */
    fun rootsAreDistinct(
        dataDir: File,
        first: OfficialProfileIdentity,
        second: OfficialProfileIdentity,
    ): Boolean {
        if (first == second) return true
        val a = identityRoot(dataDir, first)?.canonicalFile ?: return false
        val b = identityRoot(dataDir, second)?.canonicalFile ?: return false
        return a != b
    }
}

/** Result of inspecting one identity root from the driver. */
data class OfficialIsolationSnapshot(
    val identity: OfficialProfileIdentity,
    val rootPath: String?,
    val directories: Map<OfficialIsolationArea, String>,
    val sessionFileCount: Int = 0,
    val logFileCount: Int = 0,
    val indexFileCount: Int = 0,
    val workspaceFileCount: Int = 0,
)

/** Telemetry surfaces that must stay disabled in the private build. */
enum class OfficialTelemetryKind(val wire: String) {
    SESSION_UPLOAD("sessionUpload"),
    FEEDBACK("feedback"),
    STATS("stats"),
}

/**
 * Telemetry state reported by the private driver. With telemetry disabled the
 * offline backlog must stay inside the identity root and bounded; any upload
 * recorded after the disable time is a violation.
 */
data class OfficialTelemetryState(
    val flags: Map<OfficialTelemetryKind, Boolean>,
    val backlogPath: String? = null,
    val backlogBytes: Long = 0L,
    val lastUploadAtMs: Long? = null,
    val telemetryDisabledAtMs: Long? = null,
)

/** Telemetry-off policy (zero upload on reconnect). */
object OfficialTelemetryPolicy {
    const val MAX_BACKLOG_BYTES: Long = 16L * 1024 * 1024

    /** Every telemetry surface is required to be off. */
    fun requiredOff(): Set<OfficialTelemetryKind> = OfficialTelemetryKind.entries.toSet()

    /**
     * Returns human-readable violation codes (empty = compliant):
     *  - `telemetry_flag_missing:<wire>` — driver did not report the surface;
     *  - `telemetry_flag_on:<wire>` — a telemetry surface is enabled;
     *  - `backlog_outside_identity` — backlog path is not inside this identity;
     *  - `backlog_unbounded` — backlog exceeds [MAX_BACKLOG_BYTES];
     *  - `upload_after_disable` — an upload is recorded after telemetry was
     *    disabled (or while no disable timestamp proves it stayed off).
     */
    fun validate(
        state: OfficialTelemetryState,
        identity: OfficialProfileIdentity,
        dataDir: File,
    ): List<String> {
        val violations = mutableListOf<String>()
        for (kind in OfficialTelemetryKind.entries) {
            val enabled = state.flags[kind]
            if (enabled == null) {
                violations.add("telemetry_flag_missing:${kind.wire}")
            } else if (enabled) {
                violations.add("telemetry_flag_on:${kind.wire}")
            }
        }
        if (state.backlogBytes < 0 || state.backlogBytes > MAX_BACKLOG_BYTES) {
            violations.add("backlog_unbounded")
        }
        val backlog = state.backlogPath
        if (!backlog.isNullOrBlank()) {
            val inside = OfficialIsolationPaths.isInsideIdentity(dataDir, identity, File(backlog))
            if (!inside) violations.add("backlog_outside_identity")
        }
        val lastUpload = state.lastUploadAtMs
        if (lastUpload != null && lastUpload > 0) {
            val disabledAt = state.telemetryDisabledAtMs
            if (disabledAt == null || lastUpload > disabledAt) {
                violations.add("upload_after_disable")
            }
        }
        return violations
    }
}

/**
 * Driver contract the private DSH build must implement for G7. The public
 * wrapper uses it to inspect isolation, purge an identity, move session
 * archives and verify telemetry; the public repo tests its policy, not the
 * private implementation.
 */
interface OfficialDataIsolationDriver {
    /** Describes the identity root and counts of files per area. */
    fun inspectIsolation(identity: OfficialProfileIdentity): OfficialIsolationSnapshot

    /**
     * Logout / revoke / delete: drops the identity's runtime data directories,
     * controlled caches and bounded logs. Returns true only when nothing is
     * left under the identity root.
     */
    fun purgeIdentity(identity: OfficialProfileIdentity): Boolean

    /**
     * Exports one session archive (JSONL bytes) for device migration. Returns
     * null when the session is not migratable.
     */
    fun exportSessionArchive(identity: OfficialProfileIdentity, sessionId: String): ByteArray?

    /**
     * Imports one session archive into a NEW DSH session id for [identity].
     * Must be idempotent for the same archive content; returns the new
     * session id, or null when the archive cannot be imported.
     */
    fun importSessionArchive(identity: OfficialProfileIdentity, archive: ByteArray): String?

    /** Reports telemetry flags, backlog location/size and last upload time. */
    fun telemetryState(identity: OfficialProfileIdentity): OfficialTelemetryState
}
