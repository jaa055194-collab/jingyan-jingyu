package com.jingyu.client_flutter.official

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter bridge for the single runtime coordinator (`jingyu/official_runtime`).
 *
 * Request/response payloads mirror the B1 `OfficialService` contract
 * (`setEnabled` -> `{generation, enabled}`, `openOfficialUi`/`leaveOfficialUi`
 * -> `{open}`) plus the G1-only operations (`retryStop`, `revokeAccount`,
 * `stopPhoneTask`, `status`, `notifyNativeChanged`). Every status transition
 * is pushed as an `onStatus` map carrying the run generation.
 */
class OfficialRuntimeChannel(
    messenger: BinaryMessenger,
    context: Context,
    private val host: OfficialRuntimeHost = OfficialRuntimeHost.get(context),
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    private var attached = false

    private val listener: (OfficialRuntimeStatus) -> Unit = { status ->
        main.post {
            if (attached) runCatching { channel.invokeMethod("onStatus", status.toMap()) }
        }
    }

    fun attach() {
        if (attached) return
        attached = true
        channel.setMethodCallHandler(this)
        host.addListener(listener)
    }

    fun detach() {
        if (!attached) return
        attached = false
        channel.setMethodCallHandler(null)
        host.removeListener(listener)
    }

    private fun reply(result: MethodChannel.Result, value: Any?) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            result.success(value)
        } else {
            main.post { result.success(value) }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> reply(result, host.coordinator.status().toMap())
            "setEnabled" -> {
                val desired = call.argument<Boolean>("desired")
                val account = call.argument<String>("account")
                if (desired == null || account.isNullOrBlank()) {
                    result.error("bad_args", "desired and account are required", null)
                    return
                }
                val mode = parseCloseMode(call.argument<String>("closeMode"))
                if (mode == null) {
                    result.error("bad_args", "closeMode must be save_progress or cancel_tasks", null)
                    return
                }
                host.coordinator.setEnabled(desired, account, mode) { receipt ->
                    reply(result, receiptMap(receipt))
                }
            }
            "retryStop" -> host.coordinator.retryStop { receipt ->
                reply(result, receiptMap(receipt))
            }
            "revokeAccount" -> {
                val account = call.argument<String>("account")
                if (account.isNullOrBlank()) {
                    result.error("bad_args", "account is required", null)
                    return
                }
                host.coordinator.revokeAccount(account) { receipt ->
                    reply(result, receiptMap(receipt))
                }
            }
            "stopPhoneTask" -> {
                val taskId = call.argument<Number>("taskId")?.toLong()
                if (taskId == null) {
                    result.error("bad_args", "taskId is required", null)
                    return
                }
                host.coordinator.stopPhoneTask(taskId) { accepted -> reply(result, accepted) }
            }
            "openOfficialUi" -> host.coordinator.openOfficialUi(call.argument<String>("target")) { receipt ->
                reply(result, mapOf("open" to receipt.open))
            }
            "leaveOfficialUi" -> host.coordinator.leaveOfficialUi { receipt ->
                reply(result, mapOf("open" to receipt.open))
            }
            "notifyNativeChanged" -> {
                host.coordinator.onNativeStateChanged()
                reply(result, null)
            }
            else -> result.notImplemented()
        }
    }

    companion object {
        const val CHANNEL = "jingyu/official_runtime"

        private fun parseCloseMode(raw: String?): OfficialCloseMode? = when (raw) {
            null, "", "save_progress" -> OfficialCloseMode.SAVE_PROGRESS
            "cancel_tasks" -> OfficialCloseMode.CANCEL_TASKS
            else -> null
        }

        private fun receiptMap(receipt: ServiceReceipt): Map<String, Any?> =
            mapOf("generation" to receipt.generation, "enabled" to receipt.enabled)
    }
}
