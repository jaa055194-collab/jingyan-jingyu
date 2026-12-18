package com.jingyu.client_flutter.official

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * R3/G3a runtime-layer agent binding delivery tests (post-review: B1/M1/M4).
 *
 * Coverage: strict material decode (unknown additive fields ignored; missing or
 * wrong-typed fields rejected), `bad_args`-level argument decoding, design
 * validation (`engine_not_running`, `account_mismatch`, `invalid_material`,
 * `stale_generation`), prompt-hash / canonical binding-digest / T1 time-snapshot
 * integrity with the real canonical fixture, honest `runtime_unavailable`
 * default driver, success receipts echoing the request digest, idempotent
 * rebind, per-AI isolation with a globally monotonic authGeneration fence,
 * same-generation runtime-context refresh vs persona/identity replay rejection,
 * revoke-by-AI/all with honest driver-failure receipts and retry, serial driver
 * lanes (in-flight supersede / revoke / stop / restart / account cascade keep the
 * driver's final state equal to the newest accepted generation or revoked),
 * account switch retirement, and a security check that no persona text or
 * driver exception text reaches receipts/status.
 */
class OfficialAgentBindingTest {

    // ------------------------------------------------------------------ integrity vectors

    @Test
    fun canonicalPromptBindingAndTimeVectorsMatchDartAndAreAccepted() {
        // Real canonical vectors computed by Dart (core AgentPresetBinding /
        // RequestTimeSnapshot). If Kotlin's canonical encoder drifts, these fail.
        assertEquals(SAMPLE_PERSONA_DIGEST, officialAgentPromptDigest(SAMPLE_PROMPT))
        assertEquals(SAMPLE_PERSONA_DIGEST, officialAgentPromptDigest(PROMPT))
        val sample = sampleMaterialMap()
        assertEquals(SAMPLE_BINDING_DIGEST, materialDigest(sample))
        assertEquals(SAMPLE_SNAPSHOT_ID, (sample["time"] as Map<*, *>)["snapshotId"])

        val rig = runningRig(account = SAMPLE_OWNER, acceptBindings = true)
        val receipt = bind(rig, sample)
        assertTrue(receipt.accepted)
        assertNull(receipt.reason)
        assertEquals(SAMPLE_OWNER, receipt.account)
        assertEquals(1, receipt.generation)
        // The accepted receipt echoes exactly the request's binding digest.
        assertEquals(SAMPLE_BINDING_DIGEST, receipt.bindingDigest)
        assertEquals(
            linkedMapOf(
                "accepted" to true,
                "account" to SAMPLE_OWNER,
                "generation" to 1,
                "bindingDigest" to SAMPLE_BINDING_DIGEST,
            ),
            receipt.toMap(),
        )
        val delivered = rig.driver.agentBindingCalls.single()
        assertEquals(SAMPLE_PROMPT, delivered.persona.prompt)
        assertEquals("sample-conv-1", delivered.binding.conversationId)
        assertEquals("sample-session-1", delivered.binding.sessionId)
        assertEquals(SAMPLE_BINDING_DIGEST, rig.driver.appliedAgentDigest)
        assertEquals(2, rig.driver.appliedAgentGeneration)
    }

    // ------------------------------------------------------------------ material codec

    @Test
    fun materialCodecDecodesDesignPayloadAndIgnoresUnknownFields() {
        val map = materialJsonMap(
            binding = bindingJsonMap(
                sessionId = "sess-1",
                conversationId = "conv-1",
                authGeneration = 5,
                runtimeGeneration = 9,
            ),
        ).also { root ->
            root["futureTopLevel"] = linkedMapOf("x" to 1)
            val binding = root["binding"] as MutableMap<String, Any?>
            binding["futureBindingField"] = "ignored"
            (binding["modelScope"] as MutableMap<String, Any?>)["futureScopeField"] = null
            (root["preset"] as MutableMap<String, Any?>)["futurePresetField"] = true
            (root["persona"] as MutableMap<String, Any?>)["futurePersonaField"] = 1
            (root["time"] as MutableMap<String, Any?>)["futureTimeField"] = "ignored"
            (root["memorySource"] as MutableMap<String, Any?>)["futureMemoryField"] = listOf(1, 2)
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
        assertEquals(PROMPT_DIGEST, binding.personaDigest)
        assertEquals(5, binding.authGeneration)
        assertEquals(materialDigest(map), binding.bindingDigest)
        assertEquals(OfficialAgentModelScope(emptyList(), emptyList(), true), binding.modelScope)
        assertEquals(OfficialAgentBindingState.ACTIVE, binding.state)
        assertEquals(1_700_000_000_000L, binding.createdAtMs)
        assertEquals(1_700_000_000_000L, binding.updatedAtMs)
        assertNull(binding.retiredReason)
        assertEquals(OfficialAgentPresetRef("jingyu-persona", false, true), material.preset)
        assertEquals(OfficialAgentPersona(7, PROMPT_DIGEST, PROMPT), material.persona)
        // Persona text is internal: the default toString must not leak it.
        assertEquals(PROMPT, material.persona.prompt)
        assertFalse(material.persona.toString().contains("sample persona"))
        assertFalse(material.toString().contains("sample persona"))
        val time = material.time
        assertEquals(1, time.v)
        assertEquals(
            timeJsonMap(scope = "conv-1", authorizationVersion = 5)["snapshotId"],
            time.snapshotId,
        )
        assertEquals("conv-1", time.scope)
        assertEquals("sample-req-1", time.requestId)
        assertEquals(1_797_552_720_000L, time.fixedAtMs)
        assertEquals("Asia/Shanghai", time.ianaZone)
        assertEquals(480, time.utcOffsetMinutes)
        assertEquals("2026-12-18", time.localDate)
        assertEquals("08:12", time.localTime)
        assertNull(time.weekday)
        assertEquals("explicitIana", time.timeZoneEvidence)
        assertEquals(42, time.historyCutoffSeq)
        assertNull(time.lastMessageAtMs)
        assertNull(time.lastDeliveredAtMs)
        assertEquals(5, time.authorizationVersion)
        assertEquals("local_agent_binding", time.authorizationSource)
        assertEquals(OfficialAgentMemorySource(OfficialAgentMemoryKind.NONE, 0), material.memorySource)
    }

    @Test
    fun materialCodecAcceptsAbsentOrNullOptionalFieldsAndEscapedText() {
        val withoutOptional = bindingJsonMap()
        assertFalse(withoutOptional.containsKey("sessionId"))
        assertFalse(withoutOptional.containsKey("conversationId"))
        assertFalse(withoutOptional.containsKey("retiredReason"))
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
        val base = materialJsonMap(
            persona = personaJson(7, "PLACEHOLDER", PROMPT_DIGEST),
            time = timeJsonMap(),
        )
        val json = json(base).replace(
            "\"PLACEHOLDER\"",
            "\"\\u4f60\\u597d {{name}} \\\"q\\\" \\\\ {}\"",
        )
        val material = OfficialAgentBindingArgs.decodeBind(mapOf("material" to json))
        assertEquals("你好 {{name}} \"q\" \\ {}", material.persona.prompt)

        val withEscapes = decodeMaterial(
            materialJsonMap(
                persona = personaJson(7, "line1\nline2\t\"quoted\" \\ slash {{x}}", PROMPT_DIGEST),
                time = timeJsonMap(),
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

        invalid("missing account", "material.account", materialJsonMap().also { it.remove("account") })
        invalid("missing binding", "material.binding", materialJsonMap().also { it.remove("binding") })
        invalid("missing preset", "material.preset", materialJsonMap().also { it.remove("preset") })
        invalid("missing persona", "material.persona", materialJsonMap().also { it.remove("persona") })
        invalid("missing time", "material.time", materialJsonMap().also { it.remove("time") })
        invalid("missing memorySource", "material.memorySource", materialJsonMap().also { it.remove("memorySource") })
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
                time = timeJsonMap(),
                persona = personaJson(),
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
            materialJsonMap(persona = linkedMapOf("version" to 7, "digest" to PROMPT_DIGEST)),
        )
        invalid(
            "persona version string",
            "persona.version",
            materialJsonMap(persona = linkedMapOf("version" to "7", "digest" to PROMPT_DIGEST, "prompt" to PROMPT)),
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

    // ------------------------------------------------------------------ integrity negative cases

    @Test
    fun integrityRejectsTamperedPromptBindingTimeAndReceiptDigest() {
        val rig = runningRig(account = SAMPLE_OWNER, acceptBindings = true)
        val valid = sampleMaterialMap()
        assertEquals(SAMPLE_BINDING_DIGEST, materialDigest(valid))
        val accepted = bind(rig, valid)
        assertTrue(accepted.accepted)
        assertEquals(SAMPLE_BINDING_DIGEST, accepted.bindingDigest)
        assertEquals(SAMPLE_BINDING_DIGEST, rig.driver.appliedAgentDigest)
        assertEquals(2, rig.driver.appliedAgentGeneration)

        fun rejected(name: String, map: Map<String, Any?>) {
            val callsBefore = rig.driver.agentBindingCalls.size
            val digestBefore = rig.driver.appliedAgentDigest
            val receipt = bind(rig, map)
            assertFalse("accepted: $name", receipt.accepted)
            assertEquals("reason: $name", "invalid_material", receipt.reason)
            assertNull("digest: $name", receipt.bindingDigest)
            assertEquals("driver calls: $name", callsBefore, rig.driver.agentBindingCalls.size)
            assertEquals("driver state: $name", digestBefore, rig.driver.appliedAgentDigest)
        }

        // Prompt swapped while version/digest fields stay unchanged.
        rejected(
            "prompt swap",
            sampleMaterialMap().also {
                (it["persona"] as MutableMap<String, Any?>)["prompt"] = "sample persona 小鲸!"
            },
        )
        // Binding field changed while the canonical bindingDigest stays stale.
        rejected(
            "binding field tamper",
            sampleMaterialMap().also {
                val binding = it["binding"] as MutableMap<String, Any?>
                binding["aiDisplayName"] = "小鲸·改"
            },
        )
        // Time snapshot tampering: the snapshotId no longer matches the content.
        rejected(
            "time fixedAtMs tamper",
            sampleMaterialMap().also {
                (it["time"] as MutableMap<String, Any?>)["fixedAtMs"] = 1_797_552_720_001L
            },
        )
        rejected(
            "time snapshotId tamper",
            sampleMaterialMap().also {
                (it["time"] as MutableMap<String, Any?>)["snapshotId"] = "rt_" + "0".repeat(32)
            },
        )
        rejected(
            "time scope tamper",
            sampleMaterialMap().also {
                (it["time"] as MutableMap<String, Any?>)["scope"] = "sample-conv-2"
            },
        )
        rejected(
            "time authorization version tamper",
            sampleMaterialMap().also {
                (it["time"] as MutableMap<String, Any?>)["authorizationVersion"] = 3
            },
        )
        rejected(
            "time authorization source tamper",
            sampleMaterialMap().also {
                (it["time"] as MutableMap<String, Any?>)["authorizationSource"] = "other_source"
            },
        )
        rejected(
            "time evidence tamper",
            sampleMaterialMap().also {
                (it["time"] as MutableMap<String, Any?>)["timeZoneEvidence"] = "unknown"
            },
        )
        rejected(
            "time zone tamper",
            sampleMaterialMap().also {
                (it["time"] as MutableMap<String, Any?>)["ianaZone"] = "Mars/Phobos"
            },
        )
        rejected(
            "time offset tamper",
            sampleMaterialMap().also {
                (it["time"] as MutableMap<String, Any?>)["utcOffsetMinutes"] = 999
            },
        )

        // Same generation, changed prompt AND consistently re-minted digests: the
        // prompt is bound to the digest, and a persona change reusing a live
        // generation is a replay (stale_generation), never a refresh.
        val newPrompt = "sample persona 小鲸 v2"
        val newDigest = officialAgentPromptDigest(newPrompt)
        val sameGenNewPersona = sampleMaterialMap().also {
            it["binding"] = sampleBindingMap().also { binding ->
                binding["personaDigest"] = newDigest
                binding["bindingDigest"] = officialAgentBindingDigest(
                    OfficialAgentBinding(
                        schemaVersion = 1,
                        presetId = "jingyu-persona",
                        sessionId = "sample-session-1",
                        runtimeGeneration = 3,
                        ownerAccountId = SAMPLE_OWNER,
                        aiProfileId = "sample-ai-1",
                        aiAccountId = "sample-ai-account-1",
                        aiDisplayName = "小鲸",
                        conversationId = "sample-conv-1",
                        personaVersion = 7,
                        personaDigest = newDigest,
                        authGeneration = 2,
                        bindingDigest = "",
                        modelScope = OfficialAgentModelScope(emptyList(), emptyList(), true),
                        state = OfficialAgentBindingState.ACTIVE,
                        createdAtMs = 0L,
                        updatedAtMs = 0L,
                        retiredReason = null,
                    ),
                )
            }
            it["persona"] = personaJson(7, newPrompt, newDigest)
        }
        val stale = bind(rig, sameGenNewPersona)
        assertFalse(stale.accepted)
        assertEquals("stale_generation", stale.reason)
        assertNull(stale.bindingDigest)

        // A driver "accepted" receipt echoing a different digest is not trusted:
        // the delivery is rejected, nothing is committed and the driver is cleared.
        val wrongRig = runningRig(account = SAMPLE_OWNER)
        wrongRig.driver.agentBindingHandler = {
            OfficialAgentBindingOutcome(accepted = true, bindingDigest = "0".repeat(64))
        }
        val wrongDigest = bind(wrongRig, sampleMaterialMap())
        assertFalse(wrongDigest.accepted)
        assertEquals("runtime_unavailable", wrongDigest.reason)
        assertNull(wrongDigest.bindingDigest)
        assertNull(wrongRig.driver.appliedAgentGeneration)
        assertEquals(listOf(SAMPLE_OWNER to "sample-ai-1"), wrongRig.driver.agentRevokeCalls)
        assertEquals(1, wrongRig.driver.agentBindingCalls.size)

        // With a matching digest echo (or no echo) the request digest is preserved
        // in the accepted receipt and the binding is committed.
        wrongRig.driver.agentBindingHandler = { material ->
            OfficialAgentBindingOutcome(accepted = true, bindingDigest = material.binding.bindingDigest)
        }
        val retried = bind(wrongRig, sampleMaterialMap())
        assertTrue(retried.accepted)
        assertEquals(SAMPLE_BINDING_DIGEST, retried.bindingDigest)
        assertEquals(SAMPLE_BINDING_DIGEST, wrongRig.driver.appliedAgentDigest)
    }

    // ------------------------------------------------------------------ bind validation

    @Test
    fun bindRejectsWhenEngineIsNotRunning() {
        val off = CoordinatorRig()
        off.start()
        val offReceipt = bind(off, materialJsonMap())
        assertFalse(offReceipt.accepted)
        assertEquals("engine_not_running", offReceipt.reason)
        assertEquals(OWNER, offReceipt.account)
        assertEquals(0, offReceipt.generation)
        assertNull(offReceipt.bindingDigest)
        assertTrue(off.driver.agentBindingCalls.isEmpty())

        val installing = CoordinatorRig()
        installing.start()
        installing.coordinator.setEnabled(true, OWNER) { }
        assertEquals(OfficialPhase.INSTALLING, installing.coordinator.status().phase)
        val installingReceipt = bind(installing, materialJsonMap())
        assertFalse(installingReceipt.accepted)
        assertEquals("engine_not_running", installingReceipt.reason)
        assertEquals(1, installingReceipt.generation)
        assertTrue(installing.driver.agentBindingCalls.isEmpty())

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

        val other = bind(rig, materialJsonMap(account = "p2", binding = bindingJsonMap(account = "p2")))
        assertFalse(other.accepted)
        assertEquals("account_mismatch", other.reason)
        assertEquals("p2", other.account)
        assertEquals(1, other.generation)
        assertNull(other.bindingDigest)

        val blank = bind(rig, materialJsonMap(account = "", binding = bindingJsonMap(account = "")))
        assertFalse(blank.accepted)
        assertEquals("account_mismatch", blank.reason)
        assertEquals("", blank.account)

        val whitespace = bind(rig, materialJsonMap(account = "   ", binding = bindingJsonMap(account = "   ")))
        assertFalse(whitespace.accepted)
        assertEquals("account_mismatch", whitespace.reason)
        assertEquals("", whitespace.account)

        // Material targets the running account but the binding belongs to another owner.
        val ownerMismatch = bind(rig, materialJsonMap(account = OWNER, binding = bindingJsonMap(account = "p2")))
        assertFalse(ownerMismatch.accepted)
        assertEquals("account_mismatch", ownerMismatch.reason)
        assertEquals(OWNER, ownerMismatch.account)

        val blankOwner = bind(rig, materialJsonMap(account = OWNER, binding = bindingJsonMap(account = "  ")))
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
                binding = bindingJsonMap(personaVersion = 8),
                persona = personaJson(7, PROMPT, PROMPT_DIGEST),
            ),
            "persona digest mismatch" to materialJsonMap(
                binding = bindingJsonMap(personaDigest = PROMPT_V8_DIGEST),
                persona = personaJson(7, PROMPT, PROMPT_DIGEST),
            ),
            "model scope unrestricted" to materialJsonMap(
                binding = bindingJsonMap().also { it["modelScope"] = scopeWith(restricted = false) },
                time = timeJsonMap(),
                persona = personaJson(),
            ),
            "blank sessionId" to materialJsonMap(
                binding = bindingJsonMap().also { it["sessionId"] = " " },
                time = timeJsonMap(),
                persona = personaJson(),
            ),
            "blank provider element" to materialJsonMap(
                binding = bindingJsonMap().also {
                    it["modelScope"] = linkedMapOf("providers" to listOf(" "), "models" to emptyList<String>(), "restricted" to true)
                },
                time = timeJsonMap(),
                persona = personaJson(),
            ),
            "blank model element" to materialJsonMap(
                binding = bindingJsonMap().also {
                    it["modelScope"] = linkedMapOf("providers" to emptyList<String>(), "models" to listOf(""), "restricted" to true)
                },
                time = timeJsonMap(),
                persona = personaJson(),
            ),
            "memory none with revision" to materialJsonMap(
                memorySource = linkedMapOf("kind" to "none", "revision" to 1),
            ),
            "memory recall negative revision" to materialJsonMap(
                memorySource = linkedMapOf("kind" to "ownerRecallAuthorized", "revision" to -1),
            ),
            "negative authGeneration" to materialJsonMap(binding = bindingJsonMap(authGeneration = -1)),
            "negative runtimeGeneration" to materialJsonMap(binding = bindingJsonMap(runtimeGeneration = -1)),
            "blank aiProfileId" to materialJsonMap(
                binding = bindingJsonMap(aiProfileId = " "),
                time = timeJsonMap(),
                persona = personaJson(),
            ),
            "blank aiAccountId" to materialJsonMap(
                binding = bindingJsonMap(aiAccountId = ""),
                time = timeJsonMap(),
                persona = personaJson(),
            ),
            "blank aiDisplayName" to materialJsonMap(
                binding = bindingJsonMap().also { it["aiDisplayName"] = " " },
                time = timeJsonMap(),
                persona = personaJson(),
            ),
            "blank bindingDigest" to materialJsonMap(binding = bindingJsonMap(bindingDigest = "")),
            "non-hex bindingDigest" to materialJsonMap(binding = bindingJsonMap(bindingDigest = "not-a-digest")),
            "uppercase bindingDigest" to materialJsonMap(binding = bindingJsonMap(bindingDigest = "A".repeat(64))),
            "non-hex binding personaDigest" to materialJsonMap(
                binding = bindingJsonMap(personaDigest = "persona-digest"),
                persona = personaJson(7, PROMPT, "persona-digest"),
            ),
            "blank binding personaDigest" to materialJsonMap(
                binding = bindingJsonMap(personaDigest = ""),
                persona = personaJson(7, PROMPT, ""),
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
        assertNull(rig.driver.appliedAgentGeneration)
    }

    // ------------------------------------------------------------------ success + driver

    @Test
    fun bindSucceedsForActiveAndPendingStateAndReturnsStrictReceipt() {
        val rig = runningRig(acceptBindings = true)
        val statusesBefore = rig.statuses.size

        val activeMap = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))
        val active = bind(rig, activeMap)
        assertTrue(active.accepted)
        assertNull(active.reason)
        assertEquals(OWNER, active.account)
        assertEquals(1, active.generation)
        assertEquals(materialDigest(activeMap), active.bindingDigest)
        assertEquals(
            linkedMapOf(
                "accepted" to true,
                "account" to OWNER,
                "generation" to 1,
                "bindingDigest" to materialDigest(activeMap),
            ),
            active.toMap(),
        )

        val pendingMap = materialJsonMap(
            binding = bindingJsonMap(
                aiProfileId = PROFILE_B,
                aiAccountId = AI_ACCOUNT_B,
                authGeneration = 2,
                state = "pending",
            ),
        )
        val pending = bind(rig, pendingMap)
        assertTrue(pending.accepted)
        assertNull(pending.reason)
        assertEquals(1, pending.generation)
        assertEquals(materialDigest(pendingMap), pending.bindingDigest)

        assertEquals(2, rig.driver.agentBindingCalls.size)
        assertEquals(PROMPT, rig.driver.agentBindingCalls[0].persona.prompt)
        assertEquals(OfficialAgentBindingState.PENDING, rig.driver.agentBindingCalls[1].binding.state)
        // The driver's final state is the latest accepted binding.
        assertEquals(2, rig.driver.appliedAgentGeneration)
        assertEquals(materialDigest(pendingMap), rig.driver.appliedAgentDigest)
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
        // new default methods: bind fails honestly; the default revoke is a
        // successful no-op because the default driver holds no material.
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

        var revoked: OfficialAgentBindingReceipt? = null
        rig.coordinator.revokeAgentBinding(OWNER, null) { revoked = it }
        val revokedReceipt = requireNotNull(revoked)
        assertTrue(revokedReceipt.accepted)
        assertNull(revokedReceipt.reason)
        assertNull(revokedReceipt.bindingDigest)
    }

    @Test
    fun driverRejectionsAndThrowingDriversSettleSafely() {
        val rig = runningRig(acceptBindings = true)
        val m = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))

        // Driver-side stale rejection (a driver may keep its own generation
        // fence) is propagated and does not poison the generation.
        rig.driver.agentBindingHandler = {
            OfficialAgentBindingOutcome(accepted = false, reason = OfficialAgentBindingReason.STALE_GENERATION)
        }
        val stale = bind(rig, m)
        assertFalse(stale.accepted)
        assertEquals("stale_generation", stale.reason)
        assertNull(stale.bindingDigest)
        assertEquals(1, rig.driver.agentBindingCalls.size)
        assertNull(rig.driver.appliedAgentGeneration)

        // An unknown/free-form driver reason is normalized: no text leaks.
        rig.driver.agentBindingHandler = {
            OfficialAgentBindingOutcome(accepted = false, reason = "free-form /data/user/0/x token=abc")
        }
        val unknown = bind(rig, m)
        assertFalse(unknown.accepted)
        assertEquals("runtime_unavailable", unknown.reason)
        assertFalse(unknown.toMap().values.any { it.toString().contains("token=") })
        assertFalse(unknown.toMap().values.any { it.toString().contains("/data/") })

        // A known driver rejection passes through unchanged.
        rig.driver.agentBindingHandler = {
            OfficialAgentBindingOutcome(accepted = false, reason = OfficialAgentBindingReason.INVALID_MATERIAL)
        }
        val invalid = bind(rig, m)
        assertEquals("invalid_material", invalid.reason)

        // A throwing driver is swallowed: runtime_unavailable, no pending leak.
        rig.driver.agentBindingHandler = {
            throw IllegalStateException("driver exploded: $PROMPT /data/user/0/secret token=abc")
        }
        val thrown = bind(rig, m)
        assertFalse(thrown.accepted)
        assertEquals("runtime_unavailable", thrown.reason)
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
        assertFalse(thrown.toMap().values.any { it.toString().contains("driver exploded") })
        assertFalse(thrown.toMap().values.any { it.toString().contains("sample persona") })
        assertEquals(0, rig.driver.pendingAgentBindingCount())
        assertNull(rig.driver.appliedAgentGeneration)

        // The failed generation was not consumed: the same material can bind.
        rig.driver.agentBindingHandler = { material ->
            OfficialAgentBindingOutcome(accepted = true, bindingDigest = material.binding.bindingDigest)
        }
        val retried = bind(rig, m)
        assertTrue(retried.accepted)
        assertEquals(materialDigest(m), retried.bindingDigest)
        assertEquals(1, rig.driver.appliedAgentGeneration)
    }

    // ------------------------------------------------------------------ generation fence

    @Test
    fun idempotentRebindAndStaleGenerationFence() {
        val rig = runningRig(acceptBindings = true)

        fun a(gen: Int) = materialJsonMap(binding = bindingJsonMap(authGeneration = gen))
        fun b(gen: Int) = materialJsonMap(
            binding = bindingJsonMap(
                aiProfileId = PROFILE_B,
                aiAccountId = AI_ACCOUNT_B,
                authGeneration = gen,
            ),
        )
        // Same AI and generation as an active binding, but a changed persona:
        // the authorization identity changed without minting a new generation.
        fun aPersonaChanged(gen: Int) = materialJsonMap(
            binding = bindingJsonMap(
                authGeneration = gen,
                personaVersion = 8,
                personaDigest = PROMPT_V8_DIGEST,
            ),
        )

        // A=1 accepted; repeating the same binding is idempotent.
        assertTrue(bind(rig, a(1)).accepted)
        val repeatA = bind(rig, a(1))
        assertTrue(repeatA.accepted)
        assertEquals(materialDigest(a(1)), repeatA.bindingDigest)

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
        assertTrue(bind(rig, a(3)).accepted)
        assertTrue(bind(rig, b(2)).accepted)

        // Old/spent generations are rejected for every AI.
        assertEquals("stale_generation", bind(rig, a(1)).reason)
        assertTrue(bind(rig, a(3)).accepted) // current A binding is still idempotent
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
                ),
            ),
        )
        assertFalse(c1.accepted)
        assertEquals("stale_generation", c1.reason)

        // A=4 supersedes A=3; A=3 can no longer be replayed, A=4 is idempotent.
        assertTrue(bind(rig, a(4)).accepted)
        assertEquals("stale_generation", bind(rig, a(3)).reason)
        assertTrue(bind(rig, a(4)).accepted)

        // B's old generation still works until its own generation changes.
        assertTrue(bind(rig, b(2)).accepted)
        assertTrue(bind(rig, b(5)).accepted)
        assertEquals("stale_generation", bind(rig, b(2)).reason)
        // New AI after the high-water mark is fine.
        val cFresh = bind(
            rig,
            materialJsonMap(
                binding = bindingJsonMap(
                    aiProfileId = "profile-c",
                    aiAccountId = "ai-c",
                    authGeneration = 6,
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
            runtimeGeneration: Int = 1,
            sessionId: String? = null,
            aiAccountId: String = AI_ACCOUNT_A,
            aiDisplayName: String = "小鲸",
        ): MutableMap<String, Any?> = materialJsonMap(
            binding = bindingJsonMap(
                aiAccountId = aiAccountId,
                aiDisplayName = aiDisplayName,
                authGeneration = gen,
                runtimeGeneration = runtimeGeneration,
                sessionId = sessionId,
            ),
        )

        // A=1 first delivered for runtime generation 1, no session id.
        val firstMap = a(1, runtimeGeneration = 1)
        val first = bind(rig, firstMap)
        assertTrue(first.accepted)
        assertEquals(materialDigest(firstMap), first.bindingDigest)
        assertEquals(1, first.generation)

        // Runtime restart / reconnect: the local ledger keeps authGeneration 1
        // (evidence unchanged), while the binding context moves to runtime
        // generation 2. Core's canonical digest changes; the same active AI +
        // same persona is accepted as a runtime-context refresh and re-delivered.
        val callsBefore = rig.driver.agentBindingCalls.size
        val refreshedRuntimeMap = a(1, runtimeGeneration = 2)
        val refreshedRuntime = bind(rig, refreshedRuntimeMap)
        assertTrue(refreshedRuntime.accepted)
        assertEquals(materialDigest(refreshedRuntimeMap), refreshedRuntime.bindingDigest)
        assertTrue(materialDigest(refreshedRuntimeMap) != materialDigest(firstMap))
        assertEquals(1, refreshedRuntime.generation)
        assertEquals(callsBefore + 1, rig.driver.agentBindingCalls.size)
        assertEquals(2, rig.driver.agentBindingCalls.last().binding.runtimeGeneration)
        assertEquals(materialDigest(refreshedRuntimeMap), rig.driver.appliedAgentDigest)

        // Same authGeneration with a session id appearing (null -> real) and a
        // changed display name: still the same authorization identity.
        val refreshedSessionMap = a(
            1,
            runtimeGeneration = 2,
            sessionId = "sess-1",
            aiDisplayName = "小鲸·新名",
        )
        val refreshedSession = bind(rig, refreshedSessionMap)
        assertTrue(refreshedSession.accepted)
        assertEquals(materialDigest(refreshedSessionMap), refreshedSession.bindingDigest)
        assertEquals("sess-1", rig.driver.agentBindingCalls.last().binding.sessionId)

        // Within the same generation a changed persona is never accepted, even
        // though persona/binding/time are internally consistent (canonical digests
        // and prompt hash all verify).
        val personaChangeMap = materialJsonMap(
            binding = bindingJsonMap(
                authGeneration = 1,
                runtimeGeneration = 2,
                personaVersion = 8,
                personaDigest = PROMPT_V8_DIGEST,
            ),
        )
        val personaChange = bind(rig, personaChangeMap)
        assertFalse(personaChange.accepted)
        assertEquals("stale_generation", personaChange.reason)
        assertNull(personaChange.bindingDigest)

        // A changed identity at the same generation (different AI account id
        // with the same local profile id) is not the same active binding and is
        // not a globally fresh generation -> stale.
        val identityChange = bind(rig, a(1, runtimeGeneration = 2, aiAccountId = "ai-other"))
        assertFalse(identityChange.accepted)
        assertEquals("stale_generation", identityChange.reason)

        // A genuinely newer generation is still accepted and the old one is fenced.
        val nextMap = a(2, runtimeGeneration = 2, sessionId = "sess-1")
        val next = bind(rig, nextMap)
        assertTrue(next.accepted)
        assertEquals(materialDigest(nextMap), next.bindingDigest)
        val stale = bind(rig, a(1, runtimeGeneration = 2, sessionId = "sess-1"))
        assertFalse(stale.accepted)
        assertEquals("stale_generation", stale.reason)

        // Revoking a context-refreshed binding still fences its generation.
        assertTrue(revoke(rig, OWNER, null).accepted)
        assertNull(rig.driver.appliedAgentGeneration)
        assertEquals(
            "stale_generation",
            bind(rig, a(2, runtimeGeneration = 2, sessionId = "sess-1")).reason,
        )
        assertTrue(bind(rig, a(3, runtimeGeneration = 2)).accepted)
    }

    @Test
    fun stopThenReEnableReDeliversSameAuthGenerationWithNewRuntimeGeneration() {
        val rig = runningRig(acceptBindings = true)

        fun a(gen: Int, runtimeGeneration: Int, sessionId: String? = null) =
            materialJsonMap(
                binding = bindingJsonMap(
                    authGeneration = gen,
                    runtimeGeneration = runtimeGeneration,
                    sessionId = sessionId,
                ),
            )

        // First run: runtime generation 1, binding context runtimeGeneration 1.
        val firstMap = a(1, runtimeGeneration = 1)
        val first = bind(rig, firstMap)
        assertTrue(first.accepted)
        assertEquals(1, first.generation)
        assertEquals(materialDigest(firstMap), first.bindingDigest)
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // Close the official runtime and enable it again: new run generation,
        // same local authGeneration (the local binding evidence did not change).
        rig.coordinator.setEnabled(false, OWNER) { }
        rig.scheduler.advanceBy(500L)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        val newRun = startAgain(rig, OWNER)
        assertTrue(newRun > 1)

        // Re-delivery for the same authGeneration with the new runtime context
        // is accepted as a refresh, not rejected as stale_generation.
        val redeliveredMap = a(1, runtimeGeneration = newRun, sessionId = "sess-1")
        val redelivered = bind(rig, redeliveredMap)
        assertTrue(redelivered.accepted)
        assertEquals(materialDigest(redeliveredMap), redelivered.bindingDigest)
        assertEquals(newRun, redelivered.generation)
        assertEquals(newRun, rig.driver.agentBindingCalls.last().binding.runtimeGeneration)
        assertEquals("sess-1", rig.driver.agentBindingCalls.last().binding.sessionId)
        assertEquals(materialDigest(redeliveredMap), rig.driver.appliedAgentDigest)

        // A persona change without a new authGeneration is still rejected on
        // the restarted runtime; a genuinely newer generation is accepted.
        val personaReplay = bind(
            rig,
            materialJsonMap(
                binding = bindingJsonMap(
                    authGeneration = 1,
                    runtimeGeneration = newRun,
                    personaVersion = 8,
                    personaDigest = PROMPT_V8_DIGEST,
                ),
            ),
        )
        assertFalse(personaReplay.accepted)
        assertEquals("stale_generation", personaReplay.reason)
        val newerMap = a(2, runtimeGeneration = newRun, sessionId = "sess-1")
        val newer = bind(rig, newerMap)
        assertTrue(newer.accepted)
        assertEquals(newRun, newer.generation)
        assertEquals(materialDigest(newerMap), newer.bindingDigest)
    }

    @Test
    fun replacementProfileIdForSameAiAccountSupersedesTheOldBinding() {
        val rig = runningRig(acceptBindings = true)
        val oldMap = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))
        assertTrue(bind(rig, oldMap).accepted)

        // Local profile id becomes the host profile id for the same AI account.
        val newMap = materialJsonMap(
            binding = bindingJsonMap(
                aiProfileId = "host-profile-a",
                authGeneration = 2,
            ),
        )
        val newProfile = bind(rig, newMap)
        assertTrue(newProfile.accepted)
        assertEquals(materialDigest(newMap), newProfile.bindingDigest)
        // The old binding is superseded: replaying it is stale, even though the
        // account/AI is the same.
        val replay = bind(rig, oldMap)
        assertFalse(replay.accepted)
        assertEquals("stale_generation", replay.reason)
    }

    // ------------------------------------------------------------------ revoked / removed

    @Test
    fun revokeAgentBindingRevokesOneAiOrAllAndIsIdempotent() {
        val rig = runningRig(acceptBindings = true)

        fun a(gen: Int) = materialJsonMap(binding = bindingJsonMap(authGeneration = gen))
        fun b(gen: Int) = materialJsonMap(
            binding = bindingJsonMap(
                aiProfileId = PROFILE_B,
                aiAccountId = AI_ACCOUNT_B,
                authGeneration = gen,
            ),
        )

        assertTrue(bind(rig, a(1)).accepted)
        assertTrue(bind(rig, b(2)).accepted)
        assertEquals(2, rig.driver.appliedAgentGeneration)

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
        // The driver still holds B (A was never the applied material).
        assertEquals(2, rig.driver.appliedAgentGeneration)

        // A=1 can never be rebound; B=2 is unaffected (same-generation repeat).
        assertEquals("stale_generation", bind(rig, a(1)).reason)
        assertTrue(bind(rig, b(2)).accepted)

        // Revoking by the stable aiAccountId also matches the AI and clears it.
        val revokeB = revoke(rig, OWNER, AI_ACCOUNT_B)
        assertTrue(revokeB.accepted)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to AI_ACCOUNT_B))
        assertNull(rig.driver.appliedAgentGeneration)
        assertEquals("stale_generation", bind(rig, b(2)).reason)

        // Revoking an unknown AI (or repeating a revoke) is accepted and idempotent.
        assertTrue(revoke(rig, OWNER, "no-such-ai").accepted)
        assertTrue(revoke(rig, OWNER, AI_ACCOUNT_B).accepted)

        // New generations can rebind after an explicit revoke.
        assertTrue(bind(rig, a(3)).accepted)
        assertTrue(bind(rig, b(4)).accepted)
        assertEquals(4, rig.driver.appliedAgentGeneration)

        // Revoke-all (aiId == null) clears every binding of the account.
        val revokeAll = revoke(rig, OWNER, null)
        assertTrue(revokeAll.accepted)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to null))
        assertNull(rig.driver.appliedAgentGeneration)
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
    fun revokeFailureIsHonestAndRetrySucceeds() {
        val rig = runningRig(acceptBindings = true)
        val m = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))
        val applied = bind(rig, m)
        assertTrue(applied.accepted)
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // Driver cannot clear what it holds: the ledger is still cleared and
        // fenced, but the receipt must be a failure so callers retry.
        rig.driver.revokeAgentBindingError = IllegalStateException("driver cannot clear /data/secret token=abc")
        val failed = revoke(rig, OWNER, null)
        assertFalse(failed.accepted)
        assertEquals("runtime_unavailable", failed.reason)
        assertNull(failed.bindingDigest)
        assertEquals(OWNER, failed.account)
        assertEquals(
            linkedMapOf(
                "accepted" to false,
                "account" to OWNER,
                "generation" to 1,
                "reason" to "runtime_unavailable",
            ),
            failed.toMap(),
        )
        assertEquals(listOf(OWNER to null), rig.driver.agentRevokeCalls)
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
        assertFalse(failed.toMap().values.any { it.toString().contains("driver cannot clear") })
        assertFalse(failed.toMap().values.any { it.toString().contains("token=") })
        // The revoked generation is fenced regardless of the driver failure...
        assertEquals("stale_generation", bind(rig, m).reason)
        // ...and the driver still holds the material: the failure was not hidden.
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // Retrying after the driver recovers clears it and reports success.
        rig.driver.revokeAgentBindingError = null
        val retried = revoke(rig, OWNER, null)
        assertTrue(retried.accepted)
        assertNull(retried.reason)
        assertNull(rig.driver.appliedAgentGeneration)
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())

        val freshMap = materialJsonMap(binding = bindingJsonMap(authGeneration = 2))
        val fresh = bind(rig, freshMap)
        assertTrue(fresh.accepted)
        assertEquals(materialDigest(freshMap), fresh.bindingDigest)
        assertEquals(2, rig.driver.appliedAgentGeneration)
    }

    @Test
    fun revokeDoesNotRequireRunningEngineAndDefaultNoopSucceeds() {
        val rig = CoordinatorRig()
        rig.start()
        rig.driver.revokeAgentBindingError = IllegalStateException("secret /data/user/0/x token=abc")

        // OFF: the ledger/fence is cleared, the driver failure is reported as a
        // failure (not accepted), and the exception text never leaks.
        val failed = revoke(rig, "p1", null)
        assertFalse(failed.accepted)
        assertEquals("runtime_unavailable", failed.reason)
        assertEquals("p1", failed.account)
        assertNull(failed.bindingDigest)
        assertEquals(listOf("p1" to null), rig.driver.agentRevokeCalls)
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
        assertFalse(failed.toMap().values.any { it.toString().contains("secret") })
        assertFalse(failed.toMap().values.any { it.toString().contains("token=") })

        // Retry succeeds once the driver recovers; the count is retained.
        rig.driver.revokeAgentBindingError = null
        val ok = revoke(rig, "p1", null)
        assertTrue(ok.accepted)
        assertNull(ok.reason)
        assertEquals(2, rig.driver.agentRevokeCalls.size)
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())

        // The default Unavailable driver holds no material: its no-op counts as
        // success (both directly and through the coordinator).
        val unavailable = UnavailableOfficialRuntimeDriver()
        unavailable.revokeAgentBinding(OWNER, null)
        val defaultRig = DefaultDriverRig()
        defaultRig.coordinator.start()
        var defaultRevoke: OfficialAgentBindingReceipt? = null
        defaultRig.coordinator.revokeAgentBinding("p1", null) { defaultRevoke = it }
        val defaultReceipt = requireNotNull(defaultRevoke)
        assertTrue(defaultReceipt.accepted)
        assertNull(defaultReceipt.reason)
    }

    @Test
    fun revokeAccountCascadesToAgentBindingsAndRejectsOldGenerations() {
        val rig = runningRig(acceptBindings = true)

        fun a(gen: Int, runtimeGeneration: Int = 1) = materialJsonMap(
            binding = bindingJsonMap(authGeneration = gen, runtimeGeneration = runtimeGeneration),
        )
        fun b(gen: Int) = materialJsonMap(
            binding = bindingJsonMap(
                aiProfileId = PROFILE_B,
                aiAccountId = AI_ACCOUNT_B,
                authGeneration = gen,
            ),
        )

        assertTrue(bind(rig, a(1)).accepted)
        assertTrue(bind(rig, b(2)).accepted)
        assertEquals(2, rig.driver.appliedAgentGeneration)

        // A throwing driver revoke must not stop the cascade or the G1 stop
        // flow; it is counted and observable, and the driver keeps its material
        // until a later successful revoke/bind overwrites it.
        rig.driver.revokeAgentBindingError = IllegalStateException("driver failed: $PROMPT /data/x")
        var stopped: ServiceReceipt? = null
        rig.coordinator.revokeAccount(OWNER) { stopped = it }
        rig.scheduler.advanceBy(500L)
        assertEquals(ServiceReceipt(1, false), stopped)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to null))
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
        assertEquals(2, rig.driver.appliedAgentGeneration)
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
        val freshMap = a(3, runtimeGeneration = runtimeGen)
        val fresh = bind(rig, freshMap)
        assertTrue(fresh.accepted)
        assertEquals(runtimeGen, fresh.generation)
        assertEquals(materialDigest(freshMap), fresh.bindingDigest)
        assertEquals(3, rig.driver.appliedAgentGeneration)
    }

    @Test
    fun revokeAccountCascadeRunsEvenWhenAccountDoesNotOwnRuntime() {
        val rig = runningRig(acceptBindings = true)
        val m = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))
        assertTrue(bind(rig, m).accepted)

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
        val again = bind(rig, m)
        assertTrue(again.accepted)
        assertEquals(materialDigest(m), again.bindingDigest)
        assertEquals(1, rig.driver.appliedAgentGeneration)
    }

    @Test
    fun accountSwitchRetiresPreviousAccountBindings() {
        val rig = runningRig(acceptBindings = true)
        val p1Map = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))
        assertTrue(bind(rig, p1Map).accepted)
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // Switching to another account clears the old account's binding and driver material.
        val switchedGen = switchAccount(rig, "p2")
        assertEquals(2, switchedGen)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to null))
        assertNull(rig.driver.appliedAgentGeneration)
        assertEquals("p2", rig.coordinator.status().account)

        // Old account material is rejected while another account runs.
        val oldAccount = bind(rig, materialJsonMap(account = OWNER, binding = bindingJsonMap(authGeneration = 1)))
        assertFalse(oldAccount.accepted)
        assertEquals("account_mismatch", oldAccount.reason)

        // New account binding uses a fresh generation and the new run generation.
        val p2Map = materialJsonMap(
            account = "p2",
            binding = bindingJsonMap(account = "p2", authGeneration = 3, runtimeGeneration = 2),
        )
        val p2Binding = bind(rig, p2Map)
        assertTrue(p2Binding.accepted)
        assertEquals(2, p2Binding.generation)
        assertEquals(materialDigest(p2Map), p2Binding.bindingDigest)
        assertEquals(3, rig.driver.appliedAgentGeneration)

        // Switching back to the first account retires p2's binding and fences the old p1 generation.
        val backGen = switchAccount(rig, OWNER)
        assertEquals(3, backGen)
        assertTrue(rig.driver.agentRevokeCalls.contains("p2" to null))
        assertNull(rig.driver.appliedAgentGeneration)
        val oldP1 = bind(rig, materialJsonMap(binding = bindingJsonMap(authGeneration = 1, runtimeGeneration = 1)))
        assertFalse(oldP1.accepted)
        assertEquals("stale_generation", oldP1.reason)
        val newP1Map = materialJsonMap(binding = bindingJsonMap(authGeneration = 4, runtimeGeneration = 3))
        val newP1 = bind(rig, newP1Map)
        assertTrue(newP1.accepted)
        assertEquals(3, newP1.generation)
        assertEquals(materialDigest(newP1Map), newP1.bindingDigest)
    }

    // ------------------------------------------------------------------ in-flight serialization

    @Test
    fun inFlightBindingCancelledByRevokeWaitsForDriverCleanup() {
        val rig = runningRig(acceptBindings = true)
        rig.driver.deferAgentBinding = true
        val m1 = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))
        var late: OfficialAgentBindingReceipt? = null
        rig.coordinator.bindAgentMaterial(decodeMaterial(m1)) { late = it }
        assertNull(late)
        assertEquals(1, rig.driver.pendingAgentBindingCount())
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // Revoke while the delivery is in flight: the ledger is fenced at once,
        // but the revoke receipt waits for the in-flight bind + driver cleanup.
        var revoked: OfficialAgentBindingReceipt? = null
        rig.coordinator.revokeAgentBinding(OWNER, null) { revoked = it }
        assertNull(revoked)
        assertTrue(rig.driver.agentRevokeCalls.isEmpty())
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // The late driver acceptance must not resurrect the binding; the lane
        // then calls the driver revoke and settles the revoke receipt.
        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val lateReceipt = requireNotNull(late)
        assertFalse(lateReceipt.accepted)
        assertEquals("stale_generation", lateReceipt.reason)
        assertNull(lateReceipt.bindingDigest)
        val revokedReceipt = requireNotNull(revoked)
        assertTrue(revokedReceipt.accepted)
        assertNull(revokedReceipt.reason)
        assertEquals(listOf(OWNER to null), rig.driver.agentRevokeCalls)
        assertNull(rig.driver.appliedAgentGeneration)

        // The revoked generation is fenced; a fresh generation lands on the driver.
        rig.driver.deferAgentBinding = false
        assertEquals("stale_generation", bind(rig, m1).reason)
        val freshMap = materialJsonMap(binding = bindingJsonMap(authGeneration = 2))
        val fresh = bind(rig, freshMap)
        assertTrue(fresh.accepted)
        assertEquals(materialDigest(freshMap), fresh.bindingDigest)
        assertEquals(2, rig.driver.appliedAgentGeneration)
    }

    @Test
    fun inFlightSupersededByNewerGenerationLeavesDriverOnNewest() {
        val rig = runningRig(acceptBindings = true)
        rig.driver.deferAgentBinding = true
        val m1 = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))
        val m2 = materialJsonMap(binding = bindingJsonMap(authGeneration = 2))
        var r1: OfficialAgentBindingReceipt? = null
        var r2: OfficialAgentBindingReceipt? = null

        // gen1 is deferred in flight (the fake driver applies it now, reports later).
        rig.coordinator.bindAgentMaterial(decodeMaterial(m1)) { r1 = it }
        assertNull(r1)
        assertEquals(1, rig.driver.agentBindingCalls.size)
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // gen2 arrives while gen1 is in flight: it is QUEUED, not sent to the driver.
        rig.coordinator.bindAgentMaterial(decodeMaterial(m2)) { r2 = it }
        assertNull(r2)
        assertEquals(1, rig.driver.agentBindingCalls.size)
        assertEquals(1, rig.driver.pendingAgentBindingCount())
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // gen1 completes accepted: the coordinator first clears the driver (so
        // the superseded material cannot linger), then delivers gen2.
        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val r1Receipt = requireNotNull(r1)
        assertFalse(r1Receipt.accepted)
        assertEquals("stale_generation", r1Receipt.reason)
        assertNull(r1Receipt.bindingDigest)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to PROFILE_A))
        assertNull(r2) // gen2 is now in flight (deferred)
        assertEquals(2, rig.driver.agentBindingCalls.size)
        assertEquals(2, rig.driver.appliedAgentGeneration)
        assertEquals(materialDigest(m1), rig.driver.agentBindingCalls[0].binding.bindingDigest)
        assertEquals(materialDigest(m2), rig.driver.agentBindingCalls[1].binding.bindingDigest)
        assertEquals(1, rig.driver.pendingAgentBindingCount())

        // gen2 settles: accepted, digest echoed, driver holds gen2.
        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val r2Receipt = requireNotNull(r2)
        assertTrue(r2Receipt.accepted)
        assertEquals(materialDigest(m2), r2Receipt.bindingDigest)
        assertEquals(2, rig.driver.appliedAgentGeneration)
        assertEquals(materialDigest(m2), rig.driver.appliedAgentDigest)

        // Ledger: gen2 active, gen1 fenced.
        assertEquals("stale_generation", bind(rig, m1).reason)

        // Revoke leaves the driver cleared (final state = revoked).
        rig.driver.deferAgentBinding = false
        val revoked = revoke(rig, OWNER, null)
        assertTrue(revoked.accepted)
        assertNull(rig.driver.appliedAgentGeneration)
    }

    @Test
    fun inFlightBindingRejectedWhenRuntimeStopsOrRestarts() {
        val rig = runningRig(acceptBindings = true)
        rig.driver.deferAgentBinding = true
        val m1 = materialJsonMap(binding = bindingJsonMap(authGeneration = 1, runtimeGeneration = 1))
        var first: OfficialAgentBindingReceipt? = null

        // (a) Runtime stops while the driver is settling: the late verdict is
        // rejected as engine_not_running and the material applied for the dead
        // run is cleared from the driver.
        rig.coordinator.bindAgentMaterial(decodeMaterial(m1)) { first = it }
        assertEquals(1, rig.driver.appliedAgentGeneration)
        rig.coordinator.setEnabled(false, OWNER) { }
        rig.scheduler.advanceBy(500L)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val stopped = requireNotNull(first)
        assertFalse(stopped.accepted)
        assertEquals("engine_not_running", stopped.reason)
        assertNull(stopped.bindingDigest)
        assertNull(rig.driver.appliedAgentGeneration)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to PROFILE_A))

        // (b) Runtime restarts while a delivery for the old run is in flight:
        // the late acceptance is fenced as stale_generation and cleared, while
        // the same authGeneration can be delivered to the new runtime afterwards.
        rig.driver.deferAgentBinding = false
        rig.driver.agentBindingHandler = { OfficialAgentBindingOutcome(accepted = true) }
        val run2 = startAgain(rig, OWNER)
        assertTrue(run2 > 1)

        rig.driver.deferAgentBinding = true
        val m2 = materialJsonMap(binding = bindingJsonMap(authGeneration = 2, runtimeGeneration = run2))
        var second: OfficialAgentBindingReceipt? = null
        rig.coordinator.bindAgentMaterial(decodeMaterial(m2)) { second = it }
        assertNull(second)
        assertEquals(2, rig.driver.appliedAgentGeneration)

        rig.coordinator.setEnabled(false, OWNER) { }
        rig.scheduler.advanceBy(500L)
        val run3 = startAgain(rig, OWNER)
        assertTrue(run3 > run2)
        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val restarted = requireNotNull(second)
        assertFalse(restarted.accepted)
        assertEquals("stale_generation", restarted.reason)
        assertNull(restarted.bindingDigest)
        assertNull(rig.driver.appliedAgentGeneration)

        rig.driver.deferAgentBinding = false
        val m2b = materialJsonMap(binding = bindingJsonMap(authGeneration = 2, runtimeGeneration = run3))
        val retried = bind(rig, m2b)
        assertTrue(retried.accepted)
        assertEquals(materialDigest(m2b), retried.bindingDigest)
        assertEquals(run3, retried.generation)
        assertEquals(2, rig.driver.appliedAgentGeneration)
    }

    @Test
    fun inFlightRevokeWithThrowingDriverIsHonest() {
        val rig = runningRig(acceptBindings = true)
        rig.driver.deferAgentBinding = true
        val m1 = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))
        var late: OfficialAgentBindingReceipt? = null
        rig.coordinator.bindAgentMaterial(decodeMaterial(m1)) { late = it }
        var revoked: OfficialAgentBindingReceipt? = null
        rig.coordinator.revokeAgentBinding(OWNER, null) { revoked = it }
        assertNull(revoked)
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // The in-flight bind completes, then the serialized driver revoke throws.
        rig.driver.revokeAgentBindingError = IllegalStateException("cannot clear")
        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val lateReceipt = requireNotNull(late)
        assertFalse(lateReceipt.accepted)
        assertEquals("stale_generation", lateReceipt.reason)
        val failed = requireNotNull(revoked)
        assertFalse(failed.accepted)
        assertEquals("runtime_unavailable", failed.reason)
        assertNull(failed.bindingDigest)
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to null))
        // The driver still holds the revoked material: the failure is reported honestly.
        assertEquals(1, rig.driver.appliedAgentGeneration)

        // Retrying once the driver recovers clears it and succeeds.
        rig.driver.revokeAgentBindingError = null
        val retried = revoke(rig, OWNER, null)
        assertTrue(retried.accepted)
        assertNull(rig.driver.appliedAgentGeneration)
        assertEquals(1, rig.coordinator.agentBindingDriverFailureCount())
    }

    @Test
    fun revokeAccountDuringInFlightBindClearsDriverAfterwards() {
        val rig = runningRig(acceptBindings = true)
        rig.driver.deferAgentBinding = true
        val m1 = materialJsonMap(binding = bindingJsonMap(authGeneration = 1))
        var late: OfficialAgentBindingReceipt? = null
        rig.coordinator.bindAgentMaterial(decodeMaterial(m1)) { late = it }
        assertEquals(1, rig.driver.appliedAgentGeneration)

        var stopped: ServiceReceipt? = null
        rig.coordinator.revokeAccount(OWNER) { stopped = it }
        rig.scheduler.advanceBy(500L)
        assertEquals(ServiceReceipt(1, false), stopped)
        assertEquals(OfficialPhase.OFF, rig.coordinator.status().phase)
        // The driver revoke is serialized behind the in-flight bind.
        assertTrue(rig.driver.agentRevokeCalls.isEmpty())
        assertEquals(1, rig.driver.appliedAgentGeneration)

        rig.driver.completeAgentBinding(OfficialAgentBindingOutcome(accepted = true))
        val lateReceipt = requireNotNull(late)
        assertFalse(lateReceipt.accepted)
        assertEquals("stale_generation", lateReceipt.reason)
        assertTrue(rig.driver.agentRevokeCalls.contains(OWNER to null))
        assertNull(rig.driver.appliedAgentGeneration)
        assertEquals(0, rig.coordinator.agentBindingDriverFailureCount())
    }

    // ------------------------------------------------------------------ security / hygiene

    @Test
    fun receiptsStatusAndErrorsNeverCarryMaterialTextOrSecrets() {
        val marker = "PERSONA-SECRET-MARKER-{{name}}"
        val markerDigest = officialAgentPromptDigest(marker)
        val material = materialJsonMap(
            binding = bindingJsonMap(authGeneration = 1, personaDigest = markerDigest),
            persona = personaJson(7, marker, markerDigest),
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
        rig.driver.agentBindingHandler = { m ->
            OfficialAgentBindingOutcome(accepted = true, bindingDigest = m.binding.bindingDigest)
        }
        val accepted = bind(rig, material)
        assertTrue(accepted.accepted)
        assertEquals(setOf("accepted", "account", "generation", "bindingDigest"), accepted.toMap().keys)
        assertEquals(materialDigest(material), accepted.bindingDigest)
        assertFalse(accepted.toMap().values.any { it.toString().contains("PERSONA-SECRET-MARKER") })

        // A revoke whose driver fails is an honest rejection and still carries no
        // material or exception text.
        rig.driver.revokeAgentBindingError = IllegalStateException("revoke failed: $marker token=abc123")
        val revoked = revoke(rig, OWNER, null)
        assertFalse(revoked.accepted)
        assertEquals("runtime_unavailable", revoked.reason)
        assertEquals(setOf("accepted", "account", "generation", "reason"), revoked.toMap().keys)
        assertFalse(revoked.toMap().values.any { it.toString().contains("PERSONA-SECRET-MARKER") })
        assertFalse(revoked.toMap().values.any { it.toString().contains("token=") })
        assertFalse(revoked.toString().contains("PERSONA-SECRET-MARKER"))

        // Binding delivery never wrote persona text into the G1 status stream.
        val statusesAfter = rig.statuses.joinToString("\n")
        assertEquals(statusesBefore, statusesAfter)
        assertFalse(statusesAfter.contains("PERSONA-SECRET-MARKER"))
    }
}

// -------------------------------------------------------------------- fixtures

private const val OWNER = "p1"
private const val PROFILE_A = "profile-a"
private const val AI_ACCOUNT_A = "ai-a"
private const val PROFILE_B = "profile-b"
private const val AI_ACCOUNT_B = "ai-b"
private const val PROMPT = "sample persona 小鲸"
private const val PROMPT_V8 = "sample persona v8 小鲸"
private val PROMPT_DIGEST: String = officialAgentPromptDigest(PROMPT)
private val PROMPT_V8_DIGEST: String = officialAgentPromptDigest(PROMPT_V8)

// Real canonical vectors computed by Dart (core AgentPresetBinding /
// RequestTimeSnapshot); see packages/jingyu_core/samples/g3a_final_request.json.
private const val SAMPLE_OWNER = "sample-owner-1"
private const val SAMPLE_PROMPT = "sample persona 小鲸"
private const val SAMPLE_PERSONA_DIGEST = "2f73d98f160e6e1807a89b25e90b8068643eaad8374b714be1795035f3dc4354"
private const val SAMPLE_BINDING_DIGEST = "53ed57599867493a67d60f55d536910e149217e3d9024872d9f040fa6c16c9e1"
private const val SAMPLE_SNAPSHOT_ID = "rt_1083d28836b01ce4d10b58d6d19091e6"

private fun defaultScope(): MutableMap<String, Any?> = linkedMapOf(
    "providers" to emptyList<String>(),
    "models" to emptyList<String>(),
    "restricted" to true,
)

private fun canonicalBindingDigestOf(
    account: String,
    aiProfileId: String,
    aiAccountId: String,
    aiDisplayName: String,
    presetId: String,
    authGeneration: Int,
    personaVersion: Int,
    personaDigest: String,
    runtimeGeneration: Int,
    sessionId: String?,
    conversationId: String?,
): String = officialAgentBindingDigest(
    OfficialAgentBinding(
        schemaVersion = 1,
        presetId = presetId,
        sessionId = sessionId,
        runtimeGeneration = runtimeGeneration,
        ownerAccountId = account,
        aiProfileId = aiProfileId,
        aiAccountId = aiAccountId,
        aiDisplayName = aiDisplayName,
        conversationId = conversationId,
        personaVersion = personaVersion,
        personaDigest = personaDigest,
        authGeneration = authGeneration,
        bindingDigest = "",
        modelScope = OfficialAgentModelScope(emptyList(), emptyList(), true),
        state = OfficialAgentBindingState.ACTIVE,
        createdAtMs = 0L,
        updatedAtMs = 0L,
        retiredReason = null,
    ),
)

/**
 * Builds a binding wire map. By default `bindingDigest` is the real canonical
 * digest for the given fields; pass [bindingDigest] explicitly to simulate a
 * stale/tampered digest.
 */
private fun bindingJsonMap(
    account: String = OWNER,
    aiProfileId: String = PROFILE_A,
    aiAccountId: String = AI_ACCOUNT_A,
    authGeneration: Int = 1,
    bindingDigest: String? = null,
    personaVersion: Int = 7,
    personaDigest: String = PROMPT_DIGEST,
    state: String = "active",
    presetId: String = "jingyu-persona",
    runtimeGeneration: Int = 1,
    sessionId: String? = null,
    conversationId: String? = null,
    aiDisplayName: String = "小鲸",
    schemaVersion: Int = 1,
): MutableMap<String, Any?> {
    val digest = bindingDigest ?: canonicalBindingDigestOf(
        account = account,
        aiProfileId = aiProfileId,
        aiAccountId = aiAccountId,
        aiDisplayName = aiDisplayName,
        presetId = presetId,
        authGeneration = authGeneration,
        personaVersion = personaVersion,
        personaDigest = personaDigest,
        runtimeGeneration = runtimeGeneration,
        sessionId = sessionId,
        conversationId = conversationId,
    )
    val map = linkedMapOf<String, Any?>(
        "schemaVersion" to schemaVersion,
        "presetId" to presetId,
        "runtimeGeneration" to runtimeGeneration,
        "ownerAccountId" to account,
        "aiProfileId" to aiProfileId,
        "aiAccountId" to aiAccountId,
        "aiDisplayName" to aiDisplayName,
        "personaVersion" to personaVersion,
        "personaDigest" to personaDigest,
        "authGeneration" to authGeneration,
        "bindingDigest" to digest,
        "modelScope" to defaultScope(),
        "state" to state,
        "createdAtMs" to 1_700_000_000_000L,
        "updatedAtMs" to 1_700_000_000_000L,
    )
    if (sessionId != null) map["sessionId"] = sessionId
    if (conversationId != null) map["conversationId"] = conversationId
    return map
}

private fun personaJson(
    version: Int = 7,
    prompt: String = PROMPT,
    digest: String? = null,
): MutableMap<String, Any?> = linkedMapOf(
    "version" to version,
    "digest" to (digest ?: officialAgentPromptDigest(prompt)),
    "prompt" to prompt,
)

/** T1 time snapshot map; defaults are the real canonical sample snapshot content. */
private fun timeJsonMap(
    scope: String = "dsh:$PROFILE_A",
    authorizationVersion: Int = 1,
    authorizationSource: String = "local_agent_binding",
    requestId: String = "sample-req-1",
    fixedAtMs: Long = 1_797_552_720_000L,
    ianaZone: String? = "Asia/Shanghai",
    utcOffsetMinutes: Int? = 480,
    localDate: String? = "2026-12-18",
    localTime: String? = "08:12",
    timeZoneEvidence: String = "explicitIana",
    historyCutoffSeq: Int? = 42,
    lastMessageAtMs: Long? = null,
    lastDeliveredAtMs: Long? = null,
    snapshotId: String? = null,
): MutableMap<String, Any?> {
    val id = snapshotId ?: officialAgentTimeSnapshotId(
        OfficialAgentTimeSnapshot(
            v = 1,
            snapshotId = "",
            scope = scope,
            requestId = requestId,
            fixedAtMs = fixedAtMs,
            ianaZone = ianaZone,
            utcOffsetMinutes = utcOffsetMinutes,
            localDate = localDate,
            localTime = localTime,
            weekday = null,
            timeZoneEvidence = timeZoneEvidence,
            historyCutoffSeq = historyCutoffSeq,
            lastMessageAtMs = lastMessageAtMs,
            lastDeliveredAtMs = lastDeliveredAtMs,
            authorizationVersion = authorizationVersion,
            authorizationSource = authorizationSource,
        ),
    )
    return linkedMapOf(
        "v" to 1,
        "snapshotId" to id,
        "scope" to scope,
        "requestId" to requestId,
        "fixedAtMs" to fixedAtMs,
        "ianaZone" to ianaZone,
        "utcOffsetMinutes" to utcOffsetMinutes,
        "localDate" to localDate,
        "localTime" to localTime,
        "timeZoneEvidence" to timeZoneEvidence,
        "historyCutoffSeq" to historyCutoffSeq,
        "lastMessageAtMs" to lastMessageAtMs,
        "lastDeliveredAtMs" to lastDeliveredAtMs,
        "authorizationVersion" to authorizationVersion,
        "authorizationSource" to authorizationSource,
    )
}

private fun materialJsonMap(
    account: String = OWNER,
    binding: Map<String, Any?> = bindingJsonMap(),
    preset: Map<String, Any?> = linkedMapOf("id" to "jingyu-persona", "interpolate" to false, "complete" to true),
    persona: Map<String, Any?>? = null,
    time: Map<String, Any?>? = null,
    memorySource: Map<String, Any?> = linkedMapOf("kind" to "none", "revision" to 0),
    schemaVersion: Any? = 1,
): MutableMap<String, Any?> {
    val profileId = binding["aiProfileId"] as? String ?: PROFILE_A
    val conversationId = binding["conversationId"] as? String
    val authGeneration = binding["authGeneration"] as? Int ?: 1
    val personaVersion = binding["personaVersion"] as? Int ?: 7
    val personaDigest = binding["personaDigest"] as? String ?: PROMPT_DIGEST
    val effectivePersona = persona ?: when (personaDigest) {
        PROMPT_DIGEST -> personaJson(personaVersion, PROMPT, PROMPT_DIGEST)
        PROMPT_V8_DIGEST -> personaJson(personaVersion, PROMPT_V8, PROMPT_V8_DIGEST)
        else -> personaJson(personaVersion, PROMPT, personaDigest)
    }
    val effectiveTime = time ?: timeJsonMap(
        scope = conversationId?.takeIf { it.isNotEmpty() } ?: "dsh:$profileId",
        authorizationVersion = authGeneration,
    )
    return linkedMapOf(
        "schemaVersion" to schemaVersion,
        "account" to account,
        "binding" to binding,
        "preset" to preset,
        "persona" to effectivePersona,
        "time" to effectiveTime,
        "memorySource" to memorySource,
    )
}

private fun materialDigest(map: Map<String, Any?>): String =
    (map["binding"] as Map<*, *>)["bindingDigest"] as String

private fun sampleBindingMap(): MutableMap<String, Any?> = bindingJsonMap(
    account = SAMPLE_OWNER,
    aiProfileId = "sample-ai-1",
    aiAccountId = "sample-ai-account-1",
    aiDisplayName = "小鲸",
    authGeneration = 2,
    personaVersion = 7,
    personaDigest = SAMPLE_PERSONA_DIGEST,
    runtimeGeneration = 3,
    sessionId = "sample-session-1",
    conversationId = "sample-conv-1",
)

private fun sampleTimeMap(): MutableMap<String, Any?> =
    timeJsonMap(scope = "sample-conv-1", authorizationVersion = 2)

private fun sampleMaterialMap(): MutableMap<String, Any?> = materialJsonMap(
    account = SAMPLE_OWNER,
    binding = sampleBindingMap(),
    persona = personaJson(7, SAMPLE_PROMPT, SAMPLE_PERSONA_DIGEST),
    time = sampleTimeMap(),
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
 * exercised end to end (`runtime_unavailable` bind; successful no-op revoke).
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
