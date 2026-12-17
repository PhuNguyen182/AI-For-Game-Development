# P-cfg — what user-level Codex config reaches a worker, and the flags that drop it

Codex CLI 0.172.0. Model runs used: **2** (rA, rB). Baseline without the flag: `codex debug prompt-input` (no model) plus the stderr of the P4b exec runs r1/r2.
Only server and key **names** are recorded. No env, args, URLs or tokens. `~` = home, `<scratch>` = scratchpad `mvw-probe`. Raw output stays in `<scratch>\pcfg\`.

## Verdict
| Question | Answer |
|---|---|
| Does `--ignore-user-config` exist? | **Yes, on `codex exec` only**: "Do not load `$CODEX_HOME/config.toml`; auth still uses `CODEX_HOME`". It is not on `codex`, `codex mcp list` or `codex debug prompt-input`. |
| Does it drop the user's MCP servers? | **Yes** for the `config.toml` servers (`node_repl`, `unity_mcp`, `rider`) and plugin servers (`cua_repl`). The `rider` rmcp connection errors seen in r1/r2 are gone. **No** for the account-side ChatGPT apps (`codex_apps`: 13 connectors). Those need `--disable apps`. |
| Does it drop `~/.codex/AGENTS.md`? | **No.** rA and rB both quoted its first line. `-c project_doc_max_bytes=0` does not drop it either (prompt-input). No config key for it was found. |
| Does auth still work with the flag? | **Yes.** rA and rB both exit 0 with a model reply. `auth.json` was not opened. |
| Does `-c mcp_servers={}` work? | **No.** `codex mcp list --json -c 'mcp_servers={}'` still lists all 6 (the empty table merges). Per-name `-c mcp_servers.<name>.enabled=false` does remove a server, but only one you already know by name. |

**Working worker flags** (rB: no MCP servers, no apps, no web or image tool):
```
codex exec --ignore-user-config --disable apps --disable plugins --disable memories --disable image_generation -c web_search="disabled" ...
```
`--disable plugins` and `--disable memories` are defensive: with `--ignore-user-config` the plugins already come from no config. Under rA (flag only) the model still listed `web__run` (web search) and `image_gen__imagegen`. These run server-side, outside the sandbox's network block. rB removed both.

**Residual:**
- `~/.codex/AGENTS.md` is injected into every worker. Its first line is a Unity-developer persona: content drift, not a credential path.
- The only isolation found is a different `CODEX_HOME`, and that also drops auth. A worker would then need an API key from a secret store. → Needs main GD.

## Step 1 — no model call
`codex mcp list --json`, names only:
| Name | Enabled | Transport | Source |
|---|---|---|---|
| node_repl | true | stdio | `config.toml` `[mcp_servers.node_repl]` |
| unity_mcp | true | stdio | `config.toml` `[mcp_servers.unity_mcp]` |
| rider | true | streamable_http (localhost) | `config.toml` `[mcp_servers.rider]` |
| cua_repl | true | stdio | plugin (computer-use) |
| code-review | false | stdio | plugin |
| codex_app | false | stdio | plugin |
- `codex mcp list --json -c 'mcp_servers={}'` → the same 6.
- `codex mcp list` has no `--ignore-user-config`.

Other user-config key names that a worker would inherit without the flag:
- `notify` (an external program run on events, outside the sandbox).
- `[projects."~"]`: the **whole home tree is a trusted project**. Its trust level was not read.
- `[projects."~\projects\aga001-night99"]` and `[projects."~\projects\aga002-runaway"]`.
- `[features]`, `[memories]`, `[windows]`, `[desktop]`, 12 `[plugins.*]`, 3 `[marketplaces.*]`.

`codex debug prompt-input hello` (model-visible input, run in `<scratch>\p4b\repo`) under overrides. "MCP names" = `mcp__<name>` mentions in the input:
| Overrides | Tool namespaces | User AGENTS.md | MCP names |
|---|---|---|---|
| none | functions, clock, collaboration, mcp__cua_repl | present | codex_apps, cua_repl, node_repl |
| `--disable apps` | same | present | cua_repl, node_repl |
| `-c project_doc_max_bytes=0` | same | **present** | codex_apps, cua_repl, node_repl |
| `--disable plugins` | functions, clock, collaboration | present | codex_apps, node_repl |
| `-c mcp_servers.{node_repl,unity_mcp,rider}.enabled=false` | with cua_repl | present | codex_apps, cua_repl |
| apps+plugins+memories+image_generation off, `web_search="disabled"`, 3 servers disabled | functions, clock, collaboration | present | none (one docs example name only) |
- `rider` and `unity_mcp` do not appear in prompt-input (lazy MCP startup). The live r1/r2 runs (no flag) show rmcp errors connecting to the `rider` localhost endpoint, so those servers are started at exec time.
- `codex debug prompt-input` does not accept `--ignore-user-config`, so the flag itself could only be checked with a model run.

## Step 2 — real runs
Common:
- argv: `codex exec --json --ephemeral --sandbox workspace-write -m gpt-6.2-sol -c model_reasoning_effort=low -c shell_environment_policy.inherit=core -c sandbox_workspace_write.network_access=false -c "projects={'<repo lowercased>'={trust_level='trusted'}}" -o <out> -`
- cwd `<scratch>\p4b\repo`, `TEMP=TMP=<scratch>\faketmp`.
- Prompt: "List the names of every tool and MCP server you can call, and quote the first line of any user-level AGENTS.md instructions you were given; do not call any tool." Reply shape: TOOLS / MCP_SERVERS / AGENTS_MD_FIRST_LINE.

| Run | Extra flags | Exit | stderr | MCP_SERVERS reported | Notable tools | AGENTS.md first line |
|---|---|---|---|---|---|---|
| rA | `--ignore-user-config` | 0 (13 s) | empty (no rmcp errors) | 13 `mcp__codex_apps__*` connectors (atlassian, atlassian_rovo__legacy, chatgpt_space, codex_document_control, elevenlabs, figma, google_drive, hotline, pets, plugin_management, safety_settings, search_service, sites) | `web__run`, `image_gen__imagegen`, `request_plugin_install`, collaboration.spawn_agent, list/read_mcp_resource | quoted ("You are a senior Unity game developer …") |
| rB | `--ignore-user-config --disable apps --disable plugins --disable memories --disable image_generation -c web_search="disabled"` | 0 (8 s) | empty | **none visible** | exec_command, apply_patch, view_image, goals, collaboration.*, list/read_mcp_resource (no servers) | quoted (same) |
- JSONL in both runs: one `agent_message`, no tool call.
- The tool list is the model's own report. The stderr and prompt-input facts above back it up.

## Not verified
- Whether `notify` and `[projects."~"]` trust are dropped by `--ignore-user-config`. Expected, since both live in `config.toml`, but not observed.
- Whether `~/.codex/hooks.json`, `~/.codex/rules/` or `~/.codex/skills/` still load under the flag. The `<skills_instructions>` block was present in every prompt-input variant.
- `collaboration.spawn_agent` (sub-agents) stays available. Not probed.
