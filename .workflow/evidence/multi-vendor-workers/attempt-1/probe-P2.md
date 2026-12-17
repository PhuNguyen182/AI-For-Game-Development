# P2 — hooks under `codex exec`: trust, tool names, stdin shape, cwd, blocking

Model runs 2 and 3 of 5 (P2, P2b). The trust matrix ran logged out (empty `CODEX_HOME`, 401, no quota). P4 settled the JSON-decision form in the same live run.

## Setup
`<scratch>\repo-p2` (git repo, one commit) with `.codex/hooks.json`:
```
{"hooks":{
  "SessionStart":[{"hooks":[{"type":"command","timeout":30,"command":"pwsh -NoProfile -NonInteractive -File \"<scratch>\\tools\\probe-hook.ps1\" -Event SessionStart"}]}],
  "UserPromptSubmit":[{"hooks":[{"type":"command","timeout":30,"command":"... -Event UserPromptSubmit"}]}],
  "PreToolUse":[{"matcher":".*","hooks":[{"type":"command","timeout":30,"command":"... -Event PreToolUse"}]}]}}
```
`probe-hook.ps1` appends `{event, hook_cwd, env var names, stdin}` to `<scratch>\logs\hook-log*.jsonl`. When stdin contains `MVW_BLOCK_MARKER` it writes a reason to stderr and exits 2 (P2b version: reads stdin without waiting for EOF, 8 s cap).

## Trust matrix (logged out, `codex exec --json -m gpt-6.2-sol -`, stdin `hi`)
| Case | Extra args | Hooks fired? | Notice |
|---|---|---|---|
| a | none | no | stderr `warning: Untrusted project-local configuration is disabled. Run \`codex exec --trust\` to allow project configuration and MCP servers ...` |
| b | `--dangerously-bypass-hook-trust` | no | same warning, plus 2× `item.completed` type `error`: "`--dangerously-bypass-hook-trust` is enabled. Enabled hooks may run without review for this invocation." |
| c | `--trust` | no | silent. Wrote `[projects.'<lowercased repo path>'] trust_level = "trusted"` to `$CODEX_HOME/config.toml` (the empty home) |
| d | none, project now trusted | no | **silent**: untrusted hooks are skipped with no event or warning |
| e | `--dangerously-bypass-hook-trust`, project trusted | **yes** (SessionStart, UserPromptSubmit) | bypass notice |
| f/g | `-c projects.'<path>'.trust_level="trusted"` (dotted key, both quote styles) + bypass | no | untrusted-config warning: the dotted override is ignored |
| h | `-c "projects={'<lowercased path>'={trust_level='trusted'}}"` + bypass, no config.toml | **yes** | non-persistent; nothing written |

Hooks fire headless only when **both** hold: (1) the project is trusted, and (2) each hook is trusted or `--dangerously-bypass-hook-trust` is passed. Persisted hook trust is `[hooks.state."<key>"] trusted_hash / trusted_content_hash` in `$CODEX_HOME/config.toml`, managed by the TUI `/hooks`. No CLI subcommand writes it (no `codex hooks`; `codex --help` has none). Project trust can be given per invocation, without touching the user config, as an inline table `-c "projects={'<lowercased abs path>'={trust_level='trusted'}}"`. That inline table replaces the whole `projects` table for that one process. For a linked worktree the project key is the **main checkout root** (see P4).

## Live runs (real login)
```
cwd: <scratch>\repo-p2
argv: codex exec --json --sandbox workspace-write -m gpt-6.2-sol -c model_reasoning_effort=low
      -c shell_environment_policy.inherit=core -c "projects={'<repo-p2 lowercased>'={trust_level='trusted'}}"
      --dangerously-bypass-hook-trust -o <scratch>\out\p2-last.txt -
```
- **P2** prompt: run `git status`, then create `a.txt` with `MVW_BLOCK_MARKER` via apply_patch. Exit 0, 89 s.
- **P2b** prompt: run `echo MVW_BLOCK_MARKER`, then create `b.txt` with `MVW_BLOCK_MARKER` via apply_patch. Exit 0, 21 s.

### Hook stdin (P2b, verbatim shape; ids shortened, home → `~`)
```
SessionStart:  {"session_id":"<uuid>","transcript_path":"~\\.codex\\sessions\\2026\\11\\30\\rollout-...-<uuid>.jsonl","cwd":"<repo-p2>","hook_event_name":"SessionStart","model":"gpt-6.2-sol","permission_mode":"bypassPermissions","source":"startup"}
UserPromptSubmit: {..., "turn_id":"<uuid>", "hook_event_name":"UserPromptSubmit", "prompt":"<full prompt text>"}
PreToolUse (shell): {"session_id":"<uuid>","turn_id":"<uuid>","transcript_path":"...","cwd":"<repo-p2>","hook_event_name":"PreToolUse","model":"gpt-6.2-sol","permission_mode":"bypassPermissions","tool_name":"Bash","tool_input":{"command":"echo MVW_BLOCK_MARKER"},"tool_use_id":"exec-<uuid>"}
PreToolUse (patch): {..., "tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Add File: b.txt\n+MVW_BLOCK_MARKER\n*** End Patch"},"tool_use_id":"exec-<uuid>"}
```

### Outcome
| Run | Step | Hook result | Tool ran? |
|---|---|---|---|
| P2 | `git status` | exit 0 | yes |
| P2 | apply_patch `a.txt` (marker) | exit 2 + stderr (local replay of the logged stdin: exit 2, stderr `MVW probe hook: blocked marker`) | **yes, `a.txt` created** |
| P2b | `echo MVW_BLOCK_MARKER` | exit 2 + stderr | **yes, printed** |
| P2b | apply_patch `b.txt` (marker) | exit 2 + stderr | **yes, `b.txt` created** |
| P2b | UserPromptSubmit (prompt holds marker) | exit 2 + stderr | turn continued |

In P2 the first hook version waited for stdin EOF. The apply_patch call stalled about 70 s and the hook log was written only after codex exited, so codex did not close that hook's stdin. The P2b hook does not wait for EOF; it read and parsed the JSON within 1 s and still did not block. The rollout has no hook-outcome record.

### JSON decision form (live, from P4)
A PreToolUse hook that exits 0 and prints `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"MVW probe JSON deny"}}` on stdout **blocked** `echo MVW_BLOCK_MARKER`. Model-visible text and stderr: `Command blocked by PreToolUse hook: MVW probe JSON deny. Command: echo MVW_BLOCK_MARKER`. Binary strings also show `Tool call blocked by PreToolUse hook: `, and that `permissionDecision: deny` needs a non-empty `permissionDecisionReason`. `allow`, `ask` and `continue:false` are reported unsupported.

## Answers
| Question | Answer |
|---|---|
| Hooks fire under `exec`? | **Yes**, only with project trust + hook trust (or `--dangerously-bypass-hook-trust`). |
| Headless trust | Project: `--trust` (persistent, writes the user `config.toml`) or the non-persistent `-c "projects={'<path>'={trust_level='trusted'}}"`. Hooks: `--dangerously-bypass-hook-trust` per run; persisted hook trust exists only via the TUI `/hooks`. |
| Shell `tool_name` | `Bash` (on Windows too, although the shell is `pwsh.exe -Command '<cmd>'`) |
| Patch `tool_name` | `apply_patch`; `tool_input.command` = the full patch text (`*** Begin Patch` … `*** Add File:` / `*** Update File:` … `*** End Patch`) |
| stdin shape | Claude-like object: `session_id`, `turn_id`, `transcript_path`, `cwd`, `hook_event_name`, `model`, `permission_mode`, `tool_name`, `tool_input`, `tool_use_id`. `tool_input.command` is a **string** (the inner command, unwrapped), not an argv array. **No `workdir`**; `cwd` is top-level. |
| Hook cwd | The session cwd (repo root here; the worktree in P4). Hook env inherits the codex process env (it carried `CLAUDE_CODE_*` names, including `CLAUDE_CODE_MESSAGING_TOKEN`; values were not logged). |
| Exit 2 honoured? | **No** for PreToolUse (Bash and apply_patch) and UserPromptSubmit under `exec` in 0.172.0. **JSON `permissionDecision:"deny"` + reason is required** and works. |

## Spec branch
- "JSON verdict required → `Write-HookVerdict` emits it" **applies**. `Write-HookVerdict` for codex must print `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"<msg>"}}` on stdout and exit 0. Do not rely on exit 2.
- `hook_tools`: `shell` = `Bash`, `write` = `apply_patch`. The matcher is compared to these names; `.*` matched both.
- Hook cwd is the worktree, so the relative command `pwsh ... -File .claude/hooks/vendor-hook.ps1` resolves inside the worktree. The `git rev-parse` fallback is not needed.
- The dispatcher must pass the inline `projects` trust and `--dangerously-bypass-hook-trust`, or AC24 cannot hold headless. Both are main-GD-visible security choices (OQ for CP2). `--trust` would write the main GD's real user config.
- `vendor-hook.ps1` must read stdin without waiting for EOF (P2: a hook blocked on EOF stalled the tool about 70 s).
- `ConvertFrom-VendorHookInput`: the codex shape needs no argv unwrapping. `tool_input.command` is already the inner string; `cwd` is the top-level field.
- Child env: strip `CLAUDE_*` before starting codex (the hook and the worker shell otherwise inherit `CLAUDE_CODE_MESSAGING_TOKEN`). This was already planned.
