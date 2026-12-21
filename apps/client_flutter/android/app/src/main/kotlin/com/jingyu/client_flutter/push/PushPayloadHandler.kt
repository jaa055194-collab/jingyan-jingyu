package com.jingyu.client_flutter.push

/**
 * R3/N2 native neutral-payload intake.
 *
 * This is the seam a real FCM / domestic vendor service would call when a
 * data-only message arrives while the Dart engine is stopped: parse the payload
 * strictly and retain one neutral pending hint for the active binding's account
 * and generation. The worker only reads those hints to set `needsSync`; Dart
 * consumes them on the next session, looks the delivery up through the
 * authorized timeline route, records the `hint` receipt and triggers the diff
 * sync. A hint is never business delivery.
 *
 * Invalid payloads — wrong version/kind, a malformed ref, or any content field
 * (title/body/accountId/conversationId/...) — are dropped without a record.
 * Without an active binding a hint has no account to belong to and is dropped.
 */
class PushPayloadHandler(
    private val hintStore: PushHintStore,
    private val bindingStore: PushBindingStore,
    private val now: () -> Long = { System.currentTimeMillis() },
) {
    fun onNeutralPayload(payload: Map<*, *>?): PushHint? {
        val ref = PushContract.parseNeutralRef(payload) ?: return null
        val binding = bindingStore.readBinding()?.takeIf { it.active } ?: return null
        val hint = PushHint(
            ref = ref,
            hintReceivedAtMs = now(),
            accountId = binding.accountId,
            generation = binding.generation,
        )
        // Keep one pending hint per ref for the active account/generation;
        // drop any old-account/old-generation hint that was still stored.
        val kept = hintStore.readHints().filter {
            it.accountId == binding.accountId &&
                it.generation == binding.generation &&
                it.ref != ref
        }
        hintStore.writeHints((kept + hint).takeLast(PushContract.MAX_HINTS))
        return hint
    }
}
