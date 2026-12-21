package com.jingyu.client_flutter.push

/**
 * R3/N2 WorkManager compensation pass.
 *
 * Pure JVM, no Android framework, no network and no Dart engine. It reads only
 * durable local state: the active binding, the neutral snapshot Dart published
 * (the N1 notification-center rows that may still surface), pending neutral
 * hints, pending worker receipts and its own row bookkeeping. It never invents
 * business facts: a `displayed` receipt is written only when the notification
 * surface actually posted the row and verified it active. It never turns a
 * hint or a gate acceptance into `received`.
 *
 * One pass:
 * 1. resolves the single account it may act for — an active binding is the
 *    authority; without a binding (vendor channel unavailable) only a
 *    generation-0 sync-path snapshot is actionable;
 * 2. drops hints/receipts of any other account/generation and clears a stale
 *    binding/snapshot (logout, account switch, generation rotation);
 * 3. cancels native rows that are no longer in the snapshot (read, recalled,
 *    expired, superseded) and prunes the stored snapshot to still-eligible rows;
 * 4. posts neutral notifications (`PushNeutralCopy` only) for eligible rows,
 *    relying on the native N1 revision table to make repeated passes no-ops;
 *    terminal denials block the row from any replay (permission restored later
 *    never replays an old reminder);
 * 5. queues `displayed` receipts for rows this pass actually posted, updates
 *    tracked rows and the `needsSync` flag.
 */
interface PushNotifier {
    /** Posts the neutral notification for [row]; copy comes from the notifier. */
    fun show(row: PushRow): PushShowResult

    /** Cancels the native row belonging to [row] (by channel + conversation). */
    fun cancel(row: PushTrackedRow)
}

data class PushRecoveryResult(
    /** Rows still eligible under the current binding/snapshot at pass time. */
    val desired: List<PushRow>,
    val posted: List<PushRow>,
    val duplicates: List<PushRow>,
    val cancelled: List<PushTrackedRow>,
    /** `intentKey|revision` keys newly blocked by a terminal denial. */
    val blocked: List<String>,
    val receiptsAdded: List<PushPendingReceipt>,
    val receiptsKept: Int,
    val hintsKept: Int,
    val hintsDropped: Int,
    val receiptsDropped: Int,
    val needsSync: Boolean,
    val snapshotCompatible: Boolean,
)

class PushRecoveryPass(
    private val bindingStore: PushBindingStore,
    private val snapshotStore: PushSnapshotStore,
    private val hintStore: PushHintStore,
    private val receiptStore: PushReceiptStore,
    private val runtimeStore: PushRuntimeStore,
    private val notifier: PushNotifier,
    private val now: () -> Long = { System.currentTimeMillis() },
) {
    fun run(): PushRecoveryResult {
        val nowMs = now()
        val binding = bindingStore.readBinding()
        val snapshot = snapshotStore.readSnapshot()
        val previousTracked = runtimeStore.trackedRows()
        val storedHints = hintStore.readHints()
        val storedReceipts = receiptStore.readReceipts()
        val previousNeedsSync = runtimeStore.needsSync()
        val blockedBefore = runtimeStore.blockedKeys()

        // 1. Resolve the only account this pass may act for.
        val activeBinding = binding?.takeIf { it.active }
        val account: String?
        val expectedGeneration: Int?
        when {
            activeBinding != null -> {
                account = activeBinding.accountId
                expectedGeneration = activeBinding.generation
            }
            binding != null -> {
                // A non-active binding (unregistered/invalid) authorizes nothing.
                account = null
                expectedGeneration = null
            }
            else -> {
                // Vendor channel unavailable: only a generation-0 snapshot is
                // actionable (sync-path rows, no binding evidence).
                account = snapshot?.accountId?.takeIf { it.isNotEmpty() }
                expectedGeneration = 0
            }
        }
        val snapshotCompatible = snapshot != null &&
            account != null &&
            snapshot.accountId == account &&
            snapshot.generation == expectedGeneration

        // 2. Prune hints/receipts that do not belong to the resolved account and
        //    generation. Old-account/old-generation facts are dropped, never
        //    carried into the next account.
        val keptHints = if (activeBinding != null) {
            storedHints.filter {
                it.accountId == activeBinding.accountId && it.generation == activeBinding.generation
            }
        } else {
            emptyList()
        }
        val keptReceipts = if (account != null && snapshotCompatible) {
            storedReceipts.filter { it.accountId == account }
        } else {
            emptyList()
        }
        val hintsDropped = storedHints.size - keptHints.size
        val receiptsDropped = storedReceipts.size - keptReceipts.size

        // Stale local authority is removed, not kept for a later accident.
        if (binding != null && !binding.active) bindingStore.writeBinding(null)
        if (snapshot != null && !snapshotCompatible) snapshotStore.writeSnapshot(null)

        // 3. Desired rows: eligible under the current account/generation and not
        //    terminally blocked. Rows no longer in the snapshot (read, recalled,
        //    superseded) or expired are cancelled below.
        val desired = if (snapshotCompatible && snapshot != null && account != null) {
            snapshot.rows.filter {
                PushContract.isEligible(it, account, nowMs) && it.key !in blockedBefore
            }
        } else {
            emptyList()
        }
        val desiredByRowKey = desired.associateBy { it.rowKey }
        val trackedByRowKey = previousTracked.associateBy { it.rowKey }

        val cancelled = mutableListOf<PushTrackedRow>()
        for (tracked in previousTracked) {
            val wanted = desiredByRowKey[tracked.rowKey]
            val stillWanted = wanted != null && wanted.accountId == tracked.accountId
            if (!stillWanted) {
                notifier.cancel(tracked)
                cancelled += tracked
            }
        }

        // 4. Post the remaining rows. The native notification surface dedupes
        //    on the N1 intent key + maximum revision, so a repeated pass is a
        //    no-op even when the row state was lost; the in-memory state also
        //    avoids recording the same receipt twice.
        val blockedNow = blockedBefore.toMutableSet()
        val receipts = keptReceipts.toMutableList()
        val receiptKeys = receipts.map { it.key }.toMutableSet()
        val blockedNowRows = mutableListOf<PushRow>()
        val newlyBlockedRows = mutableListOf<String>()
        val receiptsAdded = mutableListOf<PushPendingReceipt>()
        val posted = mutableListOf<PushRow>()
        val duplicates = mutableListOf<PushRow>()
        var unsettled = false
        for (row in desired) {
            when (notifier.show(row)) {
                PushShowResult.POSTED -> {
                    posted += row
                    val receipt = PushContract.displayedReceipt(row, nowMs)
                    if (receiptKeys.add(receipt.key)) {
                        receipts += receipt
                        receiptsAdded += receipt
                    }
                }
                PushShowResult.DUPLICATE -> {
                    // Already displayed (live path or an earlier pass): the
                    // native revision table is the proof. No new receipt.
                    duplicates += row
                }
                PushShowResult.SUBMITTED, PushShowResult.FAILED -> {
                    // Submitted without active-row evidence is not displayed;
                    // keep it unblocked so a later pass may retry, and ask the
                    // next Dart session for a refresh.
                    unsettled = true
                }
                PushShowResult.DENIED,
                PushShowResult.CHANNEL_DISABLED,
                PushShowResult.INVALID,
                -> {
                    // Terminal for compensation: never replay this revision even
                    // if the permission/channel is restored later. No receipt.
                    if (blockedNow.add(row.key)) {
                        newlyBlockedRows += row.key
                    }
                    blockedNowRows += row
                }
            }
        }
        // A blocked row must not keep a native copy that was previously tracked
        // (for example permission revoked after the row was posted).
        val cancelledBlocked = mutableListOf<PushTrackedRow>()
        for (row in blockedNowRows) {
            val tracked = trackedByRowKey[row.rowKey] ?: continue
            if (tracked.key == row.key && tracked.accountId == row.accountId) {
                notifier.cancel(tracked)
                cancelledBlocked += tracked
                cancelled += tracked
            }
        }
        val trackedNext = desired
            .filter { it.key !in blockedNow }
            .map {
                PushTrackedRow(
                    intentKey = it.intentKey,
                    revision = it.revision,
                    channel = it.channel,
                    conversationId = it.conversationId,
                    accountId = it.accountId,
                )
            }

        // 5. Persist: pruned snapshot (only still-eligible, unblocked rows),
        //    kept hints/receipts, row bookkeeping and the needsSync flag.
        if (snapshotCompatible && snapshot != null && account != null) {
            val cleanedRows = snapshot.rows.filter { row ->
                row.key !in blockedNow && PushContract.isEligible(row, account, nowMs)
            }
            if (cleanedRows.size != snapshot.rows.size) {
                snapshotStore.writeSnapshot(snapshot.copy(rows = cleanedRows))
            }
        }
        hintStore.writeHints(keptHints)
        receiptStore.writeReceipts(receipts)
        if (newlyBlockedRows.isNotEmpty()) runtimeStore.addBlockedKeys(newlyBlockedRows.toSet())
        runtimeStore.writeTrackedRows(trackedNext)
        val computedNeedsSync = keptHints.isNotEmpty() || receipts.isNotEmpty() || unsettled
        val needsSync = previousNeedsSync || computedNeedsSync
        runtimeStore.setNeedsSync(needsSync)

        return PushRecoveryResult(
            desired = desired,
            posted = posted,
            duplicates = duplicates,
            cancelled = cancelled,
            blocked = newlyBlockedRows,
            receiptsAdded = receiptsAdded,
            receiptsKept = receipts.size,
            hintsKept = keptHints.size,
            hintsDropped = hintsDropped,
            receiptsDropped = receiptsDropped,
            needsSync = needsSync,
            snapshotCompatible = snapshotCompatible,
        )
    }
}
