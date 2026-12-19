# R3/T4 PR1 — media capability metering (`vision` / `tts` / `asr` / `embedding`)

## 0. 归属规则（PR 审阅必读）

* **音色工作台试听（current 与 pending 预览）**：两条路径都持有已授权 AI
  （`voice_module.dart` 的 `_authorizeWorkbenchAi` → `authorized.value`），按该
  AI 归属计量；provider/model 取实际使用的路径（current 走绑定解析后的
  provider/model；pending 走档案 provider/model + 默认厂商适配器），不按「无
  AI」处理。
* **群语音房旁听（listen）**：独立于群 AI 回复的一次 ASR 尝试，归属为房间解析
  出的群 AI（`_resolveGroupAi`，即群主名下按账号排序的第一个有效 AI）。解析不到
  AI 时走旧默认厂商路径且**不计量**，绝不伪造 AI。
* **AI 转写回退默认厂商**：AI 没有 `asr` 绑定时仍走默认厂商适配器，但计量
  owner/AI 仍是原 AI（`VoiceUsageRequest` 的 owner/AI 不随适配器改变），不会
  因为换适配器丢失归属。TTS 的默认厂商/档案路径同理。
* **个人转写 `POST /voice/transcription`**：只有已认证人类 + 音频字节，没有可信
  AI 归属；本轮**不计量**、不消耗任何 AI 预算、不伪造 AI，保留原
  `unavailable`/降级语义；owner 级主体留待后续变更。
* **手机直连/离线语音（Android BYOK、离线通话）**：不经过宿主，本轮不做端侧
  计量。**响应成功 ≠ 已扣费**：返回文本/音频可能来自缓存、免费额度或供应商
  异步结算，不能作为实际扣费证据；需要独立的可信回执/账单或设备消耗通道。
* **预算口径**：媒体按原生单位（字符/毫秒/张/token）单独计量，本轮**不并入
  共享 token 池**（无版本化换算规则）；能力 token 上限为 `0` 仍表示停用该项
  能力，正数上限本轮不对媒体做数值封顶。账号/AI/预算日/能力/用途层/执行端/
  请求 ID 仍是账本维度。

Scope of this note: the media call paths wired in PR1. The ledger schema, receipt
states and reconciliation API live in [`ledger.md`](ledger.md). Enforcement uses
the neutral port `apps/host/lib/src/storage/usage_recorder.dart`; the real
implementation is resolved by `composition/usage_recording.dart`
(`usageRecorderFor({db, clock, ownerId, ai})`).

## 1. Admission lifecycle (one provider attempt)

Every metered media attempt follows the same sequence at the **outbound
boundary** of the adapter — after local request validation, credential
resolution and URL/endpoint checks, immediately before the first byte leaves the
host:

1. `reserve(context, bounds)` in the ledger's write transaction. The frozen
   `UsageAttemptContext` carries the trusted owner/AI, capability, budget layer,
   `origin`, `executor: host`, `backend` (`cloud` / `hostLocal`), business
   `taskId`, provider attempt `requestId`, and a SHA-256 request digest
   (`digestVersion: t4-media-v1`) over canonical request content (never
   credentials, never plaintext audio/text bodies — hashes only).
2. `claimDispatch(requestId, expectedRevision)` — the single conditional
   hand-off. Only an acquired claim may start the provider request.
3. On the provider result:
   * success with measured quantities → `applyReceipt(...)` (real values only);
   * a request that **never left the host** or a refused claim →
     `confirmNoCharge(reason)`; no provider call is made;
   * any request that may have left the host and has no valid terminal usage
     evidence (timeout, transport error, 5xx/4xx, empty or malformed 200, WS
     closed, caller abort after send, missing/unprovable billed measure) →
     `markUncertain(reason)` (`pendingReview`), never a zero receipt.

The provider result is still delivered to the caller when `applyReceipt` fails;
the hold remains on the ledger for reconciliation. A budget/unknown denial is
**not** converted into a vendor failure: the adapter returns the ledger failure
(`budgetExhausted` / `unavailable` with `boundUnavailable` / `sourceUsageUnknown`)
and the caller applies its existing degradation.

A complete `usage_budget` row is required: `usageRecorderFor` returns
`NoopUsageRecorder` when the owner/AI has no complete budget configuration, so
those installations keep their previous unmetered behavior. A reserve/claim
result whose `reason` is `usageNotMeteredReason` (`notMetered`) means "not
metered": the adapter proceeds with the provider call without claiming,
applying a receipt, marking uncertain or confirming no charge. It is never
treated as an acquired reservation.

Media (and image) attempts do **not** join the shared token pool this round:
token-unit bounds are ignored for holds, and only native-unit bounds create a
limit-free `capabilityUnit` allocation. A capability token limit of `0` still
refuses (`budgetExhausted`, scope `capability`); a positive limit does not
numerically hold or cap media. An unprovable native bound (ASR
`maxQuantity: null` + `proofKind: unbounded`) is admitted without a numeric
hold because no hard limit depends on it this round; when the actual native
quantity is unknown it is recorded as unknown (NULL), never zero, and the
attempt stays `pendingReview` if a native allocation still requires it.

## 2. Units, bounds and receipts

| Capability | Bounds reserved before send | Measured receipt (actual) | Notes |
|---|---|---|---|
| `tts` | `tts_characters` — metric `characters`, unit `character`, `maxQuantity = text.runes.length`, `proofKind: text_runes`, `proofVersion: tts-text-runes-v1`. This is the final text actually sent, so it is exact, not an estimate. | `tts_characters` actual = `text.runes.length` (source `request_fact`); Doubao `text_words` (billed characters incl. spaces/punctuation) is recorded as a measured-only `tts_provider_text_words` item when reported and different from runes, and upgrades `tts_characters` source to `provider_receipt` when equal. WAV/PCM outputs add measured-only `tts_audio_ms` (unit `audio_ms`, source `provider_receipt`, confidence `derived`). | MP3/OGG_OPUS duration is unknown and omitted (never 0). Doubao `UsageResponse`/SessionFinish usage is parsed; OpenAI-compatible `/audio/speech` has no usage body. |
| `asr` | `audio_ms` — metric `audio_ms`, unit `audio_ms`, `maxQuantity =` trusted decoded duration. WAV → `proofKind: pcm_frames`, `proofVersion: asr-pcm-frames-v1`. When duration cannot be proven (raw/undecodable bytes) the bound is `maxQuantity: null`, `proofKind: unbounded`; the attempt is still admitted (no hard limit depends on it) and the measured item is recorded as unknown if no trusted duration exists. | `audio_ms` actual = decoded duration in ms (source `request_fact`, `exact`); if unprovable, `actual: null`, `status: unknown` (never zero). Doubao re-decodes 16 kHz/mono/16-bit PCM; OpenAI-compatible ASR uses the WAV duration from the gateway plan. | Byte-size guessing is forbidden. ASR provider `usage` fields are not parsed in PR1; duration is the billed measure. |
| `vision` | `images` — metric `images`, unit `image`, `maxQuantity: 1`, `proofKind: provider_cap`, `proofVersion: vision-one-image-v1`. **No token bound**: media does not join the shared token pool this round, and an output-only cap does not prove a total anyway. | `images` actual `1` (source `request_fact`). Provider `usage` tokens, when returned, are recorded as `input_tokens` / `output_tokens` (and `total_tokens` only when neither input nor output is reported), source `provider_receipt`; missing token fields stay unknown (NULL), never 0. | Both call vision (`call.vision`) and S2 reply image vision (`imageDescribeFor`) use this. Absent provider usage still settles the known image count; tokens remain NULL. |
| `embedding` | A `total_tokens` bound (metric `tokens`, unit `token`, `maxQuantity =` total UTF-8 bytes of all input texts, `proofKind: request_bytes`, `proofVersion: embedding-utf8-bytes-v1`) is passed for the record, but non-text capabilities do not join the shared token pool in PR1, so it creates **no hold**. `inputs` is measured-only. | `inputs` actual = `texts.length` (source `request_fact`). Provider `usage`: `input_tokens` (from `prompt_tokens`/`input_tokens`) and `output_tokens` when reported; `total_tokens` is recorded only when neither input nor output is reported. Missing tokens stay unknown (the seeded `total_tokens` item stays NULL); never 0. | Remote cloud embedding stays gated by the existing independent `remoteAuthorized` check; production does not inject it, so only a registered local provider is reachable. Local Kurolace fallback is local work and is not cloud-metered. |

Provider-side request references (`x-request-id` / `openai-request-id` etc. for
OpenAI-compatible responses; the Doubao ASR `X-Api-Request-Id`; the Doubao TTS
session id) are captured into `UsageEvidence.providerRequestRef` / `eventId` for
later reconciliation.

## 3. Trusted task / attempt ids

| Path | `taskId` | `requestId` (provider attempt) | `origin` / layer / `allowDegradedLayer` |
|---|---|---|---|
| 1v1 call ASR/TTS | `_requestId(callId, seq)` = `call_<sha256(callId)[:16]>_<seq>` (same as the LLM call) | `<taskId>_asr`, `<taskId>_tts` | `call` / `b2DeepChat` / `true` |
| 1v1 call vision | `_requestId(callId, turnSeq)` | `<taskId>_vision_<visionSeq>` (per-call frame counter) | `call` / `b2DeepChat` / `true` |
| Conversation read-aloud (`/conversations/{id}/ai-voice`) | host-minted unique id | same id | `owner` / `b2DeepChat` / `true` |
| Voice workbench preview (`/voice-profiles/{aiId}/voice-profile/preview`, current **and** pending) | host-minted unique id | same id | `preview` / `b4Maintenance` / `false` |
| Voice room AI prompt | `voice-room-ai-<micros>` (same as the LLM task) | `<taskId>_tts` | `room` / `b2DeepChat` / `false` |
| Voice room listen ASR | `voice-room-listen-<sha256(conversationId)[:12]>-<micros>-<roomSeq>` | `<taskId>_asr` | `room` / `b2DeepChat` / `false` |
| S2 reply image vision | `od_<sha256([sourceMessageId, aiProfileId])[:56]>` (same shape as the reply claim) | `<taskId>_vision` | `owner` / `b2DeepChat` / `true` |
| S2 reply embedding | same `od_...` task id | `<taskId>_embedding` | `owner` / `b2DeepChat` / `true` |

The same provider attempt id with different frozen request content is a
conflict, never a replay. A replay/refused claim returns `conflict` and the
adapter does not call the provider.

## 4. Attribution and degradation (per entry)

* **TTS** (`speak` binding path, default vendor adapter, `speakWithProfile`,
  call, room prompt): any vendor failure or budget/unknown denial still returns
  `Ok(SpeechOutcome.textOnly(...))` with the vendor/ledger code as
  `downgradeReason` and keeps `provider`/`voiceId`. Binding-resolution errors
  are still returned as `Err` before any adapter call. The workbench preview
  (current binding path, pending profile path) is attributed to the authorized
  AI and to the provider/model actually used by that path.
* **ASR** (`transcribe(ai)`): any adapter failure, including a budget/unknown
  denial from the ledger, degrades to `Ok(AsrOutcome.degraded(reason: ...))`; the
  1v1 call still shows the honest "转写暂不可用" notice and continues. When the
  AI has no `asr` binding, the default vendor adapter is used and **still
  attributed to the original owner/AI** when metered.
* **Vision**: `call.vision` keeps `vision{enabled:true, evidence:'unavailable'}`
  on failure/denial; `imageDescribeFor` maps `budgetExhausted`/`boundUnavailable`/
  a pending-unknown block to the existing `ImageVisionStatus.budget` (reply
  without images); remote-recipient authorization is still checked before any
  reservation.
* **Embedding**: binding, credential and remote-authorization checks run before
  metering. Any Err from the ledger/adapter (including budget denial or unknown
  hold) throws inside the rank callback; `embeddingRankFor` catches and returns
  the local Kurolace fallback order, or latest-first when no fallback exists. The
  reply is never blocked.

## 5. Explicitly not metered this round

* **Personal transcription** `POST /voice/transcription` (`VoiceModule.
  _transcribeVoiceAudio`): the route has only an authenticated human and audio
  bytes, with no trusted AI attribution. It uses `transcribeAudio` (default
  vendor, no per-AI binding), consumes **no AI budget**, never invents an AI, and
  keeps its existing `unavailable`/degraded behavior. An owner-level subject is
  left to a later change.
* **Voice room listen when no group AI can be resolved**: `_resolveGroupAi` may
  return null (e.g. the owner's AI left the group). In that case the legacy
  `transcribeAudio` path is used unmetered; no fake AI is created.
* **Android direct / offline voice** (`OfflineVoiceCallHost`,
  `DirectDoubaoVoiceApi`, `AndroidPrivateModelApi`): device-side calls use the
  device's own credentials and never pass through the host. A successful
  text/audio response is **not proof of actual billing** (it may come from
  cached/local state, a free quota, or a provider side effect). These paths are
  therefore not metered in PR1; device consumption and cloud BYOK accounting
  need their own trusted receipt/telemetry path in a later change.
* **Local Kurolace** fallback vectors and `UnavailableTtsAdapter` /
  `UnavailableAsrAdapter` / test/legacy adapters that do not implement the
  metered adapter interfaces: no provider call, no usage attempt.
* **Image generation** is metered by the image-generation integration, not by
  this media port; it is not changed here.

## 6. Budget-domain note (guide example)

Existing budgets store token limits (`daily_tokens`, `layer_limits`,
`capability_limits`) and a complete configuration includes all seven
capabilities. Media quantities are recorded in their **native units**
(`character`, `audio_ms`, `image`, token) and are **not converted into the
shared token pool** (no versioned conversion rule exists in PR1). Native-unit
attempts only record/charge their own limit-free `capabilityUnit` bucket;
embedding token measures are recorded as evidence but create no token hold
either. A capability limit of `0` still means "disabled": with a complete budget
configuration, a zero `vision`/`tts`/`asr`/`embedding` limit refuses new
attempts of that capability (`limitExceeded`), while a positive token limit does
not numerically hold or cap media this round. The guide's example with
`vision=0`, `tts=0`, `asr=0` therefore disables those capabilities once media
metering is active; update it when documenting the feature.

## 7. Known gaps / follow-ups

* Provider token usage is recorded only when the compatible endpoint returns
  it. If a provider omits `usage`, vision still settles the image count with
  token measures NULL; embedding records the real input count and leaves token
  measures unknown (NULL). Neither creates a token hold or forces
  `pendingReview` for the missing token measure. There is no provider recheck
  in PR1.
* An ASR response whose trusted audio duration cannot be proven (e.g. a
  non-WAV container on the OpenAI-compatible path) records `audio_ms` as
  unknown; the native allocation then remains unverified, so the attempt stays
  `pendingReview` until reconciliation. Never zero.
* TTS duration is available only for WAV/PCM responses; MP3/OGG duration stays
  unknown. Token-billed TTS/ASR providers are recorded in native units only.
* Embedding candidate sets larger than the adapter batch cap (query + up to 64
  candidates vs `maxBatchSize = 32`) still fail locally before any reservation
  and fall back to Kurolace, unchanged from before.
* The voice-room listen and preview ids are host-minted attempts (no client
  idempotency key exists on those routes); a user re-tap/new frame is a new
  attempt. Completed image/LLM replays are unchanged and still handled by their
  existing idempotency layers.
