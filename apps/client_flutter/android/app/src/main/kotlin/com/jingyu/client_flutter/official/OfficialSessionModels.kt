package com.jingyu.client_flutter.official

/**
 * R3/G3b phone-local session preparation boundary (pure JVM).
 *
 * The client owns history preparation, mapping and generations; the private
 * DSH Host implements [OfficialSessionNativeDriver] and turns a validated seed
 * into a real persisted session plus workspace attachment. Every call carries
 * `authGeneration` and `sessionGeneration`; the coordinator checks engine
 * phase, account, auth-generation fence and retired sessions before/after the
 * driver call, and a late callback after revoke/stop is rejected.
 *
 * Nothing here logs or returns primary content or persona text. Seed JSON is
 * only passed through to the driver, which owns real `validateSessionLog`.
 */
object OfficialSessionReason {
    const val ENGINE_NOT_RUNNING = "engine_not_running"
    const val ACCOUNT_MISMATCH = "account_mismatch"
    const val INVALID_SEED = "invalid_seed"
    const val INVALID_SESSION = "invalid_session"
    const val STALE_GENERATION = "stale_generation"
    const val REVOKED = "revoked"
    const val SESSION_CONFLICT = "session_conflict"
    const val NOT_FOUND = "session_not_found"
    const val RUNTIME_UNAVAILABLE = "runtime_unavailable"
    const val ATTACH_FAILED = "attach_failed"

    val ALL = setOf(
        ENGINE_NOT_RUNNING,
        ACCOUNT_MISMATCH,
        INVALID_SEED,
        INVALID_SESSION,
        STALE_GENERATION,
        REVOKED,
        SESSION_CONFLICT,
        NOT_FOUND,
        RUNTIME_UNAVAILABLE,
        ATTACH_FAILED,
    )

    fun normalize(raw: String?): String =
        if (raw != null && raw in ALL) raw else RUNTIME_UNAVAILABLE
}

data class OfficialSessionInspectRequest(
    val account: String,
    val sessionId: String,
    val authGeneration: Int,
    val sessionGeneration: Int,
)

data class OfficialSessionInspection(
    val exists: Boolean,
    val persistedComplete: Boolean,
    val attached: Boolean = false,
    val workspaceReady: Boolean = false,
    val listed: Boolean = false,
    val followReady: Boolean = false,
    val firstScreenReady: Boolean = false,
    val eventCount: Int? = null,
    val boundary: Int? = null,
    val seedDigest: String? = null,
    val reason: String? = null,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "exists" to exists,
        "persistedComplete" to persistedComplete,
        "attached" to attached,
        "workspaceReady" to workspaceReady,
        "listed" to listed,
        "followReady" to followReady,
        "firstScreenReady" to firstScreenReady,
        "eventCount" to eventCount,
        "boundary" to boundary,
        "seedDigest" to seedDigest,
        "reason" to reason?.let { OfficialSessionReason.normalize(it) },
    )

    companion object {
        fun rejected(reason: String): OfficialSessionInspection =
            OfficialSessionInspection(
                exists = false,
                persistedComplete = false,
                reason = OfficialSessionReason.normalize(reason),
            )
    }
}

data class OfficialSessionCreateRequest(
    val account: String,
    val sessionId: String,
    val authGeneration: Int,
    val sessionGeneration: Int,
    val seedJson: String,
    val seedDigest: String,
    val eventCount: Int,
    val boundary: Int,
    val aiProfileId: String,
    val aiAccountId: String,
    val importBatchId: String,
)

data class OfficialSessionCreateOutcome(
    val accepted: Boolean,
    val persisted: Boolean,
    val eventCount: Int? = null,
    val boundary: Int? = null,
    val seedDigest: String? = null,
    val reason: String? = null,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "accepted" to accepted,
        "persisted" to persisted,
        "eventCount" to eventCount,
        "boundary" to boundary,
        "seedDigest" to seedDigest,
        "reason" to reason?.let { OfficialSessionReason.normalize(it) },
    )

    companion object {
        fun rejected(reason: String): OfficialSessionCreateOutcome =
            OfficialSessionCreateOutcome(
                accepted = false,
                persisted = false,
                reason = OfficialSessionReason.normalize(reason),
            )
    }
}

data class OfficialSessionAttachRequest(
    val account: String,
    val sessionId: String,
    val authGeneration: Int,
    val sessionGeneration: Int,
    val workspaceId: String?,
)

data class OfficialSessionAttachOutcome(
    val accepted: Boolean,
    val workspaceReady: Boolean = false,
    val listed: Boolean = false,
    val followReady: Boolean = false,
    val firstScreenReady: Boolean = false,
    val reason: String? = null,
) {
    val fullyReady: Boolean
        get() = accepted && workspaceReady && listed && followReady && firstScreenReady

    fun toMap(): Map<String, Any?> = mapOf(
        "accepted" to accepted,
        "workspaceReady" to workspaceReady,
        "listed" to listed,
        "followReady" to followReady,
        "firstScreenReady" to firstScreenReady,
        "reason" to reason?.let { OfficialSessionReason.normalize(it) },
    )

    companion object {
        fun rejected(reason: String): OfficialSessionAttachOutcome =
            OfficialSessionAttachOutcome(
                accepted = false,
                reason = OfficialSessionReason.normalize(reason),
            )
    }
}

data class OfficialSessionRetireRequest(
    val account: String,
    val sessionId: String,
    val authGeneration: Int,
    val sessionGeneration: Int,
    val reason: String,
)

data class OfficialSessionRetireOutcome(
    val accepted: Boolean,
    val reason: String? = null,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "accepted" to accepted,
        "reason" to reason?.let { OfficialSessionReason.normalize(it) },
    )

    companion object {
        fun rejected(reason: String): OfficialSessionRetireOutcome =
            OfficialSessionRetireOutcome(
                accepted = false,
                reason = OfficialSessionReason.normalize(reason),
            )
    }
}

data class OfficialSessionAppendRequest(
    val account: String,
    val sessionId: String,
    val authGeneration: Int,
    val sessionGeneration: Int,
    val expectedBoundary: Int,
    val eventsJson: String,
    val eventCount: Int,
)

data class OfficialSessionAppendOutcome(
    val accepted: Boolean,
    val supported: Boolean = true,
    val boundary: Int? = null,
    val seedDigest: String? = null,
    val reason: String? = null,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "accepted" to accepted,
        "supported" to supported,
        "boundary" to boundary,
        "seedDigest" to seedDigest,
        "reason" to reason?.let { OfficialSessionReason.normalize(it) },
    )

    companion object {
        fun rejected(reason: String, supported: Boolean = true): OfficialSessionAppendOutcome =
            OfficialSessionAppendOutcome(
                accepted = false,
                supported = supported,
                reason = OfficialSessionReason.normalize(reason),
            )
    }
}

/**
 * Optional native session-import hooks. Defaults are honest failures
 * (`runtime_unavailable`): the public build has no private DSH Host, so
 * nothing pretends to create or persist a session.
 */
interface OfficialSessionNativeDriver {
    fun inspectSession(
        request: OfficialSessionInspectRequest,
        onDone: (OfficialSessionInspection) -> Unit,
    ) {
        onDone(OfficialSessionInspection.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
    }

    fun createSeededSession(
        request: OfficialSessionCreateRequest,
        onDone: (OfficialSessionCreateOutcome) -> Unit,
    ) {
        onDone(OfficialSessionCreateOutcome.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
    }

    fun attachSession(
        request: OfficialSessionAttachRequest,
        onDone: (OfficialSessionAttachOutcome) -> Unit,
    ) {
        onDone(OfficialSessionAttachOutcome.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
    }

    fun retireSession(
        request: OfficialSessionRetireRequest,
        onDone: (OfficialSessionRetireOutcome) -> Unit,
    ) {
        // Nothing was created in the public build; retire is an accepted no-op
        // only when no private driver exists (mirrors revokeAgentBinding).
        onDone(OfficialSessionRetireOutcome(accepted = true))
    }

    fun appendSeededEvents(
        request: OfficialSessionAppendRequest,
        onDone: (OfficialSessionAppendOutcome) -> Unit,
    ) {
        onDone(
            OfficialSessionAppendOutcome.rejected(
                OfficialSessionReason.RUNTIME_UNAVAILABLE,
                supported = false,
            ),
        )
    }
}

/** Pure-JVM argument validation for the `jingyu/official_runtime` channel. */
object OfficialSessionArgs {
    private fun text(map: Map<String, Any?>, key: String): String? =
        (map[key] as? String)?.trim()?.takeIf { it.isNotEmpty() }

    private fun int(map: Map<String, Any?>, key: String): Int? =
        when (val value = map[key]) {
            is Int -> value
            is Long -> if (value in Int.MIN_VALUE.toLong()..Int.MAX_VALUE.toLong()) value.toInt() else null
            else -> null
        }

    private fun nonNegInt(map: Map<String, Any?>, key: String): Int? =
        int(map, key)?.takeIf { it >= 0 }

    private val digestRegex = Regex("^[0-9a-f]{64}$")

    private fun asMap(arguments: Any?): Map<String, Any?>? {
        if (arguments !is Map<*, *>) return null
        val out = HashMap<String, Any?>()
        for ((k, v) in arguments) {
            if (k !is String) return null
            out[k] = v
        }
        return out
    }

    private fun common(
        map: Map<String, Any?>,
    ): Triple<String, String, Pair<Int, Int>>? {
        val account = text(map, "account") ?: return null
        val sessionId = text(map, "sessionId") ?: return null
        val auth = nonNegInt(map, "authGeneration") ?: return null
        val session = int(map, "sessionGeneration")?.takeIf { it >= 1 } ?: return null
        return Triple(account, sessionId, Pair(auth, session))
    }

    fun decodeInspect(arguments: Any?): OfficialSessionInspectRequest? {
        val map = asMap(arguments) ?: return null
        val (account, sessionId, gens) = common(map) ?: return null
        return OfficialSessionInspectRequest(account, sessionId, gens.first, gens.second)
    }

    fun decodeCreate(arguments: Any?): OfficialSessionCreateRequest? {
        val map = asMap(arguments) ?: return null
        val (account, sessionId, gens) = common(map) ?: return null
        val seedJson = text(map, "seedJson") ?: return null
        val digest = text(map, "seedDigest") ?: return null
        if (!digestRegex.matches(digest)) return null
        val eventCount = nonNegInt(map, "eventCount") ?: return null
        val boundary = nonNegInt(map, "boundary") ?: return null
        if (boundary != eventCount) return null
        val aiProfileId = text(map, "aiProfileId") ?: return null
        val aiAccountId = text(map, "aiAccountId") ?: return null
        val importBatchId = text(map, "importBatchId") ?: return null
        return OfficialSessionCreateRequest(
            account = account,
            sessionId = sessionId,
            authGeneration = gens.first,
            sessionGeneration = gens.second,
            seedJson = seedJson,
            seedDigest = digest,
            eventCount = eventCount,
            boundary = boundary,
            aiProfileId = aiProfileId,
            aiAccountId = aiAccountId,
            importBatchId = importBatchId,
        )
    }

    fun decodeAttach(arguments: Any?): OfficialSessionAttachRequest? {
        val map = asMap(arguments) ?: return null
        val (account, sessionId, gens) = common(map) ?: return null
        val workspaceRaw = map["workspaceId"]
        val workspaceId = when (workspaceRaw) {
            null -> null
            is String -> workspaceRaw.trim().takeIf { it.isNotEmpty() }
            else -> return null
        }
        return OfficialSessionAttachRequest(
            account = account,
            sessionId = sessionId,
            authGeneration = gens.first,
            sessionGeneration = gens.second,
            workspaceId = workspaceId,
        )
    }

    fun decodeRetire(arguments: Any?): OfficialSessionRetireRequest? {
        val map = asMap(arguments) ?: return null
        val (account, sessionId, gens) = common(map) ?: return null
        val reason = text(map, "reason") ?: return null
        return OfficialSessionRetireRequest(
            account = account,
            sessionId = sessionId,
            authGeneration = gens.first,
            sessionGeneration = gens.second,
            reason = reason,
        )
    }

    fun decodeAppend(arguments: Any?): OfficialSessionAppendRequest? {
        val map = asMap(arguments) ?: return null
        val (account, sessionId, gens) = common(map) ?: return null
        val expectedBoundary = nonNegInt(map, "expectedBoundary") ?: return null
        val eventsJson = text(map, "eventsJson") ?: return null
        val eventCount = int(map, "eventCount")?.takeIf { it >= 1 } ?: return null
        return OfficialSessionAppendRequest(
            account = account,
            sessionId = sessionId,
            authGeneration = gens.first,
            sessionGeneration = gens.second,
            expectedBoundary = expectedBoundary,
            eventsJson = eventsJson,
            eventCount = eventCount,
        )
    }
}
