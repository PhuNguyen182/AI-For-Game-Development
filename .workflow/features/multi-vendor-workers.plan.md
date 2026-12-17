# Multi-vendor workers: Claude lead + Codex (+ optional Antigravity) workers

## Context
- The framework (`.claude/`: 27 agents, 73 skills, 4 rules, 15 hooks, 2 workflows, 1 output style) is Claude-only.
- Goal: move Editor-free implementation and reading-heavy work to other vendors, picked by task class and live quota, to save Claude Max quota without weakening gates or security.
- Main GD decisions (2026-11-30): Claude is always the lead. `.claude/` stays the source of truth and vendor files are generated from it. Subscriptions are Claude Max and ChatGPT Pro; there is no Google plan.
- Size: L (project-wide architecture change) → built via `/feature` after approval. `docs/multi-agent-setup.md` gets rewritten to match.

## Vendor facts that shape the design (research 2026-11-30, sources in the research return)
| | Codex CLI 0.172 | Antigravity CLI `agy` 1.5.16 | Gemini CLI |
|---|---|---|---|
| Instructions | `AGENTS.md` root→cwd, 32 KiB total | `AGENTS.md` + `.agents/rules/*.md`, 24,000 B/file | **dropped**: no consumer plans since 2026-06-18 |
| Skills | `.agents/skills/` (Agent Skills std) | `.agents/skills/` (same std) | — |
| Subagents | `.codex/agents/*.toml`, no per-tool allowlist | `.agents/agents/*.md`, `tools` list, model `flash`/`pro` | — |
| Hooks | Claude-shaped JSON (`tool_name`, `tool_input.command`, exit 2), `.codex/hooks.json`, needs one-time `/hooks` trust, no project-dir env (use `cwd`) | camelCase (`toolCall.name`, `args.CommandLine`), stdout `decision`, `.agents/hooks.json`, no SubagentStop | — |
| Permissions | sandbox `read-only`/`workspace-write`, `.codex/rules/*.rules` (Starlark), path profiles (beta) | global `settings.json` only, so no project-level file | — |
| Headless | `codex exec --json -o --output-schema`, `-m`, resume | `agy -p --output-format json --json-schema --agent --model`; prompts it cannot show are soft-denied and it still exits 0 | — |
| Quota | Pro: no 5 h cap at present (weekly may apply); `/status` | free tier: weekly refresh, numbers unpublished; `/usage` | — |

Effect: one generated `AGENTS.md` and one `.agents/skills/` serve both Codex and Antigravity. `--output-schema` / `--json-schema` enforce the return envelope mechanically.

## Core decision: port the worker surface only
An external worker receives a brief, works in a lane A git worktree (no Editor; the `editor-lock` hook already blocks Unity calls from worktrees), and returns the `agent-protocol` envelope. It needs the shared rules, one role prompt, the role's skills and the envelope. It never needs routing, CP gates, records writes, `AskUserQuestion`, Workflow JS or the output style. That is about 30% of the layer.

## 1. Keep as-is, shared by all vendors
| Item | Why it works unchanged |
|---|---|
| `skills/*/scripts/*.py` (records, bugs, mem, simulate) | plain Python CLIs; workers may only read (`mem q`); the main session stays the only writer |
| `.workflow/` state | plain files |
| Hook logic: `secret-scan.ps1`, `pre-commit.ps1`, `pre-push.ps1`, `git-guard.ps1`, `secret-patterns.txt` | reused by the git-native hooks and the vendor hook adapters |
| ~50 knowledge skills (`csharp-standards`, `core-determinism`, `core-tests-without-unity`, `unity-test-framework`, `git-commit`, `qa-standards`…) | already Agent Skills format; all under 300 lines; descriptions under 1,024 chars |
| `rules/csharp.md`, agent role bodies | plain engineering text |

## 2. Edit in place (Claude behaviour unchanged)
| File | Change |
|---|---|
| `rules/core.md` | move Language (code/docs line), Truth, Security and the commit line into new `rules/shared.md`. core.md keeps Main GD, Tools ladder, Memory. Claude loads both, so nothing is lost. |
| `rules/routing.md` → Dispatch + Stop rule | add Vendor routing (§5). External workers: lane A only. Gate agents on a gate path stay Claude. A `Blocked: vendor exhausted` return is not an attempt. |
| `skills/agent-protocol/SKILL.md` | make the on-arrival lines tool-neutral ("with a shell" instead of Claude tool names). Add a JSON form of the envelope for `--output-schema`. |
| `hooks/common.ps1` | input adapter: project root = `CLAUDE_PROJECT_DIR` ?? stdin `cwd` ?? `workspacePaths[0]`. Normalise Claude/Codex snake_case and Antigravity camelCase to one object. Emit block as exit 2 or as `decision: deny` per vendor. |
| `tools/framework-sync.ps1` | after syncing `.claude/`, run the generator in the target (its own `CLAUDE.md` table differs per game). Set `core.hooksPath .githooks`. |
| `skills/verify-layer` | add checks: generated files match a fresh generation (hash). Exported skills and AGENTS.md contain no Claude-only primitive (`AskUserQuestion`, `Workflow`, `SubagentStop`, `mcp__`). AGENTS.md under 24,000 B. |
| `.claude/skills/new-project/references/claude-md-template.md` | no change; AGENTS.md takes its table from the game's CLAUDE.md |

## 3. New files
| File | Purpose |
|---|---|
| `.claude/vendors/vendors.json` | data only: vendors, model tier map, role eligibility, task-class preference order, export list of skills |
| `.claude/tools/vendor-sync.ps1` | deterministic generator: `AGENTS.md` = CLAUDE.md table + `rules/shared.md` + `rules/csharp.md` + envelope (~10 KB). It also copies exported skills to `.agents/skills/` with Claude-only frontmatter keys stripped, and writes `.codex/agents/<role>.toml` (`name`, `description`, `developer_instructions` = role body + envelope, `model`, `model_reasoning_effort` from `vendors.json`), `.agents/agents/<role>.md` (agy roles, `tools` mapped from Claude tool names), `.codex/rules/framework.rules`, `.codex/hooks.json` and `.agents/hooks.json`. Own script rather than rulesync/Codex `/import`: it needs filtering and must work in framework-sync and verify-layer. Run `/import` once in the pilot only to compare. |
| `.claude/tools/dispatch-external.ps1` | 1. creates the worktree from the feature base. 2. Builds the prompt from the role body, its `skills:` list and the brief. 3. Runs `codex exec --sandbox (read-only\|workspace-write) -m <tier> --json --output-schema` or `agy -p --agent <role> --json-schema`. 4. Validates the envelope. 5. Runs the secret scan on the worktree diff. 6. Detects usage-limit errors and updates vendor status. 7. Prints the envelope. |
| `.claude/agents/external-worker.md` | thin Claude proxy (haiku, Bash/PowerShell only) that runs the dispatcher and returns the envelope verbatim. It is an Agent dispatch, so `round-cap` (dispatch/count), `editor-lock`, `advisory-capture` and `SubagentStop` all fire unchanged and can run in parallel. |
| `.githooks/pre-commit`, `.githooks/pre-push` | call the existing ps1 checks, so the secret and `.meta` checks hold for every vendor and for humans. Today they only fire on Claude tool calls. |
| `.workflow/vendor-status.json` (gitignored) | `{vendor: {state, reset_at, source}}` |
| Generated and tracked: `AGENTS.md`, `.agents/skills/*`, `.agents/agents/*`, `.agents/hooks.json`, `.codex/hooks.json`, `.codex/rules/framework.rules` | tracked so a worktree contains them; header line "generated, edit `.claude/`" |

## 4. Claude-only, never ported
- `AskUserQuestion`, every CP gate.
- The skills `/feature`, `/fix`, `/review`, `/qa`, `/design`, `/decide`, `/monet`, `/release`, `/new-project`, `/plan-game` and `/product-review`.
- `workflows/*.js`, `output-styles/`, `settings.json` itself.
- Hooks: `round-cap`, `editor-lock`, `advisory-capture`, `memory-capture`, `log-triage-scan`, `search-guard`, `verify-on-edit`.
- Gate agents (`code-reviewer`, `security-reviewer`, `qa-lead`) on a gate path.
- All Editor-holding roles.
- `codex-plugin-cc` is not needed for dispatch: the proxy replaces `/codex:rescue` and keeps envelope, worktree and round-cap. Optional later: `/codex:adversarial-review` as an extra read, after `security-reviewer` checks the plugin. Never enable its Stop review-gate, which drains quota and duplicates the Claude gates.

## Role eligibility (from agent frontmatter: model, Unity tools, write tools)
| Vendor | Roles | Why |
|---|---|---|
| Claude only | lead; `code-reviewer`/`security-reviewer`/`qa-lead` gates; Editor holders (gameplay, ui, playtest, perf-qa, unity-perf, qa-automation, technical-artist, rd, build-release); advisers; `cto`; `technical-architect` | Editor lock, gate rule, decisions |
| Codex | `csharp-engineer` (Core + `dotnet test` mirror), `backend-engineer`, `sdk-platform-engineer`, `ci-cd-engineer`, `netcode-engineer` (M only), second-opinion code read (advisory, never the gate) | Editor-free writers; Pro has no 5 h cap |
| Antigravity free (optional) | `researcher`, `log-triage` on redacted input, screenshot vs mockup, long docs reading | read-only; weekly free quota |

## Model equivalence (research 2026-11-30; AA = Artificial Analysis Intelligence Index)
The real cost is subscription quota, not API price: Claude Max and ChatGPT Pro are flat (Pro has no 5 h cap at present), and Antigravity free has weekly quota with Hydrogen as the only model left. API prices are listed only to show relative weight.

| Claude tier (agent `model:`) | Codex `model` + `model_reasoning_effort` | Antigravity (free tier) | API $/MTok in/out (Claude · OpenAI · Google) | Evidence | Confidence |
|---|---|---|---|---|---|
| `fable` (Fable 5.2) | `gpt-6.2-astra`, `xhigh` (`max` for root cause) | — (Neon needs a paid plan) | 8/40 · 8/40 · 3/15 | AA Fable 65, Astra 62, Neon 62 | Medium |
| `opus` (Opus 5.5) | `gpt-6.2-sol`, `high` (`xhigh` for netcode) | — (Carbon needs a paid plan) | 4/20 · 2/10 · 2/10 | AA Carbon 60, Opus 59, Sol 57; Terminal-Bench 2.1 Opus 87.6 vs GPT-6 Astra 87.3 | Medium |
| `sonnet` (Sonnet 5.5) | `gpt-6.2-sol`, `medium` (saver: `gpt-6.1-terra`, `high`) | `gemini-4-hydrogen` | 2/10 · 2/10 (Terra 1/5) · 1.5/7.5 | AA Sol 57, Sonnet 55, Hydrogen 54, Terra 51 | Medium-low |
| `haiku` (Haiku 5.5) | `gpt-6-luna`, `high` | — (no clean match) | 0.1/0.5 · 0.1/0.5 · 0.3/2.5 | AA Haiku 37, Luna 28 → Luna is weaker, so raise its effort | Low |

### Per-role mapping for eligible roles (written into the generated sub-agent files)
| Role (Claude `model:`) | Codex file `.codex/agents/<role>.toml` | Antigravity file `.agents/agents/<role>.md` | Constraint |
|---|---|---|---|
| `csharp-engineer` (sonnet) | `gpt-6.2-sol` / `medium` | — | |
| `ci-cd-engineer` (sonnet) | `gpt-6.2-sol` / `medium` | — | writes only, never runs |
| `backend-engineer` (opus) | `gpt-6.2-sol` / `high` | — | risk flag (save migration, IAP ledger) → Claude |
| `sdk-platform-engineer` (opus) | `gpt-6.2-sol` / `high` | — | risk flag (IAP, signing, PII) → Claude |
| `netcode-engineer` (opus) | `gpt-6.2-sol` / `xhigh` | — | M only; L keeps Claude `fable` |
| `researcher` (sonnet) | `gpt-6.2-sol` / `medium` | `model: inherit` + `agy --model gemini-4-hydrogen` | read-only sandbox |
| `log-triage` (haiku) | `gpt-6-luna` / `high` | — | redacted input only; pilot compares with Claude haiku before adoption |
| second-opinion code read (advisory) | `gpt-6.2-astra` / `high` | — | never replaces the `code-reviewer` gate |

### Rules this adds
- `vendors.json` holds the tier map as data: `{"tiers": {"sonnet": {"codex": {"model": "gpt-6.2-sol", "effort": "medium"}, "antigravity": {"model": "gemini-4-hydrogen"}}, …}, "roles": {"<role>": {"vendors": [...], "override": {...}}}}`. The generator and the dispatcher (`codex exec -m … -c model_reasoning_effort=…`) read the same entry, so the sub-agent files and the headless calls cannot drift apart.
- The frontmatter `model:` in `.claude/agents/*.md` stays the anchor. A role-level `override` covers the cases above. A model change edits `vendors.json` only.
- Gate agents keep the routing.md rule "never below frontmatter model on a gate path": none of them maps to another vendor.
- Antigravity's sub-agent `model:` only accepts `inherit`/`flash`/`pro`, and no doc says what `flash`/`pro` resolve to. The file therefore uses `inherit` and the dispatcher passes the exact id from `agy models`.
- Pilot: check every id with `codex exec -m <id>` and `agy models` on your accounts. Run the same 3 `csharp-engineer` tasks on Claude Sonnet 5.5, `gpt-6.2-sol` medium and `gpt-6.1-terra` high, and score them on review findings, `dotnet test` passing and attempts used. Fix the map from that result, not from benchmark tables.
- A deprecation (e.g. `gemini-4-argon` was removed today) breaks a pinned id. The dispatcher treats "model not found" as `Blocked: model retired` and tells the main GD; it never falls back to another model silently.

## 5. Vendor routing (quota-aware)
- `vendors.json` per task class lists vendors in order, e.g. `core-impl: [codex, claude]`, `research: [antigravity, claude]`, `gate: [claude]`.
- The dispatcher skips a vendor whose state is `exhausted` until `reset_at`. A usage-limit `error` event marks it and returns `Blocked: vendor exhausted`. The lead re-dispatches to the next vendor in the same worktree (details §5c). This is not an attempt.
- Claude saver mode, for when Claude quota runs low: the lead sends every eligible implementation task to Codex and keeps planning, review and gates. Trigger: the main GD sets `claude.state` with a one-line command. Automatic detection from Claude Code's statusline rate-limit fields is a pilot item, because it has not been verified.
- Cross-vendor review is a gain: Codex-written code goes through the Claude `code-reviewer`, so author ≠ reviewer by model family.

## 5b. Exchange protocol: assign → receive → execute → report
Hub and spoke: workers never talk to each other or to the main GD. Everything goes through the lead and the disk.

```
Main GD ──request──▶ Claude lead (main session)
                       │ 1 route + size; pick role + vendor (vendors.json, vendor-status.json)
                       │ 2 /feature lane A: create worktree (main session writes registry)
                       │ 3 Write brief file .workflow/briefs/<slug>/<role>-a<n>.md
                       │ 4 Agent(external-worker, prompt = full brief + "Brief-file: <path>")
                       │     └─ hooks: round-cap dispatch (reads Feature:/Bug: markers), editor-lock (no hold)
                       ▼
              external-worker (Claude haiku proxy)
                       │ 5 pwsh dispatch-external.ps1 -BriefFile -Vendor -Role -Worktree
                       ▼
              dispatch-external.ps1 (deterministic, no LLM)
                       │ 6 pre: vendor exhausted? model id known? worktree clean?
                       │ 7 prompt = role body + skill names + brief → stdin (never a built shell string)
                       │ 8 codex exec --cd <wt> --sandbox workspace-write -m <id> -c model_reasoning_effort=<e>
                       │        --json --output-schema envelope.schema.json -o result.json -
                       │   (agy: agy -p --agent <role> --model <id> --output-format json --json-schema ...)
                       ▼
              Codex / Antigravity worker (inside the worktree)
                       │ 9 auto-loads AGENTS.md + .agents/skills; reads brief, feature docs; edits code;
                       │   runs the brief's test command (dotnet test); cannot commit or push (.git read-only, no network)
                       │10 final answer = JSON envelope matching the schema
                       ▼
              dispatch-external.ps1 post-checks
                       │11 schema valid · `Changed` == real `git status` of the worktree · paths in scope
                       │   · secret scan of the diff · re-run the brief's test command itself
                       │   · usage-limit / model-not-found events → vendor-status + Blocked
                       │12 render the agent-protocol text envelope + `Vendor/Model/Session/Events` lines
                       ▼
              external-worker returns the envelope verbatim
                       │   └─ SubagentStop hooks: round-cap count, editor-lock release (no-op)
                       ▼
Claude lead           13 reads envelope like any Claude agent:
                       │   Done → main-session compile/test check → lane A commit → Claude code-reviewer gate
                       │   Partial/Failed → attempt counted → retry: `codex exec resume <session>` with the new cause
                       │   Blocked vendor exhausted → next vendor in chain, same worktree, no attempt (§5c)
                       │   Needs-decision → AskUserQuestion to the main GD → resume the worker with the answer
                       │14 review findings → resume the same worker session with the findings list (cheaper than a fresh run)
                       ▼
Main GD ◀──reply / CP gate── Claude lead (feature log row notes vendor + model)
```

### Contract details
- **Brief:** the routing.md brief (goal, acceptance criteria, size + flag, profile, `Feature:`/`Bug:` line, files in scope, earlier outputs, `mem q` hits). It adds `Vendor:`, `Role:`, `Worktree:`, `Base:` and `Attempt: n/budget`. The same text goes to the file (for the worker) and into the Agent prompt (so the hooks can see the markers).
- **Envelope schema:** `.claude/vendors/envelope.schema.json` uses the agent-protocol fields as JSON (`status` enum, `summary`, `changed[]`, `verified[]`, `not_verified[]`, `attempts`, `assumptions[]`, `limitations[]`, `out_of_scope[]`, `needs_main_gd`, `next`).
- **Truth checks** (core.md "never claim a test that did not run"): the dispatcher does not trust `verified`. It re-runs the test command and diffs `changed` against the real worktree. A mismatch downgrades the result to `Partial`, stating the mismatch.
- **No questions from workers:** headless Codex has no `request_user_input`, and agy soft-denies its prompts. The role prompt says: never ask; return `Blocked` or `Needs-decision`.
- **Parallelism:** the lead sends several `external-worker` calls in one message, one worktree each. `vendors.json` `max_parallel` per vendor starts at 2.
- **Raw logs:** the vendor's JSONL events go to `.workflow/evidence/<slug>/attempt-<n>/<vendor>-events.jsonl`. They stay local and are refused by pre-commit, like other raw logs.
- **Pilot risks:**
  - The proxy's shell call is capped at 10 min. A longer run makes the dispatcher run in the background, and the proxy waits on its exit file.
  - `dotnet restore` needs network, so restore before dispatch or allow `nuget.org` in a Codex permission profile.
  - Stdin prompts (`codex exec -`, `agy -p` from stdin) are unverified.

## 5c. Quota failover: switch vendor, fall back to Claude, switch back
Principle: the dispatcher detects and reports; the lead switches. Only the main session can write the registry, open or keep worktrees, and spawn Claude agents, so every switch passes through the lead. From the main GD's side it is automatic: the lead states it in one line and does not ask.

### Detection
| Vendor | Signal | Reset time |
|---|---|---|
| Codex | `--json` `error` / `turn.failed` event or exit code, matched against `limit_patterns.codex` (usage limit, rate limit, 429; exact text captured in the pilot) | parsed from the message ("try again at …"); none → `cooldown_minutes.codex` (60) |
| Antigravity | JSON error output matched against `limit_patterns.antigravity`. A soft-denied prompt with exit 0 is **not** a quota signal: the schema check catches it as `Failed` | parsed, else `cooldown_minutes.antigravity` (1440, weekly quota) |
| Model retired | "model not found" / unknown model | none: `Blocked: model retired`, main GD edits `vendors.json` |
| Claude (lead) | statusline script writes `claude.used_pct` (5 h and weekly) into `vendor-status.json` (field unverified, pilot); fallback: main GD sets the mode by command | from the statusline |

`vendor-status.json` sits in the main checkout's `.workflow/`; a worktree resolves it like `bugs.py` does. Writes are atomic (temp + rename), and the later `reset_at` wins when two parallel workers hit the limit at once.

### Fallback chains (data in `vendors.json`)
```json
"chains": {
  "core-impl": [
    {"vendor": "codex"},
    {"vendor": "claude"},
    {"vendor": "codex", "model": "gpt-6.1-terra", "effort": "high", "downgrade": true}
  ],
  "research": [{"vendor": "antigravity"}, {"vendor": "codex"}, {"vendor": "claude"}],
  "gate":     [{"vendor": "claude"}]
},
"auto_downgrade": false,
"claude_saver": {"enter_pct": 70, "stop_pct": 90}
```
- An entry without `model` uses the role's tier map. It is the **same tier** on another vendor, so switching to it is automatic.
- `vendor: claude` = the normal Agent dispatch of the role with its frontmatter model. This is the existing path, with every hook and gate in place.
- A `downgrade: true` entry (lower tier) is reached only after every same-tier entry is exhausted. With `auto_downgrade: false` the lead asks the main GD first: one `AskUserQuestion`, wait for reset recommended.
- There is never a silent tier drop, and gates never leave Claude.

### Sequence when a worker hits its quota mid-task
1. The dispatcher sees the limit signal, writes `{state: exhausted, reset_at}` and snapshots the partial diff to `.workflow/evidence/<slug>/attempt-<n>/partial.patch`.
2. It returns `Status: Blocked`, `Summary: vendor exhausted until <time>`, `Changed: <real git status>` and `Next-vendor: <next ok entry in the chain>`.
3. The lead counts no attempt and no round (routing.md Stop rule addition), then re-dispatches to `Next-vendor` **in the same worktree**. The brief adds `Partial state from <vendor>: <changed list> — review before building on it`, so the work is kept. Session context cannot cross vendors; only the files do.
4. If the next entry is `claude`, it is a normal `csharp-engineer` Agent call, not the proxy.
5. All chain entries exhausted or needing a downgrade → `Blocked` to the main GD with each vendor's reset time. No retry loop (same rule as a refused Editor lock).

### Switching back
- Lazy: on each dispatch decision, a vendor whose `reset_at` has passed reads as `ok` again. There is no probe call, because probing spends quota.
- A task already moved keeps its new vendor until it closes, with no mid-task flip-back. Only new tasks and new attempts use the first `ok` entry again.

### Claude's own quota (the lead cannot be replaced, by main GD decision)
| `claude.used_pct` | Lead behaviour |
|---|---|
| < 70 | normal routing |
| ≥ 70 (saver) | every eligible role goes to Codex first even where the chain lists Claude first; Claude spends on lead work, Claude-only roles and gates; shorter briefs |
| ≥ 90 (stop) | finish the current step and start no new dispatch; save state (`records.py feature update` with `next_step`, `save-workmemory`); tell the main GD the reset time. Outside the framework the main GD may run S work in Codex directly (it reads AGENTS.md). That work has no gate, so any of it brought back gets a `limitations` row "not reviewed". |

### Log
- Each switch adds one feature `log` row (vendor, model, reason, reset time) and one line in the reply. Example: `csharp-engineer a2: Codex exhausted until 14:00 → Claude Sonnet, same worktree`.

## 5d. Records (CSV, jsonl, db): what stays, what changes
Principle unchanged: the main session is the only writer (`records` skill). External workers never write a record. They propose through the envelope, and the lead writes after reading it, exactly as with a Claude agent.

### Unchanged
| Store | Writer | Why it still works |
|---|---|---|
| `features.jsonl` registry (`cp`, `next_step`, rounds, `worktrees`) | main session via `records.py feature …` | the lead does every state move; the vendor is invisible to it |
| feature CSVs `tests`, `decisions`, `limitations` | main session via `records.py csv add\|update` | same fields; source = envelope |
| `bugs.jsonl` / `bugs.db` | main session via `bugs.py` | a worker's `Fixes:` line is read the same way |
| `backlog`, `debt`, `fwbacklog` jsonl + `records.db` cache | main session | not touched by workers |
| `ledger.db` (hook-counted rounds) | `round-cap.ps1` on SubagentStop | the proxy is a Claude subagent and returns the envelope verbatim, so count/dispatch see the same text and markers |
| advisory store (`adv.py`) | `advisory-capture.ps1` | advisers stay Claude. A researcher sent to Antigravity with an `Advisory-Thread:` line is still captured, because the hook matches the brief line, not the agent name. |
| evidence `.workflow/evidence/<slug>/attempt-<n>/` | as lane A today | the dispatcher adds the vendor events JSONL there (local only, refused by pre-commit like other raw logs) |

### Changes
1. **`log.csv` gets a `vendor` column**, e.g. `claude:sonnet` or `codex:gpt-6.2-sol/medium`. `records.py` owns the CSV, so the change touches the schema in `records.py` and `references/schema.md`, a migration that fills existing rows with `claude:<frontmatter model>`, and tests. The pilot comparison needs it as a queryable column; packing it into the `agent` cell would break queries.
2. **A quota switch writes one `log` row:** `agent` = role, `vendor` = the exhausted vendor, `changed` = partial diff paths, `verified` = none, `attempts` = `0 (quota)`, `limitations` = `exhausted until <time>`. No round, no attempt.
3. **A main-GD-approved tier downgrade** is a `decisions` row, kind `vendor-downgrade`.
4. **Work the main GD ran in Codex outside the framework** and later brought in gets a `limitations` row "not reviewed".
5. **New guard:** a worker diff that touches `.workflow/` (tracked journals exist in the worktree) is refused by the dispatcher post-check and by a Codex permission-profile write deny. Lane commits already exclude `.workflow/`.
6. **New operational state, not a record:** `.workflow/vendor-status.json` is gitignored and not journaled, like `editor.lock`.

### Gap accepted by design
- `memory-capture` only reads Claude transcripts, so Codex/agy reasoning never reaches the Zero-Mem T store. Only the envelope does, through the proxy's transcript. Lessons still go in through the lead's `mem add`. A converter from Codex JSONL to `mem capture` is a backlog item, not in scope.

## 6. Security gaps and their mitigations
- Codex/agy cannot load `settings.json` denies. A fresh worktree holds only tracked files, so ignored `.env`/keystores are absent. Read-only roles run `--sandbox read-only`. Codex gets `.codex/rules` for force-push, `reset --hard` and xerj feedback/share/init.
- Codex sandbox has no network by default, so it cannot push. Neither vendor commits: the main session commits lane A per `/feature`.
- Raw logs, PII and Editor session files (`Temp/`, `Library/`…) are never sent to any vendor. `log-triage` input is redacted first.
- Hooks inside workers are defence in depth. The hard checks are the dispatcher's diff scan plus the git-native pre-commit.

## Phases
1. **Pilot (1 week):** Claude + Codex, `csharp-engineer` tasks only. Run the same task on both and compare. Confirm the tier map, Codex hook trust in `exec`, and the statusline quota field.
2. **Shared core:** `rules/shared.md`, `vendors.json`, generator → `AGENTS.md` + `.agents/skills`, git-native hooks, verify-layer checks.
3. **Codex worker:** dispatcher, `external-worker` proxy, `common.ps1` adapter, `.codex/` files, routing rules.
4. **Antigravity scout (optional):** `.agents/agents/*`, `.agents/hooks.json`, read-only roles on the free tier.

## Verification
- `pwsh -NoProfile -File .claude/hooks/tests/run.ps1`, with new cases for `common.ps1` (Claude, Codex and agy stdin shapes → same verdict) and for the dispatcher (envelope parse, usage-limit mark, a secret in the diff is refused).
- `/verify-layer` after each `.claude/` change; a hand edit to a generated file must fail it.
- `skills-ref validate .agents/skills` (Agent Skills validator) on the export.
- End-to-end: one real `csharp-engineer` task → `external-worker` → Codex in a lane A worktree. Check that `dotnet test` passes, the diff scan is clean, the Claude `code-reviewer` gate passes and `round-cap` counted the dispatch.
- A faked usage-limit output marks Codex exhausted and the next dispatch goes to Claude.
- `framework-sync.ps1 -DryRun` into a game project shows the generated files built from that project's CLAUDE.md.
