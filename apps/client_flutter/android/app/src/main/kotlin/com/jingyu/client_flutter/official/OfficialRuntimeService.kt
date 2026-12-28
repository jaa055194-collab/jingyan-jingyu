package com.jingyu.client_flutter.official

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import com.jingyu.client_flutter.MainActivity

/**
 * Foreground notification/action shell for the official runtime.
 *
 * Mirrors the DshService split that G1 must preserve:
 * - the ongoing notification shows installing / starting / running / stopping
 *   and has its own "关闭" action that closes the engine through the coordinator
 *   (persist off -> block admission -> stop -> verify exit);
 * - [OfficialRuntimeActions.ACTION_STOP_PHONE_TASK] (DshService "停止操作")
 *   stops exactly one phone task and never the engine.
 *
 * The service never auto-restarts (START_NOT_STICKY): after force-stop or process
 * reclaim the coordinator rebuilds the truth from persisted intent + real native
 * state, so a closed Agent cannot be revived by service recreation.
 */
class OfficialRuntimeService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val host = OfficialRuntimeHost.get(applicationContext)
        val command = OfficialRuntimeActions.parse(intent?.action, readTaskId(intent))
        val foregroundStart = intent?.getBooleanExtra(EXTRA_LAUNCH_GATE_START, false) == true
        val initialStatus = host.coordinator.status()
        // `sync` starts this service with startForegroundService(). Android
        // requires startForeground() for that launch even when a fast install
        // or start failure changed the status to OFF/FAILED before this command
        // ran. Other commands are normal service starts and keep the historical
        // active-only foreground guard.
        if (foregroundStart || isActive(initialStatus)) {
            try {
                startForegroundCompat(initialStatus)
            } finally {
                // Release the queued-start slot even if entering the foreground
                // throws, so a later inactive status is never suppressed.
                if (foregroundStart) launchGate.recordCommandStarted()
            }
        }
        // The coordinator runs on another thread. Re-read after releasing the
        // gate: an OFF/FAILED status emitted while this command was pending was
        // deliberately not allowed to stopService, so this command owns it.
        val currentStatus = host.coordinator.status()
        return when (command) {
            OfficialRuntimeActions.Command.Sync -> {
                if (!isActive(currentStatus)) stopSelf(startId)
                START_NOT_STICKY
            }
            OfficialRuntimeActions.Command.StopEngine -> {
                val account = currentStatus.account?.takeIf { it.isNotBlank() }
                if (account != null) {
                    host.coordinator.setEnabled(false, account)
                } else {
                    stopSelf(startId)
                }
                START_NOT_STICKY
            }
            is OfficialRuntimeActions.Command.StopPhoneTask -> {
                // Stops only this phone task; the engine, notification and
                // generation stay untouched. Sync updates the foreground state.
                host.coordinator.stopPhoneTask(command.taskId)
                START_NOT_STICKY
            }
            OfficialRuntimeActions.Command.Invalid -> {
                stopSelf(startId)
                START_NOT_STICKY
            }
        }
    }

    private fun readTaskId(intent: Intent?): Long? {
        if (intent == null || !intent.hasExtra(OfficialRuntimeActions.EXTRA_TASK_ID)) return null
        val id = intent.getLongExtra(OfficialRuntimeActions.EXTRA_TASK_ID, -1L)
        return if (id >= 0L) id else null
    }

    // API 29-33 has no specialUse type; NONE keeps the typed 3-arg overload valid there.
    @Suppress("DEPRECATION")
    private fun startForegroundCompat(status: OfficialRuntimeStatus) {
        val notification = buildNotification(this, status)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_NONE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    companion object {
        const val CHANNEL_ID = "jingyu_official_agent"
        private const val NOTIFICATION_ID = 3100
        private const val EXTRA_LAUNCH_GATE_START =
            "com.jingyu.client_flutter.official.LAUNCH_GATE_START"
        private val launchGate = OfficialForegroundServiceLaunchGate()

        fun isActive(status: OfficialRuntimeStatus): Boolean =
            status.phase == OfficialPhase.INSTALLING ||
                status.phase == OfficialPhase.STARTING ||
                status.phase == OfficialPhase.RUNNING ||
                status.phase == OfficialPhase.STOPPING

        /** Starts/updates or removes the foreground notification from a status transition. */
        fun sync(context: Context, status: OfficialRuntimeStatus) {
            val intent = Intent(context, OfficialRuntimeService::class.java)
                .setAction(OfficialRuntimeActions.ACTION_SYNC)
                .putExtra(EXTRA_LAUNCH_GATE_START, true)
            if (isActive(status)) {
                launchGate.recordStartRequest()
                val started = runCatching { context.startForegroundService(intent) }
                if (started.isFailure) launchGate.recordStartFailure()
            } else if (launchGate.shouldStopWhenInactive()) {
                // A queued startForegroundService must still receive
                // onStartCommand and enter the foreground before it may stop.
                runCatching { context.stopService(intent) }
            }
        }

        private fun ensureChannel(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            if (manager.getNotificationChannel(CHANNEL_ID) != null) return
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Agent 运行状态", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "官方 Agent 运行时安装、运行与停止状态"
                    setShowBadge(false)
                },
            )
        }

        private fun buildNotification(context: Context, status: OfficialRuntimeStatus): Notification {
            ensureChannel(context)
            val text = when (status.phase) {
                OfficialPhase.INSTALLING -> "正在安装运行环境…"
                OfficialPhase.STARTING -> "正在启动 Agent…"
                OfficialPhase.RUNNING -> "Agent 运行中"
                OfficialPhase.STOPPING -> if (status.stopTimedOut) "仍在停止 Agent…" else "正在停止 Agent…"
                else -> "Agent 已停止"
            }
            val open = PendingIntent.getActivity(
                context,
                0,
                Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val stop = PendingIntent.getService(
                context,
                1,
                Intent(context, OfficialRuntimeService::class.java)
                    .setAction(OfficialRuntimeActions.ACTION_STOP_ENGINE),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            return Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.sym_action_chat)
                .setContentTitle("鲸言 Agent")
                .setContentText(text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setContentIntent(open)
                .addAction(Notification.Action.Builder(null, "关闭", stop).build())
                .build()
        }
    }
}
