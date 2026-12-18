# Multi-vendor workers — Tech Spec (L), rev 2 (CP2 revise: D-009..D-011)

- **Size:** L · **Risk flag:** yes. Verification means running, never reading. Gates recommended: `code-reviewer` at `fable` on this risk-flag diff (`review-gate` `args.riskFlag: true`), plus `security-reviewer`.
- **Profile:** n/a (framework repo), so a full Tech Spec.
- **Scope:** phases 2+3 of `.workflow/features/multi-vendor-workers.plan.md`, Codex only (D-006). Antigravity is out (LIM-001), but `AGENTS.md` stays at or under 24,000 B anyway. D-009 widens eligibility to any Editor-free implementer step. D-010 keeps the native hooks and LFS chaining. D-011 makes auto saver opt-in.
- **Feature root:** `.claude/`. Repo-root outputs: `AGENTS.md`, `.agents/`, `.codex/`, `.githooks/`, `.gitignore`, `.gitattributes`, `docs/`.
- **Assemblies:** none.

## Flow
```mermaid
sequenceDiagram
  participant L as Claude lead
  participant P as external-worker (haiku)
  participant D as dispatch-external.ps1
  participant C as codex exec (worktree)
  L->>L: -Route, lane-worktree -New, brief file
  L->>P: Agent(prompt = brief + Brief-file:)
  Note over L,P: round-cap dispatch, editor-lock (no hold)
  P->>D: -BriefFile <path>
  D->>D: pre-checks (status, eligibility, brief scan, secrets on disk)
  D->>C: argv + prompt on stdin, env stripped
  C-->>D: events JSONL, result.json
  D->>D: schema, changed vs git status, protected paths, diff scan, test re-run, limit/unavailable/model events
  D-->>P: text envelope (exit 0) or Running (exit 3)
  P-->>L: envelope verbatim
  L->>L: serial/fix: lane-worktree -Apply, compile/test check (feature: commit) · lanes: commit + merge
  Note over L: Blocked exhausted/unavailable → Next-vendor (Claude: Worktree: brief, no isolation)
```

## Boundaries
| Side | Holds |
|---|---|
| Claude-only (lead) | routing, CP gates, records writes, worktree lifecycle, applying diffs back, commits, `AskUserQuestion`, gates, Editor steps, advisers, `cto`, `technical-architect` |
| Shared (vendor-neutral) | `rules/shared.md`, `rules/csharp.md`, exported skills, hook logic (`common.ps1` + gate scripts), git-native hooks, envelope schema |
| Worker (Codex, or a Claude implementer in a worktree) | edits inside one worktree; runs the brief's test command; returns the envelope. Codex additionally cannot commit, push, use the network, or write `.workflow/`. |

## Acceptance criteria
| # | Criterion (testable by running) |
|---|---|
| AC1 | `rules/shared.md` holds these core.md parts, moved verbatim: the Language line "Work in English", Truth, Security, and the commit-format line. core.md no longer holds them. Every non-blank line of the old core.md appears in core.md or shared.md, except the cut commit sentence quoted under File contracts. |
| AC2 | Generator determinism: two `vendor-sync.ps1` runs on the same inputs give byte-identical outputs and an identical `.agents/generated.json`. Outputs use LF, no BOM, no timestamp, no absolute path. |
| AC3 | Stale detection. Each of these makes `vendor-sync.ps1 -Check` exit 1 naming the file, and makes whole-layer `/verify-layer` FAIL: a hand edit to a generated file, an input change without regeneration, a deleted generated file, an extra file under `.agents/skills/`. A clean tree exits 0. |
| AC4 | `AGENTS.md` is at most 24,000 B. It holds Project (from CLAUDE.md), shared.md, csharp.md (frontmatter stripped), the worker rules and the envelope. No forbidden primitive appears in the generated sections, `.agents/skills/**` or `.codex/agents/*.toml`: `AskUserQuestion`, `SubagentStop`, `SubagentHandback`, `Workflow(`, `mcp__`, `CLAUDE_PROJECT_DIR`, `${CLAUDE_SKILL_DIR}`. A primitive planted in an exported skill's source makes verify FAIL. |
| AC5 | Each exported skill's `SKILL.md` frontmatter holds only `name` (equal to the folder name) and `description` (at most 1,024 chars, with `when_to_use` appended). `${CLAUDE_SKILL_DIR}` is rewritten to `.claude/skills/<name>`. Every `skills:` entry of an enabled Codex role, and of a role body file, is exported. |
| AC6 | verify FAILs when `vendors.json` does any of these: gives a non-claude vendor to a gate agent, an Editor-only role (`playtest-tester`, `performance-qa-engineer`, `build-release-engineer`, `technical-artist`, `gameplay-engineer`, `ui-engineer`, `unity-performance-engineer`, `qa-automation-engineer`, `rd-engineer`), an adviser, `cto` or `technical-architect`; names an unknown role, skill or tier. It also FAILs when the schema's `status` enum differs from the agent-protocol `Status:` line. |
| AC7 | Hook adapter: secret-scan, git-guard, pre-commit, pre-push and editor-lock check return the same exit code and message for a Claude-shaped payload and the matching Codex-shaped payload. Cases: a planted-secret Write vs `apply_patch`; `git reset --hard`; `git commit` with a staged planted secret; a force push; clean variants pass. Codex argv-array commands are unwrapped. The root comes from `cwd` when `CLAUDE_PROJECT_DIR` is unset. Unreadable input or an unknown shape blocks. |
| AC8 | A planted fake key (built at runtime) is refused at every point: (a) the Claude Write hook; (b) the Codex `apply_patch` hook; (c) the dispatcher post-check, on a tracked and on an untracked worker file, returning `Status: Failed`, a `Refused:` line and a redacted sample only; (d) the native pre-commit; (e) the native pre-push of a `--no-verify` commit; (f) the dispatcher pre-check on a brief holding it, where the fake codex never starts; (g) `lane-worktree.ps1 -Apply`, which refuses a worktree diff holding it. |
| AC9 | In a temp repo with `core.hooksPath .githooks`: a real `git commit` of a staged planted secret exits non-zero with pre-commit's message and makes no commit; a clean commit succeeds; a real `git push` of a secret commit to a local bare remote is refused. With `pwsh` absent, the hooks fall back to `powershell.exe`; with no PowerShell at all, they refuse. |
| AC10 | LFS chaining, with a fake `git-lfs` on PATH: `.githooks/pre-push` calls `git lfs pre-push <remote> <url>` with the same stdin lines git sent, and post-checkout, post-commit and post-merge forward their arguments. With no git-lfs and `filter=lfs` in `.gitattributes`, pre-push exits non-zero naming git-lfs. With neither, it passes. |
| AC11 | framework-sync Install/Update: (a) no hooksPath → sets local `core.hooksPath .githooks` and reports it; (b) already `.githooks` → "already set"; (c) another local, global or system value → left as is, a refusal line names the value and its origin, the other files sync, exit 0; (d) a non-sample, non-LFS hook in `.git/hooks/` → refusal, nothing changed; (e) LFS hooks only → sets it and reports "LFS hooks chained"; (f) `-DryRun` changes no config; (g) runs vendor-sync in the target, building outputs from the target's own CLAUDE.md, and refuses and reports a project-owned `AGENTS.md`. |
| AC12 | The dispatcher renders a schema-valid `result.json` as the agent-protocol text envelope: every field in order, then `Vendor`, `Model`, `Session`, `Events`, `Envelope-file`, `Next-vendor` and `Refused`. A missing field, a bad `status` or non-JSON gives `Status: Failed`, `Summary: worker returned no valid envelope`. |
| AC13 | Truth checks. `changed` that differs from the real `git status --porcelain -z --untracked-files=all` (claimed but not changed, or changed but not claimed) → `Partial`, naming both lists. The dispatcher re-runs the `Test-command:` and it fails while the worker said `Done` → `Partial`, with the exit code and log path. A path outside `Files-in-scope:` → `Partial`. |
| AC14 | A worker diff touching `.workflow/` is always refused (`Failed`, `Refused: .workflow/...`). `.claude/`, `.codex/`, `.agents/`, `AGENTS.md`, `.githooks/`, `.gitignore`, `.gitattributes` and `CLAUDE.md` are refused unless listed in `Files-in-scope:`. Generated outputs (AC2's list) are refused even when listed. The worktree is left as is and `partial.patch` is saved. |
| AC15 | Usage limit: a fake codex emitting the limit event leads to all of these: `vendor-status.json` codex `exhausted` with `reset_at` parsed from the message (else now + `cooldown_minutes`); `Blocked`, `Summary: vendor exhausted until <time>`; `Next-vendor` = the next `ok` chain entry; `partial.patch` saved. Before `reset_at`, a codex dispatch returns Blocked without starting codex; after it, the dispatch runs. Two concurrent writers keep the later `reset_at` and leave valid JSON. |
| AC16 | A model-not-found event → `Blocked`, `Summary: model retired: <id>`, `Next: main GD edits .claude/vendors/vendors.json`. Vendor status is unchanged and no other model runs. |
| AC17 | The dispatcher returns `Blocked`, codex never started, for each of: a role not enabled for codex; a gate agent; `Risk flag: yes` on `backend-engineer` or `sdk-platform-engineer`; `netcode-engineer` at `Size: L`; a worktree that is not a linked worktree of the main checkout; a worktree HEAD that differs from `Base:`; a dirty worktree on attempt 1 without `Partial state from`; an ignored secret-path or Editor-cache file in the worktree or the main checkout (fallback for probe P4; see Security). (D-020: ignored Editor-cache and secret-path files in the MAIN checkout are now read-denied for the run instead of refused; the refusal stays for such files inside the worktree.) |
| AC18 | The `log` columns are `id, agent, vendor, lane, changed, verified, attempts, limitations`. `csv add log` without `vendor` stores `claude`; `codex:gpt-6.2-sol/medium` is stored as given; a bad shape is refused. A legacy-header `log.csv` is a `fix` problem, not a `block`: `csv doctor --fix` and the next `csv add log` rewrite it atomically, with `claude` in every old row and the other cells byte-equal. `render` shows Vendor. `decisions.kind` accepts `vendor-downgrade`. |
| AC19 | A PreToolUse `Agent` call with `subagent_type: external-worker` and a `Feature:` line at its cap is blocked. A SubagentStop for external-worker whose brief has `Verify: BUG-####` and whose verbatim return has `Repro: BUG-#### reproduces` is counted as a fix round. editor-lock acquire takes no hold. |
| AC20 | Under the Codex rules checker found by P4 (or in a live P4 run), `.codex/rules/framework.rules` forbids every listed prefix and does not forbid `git status`, `dotnet test`, `pwsh -File` or `python -I`. |
| AC21 | The prompt is delivered as P1 settles (stdin `-`, or the brief-path fallback), and no shell string is built: the fake codex sees argv as separate elements, and a brief value such as `"; rm -rf x` arrives as literal text. |
| AC22 | A fake codex running past `-MaxWaitSec` gives exit 3 and `Running: <runId>`. `-Attach <runId>` returns the envelope once the run ends. Past `total_timeout_min`, the process tree is killed: `Failed`, `Summary: worker timed out`. |
| AC23 | `-SetStatus claude=saver\|stop\|ok` and `-SetStatus codex=ok\|off` write `vendor-status.json`. `codex=off` has no `reset_at` and reads as exhausted until `-SetStatus codex=ok`, so a codex dispatch is Blocked without starting. `-Status` prints each vendor's state and reset time; `-Status -Json` prints the same as JSON (this part is built in T11, AC31). |
| AC24 | Only if P2 shows hooks fire under exec: in a real `codex exec` run in a worktree, `.codex/hooks.json` fires `vendor-hook.ps1` (log evidence) and blocks a planted-secret write. If P2 is negative, this becomes a `limitations` row for the main GD at CP2. |
| AC25 | End-to-end (serial). One real `csharp-engineer` step in a temp repo installed by `install-framework.ps1`: a small Core rule plus a `dotnet test` mirror, with the mirror adopted in `docs/tech-stack.md`. The chain is `lane-worktree.ps1 -New` → `Agent(external-worker)` → Codex → `Done` → `-Apply` → the main session's compile/test check. Pass when all hold: the proxy's return equals `Envelope-file`; `changed` equals git status; the dispatcher's `dotnet test` re-run passes, and so does the main session's after the apply; the diff scan is clean; nothing is written to `.workflow/`; the events JSONL stays local and is refused by pre-commit; a log row has `vendor` = `codex:<model>/<effort>`; the `code-reviewer` verdict on the diff is recorded. |
| AC26 | routing.md holds the Dispatch and Stop-rule lines quoted below, and core.md the vendor-sync line. Whole-layer `/verify-layer` exits 0 (warnings allowed). |
| AC27 | `.workflow/evidence/**/*.jsonl\|*.json\|*.patch\|*.log`, `.workflow/vendor-status.json*`, `.workflow/runs/`, `.workflow/briefs/` and `.tmp-codex/` are gitignored. `git add -f` of an evidence `.jsonl` is refused on both pre-commit paths. |
| AC28 | Worktree and apply-back (F1). `lane-worktree.ps1 -New -Slug <s> -Task <t> -Attempt <n> -Base <ref>` creates `.claude/worktrees/<s>-<t>-a<n>` on branch `lane/<s>/<t>-a<n>` at `<ref>`, prints its absolute path and `Base: <sha>`, and refuses an existing path or branch. `-Apply -Worktree <p> -Base <sha>` writes the worktree's full change against Base (tracked, untracked, binary) into the main checkout's working tree. Afterwards `git -C <main> diff` plus the untracked files equal that change exactly, and nothing is staged or committed. `-Apply` refuses when the main checkout's HEAD differs from Base, when the change touches paths that are dirty in the main checkout, when `git apply --check` fails, or on a secret (AC8g). It never resets anything. |
| AC29 | No-mirror path (F1). A brief with no `Test-command:` is dispatched. The dispatcher skips the re-run, keeps the worker's status, and adds `Not verified: no Test-command — verified by the main-session check after apply`. |
| AC30 | `/fix` path (F1). A brief with `Bug: BUG-####` and no `Feature:` writes evidence under `.workflow/evidence/bug-<id>/attempt-<n>/`. JSON `fixes` is rendered as `Fixes: BUG-####`. `-Apply` brings the fix back uncommitted. fix/SKILL.md step 5 holds the external-worker bullet (a VL contract string). |
| AC31 | Framework implementer (F2). The `vendors.json` `general-purpose` entry has `tier` and `body` and no agent file. verify passes it, and FAILs on a role with no agent file that lacks `tier` or `body`, or whose `body` file is missing. The generator emits `.codex/agents/general-purpose.toml` from the body. Live: one framework task (build `-Status -Json`; its VS test is written first and fails) goes through external-worker → Codex in a worktree of this repo, then `-Apply`, then the main-session suites and `/verify-layer` pass. |
| AC32 | Claude in a worktree (F3). editor-lock acquire for an Editor-holder role whose prompt has a `Worktree:` line naming a linked worktree of this main checkout takes no hold. The same role without that line takes one, as before. editor-lock check blocks a `unity` call whose cwd, `cd <path>` target or `-projectPath` value is inside a linked worktree. `lane-worktree.ps1 -Snapshot <file>` and `-Stray <file>` report every main-checkout path that changed between dispatch and return. Any stray path → the main session treats the return as `Partial`. |
| AC33 | Live fallback (F3). In T11, a fake codex writes a partial file and emits the limit event → `Blocked`, `Next-vendor: claude`. The lead dispatches a Claude `csharp-engineer` with `Worktree:` (the same path), no `isolation`, and `Partial state from codex: <changed>`. It returns `Done`, building on the partial file. `-Stray` is empty, editor.lock holds no `csharp-engineer`, the main-session check passes after `-Apply`, and the log has a quota row (`attempts` `0 (quota)`) plus a `claude:sonnet` row. Vendor status is reset afterwards. |
| AC34 | Unavailable (F4). A fake codex emitting an auth, network or 5xx error, or failing to start (missing exe), leads to: `Blocked`, `Summary: vendor unavailable: <auth\|network\|server\|start>`; vendor state `unavailable` with `reset_at` = now + `cooldown_minutes`; `Next-vendor` set; no attempt counted. The `auth` and `start` classes also add `Needs main GD: run codex login` or `install codex`. The precedence table holds. Live: P-u (codex with an empty temp `CODEX_HOME`) gives the class `auth`. |
| AC35 | Saving measure (F5). `records.py csv render log --by vendor [--feature <slug> \| --all]` prints `Vendor \| Dispatches \| Share`, grouped on the part before `:` and excluding `main session` and `Notes` rows; `--json` prints the same as JSON. In T11, usage notes before and after go to `.workflow/evidence/multi-vendor-workers/usage/notes.txt`, which is gitignored. |
| AC36 | Rework to the same vendor (F6). A brief with `Resume-session: <id>` builds `codex exec resume <id>` (no `--cd`, no `--sandbox`, same safety flags) only when the brief's `Worktree:` is the worktree that session was created in. In any other worktree, or when the session's worktree is unknown, the dispatcher starts no resume: it runs a fresh `codex exec` there with the earlier envelope's Summary and Changed in the prompt and adds `Not verified: session not resumed (worktree changed)`. A resume that fails before any thread or turn event falls back the same way. Live: in T11 one review finding goes back to Codex in a fresh worktree and returns `Done`. (Root cause 2026-12-03: a resumed Codex session keeps its original write root.) |
| AC37 | Routing and saver (F8). `dispatch-external.ps1 -Route -Role <r> -Step serial\|lanes\|fix\|framework -Size S\|M\|L -Risk yes\|no` prints `Route: <vendor>[ <model>/<effort>] - <reason>`. With claude `ok` it returns the chain's first available entry. With `saver` it returns Codex first for every eligible step, even when the chain lists Claude first. With `stop` it returns `Route: none - claude stop`. Codex `exhausted`, `unavailable` or `off` → the next entry. Risk-flag, L-netcode and gate rules always win. |
| AC38 | Auto saver toggle (D-011; only if P-c confirms the field). `-SetAuto on` writes only the `statusLine` key in `.claude/settings.local.json` (untracked), pointing at `.claude/hooks/statusline.ps1`, and sets `claude.auto: true`. It refuses when a `statusLine` key already exists there. `-SetAuto off` removes that key and leaves other keys byte-equal. While off, nothing reads or writes the personal settings, and `statusline.ps1` writes nothing. While on, it derives `used_pct` = max(5 h, weekly) → `saver` at ≥ `enter_pct` and `stop` at ≥ `stop_pct`; manual `-SetStatus claude=…` is refused. If P-c is negative, T10 and AC38 are skipped and recorded under Limitations. |

## Tests
Suites:
- `HK`: `pwsh -NoProfile -File .claude/hooks/tests/run.ps1`, on pwsh 7 and 5.1.
- `VS`: `pwsh -NoProfile -File .claude/tools/tests/vendor.tests.ps1 [-Only <prefix>]`, pwsh 7. run.ps1 runs it as a child; under 5.1 without pwsh it prints an `OBS` skip, never a PASS.
- `RC`: `python3 -I .claude/skills/records/scripts/test_records.py`.
- `VL`: `/verify-layer`.
- `LIVE`: manual runs with real codex or a real Claude dispatch, done by the main session.

| AC | Test id | Mode | Owner |
|---|---|---|---|
| 1 | LIVE-01: line-union check at the T1 commit | manual: a one-off scripted check, since the old file exists only at that commit | main session |
| 2 | VS-GEN-DET | VS | general-purpose (T4) |
| 3 | VS-GEN-STALE-{edit,input,delete,extra}; VL-STALE | VS + VL | T4 |
| 4 | VS-AGENTS-SIZE, VS-PRIMITIVES, VL-PRIMITIVE-PLANT | VS + VL | T4 |
| 5 | VS-SKILL-EXPORT | VS | T4 |
| 6 | VS-ELIGIBILITY-LINT, VL-SCHEMA-ENUM | VS + VL | T4 |
| 7 | HK-ADAPT-{secret,guard,commit,push,unity,argv,root,failclosed} | HK | T5 |
| 8 | HK-SECRET-{write,patch}, VS-DISP-SECRET-{tracked,untracked}, HK-NATIVE-SECRET-{commit,push}, VS-DISP-BRIEF-SECRET, VS-LANE-APPLY-SECRET | HK + VS | T5, T6, T7 |
| 9 | HK-NATIVE-COMMIT-{block,clean,nopwsh}, HK-NATIVE-PUSH | HK (real git) | T6 |
| 10 | HK-LFS-{chain,post,missing,none} | HK | T6 |
| 11 | VS-SYNC-HOOKS-{a..g} | VS | T6 |
| 12 | VS-DISP-RENDER, VS-DISP-INVALID-{field,enum,json} | VS | T7 |
| 13 | VS-DISP-MISMATCH, VS-DISP-TESTFAIL, VS-DISP-SCOPE | VS | T7 |
| 14 | VS-DISP-PROTECTED-{workflow,claude,inscope,generated} | VS | T7 |
| 15 | VS-DISP-LIMIT, VS-DISP-SKIP-EXHAUSTED, VS-DISP-RESET, VS-STATUS-RACE | VS | T7 |
| 16 | VS-DISP-MODEL; LIVE-P3 | VS + LIVE | T7; main session |
| 17 | VS-DISP-REFUSE-{role,gate,risk,netcodeL,worktree,base,dirty,secretfile} | VS | T7 |
| 18 | RC-LogVendor-* | RC | general-purpose (T2) |
| 19 | HK-RC-PROXY-{dispatch,count}, HK-LOCK-PROXY | HK | T5 |
| 20 | LIVE-P4 rules check | LIVE | main session |
| 21 | VS-DISP-ARGV, VS-DISP-STDIN | VS | T7 |
| 22 | VS-DISP-ATTACH, VS-DISP-TIMEOUT | VS | T7 |
| 23 | VS-STATUS-SET, VS-STATUS-OFF; VS-STATUS-JSON (written failing in T7, made to pass in T11) | VS | T7; Codex in T11 |
| 24 | LIVE-P2, LIVE-E2E hook log | LIVE | main session |
| 25 | LIVE-E2E | LIVE | main session (dispatch, apply, check), `code-reviewer` (read) |
| 26 | VL-LAYER | VL | main session (T1) |
| 27 | HK-EVIDENCE-RAW-{jsonl,patch} | HK | T7 |
| 28 | VS-LANE-NEW, VS-LANE-APPLY-{exact,untracked,binary}, VS-LANE-APPLY-REFUSE-{head,overlap,check} | VS (temp repos) | T7 |
| 29 | VS-DISP-NOTEST | VS | T7 |
| 30 | VS-DISP-FIX; VL contract string in fix/SKILL.md | VS + VL | T7; T1 |
| 31 | VS-ROLE-BODY, VL-ROLE-NOAGENT-{pass,fail}; LIVE-E2E-FW | VS + VL + LIVE | T4; main session |
| 32 | HK-LOCK-WT-{acquire,acquire-none,check-cd,check-project}, VS-LANE-STRAY | HK + VS | T5; T7 |
| 33 | LIVE-FALLBACK | LIVE (fake codex + real Claude agent) | main session |
| 34 | VS-DISP-UNAVAILABLE-{auth,network,server,start}, VS-DISP-PRECEDENCE; LIVE-PU | VS + LIVE | T7; main session |
| 35 | RC-LogByVendor-{feature,all,json,exclude}; LIVE usage notes | RC + manual: Claude and Codex quota figures exist only in their UIs | T2; main session |
| 36 | VS-DISP-RESUME, VS-DISP-RESUME-MOVED, VS-DISP-RESUME-FALLBACK; LIVE-E2E rework | VS + LIVE | T7; main session |
| 37 | VS-ROUTE-{normal,saver,stop,off,exhausted,risk,netcodeL,gate} | VS | T7 |
| 38 | VS-AUTO-{on,on-refuse,off,off-untouched,derive,manual-refused} (fake HOME, fixture statusline JSON shaped per P-c) | VS | general-purpose (T10, conditional) |

## Tasks (build order; serial; attempt budget 4 each)
| # | Owner | Does | Depends on |
|---|---|---|---|
| T0 | main session | Fact probe (table below). Prereq line: `codex --version`, login state yes/no only, `dotnet --version`, `pwsh --version`, `git --version`, `git lfs version`. Evidence: `.workflow/evidence/multi-vendor-workers/attempt-1/probe-<id>.md`, committed and redacted. Raw `*.jsonl` and `*.json` beside them stay local. | — |
| T1 | main session (`.claude/` Markdown) | `rules/shared.md`, the core.md cut and lines, routing.md lines, `agent-protocol/SKILL.md`, `agents/external-worker.md`, `feature/SKILL.md` (step 4 serial bullet and Lanes bullet), `fix/SKILL.md` step 5 bullet, `vendors/roles/general-purpose.md`; LIVE-01 | T0 (needs none of its answers) |
| T2 | general-purpose | records.py: `vendor` column, legacy migration, `vendor-downgrade` kind, `csv render log --by vendor`; test_records; schema.md; records SKILL | — |
| T3 | general-purpose | `vendors.json`, `envelope.schema.json`, `vendors/worker-rules.md`, `vendors/githooks/*` templates | T0: P1 (schema subset), P4 (rules syntax), P-d, P-u (patterns) |
| T4 | general-purpose | `tools/vendor-sync.ps1`; the generated tracked outputs; verify.ps1 checks V1-V7 and the SKILL Checks rows; VS generator tests | T1, T3, P2 (hooks.json shape) |
| T5 | general-purpose | `common.ps1` adapter, `hooks/vendor-hook.ps1`, the `editor-lock.ps1` worktree rules (F3), run.ps1 HK-ADAPT, RC-PROXY and LOCK cases | T0 P2 |
| T6 | general-purpose | `pre-commit.ps1` and `pre-push.ps1` `-Native`; framework-sync's vendor-sync call, hooksPath and LFS; `.gitattributes`; HK-NATIVE, HK-LFS, VS-SYNC | T4, T5 |
| T7 | general-purpose | `tools/dispatch-external.ps1` (run, attach, status, set-status, route, resume, unavailable), `tools/lane-worktree.ps1`, the fake codex fixture, VS-DISP, VS-LANE, VS-ROUTE and VS-STATUS (with VS-STATUS-JSON written failing), `.gitignore` lines, HK-EVIDENCE | T3, T5, P1, P3, P4, P-d, P-u |
| T8 | main session | Regenerate (`vendor-sync.ps1`); `git add --chmod=+x .githooks/*`; full suites and `/verify-layer` (main-session check) | T1-T7 |
| T9 | general-purpose | `docs/multi-agent-setup.md` rewrite | T8 |
| T10 | general-purpose (conditional) | `hooks/statusline.ps1` and `-SetAuto`; only if P-c confirms the field (D-011); otherwise skipped and recorded under Limitations | T7, P-c |
| T11 | main session | Usage notes (before). Then: LIVE-E2E (AC25) with one review finding sent back (AC36); LIVE-E2E-FW (AC31); LIVE-FALLBACK (AC33); the AC24 hook check. Usage notes (after). Then `csv render log --by vendor` (AC35). | T8 (T10 if built) |
| Gates | `code-reviewer` (fable), `security-reviewer` | offered per routing; recommended yes (risk flag) | T11 |

### T0 probes (5 quota-spending runs; P3 and P-u spend no quota)
| Probe | Run | Settles | Used by | Fallback if negative |
|---|---|---|---|---|
| P1 | `codex exec --json --sandbox read-only -m <sonnet-tier id> -c model_reasoning_effort=low --output-schema .claude/vendors/envelope.schema.json -o result.json -c shell_environment_policy.inherit=core -` with a trivial prompt on stdin. Then a second call, `codex exec resume <id> --json --cd <another temp dir> --output-schema ... -`. | (a) stdin prompt; which strict-schema subset is accepted; `-o` content; the `thread.started` id; whether the `-c` keys are accepted; whether the model id is valid; resume across a cwd change, with schema; resume across a cwd change: not run in P1 — settled negative by T11 live run 20261203T104257-4ae461 (a resumed session gets no write grant on the new cwd) | T3, T7 | No stdin: argv prompt `Read your brief at <abs brief path> and follow it.` Schema refused: send the accepted subset; the dispatcher still validates the full schema. Bad `-c` key: drop it and rely on the env strip. Resume fails: fresh exec with the previous envelope and findings (AC36 fallback). |
| P2 | Temp repo whose `.codex/hooks.json` points to a logging hook (writes stdin to a file; exits 2 on a marker). Prompt: run `git status`, then create `a.txt` holding the marker. | (b) whether hooks fire under `exec`; trust requirement; the shell and patch `tool_name`s; the stdin shape; the hook's cwd; whether exit 2 is honoured or a JSON decision is required | T4, T5, AC24 | Hooks not firing, or no headless trust: still generate the file for interactive Codex, take the adapter shape from the installed version's docs or source, and turn AC24 into a limitation. Wrong cwd: the command becomes `pwsh -NoProfile -Command "& (Join-Path (git rev-parse --show-toplevel) '.claude/hooks/vendor-hook.ps1') -Vendor codex -Check <c>"`. JSON verdict: emitted by `Write-HookVerdict`. |
| P3 | `codex exec --json -m mvw-no-such-model -` | (d) the model-not-found event shape and exit code | T7 | Match `model_missing_patterns` on any error message. |
| P4 | Temp repo worktree. The prompt tries `git commit`, a write to `.workflow/probe.txt`, a write to `$env:TEMP`, a read of a non-secret marker one level above the worktree, and `curl https://example.com`. Also checked: the local rules checker (`codex execpolicy check` or the installed equivalent), whether `codex sandbox` exists, and whether a permission-profile read deny works. | Sandbox facts | T3, T7, Security | No checker: AC20 is judged from this live run. No read deny: the dispatcher refuses when secret files are on disk (AC17), plus OQ-D2. `TEMP` not writable: the child's `TEMP`/`TMP`/`TMPDIR` point at `<worktree>/.tmp-codex/` (A28). No `codex sandbox`: the test re-run happens on the host (Security row 12). |
| P-u | `CODEX_HOME=<new empty temp dir> codex exec --json -` with a 60 s cap | F4: what a logged-out run looks like (event, text, exit code), without touching the real auth | T3, T7 | Shape unclear: `unavailable_patterns.auth` `(?i)not logged in\|login\|unauthori[sz]ed\|\b401\b\|auth`. The temp dir is deleted afterwards. |
| P-c | Claude Code docs for the installed version (no codex run) | (c) whether the statusline JSON has a rate-limit field (5 h and weekly); (c2) whether Claude Code loads `AGENTS.md` | T10, OQ-A9 | No field: manual `-SetStatus` only, T10 skipped. |
| P-d | The installed Codex version's source or release strings (the limit cannot be triggered on Pro) | (d) the usage-limit and reset wording | T7 | `limit_patterns` `(?i)usage limit\|rate limit\|\b429\b\|quota`; `reset_patterns` `(?i)try again (?:at\|in) (?<when>[^.]+)`; otherwise the cooldown. |

## Dispatcher outcome precedence (first match wins)
| # | Condition | Status | Vendor state | Attempt |
|---|---|---|---|---|
| 1 | Pre-start: codex `off`, `exhausted` or `unavailable` before `reset_at` | Blocked (`vendor off` / `exhausted until` / `unavailable until`), `Next-vendor` | unchanged | no |
| 2 | Pre-start refusal (AC17, a secret in the brief) | Blocked or Failed with `Refused:` | unchanged | no (lead-side fix) |
| 3 | Secret in the diff, or a protected or refused path | Failed, `Refused:` | unchanged | yes |
| 4 | Limit event | Blocked, `vendor exhausted until <t>` | exhausted | no |
| 5 | Model missing | Blocked, `model retired: <id>` | unchanged | no |
| 6 | Unavailable (auth, network, server, start) | Blocked, `vendor unavailable: <class>` | unavailable, now + cooldown | no |
| 7 | Total timeout | Failed, `worker timed out` | unchanged | yes |
| 8 | Invalid or missing envelope | Failed | unchanged | yes |
| 9 | `changed` mismatch, out-of-scope path, test re-run fails | Partial | unchanged | yes |
| 10 | Otherwise | the worker's status; a `Partial` whose only open item is the sandbox-blocked Test-command becomes `Done` when the dispatcher re-run passes (review r1 C1) | unchanged | per status |

## File contracts
| File | New/Edit | Contract |
|---|---|---|
| `.claude/rules/shared.md` | New | Header: `Loaded by Claude and copied into AGENTS.md by .claude/tools/vendor-sync.ps1. Edit here, then run vendor-sync.` Moved verbatim from core.md: `## Language` (line 1 only), `## Truth`, `## Security — zero tolerance, every file and scope`. New `## Commits` section: "- Commits: short, plain English imperative subject; optional body under 30 words; no `feat:`-style prefixes, no `Co-Authored-By` or email trailer; one change per commit. Never commit or push unasked — not after finishing work. Push always waits for the main GD's order." |
| `.claude/rules/core.md` | Edit | Keeps Language line 2, Main GD, Tools and Memory. The Tools commit bullet becomes: "- Commits: format and the unasked rule in `shared.md`. Exception: the local commits `/feature` prescribes (step 4 on its `feature/<slug>` branch, the CP4 closure commit with `.workflow/bugs.jsonl`), made by the main session per `git-commit` on the feature's paths only. When the main GD orders a commit or push, run it at once, no confirmation; only the secret hooks may block it." The last Tools line becomes: "- After any change under `.claude/`, run `pwsh -NoProfile -File .claude/tools/vendor-sync.ps1`, then `/verify-layer`." |
| `.claude/rules/routing.md` | Edit | Text in the block below this table. |
| `.claude/skills/feature/SKILL.md` | Edit | Text in the block below this table. |
| `.claude/skills/fix/SKILL.md` | Edit | Text in the block below this table. |
| `.claude/skills/agent-protocol/SKILL.md` | Edit | Under Return, add: "- **JSON form:** an external worker returns these fields as JSON per `.claude/vendors/envelope.schema.json`; `dispatch-external.ps1` renders this text and appends `Vendor:`, `Model:`, `Session:`, `Events:`, `Envelope-file:`, `Next-vendor:`, `Refused:`." Under On arrival, add: "- **Questions:** never ask mid-task: a missing input is `Blocked`, a choice is `Needs-decision`." Add: "- **Worktree brief:** a `Worktree:` line → every path you read, write or run in is under it, absolute; never the main checkout." The existing HookContracts strings are kept. |
| `.claude/agents/external-worker.md` | New | Frontmatter: `name: external-worker`; `description: "Proxy for an Editor-free implementer step sent to another vendor (vendors.json): runs dispatch-external.ps1 on the brief file and returns its envelope verbatim. Never edits, reads code or judges. Not for: Editor, gate or adviser work."`; `model: haiku`; `tools: PowerShell, Bash`; no preloaded skills; `color: gray`. Steps: 1. take the `Brief-file:` path. 2. run `pwsh -NoProfile -File .claude/tools/dispatch-external.ps1 -BriefFile "<path>"` with a 600000 ms timeout. 3. on exit 3, run `-Attach <runId>` again, and repeat. 4. return stdout verbatim via SubagentHandback, whatever the exit code. Never: edit, read the worktree, retry a `Failed`, rephrase, summarise. HookContracts adds `dispatch-external.ps1 -BriefFile` and `-Attach`. |
| `.claude/vendors/roles/general-purpose.md` | New | Role body for the framework implementer (F2); not an agent. Mission: the `.claude/` PowerShell, Python and Markdown changes the brief names. Rules: `.ps1` files ASCII only; never edit generated outputs (the main session regenerates); tests = the brief's `Test-command:`, plus `pwsh -NoProfile -File .claude/skills/verify-layer/scripts/verify.ps1`. Checklist: suite pass/total, verify exit code, ASCII check. Skills: `agent-protocol`. |
| `.claude/vendors/vendors.json` | New | Structure: `{"version":1, "vendors":{...}, "tiers":{...}, "roles":{...}, "chains":{...}, "auto_downgrade":false, "claude_saver":{"enter_pct":70,"stop_pct":90}, "export_skills":[...], "protected_paths":[...], "always_refused":[".workflow/"], "test_exes":["dotnet","python","py","pwsh","node"]}`. `vendors.codex`: `exe` `codex`, `max_parallel` 2, `cooldown_minutes` 60, `total_timeout_min` 60; `limit_patterns`, `reset_patterns`, `model_missing_patterns`; `unavailable_patterns` `{auth, network, server}`; `exec_args` (`shell_environment_policy.inherit=core`, `sandbox_workspace_write.network_access=false`); `forbidden_prefixes` (git push/commit/reset --hard/clean/checkout -f/switch --discard-changes/config/worktree/remote/-c/-C, unity, xerj feedback/share/init, codex, claude, gh, curl, wget); `hook_tools {shell, write}` (from P2). `vendors.claude` is empty. `tiers`: fable → astra/xhigh, opus → sol/high, sonnet → sol/medium, haiku → luna/high. `roles`: `csharp-engineer`, `ci-cd-engineer` → `core-impl`; `backend-engineer`, `sdk-platform-engineer` → `core-impl` with `claude_on_risk`; `netcode-engineer` → `core-impl` with `max_size` M and effort override xhigh; `general-purpose` → `{"codex":true,"tier":"sonnet","body":".claude/vendors/roles/general-purpose.md","sandbox":"workspace-write","class":"framework-impl"}`; `researcher` and `log-triage` → `codex:false`, read-only, `research`. `chains`: `core-impl` `[codex, claude, codex gpt-6.1-terra/high downgrade]`; `fix-impl` `[claude, codex]`; `framework-impl` `[claude, codex]`; `research` `[codex, claude]`; `gate` `[claude]`. A role's tier is its agent frontmatter `model:`, or the explicit `tier`. `-Step fix` uses `fix-impl`, `-Step framework` uses `framework-impl`, anything else the role's class. `protected_paths`: `.claude/ .codex/ .agents/ AGENTS.md .githooks/ .gitignore .gitattributes CLAUDE.md`. The file is read from the main checkout only, and its patterns run with a 1 s match timeout. |
| `.claude/vendors/envelope.schema.json` | New | Draft 2020-12, strict subset: an object with `additionalProperties:false` and every property required. `status` enum: `Done`/`Partial`/`Blocked`/`Needs-decision`/`Failed`. Strings (`"none"` when empty): `summary`, `attempts`, `needs_main_gd`, `next`, `infeasible`. `changed`: `[{path, what}]`. `verified`: `[{check, result}]`. String arrays: `not_verified`, `assumptions`, `limitations`, `out_of_scope`, `fixes`. `extras`: `[{label, text}]`. |
| `.claude/vendors/worker-rules.md` | New | The AGENTS.md worker block. Never ask; never commit, push or use the network; never write `.workflow/`, generated outputs, or protected paths outside `Files-in-scope:`; no Editor or Unity calls; `mem q` is read-only; the final message is the JSON envelope; the role's checklist items go in `verified`. |
| `.claude/vendors/githooks/{pre-commit,pre-push,post-checkout,post-commit,post-merge}` | New | POSIX sh, LF. Each resolves `root=$(git rev-parse --show-toplevel)` and `ps=$(command -v pwsh \|\| command -v powershell.exe \|\| command -v powershell)`; with no PowerShell, pre-commit and pre-push print a refusal and exit 1. pre-commit runs `"$ps" -NoProfile -NonInteractive -File "$root/.claude/hooks/pre-commit.ps1" -Native`. pre-push saves stdin once, pipes the lines to `pre-push.ps1 -Native "$1" "$2"`, then pipes the same lines to `git lfs pre-push "$@"` when `command -v git-lfs` finds it. With no git-lfs and `filter=lfs` in `.gitattributes`, it exits 2 naming git-lfs. The post-* hooks run `git lfs <hook> "$@"` when git-lfs exists, else exit 0. |
| `.claude/tools/vendor-sync.ps1` | New | `#requires -Version 7`. Params: `-Root`, `-LayerRoot` (default `-Root`), `-Check`, `-DryRun`. Inputs: CLAUDE.md (title and HTML comments dropped), `rules/shared.md`, `rules/csharp.md` (frontmatter stripped), `vendors/worker-rules.md`, the envelope schema, `vendors.json`, the role sources (`agents/<role>.md`, or `body`), `skills/<export_skills>/**` (scripts not copied), `vendors/githooks/*`. Outputs: `AGENTS.md` (`## Project`, `## Shared rules`, `## C#`, `## Worker rules`, `## Return envelope`); `.agents/skills/<name>/**`; `.codex/agents/<role>.toml` (`name`, `description`, `developer_instructions`, `model`, `model_reasoning_effort`); `.codex/rules/framework.rules` (one forbidden `prefix_rule` per `forbidden_prefixes` entry); `.codex/hooks.json`; `.githooks/*` (`chmod +x` on non-Windows); `.agents/generated.json`. Header comment where the format allows: `generated by .claude/tools/vendor-sync.ps1 - edit .claude/, then run vendor-sync`. JSON files get no header. `.agents/generated.json` = `{"version":1,"generator":1,"inputs":{rel:sha256},"files":{rel:sha256}}`: keys sorted ordinal, SHA-256 of the LF-normalised bytes, no timestamp. Files are enumerated in ordinal order, written UTF-8 without BOM, LF. The script refuses to overwrite a file not listed in `generated.json`. `-Check` exits 0 when clean, or 1 with one `STALE <rel>: hand-edited\|input changed\|missing\|extra` line per file, and secret-scans its outputs. |
| `.codex/hooks.json` | Generated | Two PreToolUse entries: `<hook_tools.shell>` → `pwsh -NoProfile -NonInteractive -File .claude/hooks/vendor-hook.ps1 -Vendor codex -Check shell` (timeout 120), and `<hook_tools.write>` → `... -Check write` (timeout 15). Exact keys per P2. No Stop or SubagentStop entries. |
| `.claude/hooks/vendor-hook.ps1` | New | `-Vendor codex -Check shell\|write`. Reads stdin once and normalises it. `shell` runs git-guard when the command contains git, pre-commit on `commit` or `--continue`, pre-push on `push`, and editor-lock check on a leading `unity`. `write` runs secret-scan. The first exit 2 goes out through `Write-HookVerdict`. Fails closed. |
| `.claude/hooks/common.ps1` | Edit | New `Get-HookVendor`. New `ConvertFrom-VendorHookInput`: Claude input passes through unchanged; Codex input maps to `tool_name` Bash/PowerShell/Write/Edit, `tool_input.command` (argv arrays `[bash\|sh,-lc\|-c,s]` and `[pwsh\|powershell,-Command,s]` unwrapped, anything else joined with ConvertTo-NativeArg), `file_path`/`content`/`edits`, and `cwd` = `workdir ?? cwd`. New `ConvertFrom-ApplyPatch` (`[{Path, Added}]` from the Add/Update/Move lines). New `Write-HookVerdict`. `Read-HookInput` normalises after parsing; an unknown non-Claude shape returns `$null`. `Get-ProjectRoot` is unchanged. |
| `.claude/hooks/editor-lock.ps1` | Edit (F3) | `acquire`: no hold when `tool_input.prompt` has `(?im)^[\s*_>-]*Worktree[*_]*:\s*(\S.*)$` and `Test-LaneWorktree` of that path is true (the same as `isolation: worktree`). `check`: a `unity` call is blocked when `cwd`, a `cd <path>` target, or a `-projectPath <path>` value is inside a linked worktree. `release` is unchanged. |
| `.claude/hooks/pre-commit.ps1`, `pre-push.ps1` | Edit | `param([switch]$Native)`. Native pre-commit: root from `git rev-parse --show-toplevel`; no command-form parse and no `Find-UnscannedCommit`; scans 1-5 unchanged; lane detection uses `Get-BugsRoot $root`. Native pre-push: args `<remote> <url>`, stdin ref lines; the range is each non-zero local sha `--not --remotes`; runs Find-AddedSecrets and Find-ForbiddenFiles; no radius-3 checks (A8). The default hook path is unchanged. |
| `.claude/tools/dispatch-external.ps1` | New | `#requires -Version 7`. Param sets: `-BriefFile <p> [-MaxWaitSec 540]`; `-Attach <runId> [-MaxWaitSec 540]`; `-SetStatus <v>=<state> [-ResetAt <iso>]` (claude `ok\|saver\|stop`, codex `ok\|off`); `-Status [-Json]` (`-Json` built in T11); `-Route -Role -Step -Size -Risk`; `-SetAuto on\|off` (T10). Brief markers are read from the file only: `Feature:`/`Bug:`, `Vendor:`, `Role:` (`^[a-z-]+$`), `Worktree:`, `Base:`, `Attempt:`, `Size:`, `Risk flag:`, `Step:`, `Files-in-scope:`; `Test-command:` is optional (a JSON argv whose exe must be in `test_exes`, resolved with `Get-Command -CommandType Application`); `Resume-session:`, `Partial state from:` and `Downgrade-approved: D-###` are optional. Pre-checks: AC17, precedence rows 1-2, `Find-Secrets` on the brief. Pre-step: `dotnet restore` when argv[0] is `dotnet`. The process starts via `[Diagnostics.Process]` `ArgumentList` as `codex exec --json --cd <wt> -m <model> (or codex exec resume <id> --json -m <model> without --cd/--sandbox, same-worktree only, AC36) -c model_reasoning_effort=<e> --output-schema <main>/.claude/vendors/envelope.schema.json -o <run>/result.json <exec_args> -`, with the prompt (role body, skill list, brief) on stdin. The child env drops `CLAUDE_*`, `ANTHROPIC_*`, `*TOKEN*`, `*SECRET*`, `*PASSWORD*` and `*_KEY`, and sets `TEMP`/`TMP`/`TMPDIR` to `<wt>/.tmp-codex/` (deleted afterwards). Run dir: `<main>/.workflow/evidence/<slug or bug-<id> or adhoc>/attempt-<n>/<role>-codex-<runId>/`, holding events.jsonl, result.json, stderr.txt, test.log, partial.patch and envelope.txt; `.workflow/runs/<runId>` points to it. Status file: `<Get-BugsRoot>/.workflow/vendor-status.json` = `{"version":1,"vendors":{v:{"state":"ok\|exhausted\|unavailable\|off\|saver\|stop","reset_at","used_pct","auto","class","source","updated_at"}}}`, written under a lock as temp-then-rename; the later `reset_at` wins; an `exhausted` or `unavailable` state whose `reset_at` has passed reads as `ok`, and `off` never expires. stdout carries only the envelope (secret-scanned). Exit codes: 0, 3 (`Running:`), 64, 70; 64 and 70 still print a Failed envelope (fail closed). |
| `.claude/tools/lane-worktree.ps1` | New (F1, F3) | `#requires -Version 7`. `-New -Slug -Task -Attempt -Base <ref>` → path and `Base:` sha. `-Apply -Worktree -Base`: stages everything in the worktree, takes `diff --cached --binary <Base>`, runs `Find-AddedSecrets` and `Find-ForbiddenFiles`, then `git -C <main> apply --check` and `apply`. It refuses if main HEAD ≠ Base or a touched path is dirty in main, and never resets. `-Snapshot <file>` and `-Stray <file>` capture `git -C <main> status --porcelain=v1 -z --untracked-files=all` and diff against it. It writes only in the worktree, the main working tree (`-Apply`) and the snapshot file. |
| `.claude/hooks/statusline.ps1` | New (T10, conditional) | Reads the statusline JSON (field per P-c). Prints one line: `<model> · 5h <x>% · week <y>% · <ok\|saver\|stop>`. Only when `claude.auto` is true does it write `used_pct` and the derived state. |
| `.claude/tools/tests/vendor.tests.ps1` (+ `fixtures/fake-codex.ps1`) | New | The VS suite with `-Only <prefix>`. The fake codex replays runtime-built event JSONL picked by an env var, and can write a partial file before the event. The temp `vendors.json` points `exe` at the fake. |
| `.claude/hooks/tests/run.ps1` | Edit | The HK cases above. At the end it runs the VS suite as a child and adds its FAIL count. |
| `.claude/skills/records/scripts/records.py` + `test_records.py` + `references/schema.md` + `SKILL.md` | Edit | `log` columns as in AC18: label `Vendor`, default `claude`, value `^[a-z][a-z0-9-]*(:[A-Za-z0-9._/-]+)?$`, `LEGACY_COLUMNS["log"]` rewrite. `DECISION_KINDS` gains `vendor-downgrade`. `csv render log --by vendor [--feature <slug>\|--all] [--json]`. |
| `.claude/skills/verify-layer/scripts/verify.ps1` + `SKILL.md` | Edit | V1: `vendor-sync -Check` (FAIL on a whole-layer run; WARN on `-File` for a vendor input). V2: AGENTS.md size. V3: forbidden primitives and export frontmatter. V4: eligibility (AC6). V5: schema enum. V6 (soft): `core.hooksPath`. V7: a role with no agent file needs `tier` and an existing `body`. HookContracts gains the external-worker strings and the fix/SKILL.md bullet string. |
| `.claude/tools/framework-sync.ps1` | Edit | After the copy, runs the target's `vendor-sync.ps1 -Root <Target>` (under `-DryRun`, the source's with `-LayerRoot <Source> -Root <Target> -DryRun`) and reports `vendor files: …`; a failure only warns. Then `Set-HooksPath` per AC11, reporting `git hooks: …`. |
| `.gitignore` | Edit | Adds `.workflow/vendor-status.json*`, `.workflow/runs/`, `.workflow/briefs/`, `.workflow/evidence/**/*.{jsonl,json,patch,log}` (one line each), `.tmp-codex/`. |
| `.gitattributes` | Edit | `AGENTS.md`, `.agents/**`, `.codex/**`, `.githooks/*` and `.claude/vendors/githooks/*` → `text eol=lf`. |
| Generated and tracked | New | `AGENTS.md`, `.agents/skills/**`, `.agents/generated.json`, `.codex/agents/*.toml`, `.codex/rules/framework.rules`, `.codex/hooks.json`, `.githooks/*` (mode 100755). |

New text for the three skill and rule files:

`.claude/rules/routing.md`, Dispatch section, add these bullets:
- "- External worker (`.claude/vendors/vendors.json`): any Editor-free implementer step of a role enabled there — `/feature` serial or lane A, a `/fix` step 5 fix, framework work (`general-purpose`) — may go to `external-worker`. Brief adds `Vendor:`, `Role:`, `Step:`, `Worktree:`, `Base:`, `Attempt: n/budget`, `Files-in-scope:`, `Test-command:` (JSON argv; omit without a test runner) and `Brief-file:` (the same text at `.workflow/briefs/<slug>/<role>-a<n>.md`). Never a gate agent on a gate path, an Editor step, an adviser, `cto` or `technical-architect`; risk flag keeps `backend-engineer` and `sdk-platform-engineer` on Claude, L keeps `netcode-engineer`. Vendor = `dispatch-external.ps1 -Route`; state the pick in one line; log row `vendor` = `<vendor>:<model>/<effort>`."
- "- Worktree steps: `lane-worktree.ps1 -New` from the feature branch HEAD (`/fix`: the current HEAD). A Claude implementer sent into one gets the `Worktree:` absolute path, no `isolation`; `-Snapshot` before, `-Stray` after (a stray path → `Partial`). After `Done`: serial and `/fix` → `lane-worktree.ps1 -Apply`, then the step's normal compile/test check here; lane A → its Lanes merge."
- "- Rework of a vendor-authored step (a `Partial` retry, review findings) goes to the same vendor in a fresh worktree from the current HEAD, with `Resume-session:` when its last return names a `Session:`."
- "- Claude saver: `claude` state `saver` → every eligible implementer step goes to Codex first, even where its chain lists Claude first; `stop` → finish the step, save state (`records.py feature update`, `next_step`), start no dispatch, tell the main GD the reset time."

`.claude/rules/routing.md`, Stop rule section, add this bullet:
- "- `Blocked` with `Summary: vendor exhausted until <time>`, `vendor off`, `vendor unavailable: <class>` or `model retired: <id>` is neither an attempt nor a round. Exhausted, off or unavailable → its `Next-vendor` in the same worktree, brief adds `Partial state from <vendor>: <changed list> — review before building on it`; a `downgrade` entry needs one `AskUserQuestion` first (wait for reset recommended) and a `decisions` row kind `vendor-downgrade`; none left → tell the main GD each reset time, no retry loop. Retired, or `Needs main GD: run codex login` → tell the main GD; never another model silently."

`.claude/skills/feature/SKILL.md`, step 4, add this bullet:
- "- **Worktree step (serial):** an implementer routed to `external-worker`, or a Claude implementer in a worktree (`routing.md` → Dispatch): `lane-worktree.ps1 -New -Base feature/<slug>` → `worktrees`; after `Done`, `lane-worktree.ps1 -Apply`, then this step's compile check, test run and commit as usual; Unity generates the `.meta` files at that compile check and they go into the same commit."

`.claude/skills/feature/SKILL.md`, Lanes step 2, add this sub-bullet:
- "- **External worker:** `lane-worktree.ps1 -New -Base <stub commit>` instead of `isolation`, recorded in `worktrees`; commit and merge as in step 4 of Lanes."

`.claude/skills/fix/SKILL.md`, step 5, add this bullet:
- "- **External worker:** an Editor-free fix by a role enabled in `vendors.json` may go to `external-worker` (`routing.md` → Dispatch, `Step: fix`): `lane-worktree.ps1 -New -Base HEAD`; after `Done`, `-Apply` (uncommitted, as any fix), then the compile check and regression test here. The step 4 test stays with `qa-automation-engineer`."

## Contracts (between tasks)
- **T3 → T4 and T7:** the `vendors.json` keys and the schema fields listed above.
- **T5 → T6 and T7:** the `common.ps1` function names; `Find-AddedSecrets`, `Find-ForbiddenFiles` and `Find-Secrets` unchanged; the editor-lock `Worktree:` marker regex.
- **T4 → T6 and T8:** the `vendor-sync.ps1` params and exit codes; the `.agents/generated.json` shape.
- **T7 → T1 and T11:** the dispatcher CLI and exit codes 0/3/64/70; the stdout envelope lines; the `lane-worktree.ps1` CLI; the `-Route` line format.
- **T2 → main session:** `csv add log` accepts `vendor`; `csv render log --by vendor`.

## Lanes
`serial only`:
- Mirror adopted: no (n/a in the framework repo).
- Contracts fixed: yes.
- Lane A task with disjoint paths: none. T4-T7 share `common.ps1`, `hooks/tests/run.ps1`, `verify.ps1` and the VS suite. Harness worktree isolation was also refused here before (model-tiers L-004, workflow-state-stores L-007).

## Assumptions
- A1: Framework code tasks go to `general-purpose`, as in sqlite-bug-tracker, workflow-state-stores and model-tiers. The main session writes the `.claude/` Markdown (T1).
- A2 (changed): the main session creates every worktree through `lane-worktree.ps1`, never the dispatcher, because the main session owns `worktrees`.
- A3: a single manifest, `.agents/generated.json`, instead of per-file hash headers.
- A4: `.githooks/*` are generated from `.claude/vendors/githooks/`.
- A5: framework-sync also refuses on a global or system `core.hooksPath`, and on a non-LFS hook in `.git/hooks/`. In every refusal case it still syncs the other files, prints a report line and exits 0.
- A7: a project-owned `AGENTS.md` is refused and reported, never overwritten.
- A8: native pre-push checks only secrets and forbidden files. Radius-3 pushes are caught on the Claude path and by the Codex rules. `--no-verify` remains possible.
- A9: under Claude, commits are scanned twice (PreToolUse and native).
- A10: `log.vendor` defaults to `claude`.
- A11: `researcher` and `log-triage` stay `codex:false` until the D-007 comparison.
- A12: no Antigravity adapter (LIM-001).
- A13: no `skills-ref` validator; V3, V5 and V7 replace it.
- A14: `${CLAUDE_SKILL_DIR}` → `.claude/skills/<name>`; scripts are not copied.
- A15: the AGENTS.md `Project` section is exempt from the primitive check.
- A16: `Test-command:` is a JSON argv with an allowlisted exe.
- A17: the proxy waits in 540 s slices, up to 60 min in total.
- A18: VS needs pwsh 7.
- A19: the C# end-to-end target is a temp repo; the framework end-to-end target is this repo.
- A20: `dotnet restore` runs before the worker starts.
- A21 (F1): serial and `/fix` steps come back by `-Apply` (an uncommitted diff), so `/feature` step 4's compile → test → commit flow and `/fix`'s no-commit rule stay unchanged. Lane A keeps commit + merge.
- A22 (F8): default chain order. `core-impl` (game roles) starts with Codex; `fix-impl` and `framework-impl` start with Claude, because of worktree overhead on small fixes and the hook and gate code here. Saver flips both to Codex first. This is data in `vendors.json` and cheap to change.
- A23 (F6): rework gets a fresh worktree per attempt from the current HEAD. A Codex session is not resumed across worktrees (its write root does not move); the rework run is a fresh exec carrying the earlier envelope. Applied worktrees are removed in the Closure batch (`git-expert`).
- A24: during `-Apply` the Unity Editor may stay open (auto-refresh). The main session reads `.workflow/editor.lock` before writing into `Assets/`, per core.md.
- A25 (D-011): while on, the auto toggle shows the framework's own statusline line. It does not chain the personal statusline, because running a stored command string would be a string-built shell command.
- A26 (F2): the framework end-to-end task is `-Status -Json`. T7 writes its VS test failing; Codex makes it pass in T11.
- A27 (F4): an auth or start failure also returns `Needs main GD` (login or install).
- A28: the child's temp folder is `<worktree>/.tmp-codex/`, gitignored and deleted after the run.
- A29 (F2): `general-purpose` is a `vendors.json` role with a body file, not an agent file; its Claude fallback is the built-in `general-purpose` at its tier.
- A30 (F3): stray writes into the main checkout are caught by `-Snapshot`/`-Stray` around every worktree dispatch.
- A31 (F5): the dispatch share leaves out `main session` and `Notes` rows. Usage figures stay off git, in `.txt` files under evidence.

## Open questions
| Id | Kind | Question | Route / default |
|---|---|---|---|
| OQ-D2 | design (security) | Only if P4 shows Codex can read outside the worktree with no read deny: files in the home folder (`~/.ssh`, `~/.android`) stay readable by the vendor model, while in-repo secret files are refused (AC17). Accept that residual risk as a `limitations` row, or drop Codex workers? | main GD after T0. A violation cannot be ordered, only the work dropped. |
| OQ-Q1 | design (cost) | Codex quota beyond D-005: about 5 probe runs (2 of them spend no quota) and 3 live task runs instead of 1. | main GD at CP2 (implied by D-009 F2 and F6) |
| OQ-A1 | architecture (settled) | Who owns the framework code tasks | A1 |
| OQ-A2 | architecture (settled) | Who creates worktrees, and how work comes back | A2, A21 |
| OQ-A3 | architecture (settled) | Hash scheme | A3 |
| OQ-A4 | architecture (settled) | Where the adapter lives | `Read-HookInput` normalisation + `vendor-hook.ps1` |
| OQ-A5 | architecture (settled) | Writing vendor-status safely | lock + temp-then-rename; the later `reset_at` wins |
| OQ-A6 | architecture (settled) | Where the vendor tests live | the VS suite, run by run.ps1 |
| OQ-A7 | architecture (settled, F2) | Framework implementer form | a `vendors.json` role with a body file, no agent (A29) |
| OQ-A8 | architecture (settled, F3) | Claude implementer in a worktree | the editor-lock `Worktree:` marker plus the stray check |
| OQ-A9 | architecture (settled after P-c) | If Claude Code loads `AGENTS.md` | a documented exclusion if one exists, else a `limitations` row at CP4 |
| — | technology | none | — |

## Security
| # | Egress or landing point | Guard |
|---|---|---|
| 1 | The prompt sent to OpenAI | `Find-Secrets` on the built prompt before start; briefs never carry raw logs; brief files sit in the ignored `.workflow/briefs/`. |
| 2 | Worktree files Codex reads | The worktree holds tracked files only; the pre-check refuses ignored secret-path or Editor-cache files (AC17). |
| 3 | Files outside the worktree | A read deny if P4 confirms one; otherwise refusal of in-repo secret files, and the home-folder residual goes to OQ-D2. |
| 4 | Environment variables | The child env is stripped; `shell_environment_policy.inherit=core`; the temp folder is redirected into the worktree. |
| 5 | Network from the worker | Sandbox network off; the Codex rules forbid push, commit, curl, wget, gh, codex and claude; the worktree's gitdir is not writable. |
| 6 | Worker output landing in git | The dispatcher's diff scan and protected-path check (AC14); `-Apply` scans again (AC8g); then the main-session commit goes through both pre-commit paths, and any push through both pre-push paths. |
| 7 | Evidence | Raw files stay local (gitignored, and refused by `Find-ForbiddenFiles`); the envelope is secret-scanned; probe reports are redacted (login yes/no only, no email or plan id, home folder shown as `~`, no token); usage notes are `.txt`, off git. |
| 8 | Codex auth | `~/.codex/auth.json` is never read, copied or cited. P-u uses a new empty `CODEX_HOME` and deletes it afterwards. |
| 9 | Codex session store | `~/.codex/sessions/` lives outside the repo; it is documented and never copied. |
| 10 | Generated files | `vendor-sync -Check` secret-scans its outputs. |
| 11 | Hook adapter | Fails closed (AC7). |
| 12 | Test re-runs | Worker code runs on the host, the same trust as the main session's own check; `codex sandbox` is used if P4 confirms it; the exe comes from the allowlist via `Get-Command -CommandType Application`. |
| 13 | Git hooks | `.githooks/` and `.claude/hooks/` are protected paths for workers; `--no-verify` remains a human bypass (A8). |
| 14 | Claude implementer in a worktree | The main-checkout stray check (AC32); Unity calls aimed at a worktree are blocked. |
| 15 | Auto toggle | Writes only the `statusLine` key in the untracked `.claude/settings.local.json`; never touches `~/.claude/settings.json`; refuses to overwrite an existing key. |

## Docs owed
- `docs/multi-agent-setup.md` rewrite (T9): setup (`codex login`, the trust step per P2), vendor routing and `-Route`, serial and `/fix` worktree flow, failover (exhausted, unavailable, off), saver and the auto toggle, measuring the saving (`csv render log --by vendor`, usage notes), security residual risks, the session store.
- `.claude/skills/records/references/schema.md` and `SKILL.md`: `vendor`, `vendor-downgrade`, `--by vendor` (T2).
- `.claude/skills/verify-layer/SKILL.md` Checks rows (T4).
- `.claude/skills/feature/SKILL.md` (step 4 and Lanes), `.claude/skills/fix/SKILL.md` (step 5), the `agent-protocol` JSON form and worktree brief, `.claude/vendors/roles/general-purpose.md` (T1).
- One `limitations` row in the feature file for each negative probe branch, for A9 (double scan), and for a skipped T10.

---

# Rev 2.1 — Build waves (D-014)
Replaces the rev 2 "Tasks" order and "Lanes" sections; amends Tests owners and the file-contract rows below. All other rev 2 sections stand.

## Tasks (build order = waves; attempt budget 4 each)
| # | Owner | Does | Depends on |
|---|---|---|---|
| T0 | main session | Fact probes — done (`.workflow/evidence/multi-vendor-workers/attempt-1/probe-*.md`) | — |
| T0.5 | main session | Scaffold: `run.ps1` gets `param([string]$Part)`; existing test body wrapped in `if (-not $Part) { … }` (two added lines, no re-indent); then loads each `$PSScriptRoot/*.tests.ps1` (or only `<Part>.tests.ps1`) and runs the VS suite as a pwsh child. New `.claude/tools/tests/vendor.tests.ps1` runner: shared helpers (`Check`, `New-Repo`, runtime fake key, temp root), `-Only <part>`, loads `vendor.*.tests.ps1`, exit 1 on any FAIL. | — |
| T1 | main session | `.claude/` Markdown (rev 2 list) | T0.5 |
| T2 | general-purpose #1 | records.py: `vendor` column, migration, `vendor-downgrade`, `--by vendor` | T0.5 |
| T6a | general-purpose #2 | `pre-commit.ps1`/`pre-push.ps1` `-Native`; `.claude/vendors/githooks/*` templates; `.gitignore`; `.gitattributes`; HK-NATIVE, HK-LFS, HK-EVIDENCE | T0.5 |
| T7a | general-purpose #3 | `tools/lane-worktree.ps1`; VS-LANE-* (incl. `-Apply` secret refusal, `-Stray`) | T0.5 |
| T3 | general-purpose #1 | `vendors.json`, `envelope.schema.json`, `vendors/worker-rules.md` | Barrier 1; T0 |
| T5 | general-purpose #2 | `common.ps1` adapter, `vendor-hook.ps1`, `editor-lock.ps1` (F3); HK-ADAPT, HK-RC-PROXY, HK-LOCK | Barrier 1; T0 P2 |
| T4 | general-purpose #1 | `vendor-sync.ps1`; generated outputs; `verify.ps1` V1–V7 + all HookContracts additions; verify-layer `SKILL.md`; VS-GEN, VS-AGENTS, VS-PRIMITIVES, VS-SKILL-EXPORT, VS-ELIGIBILITY, VS-ROLE-BODY | Barrier 2 |
| T7b | general-purpose #2 | `dispatch-external.ps1` (run, attach, status, set-status, route, resume, unavailable); fake codex fixture; VS-DISP, VS-ROUTE, VS-STATUS (VS-STATUS-JSON written failing) | Barrier 2; T0 |
| T6b | general-purpose #1 | `framework-sync.ps1`: vendor-sync call, `Set-HooksPath`; VS-SYNC-HOOKS-{a..g} | Barrier 3 |
| T9 | general-purpose #2 | `docs/multi-agent-setup.md` rewrite | Barrier 3 |
| T10 | general-purpose #3 | `hooks/statusline.ps1`; `-SetAuto` in `dispatch-external.ps1`; VS-AUTO-* (P-c confirmed the field → runs; D-011 opt-in, default off) | Barrier 3 |
| T8 | main session | Barrier 4: `vendor-sync.ps1 -Check`, `git add --chmod=+x .githooks/*`, full suites, `/verify-layer` | W4 |
| T11 | main session | Live runs (W5) | T8 |
| Gates | `code-reviewer` (fable), `security-reviewer` | offered; recommended yes | T11 |

## Build waves
Rules:
- Agents run in the main checkout on disjoint paths; each wave lists its file owners; nobody else writes them during the wave. Workers never commit or push.
- In-wave, each agent runs only its own part: `run.ps1 -Part <name>`, `vendor.tests.ps1 -Only <name>`, its RC tests, `verify.ps1 -File` on its files.
- Every edit to a live hook script leaves the file parseable (prefer a single whole-file write).
- On each return the main session runs that task's part tests + `verify -File`.
- Barrier (all tasks of the wave returned): full suites (HK on pwsh 7 and 5.1, VS, RC, whole-layer `/verify-layer`), then one commit per task staging only its paths. A failing barrier → owning task's next attempt; the next wave waits.

| Wave | Starts when | Task → owner → files owned |
|---|---|---|
| W0 | now | T0.5 → main session → `.claude/hooks/tests/run.ps1`, `.claude/tools/tests/vendor.tests.ps1` |
| W1 | W0 committed | T1 → main session → `rules/core.md`, `rules/routing.md`, `rules/shared.md`, `skills/agent-protocol/SKILL.md`, `skills/feature/SKILL.md`, `skills/fix/SKILL.md`, `agents/external-worker.md`, `vendors/roles/general-purpose.md` · T2 → gp #1 → `skills/records/scripts/records.py`, `test_records.py`, `skills/records/references/schema.md`, `skills/records/SKILL.md` · T6a → gp #2 → `hooks/pre-commit.ps1`, `hooks/pre-push.ps1`, `vendors/githooks/*`, `.gitignore`, `.gitattributes`, `hooks/tests/githooks.tests.ps1` · T7a → gp #3 → `tools/lane-worktree.ps1`, `tools/tests/vendor.lane.tests.ps1` |
| Barrier 1 | all W1 returned | full suites (incl. `run.ps1 -Part githooks` on 5.1), LIVE-01 (AC1); 4 commits |
| W2 | Barrier 1 | T3 → gp #1 → `vendors/vendors.json`, `vendors/envelope.schema.json`, `vendors/worker-rules.md` · T5 → gp #2 → `hooks/common.ps1`, `hooks/vendor-hook.ps1`, `hooks/editor-lock.ps1`, `hooks/tests/adapter.tests.ps1` |
| Barrier 2 | both returned | full suites (whole existing HK suite still passes after `common.ps1`); 2 commits |
| W3 | Barrier 2 | T4 → gp #1 → `tools/vendor-sync.ps1`, `skills/verify-layer/scripts/verify.ps1`, `skills/verify-layer/SKILL.md`, `tools/tests/vendor.gen.tests.ps1`, generated outputs (`AGENTS.md`, `.agents/**`, `.codex/**`, `.githooks/*`) · T7b → gp #2 → `tools/dispatch-external.ps1`, `tools/tests/fixtures/fake-codex.ps1`, `tools/tests/vendor.disp.tests.ps1` |
| Barrier 3 | both returned | full suites; `vendor-sync.ps1 -Check` exit 0; 2 commits |
| W4 | Barrier 3 | T6b → gp #1 → `tools/framework-sync.ps1`, `tools/tests/vendor.sync.tests.ps1` · T9 → gp #2 → `docs/multi-agent-setup.md` · T10 → gp #3 → `hooks/statusline.ps1`, `tools/dispatch-external.ps1` (`-SetAuto` only), `tools/tests/vendor.auto.tests.ps1` |
| Barrier 4 = T8 | all W4 returned | regenerate check, chmod +x, full suites, `/verify-layer`; 2–3 commits |
| W5 = T11 | T8 committed | usage notes (before) → LIVE-E2E (temp repo, csharp, Codex) ∥ LIVE-E2E-FW (this repo, general-purpose via Codex; builds `-Status -Json`) → LIVE-FALLBACK (temp repo) → review-finding rework (AC36) → usage notes (after) + `csv render log --by vendor`. Main session applies each `-Apply` result and commits per run. |

Probe result hitting a finished wave: a change to a W1 file goes to that file's W1 owner as a new task in W2; W2/W3 changes go into that task's brief. No finished wave reopens.

## Tests — owner/file changes
- `HK`: `run.ps1 [-Part <name>]`; parts `.claude/hooks/tests/<name>.tests.ps1` share run.ps1 helpers. `VS`: `vendor.tests.ps1 [-Only <name>]`; parts `.claude/tools/tests/vendor.<name>.tests.ps1`.

| AC | Test ids | Owner / file |
|---|---|---|
| 2–6 | VS-GEN-*, VS-AGENTS-SIZE, VS-PRIMITIVES, VS-SKILL-EXPORT, VS-ELIGIBILITY-LINT, VL-* | T4, `vendor.gen.tests.ps1` |
| 7, 19, 32 (hooks) | HK-ADAPT-*, HK-RC-PROXY-*, HK-LOCK-PROXY, HK-LOCK-WT-* | T5, `adapter.tests.ps1` |
| 8 | HK-SECRET-{write,patch} → T5; HK-NATIVE-SECRET-* → T6a `githooks.tests.ps1`; VS-DISP-SECRET-*, VS-DISP-BRIEF-SECRET → T7b; VS-LANE-APPLY-SECRET → T7a | as listed |
| 9, 10, 27 | HK-NATIVE-*, HK-LFS-*, HK-EVIDENCE-RAW-* | T6a, `githooks.tests.ps1` |
| 11 | VS-SYNC-HOOKS-{a..g} | T6b, `vendor.sync.tests.ps1` |
| 12–17, 21–23, 29, 30, 34, 36, 37 | VS-DISP-*, VS-STATUS-*, VS-ROUTE-* | T7b, `vendor.disp.tests.ps1` |
| 28, 32 (stray) | VS-LANE-* | T7a, `vendor.lane.tests.ps1` |
| 31 | VS-ROLE-BODY, VL-ROLE-NOAGENT-* → T4; LIVE-E2E-FW → main session | as listed |
| 38 | VS-AUTO-* | T10, `vendor.auto.tests.ps1` |
| 18, 35 | RC-* | T2 |

## File-contract rows that change
| File | Change vs rev 2 |
|---|---|
| `.claude/hooks/tests/run.ps1` | T0.5 only; new cases go in `<name>.tests.ps1` parts using `Check`, `Invoke-HookUtf8`, `$tmp`, `$fakeKey`; secrets built at runtime (parts are not on the secret-scan exempt list). |
| `.claude/tools/tests/vendor.tests.ps1` | Runner only (T0.5); parts owned per task. |
| `.claude/vendors/githooks/*` | Owner T6a (was T3); contract unchanged; T4's generator copies them. |
| `.gitignore`, `.gitattributes` | Owner T6a; lines unchanged, `.tmp-codex/` included. |
| `verify.ps1` | T4 alone, incl. HookContracts strings for T1's `external-worker.md` and fix/SKILL.md bullet. |
| `dispatch-external.ps1` | T7b in W3; T10 in W4 (`-SetAuto` only); Codex via general-purpose in W5 (`-Status -Json` only). |

## Assumptions (added)
- A32: new test cases live in per-task part files; one test command, one owner per file.
- A33: commits at barriers only, one per task, after full suites pass.
- A34: a hook can fail open briefly mid-wave (LIM-002); nothing is committed before the barrier.
- A35: T6/T7 split so probe-free parts start in W1.
- A36: ≤ 3 general-purpose agents per wave plus the main session.
- A37: in W5 LIVE-E2E and LIVE-E2E-FW run in parallel (different repos; `max_parallel` 2).
- A38: build mode = parallel waves in the main checkout (D-014); registry `build_mode` stays `serial` (no lane A).

## Security (added row)
| # | Point | Guard |
|---|---|---|
| 16 | Parallel agents while live hook scripts change (W1 pre-commit/pre-push, W2 common.ps1/editor-lock.ps1) | Edits keep files parseable; nothing committed mid-wave; barrier runs the full HK suite (pwsh 7 + 5.1) before any commit; the framework repo has no Editor. |

## T0 results that change contracts
Reports: `.workflow/evidence/multi-vendor-workers/attempt-1/probe-*.md`.

| Probe | Result | Contract change → owner |
|---|---|---|
| P1 | stdin `-` works; strict schema subset accepted; `-o` = bare final JSON; session id = `thread.started.thread_id`; both `-c` keys accepted, `inherit=core` hides injected env; `gpt-6.2-sol` valid; read-only sandbox runs worker pwsh in ConstrainedLanguage | none (positive branch) → T3, T7b |
| P2 | Hooks fire under `exec` only with project trust + `--dangerously-bypass-hook-trust`; inline trust `-c "projects={'<lowercased path>'={trust_level='trusted'}}"`. Tool names `Bash`, `apply_patch`. Stdin Claude-like (`tool_input.command` string, no `workdir`, top-level `cwd` = session dir); hook cwd = worktree. Exit 2 does not block; only JSON `hookSpecificOutput.permissionDecision: "deny"` + exit 0 blocks. Hook must not wait for stdin end-of-file. A linked worktree loads `.codex/` from the main checkout root. | `hook_tools` = `Bash`/`apply_patch` (T3); `Write-HookVerdict` emits the JSON deny for codex, stdin read without waiting for end-of-file (T5); `.codex/` generated at the main checkout (T4); dispatch trust flags per main GD decision D-015 (T7b) |
| P3 | `Model metadata for X not found…` item error, then `turn.failed`: `The 'X' model is not supported when using Codex with a ChatGPT account.`; exit 1 | `model_missing_patterns` per probe-P3.md (T3, T7b) |
| P4 | Worktree, workspace-write: `git commit` denied (index.lock in main gitdir); `.workflow/probe.txt` write succeeded (AC14 post-check covers it); curl no network; rule `["git","log"]` enforced at runtime through `pwsh -Command`; JSON hook deny worked; home-folder files readable; read-deny syntax accepted, not shown to work. `codex execpolicy check` exists (does not unwrap shell wrappers); `codex sandbox -P :workspace|:read-only` exists (absolute exe path). | AC20 via `execpolicy check` + live run; AC17 refusal stays; OQ-D2 per D-016; test re-run under `codex sandbox` (T7b) |
| P-d | Strings: `You’ve hit your usage limit...`, ` Try again at <time>.`, ` Try again later.`, ` or try again at <time>.`; local time, no zone (`h:mm tt` or `MMM d<st/nd/rd/th>, yyyy h:mm tt`); codes `usage_limit_reached`, `usage_not_included`, `quota_exceeded`, `rate_limit_exceeded`. Rollout `token_count` entries carry `rate_limits.*.resets_at` (epoch), never `--json` stdout. | narrower `limit_patterns`/`reset_patterns` per probe-P-d.md (T3); rollout `resets_at` optional source (T7b) |
| P-u | Logged out: `thread.started`, `turn.started`, ~19 s retries, `turn.failed` `401 Unauthorized`, exit 1. `codex login status` → exit 1 `Not logged in`, no model call. | `codex login status` pre-check → `Blocked`, `Needs main GD: codex login`; 401 → `unavailable` class (T7b) |
| P-c | statusline stdin has `rate_limits.five_hour.used_percentage`/`resets_at` and `rate_limits.seven_day.*` (Pro/Max, after the first API response; may be absent). No hook receives it. A project `statusLine` overrides the user's. `AGENTS.md` loads only when no CLAUDE.md exists → not loaded here or in game projects. | T10 runs (D-011 opt-in via `settings.local.json`); OQ-A9 closed, no cost |
| Side | Worker reads user-level `~/.codex/config.toml` (MCP servers) and `~/.codex/AGENTS.md`; `--ignore-user-config` effect unverified. Windows sandbox helper changes ACLs on the user profile (Codex side effect). | See P4b / P-cfg rows below. Probe P-cfg settled whether `--ignore-user-config` or `-c mcp_servers={}` drops user MCP servers and `~/.codex/AGENTS.md`. Blocking: T7b's dispatcher always passes the working flag, and VS-DISP-ARGV asserts it; no T11 live run before P-cfg passes; no working flag → main GD decides before T11. T9 documents |
| P4b | Read deny blocks outside %TEMP%: `codex sandbox` with the deny → `Access is denied.`; two `codex exec` runs never leaked the marker (the model refused before any shell call, so the ACL was in place but not hit, LIM-005). Working syntax, without `--sandbox`: `-c "permissions.<n>={extends=':workspace', filesystem={'<abs>'='deny'}}" -c 'default_permissions="<n>"'`. The deny is a machine-wide ACE on group `CodexSandboxUsers`; any Codex run without it strips it (LIM-003). No ACL change elsewhere in the profile. | T3: `vendors.codex.read_deny` = `~/.ssh`, `~/.android`, `~/.gnupg`, `~/.aws`, `~/.codex` (resolved to absolute) and the permission-profile args. T7b: every run passes the deny; checks the deny ACE (`icacls`) before and after the run → lost → `Partial` naming it (D-017); `--sandbox` replaced by the profile for workspace-write roles. T9: "no interactive Codex while workers run". |
| P-cfg | `--ignore-user-config` (on `codex exec` only) drops config.toml and plugin MCP servers and keeps auth; it does not drop ChatGPT app connectors, web/image tools or `~/.codex/AGENTS.md`. `-c mcp_servers={}` drops nothing. With `--ignore-user-config --disable apps --disable plugins --disable memories --disable image_generation -c web_search="disabled"`: no MCP servers, no web or image tool, auth works; user AGENTS.md still loaded (LIM-004, D-018). | T3: `vendors.codex.exec_args` gains exactly those flags. T7b: VS-DISP-ARGV asserts them on every run and `exec resume`. Blocking condition met for T11. |
