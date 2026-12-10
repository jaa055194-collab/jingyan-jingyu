package com.jingyu.client_flutter

import java.io.File
import java.io.IOException
import java.security.SecureRandom

/**
 * Pure path and route rules for the VRM viewer WebView. Nothing here touches android.*,
 * so a plain JVM unit test can cover it.
 *
 * - Viewer pages and the bundled default model come from
 *   `https://appassets.androidplatform.net/live2d/viewer/...` (the same whitelist as Live2D's
 *   viewer; [Live2DViewerRoutes.viewer] answers every request).
 * - A device model comes from `https://appassets.androidplatform.net/vrm/model/<token>/model.vrm`.
 *   The token is 128 random bits in hex, issued for exactly one stored model file. The file must
 *   be `<noBackupFilesDir>/vrm/models/<id>/model.vrm` with a valid model id; an unknown token, an
 *   unsafe path, a type other than `.vrm`/`.glb`, or a path that canonicalizes outside the model
 *   directory is [Route.Forbidden]; a missing file is [Route.NotFound].
 *
 * The origin and asset loader domain are shared with the Live2D viewer.
 */
internal object VrmViewerRoutes {
    const val DOMAIN = Live2DViewerRoutes.DOMAIN
    const val ORIGIN = Live2DViewerRoutes.ORIGIN

    /** Device model route: `/vrm/model/<token>/<file>`. */
    const val MODEL_PREFIX = "/vrm/model/"

    /** Store root name under noBackupFilesDir, next to `live2d`. */
    const val STORE_DIR = "vrm"
    const val MODELS_DIR = "models"

    /** The only file name a stored model uses inside `models/<id>/`. */
    const val MODEL_FILE = "model.vrm"

    /** Model file types the viewer route serves. */
    val MODEL_FILE_TYPES = listOf(".vrm", ".glb")

    private val MODEL_ID = Regex("[A-Za-z0-9][A-Za-z0-9._-]{0,127}")

    sealed interface Route {
        data class Asset(val assetPath: String, val mimeType: String) : Route
        data class Staged(val file: File, val mimeType: String) : Route
        object NotFound : Route
        object Forbidden : Route
    }

    /** [suffix] is the decoded path after [Live2DViewerRoutes.VIEWER_PREFIX]. */
    fun viewer(suffix: String): Route = when (val route = Live2DViewerRoutes.viewer(suffix)) {
        is Live2DViewerRoutes.Route.Asset -> Route.Asset(route.assetPath, route.mimeType)
        is Live2DViewerRoutes.Route.Staged -> Route.Staged(route.file, route.mimeType)
        Live2DViewerRoutes.Route.NotFound -> Route.NotFound
        Live2DViewerRoutes.Route.Forbidden -> Route.Forbidden
    }

    /** The viewer page URL for a stored model ([baseUrl] ends in `/`), or the bundled one. */
    fun viewerUrl(modelBaseUrl: String?): String {
        val base = Live2DViewerRoutes.VRM_VIEWER_URL
        if (modelBaseUrl == null) return "$base?default=1"
        return "$base?model=${encodeQuery(modelBaseUrl + MODEL_FILE)}"
    }

    /** Percent-encodes everything a query value may not carry unescaped. */
    fun encodeQuery(value: String): String {
        val out = StringBuilder(value.length + 8)
        for (ch in value) {
            if (ch.isLetterOrDigit() || ch in "-._~") out.append(ch)
            else out.append('%').append("%02X".format(ch.code))
        }
        return out.toString()
    }

    /**
     * [suffix] is the decoded path after [MODEL_PREFIX]; [tokens] maps each issued token to the
     * canonical model file it serves. Only `<token>/model.vrm` resolves; every other path is
     * forbidden, so this route can never read anything but the one stored file.
     */
    fun model(suffix: String, tokens: Map<String, File>): Route {
        val slash = suffix.indexOf('/')
        if (slash < 0) return Route.Forbidden
        val token = suffix.substring(0, slash)
        val file = if (isToken(token)) tokens[token] else null
        val relative = suffix.substring(slash + 1)
        if (file == null || relative != MODEL_FILE) return Route.Forbidden
        return if (file.isFile) Route.Staged(file, modelMimeType(file.name)) else Route.NotFound
    }

    fun isModelFile(path: String): Boolean =
        path.lowercase().let { lower -> MODEL_FILE_TYPES.any { lower.endsWith(it) } }

    fun isValidModelId(id: String): Boolean =
        MODEL_ID.matches(id) &&
            !id.lowercase().endsWith(".pending") &&
            !id.lowercase().endsWith(".old")

    /** [noBackupDir]/vrm, created when missing; canonical, or null when it cannot be made. */
    fun storeDirectory(noBackupDir: File?): File? {
        val dir = File(noBackupDir ?: return null, STORE_DIR)
        if (!dir.isDirectory) dir.mkdirs()
        return canonical(dir)?.takeIf { it.isDirectory }
    }

    /**
     * The canonical form of [file] if it is exactly `<storeRoot>/models/<id>/model.vrm` with a
     * valid [id], else null. This is the only file a token may be issued for.
     */
    fun persistedModelFile(storeRoot: File, file: String): File? {
        if (file.indexOf('\u0000') >= 0 || !File(file).isAbsolute) return null
        val models = canonical(File(storeRoot, MODELS_DIR)) ?: return null
        val canonical = canonical(File(file)) ?: return null
        val dir = canonical.parentFile ?: return null
        if (dir.parentFile != models) return null
        if (!isValidModelId(dir.name)) return null
        if (canonical.name != MODEL_FILE) return null
        return if (canonical.isFile) canonical else null
    }

    /** Relative, `/`-separated, and free of empty, `.` and `..` segments. */
    fun isSafeRelativePath(path: String): Boolean =
        path.isNotEmpty() && path.indexOf('\\') < 0 && path.indexOf('\u0000') < 0 &&
            path.split('/').none { it.isEmpty() || it == "." || it == ".." }

    fun isStrictDescendant(root: File, file: File): Boolean {
        val prefix = root.path.trimEnd(File.separatorChar) + File.separatorChar
        return file.path.length > prefix.length && file.path.startsWith(prefix)
    }

    fun isToken(value: String): Boolean =
        value.length == 32 && value.all { it in '0'..'9' || it in 'a'..'f' }

    fun newToken(random: SecureRandom): String {
        val bytes = ByteArray(16)
        random.nextBytes(bytes)
        return bytes.joinToString("") { (it.toInt() and 0xff).toString(16).padStart(2, '0') }
    }

    fun modelBaseUrl(token: String): String = "$ORIGIN$MODEL_PREFIX$token/"

    fun modelMimeType(name: String): String =
        when (name.substringAfterLast('.', "").lowercase()) {
            "vrm", "glb" -> "model/gltf-binary"
            else -> "application/octet-stream"
        }

    private fun canonical(file: File): File? =
        try {
            file.canonicalFile
        } catch (e: IOException) {
            null
        }
}