package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PrivateDshRuntimeManifestTest {
    @Test
    fun `schema one manifest preserves pinned runtime launch fields`() {
        // Break caught: a schema-1 parser that drops launch argv/env, hashes,
        // archive bytes, ABI, or DSH/Node versions cannot build or verify the
        // pinned private runtime.
        val manifest = PrivateDshRuntimeManifest.parse(
            """
            {
              "schema": 1,
              "runtimeVersion": "r17-dsh0.3.0-rc.2-node24.22.3-ubuntu24.04.5-3909bb1ea8f6",
              "abi": "arm64-v8a",
              "rootfs": "rootfs-arm64-v8a.tar.xz",
              "rootfsBytes": 201216924,
              "rootfsSha256": "3ae6340afc6c794aa813fcf78ad45a4210a4269731338b6cc9fa28101589515d",
              "uncompressedBytes": 956301312,
              "dshVersion": "0.3.0-rc.2",
              "nodeVersion": "24.22.3",
              "launch": {
                "argv": ["{NATIVE_LIB_DIR}/libproot-loader.so", "-r", "{ROOTFS}", "-b", "/dev", "/usr/bin/env", "{GUEST_ENV}", "/usr/local/bin/dsh", "web", "--port", "{PORT}"],
                "env": {"PROOT_TMP_DIR": "{TMP}", "HOME": "/root"}
              }
            }
            """.trimIndent(),
        )

        assertEquals(1, manifest.schema)
        assertEquals("r17-dsh0.3.0-rc.2-node24.22.3-ubuntu24.04.5-3909bb1ea8f6", manifest.runtimeVersion)
        assertEquals("arm64-v8a", manifest.abi)
        assertEquals("0.3.0-rc.2", manifest.dshVersion)
        assertEquals("24.22.3", manifest.nodeVersion)
        assertEquals(1, manifest.archives.size)
        assertEquals("rootfs-arm64-v8a.tar.xz", manifest.archives[0].asset)
        assertEquals(201216924L, manifest.archives[0].bytes)
        assertEquals("3ae6340afc6c794aa813fcf78ad45a4210a4269731338b6cc9fa28101589515d", manifest.archives[0].sha256)
        assertEquals(956301312L, manifest.archives[0].uncompressedBytes)
        assertEquals("{GUEST_ENV}", manifest.launchArgv[6])
        assertEquals("/usr/local/bin/dsh", manifest.launchArgv[7])
        assertEquals("{TMP}", manifest.launchEnv["PROOT_TMP_DIR"])
    }

    @Test
    fun `schema one manifest requires exactly one rootfs archive and a supported abi`() {
        // Break caught: accepting a layered schema-2 bundle, an unsupported ABI,
        // or a missing archive hash would let the driver install/start a bundle
        // this pinned adapter was not built to verify.
        val layered = """
            {"schema": 2, "runtimeVersion": "v", "abi": "arm64-v8a", "layers": {}}
        """.trimIndent()
        val badAbi = """
            {"schema": 1, "runtimeVersion": "v", "abi": "armeabi-v7a", "rootfs": "rootfs.tar.xz", "rootfsBytes": 1, "rootfsSha256": "${"a".repeat(64)}", "uncompressedBytes": 2, "dshVersion": "d", "nodeVersion": "n"}
        """.trimIndent()
        val missingHash = """
            {"schema": 1, "runtimeVersion": "v", "abi": "arm64-v8a", "rootfs": "rootfs.tar.xz", "rootfsBytes": 1, "uncompressedBytes": 2, "dshVersion": "d", "nodeVersion": "n"}
        """.trimIndent()

        assertPrivateManifestRejected(layered, "schema")
        assertPrivateManifestRejected(badAbi, "abi")
        assertPrivateManifestRejected(missingHash, "sha256")
    }
}

private fun assertPrivateManifestRejected(json: String, marker: String) {
    try {
        PrivateDshRuntimeManifest.parse(json)
        throw AssertionError("manifest should have been rejected")
    } catch (expected: PrivateDshManifestException) {
        assertTrue(expected.message.orEmpty().contains(marker, ignoreCase = true))
    }
}
