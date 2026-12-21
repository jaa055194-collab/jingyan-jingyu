package com.jingyu.client_flutter.push

/**
 * R3/N2 durable queue of `displayed` receipts posted by the WorkManager
 * worker. Dart consumes it on the next session and uploads the facts through
 * the authenticated receipts API. Entries are business-referenced (intentKey +
 * revision + conversationId + messageId + seq) and neutral: no copy, no token.
 */
interface PushReceiptStore {
    fun readReceipts(): List<PushPendingReceipt>

    fun writeReceipts(receipts: List<PushPendingReceipt>)
}
