package com.jingyu.client_flutter.official

import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.StandardCopyOption

/** Adapt the verified guest at startup, including already installed v13 roots. */
internal object PrivateDshGuestFiles {
    private fun child(root: File, relative: String): File {
        val realRoot = root.canonicalFile
        val file = File(realRoot, relative)
        require(file.canonicalFile == file && !Files.isSymbolicLink(file.toPath()))
        return file
    }

    fun repairLaunchers(root: File) {
        for (name in listOf("pnpm.mjs", "pnpx.mjs", "pnpm.cjs", "pnpx.cjs")) {
            val file = child(root, "usr/local/lib/node_modules/pnpm/bin/$name")
            if (!Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS) || file.canExecute()) continue
            check(file.setExecutable(true, true)) { "pnpm launcher mode could not be restored" }
        }
    }

    private fun publish(target: File, bytes: ByteArray) {
        val temporary = Files.createTempFile(target.parentFile!!.toPath(), ".jingyu-", ".tmp")
        try {
            Files.write(temporary, bytes)
            Files.move(temporary, target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } finally {
            Files.deleteIfExists(temporary)
        }
    }

    // Do not edit the pinned archive, the boot shim or the user's profile.
    // The additional extension only exists in the local synthetic-owner mode.
    fun sessionOverlay(root: File, argv: List<String>, source: ByteArray, persona: ByteArray): List<String> {
        val original = "/etc/dsh-app/dsh-web.patch.yml"
        val overlay = "/etc/dsh-app/jingyu-web.patch.yml"
        require(argv.last().contains("--patch $original "))
        val upstream = child(root, original.drop(1))
        require(upstream.isFile && upstream.length() in 1..1048576)
        // An automatic credential dialog makes the selected conversation
        // inert while the local shell is still verifying it. Keep explicit
        // model settings available without simulating a desktop bridge.
        val extra = "\n- id: ui-settings-models\n" +
            "  name: '@deepseek-ai/dsh-client-ui-settings-models'\n" +
            "  config:\n    credentialOnboarding: false\n" +
            "- insert:\n    - id: jingyu-local-sessions\n      name: /opt/jingyu-local-sessions.mjs\n"
        publish(child(root, "opt/jingyu-persona.mjs"), persona)
        publish(child(root, "opt/jingyu-local-sessions.mjs"), source)
        publish(child(root, overlay.drop(1)), upstream.readBytes() + extra.toByteArray())
        return argv.dropLast(1) + argv.last().replace("--patch $original ", "--patch $overlay ")
    }
}
