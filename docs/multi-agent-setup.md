# Multi-vendor workers: Claude lead, Codex workers

Operator guide for the `multi-vendor-workers` feature. Readers: the main GD and engineers who maintain this framework.
Sources: `.workflow/features/multi-vendor-workers.spec.md` (rev 2 + 2.1), its `decisions.csv` (D-001..D-020) and
`limitations.csv` (LIM-001..LIM-005), the T0 probe reports in `.workflow/evidence/multi-vendor-workers/attempt-1/`, and
the code under `.claude/`.

## 1. Overview

Claude Code stays the only lead (D-001). It routes, gates, writes records, owns worktrees, applies results and commits.
An **Editor-free implementer step** (pure C# Core, CI scripts, backend or SDK code without the Editor, framework scripts)
can go to an **OpenAI Codex worker** instead of a Claude agent. The worker runs headless (`codex exec`) in its own git
worktree and returns the same `agent-protocol` envelope a Claude agent returns, so routing, gates and the stop rule work
unchanged. The goal is to save Claude quota without weakening gates or security. Antigravity workers are deferred to a
follow-up feature (LIM-001); Gemini CLI was dropped (D-003).

## 2. What is verified

Everything below is built in code unless marked not built. How far each part is proven:

| Level | Covers |
|---|---|
| Live probes (T0, real `codex-cli 0.172.0` on Windows 11) | stdin prompt + `--output-schema`; hooks firing under `exec` and the JSON deny; `.codex/rules` enforced at run time; no network and no `git commit` in a worktree sandbox; read deny via `codex sandbox`; the user-config flags; the logged-out (401) and model-missing shapes |
| Fixture tests (VS and HK suites, fake codex, temp repos) | dispatcher outcome order, routing, vendor status, argv, protected paths, attach/timeout; `lane-worktree.ps1` apply and stray checks; `framework-sync.ps1` vendor files and `core.hooksPath` cases (T6b); the auto saver toggle and status line (T10, fake HOME and fixture status-line JSON) |
| **Not live-verified yet (W5 pending)** | a real end-to-end dispatch (C# temp repo, and one framework task); Claude taking over in the same worktree; review rework via `Resume-session:`; Codex hooks inside a real dispatch (AC24); the read deny on main-checkout Editor caches and single files (D-020); the saving measure on real data. Also never run live: `framework-sync.ps1` on a real game project, and the auto toggle under a real Claude Code status line |
| **Never triggered live** | the Codex usage-limit event: its patterns come from strings in the Codex binary (probe P-d) |

## 3. Setup (once per machine)

| Step | Command | Notes |
|---|---|---|
| PowerShell 7 | `pwsh --version` | The dispatcher, `lane-worktree.ps1` and `vendor-sync.ps1` need pwsh 7. |
| Install Codex CLI | `npm i -g @openai/codex` | The OpenAI standalone installer works too (the probes ran on it). Tested version: `codex-cli 0.172.0`. |
| Log in | `codex login` | Uses your ChatGPT subscription. No API key; nothing goes into the repo. |
| Check | `codex login status` | Exit 0, `Logged in using ChatGPT`. The dispatcher runs the same check before every run. |
| Hook trust | nothing | Handled per run (D-015). **Never run `codex exec --trust`**: it writes your personal `~/.codex/config.toml`. |
| Status | `pwsh -NoProfile -File .claude/tools/dispatch-external.ps1 -Status` | `claude: ok`, `codex: ok` |

Hook trust detail (D-015, probe P2): Codex runs project hooks headless only when the project is trusted and the hooks
are trusted. Each dispatch passes `-c "projects={'<main checkout, lowercased>'={trust_level='trusted'}}"` and
`--dangerously-bypass-hook-trust`, and only after `vendor-sync.ps1 -Check` exits 0 (the generated hooks are unmodified).
The inline table lives only in that one process; nothing is written to your config.

## 4. What lives where

Rule: **edit `.claude/`, then run `pwsh -NoProfile -File .claude/tools/vendor-sync.ps1`, then `/verify-layer`.** Never
hand-edit a generated file: `vendor-sync.ps1 -Check` and `/verify-layer` fail on it.

| Kind | Files | Read by |
|---|---|---|
| Shared source (vendor-neutral) | `.claude/rules/shared.md`, `.claude/rules/csharp.md`, `.claude/vendors/` (`vendors.json`, `envelope.schema.json`, `worker-rules.md`, `roles/general-purpose.md`, `githooks/*`), exported skills (`agent-protocol`, `csharp-standards`), hook logic (`.claude/hooks/common.ps1`, `vendor-hook.ps1`, `pre-commit.ps1`, `pre-push.ps1`, `secret-scan.ps1`, `git-guard.ps1`) | Claude directly; Codex through the generated copies |
| Claude-only | `.claude/rules/core.md`, `routing.md`, `style.md`, every other agent and skill, workflows, settings. Routing, CP gates, records writes, worktree lifecycle, apply-back, commits, `AskUserQuestion`, gates, Editor steps, advisers, `cto`, `technical-architect` | Claude |
| Generated, tracked | `AGENTS.md`, `.agents/skills/**`, `.agents/generated.json` (hash manifest), `.codex/agents/*.toml`, `.codex/rules/framework.rules`, `.codex/hooks.json`, `.githooks/*` | Codex, git |
| Local, gitignored | `.workflow/vendor-status.json`, `.workflow/runs/`, `.workflow/briefs/`, raw run files under `.workflow/evidence/**` (`*.jsonl`, `*.json`, `*.patch`, `*.log`, `*.txt`), `.claude/worktrees/<slug>-<task>-a<n>/` (created by `lane-worktree.ps1 -New`), `.tmp-codex/` | the main session |

- `AGENTS.md` holds: Project (from `CLAUDE.md`), Shared rules, C#, Worker rules, Return envelope. Limit 24,000 B (now about 9.8 KB).
- Claude Code does not load `AGENTS.md` when a `CLAUDE.md` exists (probe P-c), so Claude never reads the rules twice.
- Codex loads `.codex/` (hooks, rules) from the **main checkout root**, even for a run in a linked worktree (probe P4). A worker's edit to `.codex/` in its worktree has no effect on its own run.

## 5. Roles and model tiers

Source: `.claude/vendors/vendors.json`. A role's tier is its agent `model:` frontmatter, or the explicit `tier`.

| Role | Codex | Tier → Codex model/effort | Chain | Limit |
|---|---|---|---|---|
| `csharp-engineer` | yes | sonnet → `gpt-6.2-sol/medium` | `core-impl` | — |
| `ci-cd-engineer` | yes | sonnet → `gpt-6.2-sol/medium` | `core-impl` | — |
| `backend-engineer` | yes | opus → `gpt-6.2-sol/high` | `core-impl` | risk flag → Claude |
| `sdk-platform-engineer` | yes | opus → `gpt-6.2-sol/high` | `core-impl` | risk flag → Claude |
| `netcode-engineer` | yes | opus, effort override → `gpt-6.2-sol/xhigh` | `core-impl` | Size L → Claude |
| `general-purpose` (framework work; role body `.claude/vendors/roles/general-purpose.md`) | yes | sonnet → `gpt-6.2-sol/medium` | `framework-impl` | — |
| `researcher`, `log-triage` | no | — | `research` | off until the D-007 comparison |
| `code-reviewer`, `security-reviewer`, `qa-lead` | never | — | `gate` | gates stay on Claude |
| Editor roles (`gameplay-engineer`, `ui-engineer`, `technical-artist`, `unity-performance-engineer`, `qa-automation-engineer`, `playtest-tester`, `performance-qa-engineer`, `build-release-engineer`, `rd-engineer`), advisers, `cto`, `technical-architect` | never | — | — | `/verify-layer` fails if `vendors.json` enables one |

Tier map: fable → `gpt-6.2-astra/xhigh`, opus → `gpt-6.2-sol/high`, sonnet → `gpt-6.2-sol/medium`, haiku →
`gpt-6-luna/high`. **This map is unconfirmed.** A one-week comparison after the feature closes (D-007, S work editing
`vendors.json` only) settles it.

## 6. Dispatch flow

```
main session (Claude lead)
  1. dispatch-external.ps1 -Route ...        -> "Route: codex gpt-6.2-sol/medium - core-impl chain"
  2. lane-worktree.ps1 -New ...              -> Worktree: <main>/.claude/worktrees/<slug>-<task>-a<n>, Base: <sha>
  3. brief file                              -> <main>/.workflow/briefs/<slug>/<role>-a<n>.md
  4. Agent(external-worker, brief + "Brief-file:" line)
        |
        v
external-worker (Claude haiku proxy: runs one command, returns its stdout verbatim)
        |  dispatch-external.ps1 -BriefFile <path>    (exit 3 "Running: <runId>" -> -Attach <runId>, repeat)
        v
dispatch-external.ps1
        |  pre-checks -> codex exec in the worktree (prompt on stdin) -> post-checks
        v
text envelope -> proxy -> main session
  5. serial / fix:  lane-worktree.ps1 -Apply  -> compile + test check here  (/feature step 4: commit; /fix: uncommitted)
     lane A:        commit + merge as in /feature Lanes
  6. log row: vendor = codex:<model>/<effort>
```

The proxy waits in 540 s slices, up to `total_timeout_min` (60) in total. Past that the process tree is killed:
`Failed`, `worker timed out`.

### Brief markers

The dispatcher reads these from the brief file only (`routing.md` → Dispatch).

| Marker | Example | Notes |
|---|---|---|
| `Feature:` or `Bug:` | `Feature: combat-core` · `Bug: BUG-0042` | Sets the evidence folder (`<slug>`, `bug-<n>`, else `adhoc`). |
| `Vendor:` | `codex` · `codex gpt-6.1-terra/high` | A model override must be the role's tier or a chain entry. |
| `Role:`, `Step:`, `Size:`, `Risk flag:` | `csharp-engineer`, `serial`, `M`, `no` | `Step:` is `serial`, `lanes`, `fix` or `framework`. |
| `Worktree:`, `Base:` | absolute path, sha | Both printed by `lane-worktree.ps1 -New`. |
| `Attempt:` | `1/3` | n/budget, from the stop rule. |
| `Files-in-scope:` | `Assets/_Project/Scripts/Combat/Core/, Tests/Combat.Core.Tests/` | A path outside it → `Partial`. |
| `Test-command:` (optional) | `["dotnet","test","Tests/Combat.Core.Tests"]` | JSON argv; the exe must be in `test_exes` (`dotnet`, `python`, `py`, `pwsh`, `node`). Omitted → the main-session check after apply is the only test. |
| `Resume-session:` (optional) | session id from an earlier `Session:` line | Rework to the same Codex session. |
| `Partial state from <vendor>:` (optional) | `Partial state from codex: <changed list> — review before building on it` | Needed when attempt 1 starts in a dirty worktree. |
| `Downgrade-approved:` (optional) | `D-021` | Needed for a `downgrade` chain entry. |
| `Brief-file:` | absolute path | Read by the proxy only. |

### What the dispatcher checks

Before start (any failure → `Blocked` or `Failed`, codex not started, no attempt counted):
- codex state (`off`, `exhausted`, `unavailable`); role eligibility, gate, risk and size rules;
- the worktree is a linked worktree of this main checkout, its HEAD equals `Base:`, and it is clean on attempt 1 (unless `Partial state from`);
- ignored secret-path files or Editor caches inside the worktree (refused); the same in the main checkout are added to the read deny (D-020);
- a secret anywhere in the built prompt; the `Test-command:` exe allowlist;
- `vendor-sync.ps1 -Check` (hook trust, D-015); `codex login status`; the read-deny profile; `max_parallel` = 2 live runs (`vendor busy`).

The run: `codex exec [resume <id>] --json --cd <worktree> -m <model> -c model_reasoning_effort=<e> --output-schema
.claude/vendors/envelope.schema.json -o <run>/result.json`, the `exec_args` and read-deny profile from `vendors.json`, the
hook-trust args, and `-` (prompt on stdin). Argv array only; no shell string is built from the brief. A
`dotnet restore` runs first when the test exe is `dotnet`.

After the run:
- `result.json` against the envelope schema; the claimed `changed` list against real `git status`;
- diff secret scan and forbidden files; `.workflow/` always refused; generated outputs always refused; other protected paths (`.claude/`, `.gitignore`, `.gitattributes`, `CLAUDE.md`) refused unless in `Files-in-scope:`;
- the `Test-command:` re-run on `Done`, under `codex sandbox` with the same deny profile (on the host when the sandbox cannot start the exe, such as a WindowsApps `pwsh` alias; `test.log` says where);
- the read-deny ACE on every deny path; lost → `Partial`.

The envelope adds `Vendor:`, `Model:`, `Session:`, `Events:`, `Envelope-file:`, `Next-vendor:` and `Refused:` lines.
Run files: `.workflow/evidence/<folder>/attempt-<n>/<role>-codex-<runId>/` (`context.json`, `events.jsonl`,
`stderr.txt`, `result.json`, `partial.patch`, `test.log`, `envelope.txt`). Only the envelope reaches the lead; the raw
files stay local and pre-commit refuses them.

### Apply back

`lane-worktree.ps1 -Apply -Worktree <path> -Base <sha>` writes the worktree's whole change (tracked, untracked, binary)
into the main checkout's working tree, unstaged and uncommitted. It refuses when main HEAD ≠ Base, a touched path is
dirty in the main checkout, `git apply --check` fails, or the diff holds a secret or forbidden file. It never resets. In
a Unity project, read `.workflow/editor.lock` before applying into `Assets/`; Unity makes the `.meta` files at the
compile check, and they go into the same commit.

## 7. Routing and failover

### Chains (`vendors.json`)

| Chain | Order | Used by |
|---|---|---|
| `core-impl` | codex → claude → codex `gpt-6.1-terra/high` (downgrade) | game implementer roles |
| `fix-impl` | claude → codex | any role with `-Step fix` |
| `framework-impl` | claude → codex | `general-purpose`, `-Step framework` |
| `research` | codex → claude | `researcher`, `log-triage` (both off for Codex now) |
| `gate` | claude | gate agents |

`fix-impl` and `framework-impl` start with Claude because of worktree overhead on small fixes and the hook and gate code
here (A22). Saver mode flips them (§9). Risk flag, Size-L netcode and gate rules always win over the chain.

### Vendor states (`.workflow/vendor-status.json`)

| Vendor | State | Set by | Ends |
|---|---|---|---|
| codex | `ok` | default, `-SetStatus codex=ok` | — |
| codex | `exhausted` | a usage-limit event | at `reset_at` (from "Try again at …", local time; else now + 60 min) |
| codex | `unavailable` (`auth`, `network`, `server`, `start`) | a run that failed that way | now + 60 min, or `-SetStatus codex=ok` |
| codex | `off` | `-SetStatus codex=off` | only `-SetStatus codex=ok` |
| claude | `ok`, `saver`, `stop` | `-SetStatus claude=…`, or the auto toggle (§9) | manual, or the toggle |

### Outcomes (first match wins)

| # | Condition | Envelope | Attempt counted |
|---|---|---|---|
| 1 | codex `off`, `exhausted` or `unavailable` before start | `Blocked`, `vendor off` / `vendor exhausted until <t>` / `vendor unavailable: <class> until <t>`, `Next-vendor` | no |
| 2 | Pre-start refusal (eligibility, worktree, secret in brief, stale hooks, login, read deny, vendor busy) | `Blocked`, `Refused:` | no |
| 3 | Secret, `.workflow/`, generated or unlisted protected path in the diff | `Failed`, `Refused:`, `partial.patch` saved | yes |
| 4 | Usage limit | `Blocked`, `vendor exhausted until <t>`, `Attempts: 0 (quota)` | no |
| 5 | Model missing | `Blocked`, `model retired: <id>`, `Next-vendor: none` | no |
| 6 | Auth, network, server or start failure | `Blocked`, `vendor unavailable: <class>` (`auth` → `Needs main GD: run codex login`; `start` → `install codex`) | no |
| 7 | Total timeout | `Failed`, `worker timed out` | yes |
| 8 | No valid envelope | `Failed`, `worker returned no valid envelope` | yes |
| 9 | `changed` mismatch, path outside scope, test re-run fails, read-deny ACE lost | `Partial` | yes |
| 10 | Otherwise | the worker's own status | per status |

`Blocked` for exhausted, off, unavailable, model retired or vendor busy is **neither an attempt nor a round**
(`routing.md` → Stop rule).

### Switching vendor mid-step

- **Exhausted, off or unavailable:** the main session dispatches `Next-vendor` **in the same worktree**. The brief adds `Partial state from codex: <changed list> — review before building on it`. A Claude implementer gets the `Worktree:` path (no `isolation`); the main session runs `lane-worktree.ps1 -Snapshot <file>` before and `-Stray <file>` after; any stray main-checkout path → `Partial`. *(Not live-verified: W5 LIVE-FALLBACK.)*
- **Downgrade entry** (`gpt-6.1-terra/high`): one `AskUserQuestion` first, with "wait for the reset" recommended; on yes, a `decisions` row kind `vendor-downgrade` and `Downgrade-approved: D-###` in the brief. `auto_downgrade` is `false`.
- **Nothing left:** the main GD is told each reset time. No retry loop.
- **Model retired** or **`Needs main GD: run codex login`:** the main GD is told. Never another model silently.

### Rework

A `Partial` retry or a review finding on a Codex-authored step goes back to Codex, in a **fresh worktree from the current
HEAD**, with `Resume-session: <id>` from the last `Session:` line. The dispatcher runs `codex exec resume <id>` with the
same safety flags. *Not live-verified (W5).* The planned fallback when resume fails across a changed folder (a fresh run
with the earlier envelope and findings) is **not built** yet.

## 8. Commands

All from the main checkout or one of its worktrees: `pwsh -NoProfile -File .claude/tools/<script> ...`.

| Command | Does |
|---|---|
| `dispatch-external.ps1 -Route -Role <r> -Step serial\|lanes\|fix\|framework -Size S\|M\|L -Risk yes\|no` | Prints `Route: <vendor>[ <model>/<effort>] - <reason>`, or `Route: none - <reason>`. |
| `dispatch-external.ps1 -Status` | One line per vendor: `codex: exhausted until <t>`, `codex: unavailable (auth) until <t>`, `claude: saver`. |
| `dispatch-external.ps1 -Status -Json` | **Not built** (T11 live task); exits 64 now. |
| `dispatch-external.ps1 -SetStatus claude=ok\|saver\|stop` | Claude quota mode (§9). |
| `dispatch-external.ps1 -SetStatus codex=ok\|off` | `off` blocks every Codex dispatch until `codex=ok`; `ok` also clears `exhausted` or `unavailable` early. `-ResetAt <iso>` is optional (not with `codex=off`). |
| `dispatch-external.ps1 -SetAuto on\|off` | Auto saver toggle (§9), default off. |
| `dispatch-external.ps1 -BriefFile <path> [-MaxWaitSec 540]` | One run (the proxy calls this). |
| `dispatch-external.ps1 -Attach <runId> [-MaxWaitSec 540]` | Waits for a run and prints its envelope. |
| `lane-worktree.ps1 -New -Slug <s> -Task <t> -Attempt <n> -Base <ref>` | New worktree and `lane/<s>/<t>-a<n>` branch. |
| `lane-worktree.ps1 -Apply -Worktree <path> -Base <sha>` | Apply back (§6). |
| `lane-worktree.ps1 -Snapshot <file>` · `-Stray <file>` | Stray-write check around a Claude worktree dispatch; keep `<file>` outside the repo. |
| `vendor-sync.ps1` · `-Check` · `-DryRun` | Regenerate · list stale files (exit 1) · preview. |

Exit codes: dispatcher 0 (any status), 3 (`Running:`), 64 (usage), 70 (internal); 64 and 70 still print a `Failed`
envelope. `lane-worktree.ps1`: 0, 1 (stray paths), 2 (secret scan could not run), 3 (refused), 64, 70.

## 9. Saver mode

| State | Effect |
|---|---|
| `claude=ok` | Each chain in its own order. |
| `claude=saver` | Every eligible implementer step goes to Codex first, also in `fix-impl` and `framework-impl`. |
| `claude=stop` | `-Route` returns `Route: none - claude stop`. The main session finishes the current step, saves state (`records.py feature update`, `next_step`), starts no dispatch and tells the main GD the reset time. |

Set it by hand when the Claude usage screen shows the quota running low, and set `claude=ok` after the reset.

### Auto saver toggle (D-011) — fixture-tested, not live-verified

Opt-in, **default off**. It edits one file only: the untracked `settings.local.json` under `.claude/` of the main
checkout. It never touches `~/.claude/settings.json` or the tracked `.claude/settings.json`.

| Command | Effect | Prints |
|---|---|---|
| `dispatch-external.ps1 -SetAuto on` | Adds its own `statusLine` key (this pwsh, with `-ExecutionPolicy Bypass` on Windows, running `.claude/hooks/statusline.ps1`) as the file's first member, or creates the file holding only that key; then sets `claude.auto` true in `vendor-status.json`. Every other key stays byte-equal. | `auto: on`, then `statusLine: written to …` or `already set in …` |
| `dispatch-external.ps1 -SetAuto off` | Sets `claude.auto` false and removes only its own `statusLine` key. A `statusLine` key it did not write is left as is. | `auto: off`, then `statusLine: removed from …`, `… not this tool's; left as is` or `none in …` |

`-SetAuto on` refuses, exit 64, nothing written, when:
- the file already holds a `statusLine` key that `-SetAuto` did not write (remove that key by hand first);
- the file is tracked by git, or the file or `.claude/` is a link (symlink or junction);
- the file is not a plain UTF-8 JSON object (comments, trailing text, not an object), or holds `statusLine` twice;
- `.claude/hooks/statusline.ps1` is missing.

While on:
- The status line prints one line: `<model> · 5h <x>% · week <y>% · <ok|saver|stop>`; an absent field prints `-`. Claude Code sends the 5-hour and weekly figures only on Pro/Max, after the first API response (probe P-c).
- Each refresh writes `claude` in `vendor-status.json`, but only when `claude.auto` is true and at least one window is present: `used_pct` = the larger window; `stop` at ≥ `stop_pct` (90), `saver` at ≥ `enter_pct` (70), else `ok` (`claude_saver` in `vendors.json`); `reset_at` = that window's reset time (none for `ok`). It skips the write when nothing changed and never blocks the UI: on any error it prints `-` as the state and writes nothing.
- `-SetStatus claude=…` is refused; run `-SetAuto off` first.
- Your personal status line does not show: a project `statusLine` overrides it, and the toggle does not chain it (A25).

After `-SetAuto off`, the last derived `claude` state stays (for example `saver`). Reset it with
`-SetStatus claude=ok`. While off, the script still prints its line if it runs, but writes nothing.

## 10. Measuring the saving

| Measure | How |
|---|---|
| Dispatch share | `python3 -I .claude/skills/records/scripts/records.py --root . csv render log --by vendor --feature <slug>` (or `--all`; `--json`). Prints `Vendor \| Dispatches \| Share`, grouped on the part before `:`, leaving out `main session` and `Notes` rows. |
| Per-row vendor | `log.vendor`: `claude`, `claude:sonnet`, `codex:gpt-6.2-sol/medium`. Rows without it count as `claude`. |
| Quota | Only the vendors' own usage screens show it. Write a before and an after note to a `.txt` file under `.workflow/evidence/<slug>/usage/` (gitignored, never committed). |

A dispatch share counts steps, not tokens: one Codex step can replace a long Claude step. Read it next to the usage
notes. *The first real figures come from W5.*

## 11. Security model

| Point | Guard |
|---|---|
| Prompt sent to OpenAI | Secret scan of the whole built prompt before start. Briefs never carry raw logs. Brief files are gitignored. |
| Files the worker reads | The worktree holds tracked files only; ignored secret-path files or Editor caches in it → refused. |
| Files outside the worktree | Read deny on every workspace-write run (D-016, D-017, D-020): `~/.ssh`, `~/.android`, `~/.gnupg`, `~/.aws`, `~/.codex` (missing ones skipped), the main checkout's `Library/`, `Temp/`, `Logs/`, `UserSettings/`, and each ignored secret-path or Editor-cache entry found there. Read-only roles are refused while any deny applies (`--sandbox read-only` reads outside the worktree). |
| User config | `--ignore-user-config`, `--disable apps`, `--disable plugins`, `--disable memories`, `--disable image_generation`, `-c web_search="disabled"`: no personal MCP servers, ChatGPT connectors, web search or image tool reach a worker (probe P-cfg). |
| Environment | The child env drops `CLAUDE_*`, `ANTHROPIC_*`, `*TOKEN*`, `*SECRET*`, `*PASSWORD*`, `*_KEY`; `shell_environment_policy.inherit=core`; `TEMP`/`TMP`/`TMPDIR` → `<worktree>/.tmp-codex/`, deleted after. |
| Network, git | `sandbox_workspace_write.network_access=false`; `.codex/rules/framework.rules` forbids `git push/commit/reset --hard/clean/config/worktree/remote`, `curl`, `wget`, `gh`, `codex`, `claude`, `unity` and more; the main gitdir is not writable from the worktree sandbox when the main checkout is outside `%TEMP%` (probe P4). |
| Writes | `.codex/hooks.json` sends each shell call and `apply_patch` through `vendor-hook.ps1` (secret scan, git guard, pre-commit/pre-push, editor lock), which answers with the JSON deny Codex requires (exit 2 does not block under `exec`, probe P2). |
| Output landing in git | Dispatcher diff scan and protected paths; `-Apply` scans again; the main-session commit passes both pre-commit paths (Claude hook and native hook), and any push both pre-push paths. |
| Evidence | Raw run files stay local; the envelope is secret-scanned before it is printed. |

### Residual risks (accepted by the main GD)

- **LIM-003 — the deny is machine-wide.** It is an ACE on the `CodexSandboxUsers` group. Any Codex run without the same deny (your interactive Codex, for example) strips it while a worker runs. The dispatcher checks the ACE after each run and returns `Partial` if it was lost.
- **LIM-004 — your personal `~/.codex/AGENTS.md` reaches every worker.** No flag disables it. `AGENTS.md` worker rules say they override user-level instructions, and the schema and post-checks still apply (D-018).
- **LIM-005 — the deny is proven at OS level only through `codex sandbox`.** Under `codex exec` the model refused before any command hit the ACL. Open until CP4.
- **The rest of your home folder stays readable** to a worker (other projects, for example): the deny covers only the paths listed above (probe P4).
- **`~/.codex/sessions/` keeps every worker's full prompt and transcript** outside the repo. Never copy it into the repo.
- **Worker code runs on the host** during the test re-run when `codex sandbox` cannot start the exe; the same trust as the main session's own test run.
- **`--dangerously-bypass-hook-trust` is on every dispatch**, guarded by the `vendor-sync -Check` hash check (D-015).
- **`git commit --no-verify` and `git push --no-verify`** skip the native hooks; that bypass is for humans. Native pre-push checks secrets and forbidden files only (A8).
- **Codex's Windows sandbox helper** creates local `CodexSandbox*` users and group and `~/.codex/.sandbox-bin/`, and tries ACL changes on the user profile (seen failing, profile unchanged; probe P4b).

### Advice

- Do not run interactive Codex on this machine while workers run (LIM-003).
- Keep `~/.codex/AGENTS.md` short and free of anything a worker should not follow; never put a secret in it.
- If your personal `~/.codex/config.toml` trusts your whole home folder (`[projects."~"]`), narrow it to the projects you use interactively (D-019). The framework never edits personal config. Workers do not depend on it: the inline `projects` table replaces the whole table for that run (probe P2), and `--ignore-user-config` is expected to drop it too (not observed).

## 12. Git-native hooks in game projects

Commits made outside Claude Code (a Codex session, a terminal, a git GUI) get the same secret, raw-evidence and `.meta`
scans through `.githooks/` (D-008, D-010).

| Hook | Does |
|---|---|
| `pre-commit` | `.claude/hooks/pre-commit.ps1 -Native` |
| `pre-push` | `pre-push.ps1 -Native <remote> <url>` (secrets and forbidden files in every commit the push can send), then `git lfs pre-push` with the same ref lines |
| `post-checkout`, `post-commit`, `post-merge` | `git lfs <hook>` when git-lfs is installed, else nothing |

- PowerShell: `pwsh`, else `powershell.exe`; with neither, pre-commit and pre-push refuse.
- `filter=lfs` in `.gitattributes` with no `git-lfs` on PATH → pre-push refuses, naming git-lfs.
- `core.hooksPath` makes git ignore `.git/hooks/`, which is why `.githooks/` chains Git LFS's own hooks.

### Install and update (`install-framework.ps1` / `update-framework.ps1` → `framework-sync.ps1`)

After copying the layer, `framework-sync.ps1` prints two report lines (fixture-tested, not yet run on a real game
project).

**`vendor files: …`** — the target's own `vendor-sync.ps1` builds `AGENTS.md`, `.agents/`, `.codex/` and `.githooks/`
from the target's `CLAUDE.md` (a dry run runs the source's copy against the target and writes nothing):

| Line | Meaning |
|---|---|
| `vendor files: written N \| removed R \| refused <files> (project-owned, left as is)` | Counts that are 0 are left out. A file vendor-sync did not generate, such as a project-owned `AGENTS.md`, is never overwritten. |
| `vendor files: up to date` | Nothing to write. |
| `vendor files: skipped - built from the CLAUDE.md this install creates; …` | Dry run of a first install. |
| Warning `vendor files: not built - vendor-sync exited <code>…` | The rest of the sync is in place; fix it and run `pwsh -NoProfile -File .claude/tools/vendor-sync.ps1` in the project. |

**`git hooks: …`** — `git config --local core.hooksPath .githooks`, set only when nothing is lost:

| Found in the target | Line | Config |
|---|---|---|
| No `core.hooksPath` anywhere; `.git/hooks/` holds only `*.sample` files | `set` | set |
| As above, plus Git LFS's own stubs (which `.githooks/` chains) | `set (LFS hooks chained)` | set |
| `core.hooksPath` already `.githooks` | `already set` | unchanged |
| Another `core.hooksPath` (local, global or system; the value git uses) | `refused: <value> (<scope> file:<path>) - chain .githooks/pre-commit and pre-push from your hooks, or unset it and re-run` | unchanged |
| Any other hook in `.git/hooks/` (not a sample, not an LFS stub `.githooks/` replaces) | `refused: .git/hooks/<name>, … (not Git LFS stubs; core.hooksPath would stop them) - chain .githooks/pre-commit and pre-push from your hooks, or move them out and re-run` | unchanged |
| `-DryRun` | `set (dry run: config unchanged)`, or `set (LFS hooks chained) (dry run: config unchanged)` | unchanged |

- A refusal is one report line: the other files still sync and the run exits 0.
- Warnings `git hooks: not set - …`: git could not read the config, `.githooks/pre-commit` is missing because vendor-sync did not build it, or `git config` failed.
- Manual set-up: `git config --local core.hooksPath .githooks`.
- **Executable bit:** `vendor-sync.ps1` sets `chmod +x` on `.githooks/*` only off Windows. A project that commits `.githooks/` from Windows must run `git add --chmod=+x .githooks/*` once, or mac and Linux clones will not run the hooks.

## 13. Troubleshooting

| Symptom | Cause | Do |
|---|---|---|
| `vendor unavailable: auth`, `Needs main GD: run codex login` | Not logged in, or a 401 during the run | `codex login`, check `codex login status` (exit 0), then `-SetStatus codex=ok` if the status shows `unavailable` |
| `vendor unavailable: start`, `Needs main GD: install codex` | `codex` not on PATH or did not start | Install Codex (§3), then `-SetStatus codex=ok` |
| `model retired: <id>` | Codex no longer serves that model | `codex debug models` lists valid ids (no model call); update `tiers` or `chains` in `.claude/vendors/vendors.json`, run vendor-sync and `/verify-layer`. Vendor status is not changed. |
| `vendor exhausted until <t>` | Codex usage limit | Wait, or follow `Next-vendor`. `-SetStatus codex=ok` clears it early. |
| `vendor busy: 2 codex run(s) live` | `max_parallel` reached | `-Attach <runId>` on a live run, then dispatch again; or route to Claude |
| `codex not started: the generated Codex hooks are not confirmed (D-015)` | Generated files stale or hand-edited | `vendor-sync.ps1`, then dispatch again |
| `worktree is dirty on attempt 1 without 'Partial state from'` | Leftovers in the worktree | New worktree, or add the `Partial state from` line when building on a partial result |
| `Partial` with `read-deny ACE lost` | Another Codex run without the deny ran meanwhile (LIM-003) | Review the run; stop interactive Codex while workers run |
| `Route: none - claude stop` | `claude=stop` | Wait for the Claude reset, then `-SetStatus claude=ok` |
| `vendor-status.json is unreadable` | Corrupt status file | `-SetStatus codex=ok` rewrites it, or delete it |
| Test re-run says `where: host` | `codex sandbox` cannot start that exe (WindowsApps `pwsh` alias) | Install pwsh with a normal installer if the sandboxed re-run matters |
| A push to a local file remote (such as the HK native pre-push fixture) cannot start `git-receive-pack` | Git for Windows 2.56 (ucrt64) keeps the dashed `git-receive-pack` only in its `bin`/`cmd` folders; a PATH without them cannot start it | `git config remote.<name>.receivepack "git receive-pack"` (the HK fixture does this; the hooks are unaffected) |

## 14. References

- Spec and plan: `.workflow/features/multi-vendor-workers.spec.md`, `.workflow/features/multi-vendor-workers.plan.md`
- Decisions and limitations: `.workflow/features/multi-vendor-workers/decisions.csv`, `limitations.csv`
- Probe reports: `.workflow/evidence/multi-vendor-workers/attempt-1/probe-*.md`
- Rules: `.claude/rules/routing.md` (Dispatch, Stop rule), `.claude/rules/shared.md`, `.claude/vendors/worker-rules.md`
- Code: `.claude/tools/dispatch-external.ps1`, `.claude/tools/lane-worktree.ps1`, `.claude/tools/vendor-sync.ps1`, `.claude/tools/framework-sync.ps1`, `.claude/agents/external-worker.md`, `.claude/vendors/vendors.json`
