package com.jingyu.client_flutter.push

/**
 * R3/N2 native durable stores used by the WorkManager compensation pass:
 * snapshot, pending hints, pending `displayed` receipts and worker row state.
 * Interfaces live here so the pass is pure JVM-testable with in-memory fakes;
 * the SharedPreferences implementations live in `PushRecoveryAndroid.kt`.
 */

/** The last neutral snapshot published by Dart. Replaced atomically. */
interface PushSnapshotStore {
    fun readSnapshot(): PushSnapshot?

    fun writeSnapshot(snapshot: PushSnapshot?)
}

/** Neutral hints retained natively until Dart consumes them. */
interface PushHintStore {
    fun readHints(): List<PushHint>

    fun writeHints(hints: List<PushHint>)
}

/**
 * Worker bookkeeping: rows it may have posted, `intentKey|revision` keys that
 * must never be posted again (terminal denial/channel disable), and the
 * `needsSync` flag that asks the next Dart session for a refresh.
 */
interface PushRuntimeStore {
    fun trackedRows(): List<PushTrackedRow>

    fun writeTrackedRows(rows: List<PushTrackedRow>)

    fun blockedKeys(): Set<String>

    fun addBlockedKeys(keys: Set<String>)

    fun needsSync(): Boolean

    fun setNeedsSync(value: Boolean)

    fun clear()
}
