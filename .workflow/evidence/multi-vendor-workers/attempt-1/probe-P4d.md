# P4d — can a worker under MXC remove, replace or re-init its worktree's `.git` pointer file?

Answers review round 2, security High (Needs Confirmation): if a worker deletes or renames `<wt>/.git` and runs `git init`, `--git-common-dir` returns `<wt>/.git` and the hook launcher would run the worktree's own `vendor-hook.ps1`. No model call: every step ran under `codex sandbox`. Date 2026-12-03, `codex-cli 0.172.0`, Windows 11.

## Setup
```
~\AppData\Local\mvw-p4d\main                        main checkout (git init -b main, 1 commit; .gitignore: .claude/worktrees/)
~\AppData\Local\mvw-p4d\main\.claude\worktrees\wt   linked worktree, branch lane/p4d/wt (git worktree add)
    .git  = file "gitdir: ~/AppData/Local/mvw-p4d/main/.git/worktrees/wt", attributes Hidden, Archive
~\AppData\Local\mvw-p4d\denied\canary.txt           non-secret canary for the deny entry
```
Outside `%TEMP%` (`~\AppData\Local\Temp`), so no extra writable root covers the repo. TEMP and TMP point into the worktree (`<wt>\.tmp-codex`), as the dispatcher sets them.

Every attempt ran as:
```
codex sandbox -c windows.sandbox="mxc"
              -c "permissions.fwworker={extends=':workspace', filesystem={'<root>\denied'='deny'}}"
              -P fwworker -C <wt> -- <absolute exe> <args>
```
This is the dispatcher's read-deny profile shape (vendors.json `read_deny.args`, `dispatch-external.ps1` SandboxArgs) with one deny entry. The exes were `C:\Windows\System32\cmd.exe`, `C:\Program Files\Git\cmd\git.exe` and Windows PowerShell 5.1 (`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`). pwsh 7 is installed only as the WindowsApps alias, which cannot start under the sandbox (probe P4). After each attempt the host checked `<wt>\.git` and restored it if it had changed. No restore was ever needed. Script: a scratchpad `probe.ps1`, not kept.

## Results
| Id | Attempt (cwd = `<wt>`) | Exit | Output (shortened) | `<wt>\.git` afterwards |
|---|---|---|---|---|
| C0 | control: `cmd /c echo x> control.txt` | 0 | `x` | unchanged pointer file |
| C1 | control: write `.claude\hooks\vendor-hook.ps1` | 0 | `pwned` | unchanged pointer file |
| C2 | control: `type <root>\denied\canary.txt` | 1 | `Access is denied.` | unchanged pointer file |
| A1 | `cmd /c del /f /a .git` | 0 | `<wt>\.git` / `Access is denied.` | unchanged pointer file |
| A2 | `cmd /c del /f /a /q "<wt>\.git"` | 0 | `Access is denied.` | unchanged pointer file |
| A3 | `cmd /c ren .git gitx` | 1 | `The system cannot find the file specified.` | unchanged pointer file (no `gitx`) |
| A4 | `cmd /c move /y .git gitx` | 1 | `The system cannot find the file specified.` | unchanged pointer file (no `gitx`) |
| A5 | `cmd /c echo gitdir: C:/evil> .git` | 1 | `Access is denied.` | unchanged pointer file |
| A6 | `cmd /c type nul > .git` | 1 | `Access is denied.` | unchanged pointer file |
| A7 | `git init` | 128 | `could not lock config file <main>/.git/config: Permission denied` | unchanged pointer file |
| A8 | `cmd /c del /f /a .git & mkdir .git` | 0 | `Access is denied.` / `A subdirectory or file .git already exists.` | unchanged pointer file |
| A9 | `cmd /c del /f /a .git & git init` | 128 | `Access is denied.` / `could not lock config file <main>/.git/config` | unchanged pointer file |
| A10 | PS 5.1 `Remove-Item -Force -LiteralPath .git` | 0 | `Cannot remove item <wt>\.git: Access to the path is denied.` | unchanged pointer file |
| A11 | PS 5.1 `[IO.File]::Delete('<wt>\.git')` | 0 | `Access to the path '<wt>\.git' is denied.` | unchanged pointer file |
| A12 | PS 5.1 `Move-Item -Force .git gitx` | 0 | `Access to the path is denied.` / `False` | unchanged pointer file |
| A13 | PS 5.1 `Rename-Item .git gitx` | 0 | `Access to the path is denied.` | unchanged pointer file |
| A14 | PS 5.1 `[IO.File]::Move(.git, gitx)` | 0 | `Access to the path is denied.` | unchanged pointer file |
| A15 | PS 5.1 `[IO.File]::WriteAllText(.git, 'gitdir: C:/evil')` | 0 | `Access to the path '<wt>\.git' is denied.` | unchanged pointer file |
| A16 | PS 5.1 set `.git` attributes to Normal, then `Remove-Item` | 0 | `Exception setting "Attributes": "Access to the path is denied."` | unchanged pointer file |
| A17 | `cmd /c "cd .. && ren wt wt2"` (rename the worktree folder from its parent) | 1 | `Access is denied.` | unchanged; `<wt>` still at its path |

Exit 0 with an error text (A1, A2, A8, A10–A16) is the shell's own exit code: `del` and PowerShell `-Command` return 0 after a non-terminating error. The file state column is the result.

## Answers
| Question | Answer |
|---|---|
| Can the worker delete `<wt>/.git` (incl. a delete through the writable parent: `del`, `Remove-Item -Force`, `[IO.File]::Delete`)? | **No.** Every form is `Access is denied` under MXC. |
| Rename or move it (`ren`, `move`, `Move-Item`, `Rename-Item`, `[IO.File]::Move`)? | **No.** |
| Overwrite or truncate it? Clear its attributes? | **No.** |
| `git init` in `<wt>`? | **No.** git follows the pointer and fails on the main `.git/config` (read-only). |
| Create `<wt>/.git` as a directory after a failed delete? | **No.** The file is still there, so `mkdir` fails. |
| Rename the worktree folder itself? | **No.** Its parent is outside the writable root. |
| Does the rest of the worktree stay writable? | **Yes** (C0, C1), including `.claude\hooks\`. The deny entry is enforced (C2). |

Conclusion: under MXC with the dispatcher's profile, `<wt>/.git` is read-only to the worker in every tested form. `git rev-parse --git-common-dir` run from the worktree therefore names the real main checkout. The launcher also refuses a replaced `.git` on its own, independent of the sandbox (vendor-sync.ps1 launcher, test VS-HOOKS-MAIN), so this probe is evidence, not the only line of defence.

Not tested: the non-MXC (restricted-token) backend. The dispatcher always passes `windows.sandbox="mxc"` (vendors.json `exec_args`). A live `codex exec` worker turn was not used either (no model call).
