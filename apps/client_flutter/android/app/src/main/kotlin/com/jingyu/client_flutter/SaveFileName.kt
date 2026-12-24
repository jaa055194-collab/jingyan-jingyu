package com.jingyu.client_flutter

/**
 * Save-file name rules for the `saveBackupFile` channel call.
 *
 * The suggested name must carry the destination MIME type's own extension. If it does not,
 * the document provider appends one itself: the CR-03 share image was suggested as
 * "鲸言鲸语-分享图.png", still got a ".json" suffix, and the provider stored it as
 * "鲸言鲸语-分享图.png.json.png". See D-NEW-1.
 *
 * Pure Kotlin (no android.*) so a plain JVM unit test covers it.
 */
internal object SaveFileName {
    /** The document provider cannot show more than this; the extension must survive. */
    private const val MAX_LENGTH = 100
    private const val JSON_EXTENSION = ".json"
    private const val PNG_EXTENSION = ".png"
    private const val ZIP_EXTENSION = ".zip"
    private const val DOCX_EXTENSION = ".docx"
    private const val XLSX_EXTENSION = ".xlsx"
    private const val PPTX_EXTENSION = ".pptx"
    private const val ZIP_MIME = "application/zip"
    private const val DOCX_MIME =
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    private const val XLSX_MIME =
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
    private const val PPTX_MIME =
        "application/vnd.openxmlformats-officedocument.presentationml.presentation"

    /**
     * Returns a safe destination basename for [mime], or null when [raw] has no usable name.
     *
     * Keeps the existing safety rules: basename only (no path separators), no control
     * characters, trimmed, not empty, no leading dots, never longer than [MAX_LENGTH].
     * A name that already ends with the MIME's extension (case-insensitive) is kept; a name
     * ending with the other known extension has it replaced; anything else gets the
     * extension appended. [mime] is validated by the caller; unknown types fall back to JSON.
     */
    fun sanitize(raw: String?, mime: String): String? {
        val base = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val basename = base.substringAfterLast('/').substringAfterLast('\\').trim()
        val cleaned = basename.filter { it.code >= 32 && it.code != 127 }.trim().trimStart('.')
        if (cleaned.isEmpty()) return null
        val extension = when (mime) {
            "image/png" -> PNG_EXTENSION
            ZIP_MIME -> ZIP_EXTENSION
            DOCX_MIME -> DOCX_EXTENSION
            XLSX_MIME -> XLSX_EXTENSION
            PPTX_MIME -> PPTX_EXTENSION
            else -> JSON_EXTENSION
        }
        val knownExtensions = listOf(
            JSON_EXTENSION, PNG_EXTENSION, ZIP_EXTENSION, DOCX_EXTENSION, XLSX_EXTENSION, PPTX_EXTENSION
        )
        val previousExtension = knownExtensions.firstOrNull {
            cleaned.endsWith(it, ignoreCase = true)
        }
        val withExtension = when {
            cleaned.endsWith(extension, ignoreCase = true) -> cleaned
            previousExtension != null ->
                cleaned.dropLast(previousExtension.length) + extension
            else -> cleaned + extension
        }
        // Truncate the stem, never the extension: the saved name stays within the cap and
        // the provider still recognises the type.
        return if (withExtension.length <= MAX_LENGTH) withExtension
        else withExtension.take(MAX_LENGTH - extension.length) + extension
    }
}