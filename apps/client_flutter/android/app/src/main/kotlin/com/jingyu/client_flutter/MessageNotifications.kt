package com.jingyu.client_flutter

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Build
import com.jingyu.client_flutter.push.PushContract
import com.jingyu.client_flutter.push.PushShowResult

/**
 * Pure decisions behind one Android message notification. Kept free of service
 * and Flutter state so the JVM unit tests can pin the channels, row ids,
 * dedupe-key revisions, bounds and clamping rules without an emulator.
 *
 * R3/N1: one product channel (普通/主动/任务) plus a stable intent dedupe key
 * and its maximum revision. The Dart notification center owns ordering; the
 * native side refuses a replayed or lower revision even after a process
 * restart, and picks the Android channel + row id per product channel.
 */
object MessageNotificationWire {
    const val MAX_CONVERSATION_ID = 512
    const val MAX_TITLE = 64
    const val MAX_BODY = 160
    const val MAX_INTENT_KEY = 512
    const val MAX_REVISION_ENTRIES = 128

    const val NORMAL = "normal"
    const val PROACTIVE = "proactive"
    const val TASK = "task"
    val MESSAGE_WIRES = listOf(NORMAL, PROACTIVE, TASK)

    private const val REVISION_SEPARATOR = '|'

    fun isValidConversationId(value: String?): Boolean {
        if (value == null) return false
        if (value.trim().isEmpty() || value.length > MAX_CONVERSATION_ID) return false
        return value.none { it.code < 0x20 || it.code == 0x7F }
    }

    fun isValidChannel(value: String?): Boolean = value == null || value in MESSAGE_WIRES

    fun normalizedChannel(value: String?): String =
        if (value != null && value in MESSAGE_WIRES) value else NORMAL

    /** Android channel id for one message-channel wire name. */
    fun channelId(wire: String?): String =
        NotificationChannels.forWire(normalizedChannel(wire)) ?: NotificationChannels.MESSAGE

    /** Stable, positive, per-conversation id for the ordinary channel. */
    fun notificationId(conversationId: String): Int = notificationId(NORMAL, conversationId)

    /**
     * Stable, positive, per-(channel, conversation) id: one row updates in
     * place. The ordinary channel keeps the S1 hash so an upgrade never
     * strands an old row; proactive/task rows use their own channel prefix.
     */
    fun notificationId(channel: String, conversationId: String): Int {
        val normalized = normalizedChannel(channel)
        val prefix = if (normalized == NORMAL) "jingyu.message:" else "jingyu.$normalized:"
        val hashed = (prefix + conversationId).hashCode() and 0x7fffffff
        return if (hashed == 0) 1 else hashed
    }

    /** Tracked row entry; plain conversation ids remain legacy ordinary rows. */
    fun rowEntry(channel: String, conversationId: String): String =
        "${normalizedChannel(channel)}|$conversationId"

    fun parseRowEntry(entry: String): Pair<String, String>? {
        for (channel in MESSAGE_WIRES) {
            val prefix = "$channel|"
            if (entry.startsWith(prefix)) {
                val conversationId = entry.substring(prefix.length)
                return if (isValidConversationId(conversationId)) channel to conversationId else null
            }
        }
        // Legacy S1 entries are plain conversation ids. An entry that carries
        // the channel separator without a known message-wire prefix is never
        // guessed as a legacy row, so a prefixed row is never misread.
        if (entry.contains(REVISION_SEPARATOR)) return null
        return if (isValidConversationId(entry)) NORMAL to entry else null
    }

    fun isValidIntentKey(key: String?): Boolean {
        if (key == null) return true
        if (key.length > MAX_INTENT_KEY) return false
        return key.none { it.code < 0x20 || it.code == 0x7F }
    }

    fun revisionEntry(intentKey: String, revision: Int): String =
        "$intentKey$REVISION_SEPARATOR$revision"

    fun parseRevisionEntry(entry: String): Pair<String, Int>? {
        val index = entry.lastIndexOf(REVISION_SEPARATOR)
        if (index <= 0) return null
        val key = entry.substring(0, index)
        val revision = entry.substring(index + 1).toIntOrNull() ?: return null
        if (!isValidIntentKey(key) || revision < 0) return null
        return key to revision
    }

    /** A key/revision pair is admitted only when it is new or strictly newer. */
    fun shouldAdmitRevision(seen: Int?, revision: Int): Boolean =
        revision >= 0 && (seen == null || revision > seen)

    /** Collapses whitespace, bounds the length and substitutes a neutral label. */
    fun boundedText(raw: String?, maxLength: Int): String {
        val collapsed = raw?.replace(Regex("\\s+"), " ")?.trim().orEmpty()
        if (collapsed.isEmpty()) return "新消息"
        if (collapsed.length <= maxLength) return collapsed
        if (maxLength <= 1) return "\u2026"
        return collapsed.substring(0, maxLength - 1) + "\u2026"
    }

    fun unreadCount(value: Int): Int = value.coerceIn(1, 9999)
}

/**
 * One conversation -> one message notification row per product channel.
 *
 * S1 scope: only a live process can post these (the foreground service keeps
 * the process eligible, but the Dart engine still owns the socket). A
 * swipe-away/force-stop/reboot remains uncovered until a push architecture is
 * chosen; the connection notification keeps the truthful "可能漏接" copy.
 * R3/N1 adds the proactive and task channels on the same row/ids contract and
 * persists the maximum accepted revision per intent key.
 */
object MessageNotifications {
    const val CHANNEL_ID = NotificationChannels.MESSAGE
    const val EXTRA_CONVERSATION_ID =
        "com.jingyu.client_flutter.MESSAGE_CONVERSATION_ID"
    const val EXTRA_CHANNEL =
        "com.jingyu.client_flutter.MESSAGE_CHANNEL"
    const val EXTRA_ACCOUNT_ID =
        "com.jingyu.client_flutter.MESSAGE_ACCOUNT_ID"
    const val EXTRA_MESSAGE_ID =
        "com.jingyu.client_flutter.MESSAGE_MESSAGE_ID"
    const val EXTRA_SEQ =
        "com.jingyu.client_flutter.MESSAGE_SEQ"
    const val ACTION_OPEN_CONVERSATION =
        "com.jingyu.client_flutter.OPEN_CONVERSATION"

    private const val GROUP_PREFIX = "jingyu_"
    private const val PREFS_NAME = "jingyu_message_notifications"
    private const val PREFS_KEY = "shownRows"
    private const val PREFS_LEGACY_KEY = "shownConversationIds"
    private const val PREFS_REVISIONS_KEY = "intentRevisions"
    private const val MAX_TRACKED = 64

    fun groupKey(wire: String?): String {
        val normalized = MessageNotificationWire.normalizedChannel(wire)
        return if (normalized == MessageNotificationWire.NORMAL) {
            "jingyu_messages"
        } else {
            "${GROUP_PREFIX}messages_$normalized"
        }
    }

    /**
     * S1-compatible boolean entry. Kept for older callers and existing tests:
     * true when the row was posted (or handed to the notification manager and
     * the active-row lookup could not be completed), false for invalid,
     * denied, disabled-channel or duplicate-revision refusals.
     */
    fun show(
        context: Context,
        conversationId: String,
        title: String,
        body: String,
        unread: Int,
        channel: String = MessageNotificationWire.NORMAL,
        intentKey: String = "",
        revision: Int = 0,
        accountId: String = "",
        messageId: String = "",
        seq: Int = 0,
        silent: Boolean = false,
    ): Boolean {
        val status = showVerified(
            context,
            conversationId,
            title,
            body,
            unread,
            channel,
            intentKey,
            revision,
            accountId,
            messageId,
            seq,
            silent,
        )
        return status == PushShowResult.POSTED || status == PushShowResult.SUBMITTED
    }

    /**
     * R3/N2 verified post: reports why a row was or was not displayed.
     *
     * Only `POSTED` is display evidence and only `POSTED` may become a
     * `displayed` receipt. After `notify`, the row must be found in
     * [NotificationManager.getActiveNotifications] to count as `POSTED`; a
     * lookup miss is the conservative `SUBMITTED` (not displayed evidence, but
     * still recorded in the N1 revision table so a duplicate alert is never
     * sent for the same revision). `DENIED` / `CHANNEL_DISABLED` / `INVALID` /
     * `DUPLICATE` return before posting.
     */
    fun showVerified(
        context: Context,
        conversationId: String,
        title: String,
        body: String,
        unread: Int,
        channel: String = MessageNotificationWire.NORMAL,
        intentKey: String = "",
        revision: Int = 0,
        accountId: String = "",
        messageId: String = "",
        seq: Int = 0,
        silent: Boolean = false,
    ): PushShowResult {
        val valid = MessageNotificationWire.isValidConversationId(conversationId) &&
            MessageNotificationWire.isValidChannel(channel) &&
            MessageNotificationWire.isValidIntentKey(intentKey) &&
            revision >= 0
        val wire = MessageNotificationWire.normalizedChannel(channel)
        val channelId = MessageNotificationWire.channelId(wire)
        // Ensure the product channel table exists before asking whether a
        // channel is allowed (a missing channel is allowed and then created).
        ShellNotifications.channels(context)
        val preferences = prefs(context)
        val seen = if (valid && intentKey.isNotEmpty()) {
            readRevisions(preferences)[intentKey]
        } else {
            null
        }
        val gate = PushContract.gateOutcome(
            valid = valid,
            permissionAllowed = ShellNotifications.allowed(context),
            channelAllowed = ShellNotifications.channelAllowed(context, channelId),
            seenRevision = seen,
            revision = revision,
        )
        if (gate != null) return gate
        val id = MessageNotificationWire.notificationId(wire, conversationId)
        val intent = Intent(context, MainActivity::class.java).apply {
            action = ACTION_OPEN_CONVERSATION
            putExtra(EXTRA_CONVERSATION_ID, conversationId)
            putExtra(EXTRA_CHANNEL, wire)
            putExtra(EXTRA_ACCOUNT_ID, accountId)
            putExtra(EXTRA_MESSAGE_ID, messageId)
            putExtra(EXTRA_SEQ, seq)
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pending = PendingIntent.getActivity(
            context,
            id,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val safeBody = MessageNotificationWire.boundedText(body, MessageNotificationWire.MAX_BODY)
        val builder = Notification.Builder(context, channelId)
            .setSmallIcon(android.R.drawable.sym_action_chat)
            .setContentTitle(MessageNotificationWire.boundedText(title, MessageNotificationWire.MAX_TITLE))
            .setContentText(safeBody)
            .setStyle(Notification.BigTextStyle().bigText(safeBody))
            .setNumber(MessageNotificationWire.unreadCount(unread))
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setGroup(groupKey(wire))
            .setAutoCancel(true)
            .setContentIntent(pending)
        if (silent) builder.setOnlyAlertOnce(true)
        val manager = context.getSystemService(NotificationManager::class.java)
        try {
            manager.notify(id, builder.build())
        } catch (_: Throwable) {
            // Nothing was handed over; do not consume the revision.
            return PushShowResult.FAILED
        }
        // Conservative evidence: only an active row with our id proves the
        // system actually holds the notification. A miss stays SUBMITTED.
        val active = runCatching {
            manager.activeNotifications.any { it.id == id }
        }.getOrDefault(false)
        // The revision is remembered for POSTED and SUBMITTED alike: a lookup
        // miss must never cause a second alert for the same revision. Only
        // POSTED becomes a displayed receipt.
        if (intentKey.isNotEmpty()) rememberRevision(preferences, intentKey, revision)
        rememberShown(preferences, wire, conversationId)
        return PushContract.verifiedOutcome(active)
    }

    /** Cancels the rows of [conversationId]; null channel clears every channel. */
    fun cancel(context: Context, conversationId: String, channel: String? = null) {
        if (!MessageNotificationWire.isValidConversationId(conversationId)) return
        if (channel != null && !MessageNotificationWire.isValidChannel(channel)) return
        val manager = context.getSystemService(NotificationManager::class.java)
        val wires = if (channel == null) {
            MessageNotificationWire.MESSAGE_WIRES
        } else {
            listOf(MessageNotificationWire.normalizedChannel(channel))
        }
        val preferences = prefs(context)
        val shown = readShown(preferences)
        for (wire in wires) {
            manager.cancel(MessageNotificationWire.notificationId(wire, conversationId))
            shown.remove(MessageNotificationWire.rowEntry(wire, conversationId))
        }
        val legacy = LinkedHashSet(preferences.getStringSet(PREFS_LEGACY_KEY, emptySet()).orEmpty())
        if (wires.contains(MessageNotificationWire.NORMAL)) legacy.remove(conversationId)
        preferences.edit()
            .putStringSet(PREFS_KEY, shown)
            .putStringSet(PREFS_LEGACY_KEY, legacy)
            .apply()
    }

    /**
     * Cancels only message notifications we posted. A blanket cancelAll would
     * also remove the foreground-service and call rows.
     */
    fun cancelAll(context: Context) {
        val manager = context.getSystemService(android.app.NotificationManager::class.java)
        val preferences = prefs(context)
        val shown = readShown(preferences)
        for (entry in shown) {
            val parsed = MessageNotificationWire.parseRowEntry(entry) ?: continue
            manager.cancel(MessageNotificationWire.notificationId(parsed.first, parsed.second))
        }
        // Legacy S1 entries (plain conversation ids) and duplicates are
        // covered by the same parsed ids; clear all tracking state after.
        preferences.edit()
            .remove(PREFS_KEY)
            .remove(PREFS_LEGACY_KEY)
            .remove(PREFS_REVISIONS_KEY)
            .apply()
    }

    /**
     * Read-only diagnostic for the device integration test: which conversations
     * currently have an active message row (any product channel). Never
     * includes bodies, titles or ids outside this app's own store.
     */
    fun activeConversationIds(context: Context): List<String> {
        val manager = context.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT < 23) return emptyList()
        val activeIds = manager.activeNotifications.map { it.id }.toSet()
        val conversations = sortedSetOf<String>()
        for (entry in readShown(prefs(context))) {
            val parsed = MessageNotificationWire.parseRowEntry(entry) ?: continue
            if (MessageNotificationWire.notificationId(parsed.first, parsed.second) in activeIds) {
                conversations.add(parsed.second)
            }
        }
        return conversations.toList()
    }

    private fun readShown(preferences: SharedPreferences): LinkedHashSet<String> {
        val next = LinkedHashSet<String>()
        next.addAll(preferences.getStringSet(PREFS_KEY, emptySet()).orEmpty())
        for (legacy in preferences.getStringSet(PREFS_LEGACY_KEY, emptySet()).orEmpty()) {
            val parsed = MessageNotificationWire.parseRowEntry(legacy) ?: continue
            next.add(MessageNotificationWire.rowEntry(parsed.first, parsed.second))
        }
        return next
    }

    private fun readRevisions(preferences: SharedPreferences): Map<String, Int> {
        val revisions = mutableMapOf<String, Int>()
        for (entry in preferences.getStringSet(PREFS_REVISIONS_KEY, emptySet()).orEmpty()) {
            val parsed = MessageNotificationWire.parseRevisionEntry(entry) ?: continue
            val previous = revisions[parsed.first]
            if (previous == null || parsed.second > previous) {
                revisions[parsed.first] = parsed.second
            }
        }
        return revisions
    }

    private fun rememberRevision(
        preferences: SharedPreferences,
        intentKey: String,
        revision: Int,
    ) {
        val current = readRevisions(preferences).toMutableMap()
        current[intentKey] = revision
        val entries = current.entries
            .sortedBy { it.value }
            .takeLast(MessageNotificationWire.MAX_REVISION_ENTRIES)
            .map { MessageNotificationWire.revisionEntry(it.key, it.value) }
        preferences.edit().putStringSet(PREFS_REVISIONS_KEY, entries.toSet()).apply()
    }

    private fun rememberShown(
        preferences: SharedPreferences,
        wire: String,
        conversationId: String,
    ) {
        val current = readShown(preferences)
        current.remove(MessageNotificationWire.rowEntry(wire, conversationId))
        if (wire == MessageNotificationWire.NORMAL) current.remove(conversationId)
        current.add(MessageNotificationWire.rowEntry(wire, conversationId))
        val next = current.toList().takeLast(MAX_TRACKED).toSet()
        preferences.edit()
            .putStringSet(PREFS_KEY, next)
            .remove(PREFS_LEGACY_KEY)
            .apply()
    }

    private fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
}
