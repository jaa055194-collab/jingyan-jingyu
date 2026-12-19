package com.jingyu.client_flutter.official

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import com.jingyu.client_flutter.MainActivity
import com.jingyu.client_flutter.NotificationChannels
import com.jingyu.client_flutter.ShellNotifications
import org.json.JSONArray
import org.json.JSONObject

/**
 * Android adapters for R3/G5 task rows.
 *
 * The task channel is the N1 `jingyu_tasks` channel; every task row is keyed by
 * its N1 row key (`task:run:<runId>` / `task:schedule:<scheduleId>`) so a click
 * recalls the same business object. Rows never start DSH: a tap only opens the
 * app and Dart decides what to do (and never enables the runtime by itself).
 */
object AgentTaskNotifications {
    const val CHANNEL_WIRE = "task"
    const val ACTION_OPEN_TASK = "com.jingyu.client_flutter.OPEN_AGENT_TASK"
    const val ACTION_DISMISS_TASK = "com.jingyu.client_flutter.DISMISS_AGENT_TASK"
    const val EXTRA_ROW_KEY = "com.jingyu.client_flutter.TASK_ROW_KEY"
    const val EXTRA_INTENT_KEY = "com.jingyu.client_flutter.TASK_INTENT_KEY"
    const val EXTRA_REVISION = "com.jingyu.client_flutter.TASK_REVISION"
    const val EXTRA_TARGET_KIND = "com.jingyu.client_flutter.TASK_TARGET_KIND"
    const val EXTRA_RUN_ID = "com.jingyu.client_flutter.TASK_RUN_ID"
    const val EXTRA_SCHEDULE_ID = "com.jingyu.client_flutter.TASK_SCHEDULE_ID"
    const val EXTRA_SESSION_ID = "com.jingyu.client_flutter.TASK_SESSION_ID"
    const val EXTRA_ACCOUNT_ID = "com.jingyu.client_flutter.TASK_ACCOUNT_ID"

    const val TARGET_RUN = "task_run"
    const val TARGET_SCHEDULE = "task_schedule"

    private const val PREFIX = "jingyu.task:"

    /** Stable positive notification id per N1 row key (one row updates in place). */
    fun notificationId(rowKey: String): Int {
        val hashed = (PREFIX + rowKey).hashCode() and 0x7fffffff
        return if (hashed == 0) 1 else hashed
    }

    fun isRowActive(context: Context, rowKey: String): Boolean {
        if (Build.VERSION.SDK_INT < 23) return false
        val manager = context.getSystemService(NotificationManager::class.java) ?: return false
        return manager.activeNotifications.any { it.id == notificationId(rowKey) }
    }
}

/** Durable last-known snapshot used by the WorkManager compensation pass. */
class SharedPreferencesAgentRecoverySnapshotStore(context: Context) : AgentRecoverySnapshotStore {
    private val prefs = context.applicationContext
        .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    override fun read(): AgentRecoverySnapshot? {
        val raw = prefs.getString(KEY_SNAPSHOT, null) ?: return null
        return runCatching {
            val json = JSONObject(raw)
            val approvalsJson = json.optJSONArray("approvals") ?: JSONArray()
            val approvals = buildList {
                for (i in 0 until approvalsJson.length()) {
                    val row = approvalsJson.optJSONObject(i) ?: continue
                    val runId = row.optString("runId")
                    if (runId.isBlank()) continue
                    add(
                        AgentApprovalRef(
                            runId = runId,
                            sessionId = row.optString("sessionId").takeIf { it.isNotBlank() },
                            revision = row.optInt("revision", 0),
                        ),
                    )
                }
            }
            val resumeJson = json.optJSONObject("resume")
            val resume = resumeJson?.let {
                AgentResumeRef(
                    sessionId = it.optString("sessionId").takeIf { v -> v.isNotBlank() },
                    slotId = it.optString("slotId").takeIf { v -> v.isNotBlank() },
                    revision = it.optInt("revision", 0),
                )
            }
            AgentRecoverySnapshot(
                accountId = json.optString("accountId").takeIf { it.isNotBlank() },
                sessionAccountId = json.optString("sessionAccountId").takeIf { it.isNotBlank() },
                phase = runCatching {
                    OfficialPhase.valueOf(json.optString("phase").uppercase())
                }.getOrDefault(OfficialPhase.OFF),
                runningTasks = json.optInt("runningTasks", 0),
                pendingApprovals = json.optInt("pendingApprovals", 0),
                queuedTasks = json.optInt("queuedTasks", 0),
                agentNotificationsEnabled = json.optBoolean("agentNotificationsEnabled", true),
                approvals = approvals,
                resume = resume,
            )
        }.getOrNull()
    }

    override fun write(snapshot: AgentRecoverySnapshot?) {
        if (snapshot == null) {
            prefs.edit().remove(KEY_SNAPSHOT).apply()
            return
        }
        val json = JSONObject()
            .put("accountId", snapshot.accountId ?: "")
            .put("sessionAccountId", snapshot.sessionAccountId ?: "")
            .put("phase", snapshot.phase.name.lowercase())
            .put("runningTasks", snapshot.runningTasks)
            .put("pendingApprovals", snapshot.pendingApprovals)
            .put("queuedTasks", snapshot.queuedTasks)
            .put("agentNotificationsEnabled", snapshot.agentNotificationsEnabled)
        val approvals = JSONArray()
        for (approval in snapshot.approvals) {
            approvals.put(
                JSONObject()
                    .put("runId", approval.runId)
                    .put("sessionId", approval.sessionId ?: "")
                    .put("revision", approval.revision),
            )
        }
        json.put("approvals", approvals)
        snapshot.resume?.let { resume ->
            json.put(
                "resume",
                JSONObject()
                    .put("sessionId", resume.sessionId ?: "")
                    .put("slotId", resume.slotId ?: "")
                    .put("revision", resume.revision),
            )
        }
        // commit(): the worker must see the snapshot that matches the switch record.
        prefs.edit().putString(KEY_SNAPSHOT, json.toString()).commit()
    }

    private companion object {
        const val PREFS_NAME = "jingyu_agent_task_recovery"
        const val KEY_SNAPSHOT = "snapshot"
    }
}

/** Durable task-row bookkeeping (tracked / active / dismissed revision). */
class SharedPreferencesAgentTaskRowStore(context: Context) : AgentTaskRowStore {
    private val app = context.applicationContext
    private val prefs = app.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    override fun trackedRowKeys(): Set<String> =
        prefs.getStringSet(KEY_TRACKED, emptySet()).orEmpty().toSet()

    /** Stored active rows, verified against the real notification manager. */
    override fun activeRowKeys(): Set<String> =
        prefs.getStringSet(KEY_ACTIVE, emptySet()).orEmpty()
            .filter { AgentTaskNotifications.isRowActive(app, it) }
            .toSet()

    override fun dismissedRevision(rowKey: String): Int? =
        readDismissed()[rowKey]

    override fun markActive(notice: AgentTaskNotice) {
        val tracked = trackedRowKeys().toMutableSet().apply { add(notice.rowKey) }
        val active = activeRowKeys().toMutableSet().apply { add(notice.rowKey) }
        val dismissed = readDismissed().toMutableMap().apply { remove(notice.rowKey) }
        prefs.edit()
            .putStringSet(KEY_TRACKED, tracked)
            .putStringSet(KEY_ACTIVE, active)
            .putStringSet(KEY_DISMISSED, dismissed.map { "${it.key}|${it.value}" }.toSet())
            .apply()
    }

    override fun markCancelled(rowKey: String) {
        val tracked = trackedRowKeys().toMutableSet().apply { remove(rowKey) }
        val active = activeRowKeys().toMutableSet().apply { remove(rowKey) }
        prefs.edit()
            .putStringSet(KEY_TRACKED, tracked)
            .putStringSet(KEY_ACTIVE, active)
            .apply()
    }

    override fun markDismissed(rowKey: String, revision: Int, intentKey: String) {
        val active = activeRowKeys().toMutableSet().apply { remove(rowKey) }
        val dismissed = readDismissed().toMutableMap()
        val previous = dismissed[rowKey]
        if (previous == null || revision > previous) dismissed[rowKey] = revision
        prefs.edit()
            .putStringSet(KEY_ACTIVE, active)
            .putStringSet(KEY_DISMISSED, dismissed.map { "${it.key}|${it.value}" }.toSet())
            .apply()
    }

    private fun readDismissed(): Map<String, Int> {
        val result = mutableMapOf<String, Int>()
        for (entry in prefs.getStringSet(KEY_DISMISSED, emptySet()).orEmpty()) {
            val index = entry.lastIndexOf('|')
            if (index <= 0) continue
            val revision = entry.substring(index + 1).toIntOrNull() ?: continue
            result[entry.substring(0, index)] = revision
        }
        return result
    }

    private companion object {
        const val PREFS_NAME = "jingyu_agent_task_rows"
        const val KEY_TRACKED = "tracked"
        const val KEY_ACTIVE = "active"
        const val KEY_DISMISSED = "dismissed"
    }
}

/** Posts and cancels N1 task-channel task rows (one row per N1 row key). */
class AndroidAgentTaskNotifier(context: Context) : AgentTaskNotifier {
    private val app = context.applicationContext

    override fun show(notice: AgentTaskNotice): Boolean {
        if (!ShellNotifications.allowed(app)) return false
        ShellNotifications.channels(app)
        val channelId = NotificationChannels.TASK
        if (!ShellNotifications.channelAllowed(app, channelId)) return false
        val id = AgentTaskNotifications.notificationId(notice.rowKey)
        val targetKind = if (notice.runId != null) {
            AgentTaskNotifications.TARGET_RUN
        } else {
            AgentTaskNotifications.TARGET_SCHEDULE
        }
        val open = Intent(app, MainActivity::class.java).apply {
            action = AgentTaskNotifications.ACTION_OPEN_TASK
            putExtra(AgentTaskNotifications.EXTRA_ROW_KEY, notice.rowKey)
            putExtra(AgentTaskNotifications.EXTRA_INTENT_KEY, notice.intentKey)
            putExtra(AgentTaskNotifications.EXTRA_REVISION, notice.revision)
            putExtra(AgentTaskNotifications.EXTRA_TARGET_KIND, targetKind)
            putExtra(AgentTaskNotifications.EXTRA_RUN_ID, notice.runId ?: "")
            putExtra(AgentTaskNotifications.EXTRA_SCHEDULE_ID, notice.scheduleId ?: "")
            putExtra(AgentTaskNotifications.EXTRA_SESSION_ID, notice.sessionId ?: "")
            putExtra(AgentTaskNotifications.EXTRA_ACCOUNT_ID, notice.accountId)
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentIntent = PendingIntent.getActivity(
            app,
            id,
            open,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val dismiss = Intent(app, AgentTaskDismissReceiver::class.java).apply {
            action = AgentTaskNotifications.ACTION_DISMISS_TASK
            putExtra(AgentTaskNotifications.EXTRA_ROW_KEY, notice.rowKey)
            putExtra(AgentTaskNotifications.EXTRA_INTENT_KEY, notice.intentKey)
            putExtra(AgentTaskNotifications.EXTRA_REVISION, notice.revision)
        }
        val deleteIntent = PendingIntent.getBroadcast(
            app,
            id,
            dismiss,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val title = bounded(notice.title, MAX_TITLE)
        val body = bounded(notice.body, MAX_BODY)
        val builder = Notification.Builder(app, channelId)
            .setSmallIcon(android.R.drawable.sym_action_chat)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setCategory(Notification.CATEGORY_STATUS)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setAutoCancel(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(contentIntent)
            .setDeleteIntent(deleteIntent)
        app.getSystemService(NotificationManager::class.java).notify(id, builder.build())
        return true
    }

    override fun cancel(rowKey: String) {
        app.getSystemService(NotificationManager::class.java)
            .cancel(AgentTaskNotifications.notificationId(rowKey))
    }

    private fun bounded(raw: String, max: Int): String {
        val collapsed = raw.replace(Regex("\\s+"), " ").trim()
        if (collapsed.isEmpty()) return "Agent 任务"
        if (collapsed.length <= max) return collapsed
        return collapsed.substring(0, max - 1) + "\u2026"
    }

    private companion object {
        const val MAX_TITLE = 64
        const val MAX_BODY = 160
    }
}

/**
 * Records a user-dismissed task row so the compensation worker does not re-post
 * the same revision. Swiping a row or clearing notifications fires the row's
 * delete intent; a strictly newer revision notifies again.
 */
class AgentTaskDismissReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent == null) return
        if (intent.action != AgentTaskNotifications.ACTION_DISMISS_TASK) return
        val rowKey = intent.getStringExtra(AgentTaskNotifications.EXTRA_ROW_KEY).orEmpty()
        if (rowKey.isEmpty() || rowKey.length > 256) return
        val intentKey = intent.getStringExtra(AgentTaskNotifications.EXTRA_INTENT_KEY).orEmpty()
        val revision = intent.getIntExtra(AgentTaskNotifications.EXTRA_REVISION, 0).coerceAtLeast(0)
        runCatching {
            SharedPreferencesAgentTaskRowStore(context).markDismissed(rowKey, revision, intentKey)
        }
    }
}
