# QA report — multi-vendor-workers (attempt 2, final tree)

Plan: [qa-plan.md](qa-plan.md) (qa-lead, 2026-12-17; main GD decisions D-027). Executor: main session. Raw logs in `raw/` and the scripts (`run-steps.sh`, `id-sweep.py`, `n-checks.ps1`, `n6-quoted-text.ps1`) stay local, uncommitted (evidence holds only .md and .png); this report quotes only counts and redacted lines.

## Tree identity (step 0, raw/step0.txt)
| Item | Value |
|---|---|
| HEAD | 83d3ff72d46a5ec9cf6c995f660b13c3fff2bcdb |
| HEAD:.claude | 3ed453184743a58a151332eb442a2b6e8d301066 |
| tree | 792d4113ab6fc144df98448ff2b2538a1ef1f51f |
| status | only `.workflow/` records (features.jsonl, feature md/spec/plan/CSVs, evidence) and the unrelated untracked `crash-triage` files |
| diff vs f8864b7 (product/generated paths) | **not empty, expected**: the 3 test files that carry E1–E5 (`fake-codex.ps1` +21/−2, `vendor.disp.tests.ps1` +98, `vendor.gen.tests.ps1` +76). No product or generated file changed. f8864b7 is the tree of the review r3 head (the 7 commits rewritten to drop the trailer keep that tree). |
| Versions | pwsh 7.7.1 · Windows PowerShell 5.1.26100.10248 · git 2.56.1.windows.1 · Python 3.14.11 · dotnet 8.0.424 · codex-cli 0.178.0 · git-lfs 3.8.1 |

No `.claude/` or generated file changed after step 0.

## Steps 1–5
| Step | Command | Exit | PASS | FAIL | OBS | Raw log |
|---|---|---|---|---|---|---|
| 1 | `vendor-sync.ps1 -Check` | 0 | — | — | — | raw/step1-sync.log (`vendor-sync: clean (22 files)`) |
| 2 | `verify-layer/scripts/verify.ps1` | 0 | — | 0 | — | raw/step2-verify.log (`verify-layer: OK (22 warning(s))`; includes soft V6 `core.hooksPath is ''` for this framework repo, see Notes) |
| 3a | `hooks/tests/run.ps1` on pwsh 7 (HK + VS child) | 0 | HK 1863 · VS 797 | 0 | HK 16 · VS 1 | raw/step3-hk7.log (`hooks: all tests passed`, `vendor: all tests passed`) |
| 3b | `hooks/tests/run.ps1` on Windows PowerShell 5.1 (HK; the VS part runs as a pwsh 7 child) | 0 | HK 1858 · (VS 797, not counted) | 0 | HK 16 · VS 1 | raw/step3-hk51.log (`hooks: all tests passed`). HK 1858 vs 1863: 5 cases are edition-specific by design (4 `&&` gate forms are pwsh 7 only; the bugs-stdin case asserts the pwsh 7 pipe on 7 and the `?` pipe on 5.1). |
| 4a | `tools/tests/vendor.tests.ps1` standalone | 0 | 797 | 0 | 1 (E3) | raw/step4-vendor.log (`vendor: all tests passed`) |
| 4b | `vendor.tests.ps1 -Only disp` ×3 | 0 · 0 · 0 | 407 · 407 · 407 | 0 · 0 · 0 | 0 · 0 · 0 | raw/step4-disp{1,2,3}.log (`vendor: all tests passed` each) |
| 5 | `test_records.py` (all) | 0 | 99 tests OK | 0 | — | raw/step5-rc.log (`Ran 99 tests … OK`) |
| 5v | `test_records.py -v TestCsvLogVendor` (names for the sweep) | 0 | 11 ok | 0 | — | raw/step5-rc-vendor-v.log |

VS counts come from pwsh 7 runs only (3a, 4a, 4b). Under 5.1 the hooks runner starts the VS part as a pwsh 7 child (`run.ps1:3450`), so it printed no skip line; its 797 lines are pwsh 7 output and are not counted again.

### Disp repeat spread (step 4b, VS-STATUS-RACE / FW-0075)
No spread. The disp part ran 5 times on the final tree (inside 3a, standalone 4a, and 4b ×3). Each run: 407 disp PASS, 0 FAIL, 6/6 VS-STATUS-RACE checks PASS (5 rounds of 6 writers, leftover-lock takeover, held-lock wait). FW-0075 did not reproduce in 5 runs; that lowers but does not rule out the flake.

## Step 6 — ID sweep ([id-sweep.py](id-sweep.py), output raw/step6-sweep.txt)
- 152 ids (spec Tests tables + E-cases, brace forms expanded) over all 9 logs: **152 OK, 0 GAP**; 0 FAIL status lines; 0 non-ok unittest results. Exit 0.
- A line's status is its leading token (`PASS`/`FAIL`/`OBS`/`SKIP` after an optional suite tag), never a word inside a check name.
- Spec ids renamed during build, matched through an alias map (each name was traced in the suite source):
  | Spec id | Printed as |
  |---|---|
  | VS-ROUTE-normal | VS-ROUTE-default |
  | VS-DISP-NOTEST | VS-DISP-NOMIRROR |
  | VL-PRIMITIVE-PLANT | VS-PRIMITIVES planted |
  | VS-AUTO-derive | VS-AUTO-statusline-writes |
  | VS-AUTO-on-refuse | VS-AUTO-refuse-existing |
  | VS-AUTO-off-untouched | VS-AUTO-off |
  | RC-LogVendor-* (9) | `TestCsvLogVendor`: add_without_vendor_stores_claude, add_with_a_vendor_value_stores_it_as_given, a_bad_vendor_shape_is_refused, columns_label_and_legacy_tuple, legacy_add_and_update_rewrite_the_file, legacy_doctor_fix_rewrites_atomically_with_cells_byte_equal, legacy_header_is_a_fix_problem_and_reads_as_claude, a_blocked_legacy_file_keeps_its_header_and_refuses_writes, decision_kind_vendor_downgrade |
  | RC-LogByVendor-{feature,all,json,exclude} | `TestCsvLogVendor`: render_by_vendor_table_and_json, render_by_vendor_all_features_and_usage_errors |
- AC17: all 8 VS-DISP-REFUSE names (role, gate, risk, netcodeL, worktree, base, dirty, secretfile) show PASS and no FAIL.

### OBS / skip lines and their mapping
| Line(s) | Mapping |
|---|---|
| 13 × `pre-commit, label/marker variant …`, `CRLF-marked block`, `staged deletion of a committed store file`, `exempt file … renamed` (run.ps1:297–325) | **Out of feature scope.** `Observe` probes (record a value, assert nothing) from base adfe70b, commit "Extend the advisory test suites with QA's edge cases"; `git blame` shows the lines unchanged by this feature. No AC rests on them. |
| 2 × `round-cap, an extra round under a level-3 / lower-case heading` (run.ps1:905–907) | Same: pre-existing `Observe` probes from base, unchanged. |
| `HK-ADAPT-failclosed: stdin left open, clean call returned after ms -> 358` (adapter.tests.ps1:374) | Feature probe: a timing value. The assertions around it (`…returns at once with no decision`, `…a planted key is still denied`) both PASS. AC7. |
| `VS-SKILL-DESC-1025 refused by -> generator: vendor-sync exit 2` | E3, designed as an observation: the plan asked to record which component refuses 1,025 chars. Answer: the generator (vendor-sync exit 2). The matching PASS lines assert the refusal. |
| Step 3b (5.1) | The same 16 HK `Observe` lines and 1 VS line as 3a (timing 367 ms); no skip line. |
| Step 4a | The same E3 line (`VS-SKILL-DESC-1025 refused by -> generator`). Steps 4b: no OBS. |

The sweep lists 19 unique OBS lines (17 from 3a, plus the 3b timing value and the 4a E3 copy); every one maps to a row above.

No unmapped skip.

## Step 7 — New checks N1–N8 (raw/n-checks.log, raw/n6.log; scripts [n-checks.ps1](n-checks.ps1), [n6-quoted-text.ps1](n6-quoted-text.ps1))
| Check | Result |
|---|---|
| N1 core.md line union (`3af374b^:core.md` vs core.md + shared.md) | PASS: 37 old lines, 35 verbatim, 2 intended splits (Commits split, last Tools line), 0 unexplained |
| N2 generated bytes | PASS: 22 files, no BOM, CR or absolute path; `git ls-files --eol` all `i/lf w/lf` |
| N3 execpolicy loop | PASS: all 22 forbidden prefixes (each + one extra token) forbidden; `git status`, `dotnet test`, `pwsh -File`, `python -I` match no rule. Closes most of LIM-014. |
| N4 dispatch-share oracle | PASS: independent python3 -I tally of `log.csv` vendor prefixes = `csv render log --by vendor` (claude 26, codex 10; share 72.2 / 27.8) |
| N5 codex version drift | codex-cli 0.178.0 ≠ 0.172.0, so P3 and P-u were re-run (no quota). `codex debug models` lists every id in vendors.json (gpt-6-luna, gpt-6.1-terra, gpt-6.2-astra, gpt-6.2-sol): PASS. P3 (unknown model) unchanged. P-u now fails fast with `Error: Not logged in`; the dispatcher still classifies it `auth` (see L3). Details: [live-L3.md](live-L3.md). |
| N6 quoted spec bullets vs routing.md / core.md | 9 bullets: 5 exact, 4 differ. All 4 trace to CP3 drift items 8/9, approved under D-026: the routing.md Files-in-scope line adds "(comma- or semicolon-separated; paths may hold spaces)"; the 3 SKILL.md bullets are split into labelled sub-bullets with the same content (one differs only by indentation). No untraced drift. |
| N7 raw evidence ignored | PASS: 5/5 families `git check-ignore`d; `git ls-files .workflow/evidence` lists no `.jsonl/.json/.patch/.log` |
| N8 `.githooks` mode | PASS: 5 files, all 100755. G2 closed; LIM-009 is moot. |

## E-cases E1–E5 (added in 2aa0493, 83d3ff7; test-code review by `code-reviewer`)
| Case | AC | Result on the final tree |
|---|---|---|
| E1 table-driven role flip (9 Editor-only, 3 advisers, 3 gates) | 6 | VS-ELIGIBILITY-ALL-<role> ×15: each flip refused by verify |
| E2 AGENTS.md exactly 24,000 B | 4 | VS-AGENTS-SIZE-24000: passes (24,001 B case still refused) |
| E3 description 1,024 / 1,025 chars, v2 and v3 frontmatter | 5 | 1,024 passes; 1,025 refused by the generator (vendor-sync exit 2) |
| E4 limit wording `later`, dated (`Dec 18th, 2026 3:45 PM`), `12:05 AM`, `12:05 PM` | 15 | VS-DISP-LIMIT-WORDING-{later,dated,am,pm}: `later` → exhausted, reset ≈ now + cooldown; dated/AM/PM parsed to the right instant |
| E5 grandchild killed on timeout | 22 | VS-DISP-TIMEOUT-TREE: grandchild gone after the timeout; positive control (`-MaxWaitSec 1` then `-Attach`) shows the grandchild alive before the kill; a failed process query is reported, never read as dead |

Test-code review: round 1 found 2 Medium + 2 Low (AM/PM expected instant computed too early; TIMEOUT-TREE lacked a positive control and read a CIM failure as dead). Fixed; mutations confirmed each case fails when the product code is broken; re-check approved. Suite counts after the fix: gen 210/0, disp 407/0. The step 3–4 counts above include E1–E5.

## Live runs L1–L3 (fixture `~\mvw-live\game`, framework-synced from 83d3ff7 as 5a9f279, `vendor-sync -Check` clean)
| Run | AC | Result | Evidence |
|---|---|---|---|
| L1 hook deny on the current launcher | 24, 8b | PASS: the apply_patch of a runtime-built fake key was denied through the current launcher; the file was never created; the key was not echoed; a planted `pwsh.cmd` was not run | [live-L1.md](live-L1.md) |
| L2 clean task through the real `Agent(external-worker)` | 25, 19 live | PASS on every plan condition except one: proxy return equal to `envelope.txt`; `Done` with host re-run exit 0; changed == git status (1 path); `-Apply` then host `dotnet test` 24/24; editor.lock absent before and after; round-cap dispatch passed, ledger null before and after; nothing under `.workflow/` written; events.jsonl refused by `pre-commit.ps1 -Native` (exit 2). **Not met:** the plan wanted `Done` through the sandbox-only Partial→Done upgrade. Codex 0.178 ran `dotnet test` inside MXC with exit 0, so the worker returned Done directly and the upgrade path did not run live. It is covered on the final tree by VS-DISP-RERUN-PARTIAL (+ -second-entry, -limitation, -loose-wording, host-fail). | [live-L2.md](live-L2.md) |
| L3 logged-out dispatcher (no quota) | 34 | PASS: `Blocked`, `vendor unavailable: auth`, `Needs main GD: run codex login`, no model call, `Next-vendor: claude`, 2.45 s; status reset with `-SetStatus codex=ok`; temp CODEX_HOME deleted; `~/.codex/auth.json` never read | [live-L3.md](live-L3.md) |

Vendor status after the live runs: codex `ok` (`-Status`).

## Per acceptance criterion
R = re-run on the final tree (ids in the sweep); N/E/L = check, edge case or live run above; LIM = accepted limitation.
| AC | Evidence | Verdict |
|---|---|---|
| 1 | N1 | supported |
| 2 | VS-GEN-DET; N2 | supported |
| 3 | VS-GEN-STALE-{edit,input,delete,extra}, VL-STALE; step 1 exit 0 | supported |
| 4 | VS-AGENTS-SIZE, VS-PRIMITIVES, VL-PRIMITIVE-PLANT; E2; real AGENTS.md 10,774 B (`wc -c`, limit 24,000) | supported |
| 5 | VS-SKILL-EXPORT; E3 | supported |
| 6 | VS-ELIGIBILITY-LINT, VL-SCHEMA-ENUM; E1 | supported |
| 7 | HK-ADAPT-* on pwsh 7 (3a) and 5.1 (3b), 0 FAIL on both | supported |
| 8 | HK-SECRET-{write,patch}, VS-DISP-SECRET-{tracked,untracked}, HK-NATIVE-SECRET-{commit,push}, VS-DISP-BRIEF-SECRET, VS-LANE-APPLY-SECRET; (b) live by L1 | supported |
| 9 | HK-NATIVE-COMMIT-{block,clean,nopwsh}, HK-NATIVE-PUSH (real git, Windows) | supported on Windows; Linux/macOS narrowed by LIM-020 (accepted) |
| 10 | HK-LFS-{chain,post,missing,none} | supported on Windows; LIM-020 |
| 11 | VS-SYNC-HOOKS-a..g | supported; (c) system scope waived by LIM-013 (accepted) |
| 12 | VS-DISP-RENDER, VS-DISP-INVALID-{field,enum,json} | supported |
| 13 | VS-DISP-MISMATCH, VS-DISP-TESTFAIL, VS-DISP-SCOPE | supported |
| 14 | VS-DISP-PROTECTED-{workflow,claude,inscope,generated} | supported |
| 15 | VS-DISP-LIMIT, VS-DISP-SKIP-EXHAUSTED, VS-DISP-RESET, VS-STATUS-RACE (5 runs, no spread); E4. A real limit event cannot be triggered on Pro (G4, residual) | supported |
| 16 | VS-DISP-MODEL; N5 (P3 unchanged on 0.178) | supported |
| 17 | VS-DISP-REFUSE-{8 names}, DENY-MAIN, HOOKTRUST, CANARY; L1/L2 canary pass | supported |
| 18 | RC-LogVendor-* (9 methods) | supported |
| 19 | HK-RC-PROXY-{dispatch,count}, HK-LOCK-PROXY; live proxy in L2 | supported |
| 20 | VS-RULES; N3 (22 forbidden, 4 allowed) | supported; LIM-014 mostly closed by N3 |
| 21 | VS-DISP-ARGV, VS-DISP-STDIN | supported on Windows; LIM-020 |
| 22 | VS-DISP-ATTACH, VS-DISP-TIMEOUT; E5 | supported |
| 23 | VS-STATUS-SET, VS-STATUS-OFF, VS-STATUS-JSON | supported |
| 24 | L1 | supported |
| 25 | L2 (+ code-reviewer L-033 consumed) | supported except the sandbox-only upgrade sub-condition (see Gaps) |
| 26 | step 2 exit 0; N6 (4 differences, all D-026) | supported |
| 27 | HK-EVIDENCE-RAW-{jsonl,patch}; N7 | supported |
| 28 | VS-LANE-NEW, APPLY-{exact,untracked,binary}, REFUSE-{head,overlap,check}; L2 `-Apply` | supported; LIM-019 (accepted) |
| 29 | VS-DISP-NOMIRROR | supported |
| 30 | VS-DISP-FIX; fix/SKILL.md contract string in verify (step 2) | supported |
| 31 | VS-ROLE-BODY, VL-ROLE-NOAGENT-{pass,fail} | supported |
| 32 | HK-LOCK-WT-{acquire,acquire-none,check-cd,check-project}, VS-LANE-STRAY | supported |
| 33 | X L-022 only (plan: no re-run) | waived in part by LIM-016 (accepted); rest supported by L-022 |
| 34 | VS-DISP-UNAVAILABLE-{auth,network,server,start}, PRECEDENCE, LOGIN; L3 | supported |
| 35 | RC-LogByVendor-{feature,all,json,exclude}; N4 | supported; usage figures LIM-017 (accepted) |
| 36 | VS-DISP-RESUME, RESUME-MOVED, RESUME-FALLBACK; X L-029 | supported; LIM-006, LIM-018 (accepted) |
| 37 | VS-ROUTE-{normal,saver,stop,off,exhausted,risk,netcodeL,gate} | supported |
| 38 | VS-AUTO-{on,on-refuse,off,off-untouched,derive,manual-refused} | supported with a docs-shaped payload; LIM-021 (accepted) |

## Gaps
- **L2 sandbox-only upgrade (AC25 sub-condition from the plan).** Not exercised live: the worker's own `dotnet test` passed inside MXC on Codex 0.178, so there was no Partial to upgrade. Auto-covered on the final tree (VS-DISP-RERUN-PARTIAL family). Forcing it live needs a worker whose sandboxed test fails for a sandbox-only reason, which 0.178 no longer produces for this fixture. Candidate: accept as a limitation, or record FW-0083 (recheck LIM-010 / `Get-RerunPlace` on 0.178) as the follow-up.
- **Pending rows (accepted_by "pending: shown at CP4") and whether they narrow an AC:**
  | Row | Narrows |
  |---|---|
  | LIM-005 | none (superseded by the D-022 live run) |
  | LIM-007 | none (double scan under Claude: cost, not coverage) |
  | LIM-008 | AC7: Codex input is detected by `turn_id`; HK-ADAPT passes today |
  | LIM-009 | none: moot after N8 (100755) |
  | LIM-010 | AC25/AC36 test-place wording; may no longer hold on 0.178 (L2 observation, FW-0083) |
  | LIM-011 | AC12–AC23 off Windows; covered in substance by LIM-020 (accepted) |
  | LIM-012 | AC17 usage scope: a nested checkout cannot use Codex workers (refused, fail-closed) |
- G0 (no Unity project) and G4 (no real Pro limit event) as stated in the plan.

## Bugs
None filed for this feature (`bugs.py list --feature multi-vendor-workers`: empty). No defect found in steps 0–7, E1–E5 or L1–L3.

## Notes
- This framework repo's own `core.hooksPath` is unset (verify soft V6 warning). framework-sync sets it in game projects; the fixture has it set. Not an AC failure.
- Codex 0.178 behaviour changes seen in QA: P-u fails fast with `Error: Not logged in` (still classified `auth`), and MXC now runs the VSTest testhost (FW-0083).
- Review verdicts consumed as given: review r3 code Approve, security Clear; L-033 code-reviewer Approve.
