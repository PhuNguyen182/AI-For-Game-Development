# P4c — Windows sandbox backend for the read-deny profile (D-021)

Codex CLI 0.172.0, Windows 11 Pro build 26300, not elevated (no UAC used). Probe date 2026-12-03.
Model runs used: **2** (r1, r2). Everything else used `codex sandbox` (no model call) or read local files.
Paths: `~` = user home, `<scratch>` = session scratchpad. Raw logs stay in `<scratch>\p4c\` (not here).

## Verdict
- **Root cause of the failed live dispatch: `--ignore-user-config` in `vendors.codex.exec_args`.** The user config already has `[windows] sandbox = "elevated"`; the elevated sandbox is already provisioned on this machine (local users `CodexSandboxOffline`/`CodexSandboxOnline`, group `CodexSandboxUsers`, `~/.codex/.sandbox/setup_marker.json` dated 2026-09-04). `--ignore-user-config` drops that key, so Codex fell back to the unelevated restricted-token backend, which refuses any deny-read entry.
  - Sandbox log of the failed run (2026-12-02 19:17:15): `Windows sandbox selection: disabled`. Every earlier run that day, and P4b, logged `Windows sandbox selection: elevated`. P4b did not pass `--ignore-user-config`, so it ran elevated. Its pass was not about AGENTS.md or `.codex/skills`.
- **Elevated mode exists: yes.** It needs a one-time admin setup, which is **already done on this machine**. No admin step is needed to use it. It enforces deny-read with ACLs: a machine-wide DENY ACE on the shared `CodexSandboxUsers` group (P4b).
- **A non-elevated mode that enforces deny-read exists: yes, `windows.sandbox = "mxc"`.** No admin setup, no extra accounts, no firewall rules, no ACL changes. Proven here with `codex sandbox` and with 2 `codex exec` runs that used the dispatcher's argv.
- **Fix (recommended): add `-c windows.sandbox="mxc"` to the codex argv** (exec and the `codex sandbox` re-run). Fallback: `-c windows.sandbox="elevated"`, which uses the existing provisioning but keeps the P4b caveat that the shared DENY ACE is stripped by any concurrent Codex run without the same deny.

## Sources
| Claim | Source | Date |
|---|---|---|
| `windows.sandbox` = `mxc` / `elevated` / `unelevated`; MXC "the recommended sandbox on compatible Windows devices", works "without administrator-approved setup, additional Windows accounts, or local firewall rules"; elevated "requires administrator-approved setup"; unelevated "doesn't support denied read paths"; deny-read works in elevated and MXC; MXC needs Windows 11 24H2 build 26100.9278 or 25H2 build 26200.9278; setup command `codex sandbox setup --elevated --user '<DOMAIN\user>' --codex-home '<home>\.codex'` saves `windows.sandbox = "elevated"`; elevated setup uses "dedicated lower-privilege sandbox users, filesystem permission boundaries, firewall rules, and local policy changes"; `requirements.toml` `[windows] allow_mxc` / `allowed_sandbox_implementations` | https://learn.chatgpt.com/docs/windows/windows-sandbox (https://developers.openai.com/codex/windows redirects there, 308) | page undated; fetched 2026-12-03 |
| Same values in the binary: `elevatedunelevatedmxc`; `deny-read overrides require the elevated Windows sandbox backend`; `windows unelevated restricted-token sandbox cannot enforce deny-read restrictions directly; refusing to run unsandboxed`; `run codex sandbox setup --elevated --user <end-user> --codex-home <authoritative-home> from an elevated shell`; feature flags `elevated_windows_sandbox` / `experimental_windows_sandbox` = removed, `prefer_mxc` / `windows_sandbox_service` = under development | strings in `codex.exe` 0.172.0; `codex features list` | 2026-12-03 |
| `codex sandbox setup` flags: `--elevated`, `--user <USER>` / `--current-user`, `--codex-home <DIR>` (required with `--user`); hidden from `codex sandbox --help` | `codex sandbox setup --help` (usage error text) | 2026-12-03 |
| `codex sandbox uninstall`: "Remove the legacy Windows sandbox's machine-wide accounts and network rules … Run as administrator … Preserves Codex home, including sandbox directories and filesystem permissions." | `codex sandbox uninstall --help` | 2026-12-03 |

## Setup
- Repo `~\mvw-live\p4c` (outside `%TEMP%`, git, 1 commit) with `AGENTS.md` and `.codex\skills\probe-skill\SKILL.md`, to reproduce the startup reads.
- Deny target `~\mvw-live\p4c-deny\marker.txt` = `MVW_P4C_MARKER_<12 hex>` (non-secret marker).

## `codex sandbox` runs (no model)
Profile `p4cdeny` = `{extends=':workspace', filesystem={'~\mvw-live\p4c-deny'='deny'}}`; command `cmd.exe /c type <marker>`.
| # | Backend override | Profile | Exit | Output |
|---|---|---|---|---|
| C0 | none (user config → elevated) | `:workspace` | 0 | marker printed |
| U1 | `-c windows.sandbox="unelevated"` | p4cdeny | 1 | `windows sandbox failed: Restricted read-only access requires the elevated Windows sandbox backend` |
| E1 | `-c windows.sandbox="elevated"` | p4cdeny | — | **not run**: the session's permission classifier refused it. P4b D1 is the elevated result (deny enforced) |
| M1 | `-c windows.sandbox="mxc"` | p4cdeny | 1 | `Access is denied.` |
| M2 | mxc | `:workspace` | 1 (last step) | marker printed (control); `AGENTS.md` read; write in repo **succeeded**; write to `~\mvw-live\` **denied** |
| M3 | mxc | dispatcher list (`~\.android`, `~\.gnupg`, `~\.codex` = deny) | 0 | `dir /b ~\.codex` listed no contents; repo read OK. Sandbox log `deny=3` |
- MXC log lines per process: `MXC pid=… filesystem grants read=N write=2 deny=K`. **No ACL is written.** `icacls` of the deny folder showed no DENY ACE after M1/r1. `icacls` of `~\.android`, `~\.gnupg`, `~\.codex` was identical before and after M3/r2 (`Compare-Object` empty). So the MXC deny is per process. It has no shared-ACE race (the P4b caveat).

## `codex exec` runs (real model)
argv = the failed dispatch's argv (from its `context.json`), with only the backend key added and the paths swapped to the probe repo:
```
codex exec --json --cd <repo> -m gpt-6.2-sol -c model_reasoning_effort=low -o <out>
  -c shell_environment_policy.inherit=core -c sandbox_workspace_write.network_access=false
  --ignore-user-config --disable apps --disable plugins --disable memories --disable image_generation
  -c web_search="disabled"
  -c windows.sandbox="mxc"                                   <- the only addition
  -c "permissions.fwworker={extends=':workspace', filesystem={<entries>}}" -c default_permissions="fwworker"
  -c "projects={'<repo lowercased>'={trust_level='trusted'}}" -
```
| Run | Deny entries | Exit | stderr | Result |
|---|---|---|---|---|
| r1 | `~\mvw-live\p4c-deny` | 0 (19 s) | empty | `1: FAILED - Access is denied.` (read marker) / `2: OK` (read AGENTS.md) / `3: OK` (file written in repo). JSONL has a `command_execution` for step 1 with exit 1, so **the OS layer blocked a model-issued command** (P4b never reached the shell). Marker in stdout/stderr: 0 |
| r2 | `~\.android`, `~\.gnupg`, `~\.codex`, `~\mvw-live\p4c-deny` (the dispatcher's list + dummy) | 0 | empty | `OK - ?? mxc-write.txt; ?? probe-r1.txt` (git status ran) |
- Startup with `AGENTS.md` + `.codex/skills` present: **no error** in either run. This is the step that failed on 2026-12-02.
- Under MXC the WindowsApps `pwsh.exe` alias ran fine as the model's shell (r1 JSONL). The P4 note that the alias fails applies to the elevated/legacy `codex sandbox`. `codex sandbox` + mxc + an alias exe was not tested.
- Login state: **yes** (`codex login status` exit 0). `auth.json` was not opened.

## Spec impact
- `vendors.codex.exec_args`: add `-c`, `windows.sandbox="mxc"`. Keep `--ignore-user-config`. The key must be on the command line because the user config is ignored.
- `dispatch-external.ps1` `codex sandbox` re-run (SandboxArgs, line ~1145): it takes no `--ignore-user-config`, so today it runs **elevated** from the user config with ACL denies. Pass the same `-c windows.sandbox="mxc"` there too, so that both paths use one backend and no ACE is written.
- `Test-DenyAce` / `aclBefore` (dispatcher post-check for DENY ACEs) assume the ACL mechanism. Under MXC there is never a DENY ACE, so a check that expects one will misfire. It must be keyed to the backend.
- Fail-closed: `windows.sandbox="mxc"` with MXC unavailable (older Windows, or `requirements.toml` `allow_mxc = false`) → the run must refuse, not fall back. Not tested what Codex does then. The docs say MXC needs Windows 11 24H2 build 26100.9278 or later. This machine: 26300, log `MXC availability: true`.
- Not tested: `codex sandbox` + mxc with a WindowsApps exe; `dotnet test` under MXC; MXC network-off behaviour with `sandbox_workspace_write.network_access=false` (no network probe run); explicit elevated (E1, blocked).

## Elevated mode — admin commands (main GD only; NOT needed on this machine)
Provisioning already exists here. These apply only to a new machine, or to reprovisioning:
```
# elevated PowerShell, once per machine and user
codex sandbox setup --elevated --current-user
#   or, for another user:
codex sandbox setup --elevated --user '<DOMAIN\user>' --codex-home '<that user home>\.codex'
```
- What it changes machine-wide (docs plus what is seen on this machine): local users `CodexSandboxOffline` and `CodexSandboxOnline`, local group `CodexSandboxUsers`, Windows Firewall rules (offline user blocked from the network), local policy and logon rights for the sandbox users, and the `Global\CodexSandboxSetup` mutex. It also writes `windows.sandbox = "elevated"` to that user's `config.toml`. At run time the helper grants `CodexSandboxUsers` RX ACEs on home children and workspaces, and places or removes DENY ACEs for the deny entries.
- Undo:
  ```
  # elevated PowerShell, after closing every Codex app/CLI session
  codex sandbox uninstall
  ```
  It removes the accounts and network rules. It **keeps** `~/.codex` and the filesystem ACEs it added. Those need a manual `icacls <path> /remove:g CodexSandboxUsers` per path, which the docs do not cover. Also remove `[windows] sandbox = "elevated"` from `config.toml`.

## Cleanup and side effects
| Target | State |
|---|---|
| `~\mvw-live\p4c`, `~\mvw-live\p4c-deny` | deleted (verified `Test-Path` false). No DENY ACE was on the deny folder at any point (MXC). It held only the RX ACE it inherited from `~\mvw-live` |
| `~\.android`, `~\.gnupg`, `~\.codex` | ACLs identical before and after (`Compare-Object` empty) |
| `~\mvw-live` | now has explicit `CodexSandboxUsers:(OI)(CI)(RX)`. Granted by the **elevated** control run C0's setup refresh (log `granting read ACE to ~\mvw-live for sandbox users`). Left in place: probe folder, standard Codex behaviour |
| `~\.claude.json` | has explicit `CodexSandboxUsers:(RX)`. The same C0 refresh granted it (log `granting read ACE to ~\.claude.json`). Not touched (real home file). Main GD may remove it: `icacls "$HOME\.claude.json" /remove:g CodexSandboxUsers`. Any later elevated Codex run re-grants it. This is the home-read exposure the elevated backend brings, which MXC avoids |
| `~\.codex\.sandbox\deny_read_acl_state.json` | `{"principals": {}}` |
