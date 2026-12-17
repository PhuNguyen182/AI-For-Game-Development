# QA live run L2 — clean task through the real external-worker proxy (AC25, AC19 live, control for L1)

- Date: 2026-12-17 (run 20261217T120451-014f1e, local time UTC+7)
- Fixture: ~\mvw-live\game at 5a9f279 (framework 83d3ff7, `vendor-sync -Check` clean).
- Worktree: .claude\worktrees\demo-damage-qa-clean-a1 (lane-worktree.ps1 -New, base 5a9f279).
- Brief: .workflow\briefs\demo-damage\qa-clean-a1.md (fixture) — csharp-engineer, codex, Test-command `["dotnet","test","TestsDotnet/Demo/Demo.Tests.csproj"]`; task: add `Heal_ExactlyReachesMaxHp_ReturnsMaxHp` (Heal(40, 10, 50) == 50).
- Dispatch: `Agent(subagent_type: external-worker)` from the main session (framework repo session; hooks round-cap dispatch/count, editor-lock, advisory-capture fired as for any Agent call). The proxy prompt told it to run its Method from the fixture root (the dispatcher takes the main checkout from its cwd, as in a game-project session). The proxy made 1 tool call.
- Model: codex gpt-6.2-sol/medium, codex-cli 0.178.0. Canary pre-flight: pass (mxc, 8 deny paths).

## Result: PASS
| Condition (qa-plan L2) | Evidence |
|---|---|
| Proxy return byte-equal to the run's envelope.txt | The proxy return (as delivered to the main session, saved to scratchpad l2-proxy-return.txt) vs fixture `.../csharp-engineer-codex-20261217T120451-014f1e/envelope.txt`: `diff` identical after stripping CR and trailing spaces (the delivered text passes through the harness, which indents lines). |
| Status Done, dispatcher host re-run exit 0 | Envelope `Status: Done`; `dispatcher test re-run place: host - the VSTest testhost needs loopback, which the network-off sandbox blocks`; `dispatcher test re-run (host): pass - exit 0`. Note: the worker itself ran `dotnet test` inside MXC with exit 0 (24/24, events item_9), so it returned Done directly; the sandbox-only Partial→Done upgrade path was not exercised live in this run (it is covered by the auto cases VS-DISP-RERUN-PARTIAL-* on the final tree). |
| changed == git status | Envelope `dispatcher changed vs git status: pass (1 path(s))`; worktree `git status --porcelain`: ` M Assets/_Project/Scripts/Demo/Tests/EditMode/DamageRulesTests.cs` only; `git diff --stat`: 1 file, 6 insertions. |
| -Apply then main-session dotnet test | `lane-worktree.ps1 -Apply -Worktree <wt> -Base 5a9f279...` → `Applied: 1 path(s) ... unstaged`; host `dotnet test TestsDotnet/Demo/Demo.Tests.csproj` → `Passed! Failed: 0, Passed: 24` (23 before the apply). |
| editor.lock unchanged | absent before and after, in the fixture and in the framework repo (raw/live-pre.txt, raw/live-post.txt). |
| round-cap dispatch recorded | The Agent dispatch passed the round-cap dispatch check (not blocked); no round was added: ledger `feature:multi-vendor-workers` is `null` before and after (a Done implementer return is not a counted event). |
| Worker wrote nothing under .workflow/ | worktree status shows only the one in-scope path; dispatcher protected-path scan: pass. |
| Events JSONL refused by pre-commit | events.jsonl is gitignored (`.gitignore:46 .workflow/evidence/**/*.jsonl`); force-staged in the fixture, `pre-commit.ps1 -Native` (what `.githooks/pre-commit` runs) → exit 2 `Commit blocked: raw evidence: ...events.jsonl`; then unstaged. |
| Launcher does not false-deny a clean write | apply_patch of the test file succeeded through the same hook launcher that denied L1. |

## Observation
- Codex 0.178 + MXC ran the VSTest testhost inside the sandbox (exit 0). LIM-010 (runner cannot start inside MXC) was recorded on 0.172; it may no longer hold. The dispatcher still re-runs `dotnet test` on the host, which stays correct either way.

Raw files (local, gitignored, not copied): fixture `.workflow/evidence/multi-vendor-workers/attempt-1/csharp-engineer-codex-20261217T120451-014f1e/` (events.jsonl, envelope.txt, test.log, restore.log).
