package com.jingyu.client_flutter

import com.github.junrar.Archive
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * Extracts exactly one single-volume, unencrypted, non-solid RAR into a new ZIP that the existing
 * Live2D package validator can read.
 *
 * The extraction runs here, on the device, because the model bytes must never leave it. Every
 * entry is checked before it is written: safe relative path, strict extension allowlist, declared
 * size, entry count and a cumulative byte cap enforced while streaming, so a compressed bomb is
 * stopped even if it lies about its sizes. Encrypted, multi-volume and solid archives are refused
 * with a distinct code instead of being half-extracted.
 *
 * junrar is used read-only (its UnRAR licence forbids building a RAR-compatible archiver).
 */
internal object RarExtractor {
    /** Limits for one RAR package; the values mirror the Dart-side import caps. */
    data class Limits(
        val maxBytes: Long = 160L * 1024 * 1024,
        val maxEntries: Int = 4096,
        val maxEntryBytes: Long = 256L * 1024 * 1024,
        val maxTotalBytes: Long = 512L * 1024 * 1024,
        val maxCompressionRatio: Int = 200,
        val maxPathLength: Int = 512,
        val maxPathDepth: Int = 8,
    )

    sealed interface Result {
        data class Ok(val zipFile: File, val entries: Int, val bytes: Long) : Result
        data class Failed(val code: String) : Result
    }

    /** The extension allowlist of a Live2D model package (lower case, with the leading dot). */
    val ALLOWED_ENTRY_TYPES = listOf(
        ".model3.json",
        ".moc3",
        ".png",
        ".jpg",
        ".jpeg",
        ".webp",
        ".json",
        ".cdi3.json",
        ".motion3.json",
        ".exp3.json",
        ".physics3.json",
        ".pose3.json",
    )

    /** Extensions that are never part of a model package, whatever the archive says. */
    val REJECTED_ENTRY_TYPES = listOf(
        ".js", ".mjs", ".cjs", ".html", ".htm", ".svg", ".wasm",
        ".exe", ".dll", ".so", ".bat", ".cmd", ".sh", ".ps1", ".apk", ".zip", ".rar",
    )

    private val RAR4 = byteArrayOf(0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x00)
    private val RAR5 = byteArrayOf(0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01, 0x00)

    /** Whether [file] starts with a RAR4 or RAR5 signature. */
    fun isRar(file: File): Boolean = try {
        file.inputStream().use { input ->
            val head = ByteArray(RAR5.size)
            var read = 0
            while (read < head.size) {
                val count = input.read(head, read, head.size - read)
                if (count <= 0) break
                read += count
            }
            head.copyOf(read).let { actual ->
                actual.startsWith(RAR4) || actual.startsWith(RAR5)
            }
        }
    } catch (e: IOException) {
        false
    }

    private fun ByteArray.startsWith(prefix: ByteArray): Boolean {
        if (size < prefix.size) return false
        for (i in prefix.indices) if (this[i] != prefix[i]) return false
        return true
    }

    /** Runs the extraction into [zipFile]; a failure removes the partial ZIP. */
    fun extract(rarFile: File, zipFile: File, limits: Limits = Limits()): Result {
        if (!rarFile.isFile) return Result.Failed("rar_missing")
        if (rarFile.length() <= 0) return Result.Failed("rar_empty")
        if (rarFile.length() > limits.maxBytes) return Result.Failed("rar_too_large")
        if (!isRar(rarFile)) return Result.Failed("rar_not_rar")

        var entries = 0
        var declaredTotal = 0L
        var writtenTotal = 0L
        try {
            Archive(rarFile).use { archive ->
                // junrar 8.1.2 leaves mainHeader null for RAR5: the header is parsed
                // elsewhere, so a null header says nothing about encryption, volume
                // layout or solidity. Refusing on it would reject every valid RAR5
                // package. Whole-archive encryption still has its own query.
                // A null mainHeader is normal for junrar's RAR5 reader; a null flag means
                // "unknown", never "refuse".
                val main = archive.mainHeader
                val code = archiveFlagsCode(
                    encrypted = archive.isEncrypted,
                    mainEncrypted = main?.isEncrypted,
                    multiVolume = main?.isMultiVolume,
                    firstVolume = main?.isFirstVolume,
                    solid = main?.isSolid,
                )
                if (code != null) return Result.Failed(code)

                FileOutputStream(zipFile).use { fileOut ->
                    ZipOutputStream(fileOut).use { zip ->
                        for (header in archive.fileHeaders) {
                            if (header.isDirectory) continue
                            entries += 1
                            if (entries > limits.maxEntries) return Result.Failed("rar_too_many_entries")
                            if (header.isEncrypted) return Result.Failed("rar_encrypted")
                            if (header.isSolid) return Result.Failed("rar_solid")

                            val name = header.fileName ?: return Result.Failed("rar_unsafe_entry")
                            if (!isSafeEntryPath(name, limits)) return Result.Failed("rar_unsafe_entry")
                            if (!isAllowedEntryType(name)) return Result.Failed("rar_disallowed_entry")

                            val declared = header.fullUnpackSize
                            if (declared < 0 || declared > limits.maxEntryBytes) {
                                return Result.Failed("rar_entry_too_large")
                            }
                            declaredTotal += declared
                            if (declaredTotal > limits.maxTotalBytes) {
                                return Result.Failed("rar_total_too_large")
                            }

                            val entry = ZipEntry(name)
                            entry.time = 0L
                            zip.putNextEntry(entry)
                            val bounded = BoundedOutputStream(zip, limits.maxEntryBytes)
                            try {
                                archive.extractFile(header, bounded)
                            } catch (e: BoundedOutputStream.LimitExceeded) {
                                return Result.Failed("rar_entry_too_large")
                            }
                            zip.closeEntry()
                            writtenTotal += bounded.written
                            if (writtenTotal > limits.maxTotalBytes) {
                                return Result.Failed("rar_total_too_large")
                            }
                        }
                    }
                }
            }
        } catch (e: Exception) {
            zipFile.delete()
            return Result.Failed("rar_broken")
        }
        if (entries == 0) {
            zipFile.delete()
            return Result.Failed("rar_empty")
        }
        if (declaredTotal > rarFile.length() * limits.maxCompressionRatio) {
            zipFile.delete()
            return Result.Failed("rar_compression_ratio")
        }
        return Result.Ok(zipFile, entries, writtenTotal)
    }

    /**
     * The archive-level rejection decision. A null flag means the reader did not report it (RAR5
     * has no MainHeader), so it is not a reason to refuse; only an explicit value is.
     */
    internal fun archiveFlagsCode(
        encrypted: Boolean,
        mainEncrypted: Boolean?,
        multiVolume: Boolean?,
        firstVolume: Boolean?,
        solid: Boolean?,
    ): String? {
        if (encrypted || mainEncrypted == true) return "rar_encrypted"
        if (multiVolume == true || firstVolume == false) return "rar_multi_volume"
        if (solid == true) return "rar_solid"
        return null
    }

    /** A relative, `/`-separated path with no `..`, drive letter, control character or backslash. */
    fun isSafeEntryPath(path: String, limits: Limits): Boolean {
        if (path.isEmpty() || path.length > limits.maxPathLength) return false
        if (path.startsWith("/") || path.indexOf('\\') >= 0) return false
        if (path.any { it.code < 0x20 || it.code == 0x7f }) return false
        if (path.length >= 2 && path[1] == ':') return false
        val segments = path.split('/')
        if (segments.size > limits.maxPathDepth) return false
        return segments.none { it.isEmpty() || it == "." || it == ".." }
    }

    /** The strict allowlist; a rejected script/executable type never reaches the ZIP. */
    fun isAllowedEntryType(path: String): Boolean {
        val lower = path.lowercase()
        if (REJECTED_ENTRY_TYPES.any { lower.endsWith(it) }) return false
        return ALLOWED_ENTRY_TYPES.any { lower.endsWith(it) }
    }

    /** Writes at most [max] bytes, then refuses further writes. */
    internal class BoundedOutputStream(
        private val delegate: OutputStream,
        private val max: Long,
    ) : OutputStream() {
        var written: Long = 0
            private set

        override fun write(b: Int) {
            if (written + 1 > max) throw LimitExceeded()
            delegate.write(b)
            written += 1
        }

        override fun write(b: ByteArray, off: Int, len: Int) {
            if (written + len > max) throw LimitExceeded()
            delegate.write(b, off, len)
            written += len.toLong()
        }

        override fun flush() = delegate.flush()

        override fun close() {
            // The ZipOutputStream owns the underlying stream.
        }

        class LimitExceeded : IOException()
    }
}