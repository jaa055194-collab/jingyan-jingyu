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
 * `stopPhoneTask`, `status`, `notifyNativeChanged`) and the R3/G3a binding
 * delivery operations (`bindAgentMaterial`, `revokeAgentBinding`). Every status
 * transition is pushed as an `onStatus` map carrying the run generation.
 *
 * Binding delivery: `bindAgentMaterial` takes `{material: "<JSON string>"}`
 * (the DESIGN.md payload; persona text only inside that string) and
 * `revokeAgentBinding` takes `{account, aiId?}`. Both answer with a receipt
 * `{accepted, account, generation, bindingDigest?, reason?}`. Structurally
 * broken arguments answer with the existing `bad_args` error; semantic and
 * state rejections answer with `accepted=false` + a stable reason code. Neither
 * error messages nor receipts ever echo material, tokens, paths or driver
 * exception text.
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
            OfficialAgentBindingContract.BIND_METHOD -> {
                val material = try {
                    OfficialAgentBindingArgs.decodeBind(call.arguments)
                } catch (_: OfficialAgentMaterialFormatException) {
                    // Never echo the payload or field values back to the client.
                    result.error("bad_args", "material is required and must be a well-formed binding payload", null)
                    return
                }
                host.coordinator.bindAgentMaterial(material) { receipt ->
                    reply(result, receipt.toMap())
                }
            }
            OfficialAgentBindingContract.REVOKE_METHOD -> {
                val request = try {
                    OfficialAgentBindingArgs.decodeRevoke(call.arguments)
                } catch (_: OfficialAgentMaterialFormatException) {
                    result.error(
                        "bad_args",
                        "account is required and aiId must be a non-empty string when present",
                        null,
                    )
                    return
                }
                host.coordinator.revokeAgentBinding(request.account, request.aiId) { receipt ->
                    reply(result, receipt.toMap())
                }
            }
            "inspectSession" -> {
                val request = OfficialSessionArgs.decodeInspect(call.arguments)
                if (request == null) {
                    result.error("bad_args", "account, sessionId and generations are required", null)
                    return
                }
                host.coordinator.inspectSession(request) { inspection ->
                    reply(result, inspection.toMap())
                }
            }
            "createSeededSession" -> {
                val request = OfficialSessionArgs.decodeCreate(call.arguments)
                if (request == null) {
                    result.error("bad_args", "invalid seed create arguments", null)
                    return
                }
                host.coordinator.createSeededSession(request) { outcome ->
                    reply(result, outcome.toMap())
                }
            }
            "attachSession" -> {
                val request = OfficialSessionArgs.decodeAttach(call.arguments)
                if (request == null) {
                    result.error("bad_args", "invalid attach arguments", null)
                    return
                }
                host.coordinator.attachSession(request) { outcome ->
                    reply(result, outcome.toMap())
                }
            }
            "retireSession" -> {
                val request = OfficialSessionArgs.decodeRetire(call.arguments)
                if (request == null) {
                    result.error("bad_args", "invalid retire arguments", null)
                    return
                }
                host.coordinator.retireSession(request) { outcome ->
                    reply(result, outcome.toMap())
                }
            }
            "appendSeededEvents" -> {
                val request = OfficialSessionArgs.decodeAppend(call.arguments)
                if (request == null) {
                    result.error("bad_args", "invalid append arguments", null)
                    return
                }
                host.coordinator.appendSeededEvents(request) { outcome ->
                    reply(result, outcome.toMap())
                }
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
