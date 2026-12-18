# QA live run L3 (AC34, no quota) and N5 re-probes P3 / P-u on codex-cli 0.178.0

Date: 2026-12-17. No model inference in any run below.

## L3 — dispatcher with codex logged out
- Fixture ~\mvw-live\game at 5a9f279 (framework 83d3ff7). Worktree .claude\worktrees\demo-damage-qa-auth-a1 (base 5a9f279). Brief .workflow\briefs\demo-damage\qa-auth-a1.md.
- Env: `CODEX_HOME` = a new empty folder outside %TEMP% (`~\mvw-live\empty-codex-home`); `~/.codex/auth.json` never read or copied.
- Command: `pwsh -NoProfile -File .claude/tools/dispatch-external.ps1 -BriefFile <brief> -MaxWaitSec 120` → exit 0, wall 2.45 s.

**Result: PASS**
| Expected | Got |
|---|---|
| Status Blocked | `Status: Blocked` |
| vendor unavailable: auth | `Summary: vendor unavailable: auth`; `Verified: codex login status: exit 1 · Not verified: codex not started` |
| Needs main GD: run codex login | `Needs main GD: run codex login` |
| No model call | codex exec never started (`Session: none`, `Events: none`); 2.45 s wall |
| Next-vendor set | `Next-vendor: claude` |
| Not an attempt | `Attempts: 0/3 - not counted (vendor unavailable: auth)` |
| Status file | `-Status` → `codex: unavailable (auth) until 2026-12-17T13:08:33+07:00` |
| Cleanup | `-SetStatus codex=ok` → `-Status` `codex: ok`; empty home folder deleted; worktree status 0 lines |

## P3 re-probe (model not found) — unchanged from 0.172
- Scratch repo (one empty commit), real login, `codex exec --json --sandbox read-only -m mvw-no-such-model -`, stdin `Reply with the word hi.` → exit 1, 7.2 s.
- Events (ids redacted): `thread.started`; `item.completed` error `Model metadata for \`mvw-no-such-model\` not found. Defaulting to fallback metadata...` (severity warning); `turn.started`; `error` `The 'mvw-no-such-model' model is not supported when using Codex with a ChatGPT account.`; `turn.failed` with the same message.
- Matches `vendors.json` `model_missing_patterns[0]` → `Blocked: model retired: <id>` path (VS-DISP-MODEL). Same shape as probe-P3.md (0.172).

## P-u re-probe (logged out) — changed in 0.178, still classified
- `CODEX_HOME` = empty scratch folder: `codex login status` → exit 1, `Not logged in` (as on 0.172).
- `codex exec --json -m gpt-6.2-sol -` → exit 1 in 1.2 s, no JSONL on stdout, stderr `Error: Not logged in. Run \`codex login\` or set CODEX_API_KEY.`
- 0.172 instead started a thread and retried ~19 s before `turn.failed` 401 (probe-P-unavailable.md). 0.178 refuses before any request.
- Effect on the dispatcher: none. The login pre-check (`codex login status`) already stops first (L3 above); if it were bypassed, the stderr text matches `vendors.json` `unavailable_patterns.auth` `(?i)\bnot logged in\b`.
- Scratch folders deleted after the probes.
