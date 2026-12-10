package com.jingyu.client_flutter

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Build

/**
 * Pure decisions behind one Android message notification. Kept free of service
 * and Flutter state so the JVM unit tests can pin the id, bounds and clamping
 * rules without an emulator.
 */
object MessageNotificationWire {
    const val MAX_CONVERSATION_ID = 512
    const val MAX_TITLE = 64
    const val MAX_BODY = 160

    fun isValidConversationId(value: String?): Boolean {
        if (value == null) return false
        if (value.trim().isEmpty() || value.length > MAX_CONVERSATION_ID) return false
        return value.none { it.code < 0x20 || it.code == 0x7F }
    }

    /** Stable, positive, per-conversation id: one row updates in place. */
    fun notificationId(conversationId: String): Int {
        val hashed = ("jingyu.message:" + conversationId).hashCode() and 0x7fffffff
        return if (hashed == 0) 1 else hashed
    }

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
 * One conversation -> one message notification row.
 *
 * S1 scope: only a live process can post these (the foreground service keeps
 * the process eligible, but the Dart engine still owns the socket). A
 * swipe-away/force-stop/reboot remains uncovered until a push architecture is
 * chosen; the connection notification keeps the truthful "可能漏接" copy.
 */
object MessageNotifications {
    const val CHANNEL_ID = "jingyu_messages"
    const val EXTRA_CONVERSATION_ID =
        "com.jingyu.client_flutter.MESSAGE_CONVERSATION_ID"
    const val ACTION_OPEN_CONVERSATION =
        "com.jingyu.client_flutter.OPEN_CONVERSATION"

    private const val GROUP_KEY = "jingyu_messages"
    private const val PREFS_NAME = "jingyu_message_notifications"
    private const val PREFS_KEY = "shownConversationIds"
    private const val MAX_TRACKED = 64

    fun show(
        context: Context,
        conversationId: String,
        title: String,
        body: String,
        unread: Int,
    ): Boolean {
        if (!MessageNotificationWire.isValidConversationId(conversationId)) return false
        if (!ShellNotifications.allowed(context)) return false
        val id = MessageNotificationWire.notificationId(conversationId)
        val intent = Intent(context, MainActivity::class.java).apply {
            action = ACTION_OPEN_CONVERSATION
            putExtra(EXTRA_CONVERSATION_ID, conversationId)
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pending = PendingIntent.getActivity(
            context,
            id,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        ShellNotifications.channels(context)
        val notification = Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.sym_action_chat)
            .setContentTitle(MessageNotificationWire.boundedText(title, MessageNotificationWire.MAX_TITLE))
            .setContentText(MessageNotificationWire.boundedText(body, MessageNotificationWire.MAX_BODY))
            .setStyle(
                Notification.BigTextStyle().bigText(
                    MessageNotificationWire.boundedText(body, MessageNotificationWire.MAX_BODY),
                ),
            )
            .setNumber(MessageNotificationWire.unreadCount(unread))
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setGroup(GROUP_KEY)
            .setAutoCancel(true)
            .setContentIntent(pending)
            .build()
        context.getSystemService(android.app.NotificationManager::class.java)
            .notify(id, notification)
        rememberShown(context, conversationId)
        return true
    }

    fun cancel(context: Context, conversationId: String) {
        if (!MessageNotificationWire.isValidConversationId(conversationId)) return
        context.getSystemService(android.app.NotificationManager::class.java)
            .cancel(MessageNotificationWire.notificationId(conversationId))
        forgetShown(context, conversationId)
    }

    /**
     * Cancels only message notifications we posted. A blanket cancelAll would
     * also remove the foreground-service and call rows.
     */
    fun cancelAll(context: Context) {
        val manager = context.getSystemService(android.app.NotificationManager::class.java)
        for (conversationId in prefs(context).getStringSet(PREFS_KEY, emptySet()).orEmpty()) {
            manager.cancel(MessageNotificationWire.notificationId(conversationId))
        }
        prefs(context).edit().remove(PREFS_KEY).apply()
    }

    /**
     * Read-only diagnostic for the device integration test: which conversations
     * currently have an active message row. Never includes bodies, titles or
     * ids outside this app's own message-notification store.
     */
    fun activeConversationIds(context: Context): List<String> {
        val manager = context.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT < 23) return emptyList()
        val activeIds = manager.activeNotifications.map { it.id }.toSet()
        return prefs(context).getStringSet(PREFS_KEY, emptySet()).orEmpty()
            .filter { MessageNotificationWire.notificationId(it) in activeIds }
            .sorted()
    }

    private fun rememberShown(context: Context, conversationId: String) {
        val current = prefs(context).getStringSet(PREFS_KEY, emptySet()).orEmpty()
        val next = LinkedHashSet(current)
        next.remove(conversationId)
        next.add(conversationId)
        while (next.size > MAX_TRACKED) {
            val first = next.iterator()
            first.next()
            first.remove()
        }
        prefs(context).edit().putStringSet(PREFS_KEY, next).apply()
    }

    private fun forgetShown(context: Context, conversationId: String) {
        val current = prefs(context).getStringSet(PREFS_KEY, emptySet()).orEmpty()
        if (!current.contains(conversationId)) return
        prefs(context).edit().putStringSet(PREFS_KEY, current - conversationId).apply()
    }

    private fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
}
