package com.jingyu.client_flutter

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JVM tests for the save-file name rules behind the `saveBackupFile` channel call.
 *
 * Regression: the suggested share-image name "鲸言鲸语-分享图.png" was always given a
 * ".json" suffix, so the document provider appended ".png" for image/png and the user got
 * "鲸言鲸语-分享图.png.json.png".
 */
class SaveFileNameTest {
    @Test
    fun jsonNamesKeepOrGainTheirJsonExtension() {
        assertEquals("jingyu-backup.json", SaveFileName.sanitize("jingyu-backup.json", JSON))
        assertEquals("jingyu-backup.json", SaveFileName.sanitize("jingyu-backup", JSON))
        assertEquals("JINGYU-BACKUP.JSON", SaveFileName.sanitize("JINGYU-BACKUP.JSON", JSON))
        // The other known extension is replaced, never doubled.
        assertEquals("jingyu-backup.json", SaveFileName.sanitize("jingyu-backup.png", JSON))
    }

    @Test
    fun pngNamesKeepOrGainTheirPngExtension() {
        // The exact real-device acceptance case from CR-03.
        assertEquals("鲸言鲸语-分享图.png", SaveFileName.sanitize("鲸言鲸语-分享图.png", PNG))
        assertEquals("鲸言鲸语-分享图.png", SaveFileName.sanitize("鲸言鲸语-分享图", PNG))
        // The defect: a ".json" suggestion for image/png must become ".png", not ".json.png".
        assertEquals("鲸言鲸语-分享图.png", SaveFileName.sanitize("鲸言鲸语-分享图.json", PNG))
        assertEquals("SHARE.PNG", SaveFileName.sanitize("SHARE.PNG", PNG))
        assertEquals("SHARE.png", SaveFileName.sanitize("SHARE.JSON", PNG))
    }

    @Test
    fun pathSegmentsAndControlCharactersAreStripped() {
        assertEquals("分享图.png", SaveFileName.sanitize("..\\private/分享图.png", PNG))
        assertEquals("export.json", SaveFileName.sanitize("C:\\Users\\me\\export.json", JSON))
        assertEquals("分享图.png", SaveFileName.sanitize("../../分享图.png", PNG))
        assertEquals("ab.png", SaveFileName.sanitize("\u0001a\u0001b\u007f\u0002.png\n", PNG))
        assertEquals("backup.json", SaveFileName.sanitize("\tbackup.json\r\n", JSON))
        // Leading dots cannot turn the destination into a hidden file.
        assertEquals("hidden.png", SaveFileName.sanitize("...hidden.png", PNG))
    }

    @Test
    fun emptyBlankOrDotsOnlyNamesAreRejected() {
        for (raw in listOf(null, "", "   ", "\t\n", "...", "\\", "/", "\u0001\u0002", "..\\..\\")) {
            assertNull("accepted: <$raw>", SaveFileName.sanitize(raw, JSON))
            assertNull("accepted: <$raw>", SaveFileName.sanitize(raw, PNG))
        }
    }

    @Test
    fun overLongNamesAreCappedAtHundredCharactersWithTheExtensionPreserved() {
        val longJson = SaveFileName.sanitize("a".repeat(200), JSON)!!
        assertEquals(100, longJson.length)
        assertEquals("a".repeat(95) + ".json", longJson)

        val longPng = SaveFileName.sanitize("鲸".repeat(200), PNG)!!
        assertEquals(100, longPng.length)
        assertEquals("鲸".repeat(96) + ".png", longPng)

        // Already-suffixed and wrong-extension inputs are capped the same way.
        assertEquals(100, SaveFileName.sanitize("b".repeat(200) + ".png", PNG)!!.length)
        assertEquals("c".repeat(96) + ".png", SaveFileName.sanitize("c".repeat(200) + ".json", PNG))
        for (name in listOf(
            SaveFileName.sanitize("x".repeat(500) + ".PNG", PNG)!!,
            SaveFileName.sanitize("y".repeat(500), JSON)!!,
        )) {
            assertTrue("$name is not capped", name.length <= 100)
        }
    }

    @Test
    fun `OOXML MIME types append their own extension`() {
        assertEquals("report.docx", SaveFileName.sanitize("report", DOCX))
        assertEquals("book.xlsx", SaveFileName.sanitize("book", XLSX))
        assertEquals("slides.pptx", SaveFileName.sanitize("slides", PPTX))
        assertEquals("report.DOCX", SaveFileName.sanitize("report.DOCX", DOCX))
    }

    @Test
    fun `a known wrong extension is replaced for OOXML saves`() {
        assertEquals("book.xlsx", SaveFileName.sanitize("book.json", XLSX))
        assertEquals("slides.pptx", SaveFileName.sanitize("slides.png", PPTX))
        assertEquals("report.docx", SaveFileName.sanitize("report.xlsx", DOCX))
    }

    @Test
    fun `truncation preserves the OOXML extension`() {
        val saved = SaveFileName.sanitize("x".repeat(120) + ".pptx", PPTX)
        assertEquals(100, saved?.length)
        assertEquals(true, saved?.endsWith(".pptx"))
    }

    @Test
    fun zipNamesKeepOrGainTheirZipExtension() {
        // R3/E1: a complete account package must be offered as one .zip, never
        // re-suffixed to .json by the shared picker bridge.
        assertEquals("jingyu-account-package.zip", SaveFileName.sanitize("jingyu-account-package.zip", ZIP))
        assertEquals("jingyu-account-package.zip", SaveFileName.sanitize("jingyu-account-package", ZIP))
        assertEquals("jingyu-account-package.zip", SaveFileName.sanitize("jingyu-account-package.json", ZIP))
        assertEquals("JINGYU-ACCOUNT-PACKAGE.ZIP", SaveFileName.sanitize("JINGYU-ACCOUNT-PACKAGE.ZIP", ZIP))
    }

    @Test
    fun zipSuggestionIsCappedWithTheZipExtensionPreserved() {
        val saved = SaveFileName.sanitize("x".repeat(200) + ".json", ZIP)!!
        assertEquals(100, saved.length)
        assertEquals(true, saved.endsWith(".zip"))
    }

    private companion object {
        const val JSON = "application/json"
        const val PNG = "image/png"
        const val ZIP = "application/zip"
        const val DOCX = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        const val XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        const val PPTX = "application/vnd.openxmlformats-officedocument.presentationml.presentation"
    }
}
