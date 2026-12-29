package com.jingyu.client_flutter.official

import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONObject

/** A single engine's stdin/stdout. No WebView, URL or persistent prompt transport. */
internal class PrivateDshSessions(
    private val account: String,
    private val generation: Int,
    private val input: OutputStream,
) {
    private val closed = AtomicBoolean()
    private val pending = ConcurrentHashMap<String, CompletableFuture<JSONObject>>()
    private val bindings = ConcurrentHashMap<String, OfficialAgentBinding>()
    private val lane = Executors.newSingleThreadExecutor { task ->
        Thread(task, "jingyu-dsh-sessions").apply { isDaemon = true }
    }

    fun onLine(line: String) {
        if (!line.startsWith("JY1 ") || line.length > 1024) return
        val response = runCatching { JSONObject(line.substring(4)) }.getOrNull() ?: return
        pending.remove(response.optString("rid"))?.complete(response)
    }

    fun close() {
        if (!closed.compareAndSet(false, true)) return
        bindings.clear()
        pending.values.forEach { it.cancel(false) }
        // Let queued callbacks settle. An engine exit also closes its pipes.
        lane.shutdown()
    }

    private fun rpc(payload: JSONObject): JSONObject {
        val id = UUID.randomUUID().toString()
        val bytes = ("JY1 " + payload.put("rid", id).toString() + "\n").toByteArray()
        require(bytes.size <= 512 * 1024)
        val reply = CompletableFuture<JSONObject>()
        pending[id] = reply
        try {
            check(!closed.get())
            input.write(bytes)
            input.flush()
            return reply.get(8, TimeUnit.SECONDS).also { check(!closed.get()) }
        } finally {
            pending.remove(id)
        }
    }

    private fun <T> submit(failure: T, done: (T) -> Unit, work: () -> T) {
        try {
            lane.execute {
                val value = runCatching { if (closed.get()) failure else work() }.getOrDefault(failure)
                done(if (closed.get()) failure else value)
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            done(failure)
        }
    }

    fun bind(material: OfficialAgentMaterial, done: (OfficialAgentBindingOutcome) -> Unit) {
        val failure = OfficialAgentBindingOutcome(false, OfficialAgentBindingReason.RUNTIME_UNAVAILABLE)
        submit(failure, done) {
            val b = material.binding
            val id = b.sessionId ?: return@submit failure
            if (!localOwner.matches(account) || !localSession.matches(id) ||
                material.account != account || b.ownerAccountId != account ||
                b.runtimeGeneration != generation || b.authGeneration < 1 ||
                material.time.authorizationSource != "local_agent_binding" ||
                b.conversationId != "local-conversation-${b.aiProfileId}" ||
                agentMaterialRejection(material, account) != null
            ) return@submit failure
            val scope = officialAgentPromptDigest(listOf(account, b.aiProfileId, b.aiAccountId)
                .joinToString("") { "${it.length}:$it" })
            val answer = rpc(JSONObject().put("op", "bind").put("id", id)
                .put("scope", scope).put("auth", b.authGeneration)
                .put("name", b.aiDisplayName).put("prompt", material.persona.prompt)
                .put("persona", b.personaDigest))
            if (!answer.optBoolean("ok")) return@submit failure
            bindings[id] = b
            OfficialAgentBindingOutcome(true, bindingDigest = b.bindingDigest)
        }
    }

    fun revoke(owner: String, ai: String?) {
        if (owner != account) return
        submit(Unit, {}) {
            val ids = bindings.filterValues {
                ai == null || it.aiProfileId == ai || it.aiAccountId == ai
            }.keys
            ids.forEach { bindings.remove(it) }
            if (ids.isNotEmpty()) rpc(JSONObject().put("op", "revoke")
                .put("ids", org.json.JSONArray(ids.toList())))
            Unit
        }
    }

    private fun request(op: String, owner: String, id: String, auth: Int, version: Int): JSONObject {
        check(owner == account && version > 0 && bindings[id]?.authGeneration == auth)
        return JSONObject().put("op", op).put("id", id).put("auth", auth).put("generation", version)
    }

    fun inspect(q: OfficialSessionInspectRequest, done: (OfficialSessionInspection) -> Unit) {
        submit(OfficialSessionInspection.rejected(unavailable), done) {
            val r = rpc(request("inspect", q.account, q.sessionId, q.authGeneration, q.sessionGeneration))
            when {
                !r.optBoolean("ok") -> OfficialSessionInspection.rejected(reason(r))
                !r.getBoolean("exists") -> OfficialSessionInspection(false, false)
                else -> OfficialSessionInspection(
                    exists = true, persistedComplete = true, attached = r.getBoolean("attached"),
                    workspaceReady = r.getBoolean("attached"), listed = r.getBoolean("listed"),
                    followReady = r.getBoolean("ready"), firstScreenReady = r.getBoolean("ready"),
                    eventCount = 0, boundary = 0, seedDigest = r.getString("digest").also { check(digest.matches(it)) },
                )
            }
        }
    }

    fun create(q: OfficialSessionCreateRequest, done: (OfficialSessionCreateOutcome) -> Unit) {
        submit(OfficialSessionCreateOutcome.rejected(unavailable), done) {
            val payload = request("create", q.account, q.sessionId, q.authGeneration, q.sessionGeneration)
            if (!validLocalSeed(q, bindings.getValue(q.sessionId))) {
                return@submit OfficialSessionCreateOutcome.rejected(OfficialSessionReason.INVALID_SEED)
            }
            val r = rpc(payload.put("digest", q.seedDigest))
            if (r.optBoolean("ok") && r.optString("digest") == q.seedDigest) {
                OfficialSessionCreateOutcome(true, true, 0, 0, q.seedDigest)
            } else OfficialSessionCreateOutcome.rejected(reason(r))
        }
    }

    fun attach(q: OfficialSessionAttachRequest, done: (OfficialSessionAttachOutcome) -> Unit) {
        submit(OfficialSessionAttachOutcome.rejected(unavailable), done) {
            val r = rpc(request("attach", q.account, q.sessionId, q.authGeneration, q.sessionGeneration)
                .put("workspace", q.workspaceId))
            if (!r.optBoolean("ok") || !r.optBoolean("attached") || !r.optBoolean("listed") ||
                !r.optBoolean("ready")) {
                OfficialSessionAttachOutcome.rejected(if (r.has("reason")) reason(r) else OfficialSessionReason.ATTACH_FAILED)
            } else OfficialSessionAttachOutcome(true, true, true, true, true)
        }
    }

    fun retire(q: OfficialSessionRetireRequest, done: (OfficialSessionRetireOutcome) -> Unit) {
        submit(OfficialSessionRetireOutcome.rejected(unavailable), done) {
            check(q.account == account && localSession.matches(q.sessionId) && q.sessionGeneration > 0)
            // The guest retains a matching retirement receipt after revoke.
            val r = rpc(JSONObject().put("op", "retire").put("id", q.sessionId)
                .put("auth", q.authGeneration).put("generation", q.sessionGeneration))
            if (!r.optBoolean("ok")) return@submit OfficialSessionRetireOutcome.rejected(reason(r))
            bindings.remove(q.sessionId)
            OfficialSessionRetireOutcome(true)
        }
    }

    companion object {
        private const val unavailable = OfficialSessionReason.RUNTIME_UNAVAILABLE
        private val localOwner = Regex("local_[0-9a-f]{32}")
        private val localSession = Regex("dsh-[a-z0-9]+-[a-z0-9]+")
        private val digest = Regex("[0-9a-f]{64}")
        private fun reason(r: JSONObject) = OfficialSessionReason.normalize(r.optString("reason"))

        // Only G7's empty history is eligible. Never translate arbitrary host
        // events, protected text, workspace paths or credentials into the guest.
        internal fun validLocalSeed(q: OfficialSessionCreateRequest, b: OfficialAgentBinding): Boolean {
            if (q.eventCount != 0 || q.boundary != 0 || q.seedJson.length > 65536 ||
                !localOwner.matches(q.account) || !localSession.matches(q.sessionId) ||
                q.sessionId != b.sessionId || q.account != b.ownerAccountId ||
                q.aiProfileId != b.aiProfileId || q.aiAccountId != b.aiAccountId ||
                q.authGeneration != b.authGeneration || q.sessionGeneration < 1 ||
                officialAgentPromptDigest(q.seedJson) != q.seedDigest
            ) return false
            val seed = runCatching { OfficialAgentJson.parse(q.seedJson) as? Map<*, *> }.getOrNull() ?: return false
            val meta = seed["metadata"] as? Map<*, *> ?: return false
            return seed["boundary"] == 0L && (seed["events"] as? List<*>)?.isEmpty() == true &&
                meta["kind"] == "jingyu.official.history-seed" && meta["schemaVersion"] == 1L &&
                meta["ownerAccountId"] == q.account && meta["aiProfileId"] == q.aiProfileId &&
                meta["aiAccountId"] == q.aiAccountId && meta["importBatchId"] == q.importBatchId &&
                meta["sessionGeneration"] == q.sessionGeneration.toLong() &&
                meta["authGeneration"] == q.authGeneration.toLong() && meta["workspaceId"] == null &&
                meta["conversationId"] == "local-conversation-${b.aiProfileId}" &&
                meta["personaVersion"] == b.personaVersion.toLong() &&
                meta["bindingDigest"] == b.bindingDigest &&
                meta["sourceCutoffSeq"] == 0L && meta["sourceRevision"] == 0L &&
                (meta["header"] as? Map<*, *>)?.get("system") == ""
        }
    }
}
