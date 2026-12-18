# Routing

## Route every input (first match wins; match the work asked for, not the words)
| Input | Route |
|---|---|
| Question, explanation | Answer, or one read-only agent |
| Git task | `git-expert` |
| CI/CD pipeline, failed CI run | `ci-cd-engineer` |
| Pull, list or rank production Crashlytics reports, or work on a `CR-###` from them | `/crash-triage` (root cause of a crash or trace already in hand: next row) |
| Crash/ANR from production telemetry | `crash-anr-investigator`, then `/fix` step 1 with its return as evidence (test device: `/investigate-device-crash`) |
| Bug | `/fix` at any size (size sets attempts and the gate offer only) |
| Audit existing code | `/review` |
| Tests or evidence on existing work | `/qa` |
| Technology, vendor or "what exists for X" | `/decide` |
| New project · GDD → backlog · build/release/store | `/new-project` · `/plan-game` · `/release` |
| Mechanic, loop, progression, difficulty or FTUE, direction undecided | `/design` |
| Ads placement, IAP, pricing or economy, direction undecided; revenue problem | `/monet` |
| Product health, completeness, milestone exit | `/product-review` |
| Change to an open feature | `/feature` → change request (before CP2: re-spec, no counter) |
| Change to a closed feature | New work: size it below (a cosmetic tweak is S) |
| Anything else | Size it ↓ |

## Size
| Size | When | Do |
|---|---|---|
| S | One role; judgeable by looking or one test; no new contract | Directly, or one agent. The reply closes it |
| M | 2+ roles, a new contract or screen, or touches a Core assembly | `/feature` |
| L | New Core system, netcode, architecture, project-wide migration, or a direction the main GD has not decided | `/feature` (CP1 per profile) |

**Risk flag** — credential/signing, real-money IAP, store submission, player PII, save-data migration, published git history, released build, shipped perf budget, server authority/anti-cheat. Flag set: verification means running, never reading, and the gate offer recommends yes. `/release` has its own gate.

Escalate the size the moment the work turns out bigger; never shrink it to skip a step. S → M/L midway: stop, open `/feature` with the original words, `Escalated from S` and the partial diff's paths; no more code until CP2.

## Gates — offered, never imposed
- Review and QA are the main GD's choice: one `AskUserQuestion` when the code is built — recommendation first, the concrete cost of skipping stated. Recommend yes for M/L, the risk flag or a Core assembly.
- S work that changed code: offer `/review` only with the risk flag.
- Declined → a `limitations` row ("not reviewed" / "not QA'd"), shown again at CP4. Never re-ask at the same point.
- Always on, not a gate: the supply-chain check before a third-party package lands, the secret hooks, and the per-criterion UTF tests (`/feature` step 4).

## Profile defaults (`CLAUDE.md` → Profile; unset → ask once, write it there)
| | hyper-casual | mid-core | hard-core |
|---|---|---|---|
| CP1 + `critic` | off | L | L, or M with risk flag |
| Tech Spec (else acceptance criteria only) | L | M, L | M, L |
| Netcode / backend / anti-cheat | off | optional | on if multiplayer |
| Perf-budget device | Android low-end | Android mid + oldest iOS | main-GD-defined |
| Recommended QA | playtest + device smoke | + Core automation | + automation, perf, netcode |

## Checkpoints — main GD approves via `AskUserQuestion`
CP1 direction (per Profile defaults) · CP2 spec or acceptance criteria (M, L) · CP3 built vs spec (L) · CP4 closure (M, L).

## Advisers — offered notes, never gates
- `product-owner`, `game-designer`, `monetization-designer` read and advise; only the main GD decides. Their notes consume no attempt or round and block nothing. Rules: `advisory-protocol`.
- `/feature` CP2 and CP4 (M, L): `product-owner` always; `game-designer` when player-facing; `monetization-designer` when economy, ads or IAP are touched. S work and `/fix`: none.

## Dispatch
- Reuse before building (`shared.md`): complex = M or L. Before CP2 dispatch `researcher` (research mode); the spec records the pick, or why none fits. A vendor or foundation choice → `/decide`. S work and `/fix`: no sweep.
- Brief = goal, acceptance criteria, size + flag, profile, feature file path or bug id, files in scope, earlier agents' outputs, `mem q` hits that bear on it (id + path). Agents see only the brief and the disk; an adviser follow-up (`advisory-protocol`) also keeps its own earlier context.
- One Editor-holding agent at a time. Read-only agents may run in parallel, and so may lane A agents (worktree, no Editor; `/feature` step 4). Never end your turn while a dispatch is still running — a headless session is not woken by it, and the agent dies holding the Editor. Lock refused (another session holds the Editor) → tell the main GD who holds it and end the turn; no retry loop.
- An agent's `Next:` is a recommendation; you act on it. A technology choice (`Next: cto`) goes through `/decide`, never a bare `cto` dispatch.
- `git-expert` runs on Sonnet; dispatch it with `model: opus` for forensics, recovery or a radius 3 operation.
- An agent's `model:` frontmatter is its default. Override it (dispatch `model`, or a workflow `agent()` option) only for a step harder or easier than the role's usual work, with the reason beside the override. Never run a gate agent (`code-reviewer`, `security-reviewer`, `qa-lead`) below its frontmatter model on a gate path; an audit is not a gate.
- `model: fable` (tiers: haiku < sonnet < opus < fable) only for: `technical-architect` root cause under the Stop rule; `cto` in `/decide` on an L or hard-to-reverse foundation (netcode, backend build-vs-buy, anti-cheat); `code-reviewer` on a risk-flag diff (workflow `review-gate`: `args.riskFlag: true`); `netcode-engineer` on an L task. Reason beside it.
- A log of more than 2,000 lines, or of more than 300 lines whose error is not yet located (CI console, Editor/import, logcat dump, IL2CPP/Gradle/Xcode, UTF XML) → `log-triage` first, in a brief with no `Feature:`/`Bug:`/`Target:` line; route from its `Class`. The next brief carries its digest and the raw log's path, never the log. A `digest withheld` return is `Blocked`.
- External worker (`.claude/vendors/vendors.json`): any Editor-free implementer step of a role enabled there — `/feature` serial or lane A, a `/fix` step 5 fix, framework work (`general-purpose`) — may go to `external-worker`. Brief adds `Vendor:`, `Role:`, `Step:`, `Worktree:`, `Base:`, `Attempt: n/budget`, `Files-in-scope:` (comma- or semicolon-separated; paths may hold spaces), `Test-command:` (JSON argv; omit without a test runner) and `Brief-file:` (the same text at `.workflow/briefs/<slug>/<role>-a<n>.md`). Never a gate agent on a gate path, an Editor step, an adviser, `cto` or `technical-architect`; risk flag keeps `backend-engineer` and `sdk-platform-engineer` on Claude, L keeps `netcode-engineer`. Vendor = `dispatch-external.ps1 -Route`; state the pick in one line; log row `vendor` = `<vendor>:<model>/<effort>`.
- Worktree steps: `lane-worktree.ps1 -New` from the feature branch HEAD (`/fix`: the current HEAD). A Claude implementer sent into one gets the `Worktree:` absolute path, no `isolation`; `-Snapshot` before, `-Stray` after (a stray path → `Partial`). After `Done`: serial and `/fix` → `lane-worktree.ps1 -Apply`, then the step's normal compile/test check here; lane A → its Lanes merge. Once the work is committed or merged → `lane-worktree.ps1 -Clean` (`/feature` step 4 and CP4, `/fix` step 5); never on an uncommitted `-Apply`.
- Rework of a vendor-authored step (a `Partial` retry, review findings) goes to the same vendor in a fresh worktree from the current HEAD, with `Resume-session:` when its last return names a `Session:`.
- Claude saver: `claude` state `saver` → every eligible implementer step goes to Codex first, even where its chain lists Claude first; `stop` → finish the step, save state (`records.py feature update`, `next_step`), start no dispatch, tell the main GD the reset time.

## Stop rule
- Attempts per task, across re-dispatches of the same task: S 2, M 3, L 4; `/fix` sizes by what the fix touches; other unsized routes 2. The main session's failed compile check or test run after a `Done` return counts as one attempt. Budget used up → `technical-architect` root-causes once (brief: every attempt's return + `git diff` of the touched paths) → the owner gets one more dispatch → fails → stop. A failed fix verification is a fix round, not also an attempt; a change-request rework item is a new task with a fresh budget.
- Round caps: review 3 · QA sign-off 2 · per bug: fix 2, review 3 · feature rework M 6, L 8 (work sent back after any gate, CP3 drift or a reopened bug). Hook `round-cap.ps1` counts the events it sees — a failed gate round, `Not signed off`, a `Verify:` brief whose `Repro:` reproduces — charged by the brief's `Feature:` / `Bug:` / `Target:` line; it blocks dispatches and workflow launches past a cap. The state file (feature registry) or bug record holds only events the hook cannot see (workflow review rounds, CP3 drift, a main-GD-reported reopen, CP4 fix-gaps rework); used = registry or bug database + hook. `Failed` returns are attempts, not rounds.
- Same step fails twice for the same cause (repeated findings, same failing test, reopened bug), or a counter reaches its cap → `technical-architect` root-causes once (`records.py feature stop-rule <slug> <counter> --extra-dispatch unused`, or `bugs.py stop-rule`) → the owner gets one more dispatch → fails again → stop. Report to the main GD: what was tried, last verified state, next best action.
- `Infeasible:` in a return (a budget, platform, engine or spec limit no retry can change) → no retry; `technical-architect` confirms it → main GD: drop, waive the constraint, or change direction.
- `Blocked` with `Summary: vendor exhausted until <time>`, `vendor off`, `vendor unavailable: <class>` or `model retired: <id>` is neither an attempt nor a round. Exhausted, off or unavailable → its `Next-vendor` in the same worktree, brief adds `Partial state from <vendor>: <changed list> — review before building on it`; a `downgrade` entry needs one `AskUserQuestion` first (wait for reset recommended) and a `decisions` row kind `vendor-downgrade`; none left → tell the main GD each reset time, no retry loop. Retired, or `Needs main GD: run codex login` → tell the main GD; never another model silently.
- The main GD may order an extra round; state the cost first, then `records.py feature extra-round <slug> <counter> +n --note <the order> --by "main GD"`, which records it and raises that cap (a bug: `bugs.py extra-round`, which does both).

## State (main session is the only writer)
- Per M/L feature (skill `records`): its registry record over tracked `.workflow/features.jsonl`, its rows in `.workflow/features/<slug>/*.csv`, its Request and Spec in `.workflow/features/<slug>.md` — template in `/feature`. Bugs: `bugs.py` (skill `bugs`) over tracked `.workflow/bugs.jsonl`, `bugs.py list --feature <slug>`; `.workflow/bugs.db` is its cache.
- Resume a session from `records.py feature show <slug>` (`cp`, `next_step`); an un-migrated file from its `CP:` line.
