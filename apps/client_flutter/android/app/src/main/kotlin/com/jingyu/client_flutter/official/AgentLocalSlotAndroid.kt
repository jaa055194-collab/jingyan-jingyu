package com.jingyu.client_flutter.official

import android.content.Context
import java.net.URLDecoder
import java.net.URLEncoder

/**
 * Durable on-device slot ledger backed by private SharedPreferences.
 *
 * The whole ledger is one string set; every write uses `commit()` so a claim
 * (written before the DSH execution port is called) is on disk before the side
 * effect starts. Values are URL-encoded so ids never collide with separators.
 */
class SharedPreferencesAgentLocalSlotStore(context: Context) : AgentLocalSlotStore {
    private val prefs = context.applicationContext
        .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    override fun read(): List<AgentLocalSlot> = prefs.getStringSet(KEY_ROWS, emptySet())
        .orEmpty()
        .mapNotNull(::decode)
        .sortedBy { it.slotId }

    override fun write(slots: List<AgentLocalSlot>) {
        val encoded = slots.map(::encode).toSet()
        if (!prefs.edit().putStringSet(KEY_ROWS, encoded).commit()) {
            throw IllegalStateException("agent local slots not persisted")
        }
    }

    private companion object {
        const val PREFS_NAME = "jingyu_agent_local_slots"
        const val KEY_ROWS = "rows"
        const val FIELDS = 17

        fun enc(value: String): String = URLEncoder.encode(value, "UTF-8")

        fun dec(value: String): String = URLDecoder.decode(value, "UTF-8")

        fun encOpt(value: String?): String = if (value == null) "~" else "v${enc(value)}"

        fun decOpt(value: String): String? =
            if (value == "~") null else dec(value.removePrefix("v"))

        fun encode(slot: AgentLocalSlot): String = listOf(
            enc(slot.slotId),
            enc(slot.accountId),
            encOpt(slot.sessionId),
            slot.dueAtMs.toString(),
            slot.validUntilMs.toString(),
            if (slot.enabled) "1" else "0",
            slot.revision.toString(),
            slot.state.name,
            slot.pendingReason?.name ?: "",
            slot.claimedRevision?.toString() ?: "",
            slot.claimedRuntimeGeneration?.toString() ?: "",
            slot.leaseUntilMs?.toString() ?: "",
            slot.attemptCount.toString(),
            if (slot.requiresResumeConfirmation) "1" else "0",
            slot.resumeConfirmed?.revision?.toString() ?: "",
            slot.resumeConfirmed?.runtimeGeneration?.toString() ?: "",
            slot.resumeConfirmed?.confirmedAtMs?.toString() ?: "",
        ).joinToString("|")

        fun decode(raw: String): AgentLocalSlot? {
            val parts = raw.split("|")
            if (parts.size != FIELDS) return null
            return runCatching {
                AgentLocalSlot(
                    slotId = dec(parts[0]),
                    accountId = dec(parts[1]),
                    sessionId = decOpt(parts[2]),
                    dueAtMs = parts[3].toLong(),
                    validUntilMs = parts[4].toLong(),
                    enabled = parts[5] == "1",
                    revision = parts[6].toInt().coerceAtLeast(1),
                    state = AgentLocalSlotState.valueOf(parts[7]),
                    pendingReason = parts[8].takeIf { it.isNotEmpty() }?.let {
                        AgentLocalSlotPendingReason.valueOf(it)
                    },
                    claimedRevision = parts[9].takeIf { it.isNotEmpty() }?.toInt(),
                    claimedRuntimeGeneration = parts[10].takeIf { it.isNotEmpty() }?.toInt(),
                    leaseUntilMs = parts[11].takeIf { it.isNotEmpty() }?.toLong(),
                    attemptCount = parts[12].toInt().coerceAtLeast(0),
                    requiresResumeConfirmation = parts[13] == "1",
                    resumeConfirmed = parts[14].takeIf { it.isNotEmpty() }?.let { revision ->
                        AgentResumeConfirmation(
                            revision = revision.toInt(),
                            runtimeGeneration = parts[15].toInt(),
                            confirmedAtMs = parts[16].toLong(),
                        )
                    },
                )
            }.getOrNull()
        }
    }
}

/**
 * The DSH execution port used by the slot ledger.
 *
 * The private DSH integration installs its real dispatcher here; until then the
 * default refuses every hand-off honestly (`REFUSED`), so a due slot stays
 * pending/claimed and is never reported as executed. A real dispatcher must be
 * idempotent on [AgentLocalSlotDispatch.occurrenceKey] and must return
 * `ACCEPTED`/`ALREADY_DISPATCHED` only when the DSH runtime really holds the
 * occurrence.
 */
object AgentLocalSlotExecutionPort {
    @Volatile
    var dispatcher: AgentLocalSlotDispatcher = UnavailableAgentLocalSlotDispatcher()

    /** Hook for the private integration build to install its real dispatcher. */
    fun install(implementation: AgentLocalSlotDispatcher) {
        dispatcher = implementation
    }
}
