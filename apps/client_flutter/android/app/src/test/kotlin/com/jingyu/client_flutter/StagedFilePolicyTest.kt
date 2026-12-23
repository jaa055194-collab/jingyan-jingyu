package com.jingyu.client_flutter

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JVM tests for the R3/A3 staged content-reference save/share policy.
 *
 * The Android side only accepts `ContentDownloader` staging names, bounded safe
 * display names and opaque handles; these cases back the bridge tests in
 * `test/native_platform_staged_file_test.dart`.
 */
class StagedFilePolicyTest {
    private val sha = "0123456789abcdef".repeat(4)

    @Test
    fun onlyDownloaderStagingNamesAreAccepted() {
        assertTrue(StagedFilePolicy.isStagedFileName("v1-$sha"))
        assertTrue(StagedFilePolicy.isStagedFileName("v12-$sha"))
        assertFalse(StagedFilePolicy.isStagedFileName("v0-$sha"))
        assertFalse(StagedFilePolicy.isStagedFileName("v01-$sha"))
        assertFalse(StagedFilePolicy.isStagedFileName("v1-${"A".repeat(64)}"))
        assertFalse(StagedFilePolicy.isStagedFileName("v1-${"a".repeat(63)}"))
        assertFalse(StagedFilePolicy.isStagedFileName("report.pdf"))
        assertFalse(StagedFilePolicy.isStagedFileName("v1-$sha.pdf"))
        assertFalse(StagedFilePolicy.isStagedFileName("../v1-$sha"))
    }

    @Test
    fun handlesAreExactly32LowerHexCharacters() {
        assertTrue(StagedFilePolicy.isHandle("0123456789abcdef0123456789abcdef"))
        assertFalse(StagedFilePolicy.isHandle(null))
        assertFalse(StagedFilePolicy.isHandle(""))
        assertFalse(StagedFilePolicy.isHandle("0123456789abcdef"))
        assertFalse(StagedFilePolicy.isHandle("0123456789ABCDEF0123456789abcdef"))
        assertFalse(StagedFilePolicy.isHandle("0123456789abcdef0123456789abcdeg"))
        assertFalse(StagedFilePolicy.isHandle("0123456789abcdef0123456789abcdef0"))
    }

    @Test
    fun mimeIsLowercasedAndUnknownValuesFallBackToOctetStream() {
        assertEquals("application/pdf", StagedFilePolicy.normalizeMime(" application/PDF "))
        assertEquals(
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            StagedFilePolicy.normalizeMime(
                "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            )
        )
        assertEquals("application/octet-stream", StagedFilePolicy.normalizeMime(null))
        assertEquals("application/octet-stream", StagedFilePolicy.normalizeMime(""))
        assertEquals("application/octet-stream", StagedFilePolicy.normalizeMime("not a mime"))
        assertEquals("application/octet-stream", StagedFilePolicy.normalizeMime("application/\u0000pdf"))
        assertEquals("application/octet-stream", StagedFilePolicy.normalizeMime("text/" + "a".repeat(200)))
    }

    @Test
    fun displayNameStripsPathsControlsAndLeadingDots() {
        assertEquals("季度报告.pdf", StagedFilePolicy.sanitizeDisplayName(" 季度报告.pdf "))
        assertEquals("季度报告.pdf", StagedFilePolicy.sanitizeDisplayName("../../private/季度报告.pdf"))
        assertEquals("季度报告.pdf", StagedFilePolicy.sanitizeDisplayName("C:\\Users\\me\\季度报告.pdf"))
        assertEquals("report.pdf", StagedFilePolicy.sanitizeDisplayName("..report.pdf"))
        assertEquals("ab.pdf", StagedFilePolicy.sanitizeDisplayName("\u0001a\u0001b\u007f.pdf"))
        assertNull(StagedFilePolicy.sanitizeDisplayName(null))
        assertNull(StagedFilePolicy.sanitizeDisplayName(""))
        assertNull(StagedFilePolicy.sanitizeDisplayName("   "))
        assertNull(StagedFilePolicy.sanitizeDisplayName("..."))
        assertNull(StagedFilePolicy.sanitizeDisplayName("..\\.."))
        assertNull(StagedFilePolicy.sanitizeDisplayName("a".repeat(201)))
    }

    @Test
    fun longDisplayNamesKeepTheirExtensionAndStayWithinTheCodePointCap() {
        val longPdf = StagedFilePolicy.sanitizeDisplayName("a".repeat(200) + ".pdf")
        assertNull(longPdf) // raw input itself is over the 200-unit boundary
        val longName = StagedFilePolicy.sanitizeDisplayName("a".repeat(180) + ".pdf")!!
        assertEquals(120, longName.length)
        assertTrue(longName.endsWith(".pdf"))

        val cjk = StagedFilePolicy.sanitizeDisplayName("鲸".repeat(180) + ".pdf")!!
        assertEquals(120, cjk.length)
        assertTrue(cjk.endsWith(".pdf"))

        val emoji = StagedFilePolicy.sanitizeDisplayName(
            "a".repeat(115) + "😀😀" + ".pdf"
        )!!
        assertTrue(emoji.endsWith(".pdf"))
        // The cap counts code points, so the first emoji survives whole and the
        // extension is preserved; no lone surrogate is left at the cut.
        assertEquals("a".repeat(115) + "😀", emoji.removeSuffix(".pdf"))
        assertEquals(120, emoji.codePointCount(0, emoji.length))
        assertTrue(Character.isLowSurrogate(emoji[emoji.length - 5]))
    }

    private fun String.codePointCount(offset: Int, length: Int): Int =
        substring(offset, offset + length).let { text ->
            var count = 0
            var index = 0
            while (index < text.length) {
                index += if (text[index].isHighSurrogate() && index + 1 < text.length && text[index + 1].isLowSurrogate()) 2 else 1
                count++
            }
            count
        }
}
