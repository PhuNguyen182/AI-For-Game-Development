# P-d — usage-limit and reset wording (no model call)

The installed Codex is a native standalone binary (`~\.codex\packages\standalone\current\bin\codex.exe`, 416,707,888 bytes, 0.172.0), not an npm package. Strings came from `LC_ALL=C grep -aoiE` over the binary.

## Commands
```
grep -aoiE "[[:print:]]{0,160}(usage limit|rate limit)[[:print:]]{0,200}" codex.exe | sort -u
grep -aoiE "[[:print:]]{0,120}(try again (at|in)|usage_limit_reached|usage_not_included|resets_at|UsageLimitExceeded|You.{1,4}ve hit your usage limit)[[:print:]]{0,160}" codex.exe | sort -u
dd ... around the "Try again at " offset (331441015)
```

## Exact user-facing strings found (`’` is U+2019)
Usage limit:
- `You’ve hit your usage limit.`
- `You’ve hit your usage limit. ` (followed by a suffix)
- `You’ve hit your usage limit for ` (followed by a limit name)
- `You’ve hit your usage limit. Upgrade to Plus to continue using Codex (https://chatgpt.com/explore/plus),`
- `You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits`
- `You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits`
- `You’ve hit your usage limit. To get more access now, send a request to your admin`
- `Usage limit reached. You've reached your usage limit. Increase your limits to continue using codex.`
- `Usage limit reached` / `Your included usage is exhausted. Choose an option below to continue.` (TUI)
- `You're out of credits.` / `Your workspace is out of credits. Add credits to continue using Codex.`
- `Goal hit usage limits (/goal resume)`; `Automatically switched to <model> due to usage limits.`

Reset wording (adjacent string table, appended to the message above):
- ` Try again at <time>.`
- ` Try again later.`
- ` or try again at <time>.`
- ` or try again later.`
- Time format strings next to them: `%-I:%M %p` (same day, e.g. `3:45 PM`) and `%b %-d` + ordinal suffix (`st|nd|rd|th`) + `, %Y %-I:%M %p` (e.g. `Dec 1st, 2026 3:45 PM`). **Local time, no zone.**

Rate limit (transport level):
- `rate limit exceeded: `, `rate limit: `, `Rate limit reached` family, `client rate limiter delayed a request`
- Retry parsing regex in the binary: `(?i)try again in\s*(\d+(?:\.\d+)?)\s*(s|ms|seconds?)`
- A Python helper string: `return "429" in msg or "rate limit" in msg or "too many requests" in msg`

Error codes and wire fields:
- codes: `usage_limit_reached`, `usage_not_included`, `quota_exceeded`, `rate_limit_exceeded` / `RateLimitExceeded`, `UsageLimitExceeded` (fields `limit_id`, `resets_at`), `UsageLimitReachedError` (fields `plan_type`, `resets_at`, `rate_limit_reached_type`)
- `rate_limit_reached_type` values: `rate_limit_reached`, `workspace_owner_credits_depleted`, `workspace_member_credits_depleted`, `workspace_owner_usage_limit_reached`, `workspace_member_usage_limit_reached`
- Rate-limit snapshot: `rate_limits.primary|secondary.{used_percent, window_minutes, resets_at}` (`resets_at` = epoch seconds, `resets_at: number | null`).

## Where the snapshot appears (observed, P2 run)
`event_msg/token_count` entries in the session rollout file (`transcript_path`, `~\.codex\sessions\...\rollout-...-<thread_id>.jsonl`) carry `rate_limits.primary.{used_percent, window_minutes, resets_at}` after every turn. **`codex exec --json` stdout carries none of it** (0 matches across all probe outputs). No live usage-limit event was triggered (not reachable on this plan without exhausting quota).

## Spec branch
Specific strings found, so the generic fallback can be narrowed:
- `limit_patterns`: `(?i)you.?ve hit your usage limit|usage limit reached|usage_limit_reached|out of credits|rate limit (exceeded|reached)|\b429\b|quota_exceeded|usage_not_included`
- `reset_patterns`: `(?i)try again at (?<when>[^.]+)\.` → parse `when` as **local** time, formats `h:mm tt` or `MMM d<st|nd|rd|th>, yyyy h:mm tt`; `(?i)try again in\s*(?<n>\d+(?:\.\d+)?)\s*(?<u>ms|s|seconds?)`; `try again later` → cooldown 60 min.
- Optional, more exact: after a `Blocked` limit result, read the last `token_count` entry's `rate_limits.*.resets_at` (epoch) from the rollout at the session's `transcript_path`, so no message parsing is needed. That is new T7 scope; the main session decides.
