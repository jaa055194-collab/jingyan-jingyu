package com.jingyu.client_flutter.official

import java.io.File
import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class PrivateDshSessionAdapterTest {
    @get:Rule val folder = TemporaryFolder()

    @Test
    fun `only the bound synthetic owner can import an empty local seed`() {
        val owner = "local_" + "a".repeat(32)
        val profile = "local_" + "b".repeat(24)
        val binding = OfficialAgentBinding(
            schemaVersion = 1, presetId = "jingyu-persona", sessionId = "dsh-abc-1",
            runtimeGeneration = 3, ownerAccountId = owner, aiProfileId = profile,
            aiAccountId = "local-ai-1", aiDisplayName = "本机小鲸",
            conversationId = "local-conversation-$profile", personaVersion = 1,
            personaDigest = "c".repeat(64), authGeneration = 1, bindingDigest = "d".repeat(64),
            modelScope = OfficialAgentModelScope(emptyList(), emptyList(), true),
            state = OfficialAgentBindingState.ACTIVE, createdAtMs = 1, updatedAtMs = 1, retiredReason = null,
        )
        val raw = """{"metadata":{"kind":"jingyu.official.history-seed","schemaVersion":1,"ownerAccountId":"$owner","aiProfileId":"$profile","aiAccountId":"local-ai-1","conversationId":"local-conversation-$profile","authGeneration":1,"sessionGeneration":2,"sourceCutoffSeq":0,"sourceRevision":0,"header":{"system":""},"personaVersion":1,"importBatchId":"batch","bindingDigest":"${binding.bindingDigest}"},"boundary":0,"events":[]}"""
        fun request(json: String) = OfficialSessionCreateRequest(
            owner, "dsh-abc-1", 1, 2, json, officialAgentPromptDigest(json), 0, 0, profile, "local-ai-1", "batch",
        )
        val seed = request(raw)
        assertTrue(PrivateDshSessions.validLocalSeed(seed, binding))
        for (bad in listOf(
            seed.copy(account = "host"), seed.copy(sessionGeneration = 3), seed.copy(authGeneration = 2),
            seed.copy(seedDigest = "0".repeat(64)), seed.copy(aiAccountId = "other"),
            request(raw.replace("[]", "[{}]")), request(raw.replace("\"system\":\"\"", "\"system\":\"unexpected\"")),
            request(raw.replace("\"sourceCutoffSeq\":0", "\"sourceCutoffSeq\":1")),
        )) assertFalse(PrivateDshSessions.validLocalSeed(bad, binding))
    }

    @Test
    fun `overlay replaces neither the original patch nor a user profile on restart`() {
        val root = folder.newFolder("rootfs")
        val base = File(root, "etc/dsh-app").also { it.mkdirs() }
        File(root, "opt").mkdirs()
        val original = File(base, "dsh-web.patch.yml").apply { writeText("- id: upstream\n") }
        val profile = File(root, "root/.dsh/profiles/web/package.json").apply {
            parentFile!!.mkdirs()
            writeText("""{"dependencies":{"example":"1.0.0"}}""")
        }
        val argv = listOf("/bin/sh", "-c", "dsh web --patch /etc/dsh-app/dsh-web.patch.yml --no-open")
        repeat(2) {
            val result = PrivateDshGuestFiles.sessionOverlay(root, argv, "export function apply() {}".toByteArray(), byteArrayOf(1))
            assertTrue(result.last().contains("--patch /etc/dsh-app/jingyu-web.patch.yml "))
            assertEquals("- id: upstream\n", original.readText())
            assertEquals("""{"dependencies":{"example":"1.0.0"}}""", profile.readText())
            val patch = File(base, "jingyu-web.patch.yml").readText().replace("\r\n", "\n")
            assertEquals(1, patch.lines().count { it.contains("id: jingyu-local") })
            // Only suppress the automatic dialog. The existing settings and
            // plugin configuration must survive repeated local starts.
            assertTrue(patch.startsWith(original.readText()))
            assertTrue(patch.contains("\n- id: ui-settings-models\n  name: '@deepseek-ai/dsh-client-ui-settings-models'\n  config:\n    credentialOnboarding: false\n"))
            assertEquals(1, patch.lines().count { it.trim().startsWith("credentialOnboarding:") })
        }
    }

    @Test
    fun `launcher repair ignores unrelated files and refuses symlinks`() {
        val root = folder.newFolder("guest")
        val bin = File(root, "usr/local/lib/node_modules/pnpm/bin").also { it.mkdirs() }
        val launcher = File(bin, "pnpm.mjs").apply { writeText("test") }
        val other = File(bin, "other").apply { writeText("unchanged") }
        if (File.separatorChar == '/') launcher.setExecutable(false, false)
        PrivateDshGuestFiles.repairLaunchers(root)
        assertTrue(launcher.canExecute())
        assertEquals("unchanged", other.readText())
        if (File.separatorChar == '/') {
            Files.createSymbolicLink(File(bin, "pnpx.mjs").toPath(), other.toPath())
            assertTrue(runCatching { PrivateDshGuestFiles.repairLaunchers(root) }.isFailure)
        }
    }
}
