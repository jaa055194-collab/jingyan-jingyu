package com.jingyu.client_flutter.push

import android.content.Context
import android.content.SharedPreferences
import com.jingyu.client_flutter.MessageNotifications
import org.json.JSONArray
import org.json.JSONObject

/**
 * R3/N2 Android adapters for the pure push stores and the notification surface.
 *
 * All durable push state lives in one app-private SharedPreferences file
 * (`jingyu_push_state`): active binding, neutral snapshot, pending hints,
 * pending worker `displayed` receipts, tracked rows, blocked keys and the
 * `needsSync` flag. Every write uses `commit()` so the WorkManager worker sees
 * the state Dart published. Nothing here stores message text, titles, vendor
 * tokens or credentials.
 */
class SharedPreferencesPushStores(context: Context) :
    PushBindingStore,
    PushSnapshotStore,
    PushHintStore,
    PushReceiptStore,
    PushRuntimeStore {
    private val prefs: SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    // -- binding -------------------------------------------------------------

    override fun readBinding(): PushBinding? = runCatching {
        val raw = prefs.getString(KEY_BINDING, null) ?: return null
        val json = JSONObject(raw)
        val binding = PushBinding(
            accountId = json.optString("accountId"),
            deviceId = json.optString("deviceId"),
            provider = json.optString("provider"),
            generation = json.optInt("generation", -1),
            state = json.optString("state"),
            platform = json.optString("platform", "android"),
            appVersion = json.optString("appVersion", ""),
            registeredAt = json.optString("registeredAt", ""),
            updatedAt = json.optString("updatedAt", ""),
        )
        if (binding.active) binding else null
    }.getOrNull()

    override fun writeBinding(binding: PushBinding?) {
        val editor = prefs.edit()
        if (binding == null || !binding.active) {
            editor.remove(KEY_BINDING)
        } else {
            editor.putString(KEY_BINDING, bindingJson(binding))
        }
        editor.commit()
    }

    // -- snapshot ------------------------------------------------------------

    override fun readSnapshot(): PushSnapshot? = runCatching {
        val raw = prefs.getString(KEY_SNAPSHOT, null) ?: return null
        val json = JSONObject(raw)
        val rowsJson = json.optJSONArray("rows") ?: return null
        val rows = ArrayList<Any?>()
        for (i in 0 until rowsJson.length()) {
            val row = rowsJson.optJSONObject(i) ?: return null
            rows += mapOf(
                "intentKey" to row.optString("intentKey"),
                "revision" to row.optInt("revision", -1),
                "channel" to row.optString("channel"),
                "conversationId" to row.optString("conversationId"),
                "messageId" to row.optString("messageId"),
                "seq" to row.optInt("seq", -1),
                "unread" to row.optInt("unread", -1),
                "accountId" to row.optString("accountId"),
                "expiresAtMs" to row.optLong("expiresAtMs", -1L),
            )
        }
        // Re-parse through the same strict validator the bridge uses, so a
        // corrupted or hand-edited snapshot can never loosen the schema.
        PushContract.parseSnapshot(
            mapOf(
                "accountId" to json.optString("accountId"),
                "generation" to json.optInt("generation", -1),
                "publishedAtMs" to json.optLong("publishedAtMs", -1L),
                "rows" to rows,
            ),
        )
    }.getOrNull()

    override fun writeSnapshot(snapshot: PushSnapshot?) {
        val editor = prefs.edit()
        if (snapshot == null) {
            editor.remove(KEY_SNAPSHOT)
        } else {
            editor.putString(KEY_SNAPSHOT, snapshotJson(snapshot))
        }
        editor.commit()
    }

    /**
     * Atomically publishes the binding and snapshot Dart sent in one call.
     * The worker can therefore never observe a new binding with an old
     * generation's snapshot (or the reverse) from a torn two-step write.
     */
    fun publish(binding: PushBinding?, snapshot: PushSnapshot): Boolean {
        val editor = prefs.edit()
        if (binding == null || !binding.active) {
            editor.remove(KEY_BINDING)
        } else {
            editor.putString(KEY_BINDING, bindingJson(binding))
        }
        editor.putString(KEY_SNAPSHOT, snapshotJson(snapshot))
        return editor.commit()
    }

    // -- hints ---------------------------------------------------------------

    override fun readHints(): List<PushHint> = runCatching {
        val raw = prefs.getString(KEY_HINTS, null) ?: return emptyList()
        val array = JSONArray(raw)
        val out = ArrayList<PushHint>()
        for (i in 0 until minOf(array.length(), PushContract.MAX_HINTS)) {
            val item = array.optJSONObject(i) ?: continue
            val ref = item.optString("ref")
            val accountId = item.optString("accountId")
            val generation = item.optInt("generation", -1)
            val at = item.optLong("hintReceivedAtMs", -1L)
            if (!PushContract.isNeutralRef(ref)) continue
            if (!PushContract.isPrintable(accountId) || generation < 0 || at <= 0) continue
            out += PushHint(ref, at, accountId, generation)
        }
        out
    }.getOrDefault(emptyList())

    override fun writeHints(hints: List<PushHint>) {
        val array = JSONArray()
        for (hint in hints.takeLast(PushContract.MAX_HINTS)) {
            array.put(
                JSONObject()
                    .put("ref", hint.ref)
                    .put("hintReceivedAtMs", hint.hintReceivedAtMs)
                    .put("accountId", hint.accountId)
                    .put("generation", hint.generation),
            )
        }
        prefs.edit().putString(KEY_HINTS, array.toString()).commit()
    }

    // -- receipts ------------------------------------------------------------

    override fun readReceipts(): List<PushPendingReceipt> = runCatching {
        val raw = prefs.getString(KEY_RECEIPTS, null) ?: return emptyList()
        val array = JSONArray(raw)
        val out = ArrayList<PushPendingReceipt>()
        for (i in 0 until minOf(array.length(), PushContract.MAX_RECEIPTS)) {
            val item = array.optJSONObject(i) ?: continue
            val kind = item.optString("kind")
            val accountId = item.optString("accountId")
            val intentKey = item.optString("intentKey")
            val conversationId = item.optString("conversationId")
            val messageId = item.optString("messageId")
            val revision = item.optInt("revision", -1)
            val seq = item.optInt("seq", -1)
            val at = item.optLong("occurredAtMs", -1L)
            if (kind != "displayed") continue
            if (!PushContract.isPrintable(accountId) || !PushContract.isPrintable(conversationId)) continue
            if (!PushContract.isPrintable(messageId) || revision < 0 || seq < 1 || at <= 0) continue
            if (intentKey != PushContract.messageIntentKey(accountId, conversationId, seq)) continue
            out += PushPendingReceipt(
                kind = kind,
                occurredAtMs = at,
                accountId = accountId,
                intentKey = intentKey,
                revision = revision,
                conversationId = conversationId,
                messageId = messageId,
                seq = seq,
            )
        }
        out
    }.getOrDefault(emptyList())

    override fun writeReceipts(receipts: List<PushPendingReceipt>) {
        val array = JSONArray()
        for (receipt in receipts.takeLast(PushContract.MAX_RECEIPTS)) {
            array.put(
                JSONObject()
                    .put("kind", receipt.kind)
                    .put("occurredAtMs", receipt.occurredAtMs)
                    .put("accountId", receipt.accountId)
                    .put("intentKey", receipt.intentKey)
                    .put("revision", receipt.revision)
                    .put("conversationId", receipt.conversationId)
                    .put("messageId", receipt.messageId)
                    .put("seq", receipt.seq),
            )
        }
        prefs.edit().putString(KEY_RECEIPTS, array.toString()).commit()
    }

    // -- worker row state ----------------------------------------------------

    override fun trackedRows(): List<PushTrackedRow> = runCatching {
        val raw = prefs.getString(KEY_TRACKED, null) ?: return emptyList()
        val array = JSONArray(raw)
        val out = ArrayList<PushTrackedRow>()
        for (i in 0 until minOf(array.length(), PushContract.MAX_TRACKED_ROWS)) {
            val item = array.optJSONObject(i) ?: continue
            val accountId = item.optString("accountId")
            val intentKey = item.optString("intentKey")
            val conversationId = item.optString("conversationId")
            val channel = item.optString("channel")
            val revision = item.optInt("revision", -1)
            val seq = item.optInt("seq", -1)
            if (!PushContract.isPrintable(accountId) || !PushContract.isPrintable(conversationId)) continue
            if (channel !in PushContract.MESSAGE_CHANNELS || revision < 0 || seq < 1) continue
            if (intentKey != PushContract.messageIntentKey(accountId, conversationId, seq)) continue
            out += PushTrackedRow(intentKey, revision, channel, conversationId, accountId)
        }
        out
    }.getOrDefault(emptyList())

    override fun writeTrackedRows(rows: List<PushTrackedRow>) {
        val seen = LinkedHashMap<String, PushTrackedRow>()
        for (row in rows) seen[row.rowKey] = row
        val array = JSONArray()
        for (row in seen.values.toList().takeLast(PushContract.MAX_TRACKED_ROWS)) {
            val seq = row.intentKey.substringAfterLast(':').toIntOrNull() ?: 0
            array.put(
                JSONObject()
                    .put("intentKey", row.intentKey)
                    .put("revision", row.revision)
                    .put("channel", row.channel)
                    .put("conversationId", row.conversationId)
                    .put("accountId", row.accountId)
                    .put("seq", seq),
            )
        }
        prefs.edit().putString(KEY_TRACKED, array.toString()).commit()
    }

    override fun blockedKeys(): Set<String> = runCatching {
        val raw = prefs.getString(KEY_BLOCKED, null) ?: return emptySet()
        val array = JSONArray(raw)
        val out = LinkedHashSet<String>()
        for (i in 0 until minOf(array.length(), PushContract.MAX_BLOCKED_KEYS)) {
            val entry = array.optString(i)
            if (entry.length in 1..(PushContract.MAX_INTENT_KEY + 16)) out += entry
        }
        out
    }.getOrDefault(emptySet())

    override fun addBlockedKeys(keys: Set<String>) {
        if (keys.isEmpty()) return
        val merged = LinkedHashSet(blockedKeys())
        for (key in keys) {
            if (key.length in 1..(PushContract.MAX_INTENT_KEY + 16)) merged += key
        }
        val array = JSONArray()
        for (key in merged.toList().takeLast(PushContract.MAX_BLOCKED_KEYS)) array.put(key)
        prefs.edit().putString(KEY_BLOCKED, array.toString()).commit()
    }

    override fun needsSync(): Boolean = prefs.getBoolean(KEY_NEEDS_SYNC, false)

    override fun setNeedsSync(value: Boolean) {
        prefs.edit().putBoolean(KEY_NEEDS_SYNC, value).commit()
    }

    override fun clear() {
        prefs.edit()
            .remove(KEY_BINDING)
            .remove(KEY_SNAPSHOT)
            .remove(KEY_HINTS)
            .remove(KEY_RECEIPTS)
            .remove(KEY_TRACKED)
            .remove(KEY_BLOCKED)
            .remove(KEY_NEEDS_SYNC)
            .commit()
    }

    /**
     * Consumes everything the next Dart session should see for [accountId]:
     * pending worker `displayed` receipts and neutral hints of that account,
     * plus the `needsSync` flag. Entries of any other (previous) account are
     * dropped in the same commit and can never affect the new account.
     */
    fun consumePending(accountId: String): Map<String, Any?> {
        val receipts = readReceipts()
        val hints = readHints()
        val pendingNeedsSync = needsSync()
        val matchingReceipts = receipts.filter { it.accountId == accountId }
        val matchingHints = hints.filter { it.accountId == accountId }
        // Always clear both stores: non-matching entries are stale old-account
        // state, matching entries are being handed to Dart exactly once.
        val editor = prefs.edit()
            .remove(KEY_RECEIPTS)
            .remove(KEY_HINTS)
            .putBoolean(KEY_NEEDS_SYNC, false)
        editor.commit()
        return mapOf(
            "receipts" to matchingReceipts.map { PushContract.receiptWire(it) },
            "hints" to matchingHints.map { PushContract.hintWire(it) },
            "needsSync" to pendingNeedsSync,
        )
    }

    private fun bindingJson(binding: PushBinding): String = JSONObject()
        .put("accountId", binding.accountId)
        .put("deviceId", binding.deviceId)
        .put("provider", binding.provider)
        .put("generation", binding.generation)
        .put("state", "active")
        .put("platform", binding.platform)
        .put("appVersion", binding.appVersion)
        .put("registeredAt", binding.registeredAt)
        .put("updatedAt", binding.updatedAt)
        .toString()

    private fun snapshotJson(snapshot: PushSnapshot): String {
        val rows = JSONArray()
        for (row in snapshot.rows) {
            rows.put(
                JSONObject()
                    .put("intentKey", row.intentKey)
                    .put("revision", row.revision)
                    .put("channel", row.channel)
                    .put("conversationId", row.conversationId)
                    .put("messageId", row.messageId)
                    .put("seq", row.seq)
                    .put("unread", row.unread)
                    .put("accountId", row.accountId)
                    .put("expiresAtMs", row.expiresAtMs),
            )
        }
        return JSONObject()
            .put("accountId", snapshot.accountId)
            .put("generation", snapshot.generation)
            .put("publishedAtMs", snapshot.publishedAtMs)
            .put("rows", rows)
            .toString()
    }

    companion object {
        const val PREFS_NAME = "jingyu_push_state"
        private const val KEY_BINDING = "binding"
        private const val KEY_SNAPSHOT = "snapshot"
        private const val KEY_HINTS = "hints"
        private const val KEY_RECEIPTS = "receipts"
        private const val KEY_TRACKED = "tracked"
        private const val KEY_BLOCKED = "blocked"
        private const val KEY_NEEDS_SYNC = "needsSync"
    }
}

/**
 * The only native notification surface the worker uses. Copy is fixed to
 * [PushNeutralCopy]; the row model has no text field to leak, and the
 * notification is posted through the same N1 channel/revision/row contract as
 * the live Dart path (so the live row and a compensated row dedupe on the same
 * intent key).
 */
class AndroidPushNotifier(context: Context) : PushNotifier {
    private val app = context.applicationContext

    override fun show(row: PushRow): PushShowResult = MessageNotifications.showVerified(
        context = app,
        conversationId = row.conversationId,
        title = PushNeutralCopy.TITLE,
        body = PushNeutralCopy.BODY,
        unread = row.unread,
        channel = row.channel,
        intentKey = row.intentKey,
        revision = row.revision,
        accountId = row.accountId,
        messageId = row.messageId,
        seq = row.seq,
        silent = false,
    )

    override fun cancel(row: PushTrackedRow) {
        MessageNotifications.cancel(app, row.conversationId, row.channel)
    }
}

/**
 * Clears every local push artifact of the ending account: tracked native
 * rows, every message row, the binding/snapshot/pending hints/receipts/worker
 * state and the scheduled compensation work. Called by the bridge `clear`
 * method and by the platform `clearSession` path.
 */
object PushStateCleaner {
    fun clear(context: Context) {
        val app = context.applicationContext
        val stores = SharedPreferencesPushStores(app)
        val notifier = AndroidPushNotifier(app)
        for (row in stores.trackedRows()) notifier.cancel(row)
        stores.clear()
        MessageNotifications.cancelAll(app)
        PushRecoveryScheduler.sync(app, enabled = false)
    }
}
