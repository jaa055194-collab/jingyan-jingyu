package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * R3/G3a runtime-layer agent binding delivery tests.
 *
 * Coverage: strict material decode (unknown additive fields ignored; missing or
 * wrong-typed fields rejected), `bad_args`-level argument decoding, design
 * validation (`engine_not_running`, `account_mismatch`, `invalid_material`,
 * `stale_generation`), honest `runtime_unavailable` default driver, success
 * receipts, idempotent rebind, per-AI isolation with a globally monotonic
 * authGeneration fence, same-generation runtime-context refresh (restart /
 * session id) vs persona/identity replay rejection, revoke-by-AI/all,
 * `revokeAccount` cascade, account switch retirement, in-flight revoke/stop
 * races, and a security check that no persona text or driver exception text
 * reaches receipts/status.
 */
class OfficialAgentBindingTest {

    // ------------------------------------------------------------------ material codec

    @Test
    fun materialCodecDecodesDesignPayloadAndIgnoresUnknownFields() {
        val map = materialJsonMap(
            binding = bindingJsonMap(
                authGeneration = 5,
                bindingDigest = digestOf('a'),
                runtimeGeneration = 9,
            ),
        ).also { root ->
            root["futureTopLevel"] = linkedMapOf("x" to 1)
            (root["binding"] as MutableMap<String, Any?>)["futureBindingField"] = "ignored"
            (root["binding"] as MutableMap<String, Any?>)["sessionId"] = "sess-1"
            (root["binding"] as MutableMap<String, Any?>)["conversationId"] = "conv-1"
            (root["preset"] as MutableMap<String, Any?>)["futurePresetField"] = true
            (root["persona"] as MutableMap<String, Any?>)["futurePersonaField"] = 1
            (root["time"] as MutableMap<String, Any?>)["futureTimeField"] = "ignored"
            (root["memorySource"] as MutableMap<String, Any?>)["futureMemoryField"] = listOf(1, 2)
            val scope = (root["binding"] as MutableMap<String, Any?>)["modelScope"] as MutableMap<String, Any?>
            scope["futureScopeField"] = null
        }

        val material = decodeMaterial(map)

        assertEquals(1, material.schemaVersion)
        assertEquals(OWNER, material.account)
        val binding = material.binding
        assertEquals(1, binding.schemaVersion)
        assertEquals("jingyu-persona", binding.presetId)
        assertEquals("sess-1", binding.sessionId)
        assertEquals("conv-1", binding.conversationId)
        assertEquals(9, binding.runtimeGeneration)
        assertEquals(OWNER, binding.ownerAccountId)
        assertEquals(PROFILE_A, binding.aiProfileId)
        assertEquals(AI_ACCOUNT_A, binding.aiAccountId)
        assertEquals("小鲸", binding.aiDisplayName)
        assertEquals(7, binding.personaVersion)
        assertEquals(digestOf('b'), binding.personaDigest)
        assertEquals(5, binding.authGeneration)
        assertEquals(digestOf('a'), binding.bindingDigest)
        assertEquals(OfficialAgentModelScope(emptyList(), emptyList(), true), binding.modelScope)
        assertEquals(OfficialAgentBindingState.ACTIVE, binding.state)
        assertEquals(1_700_000_000_000L, binding.createdAtMs)
        assertEquals(1_700_000_000_000L, binding.updatedAtMs)
        assertNull(binding.retiredReason)
        assertEquals(OfficialAgentPresetRef("jingyu-persona", false, true), material.preset)
        assertEquals(OfficialAgentPersona(7, digestOf('b'), PROMPT), material.persona)
        // Persona text is carried verbatim for the private driver; its toString
        // must not leak it.
        assertEquals(PROMPT, material.persona.prompt)
        assertFalse(material.persona.toString().contains("鲸言"))
        assertFalse(material.toString().contains("鲸言"))
        val time = material.time
        assertEquals(1, time.v)
        assertEquals("rt_0123456789abcdef0123456789abcdef", time.snapshotId)
        assertEquals("conv-1", time.scope)
        assertEquals("req-1", time.requestId)
        assertEquals(1_700_000_000_000L, time.fixedAtMs)
        assertEquals("Asia/Shanghai", time.ianaZone)
        assertEquals(480, time.utcOffsetMinutes)
        assertEquals("2026-12-18", time.localDate)
        assertEquals("08:00", time.localTime)
        assertEquals(5, time.weekday)
        assertEquals("explicitIana", time.timeZoneEvidence)
        assertEquals(12, time.historyCutoffSeq)
        assertEquals(1_699_999_000_000L, time.lastMessageAtMs)
        assertEquals(1_699_999_500_000L, time.lastDeliveredAtMs)
        assertEquals(5, time.authorizationVersion)
        assertEquals("local_agent_binding", time.authorizationSource)
        assertEquals(OfficialAgentMemorySource(OfficialAgentMemoryKind.NONE, 0), material.memorySource)
    }

    @Test
    fun materialCodecAcceptsAbsentOrNullOptionalFieldsAndEscapedText() {
        val withoutOptional = bindingJsonMap().also {
            assertFalse(it.containsKey("sessionId"))
            assertFalse(it.containsKey("conversationId"))
            assertFalse(it.containsKey("retiredReason"))
        }
        val absent = decodeMaterial(materialJsonMap(binding = withoutOptional))
        assertNull(absent.binding.sessionId)
        assertNull(absent.binding.conversationId)
        assertNull(absent.binding.retiredReason)

        val withNulls = bindingJsonMap().also {
            it["sessionId"] = null
            it["conversationId"] = null
            it["retiredReason"] = null
        }
        val nulled = decodeMaterial(materialJsonMap(binding = withNulls))
        assertNull(nulled.binding.sessionId)
        assertNull(nulled.binding.conversationId)
        assertNull(nulled.binding.retiredReason)

        // Raw JSON escapes and Chinese text: `\u4f60\u597d` -> 你好; braces stay literal.
        val placeholder = "PROMPT_PLACEHOLDER"
        val base = materialJsonMap(
            persona = linkedMapOf("version" to 7, "digest" to digestOf('b'), "prompt" to placeholder),
        )
        val json = json(base).replace("\"$placeholder\"", "\"\\u4f60\\u597d {{name}} \\\"q\\\" \\\\ {}\"")
        val material = OfficialAgentBindingArgs.decodeBind(mapOf("material" to json))
        assertEquals("你好 {{name}} \"q\" \\ {}", material.persona.prompt)

        val withEscapes = decodeMaterial(
            materialJsonMap(
                persona = linkedMapOf(
                    "version" to 7,
                    "digest" to digestOf('b'),
                    "prompt" to "line1\nline2\t\"quoted\" \\ slash {{x}}",
                ),
            ),
        )
        assertEquals("line1\nline2\t\"quoted\" \\ slash {{x}}", withEscapes.persona.prompt)
    }

    @Test
    fun materialCodecRejectsMissingRequiredFieldsAndWrongTypes() {
        fun invalid(
            reason: String,
            expectedField: String,
            map: Map<String, Any?>,
        ) {
            try {
                decodeMaterial(map)
                fail("expected format failure for $reason")
            } catch (error: OfficialAgentMaterialFormatException) {
                assertEquals("field for $reason", expectedField, error.field)
            }
        }

        val missingAccount = materialJsonMap().also { it.remove("account") }
        invalid("missing account", "material.account", missingAccount)
        val missingBinding = materialJsonMap().also { it.remove("binding") }
        invalid("missing binding", "material.binding", missingBinding)
        val missingPreset = materialJsonMap().also { it.remove("preset") }
        invalid("missing preset", "material.preset", missingPreset)
        val missingPersona = materialJsonMap().also { it.remove("persona") }
        invalid("missing persona", "material.persona", missingPersona)
        val missingTime = materialJsonMap().also { it.remove("time") }
        invalid("missing time", "material.time", missingTime)
        val missingMemory = materialJsonMap().also { it.remove("memorySource") }
        invalid("missing memorySource", "material.memorySource", missingMemory)

        invalid("account wrong type", "material.account", materialJsonMap().also { it["account"] = 7 })
        invalid("schema wrong type", "material.schemaVersion", materialJsonMap(schemaVersion = "1"))

        fun bindingWith(key: String, value: Any?): Map<String, Any?> =
            materialJsonMap(binding = bindingJsonMap().also { it[key] = value })

        fun bindingWithout(key: String): Map<String, Any?> =
            materialJsonMap(binding = bindingJsonMap().also { it.remove(key) })

        for (key in listOf(
            "schemaVersion", "presetId", "runtimeGeneration", "ownerAccountId", "aiProfileId",
            "aiAccountId", "aiDisplayName", "personaVersion", "personaDigest", "authGeneration",
            "bindingDigest", "modelScope", "state", "createdAtMs", "updatedAtMs",
        )) {
            invalid("missing binding.$key", "binding.$key", bindingWithout(key))
        }
        invalid("authGeneration string", "binding.authGeneration", bindingWith("authGeneration", "1"))
        invalid("authGeneration fractional", "binding.authGeneration", bindingWith("authGeneration", 1.5))
        invalid("createdAtMs string", "binding.createdAtMs", bindingWith("createdAtMs", "1"))
        invalid("aiDisplayName int", "binding.aiDisplayName", bindingWith("aiDisplayName", 1))
        invalid("sessionId int", "binding.sessionId", bindingWith("sessionId", 1))
        invalid("retiredReason bool", "binding.retiredReason", bindingWith("retiredReason", true))
        invalid("state int", "binding.state", bindingWith("state", 1))
        invalid("unknown state", "binding.state", bindingWith("state", "paused"))
        invalid(
            "modelScope providers not list",
            "binding.modelScope.providers",
            materialJsonMap(
                binding = bindingJsonMap().also {
                    it["modelScope"] = linkedMapOf("providers" to "x", "models" to emptyList<String>(), "restricted" to true)
                },
            ),
        )
        invalid(
            "modelScope providers element",
            "binding.modelScope.providers[0]",
            materialJsonMap(
                binding = bindingJsonMap().also {
                    it["modelScope"] = linkedMapOf("providers" to listOf(1), "models" to emptyList<String>(), "restricted" to true)
                },
            ),
        )
        invalid(
            "modelScope restricted missing",
            "binding.modelScope.restricted",
            materialJsonMap(
                binding = bindingJsonMap().also {
                    it["modelScope"] = linkedMapOf("providers" to emptyList<String>(), "models" to emptyList<String>())
                },
            ),
        )
        invalid(
            "preset interpolate wrong type",
            "preset.interpolate",
            materialJsonMap(preset = linkedMapOf("id" to "jingyu-persona", "interpolate" to "false", "complete" to true)),
        )
        invalid(
            "persona prompt missing",
            "persona.prompt",
            materialJsonMap(persona = linkedMapOf("version" to 7, "digest" to digestOf('b'))),
        )
        invalid(
            "persona version string",
            "persona.version",
            materialJsonMap(persona = linkedMapOf("version" to "7", "digest" to digestOf('b'), "prompt" to PROMPT)),
        )
        invalid(
            "time fixedAtMs string",
            "time.fixedAtMs",
            materialJsonMap(time = timeJsonMap().also { it["fixedAtMs"] = "1" }),
        )
        invalid(
            "time snapshotId missing",
            "time.snapshotId",
            materialJsonMap(time = timeJsonMap().also { it.remove("snapshotId") }),
        )
        invalid(
            "time weekday string",
            "time.weekday",
            materialJsonMap(time = timeJsonMap().also { it["weekday"] = "5" }),
        )
        invalid(
            "memory kind unknown",
            "memorySource.kind",
            materialJsonMap(memorySource = linkedMapOf("kind" to "other", "revision" to 0)),
        )
        invalid(
            "memory revision string",
            "memorySource.revision",
            materialJsonMap(memorySource = linkedMapOf("kind" to "none", "revision" to "0")),
        )
    }

    @Test
    fun materialCodecRejectsMalformedJsonAndNonObjects() {
        val bad = listOf(
            "",
            "not json",
            "{",
            "{\"schemaVersion\":1} trailing",
            "{\"schemaVersion\":1,\"schemaVersion\":1}",
            "{\"schemaVersion\":01}",
            "{\"schemaVersion\":1,}",
            "{'schemaVersion':1}",
            "{\"account\":\"a\nb\"}",
            "{\"account\":\"\\x\"}",
            "[]",
            "null",
            "\"material\"",
            "1",
        )
        for (text in bad) {
            try {
                OfficialAgentMaterialCodec.decode(text)
                fail("expected format failure for: $text")
            } catch (_: OfficialAgentMaterialFormatException) {
                // expected
            }
        }
    }

    @Test
    fun bindingArgsRejectMissingOrNonStringMaterial() {
        val validJson = json(materialJsonMap())
        assertEquals(OWNER, OfficialAgentBindingArgs.decodeBind(mapOf("material" to validJson)).account)

        val bad = listOf(
            null,
            "material",
            emptyMap<String, Any?>(),
            mapOf("material" to 1),
            mapOf("material" to null),
            mapOf("material" to ""),
            mapOf("material" to "{"),
            mapOf("other" to validJson),
        )
        for (args in bad) {
            try {
                OfficialAgentBindingArgs.decodeBind(args)
                fail("expected format failure for args=$args")
            } catch (_: OfficialAgentMaterialFormatException) {
                // expected
            }
        }
    }

    @Test
    fun revokeArgsRequireAccountAndStrictAiId() {
        assertEquals(
            OfficialAgentRevokeRequest("p1", null),
            OfficialAgentBindingArgs.decodeRevoke(mapOf("account" to "p1")),
        )
        assertEquals(
            OfficialAgentRevokeRequest("p1", "profile-a"),
            OfficialAgentBindingArgs.decodeRevoke(mapOf("account" to "p1", "aiId" to "profile-a")),
        )
        assertEquals(
            OfficialAgentRevokeRequest("p1", null),
            OfficialAgentBindingArgs.decodeRevoke(mapOf("account" to "p1", "aiId" to null)),
        )

        val bad = listOf(
            null,
            "args",
            emptyMap<String, Any?>(),
            mapOf("account" to 1),
            mapOf("account" to "   "),
            mapOf("account" to ""),
            // A wrong-typed or blank aiId must never silently widen to "all".
            mapOf("account" to "p1", "aiId" to 1),
            mapOf("account" to "p1", "aiId" to ""),
            mapOf("account" to "p1", "aiId" to "  "),
        )
        for (args in bad) {
            try {
                OfficialAgentBindingArgs.decodeRevoke(args)
                fail("expected format failure for args=$args")
            } catch (_: OfficialAgentMaterialFormatException) {
                // expected
            }
        }
    }

    // ------------------------------------------------------------------ bind validation

    @Test
    fun bindRejectsWhenEngineIsNotRunning() {
        // Runtime never enabled: OFF.
        val off = CoordinatorRig()
        off.start()
        val offReceipt = bind(off, materialJsonMap())
        assertFalse(offReceipt.accepted)
        assertEquals("engine_not_running", offReceipt.reason)
        assertEquals(OWNER, offReceipt.account)
        assertEquals(0, offReceipt.generation)
        assertNull(offReceipt.bindingDigest)
        assertTrue(off.driver.agentBindingCalls.isEmpty())

        // Installing is not RUNNING either.
        val installing = CoordinatorRig()
        installing.start()
        installing.coordinator.setEnabled(true, OWNER) { }
        assertEquals(OfficialPhase.INSTALLING, installing.coordinator.status().phase)
        val installingReceipt = bind(installing, materialJsonMap())
        assertFalse(installingReceipt.accepted)
        assertEquals("engine_not_running", installingReceipt.reason)
        assertEquals(1, installingReceipt.generation)
        assertTrue(installing.driver.agentBindingCalls.isEmpty())

        // A running runtime that is closing is not RUNNING any more.
        val running = runningRig(acceptBindings = true)
        running.coordinator.setEnabled(false, OWNER) { }
        running.scheduler.advanceBy(500L)
        assertEquals(OfficialPhase.OFF, running.coordinator.status().phase)
        val closingReceipt = bind(running, materialJsonMap())
        assertFalse(closingReceipt.accepted)
        assertEquals("engine_not_running", closingReceipt.reason)
        assertTrue(running.driver.agentBindingCalls.isEmpty())
    }

    @Test
    fun bindRejectsAccountMismatchAndOwnerMismatch() {
        val rig = runningRig(acceptBindings = true)

        // Other account than the running instance.
        val other = bind(
            rig,
            materialJsonMap(account = "p2", binding = bindingJsonMap(account = "p2")),
        )
        assertFalse(other.accepted)
        assertEquals("account_mismatch", other.reason)
        assertEquals("p2", other.account)
        assertEquals(1, other.generation)
        assertNull(other.bindingDigest)

        // Blank account (and whitespace-only) is a mismatch, never a bind.
        val blank = bind(rig, materialJsonMap(account = "", binding = bindingJsonMap(account = "")))
        assertFalse(blank.accepted)
        assertEquals("account_mismatch", blank.reason)
        assertEquals("", blank.account)

        val whitespace = bind(rig, materialJsonMap(account = "   ", binding = bindingJsonMap(account = "   ")))
        assertFalse(whitespace.accepted)
        assertEquals("account_mismatch", whitespace.reason)
        assertEquals("", whitespace.account)

        // Material targets the running account but the binding belongs to another owner.
        val ownerMismatch = bind(
            rig,
            materialJsonMap(account = OWNER, binding = bindingJsonMap(account = "p2")),
        )
        assertFalse(ownerMismatch.accepted)
        assertEquals("account_mismatch", ownerMismatch.reason)
        assertEquals(OWNER, ownerMismatch.account)

        // A blank owner can never pass.
        val blankOwner = bind(
            rig,
            materialJsonMap(account = OWNER, binding = bindingJsonMap(account = "  ")),
        )
        assertFalse(blankOwner.accepted)
        assertEquals("account_mismatch", blankOwner.reason)

        assertTrue(rig.driver.agentBindingCalls.isEmpty())
    }

    @Test
    fun bindRejectsInvalidPresetSchemaStateAndInconsistentMaterial() {
        val rig = runningRig(acceptBindings = true)

        fun scopeWith(restricted: Boolean): Map<String, Any?> =
            linkedMapOf("providers" to listOf("p"), "models" to listOf("m"), "restricted" to restricted)

        val cases: List<Pair<String, Map<String, Any?>>> = listOf(
            "material schema 2" to materialJsonMap(schemaVersion = 2),
            "preset id standard" to materialJsonMap(
                preset = linkedMapOf("id" to "standard", "interpolate" to false, "complete" to true),
            ),
            "preset interpolate true" to materialJsonMap(
                preset = linkedMapOf("id" to "jingyu-persona", "interpolate" to true, "complete" to true),
            ),
            "preset not complete" to materialJsonMap(
                preset = linkedMapOf("id" to "jingyu-persona", "interpolate" to false, "complete" to false),
            ),
            "binding schema 2" to materialJsonMap(
                binding = bindingJsonMap().also { it["schemaVersion"] = 2 },
            ),
            "binding presetId standard" to materialJsonMap(binding = bindingJsonMap(presetId = "standard")),
            "state locked" to materialJsonMap(binding = bindingJsonMap(state = "locked")),
            "state retired" to materialJsonMap(binding = bindingJsonMap(state = "retired")),
            "state revoked" to materialJsonMap(binding = bindingJsonMap(state = "revoked")),
            "persona version mismatch" to materialJsonMap(
                persona = linkedMapOf("version" to 8, "digest" to digestOf('b'), "prompt" to PROMPT),
            ),
            "persona digest mismatch" to materialJsonMap(
                persona = linkedMapOf("version" to 7, "digest" to digestOf('c'), "prompt" to PROMPT),
            ),
            "model scope unrestricted" to materialJsonMap(
                binding = bindingJsonMap().also { it["modelScope"] = scopeWith(restricted = false) },
            ),
            "blank sessionId" to materialJsonMap(
                binding = bindingJsonMap().also { it["sessionId"] = " " },
            ),
            "blank provider element" to materialJsonMap(
                binding = bindingJsonMap().also {
                    it["modelScope"] = linkedMapOf("providers" to listOf(" "), "models" to emptyList<String>(), "restricted" to true)
                },
            ),
            "blank model element" to materialJsonMap(
                binding = bindingJsonMap().also {
                    it["modelScope"] = linkedMapOf("providers" to emptyList<String>(), "models" to listOf(""), "restricted" to true)
                },
            ),
            "memory none with revision" to materialJsonMap(
                memorySource = linkedMapOf("kind" to "none", "revision" to 1),
            ),
            "memory recall negative revision" to materialJsonMap(
                memorySource = linkedMapOf("kind" to "ownerRecallAuthorized", "revision" to -1),
            ),
            "negative authGeneration" to materialJsonMap(binding = bindingJsonMap(authGeneration = -1)),
            "negative runtimeGeneration" to materialJsonMap(binding = bindingJsonMap(runtimeGeneration = -1)),
            "blank aiProfileId" to materialJsonMap(binding = bindingJsonMap(aiProfileId = " ")),
            "blank aiAccountId" to materialJsonMap(binding = bindingJsonMap(aiAccountId = "")),
            "blank aiDisplayName" to materialJsonMap(
                binding = bindingJsonMap().also { it["aiDisplayName"] = " " },
            ),
            "blank bindingDigest" to materialJsonMap(binding = bindingJsonMap(bindingDigest = "")),
            "non-hex bindingDigest" to materialJsonMap(binding = bindingJsonMap(bindingDigest = "not-a-digest")),
            "uppercase bindingDigest" to materialJsonMap(binding = bindingJsonMap(bindingDigest = digestOf('A'))),
            "non-hex binding personaDigest" to materialJsonMap(
                binding = bindingJsonMap(personaDigest = "persona-digest"),
                persona = linkedMapOf("version" to 7, "digest" to "persona-digest", "prompt" to PROMPT),
            ),
            "blank binding personaDigest" to materialJsonMap(
                binding = bindingJsonMap(personaDigest = ""),
                persona = linkedMapOf("version" to 7, "digest" to "", "prompt" to PROMPT),
            ),
            "time snapshot schema 2" to materialJsonMap(
                time = timeJsonMap().also { it["v"] = 2 },
            ),
        )

        for ((name, map) in cases) {
            val receipt = bind(rig, map)
            assertFalse("accepted: $name", receipt.accepted)
            assertEquals("reason: $name", "invalid_material", receipt.reason)
            assertEquals("account: $name", OWNER, receipt.account)
            assertEquals("generation: $name", 1, receipt.generation)
            assertNull("digest: $name", receipt.bindingDigest)
        }
        assertTrue("no invalid material reaches the driver", rig.driver.agentBindingCalls.isEmpty())
    }

    // ------------------------------------------------------------------ success + driver

    @Test
    fun bindSucceedsForActiveAndPendingStateAndReturnsStrictReceipt() {
        val rig = runningRig(acceptBindings = true)
        val statusesBefore = rig.statuses.size

        val active = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertTrue(active.accepted)
        assertNull(active.reason)
        assertEquals(OWNER, active.account)
        assertEquals(1, active.generation)
        assertEquals(digestOf('a'), active.bindingDigest)
        // Exact receipt shape: optional keys only when meaningful.
        assertEquals(
            linkedMapOf(
                "accepted" to true,
                "account" to OWNER,
                "generation" to 1,
                "bindingDigest" to digestOf('a'),
            ),
            active.toMap(),
        )

        val pending = bind(
            rig,
            materialJsonMap(
                binding = bindingJsonMap(
                    aiProfileId = PROFILE_B,
                    aiAccountId = AI_ACCOUNT_B,
                    authGeneration = 2,
                    bindingDigest = digestOf('c'),
                    state = "pending",
                ),
            ),
        )
        assertTrue(pending.accepted)
        assertNull(pending.reason)
        assertEquals(1, pending.generation)
        assertEquals(digestOf('c'), pending.bindingDigest)

        assertEquals(2, rig.driver.agentBindingCalls.size)
        assertEquals(PROMPT, rig.driver.agentBindingCalls[0].persona.prompt)
        assertEquals(OfficialAgentBindingState.PENDING, rig.driver.agentBindingCalls[1].binding.state)
        // Binding delivery never touches the G1 status stream.
        assertEquals(statusesBefore, rig.statuses.size)
    }

    @Test
    fun driverInterfaceDefaultsAndUnavailableDriverFailHonestly() {
        // No private driver injected: the honest default is runtime_unavailable.
        val unavailable = UnavailableOfficialRuntimeDriver()
        var outcome: OfficialAgentBindingOutcome? = null
        unavailable.bindAgentMaterial(decodeMaterial(materialJsonMap())) { outcome = it }
        val direct = requireNotNull(outcome)
        assertFalse(direct.accepted)
        assertEquals("runtime_unavailable", direct.reason)
        unavailable.revokeAgentBinding(OWNER, null) // no-op, never throws

        // End to end while RUNNING with a driver that does not override the
        // new default methods: the interface default fails honestly.
        val rig = DefaultDriverRig()
        rig.coordinator.start()
        rig.coordinator.setEnabled(true, OWNER) { }
        rig.base.completeInstall(1, ok = true, runtimeVersion = "runtime-1")
        rig.base.completeReady(1)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)

        var receipt: OfficialAgentBindingReceipt? = null
        rig.coordinator.bindAgentMaterial(decodeMaterial(materialJsonMap())) { receipt = it }
        val rejected = requireNotNull(receipt)
        assertFalse(rejected.accepted)
        assertEquals("runtime_unavailable", rejected.reason)
        assertNull(rejected.bindingDigest)
        assertEquals(OWNER, rejected.account)
        assertEquals(1, rejected.generation)
        assertEquals(0, rig.base.agentBindingCalls.size)

        // Revoke stays accepted and idempotent with a default driver.
        var revoked: OfficialAgentBindingReceipt? = null
        rig.coordinator.revokeAgentBinding(OWNER, null) { revoked = it }
        assertTrue(requireNotNull(revoked).accepted)
    }

    @Test
    fun driverRejectionsAndThrowingDriversSettleSafely() {
        val rig = runningRig(acceptBindings = true)

        // Driver-side stale rejection (a driver may keep its own generation
        // fence) is propagated and does not poison the generation.
        rig.driver.agentBindingHandler = {
            OfficialAgentBindingOutcome(accepted = false, reason = OfficialAgentBindingReason.STALE_GENERATION)
        }
        val stale = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertFalse(stale.accepted)
        assertEquals("stale_generation", stale.reason)
        assertNull(stale.bindingDigest)
        assertEquals(1, rig.driver.agentBindingCalls.size)

        // An unknown/free-form driver reason is normalized: no text leaks.
        rig.driver.agentBindingHandler = {
            OfficialAgentBindingOutcome(accepted = false, reason = "free-form /data/user/0/x token=abc")
        }
        val unknown = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertFalse(unknown.accepted)
        assertEquals("runtime_unavailable", unknown.reason)
        assertFalse(unknown.toMap().values.any { it.toString().contains("token=") })
        assertFalse(unknown.toMap().values.any { it.toString().contains("/data/") })

        // A known driver rejection passes through unchanged.
        rig.driver.agentBindingHandler = {
            OfficialAgentBindingOutcome(accepted = false, reason = OfficialAgentBindingReason.INVALID_MATERIAL)
        }
        val invalid = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertEquals("invalid_material", invalid.reason)

        // A throwing driver is swallowed: runtime_unavailable, no pending leak.
        rig.driver.agentBindingHandler = {
            throw IllegalStateException("driver exploded: $PROMPT /data/user/0/secret token=abc")
        }
        val thrown = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertFalse(thrown.accepted)
        assertEquals("runtime_unavailable", thrown.reason)
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
        assertFalse(thrown.toMap().values.any { it.toString().contains("driver exploded") })
        assertFalse(thrown.toMap().values.any { it.toString().contains("鲸言") })
        assertEquals(0, rig.driver.pendingAgentBindingCount())

        // The failed generation was not consumed: the same material can bind.
        rig.driver.agentBindingHandler = { OfficialAgentBindingOutcome(accepted = true) }
        val retried = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertTrue(retried.accepted)
        assertEquals(digestOf('a'), retried.bindingDigest)
    }

    // ------------------------------------------------------------------ generation fence

    @Test
    fun idempotentRebindAndStaleGenerationFence() {
        val rig = runningRig(acceptBindings = true)

        fun a(gen: Int, digest: Char = 'a') = materialJsonMap(
            binding = bindingJsonMap(authGeneration = gen, bindingDigest = digestOf(digest)),
        )
        fun b(gen: Int, digest: Char = 'c') = materialJsonMap(
            binding = bindingJsonMap(
                aiProfileId = PROFILE_B,
                aiAccountId = AI_ACCOUNT_B,
                authGeneration = gen,
                bindingDigest = digestOf(digest),
            ),
        )
        // Same AI and generation as an active binding, but a changed persona:
        // the authorization identity changed without minting a new generation.
        fun aPersonaChanged(gen: Int) = materialJsonMap(
            binding = bindingJsonMap(
                authGeneration = gen,
                bindingDigest = digestOf('f'),
                personaVersion = 8,
                personaDigest = digestOf('f'),
            ),
            persona = linkedMapOf("version" to 8, "digest" to digestOf('f'), "prompt" to PROMPT),
        )

        // A=1 accepted; repeating the same binding is idempotent.
        assertTrue(bind(rig, a(1)).accepted)
        val repeatA = bind(rig, a(1))
        assertTrue(repeatA.accepted)
        assertEquals(digestOf('a'), repeatA.bindingDigest)

        // B=2 accepted next to A=1 (two AIs stay independently active).
        assertTrue(bind(rig, b(2)).accepted)

        // A=1 is still the active binding for A: idempotent even though 1 < 2.
        assertTrue(bind(rig, a(1)).accepted)
        // Same generation with a changed persona is a replay, not an update.
        val personaReplay1 = bind(rig, aPersonaChanged(1))
        assertFalse(personaReplay1.accepted)
        assertEquals("stale_generation", personaReplay1.reason)
        assertNull(personaReplay1.bindingDigest)

        // A changes persona -> A=3; B=2 stays active and can be re-sent.
        assertTrue(bind(rig, a(3, 'e')).accepted)
        assertTrue(bind(rig, b(2)).accepted)

        // Old/spent generations are rejected for every AI.
        assertEquals("stale_generation", bind(rig, a(1)).reason)
        assertTrue(bind(rig, a(3, 'e')).accepted) // current A binding is still idempotent
        // A persona change reusing the live A=3 generation is rejected too.
        val personaReplay3 = bind(rig, aPersonaChanged(3))
        assertFalse(personaReplay3.accepted)
        assertEquals("stale_generation", personaReplay3.reason)
        // B=2 was another AI's generation; never reused for A or C.
        val a2 = bind(rig, a(2))
        assertFalse(a2.accepted)
        assertEquals("stale_generation", a2.reason)
        val c1 = bind(
            rig,
            materialJsonMap(
                binding = bindingJsonMap(
                    aiProfileId = "profile-c",
                    aiAccountId = "ai-c",
                    authGeneration = 1,
                    bindingDigest = digestOf('c'),
                ),
            ),
        )
        assertFalse(c1.accepted)
        assertEquals("stale_generation", c1.reason)

        // A=4 supersedes A=3; A=3 can no longer be replayed, A=4 is idempotent.
        assertTrue(bind(rig, a(4, 'a')).accepted)
        assertEquals("stale_generation", bind(rig, a(3, 'e')).reason)
        assertTrue(bind(rig, a(4, 'a')).accepted)

        // B's old generation still works until its own generation changes.
        assertTrue(bind(rig, b(2)).accepted)
        assertTrue(bind(rig, b(5, 'c')).accepted)
        assertEquals("stale_generation", bind(rig, b(2)).reason)
        // New AI after the high-water mark is fine.
        val cFresh = bind(
            rig,
            materialJsonMap(
                binding = bindingJsonMap(
                    aiProfileId = "profile-c",
                    aiAccountId = "ai-c",
                    authGeneration = 6,
                    bindingDigest = digestOf('9'),
                ),
            ),
        )
        assertTrue(cFresh.accepted)
    }

    @Test
    fun sameGenerationRuntimeContextRefreshIsAcceptedWhilePersonaOrIdentityChangeIsStale() {
        val rig = runningRig(acceptBindings = true)

        fun a(
            gen: Int,
            digest: Char,
            runtimeGeneration: Int = 1,
            sessionId: String? = null,
            personaVersion: Int = 7,
            personaDigest: Char = 'b',
            aiAccountId: String = AI_ACCOUNT_A,
            aiDisplayName: String = "小鲸",
        ) = materialJsonMap(
            binding = bindingJsonMap(
                aiAccountId = aiAccountId,
                authGeneration = gen,
                bindingDigest = digestOf(digest),
                runtimeGeneration = runtimeGeneration,
                personaVersion = personaVersion,
                personaDigest = digestOf(personaDigest),
            ).also {
                if (sessionId != null) it["sessionId"] = sessionId
                it["aiDisplayName"] = aiDisplayName
            },
            persona = linkedMapOf(
                "version" to personaVersion,
                "digest" to digestOf(personaDigest),
                "prompt" to PROMPT,
            ),
        )

        // A=1 first delivered for runtime generation 1, no session id.
        val first = bind(rig, a(1, 'a', runtimeGeneration = 1))
        assertTrue(first.accepted)
        assertEquals(digestOf('a'), first.bindingDigest)
        assertEquals(1, first.generation)

        // Runtime restart / reconnect: the local ledger keeps authGeneration 1
        // (evidence unchanged), while the binding context moves to runtime
        // generation 2. Core's canonical digest changes; the same active AI +
        // same persona is accepted as a runtime-context refresh and re-delivered.
        val callsBefore = rig.driver.agentBindingCalls.size
        val refreshedRuntime = bind(rig, a(1, 'd', runtimeGeneration = 2))
        assertTrue(refreshedRuntime.accepted)
        assertEquals(digestOf('d'), refreshedRuntime.bindingDigest)
        assertEquals(1, refreshedRuntime.generation)
        assertEquals(callsBefore + 1, rig.driver.agentBindingCalls.size)
        assertEquals(2, rig.driver.agentBindingCalls.last().binding.runtimeGeneration)

        // Same authGeneration with a session id appearing (null -> real) and a
        // changed display name: still the same authorization identity.
        val refreshedSession = bind(
            rig,
            a(
                1,
                'e',
                runtimeGeneration = 2,
                sessionId = "sess-1",
                aiDisplayName = "小鲸·新名",
            ),
        )
        assertTrue(refreshedSession.accepted)
        assertEquals(digestOf('e'), refreshedSession.bindingDigest)
        assertEquals("sess-1", rig.driver.agentBindingCalls.last().binding.sessionId)

        // Within the same generation a changed persona is never accepted, even
        // though persona/binding are internally consistent.
        val personaChange = bind(
            rig,
            a(1, 'f', runtimeGeneration = 2, personaVersion = 8, personaDigest = 'f'),
        )
        assertFalse(personaChange.accepted)
        assertEquals("stale_generation", personaChange.reason)
        assertNull(personaChange.bindingDigest)

        // A changed identity at the same generation (different AI account id
        // with the same local profile id) is not the same active binding and is
        // not a globally fresh generation -> stale.
        val identityChange = bind(rig, a(1, '9', runtimeGeneration = 2, aiAccountId = "ai-other"))
        assertFalse(identityChange.accepted)
        assertEquals("stale_generation", identityChange.reason)

        // A genuinely newer generation is still accepted and the old one is fenced.
        val next = bind(rig, a(2, '1', runtimeGeneration = 2, sessionId = "sess-1"))
        assertTrue(next.accepted)
        assertEquals(digestOf('1'), next.bindingDigest)
        val stale = bind(rig, a(1, 'e', runtimeGeneration = 2, sessionId = "sess-1"))
        assertFalse(stale.accepted)
        assertEquals("stale_generation", stale.reason)

        // Revoking a context-refreshed binding still fences its generation.
        assertTrue(revoke(rig, OWNER, null).accepted)
        assertEquals(
            "stale_generation",
            bind(rig, a(2, '1', runtimeGeneration = 2, sessionId = "sess-1")).reason,
        )
        assertTrue(bind(rig, a(3, '2', runtimeGeneration = 2)).accepted)
    }

    @Test
    fun stopThenReEnableReDeliversSameAuthGenerationWithNewRuntimeGeneration() {
        val rig = runningRig(acceptBindings = true)

        fun a(gen: Int, digest: Char, runtimeGeneration: Int, sessionId: String? = null) =
            materialJsonMap(
                binding = bindingJsonMap(
                    authGeneration = gen,
                    bindingDigest = digestOf(digest),
                    runtimeGeneration = runtimeGeneration,
                ).also { if (sessionId != null) it["sessionId"] = sessionId },
            )

        // First run: runtime generation 1, binding context runtimeGeneration 1.
        val first = bind(rig, a(1, 'a', runtimeGeneration = 1))
        assertTrue(first.accepted)
        assertEquals(1, first.generation)
        assertEquals(digestOf('a'), first.bindingDigest)

        // Close the official runtime and enable it again: new run generation,
        // same local authGeneration (the local binding evidence did not change).
        rig.coordinator.setEnabled(false, OWNER) { }
        rig.scheduler.advanceBy(500L)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        val newRun = startAgain(rig, OWNER)
        assertTrue(newRun > 1)

        // Re-delivery for the same authGeneration with the new runtime context
        // is accepted as a refresh, not rejected as stale_generation.
        val redelivered = bind(
            rig,
            a(1, 'b', runtimeGeneration = newRun, sessionId = "sess-1"),
        )
        assertTrue(redelivered.accepted)
        assertEquals(digestOf('b'), redelivered.bindingDigest)
        assertEquals(newRun, redelivered.generation)
        assertEquals(newRun, rig.driver.agentBindingCalls.last().binding.runtimeGeneration)
        assertEquals("sess-1", rig.driver.agentBindingCalls.last().binding.sessionId)

        // A persona change without a new authGeneration is still rejected on
        // the restarted runtime; a genuinely newer generation is accepted.
        val personaReplay = bind(
            rig,
            materialJsonMap(
                binding = bindingJsonMap(
                    authGeneration = 1,
                    bindingDigest = digestOf('c'),
                    personaVersion = 8,
                    personaDigest = digestOf('c'),
                ),
                persona = linkedMapOf("version" to 8, "digest" to digestOf('c'), "prompt" to PROMPT),
            ),
        )
        assertFalse(personaReplay.accepted)
        assertEquals("stale_generation", personaReplay.reason)
        val newer = bind(rig, a(2, 'd', runtimeGeneration = newRun, sessionId = "sess-1"))
        assertTrue(newer.accepted)
        assertEquals(newRun, newer.generation)
    }

    @Test
    fun replacementProfileIdForSameAiAccountSupersedesTheOldBinding() {
        val rig = runningRig(acceptBindings = true)
        val oldProfile = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertTrue(oldProfile.accepted)

        // Local profile id becomes the host profile id for the same AI account.
        val newProfile = bind(
            rig,
            materialJsonMap(
                binding = bindingJsonMap(
                    aiProfileId = "host-profile-a",
                    authGeneration = 2,
                    bindingDigest = digestOf('b'),
                ),
            ),
        )
        assertTrue(newProfile.accepted)
        // The old binding is superseded: replaying it is stale, even though the
        // account/AI is the same.
        val replay = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertFalse(replay.accepted)
        assertEquals("stale_generation", replay.reason)
    }

    // ------------------------------------------------------------------ revoked / removed

    @Test
    fun revokeAgentBindingRevokesOneAiOrAllAndIsIdempotent() {
        val rig = runningRig(acceptBindings = true)

        fun a(gen: Int) = materialJsonMap(
            binding = bindingJsonMap(authGeneration = gen, bindingDigest = digestOf('a')),
        )
        fun b(gen: Int) = materialJsonMap(
            binding = bindingJsonMap(
                aiProfileId = PROFILE_B,
                aiAccountId = AI_ACCOUNT_B,
                authGeneration = gen,
                bindingDigest = digestOf('c'),
            ),
        )

        assertTrue(bind(rig, a(1)).accepted)
        assertTrue(bind(rig, b(2)).accepted)

        // Revoke A by its local profile id: only A is withdrawn, B stays active.
        val revokeA = revoke(rig, OWNER, PROFILE_A)
        assertTrue(revokeA.accepted)
        assertNull(revokeA.reason)
        assertNull(revokeA.bindingDigest)
        assertEquals(OWNER, revokeA.account)
        assertEquals(1, revokeA.generation)
        assertEquals(
            linkedMapOf("accepted" to true, "account" to OWNER, "generation" to 1),
            revokeA.toMap(),
        )
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to PROFILE_A))

        // A=1 can never be rebound; B=2 is unaffected (same-generation repeat).
        assertEquals("stale_generation", bind(rig, a(1)).reason)
        assertTrue(bind(rig, b(2)).accepted)

        // Revoking by the stable aiAccountId also matches the AI.
        val revokeB = revoke(rig, OWNER, AI_ACCOUNT_B)
        assertTrue(revokeB.accepted)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to AI_ACCOUNT_B))
        assertEquals("stale_generation", bind(rig, b(2)).reason)

        // Revoking an unknown AI (or repeating a revoke) is accepted and idempotent.
        var unknownAi: OfficialAgentBindingReceipt? = null
        rig.coordinator.revokeAgentBinding(OWNER, "no-such-ai") { unknownAi = it }
        assertTrue(requireNotNull(unknownAi).accepted)
        val repeat = revoke(rig, OWNER, AI_ACCOUNT_B)
        assertTrue(repeat.accepted)

        // New generations can rebind after an explicit revoke.
        assertTrue(bind(rig, a(3)).accepted)
        assertTrue(bind(rig, b(4)).accepted)

        // Revoke-all (aiId == null) clears every binding of the account.
        val revokeAll = revoke(rig, OWNER, null)
        assertTrue(revokeAll.accepted)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to null))
        assertEquals("stale_generation", bind(rig, a(3)).reason)
        assertEquals("stale_generation", bind(rig, b(4)).reason)
        // Fresh generation after revoke-all works again.
        assertTrue(bind(rig, a(5)).accepted)

        // A revoke for another account never touches this account's bindings.
        val otherAccount = revoke(rig, "p2", null)
        assertTrue(otherAccount.accepted)
        assertEquals("p2", otherAccount.account)
        assertTrue(rig.driver.agentRevokeCalls.contains("p2" to null))
        assertTrue(bind(rig, a(5)).accepted)
    }

    @Test
    fun revokeDoesNotRequireRunningEngineAndToleratesThrowingDriver() {
        val rig = CoordinatorRig()
        rig.start()
        rig.driver.revokeAgentBindingError = IllegalStateException("secret /data/user/0/x token=abc")

        // OFF: revoke is still accepted, idempotent and asks the driver to clear.
        val first = revoke(rig, "p1", null)
        assertTrue(first.accepted)
        assertEquals("p1", first.account)
        assertEquals(0, first.generation)
        assertNull(first.bindingDigest)
        assertNull(first.reason)
        assertEquals(listOf("p1" to null), rig.driver.agentRevokeCalls)
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
        // Driver exception text never reaches the receipt.
        assertFalse(first.toMap().values.any { it.toString().contains("secret") })
        assertFalse(first.toMap().values.any { it.toString().contains("token=") })
        // Repeating the revoke stays accepted and still reaches the driver.
        val second = revoke(rig, "p1", null)
        assertTrue(second.accepted)
        assertEquals(2, rig.driver.agentRevokeCalls.size)
        assertEquals(2, rig.coordinator.agentBindingDriverFailureCount())
    }

    @Test
    fun revokeAccountCascadesToAgentBindingsAndRejectsOldGenerations() {
        val rig = runningRig(acceptBindings = true)

        fun a(gen: Int, digest: Char = 'a') = materialJsonMap(
            binding = bindingJsonMap(authGeneration = gen, bindingDigest = digestOf(digest)),
        )
        fun b(gen: Int, digest: Char = 'c') = materialJsonMap(
            binding = bindingJsonMap(
                aiProfileId = PROFILE_B,
                aiAccountId = AI_ACCOUNT_B,
                authGeneration = gen,
                bindingDigest = digestOf(digest),
            ),
        )

        assertTrue(bind(rig, a(1)).accepted)
        assertTrue(bind(rig, b(2)).accepted)

        // A throwing driver revoke must not stop the cascade or the stop flow.
        rig.driver.revokeAgentBindingError = IllegalStateException("driver failed: $PROMPT /data/x")
        var stopped: ServiceReceipt? = null
        rig.coordinator.revokeAccount(OWNER) { stopped = it }
        rig.scheduler.advanceBy(500L)
        assertEquals(ServiceReceipt(1, false), stopped)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to null))
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
        rig.driver.revokeAgentBindingError = null

        // Old generations stay rejected after the runtime comes back.
        val runtimeGen = startAgain(rig, OWNER)
        assertTrue(runtimeGen > 1)
        val oldA = bind(rig, a(1))
        assertFalse(oldA.accepted)
        assertEquals("stale_generation", oldA.reason)
        assertEquals(runtimeGen, oldA.generation)
        val oldB = bind(rig, b(2))
        assertFalse(oldB.accepted)
        assertEquals("stale_generation", oldB.reason)

        // A fresh generation is accepted and returned with the new run generation.
        val fresh = bind(rig, a(3, 'd'))
        assertTrue(fresh.accepted)
        assertEquals(runtimeGen, fresh.generation)
        assertEquals(digestOf('d'), fresh.bindingDigest)
    }

    @Test
    fun revokeAccountCascadeRunsEvenWhenAccountDoesNotOwnRuntime() {
        val rig = runningRig(acceptBindings = true)
        assertTrue(bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a')))).accepted)

        rig.driver.revokeAgentBindingError = IllegalStateException("other account driver failure")
        var other: ServiceReceipt? = null
        rig.coordinator.revokeAccount("p2") { other = it }
        // G1 behavior is unchanged: another account's revoke does not stop this runtime.
        assertEquals(ServiceReceipt(1, true), other)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)
        // The cascade still cleared p2's (empty) binding state and notified the driver.
        assertTrue(rig.driver.agentRevokeCalls.contains("p2" to null))
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
        rig.driver.revokeAgentBindingError = null

        // This account's binding is untouched by p2's revoke.
        val again = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertTrue(again.accepted)
    }

    @Test
    fun accountSwitchRetiresPreviousAccountBindings() {
        val rig = runningRig(acceptBindings = true)
        assertTrue(bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a')))).accepted)

        // Switching to another account clears the old account's binding and driver material.
        val switchedGen = switchAccount(rig, "p2")
        assertEquals(2, switchedGen)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to null))
        assertEquals("p2", rig.coordinator.status().account)

        // Old account material is rejected while another account runs.
        val oldAccount = bind(
            rig,
            materialJsonMap(account = OWNER, binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))),
        )
        assertFalse(oldAccount.accepted)
        assertEquals("account_mismatch", oldAccount.reason)

        // New account binding uses a fresh generation and the new run generation.
        val p2Binding = bind(
            rig,
            materialJsonMap(
                account = "p2",
                binding = bindingJsonMap(account = "p2", authGeneration = 3, bindingDigest = digestOf('e')),
            ),
        )
        assertTrue(p2Binding.accepted)
        assertEquals(2, p2Binding.generation)

        // Switching back to the first account retires p2's binding and fences the old p1 generation.
        val backGen = switchAccount(rig, OWNER)
        assertEquals(3, backGen)
        assertTrue(rig.driver.agentRevokeCalls.contains("p2" to null))
        val oldP1 = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))
        assertFalse(oldP1.accepted)
        assertEquals("stale_generation", oldP1.reason)
        val newP1 = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 4, bindingDigest = digestOf('f'))))
        assertTrue(newP1.accepted)
        assertEquals(3, newP1.generation)
    }

    // ------------------------------------------------------------------ in-flight races

    @Test
    fun inFlightBindingCancelledByRevoke() {
        val rig = runningRig(acceptBindings = true)
        rig.driver.deferAgentBinding = true

        var receipt: OfficialAgentBindingReceipt? = null
        rig.coordinator.bindAgentMaterial(decodeMaterial(materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))) {
            receipt = it
        }
        assertNull("deferred driver has not settled yet", receipt)
        assertEquals(1, rig.driver.pendingAgentBindingCount())
        assertEquals(1, rig.driver.agentBindingCalls.size)

        // Revoke while the delivery is in flight: accepted immediately.
        var revoked: OfficialAgentBindingReceipt? = null
        rig.coordinator.revokeAgentBinding(OWNER, null) { revoked = it }
        assertTrue(requireNotNull(revoked).accepted)
        assertNull("revoke settles without waiting for the deferred bind", receipt)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to null))

        // The late driver acceptance must not resurrect the binding.
        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val late = requireNotNull(receipt)
        assertFalse(late.accepted)
        assertEquals("stale_generation", late.reason)
        assertNull(late.bindingDigest)

        // The revoked generation is fenced; a fresh generation can bind.
        rig.driver.deferAgentBinding = false
        assertEquals("stale_generation", bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a')))).reason)
        val fresh = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 2, bindingDigest = digestOf('b'))))
        assertTrue(fresh.accepted)
        assertEquals(digestOf('b'), fresh.bindingDigest)
    }

    @Test
    fun inFlightBindingRejectedWhenRuntimeStopsOrRestarts() {
        val rig = runningRig(acceptBindings = true)
        rig.driver.deferAgentBinding = true

        // (a) Runtime stops while the driver is settling: the late verdict is
        // rejected as engine_not_running and the generation was never consumed.
        var first: OfficialAgentBindingReceipt? = null
        rig.coordinator.bindAgentMaterial(decodeMaterial(materialJsonMap(binding = bindingJsonMap(authGeneration = 1, bindingDigest = digestOf('a'))))) {
            first = it
        }
        rig.coordinator.setEnabled(false, OWNER) { }
        rig.scheduler.advanceBy(500L)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val stopped = requireNotNull(first)
        assertFalse(stopped.accepted)
        assertEquals("engine_not_running", stopped.reason)

        // (b) Runtime restarts (same account, new run generation) while a
        // delivery for the old generation is in flight: the late acceptance is
        // fenced as stale_generation; the same authGeneration can be delivered
        // to the new runtime afterwards.
        rig.coordinator.setEnabled(true, OWNER) { }
        rig.scheduler.advanceBy(500L)
        val newRunGen = rig.coordinator.status().activeGeneration ?: error("no active generation")
        rig.driver.completeReady(newRunGen)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)

        var second: OfficialAgentBindingReceipt? = null
        rig.coordinator.bindAgentMaterial(decodeMaterial(materialJsonMap(binding = bindingJsonMap(authGeneration = 2, bindingDigest = digestOf('b'))))) {
            second = it
        }
        assertNull(second)
        // Restart again while the second delivery is pending.
        rig.coordinator.setEnabled(false, OWNER) { }
        rig.scheduler.advanceBy(500L)
        rig.coordinator.setEnabled(true, OWNER) { }
        rig.scheduler.advanceBy(500L)
        val thirdRunGen = rig.coordinator.status().activeGeneration ?: error("no active generation")
        rig.driver.completeReady(thirdRunGen)
        assertEquals(OfficialPhase.RUNNING, rig.coordinator.status().phase)

        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val restarted = requireNotNull(second)
        assertFalse(restarted.accepted)
        assertEquals("stale_generation", restarted.reason)
        assertNull(restarted.bindingDigest)

        rig.driver.deferAgentBinding = false
        rig.driver.agentBindingHandler = { OfficialAgentBindingOutcome(accepted = true) }
        val retried = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 2, bindingDigest = digestOf('b'))))
        assertTrue(retried.accepted)
        assertEquals(thirdRunGen, retried.generation)
        assertEquals(digestOf('b'), retried.bindingDigest)
    }

    // ------------------------------------------------------------------ security / hygiene

    @Test
    fun receiptsStatusAndErrorsNeverCarryMaterialTextOrSecrets() {
        val marker = "PERSONA-SECRET-MARKER-{{name}}"
        val material = materialJsonMap(
            persona = linkedMapOf("version" to 7, "digest" to digestOf('b'), "prompt" to marker),
        )
        val rig = runningRig(acceptBindings = true)
        val statusesBefore = rig.statuses.joinToString("\n")

        // Driver rejects with text that embeds the persona and secrets.
        rig.driver.agentBindingHandler = {
            OfficialAgentBindingOutcome(accepted = false, reason = "rejected: $marker token=abc123 /data/user/0/x")
        }
        val rejected = bind(rig, material)
        assertFalse(rejected.accepted)
        assertEquals("runtime_unavailable", rejected.reason)
        assertFalse(rejected.toMap().values.any { it.toString().contains("PERSONA-SECRET-MARKER") })
        assertFalse(rejected.toMap().values.any { it.toString().contains("token=") })
        assertFalse(rejected.toMap().values.any { it.toString().contains("/data/") })

        // A throwing driver that prints the persona must not leak it.
        rig.driver.agentBindingHandler = {
            throw IllegalStateException("failed with $marker token=abc123 /data/user/0/x")
        }
        val thrown = bind(rig, material)
        assertFalse(thrown.accepted)
        assertEquals("runtime_unavailable", thrown.reason)
        assertFalse(thrown.toMap().values.any { it.toString().contains("PERSONA-SECRET-MARKER") })
        assertFalse(thrown.toMap().values.any { it.toString().contains("token=") })

        // Accepted receipt carries ids/digest only, never the persona.
        rig.driver.agentBindingHandler = { OfficialAgentBindingOutcome(accepted = true) }
        val accepted = bind(rig, material)
        assertTrue(accepted.accepted)
        assertEquals(setOf("accepted", "account", "generation", "bindingDigest"), accepted.toMap().keys)
        assertFalse(accepted.toMap().values.any { it.toString().contains("PERSONA-SECRET-MARKER") })

        // Revoke receipt carries no material either.
        rig.driver.revokeAgentBindingError = IllegalStateException("revoke failed: $marker token=abc123")
        val revoked = revoke(rig, OWNER, null)
        assertTrue(revoked.accepted)
        assertEquals(setOf("accepted", "account", "generation"), revoked.toMap().keys)
        assertFalse(revoked.toMap().values.any { it.toString().contains("PERSONA-SECRET-MARKER") })

        // Binding delivery never wrote persona text into the G1 status stream.
        val statusesAfter = rig.statuses.joinToString("\n")
        assertEquals(statusesBefore.length, statusesAfter.length)
        assertFalse(statusesAfter.contains("PERSONA-SECRET-MARKER"))
    }
}

// -------------------------------------------------------------------- fixtures

private const val OWNER = "p1"
private const val PROFILE_A = "profile-a"
private const val AI_ACCOUNT_A = "ai-a"
private const val PROFILE_B = "profile-b"
private const val AI_ACCOUNT_B = "ai-b"
private const val PROMPT = "你是鲸言的伙伴。{{name}} 与 {json} 必须原样保留。"

private fun digestOf(seed: Char): String = seed.toString().repeat(64)

private fun bindingJsonMap(
    account: String = OWNER,
    aiProfileId: String = PROFILE_A,
    aiAccountId: String = AI_ACCOUNT_A,
    authGeneration: Int = 1,
    bindingDigest: String = digestOf('a'),
    personaVersion: Int = 7,
    personaDigest: String = digestOf('b'),
    state: String = "active",
    presetId: String = "jingyu-persona",
    runtimeGeneration: Int = 1,
): MutableMap<String, Any?> = linkedMapOf(
    "schemaVersion" to 1,
    "presetId" to presetId,
    "runtimeGeneration" to runtimeGeneration,
    "ownerAccountId" to account,
    "aiProfileId" to aiProfileId,
    "aiAccountId" to aiAccountId,
    "aiDisplayName" to "小鲸",
    "personaVersion" to personaVersion,
    "personaDigest" to personaDigest,
    "authGeneration" to authGeneration,
    "bindingDigest" to bindingDigest,
    "modelScope" to linkedMapOf(
        "providers" to emptyList<String>(),
        "models" to emptyList<String>(),
        "restricted" to true,
    ),
    "state" to state,
    "createdAtMs" to 1_700_000_000_000L,
    "updatedAtMs" to 1_700_000_000_000L,
)

private fun timeJsonMap(): MutableMap<String, Any?> = linkedMapOf(
    "v" to 1,
    "snapshotId" to "rt_0123456789abcdef0123456789abcdef",
    "scope" to "conv-1",
    "requestId" to "req-1",
    "fixedAtMs" to 1_700_000_000_000L,
    "ianaZone" to "Asia/Shanghai",
    "utcOffsetMinutes" to 480,
    "localDate" to "2026-12-18",
    "localTime" to "08:00",
    "weekday" to 5,
    "timeZoneEvidence" to "explicitIana",
    "historyCutoffSeq" to 12,
    "lastMessageAtMs" to 1_699_999_000_000L,
    "lastDeliveredAtMs" to 1_699_999_500_000L,
    "authorizationVersion" to 5,
    "authorizationSource" to "local_agent_binding",
)

private fun materialJsonMap(
    account: String = OWNER,
    binding: Map<String, Any?> = bindingJsonMap(),
    preset: Map<String, Any?> = linkedMapOf("id" to "jingyu-persona", "interpolate" to false, "complete" to true),
    persona: Map<String, Any?> = linkedMapOf("version" to 7, "digest" to digestOf('b'), "prompt" to PROMPT),
    time: Map<String, Any?> = timeJsonMap(),
    memorySource: Map<String, Any?> = linkedMapOf("kind" to "none", "revision" to 0),
    schemaVersion: Any? = 1,
): MutableMap<String, Any?> = linkedMapOf(
    "schemaVersion" to schemaVersion,
    "account" to account,
    "binding" to binding,
    "preset" to preset,
    "persona" to persona,
    "time" to time,
    "memorySource" to memorySource,
)

/** Minimal JSON writer for test payloads (objects/arrays/strings/integers/booleans/null). */
private fun json(value: Any?): String = when (value) {
    null -> "null"
    is String -> buildString {
        append('"')
        for (c in value) {
            when (c) {
                '"' -> append("\\\"")
                '\\' -> append("\\\\")
                '\n' -> append("\\n")
                '\r' -> append("\\r")
                '\t' -> append("\\t")
                else -> append(c)
            }
        }
        append('"')
    }
    is Boolean -> value.toString()
    is Int, is Long -> value.toString()
    is Double -> value.toString()
    is Map<*, *> -> value.entries.joinToString(",", "{", "}") { (k, v) -> json(k as String) + ":" + json(v) }
    is List<*> -> value.joinToString(",", "[", "]") { json(it) }
    else -> throw IllegalArgumentException("unsupported test JSON value: ${value::class}")
}

private fun decodeMaterial(map: Map<String, Any?>): OfficialAgentMaterial =
    OfficialAgentBindingArgs.decodeBind(mapOf("material" to json(map)))

private fun bind(rig: CoordinatorRig, map: Map<String, Any?>): OfficialAgentBindingReceipt {
    val material = decodeMaterial(map)
    var receipt: OfficialAgentBindingReceipt? = null
    rig.coordinator.bindAgentMaterial(material) { receipt = it }
    return requireNotNull(receipt) { "bindAgentMaterial did not settle" }
}

private fun revoke(
    rig: CoordinatorRig,
    account: String,
    aiId: String? = null,
): OfficialAgentBindingReceipt {
    var receipt: OfficialAgentBindingReceipt? = null
    rig.coordinator.revokeAgentBinding(account, aiId) { receipt = it }
    return requireNotNull(receipt) { "revokeAgentBinding did not settle" }
}

/** Starts a cold rig to RUNNING as [account] (generation 1) and optionally accepts bindings. */
private fun runningRig(
    account: String = OWNER,
    acceptBindings: Boolean = false,
): CoordinatorRig {
    val rig = CoordinatorRig()
    rig.start()
    if (acceptBindings) {
        rig.driver.agentBindingHandler = { OfficialAgentBindingOutcome(accepted = true) }
    }
    rig.coordinator.setEnabled(true, account) { }
    rig.driver.completeInstall(1, ok = true, runtimeVersion = "runtime-1")
    rig.driver.completeReady(1)
    check(rig.coordinator.status().phase == OfficialPhase.RUNNING) {
        "rig not running: ${rig.coordinator.status().phase}"
    }
    return rig
}

/** Enables [account] again after a settled stop and completes the new run to RUNNING. */
private fun startAgain(rig: CoordinatorRig, account: String = OWNER): Int {
    rig.coordinator.setEnabled(true, account) { }
    rig.scheduler.advanceBy(500L)
    val status = rig.coordinator.status()
    check(status.account == account) { "account not started: ${status.account}" }
    val generation = status.activeGeneration ?: error("no active generation (phase ${status.phase})")
    if (status.phase == OfficialPhase.INSTALLING) {
        rig.driver.completeInstall(generation, ok = true, runtimeVersion = "runtime-1")
    }
    rig.driver.completeReady(generation)
    check(rig.coordinator.status().phase == OfficialPhase.RUNNING) {
        "not running after enable: ${rig.coordinator.status().phase}"
    }
    return generation
}

/** Switches the running runtime to [toAccount] and settles the new run to RUNNING. */
private fun switchAccount(rig: CoordinatorRig, toAccount: String): Int {
    rig.coordinator.setEnabled(true, toAccount) { }
    rig.scheduler.advanceBy(500L)
    val status = rig.coordinator.status()
    check(status.account == toAccount) { "account not switched: ${status.account} (phase ${status.phase})" }
    val generation = status.activeGeneration ?: error("no active generation after switch (phase ${status.phase})")
    if (status.phase == OfficialPhase.INSTALLING) {
        rig.driver.completeInstall(generation, ok = true, runtimeVersion = "runtime-1")
    }
    rig.driver.completeReady(generation)
    check(rig.coordinator.status().phase == OfficialPhase.RUNNING) {
        "not running after switch: ${rig.coordinator.status().phase}"
    }
    return generation
}

/**
 * A driver that runs the G1 lifecycle through [delegate] but deliberately does
 * not override the R3/G3a binding methods, so the interface defaults are
 * exercised end to end (`runtime_unavailable`, no-op revoke).
 */
private class DriverWithoutBindingSupport(
    private val delegate: FakeOfficialRuntimeDriver,
) : OfficialRuntimeDriver {
    override fun inspect(): OfficialRuntimeSnapshot = delegate.inspect()

    override fun install(generation: Int, onDone: (OfficialInstallOutcome) -> Unit) =
        delegate.install(generation, onDone)

    override fun start(
        generation: Int,
        account: String,
        runtimeVersion: String,
        onReady: (OfficialReadyInfo) -> Unit,
        onFailed: (OfficialRuntimeError) -> Unit,
    ) = delegate.start(generation, account, runtimeVersion, onReady, onFailed)

    override fun requestStop(request: OfficialStopRequest) = delegate.requestStop(request)
}

private class DefaultDriverRig {
    val scheduler = ManualScheduler()
    val base = FakeOfficialRuntimeDriver(scheduler)
    val store = InMemoryOfficialRuntimeStore()
    val statuses = mutableListOf<OfficialRuntimeStatus>()
    val coordinator = OfficialRuntimeCoordinator(
        driver = DriverWithoutBindingSupport(base),
        store = store,
        scheduler = scheduler,
        config = OfficialRuntimeConfig(
            stopTimeoutMs = 100L,
            stopPollIntervalMs = 10L,
            stopTimeoutPollIntervalMs = 50L,
        ),
        onStatus = { statuses.add(it) },
    )
}
