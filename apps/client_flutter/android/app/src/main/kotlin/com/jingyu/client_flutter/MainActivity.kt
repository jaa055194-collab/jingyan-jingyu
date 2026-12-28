package com.jingyu.client_flutter

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.hardware.biometrics.BiometricPrompt
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import androidx.core.content.FileProvider
import com.jingyu.client_flutter.official.AgentTaskNotifications
import com.jingyu.client_flutter.official.AgentTaskRecoveryChannel
import com.jingyu.client_flutter.official.AgentTaskRecoveryScheduler
import com.jingyu.client_flutter.official.OfficialRuntimeChannel
import com.jingyu.client_flutter.official.OfficialRuntimeIntegration
import com.jingyu.client_flutter.official.OfficialWebViewPlugin
import com.jingyu.client_flutter.push.PushChannel
import com.jingyu.client_flutter.push.PushRecoveryScheduler
import com.jingyu.client_flutter.push.PushShowResult
import com.jingyu.client_flutter.push.PushStateCleaner
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val REQUEST_PICK_ATTACHMENT = 1201
        private const val REQUEST_SAVE_BACKUP = 1202
private const val REQUEST_RECORD_AUDIO = 1203
        private const val REQUEST_CAMERA = 1204
        // Stage-six voice messages use their own request code so the call-media
        // capture flow above and the WAV voice recorder never share a pending
        // permission result.
        private const val REQUEST_VOICE_RECORD = 1301
        private const val PICK_LIVE2D_ZIP_REQUEST = 1401
        private const val PICK_VRM_REQUEST = 1402
        // R3/A3: system document picker for a verified, app-private staged
        // content-reference file. The picker only selects the destination;
        // bytes are streamed after Dart re-verifies the session/source/version.
        private const val REQUEST_SAVE_STAGED = 1205
        private const val MAX_STAGED_FILE_BYTES = 128L * 1024 * 1024
        // 4 MiB was the v1 JSON envelope's limit. R3/E1 account-package zips use
        // the same explicit-save bridge; the Dart caller supplies the actual
        // bounded limit (at most 768 MiB for that destination type).
        private const val MAX_BACKUP_BYTES = 768 * 1024 * 1024
        private const val MAX_VRM_BYTES = 128L * 1024 * 1024
        // The Live2D archive picker accepts ZIP and RAR; the extractor decides by content, never
        // by the provider's MIME type or the file name.
        private val LIVE2D_ARCHIVE_MIME_TYPES = arrayOf(
            "application/zip",
            "application/x-zip-compressed",
            "application/vnd.rar",
            "application/x-rar-compressed",
            "application/x-rar",
        )
        private val VRM_MIME_TYPES = arrayOf(
            "model/gltf-binary",
            "model/gltf+json",
            "application/octet-stream",
            "application/x-vrm",
            "application/x-vrm-model",
        )
        // Destination type for the explicit local file save. Backups stay JSON;
        // the creative share image overrides it with image/png.
        private const val DEFAULT_SAVE_MIME = "application/json"
        private val SUPPORTED_SAVE_MIMES = setOf(
            "application/json",
            "image/png",
            // R3/E1: one complete account package zip.
            "application/zip",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        )
        // Serialize read/replace/delete across Activity recreation, including
        // Keystore key creation. Tasks access app-private storage only.
        private val privateAiVaultExecutor = Executors.newSingleThreadExecutor()
    }

    private val privateAiVault by lazy { PrivateAiVault(applicationContext) }

    private lateinit var channel: MethodChannel
    private lateinit var voiceCallChannel: MethodChannel
    private var officialRuntimeChannel: OfficialRuntimeChannel? = null
    private var agentTaskRecoveryChannel: AgentTaskRecoveryChannel? = null
    private var pushChannel: PushChannel? = null
    private var pendingRecordPermissionResult: MethodChannel.Result? = null
    private var pendingCameraPermissionResult: MethodChannel.Result? = null
    private val voiceCallMedia by lazy {
        VoiceCallMedia(applicationContext) { method, payload ->
            mainHandler.post {
                if (::voiceCallChannel.isInitialized) voiceCallChannel.invokeMethod(method, payload)
            }
        }
    }
    private lateinit var pinStore: PinStore
    private var pendingShare: Map<String, Any?>? = null
    private var pendingNotificationTarget: Map<String, Any?>? = null
    private var pendingFileResult: MethodChannel.Result? = null
    private var pendingStagedSaveResult: MethodChannel.Result? = null
    private var pendingStagedSaveFile: File? = null
    private var pendingStagedSaveName: String? = null
    private var pendingStagedSaveBytes: Long = 0
    private var pendingStagedSaveUri: Uri? = null
    private var pendingStagedSaveHandle: String? = null
    private var pendingStagedSaveCopying = false
    private var pendingBackupResult: MethodChannel.Result? = null
    private var pendingBackupBytes: ByteArray? = null
    private var pendingBackupName: String? = null
    private val filePickerExecutor = Executors.newSingleThreadExecutor()
    private var authenticated = false
    private var biometricResult: MethodChannel.Result? = null
    private var biometricCancellation: CancellationSignal? = null
    private var live2dZipResult: MethodChannel.Result? = null
    private var live2dZipWorker: Thread? = null
    private var vrmPickResult: MethodChannel.Result? = null
    private var vrmPickWorker: Thread? = null
    private var rarExtractWorker: Thread? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var voiceActivityResumed = false
    private val voiceRecorder by lazy { VoiceRecorder() }
    private var pendingVoiceStartResult: MethodChannel.Result? = null
    private val voicePlayback by lazy {
        VoiceMessagePlayback(this) { method, payload ->
            if (::channel.isInitialized) channel.invokeMethod(method, payload)
        }
    }
    private val appUpdateInstaller by lazy { AppUpdateInstaller(this) }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        flutterEngine.plugins.add(Live2DViewPlugin())
        flutterEngine.plugins.add(VrmViewPlugin())
        flutterEngine.plugins.add(PluginWebViewPlugin())
        flutterEngine.plugins.add(OfficialWebViewPlugin())
        flutterEngine.plugins.add(SplashVideoPlugin())
        pinStore = PinStore(this)
        pendingShare = readShare(intent)
        pendingNotificationTarget = readNotificationTarget(intent)
        // Private DSH builds inject their real runtime driver before the
        // official runtime channel obtains the process-wide host. Public builds
        // compile a no-op here and keep UnavailableOfficialRuntimeDriver.
        OfficialRuntimeIntegration.install(applicationContext)
        officialRuntimeChannel?.detach()
        officialRuntimeChannel = OfficialRuntimeChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            applicationContext,
        ).also { it.attach() }
        agentTaskRecoveryChannel?.detach()
        agentTaskRecoveryChannel = AgentTaskRecoveryChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            applicationContext,
        ).also { it.attach() }
        // R3/G5: (re)ensure the periodic compensation work only when this device
        // has G5 state; it never starts DSH.
        AgentTaskRecoveryScheduler.syncIfNeeded(applicationContext)
        // R3/N2: the push bridge carries the neutral binding/snapshot and the
        // pending worker receipts/hints. No vendor push SDK is linked in yet,
        // so channelState reports unavailable; the seam is wired.
        pushChannel?.detach()
        pushChannel = PushChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            applicationContext,
        ).also { it.attach() }
        PushRecoveryScheduler.syncIfNeeded(applicationContext)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jingyu/platform")
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "initialize" -> {
                        result.success(mapOf(
                            "platform" to "android",
                            "voicePlaybackEpoch" to voicePlayback.epoch,
                            "voicePlaybackResumed" to voicePlayback.resumed,
                            "notificationPermission" to ShellNotifications.allowed(this),
                            "notificationConversationId" to pendingNotificationTarget?.get("conversationId"),
                            "notificationTarget" to pendingNotificationTarget,
                            "notificationTargetKind" to pendingNotificationTarget?.get("targetKind"),
                            "biometricAvailable" to biometricAvailable(),
                            "pendingShare" to pendingShare
                        ))
                        pendingShare = null
                        pendingNotificationTarget = null
                        if (Build.VERSION.SDK_INT >= 33 && !ShellNotifications.allowed(this)) {
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1101)
                        }
                    }
                    "getDataDirectory" -> result.success(filesDir.absolutePath)
                    "getLocalModelDirectory" -> result.success(localModelDirectory().absolutePath)
                    "getLocalModelFreeSpace" -> result.success(StatFs(localModelDirectory().absolutePath).availableBytes)
                    "getAppVersion" -> result.success(appUpdateInstaller.version())
                    "getAppUpdateDirectory" -> result.success(appUpdateInstaller.downloadDirectory().absolutePath)
                    "getAppUpdateFreeSpace" -> result.success(appUpdateInstaller.freeSpaceBytes())
                    "canInstallPackages" -> result.success(appUpdateInstaller.canInstallPackages())
                    "openInstallPackagesSettings" -> result.success(appUpdateInstaller.openInstallSettings())
                    "installApk" -> result.success(appUpdateInstaller.install(call.argument<String>("path") ?: ""))
                    "getLive2DPreviewDirectory" -> result.success(Live2DZipCache.previewDirectory(cacheDir).absolutePath)
                    "pickLive2DZip" -> pickLive2DZip(result)
                    "pickVrmFile" -> pickVrmFile(result)
                    "extractLive2DRar" -> extractLive2DRar(call, result)
                    "readPrivateAiVault", "writePrivateAiVault", "removePrivateAiVault" ->
                        handlePrivateAiVault(call, result)
                    "playVoiceMessage" -> {
                        val id = call.argument<Number>("requestId")?.toLong()
                        val epoch = call.argument<Number>("epoch")?.toLong()
                        val bytes = call.argument<ByteArray>("bytes")
                        if (id == null || epoch == null || bytes == null ||
                            (pinStore.hasPin() && !authenticated)
                        ) {
                            result.success(false)
                        } else {
                            voicePlayback.play(id, epoch, bytes, result)
                        }
                    }
                    "stopVoiceMessage" -> {
                        call.argument<Number>("requestId")?.toLong()?.let { voicePlayback.stop(it) }
                        result.success(null)
                    }
                    "startVoiceRecording" -> startVoiceRecording(result)
                    "stopVoiceRecording" -> result.success(voiceRecorder.stop())
                    "cancelVoiceRecording" -> {
                        voiceRecorder.cancel()
                        result.success(null)
                    }
                    "storeSession" -> {
                        pinStore.storeSession(call.argument<String>("json") ?: error("Session JSON required"))
                        result.success(null)
                    }
                    "readSession" -> result.success(pinStore.readSession())
                    "clearSession" -> {
                        authenticated = false
                        voicePlayback.invalidate()
                        cancelBiometric()
                        pinStore.clearSession()
                        stopService(Intent(this, KeepAliveService::class.java))
                        // S1 message rows are per-conversation content: a
                        // logout must not leave a preview on the lock screen.
                        MessageNotifications.cancelAll(this)
                        // R3/N2: clear the push binding/snapshot/pending worker
                        // receipts and the scheduled compensation work too; an
                        // unauthenticated device keeps no old-account push state.
                        PushStateCleaner.clear(this)
                        result.success(null)
                    }
                    "hasPin" -> result.success(pinStore.hasPin())
                    "configurePin" -> {
                        if (pinStore.hasPin() && !authenticated) {
                            result.error("locked", "Unlock before changing the PIN", null)
                        } else {
                            pinStore.configure(call.argument<String>("pin") ?: "")
                            authenticated = true
                            result.success(null)
                        }
                    }
                    "unlockPin" -> {
                        authenticated = pinStore.verify(call.argument<String>("pin") ?: "")
                        result.success(authenticated)
                    }
                    "unlockBiometric" -> unlockBiometric(result)
                    "removePin" -> {
                        if (pinStore.hasPin() && !authenticated) {
                            result.error("locked", "Unlock before removing the PIN", null)
                        } else {
                            pinStore.remove()
                            authenticated = false
                            result.success(null)
                        }
                    }
                    "lock", "logout" -> {
                        authenticated = false
                        voicePlayback.invalidate()
                        cancelBiometric()
                        result.success(null)
                    }
                    "setForegroundService" -> {
                        val service = Intent(this, KeepAliveService::class.java)
                        if (call.argument<Boolean>("enabled") == true) {
                            if (Build.VERSION.SDK_INT >= 26) startForegroundService(service)
                            else startService(service)
                        } else stopService(service)
                        result.success(true)
                    }
                    "showMessageNotification" -> {
                        val conversationId = call.argument<String>("conversationId")
                        val title = call.argument<String>("title")
                        val body = call.argument<String>("body")
                        val unread = call.argument<Int>("unreadCount") ?: 1
                        val channel = call.argument<String>("channel")
                        val intentKey = call.argument<String>("intentKey") ?: ""
                        val revision = call.argument<Int>("revision") ?: 0
                        val accountId = call.argument<String>("accountId") ?: ""
                        val messageId = call.argument<String>("messageId") ?: ""
                        val seq = call.argument<Int>("seq") ?: 0
                        val silent = call.argument<Boolean>("silent") ?: false
                        if (!MessageNotificationWire.isValidConversationId(conversationId) ||
                            !MessageNotificationWire.isValidChannel(channel) ||
                            !MessageNotificationWire.isValidIntentKey(intentKey) ||
                            revision < 0 ||
                            title == null || body == null
                        ) {
                            result.error("invalid_arguments", "Invalid message notification arguments", null)
                        } else {
                            result.success(
                                MessageNotifications.show(
                                    this,
                                    conversationId!!,
                                    title,
                                    body,
                                    unread,
                                    channel ?: MessageNotificationWire.NORMAL,
                                    intentKey,
                                    revision,
                                    accountId,
                                    messageId,
                                    seq,
                                    silent,
                                ),
                            )
                        }
                    }
                    // R3/N2: verified variant. It reports why the row was or
                    // was not displayed (posted/duplicate/denied/channel_disabled/
                    // invalid/submitted/failed); only `posted` (active row
                    // confirmed via NotificationManager.activeNotifications) is
                    // displayed evidence. The S1 boolean method above stays
                    // compatible and delegates to the same implementation.
                    "showMessageNotificationVerified" -> {
                        val conversationId = call.argument<String>("conversationId")
                        val title = call.argument<String>("title")
                        val body = call.argument<String>("body")
                        val unread = call.argument<Int>("unreadCount") ?: 1
                        val channel = call.argument<String>("channel")
                        val intentKey = call.argument<String>("intentKey") ?: ""
                        val revision = call.argument<Int>("revision") ?: 0
                        val accountId = call.argument<String>("accountId") ?: ""
                        val messageId = call.argument<String>("messageId") ?: ""
                        val seq = call.argument<Int>("seq") ?: 0
                        val silent = call.argument<Boolean>("silent") ?: false
                        val base = mapOf(
                            "conversationId" to conversationId,
                            "intentKey" to intentKey,
                            "revision" to revision,
                        )
                        if (conversationId == null ||
                            title == null ||
                            body == null ||
                            !MessageNotificationWire.isValidConversationId(conversationId) ||
                            !MessageNotificationWire.isValidChannel(channel) ||
                            !MessageNotificationWire.isValidIntentKey(intentKey) ||
                            revision < 0
                        ) {
                            result.success(base + mapOf("status" to PushShowResult.INVALID.wire))
                        } else {
                            val status = MessageNotifications.showVerified(
                                this,
                                conversationId,
                                title,
                                body,
                                unread,
                                channel ?: MessageNotificationWire.NORMAL,
                                intentKey,
                                revision,
                                accountId,
                                messageId,
                                seq,
                                silent,
                            )
                            result.success(base + mapOf("status" to status.wire))
                        }
                    }
                    "cancelMessageNotifications" -> {
                        val conversationId = call.argument<String>("conversationId")
                        val channel = call.argument<String>("channel")
                        if (conversationId != null &&
                            !MessageNotificationWire.isValidConversationId(conversationId)
                        ) {
                            result.error("invalid_arguments", "Invalid conversation id", null)
                        } else if (channel != null && !MessageNotificationWire.isValidChannel(channel)) {
                            result.error("invalid_arguments", "Invalid notification channel", null)
                        } else {
                            if (conversationId == null) {
                                MessageNotifications.cancelAll(this)
                            } else {
                                MessageNotifications.cancel(this, conversationId, channel)
                            }
                            result.success(null)
                        }
                    }
                    "listActiveMessageNotifications" ->
                        result.success(MessageNotifications.activeConversationIds(this))
                    "setMissedCall" -> {
                        CallTimeoutReceiver.update(
                            this,
                            call.argument<String>("callId") ?: "",
                            call.argument<String>("callerName") ?: "来电",
                            call.argument<String>("state") ?: "ringing",
                            call.argument<Boolean>("hidePreview") ?: true
                        )
                        result.success(true)
                    }
                    "pickAttachment" -> {
                        if (pendingFileResult != null || pendingBackupResult != null || stagedSaveBusy()) {
                            result.error("busy", "A file dialog is already open", null)
                        } else {
                            val kind = call.argument<String>("kind")
                            if (kind != "image" && kind != "file") {
                                result.error("invalid_arguments", "Unsupported attachment kind", null)
                            } else {
                                pendingFileResult = result
                                // Optional destination-type narrowing (R3/E1 PR2 recovery
                                // opens a v2 account package zip). Existing callers send no
                                // mime and keep the historical image/* and */* behavior.
                                val requestedMime = call.argument<String>("mime")
                                val mime = requestedMime?.takeIf {
                                    it.length <= 129 &&
                                        it.isNotEmpty() &&
                                        it.none { ch -> ch.isISOControl() }
                                }
                                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                                    addCategory(Intent.CATEGORY_OPENABLE)
                                    type = when {
                                        mime != null -> mime
                                        kind == "image" -> "image/*"
                                        else -> "*/*"
                                    }
                                    if (mime != null) {
                                        putExtra(Intent.EXTRA_MIME_TYPES, arrayOf(mime))
                                    }
                                }
                                try {
                                    startActivityForResult(intent, REQUEST_PICK_ATTACHMENT)
                                } catch (error: Exception) {
                                    pendingFileResult = null
                                    result.error("pick_failed", "Cannot open file picker", null)
                                }
                            }
                        }
                    }
                    "saveBackupFile" -> {
                        if (pendingFileResult != null || pendingBackupResult != null || stagedSaveBusy()) {
                            result.error("busy", "A file dialog is already open", null)
                        } else {
                            val bytes = call.argument<ByteArray>("bytes")
                            val maxBytes = call.argument<Int>("maxBytes")
                            // Optional destination type: existing backup/image callers
                            // keep JSON/PNG; plugin documents may use the three OOXML
                            // types. Anything else is rejected before reaching the picker.
                            val requestedMime = call.argument<String>("mime") ?: DEFAULT_SAVE_MIME
                            val mime = requestedMime.takeIf { it in SUPPORTED_SAVE_MIMES }
                            // The title must end with the destination type's own extension.
                            // Otherwise the provider appends a second one (the share image
                            // used to save as "鲸言鲸语-分享图.png.json.png").
                            val suggestedName = mime?.let {
                                SaveFileName.sanitize(call.argument<String>("suggestedName"), it)
                            }
                            if (mime == null || suggestedName == null || bytes == null || bytes.isEmpty() || maxBytes == null || maxBytes <= 0 || maxBytes > MAX_BACKUP_BYTES) {
                                result.error("invalid_arguments", "Backup name, bytes, a valid mime and a valid limit are required", null)
                            } else if (bytes.size > maxBytes) {
                                result.error("invalid_arguments", "Backup exceeds the requested byte limit", null)
                            } else {
                                pendingBackupResult = result
                                pendingBackupBytes = bytes
                                pendingBackupName = suggestedName
                                val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                                    addCategory(Intent.CATEGORY_OPENABLE)
                                    type = mime
                                    putExtra(Intent.EXTRA_TITLE, suggestedName)
                                }
                                try {
                                    startActivityForResult(intent, REQUEST_SAVE_BACKUP)
                                } catch (error: Exception) {
                                    pendingBackupResult = null
                                    pendingBackupBytes = null
                                    pendingBackupName = null
                                    result.error("save_failed", "Cannot open save dialog", null)
                                }
                            }
                        }
                    }
                    // R3/A3 phase 1: choose one destination through the system document
                    // picker and return an opaque handle. No bytes are copied until Dart
                    // re-verifies the current account, source permission and version.
                    "pickStagedSaveDestination" -> {
                        if (pendingFileResult != null || pendingBackupResult != null || stagedSaveBusy()) {
                            result.error("busy", "A file dialog is already open", null)
                        } else {
                            val file = try {
                                resolveStagedFile(call.argument<String>("path"))
                            } catch (error: Exception) {
                                null
                            }
                            val name = StagedFilePolicy.sanitizeDisplayName(call.argument<String>("suggestedName"))
                            val mime = StagedFilePolicy.normalizeMime(call.argument<String>("mime"))
                            val length = file?.length() ?: -1L
                            if (file == null || name == null || length < 1L || length > MAX_STAGED_FILE_BYTES) {
                                result.error("invalid_arguments", "Staged file, name and MIME are required", null)
                            } else {
                                pendingStagedSaveResult = result
                                pendingStagedSaveFile = file
                                pendingStagedSaveName = name
                                pendingStagedSaveBytes = length
                                pendingStagedSaveUri = null
                                pendingStagedSaveHandle = null
                                pendingStagedSaveCopying = false
                                val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                                    addCategory(Intent.CATEGORY_OPENABLE)
                                    type = mime
                                    putExtra(Intent.EXTRA_TITLE, name)
                                }
                                try {
                                    startActivityForResult(intent, REQUEST_SAVE_STAGED)
                                } catch (error: Exception) {
                                    clearPendingStagedSave()
                                    result.error("save_unavailable", "Cannot open save dialog", null)
                                }
                            }
                        }
                    }
                    // R3/A3 phase 2: after Dart has re-verified the session/source/version,
                    // stream the verified staging file to the chosen document. The whole file
                    // never crosses the MethodChannel.
                    "completeStagedSave" -> {
                        val handle = call.argument<String>("handle")
                        val expectedHandle = pendingStagedSaveHandle
                        val uri = pendingStagedSaveUri
                        val source = pendingStagedSaveFile
                        val name = pendingStagedSaveName
                        val expectedBytes = pendingStagedSaveBytes
                        if (!StagedFilePolicy.isHandle(handle) ||
                            expectedHandle == null ||
                            handle != expectedHandle ||
                            uri == null ||
                            source == null ||
                            name == null ||
                            pendingStagedSaveCopying ||
                            pendingStagedSaveResult != null) {
                            result.error("save_failed", "Save destination is no longer available", null)
                        } else {
                            pendingStagedSaveCopying = true
                            filePickerExecutor.execute {
                                try {
                                    // Re-resolve at copy time: the source must still be the same
                                    // app-private, verified staging file with unchanged length.
                                    val current = resolveStagedFile(source.absolutePath)
                                        ?: error("Staged file is no longer available")
                                    if (current.length() != expectedBytes) error("Staged file changed")
                                    var copied = 0L
                                    val output = contentResolver.openOutputStream(uri, "wt")
                                        ?: error("Cannot open save destination")
                                    current.inputStream().use { input ->
                                        output.use { target ->
                                            val buffer = ByteArray(64 * 1024)
                                            while (true) {
                                                val read = input.read(buffer)
                                                if (read <= 0) break
                                                target.write(buffer, 0, read)
                                                copied += read
                                            }
                                            target.flush()
                                        }
                                    }
                                    if (copied != expectedBytes) error("Saved size does not match")
                                    val providedName = contentResolver.query(
                                        uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null
                                    )?.use { cursor ->
                                        if (cursor.moveToFirst()) cursor.getString(0) else null
                                    }
                                    val actualName = safeDisplayName(providedName) ?: name
                                    val writtenBytes = contentResolver.openFileDescriptor(uri, "r")
                                        ?.use { descriptor -> descriptor.statSize }
                                        ?.takeIf { it == expectedBytes }
                                        ?: error("Save destination size does not match")
                                    runOnUiThread {
                                        if (!isDestroyed) {
                                            clearPendingStagedSave()
                                            result.success(mapOf("name" to actualName, "bytes" to writtenBytes.toInt()))
                                        }
                                    }
                                } catch (error: Exception) {
                                    // A failed/partial document is never reported as success and
                                    // is removed as this attempt's residue (best effort).
                                    deleteStagedSaveDestination(uri)
                                    runOnUiThread {
                                        if (!isDestroyed) {
                                            clearPendingStagedSave()
                                            result.error("save_failed", "Cannot save staged file", null)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    // R3/A3: drop a chosen destination (e.g. account switched or permission
                    // revoked while the picker was open) and remove its empty document.
                    "cancelStagedSave" -> {
                        val handle = call.argument<String>("handle")
                        val expectedHandle = pendingStagedSaveHandle
                        if (!StagedFilePolicy.isHandle(handle) ||
                            expectedHandle == null ||
                            handle != expectedHandle ||
                            pendingStagedSaveCopying ||
                            pendingStagedSaveResult != null) {
                            result.success(false)
                        } else {
                            val uri = pendingStagedSaveUri
                            clearPendingStagedSave()
                            result.success(deleteStagedSaveDestination(uri))
                        }
                    }
                    // R3/A3: share one verified staged file through FileProvider with a
                    // temporary read grant and the system share sheet.
                    "shareStagedFile" -> {
                        val file = try {
                            resolveStagedFile(call.argument<String>("path"))
                        } catch (error: Exception) {
                            null
                        }
                        val name = StagedFilePolicy.sanitizeDisplayName(call.argument<String>("suggestedName"))
                        val mime = StagedFilePolicy.normalizeMime(call.argument<String>("mime"))
                        if (file == null || name == null) {
                            result.error("invalid_arguments", "Staged file and name are required", null)
                        } else {
                            try {
                                val uri = FileProvider.getUriForFile(
                                    this,
                                    "$packageName.fileprovider",
                                    file
                                )
                                val send = Intent(Intent.ACTION_SEND).apply {
                                    type = mime
                                    putExtra(Intent.EXTRA_STREAM, uri)
                                    clipData = ClipData.newUri(contentResolver, name, uri)
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                }
                                val chooser = Intent.createChooser(send, "分享").apply {
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    clipData = send.clipData
                                }
                                startActivity(chooser)
                                result.success(true)
                            } catch (error: ActivityNotFoundException) {
                                result.error("share_unavailable", "No app can receive this file", null)
                            } catch (error: IllegalArgumentException) {
                                result.error("share_failed", "Cannot share staged file", null)
                            }
                        }
                    }
                    "showShare" -> {
                        val text = call.argument<String>("text") ?: ""
                        require(text.isNotBlank()) { "Share text is required" }
                        startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
                            type = "text/plain"
                            putExtra(Intent.EXTRA_TEXT, text)
                            putExtra(Intent.EXTRA_SUBJECT, call.argument<String>("subject"))
                        }, "分享"))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error("platform_error", error.message, null)
            }
        }
        // 阶段七：1v1 通话的原生采集与按需相机（不播放任何声音）。
        voiceCallChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jingyu/voice_call")
        voiceCallChannel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "startCapture" -> startVoiceCapture(result)
                    "stopCapture" -> {
                        voiceCallMedia.stopCapture()
                        result.success(null)
                    }
                    "captureVisionFrame" -> captureVisionFrame(result)
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                result.error("voice_call_error", "Voice call media operation failed", null)
            }
        }
    }

private fun startVoiceCapture(result: MethodChannel.Result) {
        if (pendingRecordPermissionResult != null) {
            result.success(mapOf("ok" to false, "reason" to "busy"))
            return
        }
        if (hasPermission(Manifest.permission.RECORD_AUDIO)) {
            val started = voiceCallMedia.startCapture()
            result.success(mapOf("ok" to started, "reason" to if (started) "started" else "unavailable"))
            return
        }
        pendingRecordPermissionResult = result
        requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQUEST_RECORD_AUDIO)
    }

    private fun captureVisionFrame(result: MethodChannel.Result) {
        if (pendingCameraPermissionResult != null) {
            result.success(mapOf("ok" to false, "reason" to "busy"))
            return
        }
        if (hasPermission(Manifest.permission.CAMERA)) {
            runVisionCapture(result)
            return
        }
        pendingCameraPermissionResult = result
        requestPermissions(arrayOf(Manifest.permission.CAMERA), REQUEST_CAMERA)
    }

    private fun runVisionCapture(result: MethodChannel.Result) {
        voiceCallMedia.captureVisionFrame { payload ->
            mainHandler.post { if (!isDestroyed) result.success(payload) }
        }
    }

    private fun localModelDirectory(): File {
        val directory = File(noBackupFilesDir, "local-models")
        if (!directory.isDirectory && !directory.mkdirs()) {
            throw IOException("Cannot create the local model directory")
        }
        return directory
    }

    private fun hasPermission(permission: String): Boolean =
        checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun startVoiceRecording(result: MethodChannel.Result) {
        if (pendingVoiceStartResult != null) {
            result.error("busy", "A recording start is already pending", null)
            return
        }
        if (Build.VERSION.SDK_INT >= 23 &&
            checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED
        ) {
            pendingVoiceStartResult = result
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQUEST_VOICE_RECORD)
            return
        }
        result.success(voiceRecorder.start())
    }
    private fun handlePrivateAiVault(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val scope = arguments?.get("scope") as? String
        val isWrite = call.method == "writePrivateAiVault"
        val bytes = arguments?.get("bytes") as? ByteArray
        if (scope == null || !PrivateAiVault.isScope(scope) ||
            (isWrite && (bytes == null || bytes.size !in 1..PrivateAiVault.MAX_RECORD_BYTES))
        ) {
            result.error("private_ai_vault_error", "Invalid private AI vault arguments", null)
            return
        }
        privateAiVaultExecutor.execute {
            try {
                val value = when (call.method) {
                    "readPrivateAiVault" -> privateAiVault.read(scope)
                    "writePrivateAiVault" -> {
                        privateAiVault.write(scope, checkNotNull(bytes))
                        null
                    }
                    else -> {
                        privateAiVault.remove(scope)
                        null
                    }
                }
                runOnUiThread { if (!isDestroyed) result.success(value) }
            } catch (_: Exception) {
                runOnUiThread {
                    if (!isDestroyed) {
                        result.error("private_ai_vault_error", "Private AI vault operation failed", null)
                    }
                }
            } finally {
                if (isWrite) bytes?.fill(0)
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == PICK_LIVE2D_ZIP_REQUEST) {
            finishLive2DZipPick(resultCode, data)
            return
        }
        if (requestCode == PICK_VRM_REQUEST) {
            finishVrmPick(resultCode, data)
            return
        }
        if (requestCode == REQUEST_SAVE_STAGED) {
            finishSaveStaged(resultCode, data)
            return
        }
        if (requestCode == REQUEST_SAVE_BACKUP) {
            finishSaveBackup(resultCode, data)
            return
        }
        if (requestCode != REQUEST_PICK_ATTACHMENT) return
        val result = pendingFileResult ?: return
        pendingFileResult = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        if (uri.scheme != "content") {
            result.error("pick_failed", "Selected file is unavailable", null)
            return
        }
        filePickerExecutor.execute {
            try {
                val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                    ?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null }
                val mime = contentResolver.getType(uri)
                val picked = copyPickedFile(uri)
                runOnUiThread {
                    if (isDestroyed) {
                        picked.delete()
                    } else {
                        result.success(mapOf(
                            "path" to picked.absolutePath,
                            "name" to (name ?: "附件"),
                            "mime" to mime,
                            "temporary" to true
                        ))
                    }
                }
            } catch (error: Exception) {
                runOnUiThread {
                    if (!isDestroyed) result.error("pick_failed", "Selected file is unavailable", null)
                }
            }
        }
    }

    private fun finishSaveBackup(resultCode: Int, data: Intent?) {
        val result = pendingBackupResult ?: return
        val bytes = pendingBackupBytes
        val name = pendingBackupName
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) {
            clearPendingBackup()
            result.success(null)
            return
        }
        if (uri.scheme != "content" || bytes == null || name == null) {
            clearPendingBackup()
            result.error("save_failed", "Backup destination is unavailable", null)
            return
        }
        filePickerExecutor.execute {
            try {
                val output = contentResolver.openOutputStream(uri, "wt")
                    ?: error("Cannot open backup destination")
                output.use { stream ->
                    stream.write(bytes)
                    stream.flush()
                }
                // The user may have renamed the document or the provider may
                // dedupe it; report what the destination actually says, and
                // report the destination's real length rather than the input.
                // Display-only: keep the provider's name when it is a safe
                // basename, otherwise fall back to the sanitized suggestion.
                val providedName = contentResolver.query(
                    uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null
                )?.use { cursor ->
                    if (cursor.moveToFirst()) cursor.getString(0) else null
                }
                val actualName = safeDisplayName(providedName) ?: name
                val writtenBytes = contentResolver.openFileDescriptor(uri, "r")
                    ?.use { descriptor -> descriptor.statSize }
                    ?.takeIf { it == bytes.size.toLong() }
                    ?.toInt()
                    ?: error("Backup destination size does not match")
                runOnUiThread {
                    if (!isDestroyed) {
                        clearPendingBackup()
                        result.success(mapOf("name" to actualName, "bytes" to writtenBytes))
                    }
                }
            } catch (error: Exception) {
                // A failed/partial document is not success. Do not delete the
                // user's chosen destination; it may have held an older file.
                runOnUiThread {
                    if (!isDestroyed) {
                        clearPendingBackup()
                        result.error("save_failed", "Cannot save backup file", null)
                    }
                }
            }
        }
    }

    // R3/A3: the picker returned. Hand Dart an opaque handle; it must re-verify the
    // current account, source permission and download version before any copy.
    private fun finishSaveStaged(resultCode: Int, data: Intent?) {
        val result = pendingStagedSaveResult ?: return
        pendingStagedSaveResult = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) {
            clearPendingStagedSave()
            result.success(null)
            return
        }
        if (uri.scheme != "content" || pendingStagedSaveFile == null || pendingStagedSaveName == null) {
            clearPendingStagedSave()
            result.error("save_failed", "Save destination is unavailable", null)
            return
        }
        val handle = UUID.randomUUID().toString().replace("-", "")
        pendingStagedSaveUri = uri
        pendingStagedSaveHandle = handle
        result.success(handle)
    }

    private fun stagedSaveBusy(): Boolean =
        pendingStagedSaveResult != null || pendingStagedSaveHandle != null || pendingStagedSaveCopying

    private fun clearPendingStagedSave() {
        pendingStagedSaveResult = null
        pendingStagedSaveFile = null
        pendingStagedSaveName = null
        pendingStagedSaveBytes = 0
        pendingStagedSaveUri = null
        pendingStagedSaveHandle = null
        pendingStagedSaveCopying = false
    }

    // Best-effort removal of the document this save attempt created. Returns true when
    // there is nothing left to clean (no URI, or the provider confirmed deletion).
    private fun deleteStagedSaveDestination(uri: Uri?): Boolean {
        if (uri == null) return true
        return try {
            if (DocumentsContract.isDocumentUri(this, uri)) {
                DocumentsContract.deleteDocument(contentResolver, uri)
            } else {
                contentResolver.delete(uri, null, null) > 0
            }
        } catch (_: Exception) {
            try {
                contentResolver.delete(uri, null, null) > 0
            } catch (_: Exception) {
                false
            }
        }
    }

    private fun canonicalOrNull(file: File): File? = try {
        file.canonicalFile
    } catch (error: IOException) {
        null
    }

    // Only app-private ContentDownloader staging files may be saved or shared:
    // canonical path under filesDir/cacheDir `content_refs/` and a name of the
    // form v<version>-<sha256>. Symlinks/`..` cannot escape the staging root.
    private fun resolveStagedFile(rawPath: String?): File? {
        if (rawPath.isNullOrEmpty() || rawPath.length > 1024 || rawPath.contains('\u0000')) return null
        val file = File(rawPath)
        if (!file.isAbsolute) return null
        val canonical = canonicalOrNull(file) ?: return null
        val inside = listOf(
            File(filesDir, "content_refs"),
            File(cacheDir, "content_refs")
        ).any { root ->
            val rootCanonical = canonicalOrNull(root) ?: return@any false
            canonical.path.startsWith(rootCanonical.path + File.separator)
        }
        if (!inside || !canonical.isFile || !StagedFilePolicy.isStagedFileName(canonical.name)) return null
        val length = try {
            canonical.length()
        } catch (error: IOException) {
            return null
        }
        if (length < 1L || length > MAX_STAGED_FILE_BYTES) return null
        return canonical
    }

    private fun clearPendingBackup() {
        pendingBackupResult = null
        pendingBackupBytes = null
        pendingBackupName = null
    }

    /// Display-only basename: no path separators or control characters, no
    /// extension rewriting, so it matches what the provider actually stored.
    private fun safeDisplayName(raw: String?): String? {
        val base = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val basename = base.substringAfterLast('/').substringAfterLast('\\').trim()
        val cleaned = basename.filter { it.code >= 32 && it.code != 127 }.trim()
        if (cleaned.isEmpty() || cleaned.length > 200) return null
        return cleaned
    }

    private fun copyPickedFile(uri: Uri): File {
        val folder = File(cacheDir, "picked-attachments")
        require(folder.isDirectory || folder.mkdirs()) { "Cannot create attachment cache" }
        val destination = File(folder, UUID.randomUUID().toString())
        val input = contentResolver.openInputStream(uri) ?: error("Cannot read selected file")
        var total = 0L
        try {
            input.use { source ->
                destination.outputStream().use { target ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        if (Thread.currentThread().isInterrupted) throw InterruptedException()
                        val count = source.read(buffer)
                        if (count < 0) break
                        total += count
                        if (total > 128L * 1024 * 1024) {
                            throw IllegalArgumentException("Selected file is too large")
                        }
                        target.write(buffer, 0, count)
                    }
                }
            }
        } catch (error: Exception) {
            destination.delete()
            throw error
        }
        return destination
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        readNotificationTarget(intent)?.let { target ->
            if (::channel.isInitialized) {
                channel.invokeMethod("notificationConversation", target)
            } else {
                pendingNotificationTarget = target
            }
        }
        readShare(intent)?.let { share ->
            if (::channel.isInitialized) channel.invokeMethod("shareReceived", share)
            else pendingShare = share
        }
    }

    /**
     * Consumes a message-notification tap exactly once; the extras are removed.
     *
     * R3/N1: besides the conversation the tap carries the product channel, the
     * owning account and the message identity used for click-to-locate. Every
     * optional field is bounded and fails closed; the conversation id is the
     * only required one (older rows never carry more).
     */
    private fun readNotificationTarget(incoming: Intent?): Map<String, Any?>? {
        val intent = incoming ?: return null
        // R3/G5 task-channel row: recall the same run/schedule, never a
        // conversation. All task extras are consumed exactly once.
        val taskRowKey = intent.getStringExtra(AgentTaskNotifications.EXTRA_ROW_KEY)
        if (taskRowKey != null) {
            intent.removeExtra(AgentTaskNotifications.EXTRA_ROW_KEY)
            val rowKey = taskRowKey.takeIf { it.isNotBlank() && it.length <= 256 }
            val intentKey = boundedExtra(intent, AgentTaskNotifications.EXTRA_INTENT_KEY)
            val targetKind = boundedExtra(intent, AgentTaskNotifications.EXTRA_TARGET_KIND)
            val runId = boundedExtra(intent, AgentTaskNotifications.EXTRA_RUN_ID)
            val scheduleId = boundedExtra(intent, AgentTaskNotifications.EXTRA_SCHEDULE_ID)
            val sessionId = boundedExtra(intent, AgentTaskNotifications.EXTRA_SESSION_ID)
            val accountId = boundedExtra(intent, AgentTaskNotifications.EXTRA_ACCOUNT_ID)
            val revision = intent.getIntExtra(AgentTaskNotifications.EXTRA_REVISION, 0).coerceAtLeast(0)
            intent.removeExtra(AgentTaskNotifications.EXTRA_REVISION)
            if (rowKey == null) return null
            return mapOf(
                "conversationId" to "",
                "channel" to "task",
                "accountId" to accountId,
                "messageId" to "",
                "seq" to 0,
                "targetKind" to targetKind.ifEmpty { AgentTaskNotifications.TARGET_RUN },
                "runId" to runId,
                "scheduleId" to scheduleId,
                "sessionId" to sessionId,
                "rowKey" to rowKey,
                "intentKey" to intentKey,
                "revision" to revision,
            )
        }
        val conversationId = intent.getStringExtra(MessageNotifications.EXTRA_CONVERSATION_ID)
            ?: return null
        intent.removeExtra(MessageNotifications.EXTRA_CONVERSATION_ID)
        if (!MessageNotificationWire.isValidConversationId(conversationId)) return null
        val channel = intent.getStringExtra(MessageNotifications.EXTRA_CHANNEL)
        intent.removeExtra(MessageNotifications.EXTRA_CHANNEL)
        val accountId = boundedExtra(intent, MessageNotifications.EXTRA_ACCOUNT_ID)
        val messageId = boundedExtra(intent, MessageNotifications.EXTRA_MESSAGE_ID)
        val seq = intent.getIntExtra(MessageNotifications.EXTRA_SEQ, 0).coerceAtLeast(0)
        intent.removeExtra(MessageNotifications.EXTRA_SEQ)
        return mapOf(
            "conversationId" to conversationId,
            "channel" to channel?.takeIf(MessageNotificationWire::isValidChannel),
            "accountId" to accountId,
            "messageId" to messageId,
            "seq" to seq,
        )
    }

    private fun boundedExtra(intent: Intent, key: String): String {
        val value = intent.getStringExtra(key).orEmpty()
        intent.removeExtra(key)
        return if (value.length <= 256 && value.none { it.code < 0x20 || it.code == 0x7F }) value else ""
    }

    override fun onResume() {
        super.onResume()
        voiceActivityResumed = true
        voicePlayback.setForeground(hasWindowFocus())
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        voicePlayback.setForeground(voiceActivityResumed && hasFocus)
    }

    override fun onPause() {
        voiceActivityResumed = false
        voicePlayback.setForeground(false)
        super.onPause()
    }

    override fun onStop() {
        voicePlayback.setForeground(false)
        // 隐私优先：退到后台立即停采集（通话页重新接听/启用麦克风才恢复）。
        voiceCallMedia.stopCapture()
        voiceRecorder.cancel()
        authenticated = false
        cancelBiometric()
        super.onStop()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        voiceActivityResumed = false
        voicePlayback.setForeground(false)
        voiceCallMedia.release()
        officialRuntimeChannel?.detach()
        officialRuntimeChannel = null
        agentTaskRecoveryChannel?.detach()
        agentTaskRecoveryChannel = null
        if (::channel.isInitialized) channel.setMethodCallHandler(null)
        if (::voiceCallChannel.isInitialized) voiceCallChannel.setMethodCallHandler(null)
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun cancelBiometric() {
        val cancellation = biometricCancellation
        biometricCancellation = null
        biometricResult?.success(false)
        biometricResult = null
        cancellation?.cancel()
    }

    override fun onDestroy() {
        val pendingZip = live2dZipResult
        live2dZipResult = null
        live2dZipWorker?.interrupt()
        live2dZipWorker = null
        pendingZip?.success(null)
        val pendingVrm = vrmPickResult
        vrmPickResult = null
        vrmPickWorker?.interrupt()
        vrmPickWorker = null
        pendingVrm?.success(null)
        rarExtractWorker?.interrupt()
        rarExtractWorker = null
        voiceActivityResumed = false
        voicePlayback.setForeground(false)
        voiceRecorder.cancel()
        pendingVoiceStartResult?.success(false)
        pendingVoiceStartResult = null
        cancelBiometric()
        pendingFileResult?.success(null)
        pendingFileResult = null
        pendingBackupResult?.success(null)
        pendingBackupResult = null
        pendingBackupBytes = null
        pendingBackupName = null
        pendingStagedSaveResult?.success(null)
        if (!pendingStagedSaveCopying) {
            // A picked but not yet copied destination is this attempt's residue.
            deleteStagedSaveDestination(pendingStagedSaveUri)
        }
        clearPendingStagedSave()
        pendingRecordPermissionResult?.success(mapOf("ok" to false, "reason" to "unavailable"))
        pendingRecordPermissionResult = null
        pendingCameraPermissionResult?.success(mapOf("ok" to false, "reason" to "unavailable"))
        pendingCameraPermissionResult = null
        voiceCallMedia.release()
        filePickerExecutor.shutdownNow()
        // R3/N2: stop receiving bridge calls for this engine; durable push
        // state stays on disk for the WorkManager worker and the next session.
        pushChannel?.detach()
        pushChannel = null
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun pickLive2DZip(result: MethodChannel.Result) {
        if (live2dZipResult != null) {
            result.error("live2d_zip_busy", "A ZIP selection is already in progress", null)
            return
        }
        live2dZipResult = result
        try {
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "application/*"
                putExtra(Intent.EXTRA_MIME_TYPES, LIVE2D_ARCHIVE_MIME_TYPES)
            }, PICK_LIVE2D_ZIP_REQUEST)
        } catch (_: Exception) {
            live2dZipResult = null
            live2dZipPickFailed(result)
        }
    }

    private fun finishLive2DZipPick(resultCode: Int, data: Intent?) {
        val pending = live2dZipResult ?: return
        if (live2dZipWorker != null) return
        if (resultCode != Activity.RESULT_OK) {
            live2dZipResult = null
            pending.success(null)
            return
        }
        try {
            val uri = data?.data
            if (uri == null || uri.scheme != "content") {
                live2dZipResult = null
                live2dZipPickFailed(pending)
                return
            }
            val resolver = applicationContext.contentResolver
            val directory = cacheDir
            live2dZipWorker = Thread({
                var file: File? = null
                var tooLarge = false
                // Only labels a kept model; without it the app shows a default name.
                val name: String? = try {
                    resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                        ?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null }
                } catch (_: Exception) {
                    null
                }
                try {
                    file = Live2DZipCache.copy(directory) {
                        resolver.openInputStream(uri) ?: throw IOException()
                    }
                } catch (_: Live2DZipTooLargeException) {
                    tooLarge = true
                } catch (_: Exception) {
                    // The provider's exception can contain a URI or path; never forward it.
                }
                if (!mainHandler.post { completeLive2DZipPick(pending, file, tooLarge, name) }) {
                    file?.delete()
                }
            }, "jingyu-live2d-zip").also { it.start() }
        } catch (_: Exception) {
            live2dZipResult = null
            live2dZipPickFailed(pending)
        }
    }

    private fun completeLive2DZipPick(
        pending: MethodChannel.Result,
        file: File?,
        tooLarge: Boolean,
        name: String?,
    ) {
        if (live2dZipResult !== pending) {
            // onDestroy already cancelled the call; ownership never passed to Dart.
            file?.delete()
            return
        }
        live2dZipResult = null
        live2dZipWorker = null
        when {
            file != null -> pending.success(
                mapOf(
                    "path" to file.absolutePath,
                    "temporary" to true,
                    "name" to name,
                    // By content only: a provider's MIME type and the file name are untrusted.
                    "format" to if (RarExtractor.isRar(file)) "rar" else "zip",
                ),
            )
            tooLarge -> pending.error("live2d_zip_too_large", "Archive exceeds the 160 MiB limit", null)
            else -> live2dZipPickFailed(pending)
        }
    }

    private fun live2dZipPickFailed(result: MethodChannel.Result) {
        result.error("live2d_zip_pick_failed", "Could not open the selected archive", null)
    }

    @Suppress("DEPRECATION")
    private fun pickVrmFile(result: MethodChannel.Result) {
        if (vrmPickResult != null) {
            result.error("vrm_pick_busy", "A VRM selection is already in progress", null)
            return
        }
        vrmPickResult = result
        try {
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(Intent.EXTRA_MIME_TYPES, VRM_MIME_TYPES)
            }, PICK_VRM_REQUEST)
        } catch (_: Exception) {
            vrmPickResult = null
            result.error("vrm_pick_failed", "Could not open the file picker", null)
        }
    }

    private fun finishVrmPick(resultCode: Int, data: Intent?) {
        val pending = vrmPickResult ?: return
        if (vrmPickWorker != null) return
        if (resultCode != Activity.RESULT_OK) {
            vrmPickResult = null
            pending.success(null)
            return
        }
        try {
            val uri = data?.data
            if (uri == null || uri.scheme != "content") {
                vrmPickResult = null
                pending.error("vrm_pick_failed", "The selected file is unavailable", null)
                return
            }
            val resolver = applicationContext.contentResolver
            vrmPickWorker = Thread({
                var file: File? = null
                var tooLarge = false
                val name: String? = try {
                    resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                        ?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null }
                } catch (_: Exception) {
                    null
                }
                try {
                    file = PickedFileCache.copy(cacheDir, "vrm-import-", ".vrm", MAX_VRM_BYTES) {
                        resolver.openInputStream(uri) ?: throw IOException()
                    }
                } catch (_: PickedFileTooLargeException) {
                    tooLarge = true
                } catch (_: Exception) {
                    // A provider's message can contain a URI or path; never forward it.
                }
                if (!mainHandler.post { completeVrmPick(pending, file, tooLarge, name) }) {
                    file?.delete()
                }
            }, "jingyu-vrm-pick").also { it.start() }
        } catch (_: Exception) {
            vrmPickResult = null
            pending.error("vrm_pick_failed", "Could not open the selected file", null)
        }
    }

    private fun completeVrmPick(
        pending: MethodChannel.Result,
        file: File?,
        tooLarge: Boolean,
        name: String?,
    ) {
        if (vrmPickResult !== pending) {
            file?.delete()
            return
        }
        vrmPickResult = null
        vrmPickWorker = null
        when {
            file != null -> pending.success(
                mapOf("path" to file.absolutePath, "temporary" to true, "name" to name),
            )
            tooLarge -> pending.error("vrm_too_large", "VRM exceeds the 128 MiB limit", null)
            else -> pending.error("vrm_pick_failed", "Could not read the selected VRM", null)
        }
    }

    /**
     * Unpacks a picked Live2D RAR into a ZIP next to it, entirely on this device. The caller keeps
     * the promise that no model bytes leave the device: this method has no network path.
     */
    private fun extractLive2DRar(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (path == null) {
            result.error("invalid_arguments", "rar path is required", null)
            return
        }
        if (rarExtractWorker != null) {
            result.error("rar_busy", "A RAR extraction is already in progress", null)
            return
        }
        val importDir = try {
            PickedFileCache.directory(cacheDir)
        } catch (_: Exception) {
            result.error("rar_failed", "The import cache is unavailable", null)
            return
        }
        val source = try {
            File(path).canonicalFile
        } catch (_: IOException) {
            result.error("rar_failed", "The picked file is unavailable", null)
            return
        }
        // A picked archive lives either in the import-pick cache (VRM flow) or in the Live2D
        // preview cache (archive flow). Both are app-private and created by our own pickers.
        val roots = listOfNotNull(
            try {
                importDir.canonicalFile
            } catch (_: IOException) {
                null
            },
            try {
                File(cacheDir, "live2d-preview").canonicalFile
            } catch (_: IOException) {
                null
            },
        )
        val accepted = roots.any { root ->
            val prefix = root.path.trimEnd(File.separatorChar) + File.separatorChar
            source.path.startsWith(prefix)
        }
        if (!accepted || !source.isFile) {
            result.error("rar_failed", "The picked file is not in the import cache", null)
            return
        }
        val zip = File(importDir, "rar-${UUID.randomUUID()}.zip")
        rarExtractWorker = Thread({
            val outcome = try {
                RarExtractor.extract(source, zip)
            } catch (_: Exception) {
                RarExtractor.Result.Failed("rar_failed")
            }
            val posted = mainHandler.post {
                rarExtractWorker = null
                when (outcome) {
                    is RarExtractor.Result.Ok -> result.success(
                        mapOf(
                            "path" to outcome.zipFile.absolutePath,
                            "entries" to outcome.entries,
                            "bytes" to outcome.bytes,
                        ),
                    )
                    is RarExtractor.Result.Failed -> {
                        zip.delete()
                        result.error(outcome.code, "The RAR package was refused", null)
                    }
                }
            }
            if (!posted) {
                zip.delete()
                source.delete()
            }
        }, "jingyu-live2d-rar").also { it.start() }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQUEST_VOICE_RECORD) {
            val pending = pendingVoiceStartResult
            pendingVoiceStartResult = null
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pending?.success(if (granted) voiceRecorder.start() else false)
            return
        }
        if (requestCode == 1101 && ::channel.isInitialized) {
            channel.invokeMethod("notificationPermissionChanged", ShellNotifications.allowed(this))
            return
        }
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        if (requestCode == REQUEST_RECORD_AUDIO) {
            val pending = pendingRecordPermissionResult
            pendingRecordPermissionResult = null
            if (pending != null) {
                if (granted) {
                    val started = voiceCallMedia.startCapture()
                    pending.success(mapOf("ok" to started, "reason" to if (started) "started" else "unavailable"))
                } else {
                    pending.success(mapOf("ok" to false, "reason" to "permission_denied"))
                }
            }
            return
        }
        if (requestCode == REQUEST_CAMERA) {
            val pending = pendingCameraPermissionResult
            pendingCameraPermissionResult = null
            if (pending != null) {
                if (granted) {
                    runVisionCapture(pending)
                } else {
                    pending.success(mapOf("ok" to false, "reason" to "permission_denied"))
                }
            }
        }
    }

    private fun readShare(incoming: Intent?): Map<String, Any?>? {
        val intent = incoming ?: return null
        if (intent.action != Intent.ACTION_SEND && intent.action != Intent.ACTION_SEND_MULTIPLE) return null
        val uris = mutableListOf<Uri>()
        @Suppress("DEPRECATION")
        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            uris.addAll(intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM) ?: emptyList())
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let { uris.add(it) }
        }
        intent.clipData?.let { clip ->
            for (index in 0 until clip.itemCount) clip.getItemAt(index).uri?.let { uris.add(it) }
        }
        val readableUris = uris.distinct().filter { it.scheme == "content" }
        if (intent.flags and Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION != 0) {
            readableUris.forEach { uri ->
                try { contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
                catch (_: SecurityException) { /* Most share providers offer temporary grants only. */ }
            }
        }
        val share = mapOf(
            "text" to intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString(),
            "subject" to intent.getStringExtra(Intent.EXTRA_SUBJECT),
            "mimeType" to intent.type,
            "uris" to readableUris.map { it.toString() }
        )
        // Avoid replaying the same external share after Activity recreation.
        intent.action = Intent.ACTION_MAIN
        return share
    }

    private fun biometricAvailable(): Boolean {
        if (Build.VERSION.SDK_INT < 28) return false
        val keyguard = getSystemService(KeyguardManager::class.java)
        if (!keyguard.isDeviceSecure) return false
        return if (Build.VERSION.SDK_INT >= 29) {
            getSystemService(android.hardware.biometrics.BiometricManager::class.java)
                .canAuthenticate() == android.hardware.biometrics.BiometricManager.BIOMETRIC_SUCCESS
        } else packageManager.hasSystemFeature(PackageManager.FEATURE_FINGERPRINT)
    }

    private fun unlockBiometric(result: MethodChannel.Result) {
        if (!pinStore.hasPin() || !biometricAvailable() || Build.VERSION.SDK_INT < 28) {
            result.success(false)
            return
        }
        if (biometricResult != null) {
            result.error("busy", "Authentication already in progress", null)
            return
        }
        biometricResult = result
        val cancellation = CancellationSignal()
        biometricCancellation = cancellation
        fun complete(success: Boolean) {
            if (biometricCancellation !== cancellation) return
            authenticated = success
            biometricResult?.success(success)
            biometricResult = null
            biometricCancellation = null
        }
        BiometricPrompt.Builder(this)
            .setTitle("解锁鲸言鲸语")
            .setNegativeButton("使用 PIN", mainExecutor) { _, _ -> complete(false) }
            .build()
            .authenticate(biometricCancellation!!, mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(authResult: BiometricPrompt.AuthenticationResult) { complete(true) }
                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) { complete(false) }
            })
    }
}
