# P-d re-check on codex-cli 0.178.0 (CP4, product-owner F2)

- Date: 2026-12-17. No model call, no quota: byte search of the installed binary `~/AppData/Local/Programs/OpenAI/Codex/bin/codex.exe` (400,628,016 B).
- Why: `limit_patterns` / `reset_patterns` in `.claude/vendors/vendors.json` came from the 0.172 strings (P-d). Codex auto-updated to 0.178 (FW-0079); N5 re-checked P3 and P-u but not P-d.

| String in vendors.json patterns | Hits in 0.178 |
|---|---|
| `hit your usage limit` (`(?i)you.?ve hit your usage limit`) | 7 — e.g. "…ve hit your usage limit. Upgrade to Pro (…) visit …/settings/usage to purchase more credits", "…ve hit your usage limit for …" |
| `usage_limit_reached` | 35 |
| `usage_not_included` | 10 |
| `quota_exceeded` | 11 |
| `rate_limit_exceeded` | 13 |
| `out of credits` | 5 |
| `rate limit exceeded` | 7 |
| `Too Many Requests` | 2 |
| `usage limit reached` | 0 (pattern kept as a spare; the other patterns cover the live wording) |
| reset: `Try again at` / `try again at` | 2 / 1 ("… Try again at ", "… or try again at ") |
| reset: `Try again in` / `try again in` | 3 / 1 |
| `Try again later` / `try again later` | 5 / 2 (cooldown branch, E4 `later`) |

Result: PASS. The 0.178 limit and reset wording still matches the dispatcher patterns. Residual: a real limit event has still never been observed (G4); keep the first real `events.jsonl` and confirm it classified `exhausted`.
