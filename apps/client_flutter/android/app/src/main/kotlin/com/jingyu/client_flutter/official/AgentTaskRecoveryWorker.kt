package com.jingyu.client_flutter.official

import android.content.Context
import androidx.work.BackoffPolicy
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit

/**
 * R3/G5 WorkManager compensation pass.
 *
 * The worker only reads durable truth: the G1 switch record, the last known
 * snapshot, the task-row bookkeeping and the on-device slot ledger. It never
 * touches [OfficialRuntimeHost]/[OfficialRuntimeCoordinator], never starts
 * [OfficialRuntimeService] and never proves a live RUNNING phase — it passes
 * `phase = null`, so the slot engine cannot hand anything to the execution
 * port. Closing DSH therefore never wakes it, and a background pass can only
 * expire/park slots and post neutral reminders.
 *
 * WorkManager itself survives reboot and Doze; after a force-stop Android does
 * not run the worker until the user opens the app again (documented platform
 * truth, not compensated here).
 */
class AgentTaskRecoveryWorker(
    context: Context,
    params: WorkerParameters,
) : Worker(context, params) {
    override fun doWork(): Result {
        val app = applicationContext
        return try {
            val snapshotStore = SharedPreferencesAgentRecoverySnapshotStore(app)
            val rowStore = SharedPreferencesAgentTaskRowStore(app)
            val slotStore = SharedPreferencesAgentLocalSlotStore(app)
            val record = SharedPreferencesOfficialRuntimeStore(app).read()
            val pass = AgentRecoveryPass(
                snapshotStore = snapshotStore,
                slotEngine = AgentLocalSlotEngine(slotStore),
                rowStore = rowStore,
                notifier = AndroidAgentTaskNotifier(app),
            )
            pass.run(
                record = record,
                phase = null,
                postNotices = true,
                dispatcher = UnavailableAgentLocalSlotDispatcher(),
            )
            Result.success()
        } catch (_: Throwable) {
            Result.retry()
        }
    }
}

/** Registers/cancels the unique periodic compensation work. */
object AgentTaskRecoveryScheduler {
    const val UNIQUE_NAME = "jingyu_agent_task_recovery"
    private const val INTERVAL_MINUTES = 15L

    fun sync(context: Context, enabled: Boolean) {
        val app = context.applicationContext
        val workManager = runCatching { WorkManager.getInstance(app) }.getOrNull() ?: return
        if (!enabled) {
            workManager.cancelUniqueWork(UNIQUE_NAME)
            return
        }
        val request = PeriodicWorkRequestBuilder<AgentTaskRecoveryWorker>(
            INTERVAL_MINUTES,
            TimeUnit.MINUTES,
        )
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
            .addTag(UNIQUE_NAME)
            .build()
        workManager.enqueueUniquePeriodicWork(
            UNIQUE_NAME,
            ExistingPeriodicWorkPolicy.UPDATE,
            request,
        )
    }

    /**
     * Registers the compensation work only when this device actually has G5
     * state (a last-known snapshot, a local slot or a tracked task row). A
     * device that never used the Agent runs no periodic work at all.
     */
    fun syncIfNeeded(context: Context) {
        val app = context.applicationContext
        val hasState = runCatching {
            SharedPreferencesAgentRecoverySnapshotStore(app).read() != null ||
                SharedPreferencesAgentLocalSlotStore(app).read().isNotEmpty() ||
                SharedPreferencesAgentTaskRowStore(app).trackedRowKeys().isNotEmpty()
        }.getOrDefault(false)
        sync(app, hasState)
    }
}
