package com.jingyu.client_flutter

import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Registers the `jingyu/vrm_view` platform view (one local VRM WebView) and the
 * `jingyu/vrm_store` method channel.
 *
 * The store channel's only method, `getVrmStoreDirectory`, answers the absolute path of
 * `noBackupFilesDir/vrm` (created when missing), the root of the on-device VRM store:
 * `models/<id>/model.vrm` and `models.json` live below it. It is not on `jingyu/platform`
 * in MainActivity.kt because that channel is shared with unrelated features.
 */
class VrmViewPlugin : FlutterPlugin {
    private var storeChannel: MethodChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        binding.platformViewRegistry.registerViewFactory(
            VIEW_TYPE,
            VrmPlatformView.Factory(binding.binaryMessenger),
        )
        storeChannel = MethodChannel(binding.binaryMessenger, STORE_CHANNEL).also {
            it.setMethodCallHandler { call, result -> onStoreCall(binding.applicationContext, call, result) }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        storeChannel?.setMethodCallHandler(null)
        storeChannel = null
    }

    private fun onStoreCall(context: Context, call: MethodCall, result: MethodChannel.Result) {
        if (call.method != STORE_DIRECTORY_METHOD) {
            result.notImplemented()
            return
        }
        val root = VrmViewerRoutes.storeDirectory(context.noBackupFilesDir)
        if (root == null) {
            result.error("store_unavailable", "noBackupFilesDir/vrm could not be created", null)
        } else {
            result.success(root.path)
        }
    }

    companion object {
        const val VIEW_TYPE = "jingyu/vrm_view"
        const val STORE_CHANNEL = "jingyu/vrm_store"
        const val STORE_DIRECTORY_METHOD = "getVrmStoreDirectory"

        /** The creation argument naming the stored model file to show. */
        const val MODEL_PATH_ARG = "modelPath"

        /** The per-view method channel prefix; `attach` is the first Dart call. */
        fun channelPrefix(viewId: Int): String = "$VIEW_TYPE/$viewId"
    }
}