# Agent model protocol samples (`agent_model`)

Protocol-first fixtures for the R3/G3c OpenAI-compatible Agent model codec in
`package:jingyu_core/agent_model.dart`
(`lib/src/agent/agent_model_protocol.dart`).

These files are the public wire baseline. Tests read them **from disk** and
assert against `manifest.json`; the fixtures are not duplicated inline in test
code. The same files are intended to be reused by the client BYOK transport
tests (real HTTP/SSE test server) and by the local llama adapter tests.

## Layout

| Path | Contents |
|---|---|
| `tools.json` | Shared registered tool declarations (`name`, `description`, `inputSchema`) built into `AgentModelTool`. |
| `requests/<id>.request.json` | Typed `AgentModelRequest` input spec (messages with `toolCalls`, tool names, `toolChoice`, `maxOutputTokens`, `stream`, `temperature`). |
| `requests/<id>.wire.json` | Golden OpenAI Chat Completions request body produced from the `.request.json` spec. |
| `responses/<id>.response.json` | Raw non-streaming OpenAI Chat Completions response body. |
| `responses/malformed_body.response.txt` | Intentionally invalid JSON body (decoded from raw bytes). |
| `streaming/<id>.sse` | Raw `text/event-stream` body: `data: <payload>` lines separated by blank lines, ending in `data: [DONE]` when the transport sends it. |
| `manifest.json` | Index of every fixture: scenario, registered tools, protected secret (if any), and the expected outcome asserted by tests. |
| `README.md` | This file. |

## Manifest schema

```jsonc
{
  "schemaVersion": 1,
  "protocol": "openai-chat-completions",
  "toolsFile": "tools.json",
  "fixtures": [
    {
      "id": "unique-id",
      "kind": "request" | "response" | "stream",
      "scenario": "what this sample proves",
      "file": "path/relative/to/this/directory",
      "wire": "requests/<id>.wire.json",      // request fixtures only
      "tools": ["read_file", "list_files"],   // registered for this turn; default []
      "protectedSecret": "…",                 // optional; API key the output must not echo
      "expected": { }
    }
  ]
}
```

### `expected` for `kind: "request"`

`{"outcome": "ok"}`. The test rebuilds the typed request from
`file`, encodes it with `encodeAgentModelRequestMap`/`encodeAgentModelRequestJson`
and asserts deep equality with `wire` (and that re-encoding is byte-stable).

### `expected` for `kind: "response"`

* Success: `{"outcome": "ok", "text": …, "toolCalls": [{"id", "name", "argumentsJson"}], "finishReason": …, "usage"?: {"promptTokens", "completionTokens", "totalTokens"}}`.
  `toolCalls` compare with `AgentToolCall.toJson()` (non-stream calls have no
  `index`); `finishReason` is the wire value; `usage` is omitted when the
  response had none. The test feeds the raw file bytes to
  `decodeAgentModelTurn`.
* Failure: `{"outcome": "error", "failure": "<AgentModelFailure.name>"}`. The
  decoder must throw `AgentModelException` with that `kind`.

### `expected` for `kind: "stream"`

The test parses the `.sse` file into `data:` payloads (joining multi-line data
with `\n`, stripping the optional space after `data:`), feeds them to
`AgentModelSseDecoder.accept` in order, then calls `finish()`.

* Success: `events` (the exact event sequence, see below), `text`,
  `toolCalls` (compare with `AgentToolCall.toJson()`, including `index`),
  `finishReason`, optional `usage`. The test also asserts
  `decoder.transportEnded == true`.
* Failure: `{"outcome": "error", "failure": "…", "stage": "accept" | "finish"}`.
  `stage: "accept"` means some payload throws during `accept`; `stage: "finish"`
  means all payloads are accepted and `finish()` throws. The error must be an
  `AgentModelException` with that `kind`.

Event summaries (`events`) are compared with `AgentModelEvent` values:

* `AgentModelTextDelta(delta)` -> `{"type": "text", "delta": "…"}` — only
  non-empty content chunks are emitted.
* `AgentModelToolCallDelta(index, id?, name?, argumentsDelta)` ->
  `{"type": "toolCall", "index": n, "id"?: "…", "name"?: "…", "argumentsDelta": "…"}`.
  `id`/`name` are the fragments received in that frame (omitted when absent);
  `argumentsDelta` is the arguments fragment (`""` when none). Repeating the
  same `id` in later frames is allowed and echoed.
* `AgentModelUsageEvent(usage)` -> `{"type": "usage", "usage": {"promptTokens": …}}`.

`accept` never returns `AgentModelCompleted` / `AgentModelFailed` /
`AgentModelCancelled`; those terminal events belong to the transport/caller.

## Sample coverage

* **Requests** — plain text (no tools/tool_choice keys), tools + JSON Schema +
  `tool_choice: required`, assistant `tool_calls` + `role: tool` result
  back-fill paired by `tool_call_id`, streaming request (`stream: true`).
* **Non-stream responses** — text, single tool, multiple tools, text + tool,
  nested schema arguments, `length` with truncated tool arguments,
  `content_filter` with tool calls, `refusal` -> `contentFilter`, empty /
  whitespace text, unregistered tool, malformed / truncated / non-object
  arguments, schema type mismatch, extra field rejected by
  `additionalProperties: false`, duplicate ids, legacy `function_call`,
  unknown / missing finish reason, `stop` with tool calls, tool_calls without
  calls, empty `tool_calls: []`, secret echo in text and arguments, empty
  choices, bad role, wrong tool type, missing call id, invalid usage, invalid
  JSON body.
* **Streaming** — plain text, usage-only frame, empty-choices frame without
  usage, tool call fragments (id/name/arguments split), interleaved tool call
  indexes with ids arriving late, text + tool calls, multi-byte UTF-8 content
  across frames, `length` with a truncated tool call, truncated arguments under
  `tool_calls`, unregistered tool, duplicate ids, missing finish reason (with
  `[DONE]`), missing `[DONE]` (with a finish reason), missing both, malformed
  JSON payload, content after finish, conflicting finish reasons, `stop` with
  tool calls, secret echo in text and arguments (split across fragments),
  `refusal`, legacy `function_call`, empty `tool_calls` delta, out-of-range
  tool index.

## Termination semantics pinned by these samples

| Wire signal | Result |
|---|---|
| `finish_reason: stop` | `AgentModelFinishReason.stop`; text must be non-whitespace; no tool calls (a non-null `tool_calls`, even `[]`, is `invalidResponse`). |
| `finish_reason: tool_calls` | `AgentModelFinishReason.toolCalls`; at least one call; each call: `type: function`, unique id, registered name, complete JSON-object arguments that satisfy the registered schema. Text may be empty or coexist. |
| `finish_reason: length` | `AgentModelFinishReason.length`; text/usage kept; **all tool calls dropped** (truncated arguments never fail validation and never execute). |
| `finish_reason: content_filter` / `refusal` | `AgentModelFinishReason.contentFilter`; tool calls dropped; partial text kept. |
| missing / unknown / non-string `finish_reason` | `invalidResponse` (non-stream); for streams, a missing finish reason at `finish()` is `truncated`. |
| no finish reason in a stream, even with `[DONE]` | `truncated`. `[DONE]` is transport framing only. |
| stream transport closes after a finish reason, no `[DONE]` | accepted: the finish reason is the semantic end of the turn (`transportEnded` is already true). |
| payload after `[DONE]` | `invalidResponse`. |
| content/tool-call delta after a recorded finish reason | `invalidResponse`. |
| different finish reason after a recorded finish reason | `invalidResponse` (repeating the same finish reason is tolerated). |
| `tool_calls` entry in a stream | `index` 0..15 required; `type` only `function` (must be observed by `finish()`); `id` 1..256 and consistent per index and unique across indexes; `name` fragments total <= 128 and must form a valid registered tool name; `arguments` fragments total <= 64 KiB UTF-8 and must form a complete JSON object satisfying the schema at `finish()`. |
| secret echo | `protectedSecret` must never appear in accumulated text or tool arguments -> `invalidResponse` (checked incrementally across fragments). |
| duplicate / missing call id, malformed call structure | `invalidResponse`. |
| unregistered tool | `toolUnregistered`. |
| bad/truncated JSON or schema mismatch in arguments | `toolArgumentsInvalid`. |

## Notes for transport implementers

* The transport owns SSE framing. It must strip `data:`, join multi-line data
  with `\n`, hand one payload string per event to `accept`, and pass `[DONE]`
  through as a payload. It must not synthesize a finish reason.
* The transport owns byte-level UTF-8 decoding. The fixtures split *characters*
  across frames; byte-split reassembly (for example a 3-byte CJK character cut
  between network chunks) must be handled by the transport's incremental UTF-8
  decoder before JSON decoding.
* Cancellation, timeout and transport errors are **not** decoder outcomes: the
  caller must emit `AgentModelCancelled` / `AgentModelFailed` and must not call
  `finish()` or report `AgentModelCompleted` for a cancelled turn. A finish
  reason without `[DONE]` is accepted, so "connection closed" alone is not a
  success signal — always require `finish()` to succeed.
* `protectedSecret` is an API key supplied only to the codec for echo detection;
  it is never written into requests or errors, and the fixtures' expected
  results never contain it. The value in `manifest.json` is a dummy fixture
  key.

## Adding a fixture

1. Add `tools.json` entries if a new tool/schema is needed.
2. Add the request/wire pair, response body, or `.sse` file.
3. Add a manifest entry with `scenario`, `tools`, optional `protectedSecret`
   and the full `expected` outcome.
4. Run `dart test test/agent_model_protocol_test.dart` from
   `packages/jingyu_core`. The test fails if a fixture file is not referenced by
   the manifest, if a manifest file is missing, or if an outcome differs.
