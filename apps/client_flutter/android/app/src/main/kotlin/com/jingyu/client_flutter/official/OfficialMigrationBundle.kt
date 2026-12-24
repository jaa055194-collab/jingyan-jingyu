package com.jingyu.client_flutter.official

import java.io.File

/**
 * R3/G7 PR1: pure path/domain policy for a device-migration bundle, mirroring
 * the Dart `official_migration_bundle.dart` rules. Used by native code that
 * reads or writes bundle files (zip handling, archive extraction guard) so a
 * native path can never accept a forbidden domain or escape the bundle
 * directory.
 *
 * The manifest itself is validated by the Dart codec; this object only carries
 * the shared constants and the path/domain predicates.
 */
object OfficialMigrationBundlePolicy {
    const val FORMAT = "jingyu.official.migration"
    const val VERSION = 1

    const val MANIFEST_FILE = "manifest.json"
    const val SUMS_FILE = "SHA256SUMS"
    const val ARCHIVE_INDEX = "archives/index.json"
    const val ARCHIVE_DIR = "archives/"

    val ALLOWED_DOMAINS: Set<String> = setOf(
        "mappings",
        "taskCheckpoints",
        "unresolvedOperations",
        "approvedMemories",
        "fileIndex",
        "modelIndex",
        "sessionArchives",
    )

    val FORBIDDEN_DOMAINS: Set<String> = setOf(
        "deviceCredentials",
        "deviceBindings",
        "executionLeases",
        "pendingApprovals",
        "outboundQueues",
        "credentials",
        "authTokens",
        "refreshTokens",
        "vaultKeys",
        "pin",
        "hostSession",
        "deviceTokens",
    )

    val REQUIRED_EXCLUDED_DOMAINS: List<String> = listOf(
        "deviceCredentials",
        "executionLeases",
        "pendingApprovals",
        "outboundQueues",
    )

    /** Fixed payload paths of the text domains. */
    val FIXED_DOMAIN_PATHS: Map<String, String> = mapOf(
        "mappings" to "mappings/mappings.json",
        "taskCheckpoints" to "tasks/checkpoints.json",
        "unresolvedOperations" to "tasks/unresolved_operations.json",
        "approvedMemories" to "memories/approved.json",
        "fileIndex" to "indexes/files.json",
        "modelIndex" to "indexes/models.json",
    )

    private val SAFE_ARCHIVE_ID = Regex("[A-Za-z0-9._-]{1,64}")

    fun isForbiddenDomain(name: String): Boolean = FORBIDDEN_DOMAINS.contains(name)

    fun isAllowedDomain(name: String): Boolean =
        ALLOWED_DOMAINS.contains(name) && !FORBIDDEN_DOMAINS.contains(name)

    fun isSafeArchiveId(archiveId: String): Boolean =
        archiveId != "." && archiveId != ".." && SAFE_ARCHIVE_ID.matches(archiveId)

    fun archivePath(archiveId: String): String? =
        if (isSafeArchiveId(archiveId)) "$ARCHIVE_DIR$archiveId.jsonl" else null

    /** True for a payload file path the codec may carry (never manifest/SHA256SUMS). */
    fun isAllowedPayloadPath(path: String): Boolean = domainForPath(path) != null

    /** Domain owning [path], or null when the path is not a valid payload path. */
    fun domainForPath(path: String): String? {
        if (path.isEmpty() || path.length > 256) return null
        if (path.startsWith("/") || path.contains('\\') || path.contains("..") || path.contains("//")) {
            return null
        }
        for ((domain, fixed) in FIXED_DOMAIN_PATHS) {
            if (path == fixed) return domain
        }
        if (path == ARCHIVE_INDEX) return "sessionArchives"
        if (!path.startsWith(ARCHIVE_DIR) || !path.endsWith(".jsonl")) return null
        val archiveId = path.removePrefix(ARCHIVE_DIR).removeSuffix(".jsonl")
        return if (isSafeArchiveId(archiveId)) "sessionArchives" else null
    }

    /**
     * Validates the manifest's declared domains/exclusions before any file is
     * extracted. Returns violation codes (empty = acceptable):
     *  - `forbidden_domain:<name>` / `unknown_domain:<name>`;
     *  - `excluded_missing:<name>` for each required exclusion not declared.
     */
    fun validateManifestDomains(
        domains: Collection<String>,
        excluded: Collection<String>,
    ): List<String> {
        val violations = mutableListOf<String>()
        for (domain in domains) {
            if (isForbiddenDomain(domain)) {
                violations.add("forbidden_domain:$domain")
            } else if (!isAllowedDomain(domain)) {
                violations.add("unknown_domain:$domain")
            }
        }
        val excludedSet = excluded.toSet()
        for (required in REQUIRED_EXCLUDED_DOMAINS) {
            if (!excludedSet.contains(required)) violations.add("excluded_missing:$required")
        }
        return violations
    }

    /**
     * Resolves a validated payload path under [bundleDir], refusing anything
     * that escapes it (defence in depth for native extraction).
     */
    fun resolvePayloadFile(bundleDir: File, path: String): File? {
        if (!isAllowedPayloadPath(path)) return null
        val canonicalRoot = runCatching { bundleDir.canonicalFile }.getOrNull() ?: return null
        val candidate = runCatching { File(bundleDir, path).canonicalFile }.getOrNull() ?: return null
        if (!candidate.path.startsWith(canonicalRoot.path + File.separator)) return null
        return candidate
    }
}
