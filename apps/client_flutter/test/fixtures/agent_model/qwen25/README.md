# Qwen2.5 Hermes local template fixtures (`qwen25`)

Model-specific goldens for the R3/G3c on-device path: the ChatML/Hermes prompt
rendered for `qwen2.5-0.5b-q4km` (Qwen2.5-0.5B-Instruct, pinned revision
`9217f5db79a29953eb74d5343926648285ec7e67`) and raw model outputs parsed back
into structured text / tool calls / explicit failures.

The fixtures are read **from disk** by:

* `apps/client_flutter/test/official_local_template_test.dart`
  (`flutter test --no-pub test/official_local_template_test.dart`), and
* `apps/client_flutter/tool/g3c_evidence.dart`
  (`dart run tool/g3c_evidence.dart`, which writes
  `evidence/r3/batch1/G3c/protocol-matrix.json`).

## Template reference

* Source of truth: the official Qwen2.5-0.5B-Instruct `tokenizer_config.json`
  `chat_template` field. Its SHA-256 is
  `cd8e9439f0570856fd70470bf8889ebd8b5d1107207f67a5efb46e342330527f`
  (also recorded in `manifest.json`, the Dart constant
  `qwen25OfficialChatTemplateSha256` and `model-metrics.json`). The raw template
  is not copied into the repository.
* Golden prompts were rendered from that exact template with Jinja2 3.1.6 using
  the `tojson` policy transformers installs for chat templates
  (`json.dumps(x, ensure_ascii=False, indent=None, separators=None,
  sort_keys=False)` — insertion order, `, ` / `: ` separators, non-ASCII kept
  raw), then the documented neutralisation below. Normal content therefore
  renders byte-identically to the official template; tool definitions and call
  arguments follow the same JSON text the model would see on device.
* Deliberate deviations from the raw Jinja (security, documented in
  `official_local_model_template.dart`):
  * every `<|` ChatML special-token prefix in untrusted text becomes `< |`
    (persona/system, user, assistant text, tool results, tool declarations and
    call arguments) so content cannot open/close a role;
  * literal `<tool_call>`, `</tool_call>`, `<tool_response>`,
    `</tool_response>`, `<tools>`, `</tools>` in untrusted text get a space
    after `<` (`< tool_call>`, …) so content cannot forge Hermes tool markup;
  * braces and JSON stay literal. The raw Jinja template performs no escaping.
* The Dart renderer feeds `LocalModelMessage`s to the engine's
  `formatLocalChatMl`; `renderPrompt(request)` equals
  `formatLocalChatMl(renderEngineMessages(request))`, so the goldens are the
  exact bytes the engine sends to llama.cpp.

## Layout

| Path | Contents |
|---|---|
| `tools.json` | Registered tool declarations (`name`, `description`, `inputSchema`), including a hostile-schema tool used only by the role-boundary fixture. |
| `requests/<id>.json` | Typed request spec in the core fixture format (`model`, `messages`, `tools`, `toolChoice`, `maxOutputTokens`, `stream`, `temperature`). |
| `prompts/<id>.prompt.txt` | Golden full ChatML prompt (including the trailing `<|im_start|>assistant\n`). |
| `outputs/<id>.output.txt` | Raw model output text fed to the streaming filter/parser. |
| `manifest.json` | Index of every fixture: scenario, request, expected outcome/error, parse options (`taskId`, `turnIndex`, `chunkSize`), expected text/call IDs/deltas. |
| `README.md` | This file. |

## Manifest schema

```jsonc
{
  "schemaVersion": 1,
  "protocol": "qwen25-hermes-local-template",
  "template": { "id": "qwen25-hermes", "officialTokenizerConfigChatTemplateSha256": "…", … },
  "toolsFile": "tools.json",
  "defaultTaskId": "qwen-fixture-task",
  "fixtures": [
    {
      "id": "plain-chat",
      "kind": "prompt",                 // "prompt" | "parse"
      "scenario": "what this sample proves",
      "request": "requests/plain-chat.json",
      "file": "prompts/plain-chat.prompt.txt",   // prompt: golden (ok only); parse: raw output
      "taskId": "qwen-fixture-task",    // parse only; default defaultTaskId
      "turnIndex": 0,                   // parse only; default 0
      "chunkSize": 1,                   // parse only; split output into chunks of N runes (0/absent: one chunk)
      "expected": { }
    }
  ]
}
```

### `expected` for `kind: "prompt"`

* Success: `{"outcome": "ok", "promptSha256": "…", "promptBytes": n}` — the
  rendered prompt must equal `file` byte for byte (and hash/size match).
* Failure: `{"outcome": "error", "failure": "<AgentModelFailure.name>",
  "code": "…"}` — rendering must throw `AgentModelException` with that kind and
  code.

### `expected` for `kind: "parse"`

The runner splits the output into chunks (`chunkSize` runes; one rune splits
multi-byte text and tags at every boundary), feeds them through
`Qwen25HermesOutputFilter`, allocates call IDs in a fresh
`OfficialLocalToolCallLedger` (in-memory) using `taskId`/`turnIndex`, and
finalizes with `finalizeQwen25HermesTurn`. Token estimates use the default
`ApproximateLocalTokenCounter` (`ceil(UTF-8 bytes / 4)`).

* Success: `{"outcome": "ok", "finishReason": "stop" | "tool_calls" | "length",
  "text": "…", "toolCalls": [{"id", "name", "argumentsJson"}], "textDeltas"?: […]}`.
  `toolCalls` compare with `AgentToolCall.toJson()`; `argumentsJson` is the
  compact canonical JSON produced by the adapter. `textDeltas`, when present,
  pins the exact visible text deltas; every fixture additionally asserts that
  `textDeltas.join('') == text` and that no delta contains `<tool_call>`,
  `</tool_call>`, `<|im_end|>`, `<|endoftext|>` or `<|im_start|>`.
* Failure: `{"outcome": "error", "failure": "…", "code": "…",
  "textDeltas"?: […]}` — finalize must throw `AgentModelException` with that
  kind/code; `textDeltas`, when present, pins the deltas emitted before the
  failure.

## Generation and neutralisation rules pinned by these samples

* Template: system + `# Tools` block only when tools exist; default Qwen system
  prompt when no leading system message; assistant tool calls rendered as
  `<tool_call>\n{"name": "…", "arguments": {...}}\n</tool_call>`; consecutive
  tool results grouped in one `<|im_start|>user` block, ordered by the
  assistant's call order and paired by `tool_call_id` (out-of-order input
  results are re-ordered); final `<|im_start|>assistant\n`.
* Parsing: stop markers `<|im_end|>`/`<|endoftext|>` end output and ignore any
  tail; `<tool_call>` blocks are parsed as `{name, arguments}` JSON objects;
  text outside blocks is intermediate text; multiple calls keep block order;
  call IDs are generated from `(taskId, turnIndex, callIndex)` as
  `call_qwen_<8hex>_t<turn>_<index>`; unclosed `<tool_call>` is
  `truncated/unclosed_tool_call`; malformed JSON / non-object arguments /
  schema mismatch are `toolArgumentsInvalid`; unknown tool is
  `toolUnregistered`; broken envelopes and stray `</tool_call>` are
  `invalidResponse`; empty output is `invalidResponse/empty_output`; an output
  without a stop marker whose estimated tokens reach `maxOutputTokens` is
  `length` and returns no tool calls.

## Fixture coverage (40 fixtures)

* **Prompts (13 = 10 ok + 3 error)**: plain chat, default system chat, tools
  declaration, default system + tools, single call + result, multiple calls
  with out-of-order results, synthetic-receipt history with three calls in
  reverse order, interleaved multi-turn history, hostile role-boundary persona/
  user/tool schema, hostile tool result, unpaired tool result, unknown
  tool_result id, empty user message.
* **Parses (27 = 10 ok + 17 error)**: plain Chinese one rune per chunk with a
  split stop marker, stop marker ignoring a trailing call, single call,
  whitespace-tolerant call, multiple calls with surrounding text (non-default
  task/turn), Chinese + tags split one rune per chunk, unclosed call, stop
  marker inside an unclosed call, malformed JSON, unknown tool, schema type
  mismatch, extra argument, non-object arguments, missing name, empty output,
  stop-only output, whitespace-only output, truncated text at `length`, complete
  call at the output limit discarded as `length`, stray `</tool_call>`, tool
  choice `none`, empty block, invalid name, non-object block, text + call with
  no stop marker, trailing `<` flushed as text, `arguments: null`.
