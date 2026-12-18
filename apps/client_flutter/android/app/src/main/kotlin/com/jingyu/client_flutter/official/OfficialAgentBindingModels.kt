package com.jingyu.client_flutter.official

import java.security.MessageDigest

/**
 * Pure-JVM wire contract for the R3/G3a runtime-layer agent binding delivery
 * (`jingyu/official_runtime`: `bindAgentMaterial` / `revokeAgentBinding`).
 *
 * It mirrors the Flutter side (`official_agent_binding_channel.dart`) and the
 * `AgentPresetBinding` JSON shape defined in `packages/jingyu_core`. Nothing
 * here touches Android, so the codec, the semantic checks and the coordinator
 * ledger are all unit-testable on the JVM.
 *
 * Security:
 *  - `persona.prompt` is internal material. It travels in the model and is
 *    handed to the private driver only; it is never put into receipts, status,
 *    errors or logs, and decode errors name a field, never a value.
 *  - No token, credential or host path is part of this payload; the bridge adds
 *    nothing beyond the fields below.
 *  - Unknown additive fields are ignored at every level; missing required
 *    fields and wrong types are rejected (`bad_args` on the channel, see
 *    [OfficialAgentBindingArgs]) instead of being guessed.
 *  - Semantic rejections that depend on the delivery contract or on runtime
 *    state (unsupported schema/preset, non-deliverable state, owner mismatch,
 *    stale generation, engine not running, driver unavailable) are settled as
 *    a receipt with a stable [OfficialAgentBindingReason] code.
 */

/** Fixed identifiers of the R3/G3a binding delivery contract. */
object OfficialAgentBindingContract {
    /** The only preset this contract delivers; any other id is invalid material. */
    const val PRESET_ID = "jingyu-persona"

    /** Supported material and binding schema version. */
    const val SCHEMA_VERSION = 1

    /** MethodChannel methods on `jingyu/official_runtime`. */
    const val BIND_METHOD = "bindAgentMaterial"
    const val REVOKE_METHOD = "revokeAgentBinding"

    /** MethodChannel argument keys. */
    const val MATERIAL_ARG = "material"
    const val ACCOUNT_ARG = "account"
    const val AI_ID_ARG = "aiId"
}

/**
 * Stable machine-readable reason codes. Receipts and driver outcomes carry
 * only these codes (or [RUNTIME_UNAVAILABLE] for anything unknown), never
 * free-form text, so nothing derived from material/credentials can leak.
 */
object OfficialAgentBindingReason {
    /** The runtime is not in [OfficialPhase.RUNNING]; nothing can be bound. */
    const val ENGINE_NOT_RUNNING = "engine_not_running"

    /** Requested account is empty or differs from the running instance's account. */
    const val ACCOUNT_MISMATCH = "account_mismatch"

    /** Material is structurally valid but violates the delivery contract. */
    const val INVALID_MATERIAL = "invalid_material"

    /**
     * A revoked, superseded or already-consumed authGeneration was replayed, or
     * a persona/identity change tried to reuse a live generation. A changed
     * canonical digest at the same generation due only to runtime context
     * (runtimeGeneration/sessionId/conversationId/...) is a refresh, not stale.
     */
    const val STALE_GENERATION = "stale_generation"

    /** No native driver is injected (or it failed/declined without a reason). */
    const val RUNTIME_UNAVAILABLE = "runtime_unavailable"

    val ALL: Set<String> = setOf(
        ENGINE_NOT_RUNNING,
        ACCOUNT_MISMATCH,
        INVALID_MATERIAL,
        STALE_GENERATION,
        RUNTIME_UNAVAILABLE,
    )

    /** Keeps only a known code; anything blank/unknown becomes [RUNTIME_UNAVAILABLE]. */
    fun normalize(raw: String?): String =
        if (raw != null && raw in ALL) raw else RUNTIME_UNAVAILABLE
}

/** `AgentPresetBinding.state` wire values. */
enum class OfficialAgentBindingState(val wire: String) {
    PENDING("pending"),
    ACTIVE("active"),
    LOCKED("locked"),
    RETIRED("retired"),
    REVOKED("revoked");

    companion object {
        fun fromWire(raw: String): OfficialAgentBindingState? = entries.firstOrNull { it.wire == raw }
    }
}

/** `memorySource.kind` wire values (evidence items/allowed ids stay in core). */
enum class OfficialAgentMemoryKind(val wire: String) {
    NONE("none"),
    OWNER_RECALL_AUTHORIZED("ownerRecallAuthorized");

    companion object {
        fun fromWire(raw: String): OfficialAgentMemoryKind? = entries.firstOrNull { it.wire == raw }
    }
}

/** Model scope carried inside the binding (`{providers, models, restricted}`). */
data class OfficialAgentModelScope(
    val providers: List<String>,
    val models: List<String>,
    val restricted: Boolean,
)

/** The fixed `jingyu-persona` preset reference in the material. */
data class OfficialAgentPresetRef(
    val id: String,
    val interpolate: Boolean,
    val complete: Boolean,
)

/**
 * Whitelist-projected persona material. [prompt] is internal: the default
 * `toString` is overridden so an accidental interpolation of this object never
 * prints the persona text.
 */
data class OfficialAgentPersona(
    val version: Int,
    val digest: String,
    val prompt: String,
) {
    override fun toString(): String =
        "OfficialAgentPersona(version=$version, digest=$digest, prompt=<redacted>)"
}

/**
 * T1 `RequestTimeSnapshot.toJson()` carried for the runtime's own time
 * injection. The fields are decoded strictly; the snapshot digest is verified
 * by the T1/core owner before delivery, the bridge only transports it.
 */
data class OfficialAgentTimeSnapshot(
    val v: Int,
    val snapshotId: String,
    val scope: String,
    val requestId: String,
    val fixedAtMs: Long,
    val ianaZone: String?,
    val utcOffsetMinutes: Int?,
    val localDate: String?,
    val localTime: String?,
    val weekday: Int?,
    val timeZoneEvidence: String,
    val historyCutoffSeq: Int?,
    val lastMessageAtMs: Long?,
    val lastDeliveredAtMs: Long?,
    val authorizationVersion: Int?,
    val authorizationSource: String?,
)

/** Memory source annotation; never carries memory contents. */
data class OfficialAgentMemorySource(
    val kind: OfficialAgentMemoryKind,
    val revision: Int,
)

/**
 * `AgentPresetBinding.toJson()` decoded as delivered. Optional fields
 * (`sessionId`, `conversationId`, `retiredReason`) accept absent or null.
 */
data class OfficialAgentBinding(
    val schemaVersion: Int,
    val presetId: String,
    val sessionId: String?,
    val runtimeGeneration: Int,
    val ownerAccountId: String,
    val aiProfileId: String,
    val aiAccountId: String,
    val aiDisplayName: String,
    val conversationId: String?,
    val personaVersion: Int,
    val personaDigest: String,
    val authGeneration: Int,
    val bindingDigest: String,
    val modelScope: OfficialAgentModelScope,
    val state: OfficialAgentBindingState,
    val createdAtMs: Long,
    val updatedAtMs: Long,
    val retiredReason: String?,
)

/**
 * Complete `material` payload of `bindAgentMaterial` (see DESIGN.md). Built by
 * the client; it contains no token, credential or host path.
 */
data class OfficialAgentMaterial(
    val schemaVersion: Int,
    val account: String,
    val binding: OfficialAgentBinding,
    val preset: OfficialAgentPresetRef,
    val persona: OfficialAgentPersona,
    val time: OfficialAgentTimeSnapshot,
    val memorySource: OfficialAgentMemorySource,
) {
    /** Never surface persona text through an accidental `toString()`. */
    override fun toString(): String =
        "OfficialAgentMaterial(account=$account, preset=${preset.id}, binding=${binding.aiProfileId}/" +
            "${binding.authGeneration}/${binding.bindingDigest}, state=${binding.state.wire}, " +
            "memorySource=${memorySource.kind.wire}/${memorySource.revision})"
}

/** `revokeAgentBinding` arguments (already type/blank checked by the codec). */
data class OfficialAgentRevokeRequest(val account: String, val aiId: String?)

/**
 * Driver verdict for one delivery. `accepted=false` must carry a reason from
 * [OfficialAgentBindingReason.ALL]; the coordinator normalizes unknown or
 * blank values to `runtime_unavailable`. When an accepting driver echoes
 * [bindingDigest], it must equal the delivered binding's canonical digest;
 * the coordinator rejects the delivery (and clears the driver) otherwise, and
 * the accepted receipt always echoes the request's `bindingDigest`.
 */
data class OfficialAgentBindingOutcome(
    val accepted: Boolean,
    val reason: String? = null,
    val bindingDigest: String? = null,
)

/**
 * Receipt of `bindAgentMaterial` / `revokeAgentBinding`:
 * `{accepted, account, generation, bindingDigest?, reason?}`.
 *  - `account` echoes the requested account (trimmed) so replies correlate;
 *  - `generation` is the current run generation (`activeGeneration ?: generation`);
 *  - `reason` is present exactly when `accepted=false`;
 *  - `bindingDigest` is present only on an accepted bind (revoke returns none);
 *  - no field ever carries persona text, tokens, paths or driver exception text.
 */
data class OfficialAgentBindingReceipt(
    val accepted: Boolean,
    val account: String,
    val generation: Int,
    val bindingDigest: String? = null,
    val reason: String? = null,
) {
    fun toMap(): Map<String, Any?> = buildMap {
        put("accepted", accepted)
        put("account", account)
        put("generation", generation)
        if (bindingDigest != null) put("bindingDigest", bindingDigest)
        if (reason != null) put("reason", reason)
    }
}

/**
 * Structural material problem: malformed JSON, missing required field, wrong
 * type, unknown enum wire value. The channel turns this into `bad_args`.
 * [field] is a field path only — never a payload value.
 */
class OfficialAgentMaterialFormatException(val field: String) :
    Exception("invalid agent material field: $field")

/**
 * Semantic delivery checks that do not depend on runtime state. Returns an
 * [OfficialAgentBindingReason] or null when the material may be delivered.
 * Structural problems are rejected earlier by [OfficialAgentMaterialCodec].
 *
 * Order: unsupported schema/preset, binding preset, owner mismatch, binding
 * state, persona consistency, identity/range/scope checks, time/memory source.
 */
fun agentMaterialRejection(material: OfficialAgentMaterial, account: String): String? {
    val binding = material.binding
    val preset = material.preset
    val invalid = OfficialAgentBindingReason.INVALID_MATERIAL

    if (material.schemaVersion != OfficialAgentBindingContract.SCHEMA_VERSION) return invalid
    if (preset.id != OfficialAgentBindingContract.PRESET_ID || preset.interpolate || !preset.complete) {
        return invalid
    }
    if (binding.schemaVersion != OfficialAgentBindingContract.SCHEMA_VERSION) return invalid
    if (binding.presetId != OfficialAgentBindingContract.PRESET_ID) return invalid

    if (binding.ownerAccountId.trim() != account) {
        return OfficialAgentBindingReason.ACCOUNT_MISMATCH
    }

    if (binding.state != OfficialAgentBindingState.ACTIVE && binding.state != OfficialAgentBindingState.PENDING) {
        return invalid
    }
    if (binding.sessionId?.isBlank() == true ||
        binding.conversationId?.isBlank() == true ||
        binding.retiredReason?.isBlank() == true
    ) {
        return invalid
    }
    if (binding.personaVersion != material.persona.version ||
        binding.personaDigest != material.persona.digest
    ) {
        return invalid
    }
    // The prompt text is bound to the persona digest: sha256(UTF-8(prompt)) must
    // equal persona.digest (and binding.personaDigest). This is what prevents a
    // same-generation prompt swap with unchanged version/digest fields.
    if (officialAgentPromptDigest(material.persona.prompt) != material.persona.digest) {
        return invalid
    }
    if (binding.aiProfileId.isBlank() ||
        binding.aiAccountId.isBlank() ||
        binding.aiDisplayName.isBlank()
    ) {
        return invalid
    }
    if (binding.modelScope.providers.any { it.isBlank() } || binding.modelScope.models.any { it.isBlank() }) {
        return invalid
    }
    // Same digest shape as the core `AgentPresetBinding` (sha256 lowercase hex).
    // The bridge does not recompute the digest (canonicalization is core's job);
    // it only refuses material whose digests could not be a real binding digest.
    if (!SHA256_HEX.matches(binding.bindingDigest) || !SHA256_HEX.matches(binding.personaDigest)) {
        return invalid
    }
    if (binding.runtimeGeneration < 0 ||
        binding.personaVersion < 0 ||
        binding.authGeneration < 0 ||
        binding.createdAtMs < 0 ||
        binding.updatedAtMs < 0
    ) {
        return invalid
    }
    if (!binding.modelScope.restricted) return invalid
    // Recompute the core canonical binding digest (fixed key order, compact
    // JSON, null optional keys omitted, UTF-8 literal, Dart jsonEncode escaping)
    // so a changed binding field with a stale digest is rejected.
    if (officialAgentBindingDigest(binding) != binding.bindingDigest) return invalid
    if (material.time.v != 1) return invalid
    // Verify the T1 time snapshot: canonical snapshotId, authorization source /
    // version, scope and zone/offset evidence consistency.
    if (officialAgentTimeRejection(material.time, binding) != null) return invalid
    if (material.memorySource.revision < 0) return invalid
    if (material.memorySource.kind == OfficialAgentMemoryKind.NONE && material.memorySource.revision != 0) {
        return invalid
    }
    return null
}

/**
 * Decodes `material` JSON into [OfficialAgentMaterial]. Structural errors throw
 * [OfficialAgentMaterialFormatException]; semantic rejections are left to
 * [agentMaterialRejection] so they can be answered as a receipt reason.
 */
object OfficialAgentMaterialCodec {
    fun decode(json: String): OfficialAgentMaterial {
        val root = try {
            OfficialAgentJson.parse(json)
        } catch (_: OfficialAgentJson.MalformedJsonException) {
            throw OfficialAgentMaterialFormatException("material")
        }
        return decodeMaterial(root)
    }

    private fun decodeMaterial(rootValue: Any?): OfficialAgentMaterial {
        val root = asObject(rootValue, "material")
        val bindingMap = requiredObject(root, "binding", "material")
        val presetMap = requiredObject(root, "preset", "material")
        val personaMap = requiredObject(root, "persona", "material")
        val timeMap = requiredObject(root, "time", "material")
        val memoryMap = requiredObject(root, "memorySource", "material")
        val kind = OfficialAgentMemoryKind.fromWire(stringField(memoryMap, "kind", "memorySource"))
            ?: throw OfficialAgentMaterialFormatException("memorySource.kind")
        return OfficialAgentMaterial(
            schemaVersion = intField(root, "schemaVersion", "material"),
            account = stringField(root, "account", "material"),
            binding = decodeBinding(bindingMap),
            preset = OfficialAgentPresetRef(
                id = stringField(presetMap, "id", "preset"),
                interpolate = boolField(presetMap, "interpolate", "preset"),
                complete = boolField(presetMap, "complete", "preset"),
            ),
            persona = OfficialAgentPersona(
                version = intField(personaMap, "version", "persona"),
                digest = stringField(personaMap, "digest", "persona"),
                prompt = stringField(personaMap, "prompt", "persona"),
            ),
            time = decodeTime(timeMap),
            memorySource = OfficialAgentMemorySource(
                kind = kind,
                revision = intField(memoryMap, "revision", "memorySource"),
            ),
        )
    }

    private fun decodeBinding(map: Map<String, Any?>): OfficialAgentBinding {
        val scopeMap = requiredObject(map, "modelScope", "binding")
        val scope = OfficialAgentModelScope(
            providers = stringList(scopeMap, "providers", "binding.modelScope"),
            models = stringList(scopeMap, "models", "binding.modelScope"),
            restricted = boolField(scopeMap, "restricted", "binding.modelScope"),
        )
        val state = OfficialAgentBindingState.fromWire(stringField(map, "state", "binding"))
            ?: throw OfficialAgentMaterialFormatException("binding.state")
        return OfficialAgentBinding(
            schemaVersion = intField(map, "schemaVersion", "binding"),
            presetId = stringField(map, "presetId", "binding"),
            sessionId = optionalString(map, "sessionId", "binding"),
            runtimeGeneration = intField(map, "runtimeGeneration", "binding"),
            ownerAccountId = stringField(map, "ownerAccountId", "binding"),
            aiProfileId = stringField(map, "aiProfileId", "binding"),
            aiAccountId = stringField(map, "aiAccountId", "binding"),
            aiDisplayName = stringField(map, "aiDisplayName", "binding"),
            conversationId = optionalString(map, "conversationId", "binding"),
            personaVersion = intField(map, "personaVersion", "binding"),
            personaDigest = stringField(map, "personaDigest", "binding"),
            authGeneration = intField(map, "authGeneration", "binding"),
            bindingDigest = stringField(map, "bindingDigest", "binding"),
            modelScope = scope,
            state = state,
            createdAtMs = longField(map, "createdAtMs", "binding"),
            updatedAtMs = longField(map, "updatedAtMs", "binding"),
            retiredReason = optionalString(map, "retiredReason", "binding"),
        )
    }

    private fun decodeTime(map: Map<String, Any?>): OfficialAgentTimeSnapshot = OfficialAgentTimeSnapshot(
        v = intField(map, "v", "time"),
        snapshotId = stringField(map, "snapshotId", "time"),
        scope = stringField(map, "scope", "time"),
        requestId = stringField(map, "requestId", "time"),
        fixedAtMs = longField(map, "fixedAtMs", "time"),
        ianaZone = optionalString(map, "ianaZone", "time"),
        utcOffsetMinutes = optionalInt(map, "utcOffsetMinutes", "time"),
        localDate = optionalString(map, "localDate", "time"),
        localTime = optionalString(map, "localTime", "time"),
        weekday = optionalInt(map, "weekday", "time"),
        timeZoneEvidence = stringField(map, "timeZoneEvidence", "time"),
        historyCutoffSeq = optionalInt(map, "historyCutoffSeq", "time"),
        lastMessageAtMs = optionalLong(map, "lastMessageAtMs", "time"),
        lastDeliveredAtMs = optionalLong(map, "lastDeliveredAtMs", "time"),
        authorizationVersion = optionalInt(map, "authorizationVersion", "time"),
        authorizationSource = optionalString(map, "authorizationSource", "time"),
    )
}

/**
 * MethodChannel argument decoding for the two binding methods. Generic maps are
 * accepted (the Flutter codec delivers `Map<String, Any?>`); anything else is
 * a `bad_args` [OfficialAgentMaterialFormatException]. The arguments never
 * contain persona text for `revokeAgentBinding`, and only `material` carries it
 * for `bindAgentMaterial`.
 */
object OfficialAgentBindingArgs {
    /** `{ "material": "<JSON string>" }` -> decoded material. */
    fun decodeBind(args: Any?): OfficialAgentMaterial {
        val map = args as? Map<*, *> ?: throw OfficialAgentMaterialFormatException("args")
        val material = map[OfficialAgentBindingContract.MATERIAL_ARG] as? String
            ?: throw OfficialAgentMaterialFormatException(OfficialAgentBindingContract.MATERIAL_ARG)
        return OfficialAgentMaterialCodec.decode(material)
    }

    /**
     * `{ "account": "...", "aiId"?: "..." }` -> request. `account` must be a
     * non-blank string; an absent/null `aiId` means "all bindings of the
     * account", while a present `aiId` must be a non-blank string (so a wrong
     * type or blank value can never silently widen a revoke to all bindings).
     */
    fun decodeRevoke(args: Any?): OfficialAgentRevokeRequest {
        val map = args as? Map<*, *> ?: throw OfficialAgentMaterialFormatException("args")
        val account = map[OfficialAgentBindingContract.ACCOUNT_ARG] as? String
            ?: throw OfficialAgentMaterialFormatException(OfficialAgentBindingContract.ACCOUNT_ARG)
        if (account.isBlank()) {
            throw OfficialAgentMaterialFormatException(OfficialAgentBindingContract.ACCOUNT_ARG)
        }
        val aiId: String? = if (!map.containsKey(OfficialAgentBindingContract.AI_ID_ARG) ||
            map[OfficialAgentBindingContract.AI_ID_ARG] == null
        ) {
            null
        } else {
            val raw = map[OfficialAgentBindingContract.AI_ID_ARG]
            if (raw !is String || raw.isBlank()) {
                throw OfficialAgentMaterialFormatException(OfficialAgentBindingContract.AI_ID_ARG)
            }
            raw
        }
        return OfficialAgentRevokeRequest(account = account, aiId = aiId)
    }
}

// ---------------------------------------------------------------- field readers

/** Lowercase sha256 hex shape used by core's `bindingDigest` / `personaDigest`. */
private val SHA256_HEX = Regex("[0-9a-f]{64}")

private fun asObject(value: Any?, field: String): Map<String, Any?> {
    if (value !is Map<*, *>) throw OfficialAgentMaterialFormatException(field)
    val out = LinkedHashMap<String, Any?>()
    for ((key, item) in value) {
        if (key !is String) throw OfficialAgentMaterialFormatException(field)
        out[key] = item
    }
    return out
}

private fun requiredObject(map: Map<String, Any?>, key: String, path: String): Map<String, Any?> {
    val value = map[key] ?: throw OfficialAgentMaterialFormatException("$path.$key")
    return asObject(value, "$path.$key")
}

private fun stringField(map: Map<String, Any?>, key: String, path: String): String =
    map[key] as? String ?: throw OfficialAgentMaterialFormatException("$path.$key")

private fun optionalString(map: Map<String, Any?>, key: String, path: String): String? {
    val value = map[key] ?: return null
    return value as? String ?: throw OfficialAgentMaterialFormatException("$path.$key")
}

private fun boolField(map: Map<String, Any?>, key: String, path: String): Boolean =
    map[key] as? Boolean ?: throw OfficialAgentMaterialFormatException("$path.$key")

private fun intField(map: Map<String, Any?>, key: String, path: String): Int {
    val value = map[key] as? Long ?: throw OfficialAgentMaterialFormatException("$path.$key")
    if (value < Int.MIN_VALUE || value > Int.MAX_VALUE) {
        throw OfficialAgentMaterialFormatException("$path.$key")
    }
    return value.toInt()
}

private fun optionalInt(map: Map<String, Any?>, key: String, path: String): Int? {
    val value = map[key] ?: return null
    val long = value as? Long ?: throw OfficialAgentMaterialFormatException("$path.$key")
    if (long < Int.MIN_VALUE || long > Int.MAX_VALUE) {
        throw OfficialAgentMaterialFormatException("$path.$key")
    }
    return long.toInt()
}

private fun longField(map: Map<String, Any?>, key: String, path: String): Long =
    map[key] as? Long ?: throw OfficialAgentMaterialFormatException("$path.$key")

private fun optionalLong(map: Map<String, Any?>, key: String, path: String): Long? {
    val value = map[key] ?: return null
    return value as? Long ?: throw OfficialAgentMaterialFormatException("$path.$key")
}

private fun stringList(map: Map<String, Any?>, key: String, path: String): List<String> {
    val value = map[key] ?: throw OfficialAgentMaterialFormatException("$path.$key")
    val list = value as? List<*> ?: throw OfficialAgentMaterialFormatException("$path.$key")
    return list.mapIndexed { index, item ->
        item as? String ?: throw OfficialAgentMaterialFormatException("$path.$key[$index]")
    }
}

// ---------------------------------------------------------------- strict JSON

/**
 * Minimal strict JSON parser (no Android/org.json dependency, so unit tests run
 * on a plain JVM). Produces `Map<String, Any?>`, `List<Any?>`, `String`, `Long`
 * (integral numbers), `Double` (fraction/exponent numbers), `Boolean`, null.
 * Rejects malformed tokens, leading zeros, invalid escapes, raw control chars,
 * duplicate object keys, excessive nesting and trailing content. Error messages
 * never include input text.
 */
internal object OfficialAgentJson {
    class MalformedJsonException : Exception()

    private const val MAX_DEPTH = 64

    fun parse(text: String): Any? {
        val parser = Parser(text)
        val value = parser.parseValue(0)
        parser.skipWhitespace()
        if (!parser.atEnd()) throw MalformedJsonException()
        return value
    }

    private class Parser(private val text: String) {
        private var pos = 0

        fun atEnd(): Boolean = pos >= text.length

        fun skipWhitespace() {
            while (pos < text.length) {
                val c = text[pos]
                if (c == ' ' || c == '\t' || c == '\r' || c == '\n') pos++ else break
            }
        }

        fun parseValue(depth: Int): Any? {
            if (depth > MAX_DEPTH) throw MalformedJsonException()
            skipWhitespace()
            if (pos >= text.length) throw MalformedJsonException()
            return when (val c = text[pos]) {
                '{' -> parseObject(depth)
                '[' -> parseArray(depth)
                '"' -> parseString()
                't' -> parseLiteral("true", true)
                'f' -> parseLiteral("false", false)
                'n' -> parseLiteral("null", null)
                else -> if (c == '-' || c in '0'..'9') parseNumber() else throw MalformedJsonException()
            }
        }

        private fun parseLiteral(word: String, value: Any?): Any? {
            if (!text.startsWith(word, pos)) throw MalformedJsonException()
            pos += word.length
            return value
        }

        private fun parseObject(depth: Int): Map<String, Any?> {
            pos++ // '{'
            val out = LinkedHashMap<String, Any?>()
            skipWhitespace()
            if (pos < text.length && text[pos] == '}') {
                pos++
                return out
            }
            while (true) {
                skipWhitespace()
                if (pos >= text.length || text[pos] != '"') throw MalformedJsonException()
                val key = parseString()
                if (out.containsKey(key)) throw MalformedJsonException()
                skipWhitespace()
                if (pos >= text.length || text[pos] != ':') throw MalformedJsonException()
                pos++
                out[key] = parseValue(depth + 1)
                skipWhitespace()
                if (pos >= text.length) throw MalformedJsonException()
                when (text[pos]) {
                    ',' -> pos++
                    '}' -> {
                        pos++
                        return out
                    }
                    else -> throw MalformedJsonException()
                }
            }
        }

        private fun parseArray(depth: Int): List<Any?> {
            pos++ // '['
            val out = ArrayList<Any?>()
            skipWhitespace()
            if (pos < text.length && text[pos] == ']') {
                pos++
                return out
            }
            while (true) {
                out.add(parseValue(depth + 1))
                skipWhitespace()
                if (pos >= text.length) throw MalformedJsonException()
                when (text[pos]) {
                    ',' -> pos++
                    ']' -> {
                        pos++
                        return out
                    }
                    else -> throw MalformedJsonException()
                }
            }
        }

        private fun parseString(): String {
            pos++ // opening quote
            val out = StringBuilder()
            while (true) {
                if (pos >= text.length) throw MalformedJsonException()
                val c = text[pos++]
                when (c) {
                    '"' -> return out.toString()
                    '\\' -> {
                        if (pos >= text.length) throw MalformedJsonException()
                        when (val esc = text[pos++]) {
                            '"' -> out.append('"')
                            '\\' -> out.append('\\')
                            '/' -> out.append('/')
                            'b' -> out.append('\b')
                            'f' -> out.append('\u000C')
                            'n' -> out.append('\n')
                            'r' -> out.append('\r')
                            't' -> out.append('\t')
                            'u' -> {
                                if (pos + 4 > text.length) throw MalformedJsonException()
                                var code = 0
                                for (i in 0 until 4) {
                                    val h = text[pos + i]
                                    val digit = when (h) {
                                        in '0'..'9' -> h - '0'
                                        in 'a'..'f' -> h - 'a' + 10
                                        in 'A'..'F' -> h - 'A' + 10
                                        else -> throw MalformedJsonException()
                                    }
                                    code = code * 16 + digit
                                }
                                pos += 4
                                out.append(code.toChar())
                            }
                            else -> throw MalformedJsonException()
                        }
                    }
                    else -> {
                        // Raw control characters are not valid inside JSON strings.
                        if (c < ' ') throw MalformedJsonException()
                        out.append(c)
                    }
                }
            }
        }

        private fun parseNumber(): Any {
            val start = pos
            if (text[pos] == '-') pos++
            if (pos >= text.length) throw MalformedJsonException()
            if (text[pos] == '0') {
                pos++
            } else if (text[pos] in '1'..'9') {
                while (pos < text.length && text[pos] in '0'..'9') pos++
            } else {
                throw MalformedJsonException()
            }
            var integral = true
            if (pos < text.length && text[pos] == '.') {
                integral = false
                pos++
                val digits = pos
                while (pos < text.length && text[pos] in '0'..'9') pos++
                if (pos == digits) throw MalformedJsonException()
            }
            if (pos < text.length && (text[pos] == 'e' || text[pos] == 'E')) {
                integral = false
                pos++
                if (pos < text.length && (text[pos] == '+' || text[pos] == '-')) pos++
                val digits = pos
                while (pos < text.length && text[pos] in '0'..'9') pos++
                if (pos == digits) throw MalformedJsonException()
            }
            val token = text.substring(start, pos)
            if (integral) {
                return token.toLongOrNull() ?: throw MalformedJsonException()
            }
            return token.toDoubleOrNull()?.takeIf { it.isFinite() } ?: throw MalformedJsonException()
        }
    }
}

// ---------------------------------------------------------------- integrity (M4)

private const val LOCAL_AGENT_AUTHORIZATION_SOURCE = "local_agent_binding"
private val IANA_ZONE = Regex("^[A-Za-z][A-Za-z0-9_+\\-]*(?:/[A-Za-z0-9_+\\-]+)+$")
private val CONTROL_CHARS = Regex("[\\x00-\\x1f\\x7f]")
private const val HEX_LOWER = "0123456789abcdef"

/** SHA-256 (UTF-8, lowercase hex) of the persona prompt; core binds prompt to digest. */
internal fun officialAgentPromptDigest(prompt: String): String = sha256Hex(prompt)

/**
 * Core canonical binding digest: compact JSON in the fixed core key order
 * (schemaVersion, presetId, [sessionId], runtimeGeneration, ownerAccountId,
 * aiProfileId, aiAccountId, aiDisplayName, [conversationId], personaVersion,
 * personaDigest, authGeneration, modelScope{providers,models,restricted}),
 * null optional keys omitted, non-ASCII kept literal, Dart `jsonEncode`
 * escaping. state/timestamps/retiredReason/bindingDigest are excluded.
 */
internal fun officialAgentBindingDigest(binding: OfficialAgentBinding): String =
    sha256Hex(canonicalOfficialAgentBindingJson(binding))

/**
 * T1 canonical snapshot id (`rt_` + first 32 hex of the SHA-256 over the
 * compact canonical JSON with explicit nulls and fixed key order).
 */
internal fun officialAgentTimeSnapshotId(time: OfficialAgentTimeSnapshot): String =
    "rt_" + sha256Hex(canonicalOfficialAgentTimeJson(time)).substring(0, 32)

private fun canonicalOfficialAgentBindingJson(binding: OfficialAgentBinding): String {
    val sb = StringBuilder(384)
    sb.append("{\"schemaVersion\":1,\"presetId\":")
    appendJsonString(sb, binding.presetId)
    if (binding.sessionId != null) {
        sb.append(",\"sessionId\":")
        appendJsonString(sb, binding.sessionId)
    }
    sb.append(",\"runtimeGeneration\":").append(binding.runtimeGeneration)
    sb.append(",\"ownerAccountId\":")
    appendJsonString(sb, binding.ownerAccountId)
    sb.append(",\"aiProfileId\":")
    appendJsonString(sb, binding.aiProfileId)
    sb.append(",\"aiAccountId\":")
    appendJsonString(sb, binding.aiAccountId)
    sb.append(",\"aiDisplayName\":")
    appendJsonString(sb, binding.aiDisplayName)
    if (binding.conversationId != null) {
        sb.append(",\"conversationId\":")
        appendJsonString(sb, binding.conversationId)
    }
    sb.append(",\"personaVersion\":").append(binding.personaVersion)
    sb.append(",\"personaDigest\":")
    appendJsonString(sb, binding.personaDigest)
    sb.append(",\"authGeneration\":").append(binding.authGeneration)
    sb.append(",\"modelScope\":{\"providers\":")
    appendJsonStringArray(sb, binding.modelScope.providers)
    sb.append(",\"models\":")
    appendJsonStringArray(sb, binding.modelScope.models)
    sb.append(",\"restricted\":").append(binding.modelScope.restricted)
    sb.append("}}")
    return sb.toString()
}

private fun canonicalOfficialAgentTimeJson(time: OfficialAgentTimeSnapshot): String {
    val sb = StringBuilder(256)
    sb.append("{\"v\":1,\"scope\":")
    appendJsonString(sb, time.scope)
    sb.append(",\"requestId\":")
    appendJsonString(sb, time.requestId)
    sb.append(",\"fixedAtMs\":").append(time.fixedAtMs)
    sb.append(",\"ianaZone\":")
    if (time.ianaZone == null) sb.append("null") else appendJsonString(sb, time.ianaZone)
    sb.append(",\"utcOffsetMinutes\":")
    if (time.utcOffsetMinutes == null) sb.append("null") else sb.append(time.utcOffsetMinutes)
    sb.append(",\"historyCutoffSeq\":")
    if (time.historyCutoffSeq == null) sb.append("null") else sb.append(time.historyCutoffSeq)
    sb.append(",\"lastMessageAtMs\":")
    if (time.lastMessageAtMs == null) sb.append("null") else sb.append(time.lastMessageAtMs)
    sb.append(",\"lastDeliveredAtMs\":")
    if (time.lastDeliveredAtMs == null) sb.append("null") else sb.append(time.lastDeliveredAtMs)
    sb.append(",\"authorizationVersion\":")
    if (time.authorizationVersion == null) sb.append("null") else sb.append(time.authorizationVersion)
    sb.append(",\"authorizationSource\":")
    if (time.authorizationSource == null) sb.append("null") else appendJsonString(sb, time.authorizationSource)
    sb.append('}')
    return sb.toString()
}

/**
 * T1 time snapshot validation (mirrors the T1 request-time snapshot rules):
 * canonical snapshotId, authorization source/version, scope (`conversationId`
 * or `dsh:<aiProfileId>`), IANA zone shape, offset range/effective value and
 * timeZoneEvidence derived from zone+offset, plus non-negative history cutoff
 * and valid authorization version/source pairs.
 */
private fun officialAgentTimeRejection(
    time: OfficialAgentTimeSnapshot,
    binding: OfficialAgentBinding,
): String? {
    val invalid = OfficialAgentBindingReason.INVALID_MATERIAL
    val expectedScope = binding.conversationId?.takeIf { it.isNotEmpty() }
        ?: "dsh:${binding.aiProfileId}"
    if (!isValidSnapshotToken(time.scope) || time.scope != expectedScope) return invalid
    if (!isValidSnapshotToken(time.requestId)) return invalid
    val zone = time.ianaZone
    if (zone != null) {
        if (zone.isEmpty() || zone.length > 64 || zone.trim() != zone) return invalid
        if (zone != "UTC" && !IANA_ZONE.matches(zone)) return invalid
    }
    val offset = time.utcOffsetMinutes
    if (offset != null && (offset < -720 || offset > 840)) return invalid
    // T1: an explicit offset wins; zone "UTC" derives offset 0; otherwise unknown.
    val effectiveOffset = offset ?: if (zone == "UTC") 0 else null
    if (time.utcOffsetMinutes != effectiveOffset) return invalid
    val derivedEvidence = when {
        effectiveOffset != null && zone != null -> "explicitIana"
        effectiveOffset != null -> "legacyOffsetOnly"
        zone != null -> "ianaOnly"
        else -> "unknown"
    }
    if (time.timeZoneEvidence != derivedEvidence) return invalid
    if (time.historyCutoffSeq != null && time.historyCutoffSeq < 0) return invalid
    val authVersion = time.authorizationVersion
    val source = time.authorizationSource
    if (authVersion != null && authVersion < 0) return invalid
    if (authVersion == null && source != null) return invalid
    if (source != null) {
        if (source.isEmpty() || source.trim() != source || CONTROL_CHARS.containsMatchIn(source)) {
            return invalid
        }
    }
    if (source == LOCAL_AGENT_AUTHORIZATION_SOURCE && authVersion != binding.authGeneration) {
        return invalid
    }
    if (time.snapshotId != officialAgentTimeSnapshotId(time)) return invalid
    return null
}

private fun isValidSnapshotToken(value: String): Boolean {
    if (value.isEmpty() || value.length > 256) return false
    if (value.trim() != value) return false
    if (CONTROL_CHARS.containsMatchIn(value)) return false
    return isWellFormed(value)
}

/** Rejects unpaired UTF-16 surrogates (T1 requires well-formed strings). */
private fun isWellFormed(text: String): Boolean {
    var i = 0
    while (i < text.length) {
        val unit = text[i]
        if (unit.isHighSurrogate()) {
            i++
            if (i >= text.length || !text[i].isLowSurrogate()) return false
        } else if (unit.isLowSurrogate()) {
            return false
        }
        i++
    }
    return true
}

/**
 * Appends [value] as a JSON string exactly like Dart's `jsonEncode`: escape
 * `"` `\` and control chars (`\b \f \n \r \t`, other < 0x20 as `\u00xx`),
 * keep `/`, 0x7f and all non-ASCII characters literal.
 */
private fun appendJsonString(sb: StringBuilder, value: String) {
    sb.append('"')
    for (c in value) {
        when (c) {
            '"' -> sb.append("\\\"")
            '\\' -> sb.append("\\\\")
            '\b' -> sb.append("\\b")
            '\u000C' -> sb.append("\\f")
            '\n' -> sb.append("\\n")
            '\r' -> sb.append("\\r")
            '\t' -> sb.append("\\t")
            else -> {
                if (c < ' ') {
                    sb.append("\\u00")
                    sb.append(HEX_LOWER[(c.code shr 4) and 0xf])
                    sb.append(HEX_LOWER[c.code and 0xf])
                } else {
                    sb.append(c)
                }
            }
        }
    }
    sb.append('"')
}

private fun appendJsonStringArray(sb: StringBuilder, values: List<String>) {
    sb.append('[')
    values.forEachIndexed { index, value ->
        if (index > 0) sb.append(',')
        appendJsonString(sb, value)
    }
    sb.append(']')
}

private fun sha256Hex(text: String): String = sha256Hex(text.toByteArray(Charsets.UTF_8))

private fun sha256Hex(bytes: ByteArray): String {
    val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
    val out = CharArray(digest.size * 2)
    for (i in digest.indices) {
        val v = digest[i].toInt() and 0xff
        out[i * 2] = HEX_LOWER[v ushr 4]
        out[i * 2 + 1] = HEX_LOWER[v and 0x0f]
    }
    return String(out)
}
