package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PrivateDshLaunchPlanTest {
    @Test
    fun `launch plan expands manifest placeholders and injects guest environment exactly once`() {
        // Break caught: wrong placeholder expansion or duplicated GUEST_ENV would
        // launch PRoot against the wrong rootfs/tmp/port or lose account-specific
        // environment supplied by the private host.
        val plan = PrivateDshLaunchPlan.from(
            launchArgv = listOf(
                "{NATIVE_LIB_DIR}/libproot-loader.so",
                "-r", "{ROOTFS}",
                "-w", "/root",
                "/usr/bin/env", "{GUEST_ENV}",
                "/usr/local/bin/dsh", "web", "--port", "{PORT}",
            ),
            launchEnv = mapOf("PROOT_TMP_DIR" to "{TMP}", "DSH_HOME" to "/root/.dsh"),
            nativeLibDir = "/data/app/lib/arm64",
            rootfs = "/data/user/0/app/files/runtime/rootfs",
            tmp = "/data/user/0/app/cache/proot-tmp",
            port = 4317,
            guestEnv = linkedMapOf("DSH_ACCOUNT" to "owner", "PATH" to "/usr/local/bin:/usr/bin"),
        )

        assertEquals(
            listOf(
                "/data/app/lib/arm64/libproot-loader.so",
                "-r", "/data/user/0/app/files/runtime/rootfs",
                "-w", "/root",
                "/usr/bin/env",
                "DSH_ACCOUNT=owner",
                "PATH=/usr/local/bin:/usr/bin",
                "/usr/local/bin/dsh", "web", "--port", "4317",
            ),
            plan.argv,
        )
        assertEquals(
            mapOf("PROOT_TMP_DIR" to "/data/user/0/app/cache/proot-tmp", "DSH_HOME" to "/root/.dsh"),
            plan.environment,
        )
        assertEquals("http://127.0.0.1:4317", plan.baseUrl)
        assertEquals(4317, plan.port)
        assertEquals(1, plan.argv.count { it == "DSH_ACCOUNT=owner" })
    }

    @Test
    fun `token parser accepts only loopback ready urls and never treats prose as a grant`() {
        // Break caught: a permissive token parser could hand the public shell a
        // remote URL or text that merely mentions token=, bypassing the runtime's
        // loopback launch grant.
        assertEquals(
            PrivateDshReadyLine(baseUrl = "http://127.0.0.1:4317", token = "abc_DEF-ghi"),
            PrivateDshLaunchPlan.parseReadyLine("dsh web: http://127.0.0.1:4317/?token=abc_DEF-ghi"),
        )
        assertEquals(null, PrivateDshLaunchPlan.parseReadyLine("ready https://localhost:4317/#token=token%20value"))
        assertEquals(null, PrivateDshLaunchPlan.parseReadyLine("https://example.test/?token=abc"))
        assertEquals(null, PrivateDshLaunchPlan.parseReadyLine("token=abc without a URL"))
        assertEquals(null, PrivateDshLaunchPlan.parseReadyLine("http://127.0.0.1:4317/?token="))
        assertEquals(null, PrivateDshLaunchPlan.parseReadyLine("dsh web: http://127.0.0.1:4317/?token=abc.def-ghi_jkl~mno"))
    }

    @Test
    fun `stop plan terminates dsh first then quits proot and never uses plain destroy`() {
        // Break caught: reversing the signals or replacing them with
        // Process.destroy() would leave PRoot tracees alive after the public
        // coordinator believes a stop was submitted.
        val plan = PrivateDshStopPlan.default()

        assertEquals(listOf("SIGTERM node", "SIGQUIT proot"), plan.steps)
        assertFalse(plan.usesPlainDestroy)
    }
    @Test
    fun `unsupported placeholder is rejected instead of silently launched`() {
        // Break caught: an unknown {PLACEHOLDER} left in argv/env would launch
        // PRoot with a literal marker. The plan must fail closed, and the
        // placeholder pattern must stay ICU-safe on Android (escaped closing
        // brace), because Android's com.android.icu regex rejects a bare `}`.
        val failure = runCatching {
            PrivateDshLaunchPlan.from(
                launchArgv = listOf(
                    "{NATIVE_LIB_DIR}/libproot.so",
                    "-r", "{ROOTFS}",
                    "{GUEST_ENV}",
                    "{UNKNOWN}",
                ),
                launchEnv = emptyMap(),
                nativeLibDir = "/data/app/lib/x86_64",
                rootfs = "/data/user/0/app/files/runtime/rootfs",
                tmp = "/data/user/0/app/cache/proot-tmp",
                port = 4317,
                guestEnv = emptyMap(),
            )
        }.exceptionOrNull()
        assertTrue(failure is IllegalArgumentException)
        assertTrue(failure?.message?.contains("{UNKNOWN}") == true)
    }

}
