package com.jingyu.client_flutter

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.StatFs
import android.provider.Settings
import androidx.core.content.FileProvider
import java.io.File

/**
 * 应用内更新的 Android 端：读取已安装版本、准备 app 私有下载目录、
 * 检查"安装未知应用"授权，并把校验过的 APK 交给系统安装程序。
 *
 * 这里不做任何下载与校验（Dart 侧负责），也不静默安装：系统安装程序
 * 始终需要用户确认。APK 通过 FileProvider 以 content:// URI 交给安装器，
 * 不暴露 file:// 路径。
 */
class AppUpdateInstaller(private val activity: Activity) {

    fun version(): Map<String, Any> {
        val info = activity.packageManager.getPackageInfo(activity.packageName, 0)
        val code = if (Build.VERSION.SDK_INT >= 28) {
            info.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            info.versionCode.toLong()
        }
        return mapOf(
            "versionName" to (info.versionName ?: ""),
            "versionCode" to code
        )
    }

    fun downloadDirectory(): File {
        val base = activity.getExternalFilesDir(null) ?: activity.filesDir
        return File(base, "app-updates").apply { mkdirs() }
    }

    fun freeSpaceBytes(): Long = StatFs(downloadDirectory().absolutePath).availableBytes

    fun canInstallPackages(): Boolean =
        Build.VERSION.SDK_INT < 26 || activity.packageManager.canRequestPackageInstalls()

    fun openInstallSettings(): Boolean {
        if (Build.VERSION.SDK_INT < 26) return false
        return try {
            activity.startActivity(
                Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${activity.packageName}")
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
            true
        } catch (_: Exception) {
            false
        }
    }

    /**
     * 返回 "started" / "permission_required" / "unavailable"，
     * Dart 侧据此区分三种必须分别提示的状态。
     */
    fun install(path: String): String {
        if (!canInstallPackages()) return "permission_required"
        val file = File(path)
        if (!file.isFile || !file.canRead() || !path.endsWith(".apk")) return "unavailable"
        return try {
            val uri = FileProvider.getUriForFile(
                activity,
                "${activity.packageName}.fileprovider",
                file
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            activity.startActivity(intent)
            "started"
        } catch (_: Exception) {
            "unavailable"
        }
    }
}
