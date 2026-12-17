# QA plan — multi-vendor-workers (qa-lead, Mode: Plan, 2026-12-17)

Verbatim from the qa-lead Plan return. Main GD decisions on it: D-027 (L1+L2 allowed, E1-E5 added, G1/G3 accepted as LIM-020/LIM-021).

## Test Plan - multi-vendor-workers
- **Size:** L, risk flag yes. Full depth. Verification means running. Reading code, or the L-0xx log rows alone, never counts.
- **Floor (profile `n/a - framework repo`):** `routing.md` has no profile row for this repo. The floor is the `CLAUDE.md` test command row: HK + VS + RC + `/verify-layer`, plus `vendor-sync -Check`. The plan covers all of it. Nothing below the floor is declined.
- **Open bugs:** none (`bugs.py list --feature multi-vendor-workers --open` returned nothing). Checklist item: n/a.
- **Untestable claims:** none. Every AC is runnable here or sits in the gap list below.

### Gaps stated from the start
| # | Gap | Owner / handling |
|---|---|---|
| G0 | No Unity project, so no Editor, device, perf, netcode or playtest coverage. Code Coverage is never cited. Executors `qa-automation-engineer`, `playtest-tester`, `performance-qa-engineer` and `build-release-engineer` are not used. | n/a, framework repo |
| G1 | Linux/macOS: the `.githooks` sh templates have only run under Git for Windows sh (L-003). The VS disp parts skip off Windows (LIM-011). AC9, AC10 and AC21-AC22 are untested on Linux/macOS. Only LIM-009 (mode bit) and LIM-011 (VS disp parts skip) touch this, and both are pending, not accepted. | Main GD: accept as a `limitations` row (recommended), or order a run on a Linux/macOS runner by `ci-cd-engineer` |
| G2 | Hook file mode. The spec file contract says generated `.githooks/*` are tracked as `100755`. LIM-009 says they were recorded as `100644`. | New check N8 below decides it. If the mode is 100644, the main session runs `git add --chmod=+x` (cheap, no new row) or the main GD accepts LIM-009 |
| G3 | AC38: the VS-AUTO fixture JSON is shaped from the Claude Code docs (P-c). No real statusline payload was ever captured. | Main GD: accept as a `limitations` row, or one manual capture in a live session. The feature is opt-in and off by default, so I recommend the row |
| G4 | A real usage-limit event cannot be triggered on Pro. AC15 uses the fake codex with the P-d wording. This is already stated in the CP2 spec (P-d). | Residual risk, no new row |

### Run order (main session, one tree)
Run every command from the repo root. Write the redacted `.md` report to `.workflow/evidence/multi-vendor-workers/attempt-2/qa-report.md`. Raw logs stay local, which means gitignored.

0. **Tree identity.** Record `git rev-parse HEAD` and `git rev-parse HEAD:.claude`. Record `git status --porcelain` (only `.workflow/` records may differ). Record `git diff --stat f8864b7 HEAD -- .claude AGENTS.md .agents .codex .githooks docs .gitignore .gitattributes` (expect empty). Record versions: pwsh 7.x, `powershell.exe` 5.1, git, python3, dotnet, `codex --version`, `git lfs version`. Any `.claude/` or generated-file change after this point voids the run, and everything is re-run.
1. `pwsh -NoProfile -File .claude/tools/vendor-sync.ps1 -Check` must exit 0.
2. `pwsh -NoProfile -File .claude/skills/verify-layer/scripts/verify.ps1` must exit 0. Record the warning count.
3. HK + VS child on pwsh 7: `pwsh -NoProfile -File .claude/hooks/tests/run.ps1`. HK on 5.1: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File ...run.ps1`. VS counts come only from the pwsh 7 run. Under 5.1 the VS child prints an `OBS` skip, which must not be counted as a pass.
4. `pwsh -NoProfile -File .claude/tools/tests/vendor.tests.ps1`, standalone. Then `-Only disp` three more times, to measure the flaky VS-STATUS-RACE (FW-0075) spread. All runs must report 0 FAIL.
5. `python3 -I .claude/skills/records/scripts/test_records.py`.
6. **ID sweep.** Take every test-id family from the spec's `## Tests` tables, and check that each has at least one PASS line and no FAIL line in the captured output. List every `OBS`/skip line, and map each one to an accepted LIM or to a G-row. A count of "706 PASS" alone is not evidence.
7. New checks N1-N8 below.
8. Live runs L1-L3 below, after a quota approval.

### Per AC
Codes: **R** = re-run on the final tree, with the ids named. **X** = existing live row, cited only where the code path has not changed since. **N** = new check.

| AC | Evidence that counts | Executor |
|---|---|---|
| 1 | N1: redo the line-union check (`3af374b^:core.md` vs current core.md + shared.md) as a saved script and output in attempt-2. L-043 is a CP3 result and was never kept as an artifact. Accept only the deviations that map to File-contract text (the Commits split, and the last Tools line). | MS |
| 2 | R VS-GEN-DET. Add N2: scan the working-tree outputs for BOM, CR and absolute paths (`C:\`, `C:/Users`). `git ls-files --eol` must show `i/lf w/lf`. | MS |
| 3 | R VS-GEN-STALE-{edit,input,delete,extra} and VL-STALE. The real tree must show `-Check` exit 0 (step 1). | MS |
| 4 | R VS-AGENTS-SIZE, VS-PRIMITIVES and VL-PRIMITIVE-PLANT. Record the actual AGENTS.md byte size. Add the boundary case from E2. | MS |
| 5 | R VS-SKILL-EXPORT. Add the boundary case from E3. | MS |
| 6 | R VS-ELIGIBILITY-LINT and VL-SCHEMA-ENUM. Add the table-driven case from E1. | MS |
| 7 | R HK-ADAPT-* on pwsh 7 and 5.1. | MS |
| 8 | R for (a)-(g): HK-SECRET-{write,patch}, VS-DISP-SECRET-{tracked,untracked}, HK-NATIVE-SECRET-{commit,push}, VS-DISP-BRIEF-SECRET, VS-LANE-APPLY-SECRET. X L-025 and L-036 predate L-039 (hook launcher change), so they are superseded by L1. | MS |
| 9 | R HK-NATIVE-COMMIT-{block,clean,nopwsh} and HK-NATIVE-PUSH (real git). Windows only (G1). | MS |
| 10 | R HK-LFS-{chain,post,missing,none}. G1 applies. | MS |
| 11 | R VS-SYNC-HOOKS-a..g. The system scope is waived by LIM-013, accepted. | MS |
| 12 | R VS-DISP-RENDER and VS-DISP-INVALID-{field,enum,json}. | MS |
| 13 | R VS-DISP-MISMATCH, VS-DISP-TESTFAIL and VS-DISP-SCOPE. X L-020..L-037. | MS |
| 14 | R VS-DISP-PROTECTED-{workflow,claude,inscope,generated}. | MS |
| 15 | R VS-DISP-LIMIT, VS-DISP-SKIP-EXHAUSTED, VS-DISP-RESET and VS-STATUS-RACE, with the step 4 repeats. Add the limit-wording cases from E4. X L-022. | MS |
| 16 | R VS-DISP-MODEL. N5: if `codex --version` is not `0.172.0` (probe-prereq), re-run P3 and P-u. They cost no quota. | MS |
| 17 | R VS-DISP-REFUSE-{role,gate,risk,netcodeL,worktree,base,dirty,secretfile}, DENY-MAIN, HOOKTRUST and CANARY. The ID sweep must show all 8 names. X L-021 (OS deny). | MS |
| 18 | R RC-LogVendor-*: the default `claude`, the `codex:gpt-6.2-sol/medium` form, a bad shape refused, and legacy-header migration with byte-equal other cells. | MS |
| 19 | R HK-RC-PROXY-{dispatch,count} and HK-LOCK-PROXY. Add the live proxy case P under L2, which uses the real `Agent(external-worker)`. | MS |
| 20 | R VS-RULES. N3: loop `codex execpolicy check` over all 22 forbidden prefixes (the ones `vendor-sync` wrote to `framework.rules`), and over the 4 prefixes that must stay allowed (`git status`, `dotnet test`, `pwsh -File`, `python -I`). It uses no model call. This closes most of LIM-014. | MS |
| 21 | R VS-DISP-ARGV and VS-DISP-STDIN. The shell metacharacter value must arrive as literal text. | MS |
| 22 | R VS-DISP-ATTACH and VS-DISP-TIMEOUT. Add the grandchild kill from E5. | MS |
| 23 | R VS-STATUS-SET, VS-STATUS-OFF and VS-STATUS-JSON. X L-020 (built by Codex). | MS |
| 24 | L1 on the final tree (X L-025 and L-036 predate L-039). | MS |
| 25 | L2 on the final tree, dispatched through the real proxy. X L-021, L-033 (code-reviewer Approve, consumed as given) and L-037 predate L-038. | MS plus the consumed `code-reviewer` verdict |
| 26 | R `/verify-layer` whole layer, exit 0. Add N6: the spec's quoted routing.md and core.md bullets against the current files. Every difference must trace to a `decisions` row, or I return it as spec drift (`Needs-decision`, `main-gd`). | MS |
| 27 | R HK-EVIDENCE-RAW-{jsonl,patch}. Add N7: `git check-ignore -v` on one path from each of the 5 families. Also `git ls-files .workflow/evidence` must list no `.jsonl`, `.json`, `.patch` or `.log`. | MS |
| 28 | R VS-LANE-NEW, APPLY-{exact,untracked,binary} and REFUSE-{head,overlap,check}. X the live `-Apply` rows (L-020..L-037). LIM-019 (staged index after a refusal) is accepted. | MS |
| 29 | R VS-DISP-NOMIRROR. | MS |
| 30 | R VS-DISP-FIX, plus the fix/SKILL.md contract string in `/verify-layer`. | MS |
| 31 | R VS-ROLE-BODY and VL-ROLE-NOAGENT-{pass,fail}. X L-020. | MS |
| 32 | R HK-LOCK-WT-{acquire,acquire-none,check-cd,check-project} and VS-LANE-STRAY. X L-022. | MS |
| 33 | X L-022 only. No re-run: it needs a real Claude agent plus the fake. The literal clauses "Stray empty" and "its own quota row" are waived by LIM-016 (main GD, accepted). It counts as waived, not as unsupported. | MS |
| 34 | R VS-DISP-UNAVAILABLE-{auth,network,server,start}, PRECEDENCE and LOGIN. Live L3 (no quota) on the final tree, because L-030 changed the login pre-check after probe-P-unavailable. | MS |
| 35 | R RC-LogByVendor-{feature,all,json,exclude}. Add N4: an independent oracle that tallies `log.csv` vendor prefixes in python3 -I, excluding `main session` and `Notes` rows, compared with `csv render log --by vendor` for `--feature`, `--all` and `--json`. Usage figures: LIM-017 is accepted. | MS |
| 36 | R VS-DISP-RESUME, RESUME-MOVED and RESUME-FALLBACK. X L-029. LIM-006 and LIM-018 are accepted (the live return was `Partial`, with host re-run 14/14). | MS |
| 37 | R VS-ROUTE-{normal,saver,stop,off,exhausted,risk,netcodeL,gate}. | MS |
| 38 | R VS-AUTO-{on,on-refuse,off,off-untouched,derive,manual-refused}. G3 applies. | MS |

### Edge cases worth adding (only where they change what a test proves)
- **E1, AC6:** `verify.ps1:383` hardcodes the Editor-role list. The suite flips only `gameplay-engineer`, `playtest-tester`, `product-owner` and `code-reviewer`. Add a table-driven case that flips each of the 9 Editor-only roles, 3 advisers and 3 gate agents in a temp `vendors.json`. A typo in one list entry would otherwise pass unseen. Owner: the main session, as a new part case.
- **E2, AC4:** only 24,001 B is tested. Add exactly 24,000 B to confirm it passes.
- **E3, AC5:** the 1,024-char limit is only scanned on the real exports. Add a source skill whose `description + when_to_use` totals 1,024 (passes) and 1,025 (the generator or verify must refuse). The spec does not say which refuses, so the case records the actual behaviour.
- **E4, AC15:** `fake-codex.ps1:177` emits only `Try again at 3:45 PM.` The spec's "else now + cooldown" branch is untested for a limit. Add `Try again later.` (cooldown, state `exhausted`, `reset_at` about now + 60 min). Add the dated form from P-d (`Dec 18th, 2026 3:45 PM`). Add `12:05 AM` and `12:05 PM` parsing.
- **E5, AC22:** `VS-DISP-TIMEOUT` asserts that only the recorded fake PID is gone, but the spec says "the process tree is killed" (the code does `Kill($true)`). Add a fake that spawns a sleeping grandchild, and assert the grandchild is dead after the timeout. A real worker spawns pwsh and dotnet children.
- **N8 (a check, not a suite case):** `git ls-files -s .githooks` must show 100755 (G2).
- **N5:** `codex debug models` (no model call) must still list every id used in `vendors.json` tiers and chains.

### Live runs (main GD asked again: they spend ChatGPT Pro quota)
All of them run on the fixture `~\mvw-live\game`, after the main session runs `framework-sync` Update into it from the final tree and `vendor-sync -Check` there exits 0.
- **L1 (AC24, AC8b):** one Codex run in a fresh worktree whose task attempts an `apply_patch` of a runtime-built fake key. Pass when the hook denies it through the current launcher, the file is never created, and the dispatcher does not echo the key. Reason: L-039 changed the launcher after L-036.
- **L2 (AC25, AC19 live, and the control for L1):** one small clean csharp-engineer task, dispatched through the real `Agent(subagent_type: external-worker)`, with the brief at `.workflow/briefs/...`. Pass when: the proxy return is byte-equal to the run's `envelope.txt`; the returned status is `Done` through the sandbox-only upgrade path (dispatcher host re-run exit 0); `changed` equals `git status`; `-Apply` followed by the main session's `dotnet test` passes; `.workflow/editor.lock` is unchanged; the round-cap dispatch count is recorded; nothing under `.workflow/` was written by the worker; the events JSONL is refused by pre-commit. A clean write that is not denied also shows the launcher does not false-deny. L-038 changed the Partial upgrade after L-037, and no run exists with the real proxy.
- **L3 (AC34, no quota):** run the dispatcher with an empty temp `CODEX_HOME`. Expect `Blocked`, `vendor unavailable: auth`, `Needs main GD: run codex login`, no model call, and `Next-vendor` set. Never read or copy `~/.codex/auth.json`. Afterwards run `-SetStatus codex=ok`, and delete the temp folder.
- **Quota cost:** 2 Codex runs plus 1 haiku proxy dispatch. If the main GD declines L1 or L2, AC24 and AC25 stay `unsupported` on the final tree, because their live rows predate the L-038 and L-039 code changes.

### Dropped for scope
- Mutation or negative-control sweeps beyond those in the spec.
- Re-running the review gates (r3 verdicts are consumed as given) and probes P2, P4 and P4b (sandbox facts, re-run only if the Codex version drifts).
- Any Code Coverage figure, any perf or device pass, and a Linux/macOS run unless the main GD orders it (G1).

## Coverage
- **Main session:** steps 0-7, the L1-L3 live runs, the line-union script, the ID sweep, all E-cases and N-checks, and the QA report.
- **`code-reviewer` / `security-reviewer`:** nothing new. Their r3 verdicts and L-033 are consumed, never re-decided.
- **Unity QA agents:** nothing (G0).

## Exit criteria
1. The QA report records the tree id (HEAD sha plus `HEAD:.claude`) and versions. It shows exit codes and PASS/FAIL/OBS counts for every command in steps 1-5, with the raw log path for each.
2. 0 FAIL in every run. Three `-Only disp` repeats plus the standalone run all show 0 FAIL, and the spread is reported. VS counts come only from pwsh 7.
3. The ID sweep shows every spec test-id family with a PASS and no FAIL. Every skip or OBS line is mapped to an accepted LIM or a G-row. An unmapped skip counts as unsupported.
4. N1-N8 and E1-E5 have a recorded result, with failing behaviour reported rather than the assertion weakened. A failing result is filed as a bug and goes through `/fix`.
5. L1-L3 each cite their run dir and the redacted evidence. They show the vendor status reset to `ok` afterwards (`-Status`) and the fixture synced from the final tree.
6. Every AC is traced `claimed -> report line + evidence path` or marked `unsupported`. A criterion narrowed by a limitation must point at an accepted row. Rows with `accepted_by` = "pending: shown at CP4" (LIM-005, LIM-007 to LIM-012) are not acceptances. I list under Gaps any of them that narrows a criterion, and G1 to G3 if no accepted row covers them.
7. Sign-off returns `Not signed off` while any AC is unsupported or any bug of this feature is unsettled (none today). The QA sign-off cap is 2 rounds.
