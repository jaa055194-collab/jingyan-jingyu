package com.jingyu.client_flutter.push

import java.time.Instant

/**
 * R3/N2 pure push contracts for the Android native side: neutral vendor
 * payload, device binding, neutral compensation snapshot, pending hints and
 * worker `displayed` receipts.
 *
 * Pure JVM: no Android framework types, no JSON library. The Flutter bridge and
 * the WorkManager worker both go through these validators, and the JVM unit
 * tests pin the same rules.
 *
 * Privacy boundary: the vendor payload is exactly `{"v":"1","kind":"sync",
 * "ref":"<opaque>"}`. The compensation snapshot and notification rows have no
 * title/body/preview fields at all; any extra key (title, body, text, preview,
 * senderName, ...) rejects the whole publish. The only copy the worker may post
 * is [PushNeutralCopy] (`鲸言鲸语` / `新消息`).
 */

/** One device push binding as stored natively (from the host PUT response). */
data class PushBinding(
    val accountId: String,
    val deviceId: String,
    val provider: String,
    val generation: Int,
    val state: String,
    val platform: String = "android",
    val appVersion: String = "",
    val registeredAt: String = "",
    val updatedAt: String = "",
) {
    /** Only an active binding of a real device may compensate. */
    val active: Boolean
        get() = state == "active" &&
            PushContract.isPrintable(accountId) &&
            PushContract.isPrintable(deviceId) &&
            provider in PushContract.PROVIDERS &&
            generation >= 0
}

/** One neutral notification row in the compensation snapshot. */
data class PushRow(
    val intentKey: String,
    val revision: Int,
    val channel: String,
    val conversationId: String,
    val messageId: String,
    val seq: Int,
    val unread: Int,
    val accountId: String,
    val expiresAtMs: Long,
) {
    /** Native row identity: one row per (channel, conversation). */
    val rowKey: String get() = "$channel|$conversationId"

    /** Business identity used for revision bookkeeping and blocked rows. */
    val key: String get() = "$intentKey|$revision"
}

/** The complete neutral snapshot published by Dart. */
data class PushSnapshot(
    val accountId: String,
    val generation: Int,
    val publishedAtMs: Long,
    val rows: List<PushRow>,
)

/** A parsed neutral wake hint retained natively until Dart consumes it. */
data class PushHint(
    val ref: String,
    val hintReceivedAtMs: Long,
    val accountId: String,
    val generation: Int,
)

/** A `displayed` receipt posted by the worker, waiting for Dart to upload it. */
data class PushPendingReceipt(
    val kind: String,
    val occurredAtMs: Long,
    val accountId: String,
    val intentKey: String,
    val revision: Int,
    val conversationId: String,
    val messageId: String,
    val seq: Int,
) {
    val key: String get() = "$kind|$intentKey"
}

/** A native row the worker believes it posted (or from the latest snapshot). */
data class PushTrackedRow(
    val intentKey: String,
    val revision: Int,
    val channel: String,
    val conversationId: String,
    val accountId: String,
) {
    val rowKey: String get() = "$channel|$conversationId"

    val key: String get() = "$intentKey|$revision"
}

/** Validated `publish` arguments from the Flutter bridge. */
data class PushPublish(
    val binding: PushBinding?,
    val snapshot: PushSnapshot,
)

/** Result of the native verified notification call. */
enum class PushShowResult(val wire: String) {
    POSTED("posted"),
    DUPLICATE("duplicate"),
    DENIED("denied"),
    CHANNEL_DISABLED("channel_disabled"),
    INVALID("invalid"),
    SUBMITTED("submitted"),
    FAILED("failed"),
}

/** Neutral copy the worker may post: never read from any snapshot field. */
object PushNeutralCopy {
    const val TITLE = "鲸言鲸语"
    const val BODY = "新消息"
}

object PushContract {
    const val MAX_ID = 512
    const val MAX_INTENT_KEY = 1024
    const val MAX_ROWS = 64
    const val MAX_HINTS = 32
    const val MAX_RECEIPTS = 256
    const val MAX_TRACKED_ROWS = 256
    const val MAX_BLOCKED_KEYS = 256
    const val PROTOCOL_VERSION = "1"
    const val KIND_SYNC = "sync"

    val PROVIDERS = setOf("fcm", "huawei", "xiaomi", "oppo", "vivo", "honor")
    val MESSAGE_CHANNELS = setOf("normal", "proactive", "task")

    private val REF_PATTERN = Regex("^[A-Za-z0-9_-]{8,80}$")

    private val BINDING_KEYS = setOf(
        "accountId",
        "deviceId",
        "provider",
        "generation",
        "state",
        "platform",
        "appVersion",
        "registeredAt",
        "updatedAt",
        "invalidatedAt",
    )

    private val SNAPSHOT_KEYS = setOf("accountId", "generation", "publishedAtMs", "rows")

    private val ROW_KEYS = setOf(
        "intentKey",
        "revision",
        "channel",
        "conversationId",
        "messageId",
        "seq",
        "unread",
        "accountId",
        "expiresAtMs",
    )

    /** Bounded printable id: non-empty, no control characters. */
    fun isPrintable(
        value: String?,
        maxLength: Int = MAX_ID,
        allowWhitespace: Boolean = true,
    ): Boolean {
        if (value == null || value.isEmpty() || value.length > maxLength) return false
        for (ch in value) {
            val code = ch.code
            if (code < 0x20 || code == 0x7F) return false
            if (!allowWhitespace && (code == 0x20 || code == 0x09)) return false
        }
        return true
    }

    fun messageIntentKey(accountId: String, conversationId: String, seq: Int): String =
        "msg:$accountId:$conversationId:$seq"

    fun isNeutralRef(value: String?): Boolean = value != null && REF_PATTERN.matches(value)

    /**
     * Strict neutral vendor payload parse. The map must contain exactly the
     * three string keys `v`, `kind`, `ref`; a notification block or any content
     * key (title/body/accountId/conversationId/...) is rejected and never
     * stored, not even as a diagnostic.
     */
    fun parseNeutralRef(payload: Map<*, *>?): String? {
        if (payload == null || payload.size != 3) return null
        if (payload.keys != setOf("v", "kind", "ref")) return null
        val v = payload["v"] as? String ?: return null
        val kind = payload["kind"] as? String ?: return null
        val ref = payload["ref"] as? String ?: return null
        if (v != PROTOCOL_VERSION || kind != KIND_SYNC) return null
        if (!isNeutralRef(ref)) return null
        return ref
    }

    /** Strict parse of the binding map published by Dart; null when malformed. */
    fun parseBinding(raw: Any?): PushBinding? {
        val map = raw as? Map<*, *> ?: return null
        if (!BINDING_KEYS.containsAll(map.keys.mapNotNull { it as? String })) return null
        if (map.keys.any { it !is String }) return null
        val accountId = map["accountId"] as? String ?: return null
        val deviceId = map["deviceId"] as? String ?: return null
        val provider = map["provider"] as? String ?: return null
        val state = map["state"] as? String ?: return null
        val generation = (map["generation"] as? Number)?.toInt() ?: return null
        if (!isPrintable(accountId) || !isPrintable(deviceId)) return null
        if (provider !in PROVIDERS || state != "active" || generation < 0) return null
        val platform = map["platform"] as? String ?: "android"
        val appVersion = map["appVersion"] as? String ?: ""
        val registeredAt = map["registeredAt"] as? String ?: ""
        val updatedAt = map["updatedAt"] as? String ?: ""
        if (!isPrintable(platform, 32) || appVersion.length > 64) return null
        if (registeredAt.length > 64 || updatedAt.length > 64) return null
        return PushBinding(
            accountId = accountId,
            deviceId = deviceId,
            provider = provider,
            generation = generation,
            state = state,
            platform = platform,
            appVersion = appVersion,
            registeredAt = registeredAt,
            updatedAt = updatedAt,
        )
    }

    /** Strict parse of one neutral row; any content key rejects the row. */
    fun parseRow(raw: Any?): PushRow? {
        val map = raw as? Map<*, *> ?: return null
        if (map.keys.any { it !is String }) return null
        if (map.keys.size != ROW_KEYS.size || !ROW_KEYS.containsAll(map.keys.map { it as String })) {
            return null
        }
        val intentKey = map["intentKey"] as? String ?: return null
        val revision = (map["revision"] as? Number)?.toInt() ?: return null
        val channel = map["channel"] as? String ?: return null
        val conversationId = map["conversationId"] as? String ?: return null
        val messageId = map["messageId"] as? String ?: return null
        val seq = (map["seq"] as? Number)?.toInt() ?: return null
        val unread = (map["unread"] as? Number)?.toInt() ?: return null
        val accountId = map["accountId"] as? String ?: return null
        val expiresAtMs = (map["expiresAtMs"] as? Number)?.toLong() ?: return null
        if (!isPrintable(intentKey, MAX_INTENT_KEY)) return null
        if (revision < 0 || channel !in MESSAGE_CHANNELS) return null
        if (!isPrintable(conversationId) || !isPrintable(messageId)) return null
        if (seq < 1 || unread !in 1..9999 || !isPrintable(accountId)) return null
        if (expiresAtMs <= 0) return null
        if (intentKey != messageIntentKey(accountId, conversationId, seq)) return null
        return PushRow(
            intentKey = intentKey,
            revision = revision,
            channel = channel,
            conversationId = conversationId,
            messageId = messageId,
            seq = seq,
            unread = unread,
            accountId = accountId,
            expiresAtMs = expiresAtMs,
        )
    }

    /** Strict parse of the snapshot root and every row. */
    fun parseSnapshot(raw: Any?): PushSnapshot? {
        val map = raw as? Map<*, *> ?: return null
        if (map.keys.any { it !is String }) return null
        if (map.keys.size != SNAPSHOT_KEYS.size || !SNAPSHOT_KEYS.containsAll(map.keys.map { it as String })) {
            return null
        }
        val accountId = map["accountId"] as? String ?: return null
        val generation = (map["generation"] as? Number)?.toInt() ?: return null
        val publishedAtMs = (map["publishedAtMs"] as? Number)?.toLong() ?: return null
        if (!isPrintable(accountId) || generation < 0 || publishedAtMs < 0) return null
        val rowsRaw = map["rows"] as? List<*> ?: return null
        if (rowsRaw.size > MAX_ROWS) return null
        val rows = mutableListOf<PushRow>()
        val rowKeys = mutableSetOf<String>()
        for (entry in rowsRaw) {
            val row = parseRow(entry) ?: return null
            if (row.accountId != accountId) return null
            if (!rowKeys.add(row.rowKey)) return null
            rows += row
        }
        return PushSnapshot(
            accountId = accountId,
            generation = generation,
            publishedAtMs = publishedAtMs,
            rows = rows,
        )
    }

    /**
     * Validates one `publish` call: binding (or null) + snapshot, both of the
     * same account and generation. A generation-0 snapshot must not carry a
     * binding; an active binding must match the snapshot generation exactly so
     * old-generation rows can never inherit a new binding.
     */
    fun parsePublishArgs(raw: Any?): PushPublish? {
        val map = raw as? Map<*, *> ?: return null
        if (map.keys != setOf("binding", "snapshot")) return null
        val bindingRaw = map["binding"]
        val binding = if (bindingRaw == null) null else parseBinding(bindingRaw) ?: return null
        val snapshot = parseSnapshot(map["snapshot"]) ?: return null
        if (binding != null && binding.accountId != snapshot.accountId) return null
        if (binding != null && binding.generation != snapshot.generation) return null
        if (binding == null && snapshot.generation != 0) return null
        return PushPublish(binding = binding, snapshot = snapshot)
    }

    /** Whether a snapshot row is still worth compensating at [nowMs]. */
    fun isEligible(row: PushRow, accountId: String, nowMs: Long): Boolean =
        row.accountId == accountId &&
            row.conversationId.isNotEmpty() &&
            row.channel in MESSAGE_CHANNELS &&
            row.revision >= 0 &&
            row.seq >= 1 &&
            row.messageId.isNotEmpty() &&
            row.expiresAtMs > nowMs &&
            row.intentKey == messageIntentKey(row.accountId, row.conversationId, row.seq)

    /**
     * Pure pre-post gate shared by the verified notification bridge and the
     * JVM tests. Returns the terminal outcome when the row must not be posted,
     * or null when it may proceed to `notify`. A previously accepted revision
     * is a duplicate (native N1 revision table); an invalid row is invalid; a
     * revoked permission or disabled channel is reported distinctly so the
     * client can avoid recording `displayed` without claiming a failure.
     */
    fun gateOutcome(
        valid: Boolean,
        permissionAllowed: Boolean,
        channelAllowed: Boolean,
        seenRevision: Int?,
        revision: Int,
    ): PushShowResult? {
        if (!valid) return PushShowResult.INVALID
        if (!permissionAllowed) return PushShowResult.DENIED
        if (!channelAllowed) return PushShowResult.CHANNEL_DISABLED
        if (revision < 0 || (seenRevision != null && revision <= seenRevision)) {
            return PushShowResult.DUPLICATE
        }
        return null
    }

    /**
     * Post-attempt outcome: only an active-row lookup proves `posted`;
     * a miss is the conservative `submitted` (not displayed evidence).
     */
    fun verifiedOutcome(activeRowFound: Boolean): PushShowResult =
        if (activeRowFound) PushShowResult.POSTED else PushShowResult.SUBMITTED

    /** The business-referenced `displayed` receipt for a worker-posted row. */
    fun displayedReceipt(row: PushRow, nowMs: Long): PushPendingReceipt =
        PushPendingReceipt(
            kind = "displayed",
            occurredAtMs = nowMs,
            accountId = row.accountId,
            intentKey = row.intentKey,
            revision = row.revision,
            conversationId = row.conversationId,
            messageId = row.messageId,
            seq = row.seq,
        )

    /** Wire form consumed by Dart `PushReceiptFact.parse`. */
    fun receiptWire(receipt: PushPendingReceipt): Map<String, Any?> = mapOf(
        "kind" to receipt.kind,
        "occurredAt" to Instant.ofEpochMilli(receipt.occurredAtMs).toString(),
        "intentKey" to receipt.intentKey,
        "revision" to receipt.revision,
        "conversationId" to receipt.conversationId,
        "messageId" to receipt.messageId,
        "seq" to receipt.seq,
    )

    /** Wire form consumed by Dart `PushNativePending.parse`. */
    fun hintWire(hint: PushHint): Map<String, Any?> = mapOf(
        "ref" to hint.ref,
        "hintReceivedAt" to Instant.ofEpochMilli(hint.hintReceivedAtMs).toString(),
    )
}
