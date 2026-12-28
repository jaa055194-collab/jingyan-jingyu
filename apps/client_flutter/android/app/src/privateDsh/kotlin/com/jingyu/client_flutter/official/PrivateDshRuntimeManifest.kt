package com.jingyu.client_flutter.official

/** Raised when the bundled private manifest does not match the pinned schema-1 contract. */
class PrivateDshManifestException(message: String) : IllegalArgumentException(message)

internal data class PrivateDshArchive(
    val asset: String,
    val bytes: Long,
    val sha256: String,
    val uncompressedBytes: Long,
)

/**
 * The subset of the pinned DSH schema-1 manifest this adapter can verify and
 * launch. It is parsed without `org.json` so the contract can be tested on a
 * plain JVM before Android/Gradle wiring exists.
 */
internal data class PrivateDshRuntimeManifest(
    val schema: Int,
    val runtimeVersion: String,
    val abi: String,
    val archives: List<PrivateDshArchive>,
    val dshVersion: String,
    val nodeVersion: String,
    val launchArgv: List<String>,
    val launchEnv: Map<String, String>,
) {
    companion object {
        private val SHA256 = Regex("^[0-9a-f]{64}$")

        fun parse(json: String): PrivateDshRuntimeManifest {
            val root = try {
                PrivateManifestJson(json).parseObject()
            } catch (error: PrivateDshManifestException) {
                throw error
            } catch (error: Exception) {
                throw PrivateDshManifestException("manifest json is invalid: ${error.message ?: "parse error"}")
            }
            val schema = integer(root["schema"] ?: 1L, "schema").toInt()
            if (schema != 1) {
                throw PrivateDshManifestException("unsupported manifest schema: $schema; only schema 1 is pinned")
            }
            if (root.containsKey("layers")) {
                throw PrivateDshManifestException("manifest schema 1 must not contain layers")
            }
            val runtimeVersion = text(root, "runtimeVersion")
            val abi = text(root, "abi")
            if (abi !in SUPPORTED_ABIS) {
                throw PrivateDshManifestException("unsupported abi: $abi")
            }
            val rootfs = text(root, "rootfs")
            if (!ROOTFS_NAME.matches(rootfs) || !rootfs.endsWith(".tar.xz")) {
                throw PrivateDshManifestException("manifest rootfs must be one .tar.xz asset basename")
            }
            val rootfsFormat = root["rootfsFormat"]?.let { textValue(it, "rootfsFormat") }
            if (rootfsFormat != null && rootfsFormat != "tar.xz") {
                throw PrivateDshManifestException("manifest rootfsFormat must be tar.xz")
            }
            val bytes = integer(root["rootfsBytes"], "rootfsBytes")
            if (bytes <= 0) throw PrivateDshManifestException("manifest rootfsBytes must be positive")
            val sha = text(root, "rootfsSha256")
            if (!SHA256.matches(sha)) {
                throw PrivateDshManifestException("manifest rootfsSha256 must be 64 lowercase hex characters")
            }
            val uncompressed = root["uncompressedBytes"]?.let {
                integerValue(it, "uncompressedBytes").also { value ->
                    if (value < 0) throw PrivateDshManifestException("manifest uncompressedBytes must not be negative")
                }
            } ?: -1L
            val dshVersion = text(root, "dshVersion")
            val nodeVersion = text(root, "nodeVersion")
            val launch = root["launch"] as? Map<*, *>
                ?: throw PrivateDshManifestException("manifest launch must be an object")
            val argv = (launch["argv"] as? List<*>)
                ?.map { textValue(it, "launch.argv") }
                ?: throw PrivateDshManifestException("manifest launch.argv must be a string array")
            if (argv.isEmpty()) throw PrivateDshManifestException("manifest launch.argv must not be empty")
            val env = (launch["env"] as? Map<*, *>)
                ?.entries
                ?.associate { (key, value) -> textValue(key, "launch.env key") to textValue(value, "launch.env value") }
                ?: emptyMap()
            requirePlaceholder(argv, "{NATIVE_LIB_DIR}")
            requirePlaceholder(argv, "{ROOTFS}")
            requirePlaceholder(argv, "{PORT}")
            if (argv.count { it == "{GUEST_ENV}" } != 1) {
                throw PrivateDshManifestException("manifest launch.argv must contain exactly one {GUEST_ENV}")
            }
            return PrivateDshRuntimeManifest(
                schema = schema,
                runtimeVersion = runtimeVersion,
                abi = abi,
                archives = listOf(PrivateDshArchive(rootfs, bytes, sha, uncompressed)),
                dshVersion = dshVersion,
                nodeVersion = nodeVersion,
                launchArgv = argv,
                launchEnv = env,
            )
        }

        private fun requirePlaceholder(argv: List<String>, marker: String) {
            if (argv.none { it.contains(marker) }) {
                throw PrivateDshManifestException("manifest launch.argv is missing $marker")
            }
        }

        private fun text(map: Map<*, *>, key: String): String {
            val value = map[key] ?: throw PrivateDshManifestException("manifest $key is required")
            return textValue(value, key)
        }

        private fun textValue(value: Any?, key: String): String {
            val text = value as? String ?: throw PrivateDshManifestException("manifest $key must be a string")
            if (text.isBlank()) throw PrivateDshManifestException("manifest $key must not be blank")
            return text
        }

        private fun integer(value: Any?, key: String): Long {
            val raw = value ?: throw PrivateDshManifestException("manifest $key is required")
            return integerValue(raw, key)
        }

        private fun integerValue(value: Any?, key: String): Long =
            (value as? Long) ?: throw PrivateDshManifestException("manifest $key must be an integer")

        private val ROOTFS_NAME = Regex("""[A-Za-z0-9][A-Za-z0-9._-]*""")
        private val SUPPORTED_ABIS = setOf("arm64-v8a", "x86_64")
    }
}

/** Small JSON reader for the manifest; the adapter intentionally has no Android JSON dependency. */
private class PrivateManifestJson(private val source: String) {
    private var at = if (source.startsWith("\uFEFF")) 1 else 0

    fun parseObject(): Map<*, *> {
        val value = value()
        skipSpace()
        if (at != source.length) fail("trailing content")
        return value as? Map<*, *> ?: fail("top-level manifest must be an object")
    }

    private fun value(): Any? {
        skipSpace()
        if (at >= source.length) fail("unexpected end")
        return when (val ch = source[at]) {
            '{' -> objectValue()
            '[' -> arrayValue()
            '"' -> stringValue()
            't' -> literal("true", true)
            'f' -> literal("false", false)
            'n' -> literal("null", null)
            '-' -> numberValue()
            else -> if (ch in '0'..'9') numberValue() else fail("unexpected character '$ch'")
        }
    }

    private fun objectValue(): Map<String, Any?> {
        expect('{')
        val out = LinkedHashMap<String, Any?>()
        skipSpace()
        if (peek('}')) {
            at++
            return out
        }
        while (true) {
            skipSpace()
            if (!peek('"')) fail("object key must be a string")
            val key = stringValue()
            skipSpace()
            expect(':')
            out[key] = value()
            skipSpace()
            when {
                peek(',') -> at++
                peek('}') -> {
                    at++
                    return out
                }
                else -> fail("expected ',' or '}'")
            }
        }
    }

    private fun arrayValue(): List<Any?> {
        expect('[')
        val out = ArrayList<Any?>()
        skipSpace()
        if (peek(']')) {
            at++
            return out
        }
        while (true) {
            out += value()
            skipSpace()
            when {
                peek(',') -> at++
                peek(']') -> {
                    at++
                    return out
                }
                else -> fail("expected ',' or ']'")
            }
        }
    }

    private fun stringValue(): String {
        expect('"')
        val out = StringBuilder()
        while (at < source.length) {
            val ch = source[at++]
            when (ch) {
                '"' -> return out.toString()
                '\\' -> {
                    if (at >= source.length) fail("unfinished escape")
                    when (val escaped = source[at++]) {
                        '"', '\\', '/' -> out.append(escaped)
                        'b' -> out.append('\b')
                        'f' -> out.append('\u000C')
                        'n' -> out.append('\n')
                        'r' -> out.append('\r')
                        't' -> out.append('\t')
                        'u' -> {
                            if (at + 4 > source.length) fail("unfinished unicode escape")
                            val code = source.substring(at, at + 4).toIntOrNull(16) ?: fail("invalid unicode escape")
                            at += 4
                            out.append(code.toChar())
                        }
                        else -> fail("invalid escape '\\$escaped'")
                    }
                }
                else -> {
                    if (ch.code < 0x20) fail("unescaped control character")
                    out.append(ch)
                }
            }
        }
        fail("unterminated string")
    }

    private fun numberValue(): Any {
        val start = at
        if (peek('-')) at++
        if (at >= source.length || source[at] !in '0'..'9') fail("invalid number")
        if (source[at] == '0') at++ else while (at < source.length && source[at] in '0'..'9') at++
        var integral = true
        if (at < source.length && source[at] == '.') {
            integral = false
            at++
            if (at >= source.length || source[at] !in '0'..'9') fail("invalid fraction")
            while (at < source.length && source[at] in '0'..'9') at++
        }
        if (at < source.length && (source[at] == 'e' || source[at] == 'E')) {
            integral = false
            at++
            if (at < source.length && (source[at] == '+' || source[at] == '-')) at++
            if (at >= source.length || source[at] !in '0'..'9') fail("invalid exponent")
            while (at < source.length && source[at] in '0'..'9') at++
        }
        val text = source.substring(start, at)
        return if (integral) text.toLongOrNull() ?: fail("integer out of range") else text.toDoubleOrNull() ?: fail("invalid number")
    }

    private fun literal(word: String, value: Any?): Any? {
        if (!source.startsWith(word, at)) fail("invalid literal")
        at += word.length
        return value
    }

    private fun expect(ch: Char) {
        if (!peek(ch)) fail("expected '$ch'")
        at++
    }

    private fun peek(ch: Char): Boolean = at < source.length && source[at] == ch

    private fun skipSpace() {
        while (at < source.length && source[at] in " \t\r\n") at++
    }

    private fun fail(message: String): Nothing = throw PrivateDshManifestException("manifest json: $message at $at")
}
