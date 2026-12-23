package com.jingyu.jingyu_street3d_android

import java.io.File
import java.io.FileInputStream
import java.io.IOException

/** One view owns one current allowlist. Flutter supplies only verified entries. */
internal class RoomFiles(root: String) {
    private val privateRoot = File(root).canonicalFile
    private val files = mutableMapOf<String, File>()
    private val readers = mutableMapOf<String, MutableSet<FileInputStream>>()

    @Synchronized
    fun replace(entries: Map<*, *>) {
        val next = mutableMapOf<String, File>()
        for ((name, path) in entries) {
            if (name !is String || path !is String || !Regex("[a-f0-9]{64}[.]glb").matches(name)) continue
            val file = try { File(path).canonicalFile } catch (_: IOException) { continue }
            if (file.name != name || !file.startsWith(privateRoot)) continue
            if (file.parentFile?.parentFile?.name != "public-vrm") continue
            next[name] = file
        }
        for ((name, old) in files) {
            if (next[name] != old) readers.remove(name)?.toList()?.forEach { runCatching { it.close() } }
        }
        files.clear()
        files.putAll(next)
    }

    @Synchronized
    fun open(name: String): FileInputStream? {
        val file = files[name] ?: return null
        return try {
            val stream = object : FileInputStream(file) {
                override fun close() {
                    synchronized(this@RoomFiles) { readers[name]?.remove(this) }
                    super.close()
                }
            }
            readers.getOrPut(name) { mutableSetOf() }.add(stream)
            stream
        } catch (_: IOException) { null }
    }
}
