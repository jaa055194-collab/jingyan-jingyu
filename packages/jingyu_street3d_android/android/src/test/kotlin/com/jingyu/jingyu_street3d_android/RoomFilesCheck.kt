package com.jingyu.jingyu_street3d_android

import java.io.IOException
import java.nio.file.Files

class RoomFilesTest {
    @org.junit.Test
    fun authorizedReadSwitchAndRevoke() {
    val root = Files.createTempDirectory("room-files").toFile()
    try {
        val files = RoomFiles(root.path)
        val name = "a".repeat(64) + ".glb"
        val first = root.resolve("public-vrm/one/$name")
        val second = root.resolve("public-vrm/two/$name")
        first.parentFile.mkdirs()
        second.parentFile.mkdirs()
        first.writeBytes(byteArrayOf(1, 2))
        second.writeBytes(byteArrayOf(3, 4))
        check(files.open(name) == null)
        files.replace(mapOf(name to first.path))
        val previous = checkNotNull(files.open(name))
        check(previous.read() == 1)
        files.replace(mapOf(name to second.path))
        check(runCatching { previous.read() }.exceptionOrNull() is IOException)
        val current = checkNotNull(files.open(name))
        check(current.read() == 3)
        files.replace(emptyMap<String, String>())
        check(runCatching { current.read() }.exceptionOrNull() is IOException)
        check(files.open(name) == null && first.exists() && second.exists())
        println("PASS: authorized read, account switch, revoke, source retention")
    } finally {
        root.deleteRecursively()
    }
    }
}
