# P3 — model not found

Model run 4 of 5. The server rejected the model before inference.

## Command
```
cwd: <scratch>\repo-p1
argv: codex exec --json --sandbox read-only -m mvw-no-such-model -
stdin: "Reply with the word hi."
```
Exit code: **1**. Wall time 5 s. stderr: empty (after filtering MCP transport noise).

## stdout (verbatim except the id)
```
{"type":"thread.started","thread_id":"<uuid>"}
{"type":"item.completed","item":{"id":"item_0","type":"error","message":"Model metadata for `mvw-no-such-model` not found. Defaulting to fallback metadata; this can degrade performance and cause issues."}}
{"type":"turn.started"}
{"type":"error","message":"The 'mvw-no-such-model' model is not supported when using Codex with a ChatGPT account."}
{"type":"turn.failed","error":{"message":"The 'mvw-no-such-model' model is not supported when using Codex with a ChatGPT account."}}
```

## Answers
| Question | Answer |
|---|---|
| Event shape | 1) a local warning before the turn: `item.completed` with `item.type:"error"`, message `Model metadata for \`<id>\` not found. Defaulting to fallback metadata...`; 2) `error` event, then `turn.failed.error.message` = `The '<id>' model is not supported when using Codex with a ChatGPT account.` |
| Exit code | 1 |
| Offline pre-check | `codex debug models` (local catalog JSON, no model call) lists valid slugs; an id missing from it produces the warning above. |
| Error codes in binary | `model_not_found` / `ModelNotFound` exist as error codes; the ChatGPT-account path returns the text above. |

## Spec branch
The shape is known, so the generic fallback is not needed. Suggested `model_missing_patterns`:
- `(?i)model metadata for .+ not found` (local, pre-turn; on its own it is only a warning)
- `(?i)the '(?<model>[^']+)' model is not supported`
- `(?i)model_not_found|model not found`

Match on `turn.failed.error.message` and `error` events, plus the item-error warning; the stderr fallback stays. Result: `Blocked` with `model retired: <id>`.
