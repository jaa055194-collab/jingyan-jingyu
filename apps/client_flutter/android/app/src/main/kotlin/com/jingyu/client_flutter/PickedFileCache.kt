package com.jingyu.client_flutter

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.InterruptedIOException

/** Raised when the picked file is larger than the caller's cap. */
internal class PickedFileTooLargeException : IOException()

/**
 * Copies one user-picked file into the app's private cache. The picker owns the content URI; this
 * only streams it to a file with a hard byte cap, so a hostile or huge document never has to fit
 * in memory. The copy is removed on failure and by the next [directory] call after 24 hours.
 *
 * Nothing here talks to the network and nothing is copied to shared storage.
 */
internal object PickedFileCache {
    private const val STALE_AFTER_MILLIS = 24L * 60L * 60L * 1000L
    private const val DIR = "import-pick"

    @Synchronized
    fun directory(cacheDir: File): File {
        val directory = File(cacheDir, DIR)
        if (!directory.exists() && !directory.mkdirs()) throw IOException()
        if (!directory.isDirectory) throw IOException()
        val cutoff = System.currentTimeMillis() - STALE_AFTER_MILLIS
        directory.listFiles()?.forEach { child ->
            if (child.lastModified() in 1 until cutoff) child.deleteRecursively()
        }
        return directory
    }

    /**
     * Copies the stream [openSource] returns into a new private file named
     * `<prefix><random><suffix>`. [maxBytes] is enforced while reading, including one byte past
     * the cap, so an oversized file is rejected without copying all of it.
     */
    fun copy(
        cacheDir: File,
        prefix: String,
        suffix: String,
        maxBytes: Long,
        openSource: () -> InputStream,
    ): File {
        if (maxBytes < 1) throw IOException()
        checkInterrupted()
        val directory = directory(cacheDir)
        val file = File.createTempFile(prefix, suffix, directory)
        var complete = false
        try {
            openSource().use { input ->
                file.outputStream().use { output ->
                    val buffer = ByteArray(64 * 1024)
                    var remaining = maxBytes
                    while (remaining > 0) {
                        checkInterrupted()
                        val count = input.read(buffer, 0, minOf(buffer.size.toLong(), remaining).toInt())
                        if (count == -1) break
                        if (count == 0) throw IOException()
                        output.write(buffer, 0, count)
                        remaining -= count
                    }
                    checkInterrupted()
                    if (remaining == 0L && input.read() != -1) throw PickedFileTooLargeException()
                }
            }
            checkInterrupted()
            complete = true
            return file
        } finally {
            if (!complete) file.delete()
        }
    }

    private fun checkInterrupted() {
        if (Thread.currentThread().isInterrupted) throw InterruptedIOException()
    }
}