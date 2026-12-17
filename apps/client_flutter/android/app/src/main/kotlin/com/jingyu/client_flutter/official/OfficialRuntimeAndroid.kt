package com.jingyu.client_flutter.official

import android.content.Context
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock

/**
 * Durable [OfficialRuntimeStore] backed by private SharedPreferences.
 *
 * Only the switch intent, account, run generation and installed runtime version
 * are persisted. Launch origin/token and task payloads are never written here.
 * Writes use `commit()` so the intent is on disk before a driver side effect.
 */
class SharedPreferencesOfficialRuntimeStore(context: Context) : OfficialRuntimeStore {
    private val prefs = context.applicationContext
        .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    override fun read(): OfficialRuntimeRecord? {
        if (!prefs.contains(KEY_GENERATION) && !prefs.contains(KEY_DESIRED)) return null
        return try {
            OfficialRuntimeRecord(
                desiredEnabled = prefs.getBoolean(KEY_DESIRED, false),
                account = prefs.getString(KEY_ACCOUNT, null)?.trim()?.takeIf { it.isNotEmpty() },
                generation = prefs.getInt(KEY_GENERATION, 0).coerceAtLeast(0),
                installedVersion = prefs.getString(KEY_INSTALLED, null)?.trim()?.takeIf { it.isNotEmpty() },
            )
        } catch (_: ClassCastException) {
            // Corrupt record: fail closed to the default-off state rather than
            // guessing a generation or silently starting the engine.
            OfficialRuntimeRecord()
        }
    }

    override fun write(record: OfficialRuntimeRecord) {
        val editor = prefs.edit()
            .putBoolean(KEY_DESIRED, record.desiredEnabled)
            .putInt(KEY_GENERATION, record.generation.coerceAtLeast(0))
        val account = record.account?.trim()?.takeIf { it.isNotEmpty() }
        if (account == null) editor.remove(KEY_ACCOUNT) else editor.putString(KEY_ACCOUNT, account)
        val installed = record.installedVersion?.trim()?.takeIf { it.isNotEmpty() }
        if (installed == null) editor.remove(KEY_INSTALLED) else editor.putString(KEY_INSTALLED, installed)
        if (!editor.commit()) throw IllegalStateException("official runtime record not persisted")
    }

    private companion object {
        const val PREFS_NAME = "jingyu_official_runtime"
        const val KEY_DESIRED = "desired_enabled"
        const val KEY_ACCOUNT = "account"
        const val KEY_GENERATION = "generation"
        const val KEY_INSTALLED = "installed_version"
    }
}

/**
 * Serial actor scheduler for production: one HandlerThread for all coordinator
 * state, with timers on the same looper. Callbacks from the driver or the
 * MethodChannel are posted through [execute] and therefore never race state.
 */
class HandlerThreadScheduler(name: String = "official-runtime") : OfficialRuntimeScheduler {
    private val thread = HandlerThread(name).apply { start() }
    private val handler = Handler(thread.looper)

    override fun execute(block: () -> Unit) {
        handler.post { runCatching(block) }
    }

    override fun schedule(delayMs: Long, block: () -> Unit): OfficialCancellable {
        val runnable = Runnable { runCatching(block) }
        handler.postDelayed(runnable, delayMs.coerceAtLeast(0L))
        return OfficialCancellable { handler.removeCallbacks(runnable) }
    }

    override fun nowMs(): Long = SystemClock.elapsedRealtime()

    fun quit() {
        thread.quitSafely()
    }
}
