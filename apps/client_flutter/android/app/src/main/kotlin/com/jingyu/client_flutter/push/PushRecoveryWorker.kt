package com.jingyu.client_flutter.push

import android.content.Context
import androidx.work.BackoffPolicy
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit

/**
 * R3/N2 WorkManager compensation worker.
 *
 * Pure native: it never starts Flutter/Dart, never opens the network and has
 * no sync credential. It only reads the durable local binding/snapshot/hints
 * published by Dart and:
 *  - cleans stale account/generation state and rows that were read, recalled
 *    or expired (rows missing from the latest snapshot);
 *  - posts a neutral local notification (`鲸言鲸语` / `新消息`) for each
 *    eligible N1-adjudicated row not already displayed (the native revision
 *    table makes repeated passes no-ops);
 *  - queues `displayed` receipts for rows it actually posted and verification
 *    proved active, for the next Dart session to upload;
 *  - persists the `needsSync` flag.
 *
 * Platform limits (documented, not hidden): a force-stopped app runs no worker
 * until the user opens the app again; without a real vendor push channel no
 * new remote message can arrive while Dart is stopped, so new messages are
 * recovered by the next effective sync (worker never fetches). WorkManager
 * survives reboot and Doze scheduling, but exact timing is at the OS's
 * discretion.
 */
class PushRecoveryWorker(
    context: Context,
    params: WorkerParameters,
) : Worker(context, params) {
    override fun doWork(): Result {
        val app = applicationContext
        return try {
            val stores = SharedPreferencesPushStores(app)
            PushRecoveryPass(
                bindingStore = stores,
                snapshotStore = stores,
                hintStore = stores,
                receiptStore = stores,
                runtimeStore = stores,
                notifier = AndroidPushNotifier(app),
            ).run()
            // Re-evaluate the schedule: if nothing is compensable any more
            // (rows expired/blocked/read, binding gone) the unique periodic work
            // is cancelled; otherwise UPDATE keeps the same work.
            PushRecoveryScheduler.syncIfNeeded(app)
            Result.success()
        } catch (_: Throwable) {
            Result.retry()
        }
    }
}

/** Registers/cancels the unique periodic compensation work. */
object PushRecoveryScheduler {
    const val UNIQUE_NAME = "jingyu_push_recovery"
    private const val INTERVAL_MINUTES = 15L

    fun sync(context: Context, enabled: Boolean) {
        val app = context.applicationContext
        val workManager = runCatching { WorkManager.getInstance(app) }.getOrNull() ?: return
        if (!enabled) {
            workManager.cancelUniqueWork(UNIQUE_NAME)
            return
        }
        val request = PeriodicWorkRequestBuilder<PushRecoveryWorker>(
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
     * Compensable state = a snapshot with at least one row that is compatible
     * with the current binding (active binding of the same account and
     * generation) or, when the vendor channel is unavailable, a generation-0
     * snapshot. No snapshot / empty rows / stale generation → no work at all.
     */
    fun hasCompensableState(context: Context): Boolean = runCatching {
        val stores = SharedPreferencesPushStores(context.applicationContext)
        val binding = stores.readBinding()
        val snapshot = stores.readSnapshot() ?: return false
        if (snapshot.rows.isEmpty() || snapshot.accountId.isBlank()) return false
        when {
            binding == null -> snapshot.generation == 0
            binding.active ->
                binding.accountId == snapshot.accountId && binding.generation == snapshot.generation
            else -> false
        }
    }.getOrDefault(false)

    /** Ensures the work exists only when this device has push state to compensate. */
    fun syncIfNeeded(context: Context) {
        sync(context, hasCompensableState(context))
    }
}
