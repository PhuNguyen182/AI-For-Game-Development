# PreToolUse adapter for another vendor's agent (.codex/hooks.json): reads the vendor's hook input once, maps it to the
# Claude shape (ConvertFrom-VendorHookInput in common.ps1) and runs the gate scripts Claude Code runs, each as a child fed
# the Claude-shaped JSON with FRAMEWORK_HOOK_VENDOR=claude:
#   Bash, PowerShell     git-guard when the command holds git, pre-commit on a commit or --continue, pre-push on a push,
#                        editor-lock -Mode check on unity; a patch body in the command also goes through secret-scan.
#   Write, Edit          secret-scan (Codex apply_patch arrives as one of these).
# -Check shell|write names the hooks.json entry and sets the time budget (shell 110 s, write 13 s, inside the 120 s and
# 15 s entry timeouts); the checks follow the tool that arrived.
# The first child that blocks gives the verdict through Write-HookVerdict: Codex ignores exit 2 and blocks only on the
# JSON deny on stdout (probe P2). Fails closed: unreadable input, an unknown shape, a bad parameter, a child that fails or
# runs out of time, and any error here all deny.
# Runs only from a main checkout: hooks run outside the worker's sandbox, and the worker can write its worktree, so a copy
# of this script in a linked worktree denies before it loads common.ps1 or a gate from there. The hooks.json launcher
# (vendor-sync.ps1) starts the main checkout's copy. The gates get FRAMEWORK_SECRET_SCAN_NO_EXEMPT=1: every write here is
# worker output, so no file is exempt from the secret scan (common.ps1 Test-SecretScanExempt).
param([string]$Vendor = 'codex', [string]$Check = '')

# Needs nothing from common.ps1, so a common.ps1 that fails to load still denies.
function Deny-Call([string]$Message) {
    if ((Get-Command Write-HookVerdict -ErrorAction SilentlyContinue) -and $script:VendorName) { Write-HookVerdict $script:VendorName $Message }
    $m = [regex]::Replace(($Message -replace '\\', '\\' -replace '"', '\"' -replace "`r?`n", '\n' -replace '[\x00-\x1F]', ' '), '[^\x00-\x7F]', '?')
    [Console]::Out.WriteLine('{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"' + $m + '"}}')
    [Console]::Out.Flush()
    exit 0
}
$script:VendorName = $null
trap { Deny-Call "Blocked: the vendor hook failed ($_) - the call was not checked." }

# Only a main checkout in no other repository runs this: a .git file in this folder or any folder above it marks a linked
# worktree (or a submodule); a second .git entry above the checkout marks a repository nested in another one (a worktree
# under .claude/worktrees/ whose .git file was swapped for a `git init` folder); and no copy under .claude/worktrees/ runs.
# A copy in no repository at all (a test's temp copy) runs.
$here = [IO.Path]::GetFullPath($PSScriptRoot)
if (($here.Replace('\', '/') + '/') -match '(?i)/\.claude/worktrees/') {
    Deny-Call "Blocked: vendor-hook.ps1 runs from under .claude/worktrees/ ($here), which a worker can write - the call was not checked. Regenerate .codex/hooks.json with vendor-sync.ps1 so the hook runs from the main checkout."
}
$repos = 0
$up = $here
while ($up) {
    $dotGit = [IO.Path]::Combine($up, '.git')
    if ([IO.File]::Exists($dotGit)) {
        Deny-Call "Blocked: vendor-hook.ps1 runs from inside the linked worktree $up, which the worker can write - the call was not checked. Regenerate .codex/hooks.json with vendor-sync.ps1 so the hook runs from the main checkout."
    }
    if ([IO.Directory]::Exists($dotGit)) { $repos++ }
    if ($repos -gt 1) {
        Deny-Call "Blocked: vendor-hook.ps1 runs from a repository nested inside another one ($up holds a .git folder too) - the call was not checked. It runs only from a main checkout."
    }
    $up = [IO.Path]::GetDirectoryName($up)
}

. "$PSScriptRoot/common.ps1"

$v = ([string]$Vendor).Trim().ToLowerInvariant()
if ('codex', 'claude' -notcontains $v) { Deny-Call "Blocked: vendor-hook.ps1 -Vendor '$Vendor' is not codex or claude - the call was not checked." }
$script:VendorName = $v
$budgetMs = switch (([string]$Check).Trim().ToLowerInvariant()) { 'shell' { 110000 } 'write' { 13000 } default { 0 } }
if (-not $budgetMs) { Deny-Call "Blocked: vendor-hook.ps1 -Check '$Check' is not shell or write - the call was not checked." }
$clock = [Diagnostics.Stopwatch]::StartNew()

$in = Read-HookInput -NoEofWait -Vendor $v -TimeoutMs 5000
if (-not $in -or -not (Test-HookObject $in.tool_input)) { Deny-Call "Blocked: the $v hook input is unreadable or of a shape the framework hooks do not know - the call was not checked." }

$psExe = (Get-Process -Id $PID).Path
$utf8 = New-Object Text.UTF8Encoding $false

# Runs one gate script on $Payload. Returns when it passes; denies on a block, a failure or the time budget.
function Invoke-Gate([string]$Script, [string[]]$GateArgs, $Payload, [hashtable]$EnvVars = @{}) {
    $left = $budgetMs - [int]$clock.ElapsedMilliseconds
    if ($left -lt 1000) { Deny-Call "Blocked: the vendor hook ran out of time before $Script - the call was not checked." }
    $words = @('-NoProfile', '-NonInteractive')
    if ($env:OS -eq 'Windows_NT') { $words += @('-ExecutionPolicy', 'Bypass') }
    $words += @('-File', (Join-Path $PSScriptRoot $Script)) + @($GateArgs)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $psExe
    $psi.Arguments = (@($words | ForEach-Object { ConvertTo-NativeArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8
    $psi.StandardErrorEncoding = $utf8
    $psi.EnvironmentVariables['FRAMEWORK_HOOK_VENDOR'] = 'claude'
    $psi.EnvironmentVariables['FRAMEWORK_SECRET_SCAN_NO_EXEMPT'] = '1'
    foreach ($k in $EnvVars.Keys) { $psi.EnvironmentVariables[$k] = [string]$EnvVars[$k] }
    $p = [Diagnostics.Process]::Start($psi)
    $outRead = $p.StandardOutput.ReadToEndAsync()
    $errRead = $p.StandardError.ReadToEndAsync()
    $bytes = $utf8.GetBytes((ConvertTo-Json -InputObject $Payload -Depth 8 -Compress))
    try { $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.Close() } catch {}
    if (-not $p.WaitForExit($left)) {
        try { $p.Kill() } catch {}
        Deny-Call "Blocked: $Script did not finish in time - the call was not checked."
    }
    $p.WaitForExit()
    $err = $errRead.GetAwaiter().GetResult().Trim()
    [void]$outRead.GetAwaiter().GetResult()
    if ($p.ExitCode -eq 0) { return }
    if ($err.Length -gt 4000) { $err = $err.Substring(0, 4000) + ' ...' }
    if ($p.ExitCode -eq 2) { Deny-Call (First $err "Blocked by $Script.") }
    Deny-Call "Blocked: $Script failed (exit $($p.ExitCode)) - the call was not checked. $err"
}

$tool = [string]$in.tool_name
if ('Bash', 'PowerShell' -ccontains $tool) {
    $cmd = [string]$in.tool_input.command
    if ($cmd -match '(?i)git') { Invoke-Gate 'git-guard.ps1' @() $in }
    if ($cmd -match '(?is)git.*(?:commit|--continue)') { Invoke-Gate 'pre-commit.ps1' @() $in }
    if ($cmd -match '(?is)git.*push') { Invoke-Gate 'pre-push.ps1' @() $in }
    if ($cmd -match '(?i)\bunity\b') {
        # A worker's session has no CLAUDE_PROJECT_DIR: from a linked worktree the Editor lock lives in its main checkout.
        $lockEnv = @{}
        if (-not $env:CLAUDE_PROJECT_DIR) {
            $holder = Get-GitCheckout ([string]$in.cwd)
            if ($holder -and (Test-Path -LiteralPath (Join-Path $holder '.git') -PathType Leaf)) {
                try { $lockEnv['CLAUDE_PROJECT_DIR'] = Get-BugsRoot $holder } catch {}
            }
        }
        Invoke-Gate 'editor-lock.ps1' @('-Mode', 'check') $in $lockEnv
    }
    # A patch run through the shell (apply_patch <<'EOF' ... EOF) writes files too.
    $at = $cmd.IndexOf('*** Begin Patch', [StringComparison]::Ordinal)
    if ($at -ge 0) {
        $patchIn = ConvertFrom-VendorHookInput ([pscustomobject]@{ session_id = $in.session_id; cwd = $in.cwd; hook_event_name = 'PreToolUse'; tool_name = 'apply_patch'; tool_input = [pscustomobject]@{ command = $cmd.Substring($at) } }) 'codex'
        if (-not $patchIn) { Deny-Call 'Blocked: a patch in the command cannot be read - it was not scanned for secrets.' }
        Invoke-Gate 'secret-scan.ps1' @() $patchIn
    }
}
elseif ('Write', 'Edit', 'MultiEdit', 'NotebookEdit' -ccontains $tool) { Invoke-Gate 'secret-scan.ps1' @() $in }
else { Deny-Call "Blocked: the vendor hook has no checks for tool '$tool' - the call was not checked." }
exit 0
