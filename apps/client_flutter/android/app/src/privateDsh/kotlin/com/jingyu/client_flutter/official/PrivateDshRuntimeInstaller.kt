package com.jingyu.client_flutter.official

import android.content.Context
import android.content.res.AssetManager
import android.os.Build
import java.io.File
import java.io.FileOutputStream
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.nio.file.Path
import java.security.MessageDigest
import io.github.ccch1mneyyy.dsh_app.runtime.AssetSeekableInputStream
import io.github.ccch1mneyyy.dsh_app.runtime.ParallelXZInputStream
import io.github.ccch1mneyyy.dsh_app.runtime.TarExtractor

internal class PrivateDshInstallException(
    val code: String,
    override val message: String,
) : IllegalStateException(message)

internal class PrivateDshCancelledException : IllegalStateException("cancelled")

/**
 * Conservative installer for a single pinned schema-1 rootfs archive.
 *
 * It never mutates a populated, non-identical rootfs: a version marker mismatch
 * or an unrecognized existing rootfs is refused without deleting anything.
 * Only our staging directory is unpacked or cleaned on an interrupted attempt.
 */
internal class PrivateDshRuntimeInstaller(private val context: Context) {
    val baseDir: File = File(context.filesDir, "private-dsh")
    val rootfs: File = File(baseDir, "rootfs")
    private val versionFile = File(baseDir, "rootfs.version")
    private val markerTmp = File(baseDir, ".rootfs.version.tmp")
    private val staging = File(baseDir, "staging")

    fun installedVersion(): String? {
        return try {
            val path = versionFile.toPath()
            if (Files.isSymbolicLink(path) || !Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) return null
            if (Files.exists(rootfs.toPath(), LinkOption.NOFOLLOW_LINKS).not()) return null
            if (Files.isSymbolicLink(rootfs.toPath())) return null
            versionFile.readText(Charsets.UTF_8).trim().ifEmpty { null }
        } catch (_: Exception) {
            null
        }
    }

    fun isCurrent(manifest: PrivateDshRuntimeManifest): Boolean {
        val installed = installedVersion() ?: return false
        return installed == manifest.runtimeVersion && completeRoot(rootfs)
    }

    fun verifyDeviceAbi(manifest: PrivateDshRuntimeManifest) {
        if (manifest.abi !in Build.SUPPORTED_ABIS) {
            throw PrivateDshInstallException(
                "unsupported_abi",
                "本安装包运行时 ABI 与当前设备不兼容",
            )
        }
    }

    fun verifyNativeLibraries() {
        val dir = context.applicationInfo.nativeLibraryDir
        val missing = REQUIRED_NATIVE_LIBS.filter { name ->
            !File(dir, name).isFile
        }
        if (missing.isNotEmpty()) {
            throw PrivateDshInstallException(
                "native_runtime_missing",
                "安装包缺少 DSH 原生执行器",
            )
        }
    }

    @Synchronized
    fun install(
        manifest: PrivateDshRuntimeManifest,
        onProgress: (done: Long, total: Long) -> Unit = { _, _ -> },
        isCancelled: () -> Boolean = { false },
    ) {
        verifyDeviceAbi(manifest)
        verifyNativeLibraries()
        if (isCancelled()) throw PrivateDshCancelledException()

        val rootfsPath = rootfs.toPath()
        if (Files.exists(rootfsPath, LinkOption.NOFOLLOW_LINKS) || Files.isSymbolicLink(rootfsPath)) {
            if (!Files.isSymbolicLink(rootfsPath) && rootfs.isDirectory) {
                val installed = installedVersion()
                if (installed == manifest.runtimeVersion && completeRoot(rootfs)) {
                    onProgress(1, 1)
                    return
                }
            }
            throw PrivateDshInstallException(
                "runtime_upgrade_blocked",
                "已有不同或未识别的运行时版本；为保护本机数据拒绝自动覆盖，请先显式重置",
            )
        }

        val archive = manifest.archives.singleOrNull()
            ?: throw PrivateDshInstallException("manifest_archive_invalid", "运行时归档配置无效")
        val assetPath = "runtime/${archive.asset}"
        val assetBytes = verifyAsset(assetPath, archive, isCancelled)
        if (assetBytes != archive.bytes) {
            throw PrivateDshInstallException("archive_bytes_mismatch", "运行时压缩包字节数校验失败")
        }
        checkFreeSpace(archive)

        baseDir.mkdirs()
        if (!baseDir.isDirectory || Files.isSymbolicLink(baseDir.toPath())) {
            throw PrivateDshInstallException("install_directory_invalid", "运行时安装目录不可用")
        }
        deleteTree(staging)
        markerTmp.delete()
        if (!staging.mkdirs() || Files.isSymbolicLink(staging.toPath())) {
            throw PrivateDshInstallException("staging_create_failed", "无法创建运行时暂存目录")
        }

        var published = false
        try {
            checkNotCancelled(isCancelled)
            val decoded = ParallelXZInputStream.open(
                factory = { AssetSeekableInputStream(openUncompressedAsset(assetPath, archive.bytes)) },
                onProgress = { read ->
                    checkNotCancelled(isCancelled)
                    onProgress(read.coerceAtMost(archive.bytes), archive.bytes)
                },
            )
            val extractor = TarExtractor(
                root = staging,
                cleanTarget = true,
                onProgress = { read ->
                    checkNotCancelled(isCancelled)
                    onProgress(read.coerceAtMost(archive.bytes), archive.bytes)
                },
            )
            extractor.extractDecoded(decoded)
            checkNotCancelled(isCancelled)
            prepareAndValidateRoot(staging)
            checkNotCancelled(isCancelled)
            // Commit extracted data before publishing any ready marker.
            syncFilesystems()

            writeMarker(markerTmp, manifest.runtimeVersion)
            // First install only: rootfs was checked absent immediately before this move.
            if (Files.exists(rootfsPath, LinkOption.NOFOLLOW_LINKS)) {
                throw PrivateDshInstallException("runtime_upgrade_blocked", "运行时目录在安装期间被占用")
            }
            moveAtomic(staging.toPath(), rootfsPath)
            published = true
            moveAtomic(markerTmp.toPath(), versionFile.toPath(), replace = true)
            published = false
            syncDirectory(baseDir)
            try {
                onProgress(archive.bytes, archive.bytes)
            } catch (_: Exception) {
                // Activation already committed; callback telemetry cannot undo it.
            }
        } catch (cancelled: PrivateDshCancelledException) {
            cleanupAttempt(published)
            throw cancelled
        } catch (blocked: PrivateDshInstallException) {
            cleanupAttempt(published)
            throw blocked
        } catch (error: Exception) {
            cleanupAttempt(published)
            throw PrivateDshInstallException(
                "install_failed",
                "运行时解包或激活失败",
            )
        }
    }

    private fun verifyAsset(
        assetPath: String,
        archive: PrivateDshArchive,
        isCancelled: () -> Boolean,
    ): Long {
        val digest = MessageDigest.getInstance("SHA-256")
        var count = 0L
        try {
            context.assets.open(assetPath, AssetManager.ACCESS_STREAMING).use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    checkNotCancelled(isCancelled)
                    val read = input.read(buffer)
                    if (read < 0) break
                    if (read == 0) continue
                    digest.update(buffer, 0, read)
                    count += read
                }
            }
        } catch (cancelled: PrivateDshCancelledException) {
            throw cancelled
        } catch (_: Exception) {
            throw PrivateDshInstallException("archive_missing", "安装包缺少运行时压缩包")
        }
        val actual = digest.digest().joinToString("") { "%02x".format(it) }
        if (!actual.equals(archive.sha256, ignoreCase = true)) {
            throw PrivateDshInstallException("archive_sha256_mismatch", "运行时压缩包 SHA-256 校验失败")
        }
        // Force uncompressed asset storage: ParallelXZInputStream's seekable
        // stream requires an addressable AssetFileDescriptor.
        openUncompressedAsset(assetPath, archive.bytes).close()
        return count
    }

    private fun openUncompressedAsset(assetPath: String, expectedBytes: Long) = try {
        context.assets.openFd(assetPath).also { fd ->
            if (fd.length != expectedBytes) {
                fd.close()
                throw PrivateDshInstallException("archive_fd_bytes_mismatch", "运行时资源描述符长度不匹配")
            }
        }
    } catch (error: PrivateDshInstallException) {
        throw error
    } catch (_: Exception) {
        throw PrivateDshInstallException("asset_compression_invalid", "运行时 xz 资源必须以未压缩方式打入 APK")
    }

    private fun checkFreeSpace(archive: PrivateDshArchive) {
        val unpacked = archive.uncompressedBytes
        if (unpacked <= 0) return
        val required = if (unpacked > Long.MAX_VALUE / 2) Long.MAX_VALUE else unpacked * 115L / 100L
        if (baseDir.parentFile?.usableSpace?.let { space -> space < required } == true) {
            throw PrivateDshInstallException("storage_insufficient", "设备可用存储不足，无法安全解包运行时")
        }
    }

    private fun prepareAndValidateRoot(target: File) {
        val required = listOf("usr/local/bin/dsh", "opt/node/bin/node")
        // Guest symlinks can be absolute inside the rootfs, so never resolve them
        // against the Android host filesystem with File.isFile.
        if (required.any { !Files.exists(File(target, it).toPath(), LinkOption.NOFOLLOW_LINKS) }) {
            throw PrivateDshInstallException("archive_incomplete", "运行时归档缺少必要的 dsh/node 入口")
        }
        for (rel in listOf("root", "root/workspace", "tmp", "dev", "proc", "sys")) {
            val dir = File(target, rel)
            if (!dir.exists() && !dir.mkdirs()) {
                throw PrivateDshInstallException("rootfs_layout_invalid", "运行时目录结构不完整")
            }
        }
    }

    private fun completeRoot(target: File): Boolean =
        listOf("usr/local/bin/dsh", "opt/node/bin/node").all {
            Files.exists(File(target, it).toPath(), LinkOption.NOFOLLOW_LINKS)
        }

    private fun writeMarker(file: File, version: String) {
        FileOutputStream(file).use { output ->
            output.write((version + "\n").toByteArray(Charsets.UTF_8))
            output.fd.sync()
        }
    }

    private fun cleanupAttempt(published: Boolean) {
        if (published) {
            // Only a brand-new tree created by this call can exist without a
            // version marker. Best-effort return it to staging before cleanup.
            if (!rootfs.renameTo(staging)) return
        }
        runCatching { deleteTree(staging) }
        runCatching { markerTmp.delete() }
    }

    private fun deleteTree(file: File) {
        val path = file.toPath()
        if (!Files.exists(path, LinkOption.NOFOLLOW_LINKS) && !Files.isSymbolicLink(path)) return
        if (file.isDirectory && !Files.isSymbolicLink(path)) {
            val children = file.listFiles() ?: throw java.io.IOException("cannot list ${file.name}")
            children.forEach(::deleteTree)
        }
        Files.deleteIfExists(path)
    }

    private fun moveAtomic(source: Path, target: Path, replace: Boolean = false) {
        try {
            if (replace) {
                Files.move(source, target, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            } else {
                Files.move(source, target, StandardCopyOption.ATOMIC_MOVE)
            }
        } catch (_: AtomicMoveNotSupportedException) {
            if (replace) Files.move(source, target, StandardCopyOption.REPLACE_EXISTING)
            else Files.move(source, target)
        }
    }

    private fun checkNotCancelled(isCancelled: () -> Boolean) {
        if (isCancelled()) throw PrivateDshCancelledException()
    }

    private fun syncDirectory(dir: File) {
        runCatching {
            java.nio.channels.FileChannel.open(dir.toPath(), StandardOpenOption.READ).use { it.force(true) }
        }
    }

    private fun syncFilesystems() {
        val sync = ProcessBuilder("/system/bin/sync").redirectErrorStream(true).start()
        sync.inputStream.use { it.readBytes() }
        if (sync.waitFor() != 0) throw java.io.IOException("sync failed")
    }

    companion object {
        val REQUIRED_NATIVE_LIBS = listOf(
            "libproot.so",
            "libproot-loader.so",
            "libtalloc.so",
            "libandroid-shmem.so",
        )
    }
}
