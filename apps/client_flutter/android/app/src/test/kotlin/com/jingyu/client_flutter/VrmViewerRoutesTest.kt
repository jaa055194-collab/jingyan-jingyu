package com.jingyu.client_flutter

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class VrmViewerRoutesTest {
    @get:Rule
    val folder = TemporaryFolder()

    private fun stored(root: File, id: String, name: String = VrmViewerRoutes.MODEL_FILE): File {
        val dir = File(File(root, VrmViewerRoutes.MODELS_DIR), id)
        dir.mkdirs()
        val file = File(dir, name)
        file.writeText("glb")
        return file
    }

    @Test
    fun `viewerUrl uses the bundled default without a model`() {
        assertEquals("${Live2DViewerRoutes.VRM_VIEWER_URL}?default=1", VrmViewerRoutes.viewerUrl(null))
    }

    @Test
    fun `viewerUrl encodes the model base url`() {
        val url = VrmViewerRoutes.viewerUrl("https://appassets.androidplatform.net/vrm/model/abc/")
        assertTrue(url.startsWith("${Live2DViewerRoutes.VRM_VIEWER_URL}?model="))
        assertTrue(url.contains("%3A%2F%2F"))
        assertTrue(url.endsWith("abc%2Fmodel.vrm"))
    }

    @Test
    fun `model route serves only the token's file`() {
        val file = folder.newFile("model.vrm")
        val tokens = mapOf("a".repeat(32) to file)
        val route = VrmViewerRoutes.model("${"a".repeat(32)}/${VrmViewerRoutes.MODEL_FILE}", tokens)
        assertTrue(route is VrmViewerRoutes.Route.Staged)
        assertEquals("model/gltf-binary", (route as VrmViewerRoutes.Route.Staged).mimeType)
    }

    @Test
    fun `model route refuses every other path`() {
        val file = folder.newFile("model.vrm")
        val token = "b".repeat(32)
        val tokens = mapOf(token to file)
        assertEquals(VrmViewerRoutes.Route.Forbidden, VrmViewerRoutes.model(token, tokens))
        assertEquals(VrmViewerRoutes.Route.Forbidden, VrmViewerRoutes.model("$token/other.vrm", tokens))
        assertEquals(VrmViewerRoutes.Route.Forbidden, VrmViewerRoutes.model("$token/../models.json", tokens))
        assertEquals(VrmViewerRoutes.Route.Forbidden, VrmViewerRoutes.model("short/model.vrm", tokens))
    }

    @Test
    fun `persistedModelFile accepts only models id model vrm`() {
        val root = folder.newFolder("vrm")
        val file = stored(root, "abc123")
        assertEquals(file.canonicalFile, VrmViewerRoutes.persistedModelFile(root, file.path))

        val renamed = stored(root, "abc124", "model.glb")
        assertNull(VrmViewerRoutes.persistedModelFile(root, renamed.path))

        val outside = folder.newFile("model.vrm")
        assertNull(VrmViewerRoutes.persistedModelFile(root, outside.path))

        val moved = stored(root, "abc125")
        val parent = requireNotNull(moved.parentFile)
        parent.renameTo(File(parent.path + ".pending"))
        assertNull(VrmViewerRoutes.persistedModelFile(root, pending.path))
    }

    @Test
    fun `model id and file type rules`() {
        assertTrue(VrmViewerRoutes.isValidModelId("A1.b-c"))
        assertFalse(VrmViewerRoutes.isValidModelId(""))
        assertFalse(VrmViewerRoutes.isValidModelId("-leading"))
        assertFalse(VrmViewerRoutes.isValidModelId("abc.pending"))
        assertFalse(VrmViewerRoutes.isValidModelId("abc.old"))
        assertTrue(VrmViewerRoutes.isModelFile("x/y.vrm"))
        assertTrue(VrmViewerRoutes.isModelFile("x/y.GLB"))
        assertFalse(VrmViewerRoutes.isModelFile("x/y.json"))
    }

    @Test
    fun `storeDirectory creates the vrm root`() {
        val noBackup = folder.newFolder("noBackup")
        val root = VrmViewerRoutes.storeDirectory(noBackup)
        assertTrue(root != null && root.isDirectory)
        assertEquals("vrm", root!!.name)
    }

    @Test
    fun `viewer route delegates to the shared asset whitelist`() {
        assertTrue(VrmViewerRoutes.viewer("vrm/vrm_viewer.html") is VrmViewerRoutes.Route.Asset)
        assertEquals(VrmViewerRoutes.Route.Forbidden, VrmViewerRoutes.viewer("vrm/../models.json"))
    }
}
