package com.jingyu.client_flutter

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.io.File

class RarExtractorPolicyTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val limits = RarExtractor.Limits()

    @Test
    fun `safe entry paths only`() {
        assertTrue(RarExtractor.isSafeEntryPath("model/model.model3.json", limits))
        assertTrue(RarExtractor.isSafeEntryPath("a/b/c/d/e/f/g/h.png", limits))
        assertFalse(RarExtractor.isSafeEntryPath("/etc/passwd", limits))
        assertFalse(RarExtractor.isSafeEntryPath("../escape.png", limits))
        assertFalse(RarExtractor.isSafeEntryPath("a//b.png", limits))
        assertFalse(RarExtractor.isSafeEntryPath("C:\\win.png", limits))
        assertFalse(RarExtractor.isSafeEntryPath("a/./b.png", limits))
        assertFalse(RarExtractor.isSafeEntryPath("a/b\u0000.png", limits))
        assertFalse(RarExtractor.isSafeEntryPath("a/".repeat(limits.maxPathDepth) + "x.png", limits))
        assertFalse(RarExtractor.isSafeEntryPath("x".repeat(limits.maxPathLength + 1), limits))
    }

    @Test
    fun `strict extension allowlist`() {
        assertTrue(RarExtractor.isAllowedEntryType("model.model3.json"))
        assertTrue(RarExtractor.isAllowedEntryType("model.moc3"))
        assertTrue(RarExtractor.isAllowedEntryType("tex/tex1.png"))
        assertTrue(RarExtractor.isAllowedEntryType("tex/tex1.jpg"))
        assertTrue(RarExtractor.isAllowedEntryType("exp/smile.exp3.json"))
        assertTrue(RarExtractor.isAllowedEntryType("motions/idle.motion3.json"))
        assertTrue(RarExtractor.isAllowedEntryType("model.cdi3.json"))
        assertFalse(RarExtractor.isAllowedEntryType("script.js"))
        assertFalse(RarExtractor.isAllowedEntryType("index.html"))
        assertFalse(RarExtractor.isAllowedEntryType("icon.svg"))
        assertFalse(RarExtractor.isAllowedEntryType("bin.wasm"))
        assertFalse(RarExtractor.isAllowedEntryType("run.exe"))
        assertFalse(RarExtractor.isAllowedEntryType("lib.so"))
        assertFalse(RarExtractor.isAllowedEntryType("start.bat"))
        assertFalse(RarExtractor.isAllowedEntryType("inner.zip"))
        assertFalse(RarExtractor.isAllowedEntryType("nested.rar"))
    }

    @Test
    fun `isRar reads the signature`() {
        val rar4 = folder.newFile("a.rar")
        rar4.writeBytes(byteArrayOf(0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x00, 0x00))
        assertTrue(RarExtractor.isRar(rar4))

        val rar5 = folder.newFile("b.rar")
        rar5.writeBytes(byteArrayOf(0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01, 0x00))
        assertTrue(RarExtractor.isRar(rar5))

        val zip = folder.newFile("c.zip")
        zip.writeBytes(byteArrayOf(0x50, 0x4b, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00))
        assertFalse(RarExtractor.isRar(zip))

        assertFalse(RarExtractor.isRar(File(folder.root, "missing.rar")))
    }

    @Test
    fun `extraction refuses a file that is not a RAR`() {
        val zip = folder.newFile("not.rar")
        zip.writeBytes(byteArrayOf(0x50, 0x4b, 0x03, 0x04))
        val out = File(folder.root, "out.zip")
        val result = RarExtractor.extract(zip, out)
        assertTrue(result is RarExtractor.Result.Failed)
        assertEquals("rar_not_rar", (result as RarExtractor.Result.Failed).code)
        assertFalse(out.exists())
    }

    @Test
    fun `extraction refuses a missing or empty file`() {
        val out = File(folder.root, "out.zip")
        assertEquals(
            "rar_missing",
            (RarExtractor.extract(File(folder.root, "none.rar"), out) as RarExtractor.Result.Failed).code,
        )
        val empty = folder.newFile("empty.rar")
        assertEquals(
            "rar_empty",
            (RarExtractor.extract(empty, out) as RarExtractor.Result.Failed).code,
        )
    }

    @Test
    fun `bounded stream stops at the cap`() {
        val sink = ByteArrayOutputStream()
        val bounded = RarExtractor.BoundedOutputStream(sink, 4)
        bounded.write(byteArrayOf(1, 2, 3, 4), 0, 4)
        assertEquals(4, bounded.written)
        try {
            bounded.write(byteArrayOf(5), 0, 1)
            throw AssertionError("expected the cap to be enforced")
        } catch (expected: RarExtractor.BoundedOutputStream.LimitExceeded) {
            assertEquals(4, bounded.written)
        }
    }

    @Test
    fun `a null mainHeader never refuses a RAR5 archive`() {
        // Regression for the #310 bug: junrar's RAR5 reader reports no MainHeader at all.
        assertNull(RarExtractor.archiveFlagsCode(false, null, null, null, null))
    }

    @Test
    fun `archive flags still refuse encrypted multi-volume and solid`() {
        assertEquals("rar_encrypted", RarExtractor.archiveFlagsCode(true, null, null, null, null))
        assertEquals("rar_encrypted", RarExtractor.archiveFlagsCode(false, true, null, null, null))
        assertEquals("rar_multi_volume", RarExtractor.archiveFlagsCode(false, null, true, null, null))
        assertEquals("rar_multi_volume", RarExtractor.archiveFlagsCode(false, null, null, false, null))
        assertEquals("rar_solid", RarExtractor.archiveFlagsCode(false, null, null, null, true))
        assertNull(RarExtractor.archiveFlagsCode(false, false, false, true, false))
    }
}
