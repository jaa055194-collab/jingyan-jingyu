package com.jingyu.client_flutter.push

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter bridge for R3/N2 (`jingyu/push`).
 *
 * Dart publishes the active binding + neutral compensation snapshot and
 * consumes pending worker receipts/hints here. The same channel is the seam for
 * a real vendor push service: `onNeutralPayload` accepts only the strict
 * neutral `{"v":"1","kind":"sync","ref":"<opaque>"}` payload and a future
 * FirebaseMessagingService would forward its data map to it; inbound `hint`
 * calls to Dart carry the same raw payload (Dart re-validates it).
 *
 * `channelState`/`refreshToken` currently report `available: false`
 * (`vendor_sdk_not_integrated`): no FCM or domestic vendor SDK is linked into
 * this app yet, so no token exists and no device binding is ever fabricated.
 * The interface is wired; the vendor implementation is 待接入.
 */
class PushChannel(
    messenger: BinaryMessenger,
    context: Context,
) : MethodChannel.MethodCallHandler {
    private val app = context.applicationContext
    private val channel = MethodChannel(messenger, CHANNEL)
    private val stores = SharedPreferencesPushStores(app)
    private val payloadHandler = PushPayloadHandler(stores, stores)
    private var attached = false

    fun attach() {
        if (attached) return
        attached = true
        channel.setMethodCallHandler(this)
    }

    fun detach() {
        if (!attached) return
        attached = false
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            // No vendor SDK is linked in this build. The interface exists so a
            // real implementation can report provider + token here; it must
            // never report available without both.
            "channelState", "refreshToken" -> result.success(vendorChannelState())
            "publish" -> {
                val publish = PushContract.parsePublishArgs(call.arguments)
                if (publish == null) {
                    result.error("bad_args", "invalid push publish payload", null)
                    return
                }
                if (!stores.publish(publish.binding, publish.snapshot)) {
                    result.error("io", "push state not persisted", null)
                    return
                }
                PushRecoveryScheduler.syncIfNeeded(app)
                result.success(true)
            }
            "clear" -> {
                PushStateCleaner.clear(app)
                result.success(null)
            }
            "consumePending" -> {
                val accountId = call.argument<String>("accountId").orEmpty()
                if (!PushContract.isPrintable(accountId)) {
                    result.error("bad_args", "accountId is required", null)
                    return
                }
                result.success(stores.consumePending(accountId))
            }
            "onNeutralPayload" -> {
                val hint = payloadHandler.onNeutralPayload(call.arguments as? Map<*, *>)
                if (hint != null) {
                    // A stored hint is new information for the next session.
                    stores.setNeedsSync(true)
                    PushRecoveryScheduler.syncIfNeeded(app)
                }
                result.success(hint?.let { PushContract.hintWire(it) })
            }
            else -> result.notImplemented()
        }
    }

    private fun vendorChannelState(): Map<String, Any?> = mapOf(
        "available" to false,
        "provider" to null,
        "token" to null,
        "reason" to "vendor_sdk_not_integrated",
    )

    companion object {
        const val CHANNEL = "jingyu/push"
    }
}
