# T0 prereq — tool versions and login state

Run: 2026-11-30, main GD approval D-005. `<scratch>` = `~\AppData\Local\Temp\claude\<session>\scratchpad\mvw-probe` (raw outputs stay there, never in the repo).

| Check | Command | Result |
|---|---|---|
| Codex CLI | `codex --version` | `codex-cli 0.172.0` |
| Codex exe | `(Get-Command codex).Source` | `~\AppData\Local\Programs\OpenAI\Codex\bin\codex.exe` (junction to `~\.codex\packages\standalone\current\bin`; native standalone install, not npm) |
| Login | `codex login status` | yes (exit 0). Logged-out shape: exit 1, stdout `Not logged in` (see probe-P-unavailable) |
| dotnet | `dotnet --version` | `8.0.424` |
| pwsh | `pwsh --version` | `PowerShell 7.7.0` |
| git | `git --version` | `git version 2.56.1.windows.1` |
| git-lfs | `git lfs version` | `git-lfs/3.8.1 (GitHub; windows amd64; go 1.27.3; git a662a6db)` |

Model catalog (`codex debug models`, no model call) lists these slugs: `gpt-6.2-sol`, `gpt-6.2-astra`, `gpt-6.1-sol`, `gpt-6.1-terra`, `gpt-6-sol`, `gpt-6-luna`, `gpt-6-astra`, `gpt-5.6-sol`, `gpt-5.6-terra`, `gpt-5.6-luna`, `codex-auto-review`, `gpt-reserve`. Every id in the spec's `tiers`/`chains` (`gpt-6.2-astra`, `gpt-6.2-sol`, `gpt-6-luna`, `gpt-6.1-terra`) is present.

`codex exec` flags relevant to the dispatcher (from `codex exec --help`, 0.172.0): `--json`, `-o/--output-last-message`, `--output-schema`, `-s/--sandbox read-only|workspace-write|danger-full-access`, `-C/--cd`, `--skip-git-repo-check`, `--ephemeral`, `--ignore-user-config`, `--ignore-rules`, `--trust` (persists project trust to `$CODEX_HOME/config.toml`), `--dangerously-bypass-hook-trust` (per invocation), `-p/--profile`, `--add-dir`, `resume`, `fork`. Prompt from stdin when the prompt is `-` or absent.

Real auth was never read, copied or modified. No probe used `--trust` against the real `CODEX_HOME`.
