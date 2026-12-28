package com.jingyu.client_flutter.official

internal data class PrivateDshReadyLine(
    val baseUrl: String,
    val token: String,
)

internal data class PrivateDshLaunchPlan(
    val argv: List<String>,
    val environment: Map<String, String>,
    val baseUrl: String,
    val port: Int,
) {
    companion object {
        private val GUEST_ENV = "{GUEST_ENV}"
        // Android uses the ICU regex engine, which rejects an unescaped closing
        // brace (`PatternSyntaxException` from `PatternNative.compileImpl`) even
        // though the host JVM accepts it. Escape both braces so the placeholder
        // pattern compiles on-device as well as in host-side JUnit tests.
        private val PLACEHOLDER = Regex("""\{[A-Z][A-Z0-9_]*\}""")
        private val ENV_KEY = Regex("""[A-Za-z_][A-Za-z0-9_]*""")
        private val READY_LINE = Regex("""^dsh web: http://127\.0\.0\.1:(\d+)/\?token=([A-Za-z0-9_-]+)[ \t]*$""")

        fun from(
            launchArgv: List<String>,
            launchEnv: Map<String, String>,
            nativeLibDir: String,
            rootfs: String,
            tmp: String,
            port: Int,
            guestEnv: Map<String, String>,
        ): PrivateDshLaunchPlan {
            require(port in 1..65535) { "launch port must be in 1..65535" }
            require(nativeLibDir.isNotBlank() && rootfs.isNotBlank() && tmp.isNotBlank()) {
                "launch paths must not be blank"
            }
            val replacements = mapOf(
                "{NATIVE_LIB_DIR}" to nativeLibDir,
                "{ROOTFS}" to rootfs,
                "{TMP}" to tmp,
                "{PORT}" to port.toString(),
            )
            fun expand(value: String, what: String): String {
                recycle(value, what)
                var result = value
                replacements.forEach { (marker, replacement) -> result = result.replace(marker, replacement) }
                if (result.contains(GUEST_ENV)) result = result.replace(GUEST_ENV, "")
                val unresolved = PLACEHOLDER.find(result)?.value
                require(unresolved == null) { "$what contains unsupported placeholder $unresolved" }
                return result
            }

            require(launchArgv.isNotEmpty()) { "launch.argv is empty" }
            require(launchArgv.count { it == GUEST_ENV } == 1) {
                "launch.argv must contain exactly one $GUEST_ENV element"
            }
            val guestAssignments = guestEnv.map { (key, value) ->
                require(ENV_KEY.matches(key)) { "guest environment key is invalid" }
                recycle(value, "guest environment value")
                "$key=$value"
            }
            val argv = ArrayList<String>(launchArgv.size + guestAssignments.size)
            for (arg in launchArgv) {
                if (arg == GUEST_ENV) {
                    argv.addAll(guestAssignments)
                } else {
                    argv += expand(arg, "launch.argv")
                }
            }
            val executable = argv.first().substringAfterLast('/')
            require(executable == "libproot.so" || executable == "libproot-loader.so") {
                "launch.argv must use the PRoot-only launcher"
            }

            val environment = launchEnv.mapValues { (key, value) ->
                recycle(key, "launch.env key")
                require(key.isNotEmpty() && '=' !in key) { "launch.env key is invalid" }
                expand(value, "launch.env")
            }
            return PrivateDshLaunchPlan(
                argv = argv,
                environment = environment,
                baseUrl = "http://127.0.0.1:$port",
                port = port,
            )
        }

        fun parseReadyLine(line: String): PrivateDshReadyLine? {
            val match = READY_LINE.matchEntire(line) ?: return null
            val port = match.groupValues[1].toIntOrNull() ?: return null
            if (port !in 1..65535) return null
            val token = match.groupValues[2]
            if (token.isEmpty()) return null
            return PrivateDshReadyLine("http://127.0.0.1:$port", token)
        }

        private fun recycle(value: String, what: String) {
            require('\u0000' !in value && '\r' !in value && '\n' !in value) {
                "$what contains a forbidden control character"
            }
        }
    }
}

/**
 * Nominal PRoot stop order: ask DSH (Node) to dispose through its PID file,
 * then SIGQUIT the PRoot parent which reaps every remaining tracee. PRoot
 * ignores SIGTERM/SIGINT, so a plain Process.destroy() is never the plan.
 */
internal data class PrivateDshStopPlan(
    val steps: List<String>,
    val usesPlainDestroy: Boolean,
    val nodeGraceMs: Long,
    val quitGraceMs: Long,
) {
    companion object {
        fun default(): PrivateDshStopPlan = PrivateDshStopPlan(
            steps = listOf("SIGTERM node", "SIGQUIT proot"),
            usesPlainDestroy = false,
            nodeGraceMs = 5_000,
            quitGraceMs = 2_000,
        )
    }
}
