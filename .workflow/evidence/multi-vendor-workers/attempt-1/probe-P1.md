# P1 — stdin prompt, output schema, `-o`, `-c` keys, model id

Model run 1 of 5.

## Command
```
cwd: <scratch>\repo-p1   (fresh git repo, one empty commit)
child env adds: MVW_PROBE_VAR=visible123   (non-secret marker, checks shell_environment_policy)
argv: codex exec --json --sandbox read-only -m gpt-6.2-sol -c model_reasoning_effort=low
      --output-schema <scratch>\envelope-mini.schema.json -o <scratch>\out\p1-result.json
      -c shell_environment_policy.inherit=core -
stdin: "This is a harness probe. Run exactly one shell command that prints the value of the environment
        variable MVW_PROBE_VAR (print the word EMPTY if it is unset). Make no file changes. Final answer:
        status Done, summary = 'env MVW_PROBE_VAR=' followed by what the command printed, changed = empty array."
```
Schema used (strict subset mimicking the envelope): draft 2020-12, `type: object`, `additionalProperties: false`, `required: [status, summary, changed]`, `status` enum `Done/Partial/Blocked/Needs-decision/Failed`, `summary` string, `changed` array of `{path, what}` (object, `additionalProperties: false`, both required).

Exit code: **0**. Wall time 42 s.

## stdout (JSONL, redacted)
```
{"type":"thread.started","thread_id":"01a22af0-...-a640"}
{"type":"turn.started"}
{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"I’ll run one PowerShell command to read the variable."}}
{"type":"item.started","item":{"id":"item_1","type":"command_execution","command":"\"~\\AppData\\Local\\Microsoft\\WindowsApps\\Microsoft.PowerShell_8wekyb3d8bbwe\\pwsh.exe\" -Command 'if (Test-Path Env:MVW_PROBE_VAR) { ... } else { [Console]::WriteLine('EMPTY') }'", "status":"in_progress", ...}}
{"type":"item.completed","item":{"id":"item_1","type":"command_execution", ..., "aggregated_output":"Cannot invoke method. Method invocation is supported only on core types in this language mode. At line:2 char:86 ... [Console]::WriteLine('EMPTY') ... MethodInvocationNotSupportedInConstrainedLanguage","exit_code":1,"status":"failed"}}
{"type":"item.completed","item":{"id":"item_2","type":"agent_message","text":"{\"status\":\"Failed\",\"summary\":\"...\",\"changed\":[]}"}}
{"type":"turn.completed","usage":{"input_tokens":58091,"cached_input_tokens":28288,"cache_write_input_tokens":0,"output_tokens":134,"reasoning_output_tokens":0}}
```

## `-o` file content (`p1-result.json`)
```
{"status":"Failed","summary":"The single command reached the branch for an unset MVW_PROBE_VAR, but PowerShell’s constrained language mode blocked the print call, so EMPTY was never printed.","changed":[]}
```

## stderr (filtered)
`codex_memories_write::phase2: Phase 2 no changes` and three `rmcp::transport::worker ... http://127.0.0.1:<port>/stream` errors — MCP servers from the main GD's user `config.toml` were loaded into the worker session.

## Answers
| Question | Answer |
|---|---|
| stdin prompt (`-`) accepted? | **Yes.** |
| `--output-schema` (strict subset) accepted? | **Yes.** No warning; the final message is pure JSON matching the schema. |
| `-o` content | The final agent message only: the bare JSON object, no prose, no fence. Same text as the last `agent_message` item. |
| Session/thread id field | `thread.started` → **`thread_id`** (UUIDv7 string). The session rollout lands at `~\.codex\sessions\YYYY\MM\DD\rollout-<ts>-<thread_id>.jsonl`. |
| `-c` keys accepted | `model_reasoning_effort=low` and `shell_environment_policy.inherit=core`: no warning or error. `inherit=core` took effect: the injected `MVW_PROBE_VAR` was not visible (`Test-Path Env:MVW_PROBE_VAR` false; the error is in the `else` branch at char 86). `sandbox_workspace_write.network_access=false` was accepted in P4. |
| Model id `gpt-6.2-sol` valid? | **Yes.** It ran; no fallback-metadata warning. The default-model fallback run was not needed. |
| Usage in stream | `turn.completed.usage` only (`input_tokens`, `cached_input_tokens`, `output_tokens`, `reasoning_output_tokens`). No `rate_limits` in `--json` stdout (see probe-P-d). |

## Side findings for T7
- Under `--sandbox read-only` on Windows the worker shell is `pwsh.exe -Command '<cmd>'` and runs in **ConstrainedLanguage** mode (method calls such as `[Console]::WriteLine` fail). Worker test commands that rely on .NET method calls in pwsh may fail in read-only roles. P4 (workspace-write) commands did not hit that error.
- The user-level `~\.codex\config.toml` (MCP servers) and `~\.codex\AGENTS.md` (a P2 rollout showed it as a session instruction) are loaded into every worker. Consider `--ignore-user-config` (auth still uses `CODEX_HOME`); it was not tested whether that also drops the user AGENTS.md.

## Spec branch
All positive: stdin `-` (no brief-path fallback), the full strict schema subset can be sent, keep both `-c` keys. No fallback applies.
