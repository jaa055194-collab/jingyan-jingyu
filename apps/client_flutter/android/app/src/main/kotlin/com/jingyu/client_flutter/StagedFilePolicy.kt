package com.jingyu.client_flutter

/**
 * Pure-Kotlin policy for R3/A3 staged content-reference save/share.
 *
 * Only `ContentDownloader` staging files (`v<version>-<sha256>` under
 * `content_refs/`) may be saved or shared. The source itself is resolved
 * against canonical app-private roots in MainActivity; this object holds the
 * name/MIME/handle rules so they can be covered by plain JVM tests.
 */
internal object StagedFilePolicy {
    private val STAGED_FILE_NAME = Regex("^v[1-9][0-9]*-[0-9a-f]{64}$")
    private val SAFE_MIME =
        Regex("^[a-z0-9][a-z0-9!#$&^_.+-]{0,63}/[a-z0-9][a-z0-9!#$&^_.+-]{0,63}$")
    private val HANDLE = Regex("^[0-9a-f]{32}$")

    const val MAX_DISPLAY_NAME = 120

    /** `ContentDownloader` staging file name: v<version>-<sha256>. */
    fun isStagedFileName(name: String): Boolean = STAGED_FILE_NAME.matches(name)

    /** Opaque destination handle returned by `pickStagedSaveDestination`. */
    fun isHandle(handle: String?): Boolean = handle != null && HANDLE.matches(handle)

    /** Unknown or malformed MIME values fall back to `application/octet-stream`. */
    fun normalizeMime(raw: String?): String {
        val normalized = raw?.trim()?.lowercase() ?: ""
        return if (normalized.length <= 129 && SAFE_MIME.matches(normalized)) {
            normalized
        } else {
            "application/octet-stream"
        }
    }

    /**
     * Safe suggested basename for the system document picker, or null when none
     * is usable. Path separators are stripped, control characters removed,
     * leading dots dropped (never a hidden file), and over-long names are
     * shortened on a code-point boundary while preserving a short extension.
     */
    fun sanitizeDisplayName(raw: String?): String? {
        val base = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        if (base.length > 200 || base.contains('\u0000')) return null
        val basename = base.substringAfterLast('/').substringAfterLast('\\').trim()
        val cleaned = basename
            .filter { it.code >= 32 && it.code != 127 }
            .trim()
            .trimStart('.')
            .trim()
        if (cleaned.isEmpty() || cleaned == "." || cleaned == "..") return null
        if (cleaned.codePointCountCompat() <= MAX_DISPLAY_NAME) return cleaned
        val dot = cleaned.lastIndexOf('.')
        val extension = if (dot > 0 && cleaned.length - dot <= 16) cleaned.substring(dot) else ""
        val extensionLength = extension.codePointCountCompat()
        val stem = if (extension.isEmpty()) cleaned else cleaned.substring(0, dot)
        val kept = stem.takeCodePoints(MAX_DISPLAY_NAME - extensionLength)
        return kept + extension
    }

    private fun String.codePointCountCompat(): Int {
        var count = 0
        var index = 0
        while (index < length) {
            index += if (this[index].isHighSurrogate() && index + 1 < length && this[index + 1].isLowSurrogate()) 2 else 1
            count++
        }
        return count
    }

    private fun String.takeCodePoints(max: Int): String {
        if (max <= 0) return ""
        var count = 0
        var index = 0
        while (index < length && count < max) {
            index += if (this[index].isHighSurrogate() && index + 1 < length && this[index + 1].isLowSurrogate()) 2 else 1
            count++
        }
        return substring(0, index)
    }
}
