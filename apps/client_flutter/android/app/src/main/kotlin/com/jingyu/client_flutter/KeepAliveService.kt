package com.jingyu.client_flutter

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.IBinder

/**
 * R3/N1 channel table: every product notification channel (普通/主动/通话/任务/常驻)
 * is created here and nowhere else. The wire names map 1:1 to the Dart
 * `NotificationChannel` enum so the intent model and the Android surface agree.
 */
object NotificationChannels {
    const val CONNECTION = "jingyu_connection"
    const val CALL = "jingyu_calls"
    const val MESSAGE = "jingyu_messages"
    const val PROACTIVE = "jingyu_proactive"
    const val TASK = "jingyu_tasks"

    /** Message-like channels that post one in-place row per conversation. */
    val MESSAGE_CHANNELS = listOf(MESSAGE, PROACTIVE, TASK)

    /** Android channel id for one notification-intent wire channel. */
    fun forWire(wire: String?): String? = when (wire) {
        "normal" -> MESSAGE
        "proactive" -> PROACTIVE
        "call" -> CALL
        "task" -> TASK
        "persistent" -> CONNECTION
        else -> null
    }

    fun label(channelId: String): String = when (channelId) {
        CONNECTION -> "连接保活"
        CALL -> "来电与未接来电"
        MESSAGE -> "新消息"
        PROACTIVE -> "AI 主动消息"
        TASK -> "Agent 任务"
        else -> "通知"
    }

    fun importance(channelId: String): Int = when (channelId) {
        CALL -> NotificationManager.IMPORTANCE_HIGH
        CONNECTION -> NotificationManager.IMPORTANCE_LOW
        else -> NotificationManager.IMPORTANCE_DEFAULT
    }

    /** Lock-screen visibility for channels whose content is private. */
    fun privateOnLockScreen(channelId: String): Boolean = channelId != CONNECTION

    fun create(context: Context) {
        if (Build.VERSION.SDK_INT < 26) return
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CONNECTION, label(CONNECTION), importance(CONNECTION)),
        )
        manager.createNotificationChannel(
            NotificationChannel(CALL, label(CALL), importance(CALL)),
        )
        // Message-like rows: one row per conversation and channel, updated in
        // place. PRIVATE keeps the masked body off the lock screen; the Dart
        // policy masks it further when the app lock is locked and "hide body" is on.
        for (channelId in MESSAGE_CHANNELS) {
            manager.createNotificationChannel(
                NotificationChannel(channelId, label(channelId), importance(channelId)).apply {
                    if (privateOnLockScreen(channelId)) {
                        lockscreenVisibility = Notification.VISIBILITY_PRIVATE
                    }
                },
            )
        }
    }
}

object ShellNotifications {
    const val CONNECTION_CHANNEL = NotificationChannels.CONNECTION
    const val CALL_CHANNEL = NotificationChannels.CALL
    const val MESSAGE_CHANNEL = NotificationChannels.MESSAGE
    const val PROACTIVE_CHANNEL = NotificationChannels.PROACTIVE
    const val TASK_CHANNEL = NotificationChannels.TASK

    fun allowed(context: Context): Boolean =
        (Build.VERSION.SDK_INT < 33 || context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) &&
            context.getSystemService(NotificationManager::class.java).areNotificationsEnabled()

    fun channels(context: Context) {
        NotificationChannels.create(context)
    }

    /**
     * Whether one product channel can still post. A user-disabled channel has
     * importance NONE; posting to it would be a silent no-op, so the bridge
     * reports a refusal instead of pretending it displayed.
     */
    fun channelAllowed(context: Context, channelId: String): Boolean {
        if (Build.VERSION.SDK_INT < 26) return true
        val channel = context.getSystemService(NotificationManager::class.java)
            .getNotificationChannel(channelId) ?: return true
        return channel.importance != NotificationManager.IMPORTANCE_NONE
    }

    fun builder(context: Context, channel: String): Notification.Builder {
        channels(context)
        return Notification.Builder(context, channel).setSmallIcon(android.R.drawable.sym_action_chat)
            .setContentIntent(PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
            .setVisibility(Notification.VISIBILITY_PRIVATE)
    }
}

/** Keeps the Flutter engine's WebSocket eligible to run while the app is backgrounded. */
class KeepAliveService : Service() {
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(1001, ShellNotifications.builder(this, ShellNotifications.CONNECTION_CHANNEL)
            .setContentTitle("鲸言鲸语连接中")
            .setContentText("保持消息连接；系统限制下可能漏接")
            .setOngoing(true).build())
        return START_NOT_STICKY
    }
    override fun onBind(intent: Intent?): IBinder? = null
}
