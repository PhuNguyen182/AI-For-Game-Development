# P-unavailable — Codex logged out (empty CODEX_HOME)

No quota spent: the request reached the API without credentials and got 401.

## Command
```
CODEX_HOME=<scratch>\empty-codex-home
cwd: <scratch>\repo-unavail   (fresh git repo, one empty commit)
argv: codex exec --json -m gpt-6.2-sol -
stdin: "Reply with the word hi."
```
Exit code: **1**. Wall time: 19 s (5 WebSocket retries, then a fallback to HTTPS with 5 more retries).

## stdout (JSONL, redacted; cf-ray/request ids → `<id>`)
```
{"type":"thread.started","thread_id":"<uuid>"}
{"type":"turn.started"}
{"type":"error","message":"Reconnecting... 2/5 (unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: wss://api.openai.com/v1/responses, cf-ray: <id>)"}
... (3/5, 4/5, 5/5)
{"type":"item.completed","item":{"id":"item_0","type":"error","message":"Falling back from WebSockets to HTTPS transport. unexpected status 401 Unauthorized: ..."}}
{"type":"error","message":"Reconnecting... 1/5 (unexpected status 401 Unauthorized: ... url: https://api.openai.com/v1/responses, ...)"}
... (2/5 .. 5/5)
{"type":"error","message":"unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses, cf-ray: <id>, request id: <id>"}
{"type":"turn.failed","error":{"message":"unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, ..."}}
```

## stderr
```
WARNING: proceeding, even though we could not create PATH aliases: Refusing to create helper binaries under temporary dir ...   (only because CODEX_HOME sat under %TEMP%)
<ts> ERROR codex_api::endpoint::responses_websocket: failed to connect to Responses WebSocket stage=Unknown   (x7)
```

## Cheap pre-check (no model call)
`CODEX_HOME=<empty> codex login status` → exit **1**, stdout `Not logged in`. With the real home → exit 0, `Logged in using ChatGPT`.

## Answers
| Question | Answer |
|---|---|
| Does exec refuse before sending? | No. It starts a thread, emits `thread.started` + `turn.started`, then retries ~19 s before failing. |
| Final event | `turn.failed` with `error.message` containing `401 Unauthorized` |
| Exit code | 1 |
| Distinguishing pattern | `(?i)\b401 Unauthorized\b` (or `Missing bearer`) in any `error` / `turn.failed` message |

## Spec branch
Not in the spec table (new probe). Recommendation for T7: run `codex login status` before `codex exec` (exit 1 → `Blocked`, `Needs main GD: codex login`, no attempt spent); also map a `turn.failed` matching `401 Unauthorized` to the same `Blocked` so it never counts as a worker `Failed`.
