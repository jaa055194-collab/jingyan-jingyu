package com.jingyu.client_flutter.push

import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/N2 pure JVM tests for the native push contracts, payload intake and the
 * WorkManager compensation pass.
 *
 * They pin the privacy boundary (a neutral payload/snapshot has no content
 * field and worker copy is fixed), binding generation/account isolation,
 * read/recall/expiry cleanup, revision-deduped no-op re-runs, displayed-only
 * receipts and permission-denial behaviour — all without an emulator.
 */
/**
 * Top-level helper so the nested [Harness] default can use it; the instance
 * [binding] helper below just delegates to it.
 */
private fun defaultBinding(
    accountId: String,
    generation: Int,
    state: String = "active",
    deviceId: String = "phone",
    provider: String = "fcm",
) = PushBinding(
    accountId = accountId,
    deviceId = deviceId,
    provider = provider,
    generation = generation,
    state = state,
)

class PushRecoveryTest {
    private class MemoryBindingStore(var binding: PushBinding? = null) : PushBindingStore {
        override fun readBinding(): PushBinding? = binding
        override fun writeBinding(binding: PushBinding?) {
            this.binding = binding
        }
    }

    private class MemorySnapshotStore(var snapshot: PushSnapshot? = null) : PushSnapshotStore {
        override fun readSnapshot(): PushSnapshot? = snapshot
        override fun writeSnapshot(snapshot: PushSnapshot?) {
            this.snapshot = snapshot
        }
    }

    private class MemoryHintStore(var hints: List<PushHint> = emptyList()) : PushHintStore {
        override fun readHints(): List<PushHint> = hints
        override fun writeHints(hints: List<PushHint>) {
            this.hints = hints
        }
    }

    private class MemoryReceiptStore(var receipts: List<PushPendingReceipt> = emptyList()) : PushReceiptStore {
        override fun readReceipts(): List<PushPendingReceipt> = receipts
        override fun writeReceipts(receipts: List<PushPendingReceipt>) {
            this.receipts = receipts
        }
    }

    private class MemoryRuntimeStore : PushRuntimeStore {
        var tracked: List<PushTrackedRow> = emptyList()
        var blocked: Set<String> = emptySet()
        var needs = false
        override fun trackedRows(): List<PushTrackedRow> = tracked
        override fun writeTrackedRows(rows: List<PushTrackedRow>) {
            tracked = rows
        }
        override fun blockedKeys(): Set<String> = blocked
        override fun addBlockedKeys(keys: Set<String>) {
            blocked = blocked + keys
        }
        override fun needsSync(): Boolean = needs
        override fun setNeedsSync(value: Boolean) {
            needs = value
        }
        override fun clear() {
            tracked = emptyList()
            blocked = emptySet()
            needs = false
        }
    }

    /**
     * Fake notification surface: mimics the native N1 revision table (a replay
     * of the same intentKey at the same/lower revision is a DUPLICATE and is
     * not posted again). The only copy it may post is [PushNeutralCopy]; the
     * row model carries no text at all.
     */
    private class FakeNotifier : PushNotifier {
        val shown = mutableListOf<PushRow>()
        val cancelled = mutableListOf<PushTrackedRow>()
        val copy = mutableListOf<Pair<String, String>>()
        private val seenRevisions = mutableMapOf<String, Int>()
        var forcedResult: PushShowResult? = null
        var showCalls = 0

        override fun show(row: PushRow): PushShowResult {
            showCalls++
            val forced = forcedResult
            if (forced != null) return forced
            val seen = seenRevisions[row.intentKey]
            if (seen != null && row.revision <= seen) return PushShowResult.DUPLICATE
            seenRevisions[row.intentKey] = row.revision
            shown += row
            copy += PushNeutralCopy.TITLE to PushNeutralCopy.BODY
            return PushShowResult.POSTED
        }

        override fun cancel(row: PushTrackedRow) {
            cancelled += row
        }
    }

    private class Harness(
        binding: PushBinding? = defaultBinding("acc-1", 2),
        snapshot: PushSnapshot? = null,
        hints: List<PushHint> = emptyList(),
        receipts: List<PushPendingReceipt> = emptyList(),
        var nowMs: Long = 1_000_000L,
    ) {
        val bindingStore = MemoryBindingStore(binding)
        val snapshotStore = MemorySnapshotStore(snapshot)
        val hintStore = MemoryHintStore(hints)
        val receiptStore = MemoryReceiptStore(receipts)
        val runtimeStore = MemoryRuntimeStore()
        val notifier = FakeNotifier()

        fun run(): PushRecoveryResult = PushRecoveryPass(
            bindingStore = bindingStore,
            snapshotStore = snapshotStore,
            hintStore = hintStore,
            receiptStore = receiptStore,
            runtimeStore = runtimeStore,
            notifier = notifier,
            now = { nowMs },
        ).run()
    }

    private fun binding(
        accountId: String,
        generation: Int,
        state: String = "active",
        deviceId: String = "phone",
        provider: String = "fcm",
    ) = PushBinding(
        accountId = accountId,
        deviceId = deviceId,
        provider = provider,
        generation = generation,
        state = state,
    )

    private fun row(
        seq: Int,
        accountId: String = "acc-1",
        conversationId: String = "conv-1",
        channel: String = "normal",
        revision: Int = 0,
        expiresAtMs: Long = 9_000_000L,
        messageId: String = "m-$seq",
    ) = PushRow(
        intentKey = PushContract.messageIntentKey(accountId, conversationId, seq),
        revision = revision,
        channel = channel,
        conversationId = conversationId,
        messageId = messageId,
        seq = seq,
        unread = seq,
        accountId = accountId,
        expiresAtMs = expiresAtMs,
    )

    private fun snapshot(
        rows: List<PushRow>,
        accountId: String = "acc-1",
        generation: Int = 2,
        publishedAtMs: Long = 900_000L,
    ) = PushSnapshot(accountId, generation, publishedAtMs, rows)

    // -- neutral payload -------------------------------------------------------

    @Test
    fun `neutral payload accepts only the exact sync hint shape`() {
        val valid = mapOf("v" to "1", "kind" to "sync", "ref" to "pd_12345678")
        assertEquals("pd_12345678", PushContract.parseNeutralRef(valid))
        // Content fields, even alongside a valid ref, are rejected entirely.
        assertNull(PushContract.parseNeutralRef(valid + ("title" to "hello")))
        assertNull(PushContract.parseNeutralRef(valid + ("body" to "hello")))
        assertNull(PushContract.parseNeutralRef(valid + ("accountId" to "acc-1")))
        assertNull(PushContract.parseNeutralRef(valid + ("conversationId" to "conv-1")))
        // Wrong version/kind, malformed ref, missing keys and non-string values.
        assertNull(PushContract.parseNeutralRef(valid + ("v" to "2")))
        assertNull(PushContract.parseNeutralRef(valid + ("kind" to "message")))
        assertNull(PushContract.parseNeutralRef(valid + ("ref" to "short")))
        assertNull(PushContract.parseNeutralRef(valid + ("ref" to "bad ref with spaces")))
        assertNull(PushContract.parseNeutralRef(mapOf("v" to "1", "kind" to "sync")))
        assertNull(PushContract.parseNeutralRef(mapOf("v" to "1", "kind" to "sync", "ref" to 12345678)))
        assertNull(PushContract.parseNeutralRef(mapOf("v" to 1, "kind" to "sync", "ref" to "pd_12345678")))
        assertNull(PushContract.parseNeutralRef(null))
    }

    @Test
    fun `payload handler records only a neutral hint for the active binding`() {
        val bindings = MemoryBindingStore(binding("acc-1", 2))
        val hints = MemoryHintStore(
            hints = listOf(
                PushHint("pd_oldaccount", 10L, "acc-old", 1),
                PushHint("pd_oldgen", 11L, "acc-1", 1),
                PushHint("pd_keep", 12L, "acc-1", 2),
            ),
        )
        val handler = PushPayloadHandler(hints, bindings, now = { 5_000L })

        // Content-bearing payload: rejected and nothing recorded.
        assertNull(handler.onNeutralPayload(mapOf("v" to "1", "kind" to "sync", "ref" to "pd_12345678", "body" to "secret")))
        assertEquals(3, hints.hints.size)

        val hint = handler.onNeutralPayload(mapOf("v" to "1", "kind" to "sync", "ref" to "pd_12345678"))
        assertNotNull(hint)
        assertEquals("pd_12345678", hint!!.ref)
        assertEquals("acc-1", hint.accountId)
        assertEquals(2, hint.generation)
        assertEquals(5_000L, hint.hintReceivedAtMs)
        // Old account/old generation hints are dropped, same ref is replaced.
        assertEquals(setOf("pd_keep", "pd_12345678"), hints.hints.map { it.ref }.toSet())
        assertTrue(hints.hints.all { it.accountId == "acc-1" && it.generation == 2 })

        // No active binding: no account to attribute the hint to, nothing stored.
        val noBinding = MemoryHintStore()
        assertNull(PushPayloadHandler(noBinding, MemoryBindingStore(null)).onNeutralPayload(
            mapOf("v" to "1", "kind" to "sync", "ref" to "pd_12345678"),
        ))
        assertTrue(noBinding.hints.isEmpty())
        // An unregistered/inactive binding authorizes nothing either.
        assertNull(PushPayloadHandler(noBinding, MemoryBindingStore(binding("acc-1", 2, state = "unregistered")))
            .onNeutralPayload(mapOf("v" to "1", "kind" to "sync", "ref" to "pd_12345678")))
        assertTrue(noBinding.hints.isEmpty())
    }

    // -- snapshot schema -------------------------------------------------------

    @Test
    fun `snapshot publish accepts a neutral row and rejects any content key`() {
        val neutralRow = mapOf(
            "intentKey" to "msg:acc-1:conv-1:3",
            "revision" to 0,
            "channel" to "normal",
            "conversationId" to "conv-1",
            "messageId" to "m-3",
            "seq" to 3,
            "unread" to 2,
            "accountId" to "acc-1",
            "expiresAtMs" to 9_000_000L,
        )
        val bindingMap = mapOf(
            "accountId" to "acc-1",
            "deviceId" to "phone",
            "provider" to "fcm",
            "generation" to 2,
            "state" to "active",
            "platform" to "android",
            "appVersion" to "1.0.0",
            "registeredAt" to "2026-12-21T00:00:00Z",
            "updatedAt" to "2026-12-21T00:00:00Z",
        )
        val snapshotMap = mapOf(
            "accountId" to "acc-1",
            "generation" to 2,
            "publishedAtMs" to 900_000L,
            "rows" to listOf(neutralRow),
        )
        val publish = PushContract.parsePublishArgs(mapOf("binding" to bindingMap, "snapshot" to snapshotMap))
        assertNotNull(publish)
        assertEquals(1, publish!!.snapshot.rows.size)
        val parsedRow = publish.snapshot.rows.single()
        assertEquals("msg:acc-1:conv-1:3", parsedRow.intentKey)
        assertEquals(0, parsedRow.revision)
        assertEquals(9_000_000L, parsedRow.expiresAtMs)

        // Any extra key on a row — title/body/text/preview/... — rejects the
        // whole publish; no content can enter the snapshot by accident.
        for (contentKey in listOf("title", "body", "text", "preview", "senderName", "fileName")) {
            val tainted = neutralRow + (contentKey to "secret")
            assertNull(
                "row key $contentKey must be rejected",
                PushContract.parsePublishArgs(
                    mapOf(
                        "binding" to bindingMap,
                        "snapshot" to (snapshotMap + ("rows" to listOf(tainted))),
                    ),
                ),
            )
        }
        // Extra keys at snapshot/binding root are rejected too.
        assertNull(PushContract.parsePublishArgs(mapOf("binding" to bindingMap, "snapshot" to (snapshotMap + ("body" to "x")))))
        assertNull(PushContract.parsePublishArgs(mapOf("binding" to bindingMap + ("token" to "vendor-secret"), "snapshot" to snapshotMap)))
        // Business identity must match exactly, with the account and generation.
        assertNull(PushContract.parsePublishArgs(mapOf("binding" to bindingMap, "snapshot" to (snapshotMap + ("rows" to listOf(neutralRow + ("intentKey" to "msg:acc-1:conv-1:4")))))))
        assertNull(PushContract.parsePublishArgs(mapOf("binding" to bindingMap, "snapshot" to (snapshotMap + ("rows" to listOf(neutralRow + ("accountId" to "acc-2")))))))
        assertNull(PushContract.parsePublishArgs(mapOf("binding" to bindingMap, "snapshot" to (snapshotMap + ("generation" to 3)))))
        assertNull(PushContract.parsePublishArgs(mapOf("binding" to bindingMap + ("accountId" to "acc-2"), "snapshot" to snapshotMap)))
        // A generation-0 snapshot carries no binding; a binding always matches generation.
        assertNull(PushContract.parsePublishArgs(mapOf("binding" to null, "snapshot" to snapshotMap)))
        assertNotNull(PushContract.parsePublishArgs(mapOf("binding" to null, "snapshot" to (snapshotMap + ("generation" to 0)))))
        // Two rows for the same channel+conversation are ambiguous and rejected.
        val duplicateRowKey = neutralRow + mapOf("seq" to 4, "intentKey" to "msg:acc-1:conv-1:4", "messageId" to "m-4")
        assertNull(PushContract.parsePublishArgs(mapOf("binding" to bindingMap, "snapshot" to (snapshotMap + ("rows" to listOf(neutralRow, duplicateRowKey))))))
    }

    // -- worker pass -----------------------------------------------------------

    @Test
    fun `worker posts eligible rows with neutral copy and queues displayed receipts`() {
        val harness = Harness(snapshot = snapshot(listOf(row(1), row(2, channel = "proactive", revision = 2))))
        val result = harness.run()

        assertEquals(2, result.posted.size)
        assertEquals(2, harness.notifier.shown.size)
        // The worker never reads copy from the snapshot: the only copy is the
        // fixed neutral constant, and the row model has no text fields.
        assertEquals(listOf(PushNeutralCopy.TITLE to PushNeutralCopy.BODY, PushNeutralCopy.TITLE to PushNeutralCopy.BODY), harness.notifier.copy)
        assertEquals("鲸言鲸语", PushNeutralCopy.TITLE)
        assertEquals("新消息", PushNeutralCopy.BODY)
        assertEquals(2, result.receiptsAdded.size)
        assertEquals(2, harness.receiptStore.receipts.size)
        val receipt = harness.receiptStore.receipts.first()
        assertEquals("displayed", receipt.kind)
        assertEquals(1_000_000L, receipt.occurredAtMs)
        assertEquals("msg:acc-1:conv-1:1", receipt.intentKey)
        assertEquals("conv-1", receipt.conversationId)
        assertEquals("m-1", receipt.messageId)
        assertEquals(1, receipt.seq)
        assertEquals("acc-1", receipt.accountId)
        // Rows stay tracked for later cancellation; needsSync asks Dart to
        // consume the pending receipts.
        assertEquals(2, harness.runtimeStore.tracked.size)
        assertTrue(result.needsSync)
        assertTrue(harness.runtimeStore.needs)
        // Wire form is the camelCase business reference Dart parses.
        val wire = PushContract.receiptWire(receipt)
        assertEquals("displayed", wire["kind"])
        assertEquals("msg:acc-1:conv-1:1", wire["intentKey"])
        assertEquals(1, wire["seq"])
        assertFalse(wire.containsKey("accountId"))
        assertFalse(wire.containsKey("body"))
        assertEquals(Instant.ofEpochMilli(1_000_000L).toString(), wire["occurredAt"])
    }

    @Test
    fun `repeated worker passes do not repost or duplicate receipts`() {
        val harness = Harness(
            snapshot = snapshot(listOf(row(1), row(2, conversationId = "conv-2"))),
        )
        harness.run()
        val second = harness.run()

        assertTrue(second.posted.isEmpty())
        assertEquals(2, second.duplicates.size)
        assertTrue(second.receiptsAdded.isEmpty())
        assertEquals(2, harness.notifier.shown.size)
        // Both rows were offered on both passes; the second pass was a native
        // revision duplicate and posted nothing new.
        assertEquals(4, harness.notifier.showCalls)
        assertEquals(2, harness.receiptStore.receipts.size)
        assertEquals(2, second.receiptsKept)
        assertTrue(second.needsSync)

        // Dart consumes the receipts + needsSync; the next pass is a quiet no-op.
        harness.receiptStore.receipts = emptyList()
        harness.runtimeStore.needs = false
        val third = harness.run()
        assertTrue(third.posted.isEmpty())
        assertEquals(2, third.duplicates.size)
        assertTrue(third.receiptsAdded.isEmpty())
        assertFalse(third.needsSync)
        assertFalse(harness.runtimeStore.needs)
        assertEquals(2, harness.notifier.shown.size)
    }

    @Test
    fun `rows removed by read or recall cancel their native row and never repost`() {
        val harness = Harness(
            snapshot = snapshot(listOf(row(1), row(2, conversationId = "conv-2"))),
        )
        harness.run()
        harness.notifier.cancelled.clear()

        // Dart republishes the N1 active rows after message 1 was read/recalled.
        harness.snapshotStore.snapshot = snapshot(listOf(row(2, conversationId = "conv-2")))
        val second = harness.run()

        assertEquals(listOf("normal|conv-1"), harness.notifier.cancelled.map { it.rowKey })
        assertEquals("msg:acc-1:conv-1:1", harness.notifier.cancelled.single().intentKey)
        assertTrue(second.posted.isEmpty())
        assertEquals(1, second.duplicates.size)
        assertEquals(setOf("msg:acc-1:conv-2:2"), harness.runtimeStore.tracked.map { it.intentKey }.toSet())

        // An empty N1 active set cancels the remaining row too.
        harness.notifier.cancelled.clear()
        harness.snapshotStore.snapshot = snapshot(emptyList())
        harness.run()
        assertEquals(listOf("msg:acc-1:conv-2:2"), harness.notifier.cancelled.map { it.intentKey })
        assertTrue(harness.runtimeStore.tracked.isEmpty())
    }

    @Test
    fun `expired rows are pruned and cancelled without posting`() {
        val harness = Harness(
            snapshot = snapshot(
                listOf(
                    row(1, expiresAtMs = 1_000_001L),
                    row(2, conversationId = "conv-2", expiresAtMs = 9_000_000L),
                ),
            ),
        )
        harness.run()
        harness.notifier.cancelled.clear()

        harness.nowMs = 2_000_000L
        val second = harness.run()

        // Row 1 expired: its native copy is cancelled and the stored snapshot
        // is pruned to the still-valid row 2 (already posted → duplicate).
        assertEquals(listOf("msg:acc-1:conv-1:1"), harness.notifier.cancelled.map { it.intentKey })
        assertTrue(second.posted.isEmpty())
        assertEquals(listOf("msg:acc-1:conv-2:2"), harness.snapshotStore.snapshot!!.rows.map { it.intentKey })
        assertEquals(listOf("msg:acc-1:conv-2:2"), harness.runtimeStore.tracked.map { it.intentKey })

        // Dart republishes an empty N1 active set (the row was read/recalled):
        // the remaining tracked row is cancelled; a further pass is quiet.
        harness.snapshotStore.snapshot = harness.snapshotStore.snapshot!!.copy(rows = emptyList())
        harness.notifier.cancelled.clear()
        val third = harness.run()
        assertTrue(third.posted.isEmpty())
        assertEquals(
            listOf("msg:acc-1:conv-2:2"),
            harness.notifier.cancelled.map { it.intentKey },
        )
        assertTrue(harness.runtimeStore.tracked.isEmpty())
        harness.nowMs = 10_000_000L
        harness.notifier.cancelled.clear()
        val fourth = harness.run()
        assertTrue(fourth.posted.isEmpty())
        assertTrue(harness.notifier.cancelled.isEmpty())
        assertEquals(2, harness.notifier.shown.size)
    }

    @Test
    fun `a denied post records no displayed receipt and never replays after permission returns`() {
        val harness = Harness(snapshot = snapshot(listOf(row(1))))
        harness.notifier.forcedResult = PushShowResult.DENIED
        val denied = harness.run()

        assertTrue(denied.posted.isEmpty())
        assertTrue(denied.receiptsAdded.isEmpty())
        assertTrue(harness.receiptStore.receipts.isEmpty())
        assertEquals(listOf("msg:acc-1:conv-1:1|0"), denied.blocked)
        assertTrue(harness.runtimeStore.tracked.isEmpty())
        // The denied row is pruned from the stored snapshot.
        assertTrue(harness.snapshotStore.snapshot!!.rows.isEmpty())
        assertFalse(denied.needsSync)

        // Permission restored later + Dart republishes the same active row:
        // the blocked revision is never replayed and no displayed fact appears.
        harness.notifier.forcedResult = null
        harness.snapshotStore.snapshot = snapshot(listOf(row(1)))
        val restored = harness.run()
        assertEquals(1, harness.notifier.showCalls)
        assertTrue(restored.posted.isEmpty())
        assertTrue(restored.duplicates.isEmpty())
        assertTrue(harness.receiptStore.receipts.isEmpty())
        assertTrue(
            "a blocked row is never handed to the notification surface again",
            harness.notifier.shown.isEmpty(),
        )

        // A strictly newer revision of the same business object may notify again.
        harness.snapshotStore.snapshot = snapshot(listOf(row(1, revision = 2)))
        val newer = harness.run()
        assertEquals(1, newer.posted.size)
        assertEquals(2, newer.posted.single().revision)
        assertEquals(1, harness.receiptStore.receipts.size)
    }

    @Test
    fun `submitted without active row evidence is not a displayed receipt`() {
        val harness = Harness(snapshot = snapshot(listOf(row(1))))
        harness.notifier.forcedResult = PushShowResult.SUBMITTED
        val first = harness.run()
        assertTrue(first.posted.isEmpty())
        assertTrue(harness.receiptStore.receipts.isEmpty())
        assertTrue(first.needsSync)
        assertTrue(harness.runtimeStore.needs)

        // It remains unblocked; a later pass may retry. If the retry proves
        // posted, exactly one displayed receipt is queued then.
        harness.notifier.forcedResult = PushShowResult.POSTED
        val second = harness.run()
        assertEquals(1, second.posted.size)
        assertEquals(1, harness.receiptStore.receipts.size)
    }

    @Test
    fun `channel disabled is terminal and queues no receipt`() {
        val harness = Harness(snapshot = snapshot(listOf(row(1, channel = "task"))))
        harness.notifier.forcedResult = PushShowResult.CHANNEL_DISABLED
        val result = harness.run()
        assertTrue(result.posted.isEmpty())
        assertTrue(harness.receiptStore.receipts.isEmpty())
        assertEquals(listOf("msg:acc-1:conv-1:1|0"), result.blocked)
        assertTrue(harness.runtimeStore.tracked.isEmpty())
    }

    // -- account / generation isolation ---------------------------------------

    @Test
    fun `old account or generation state is cancelled and dropped`() {
        val harness = Harness(
            binding = binding("acc-b", 5),
            snapshot = snapshot(listOf(row(1, accountId = "acc-a")), accountId = "acc-a", generation = 1),
            hints = listOf(PushHint("pd_oldhint", 10L, "acc-a", 1)),
            receipts = listOf(PushContract.displayedReceipt(row(1, accountId = "acc-a"), 10L)),
        )
        harness.runtimeStore.tracked = listOf(
            PushTrackedRow("msg:acc-a:conv-1:1", 0, "normal", "conv-1", "acc-a"),
        )
        val result = harness.run()

        assertFalse(result.snapshotCompatible)
        assertTrue(harness.notifier.shown.isEmpty())
        assertTrue(harness.notifier.showCalls == 0)
        // The old account's tracked row is cancelled and forgotten.
        assertEquals(listOf("msg:acc-a:conv-1:1"), harness.notifier.cancelled.map { it.intentKey })
        assertTrue(harness.runtimeStore.tracked.isEmpty())
        // Old snapshot/hints/receipts are dropped; the new binding stays.
        assertNull(harness.snapshotStore.snapshot)
        assertTrue(harness.hintStore.hints.isEmpty())
        assertTrue(harness.receiptStore.receipts.isEmpty())
        assertEquals(1, result.hintsDropped)
        assertEquals(1, result.receiptsDropped)
        assertEquals("acc-b", harness.bindingStore.binding!!.accountId)
        assertEquals(5, harness.bindingStore.binding!!.generation)

        // Same account, stale generation: the snapshot belongs to the previous
        // binding generation and must not be posted under the new one.
        val rotated = Harness(
            binding = binding("acc-1", 3),
            snapshot = snapshot(listOf(row(1)), generation = 2),
        )
        rotated.runtimeStore.tracked = listOf(PushTrackedRow("msg:acc-1:conv-1:1", 0, "normal", "conv-1", "acc-1"))
        val stale = rotated.run()
        assertFalse(stale.snapshotCompatible)
        assertTrue(rotated.notifier.showCalls == 0)
        assertEquals(1, rotated.notifier.cancelled.size)
        assertNull(rotated.snapshotStore.snapshot)
        assertTrue(rotated.runtimeStore.tracked.isEmpty())
    }

    @Test
    fun `only the matching account hints and receipts survive a pass`() {
        val harness = Harness(
            binding = binding("acc-b", 3),
            snapshot = snapshot(
                listOf(row(1, accountId = "acc-b", conversationId = "conv-b")),
                accountId = "acc-b",
                generation = 3,
            ),
            hints = listOf(
                PushHint("pd_a1", 10L, "acc-a", 1),
                PushHint("pd_b_oldgen", 11L, "acc-b", 2),
                PushHint("pd_b_keep", 12L, "acc-b", 3),
            ),
            receipts = listOf(
                PushContract.displayedReceipt(row(1, accountId = "acc-a"), 10L),
                // Another message of acc-b, already displayed by the live path.
                PushContract.displayedReceipt(
                    row(2, accountId = "acc-b", conversationId = "conv-b"),
                    11L,
                ),
            ),
        )
        val result = harness.run()

        assertEquals(listOf("pd_b_keep"), harness.hintStore.hints.map { it.ref })
        assertEquals(2, result.hintsDropped)
        assertTrue(harness.receiptStore.receipts.all { it.accountId == "acc-b" })
        assertEquals(1, result.receiptsDropped)
        // The kept receipt is preserved, the newly posted row adds exactly one.
        assertEquals(2, harness.receiptStore.receipts.size)
        assertEquals(1, result.receiptsAdded.size)
    }

    @Test
    fun `a generation-0 snapshot without a binding still compensates and a stale generation is rejected`() {
        val noBinding = Harness(
            binding = null,
            snapshot = snapshot(listOf(row(1)), generation = 0),
        )
        val result = noBinding.run()
        assertEquals(1, result.posted.size)
        assertEquals(1, noBinding.receiptStore.receipts.size)
        assertEquals("acc-1", noBinding.receiptStore.receipts.single().accountId)

        // Without a binding only generation 0 is sync-path evidence; a snapshot
        // claiming generation 4 has no authority and is cleared.
        val stale = Harness(
            binding = null,
            snapshot = snapshot(listOf(row(1)), generation = 4),
        )
        val rejected = stale.run()
        assertEquals(0, stale.notifier.showCalls)
        assertFalse(rejected.snapshotCompatible)
        assertNull(stale.snapshotStore.snapshot)

        // An inactive (unregistered) binding clears both snapshot and binding.
        val inactive = Harness(
            binding = binding("acc-1", 2, state = "unregistered"),
            snapshot = snapshot(listOf(row(1)), generation = 2),
        )
        val cleared = inactive.run()
        assertEquals(0, inactive.notifier.showCalls)
        assertFalse(cleared.snapshotCompatible)
        assertNull(inactive.snapshotStore.snapshot)
        assertNull(inactive.bindingStore.binding)
    }

    @Test
    fun `a denied row previously posted is cancelled and its tracked row forgotten`() {
        val harness = Harness(snapshot = snapshot(listOf(row(1))))
        harness.run()
        assertEquals(1, harness.notifier.shown.size)
        harness.notifier.cancelled.clear()

        // Permission revoked before the next pass: the tracked row is cancelled
        // (no stale row stays on screen), no receipt is fabricated, and the
        // blocked key prevents any replay after permission returns.
        harness.notifier.forcedResult = PushShowResult.DENIED
        val denied = harness.run()
        assertEquals(listOf("msg:acc-1:conv-1:1|0"), denied.blocked)
        assertEquals(listOf("msg:acc-1:conv-1:1"), harness.notifier.cancelled.map { it.intentKey })
        assertTrue(harness.runtimeStore.tracked.isEmpty())
        assertEquals(1, harness.receiptStore.receipts.size) // only the earlier posted one
    }

    // -- pure decision helpers --------------------------------------------------

    @Test
    fun `gate outcomes distinguish invalid denied disabled duplicate and postable`() {
        assertEquals(PushShowResult.INVALID, PushContract.gateOutcome(false, true, true, null, 0))
        assertEquals(PushShowResult.DENIED, PushContract.gateOutcome(true, false, true, null, 0))
        assertEquals(PushShowResult.CHANNEL_DISABLED, PushContract.gateOutcome(true, true, false, null, 0))
        assertEquals(PushShowResult.DUPLICATE, PushContract.gateOutcome(true, true, true, 2, 2))
        assertEquals(PushShowResult.DUPLICATE, PushContract.gateOutcome(true, true, true, 2, 1))
        assertNull(PushContract.gateOutcome(true, true, true, 2, 3))
        assertNull(PushContract.gateOutcome(true, true, true, null, 0))
        assertEquals(PushShowResult.POSTED, PushContract.verifiedOutcome(true))
        assertEquals(PushShowResult.SUBMITTED, PushContract.verifiedOutcome(false))
    }

    @Test
    fun `hint and receipt wire shapes match the Dart contract`() {
        val hintWire = PushContract.hintWire(PushHint("pd_12345678", 1_000L, "acc-1", 2))
        assertEquals(setOf("ref", "hintReceivedAt"), hintWire.keys)
        assertEquals("pd_12345678", hintWire["ref"])
        assertEquals(Instant.ofEpochMilli(1_000L).toString(), hintWire["hintReceivedAt"])

        val receipt = PushPendingReceipt("displayed", 2_000L, "acc-1", "msg:acc-1:conv-1:2", 1, "conv-1", "m-2", 2)
        val wire = PushContract.receiptWire(receipt)
        assertEquals(setOf("kind", "occurredAt", "intentKey", "revision", "conversationId", "messageId", "seq"), wire.keys)
        assertEquals(Instant.ofEpochMilli(2_000L).toString(), wire["occurredAt"])
        assertEquals("displayed", wire["kind"])
    }
}
