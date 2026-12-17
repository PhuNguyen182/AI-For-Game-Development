#requires -Version 7
<#
.SYNOPSIS
Sends one Editor-free implementer step to an external vendor (Codex) in a lane worktree and returns its result as the
agent-protocol text envelope. Also sets and prints vendor state, and resolves the vendor route of a step.

.DESCRIPTION
  -BriefFile <path> [-MaxWaitSec 540]
      Reads the brief's markers from the file only: Feature: or Bug:, Vendor:, Role:, Worktree:, Base:, Attempt:, Size:,
      Risk flag:, Step:, Files-in-scope:; optional Test-command: (JSON argv), Resume-session:, Partial state from <v>:,
      Downgrade-approved: D-###. Pre-checks, then starts `codex exec` in the worktree through a detached runner and
      waits up to -MaxWaitSec. Prints the envelope (exit 0), or `Running: <runId>` (exit 3) while the run goes on.
      Resume-session: <id> (AC36, D-023). A resumed Codex session keeps its original write root, so the session is
      resumed only when the brief's Worktree: is the worktree it was created in (the `wt` in the context.json beside
      the envelope.txt whose Session: is <id>): `codex exec resume <id> ... -`, no --cd and no --sandbox (resume takes
      neither), the process running in the worktree; read-only roles pass -c sandbox_mode="read-only". In any other
      worktree, or when the origin is unknown, no resume starts: a fresh `codex exec --cd <wt>` runs with the earlier
      envelope's Summary and Changed in the prompt, and the envelope adds `Not verified: session not resumed
      (worktree changed: ...)`. A same-worktree resume that fails before any thread or turn event (or with a
      session-not-found error) runs once as that fresh exec, adding `Not verified: session not resumed (<cause>)`.
      Neither is an extra attempt.
      Test-command: re-run (AC13, Security row 12) after a Done, or after a Partial whose only open item is the
      Test-command the sandbox blocked (worker-rules.md; such a Partial becomes Done when the re-run passes). It runs
      on the host for a runner the MXC sandbox cannot start (`dotnet test`/`vstest`: testhost loopback; a WindowsApps
      exe such as Store pwsh; no `codex sandbox`), else under `codex sandbox` with the run's deny profile, falling back
      to the host once when the sandbox could not start the runner. test.log says `# where: host` or `# where: sandbox`.
  -Attach <runId> [-MaxWaitSec 540]
      Waits for a detached run and prints its envelope (exit 0), or `Running: <runId>` again (exit 3).
  -SetStatus <vendor>=<state> [-ResetAt <iso>]
      claude ok|saver|stop, codex ok|off. Writes <main>/.workflow/vendor-status.json.
  -Status [-Json]
      One line per vendor: `<vendor>: <state>[ (<class>)][ until <reset>]`.
      -Json prints one version 1 JSON document with the effective state and metadata for each configured vendor.
  -Route -Role <r> -Step serial|lanes|fix|framework -Size S|M|L -Risk yes|no
      Prints `Route: <vendor>[ <model>/<effort>] - <reason>`.
  -SetAuto on|off
      Auto saver toggle (D-011, default off). on: writes only the statusLine key (pwsh running
      .claude/hooks/statusline.ps1, with -ExecutionPolicy Bypass on Windows) into the untracked
      <main>/.claude/settings.local.json, refusing (exit 64, no write) when that file already holds a statusLine key
      this tool did not write, then sets claude.auto true. off: sets
      claude.auto false and removes only that key; every other byte of the file stays. Never touches
      ~/.claude/settings.json or .claude/settings.json. While claude.auto is true, -SetStatus claude=... is refused.

  Read deny (D-016, D-020, D-022): every workspace-write run passes one permission profile that denies the home paths,
  <main>/<read_deny.main_paths> (Unity Editor caches) and every ignored Editor-cache or secret-path entry the main
  checkout holds (folders as folder entries, files as file entries), on the MXC Windows sandbox backend
  (`-c windows.sandbox="mxc"` from exec_args; per-process deny, no ACL writes), for exec, exec resume and a
  sandboxed test re-run alike. Before each such run a canary pre-flight (no model call) proves the deny holds:
  a control read of a canary file outside the worktree must succeed, the same read under the run's deny profile plus
  the canary folder must be denied. Any other result is Blocked `vendor unavailable: sandbox`; no other backend and no
  run without the deny. Such files inside the worktree are refused. A read-only role is refused while any deny entry
  applies, since `--sandbox read-only` reads outside the worktree (P4). vendors.codex.max_parallel live runs at most:
  one more is Blocked `vendor busy` (no attempt, no status change).

  <main> is the main checkout of the current directory. vendors.json, the envelope schema, the role bodies and the
  vendor status are read from <main> only. Every child process takes an argv array; no command string is built from
  input. stdout carries only the envelope (secret-scanned) or the mode's own lines; diagnostics go to stderr.

  Run folder: <main>/.workflow/evidence/<slug | bug-<n> | adhoc>/attempt-<n>/<role>-codex-<runId>/ holding
  context.json, events.jsonl, stderr.txt, result.json, exit.json, partial.patch, test.log, test-sandbox.log,
  envelope.txt. <main>/.workflow/runs/<runId> holds the run folder's path; <runId>.post.lock beside it is the
  post-check lock.

.NOTES
Outcome precedence (first match wins): 1 codex off/exhausted/unavailable before start; 2 pre-start refusal (AC17,
a secret in the prompt, stale generated hooks, login, read deny, deny canary, vendor busy); 3 a secret, .workflow/, generated or unlisted protected path in
the worker diff; 4 usage limit; 5 model missing; 6 unavailable (auth, network, server, start); 7 total timeout;
8 invalid envelope; 9 changed mismatch, out-of-scope path, test re-run failure; 10 the worker's
status.
Exit codes: 0 done (any Status); 3 `Running: <runId>`; 64 usage error; 70 internal failure. 64 and 70 still print a
Failed envelope.
#>
param(
    [string]$BriefFile,
    [string]$Attach,
    [string]$MaxWaitSec,
    [string]$SetStatus,
    [string]$ResetAt,
    [switch]$Status,
    [switch]$Json,
    [switch]$Route,
    [string]$Role,
    [string]$Step,
    [string]$Size,
    [string]$Risk,
    [string]$SetAuto,
    [string]$RunWorker,
    [Parameter(ValueFromRemainingArguments = $true)][object[]]$Rest
)
$ErrorActionPreference = 'Stop'
$script:Utf8 = [Text.UTF8Encoding]::new($false)
try { [Console]::OutputEncoding = $script:Utf8 } catch { }

# A caller's GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE would override every -C below.
foreach ($v in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_OBJECT_DIRECTORY', 'GIT_COMMON_DIR', 'GIT_NAMESPACE', 'GIT_PREFIX') {
    Remove-Item "Env:$v" -ErrorAction SilentlyContinue
}

$script:Dot = [string][char]0x00B7
$script:EmDash = [string][char]0x2014
$script:RunIdPattern = '^[0-9]{8}T[0-9]{6}-[0-9a-f]{6}$'
$script:GeneratedPaths = @('AGENTS.md', '.agents/', '.codex/', '.githooks/')
$script:ReservedLabels = @('Status', 'Summary', 'Changed', 'Verified', 'Not verified', 'Attempts', 'Assumptions', 'Limitations',
    'Out of scope', 'Fixes', 'Needs main GD', 'Next', 'Infeasible', 'Vendor', 'Model', 'Session', 'Events', 'Envelope-file',
    'Next-vendor', 'Refused', 'Running')
$script:PostLock = $null
$script:MxcNeeds = 'Windows 11 24H2 26100.9278+ needed for the MXC sandbox'
$script:Pwsh = (Get-Process -Id $PID).Path
$script:Usage = @'
Usage:
  dispatch-external.ps1 -BriefFile <path> [-MaxWaitSec 540]
  dispatch-external.ps1 -Attach <runId> [-MaxWaitSec 540]
  dispatch-external.ps1 -SetStatus <vendor>=<state> [-ResetAt <iso>]   (claude ok|saver|stop, codex ok|off)
  dispatch-external.ps1 -Status [-Json]
  dispatch-external.ps1 -Route -Role <r> -Step serial|lanes|fix|framework -Size S|M|L -Risk yes|no
  dispatch-external.ps1 -SetAuto on|off
'@

# common.ps1: Find-Secrets, Find-AddedSecrets, Find-ForbiddenFiles, Get-BugsRoot, Get-GitExe and the path regexes.
# Missing or unreadable secret patterns fail closed: nothing starts.
$script:CommonError = $null
try { . (Join-Path $PSScriptRoot '../hooks/common.ps1') } catch { $script:CommonError = $_.Exception.Message }
if (-not $script:CommonError -and $script:SecretPatterns.Count -eq 0) {
    $script:CommonError = '.claude/hooks/secret-patterns.txt is missing, empty or malformed'
}
$script:JsonDateKind = (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')

# =================================================================================================================
# Envelope
# =================================================================================================================

# One line: control characters (CR, LF, tab, U+2028 ...) become a space, so worker text can never start a field line.
function ConvertTo-OneLine($Value, [int]$Max = 2000) {
    if ($null -eq $Value) { return '' }
    $s = [regex]::Replace([string]$Value, '[\x00-\x1F\x7F\u0085\u2028\u2029]+', ' ').Trim()
    if ($s.Length -gt $Max) { $s = $s.Substring(0, $Max) + '...' }
    return $s
}
function Get-OrNone($Value) {
    $s = ConvertTo-OneLine $Value
    if ($s) { return $s }
    return 'none'
}
function Format-Items($Items, [string]$Sep = '; ') {
    $xs = @(foreach ($i in @($Items)) { $s = ConvertTo-OneLine $i; if ($s -and $s -ne 'none') { $s } })
    if (-not $xs.Count) { return 'none' }
    return ($xs -join $Sep)
}

function New-Envelope {
    return [ordered]@{
        Status = 'Failed'; Summary = 'none'
        Changed = [Collections.Generic.List[string]]::new()
        Verified = [Collections.Generic.List[string]]::new()
        NotVerified = [Collections.Generic.List[string]]::new()
        Attempts = 'none'
        Assumptions = [Collections.Generic.List[string]]::new()
        Limitations = [Collections.Generic.List[string]]::new()
        OutOfScope = [Collections.Generic.List[string]]::new()
        Fixes = [Collections.Generic.List[string]]::new()
        NeedsMainGd = 'none'; Next = 'none'; Infeasible = 'none'
        Extras = [Collections.Generic.List[string]]::new()
        Vendor = 'codex'; Model = 'none'; Session = 'none'; Events = 'none'; EnvelopeFile = 'none'; NextVendor = 'none'
        Refused = [Collections.Generic.List[string]]::new()
    }
}

function Format-Envelope($E) {
    $o = [Collections.Generic.List[string]]::new()
    $o.Add('Status: ' + (Get-OrNone $E.Status))
    $o.Add('Summary: ' + (Get-OrNone $E.Summary))
    if ($E.Changed.Count) {
        $o.Add('Changed:')
        foreach ($c in $E.Changed) { $o.Add('- ' + (ConvertTo-OneLine $c)) }
    }
    else { $o.Add('Changed: none') }
    $o.Add('Verified: ' + (Format-Items $E.Verified) + " $script:Dot Not verified: " + (Format-Items $E.NotVerified))
    $o.Add('Attempts: ' + (Get-OrNone $E.Attempts))
    $o.Add('Assumptions: ' + (Format-Items $E.Assumptions))
    $o.Add('Limitations: ' + (Format-Items $E.Limitations))
    $o.Add('Out of scope: ' + (Format-Items $E.OutOfScope))
    $o.Add('Fixes: ' + (Format-Items $E.Fixes ', '))
    $o.Add('Needs main GD: ' + (Get-OrNone $E.NeedsMainGd))
    $o.Add('Next: ' + (Get-OrNone $E.Next))
    if ((Get-OrNone $E.Infeasible) -ne 'none') { $o.Add('Infeasible: ' + (ConvertTo-OneLine $E.Infeasible)) }
    foreach ($x in $E.Extras) { $o.Add((ConvertTo-OneLine $x)) }
    $o.Add('Vendor: ' + (Get-OrNone $E.Vendor))
    $o.Add('Model: ' + (Get-OrNone $E.Model))
    $o.Add('Session: ' + (Get-OrNone $E.Session))
    $o.Add('Events: ' + (Get-OrNone $E.Events))
    $o.Add('Envelope-file: ' + (Get-OrNone $E.EnvelopeFile))
    $o.Add('Next-vendor: ' + (Get-OrNone $E.NextVendor))
    if ($E.Refused.Count) { foreach ($r in $E.Refused) { $o.Add('Refused: ' + (ConvertTo-OneLine $r)) } }
    else { $o.Add('Refused: none') }
    return ($o -join "`n")
}

# Renders, secret-scans, saves envelope.txt in the run folder and prints the envelope. Never returns.
function Write-Final($E, [int]$Code, [string]$RunDir) {
    if ($RunDir) { $E.EnvelopeFile = Join-Path $RunDir 'envelope.txt' }
    $text = Format-Envelope $E
    if (-not $script:CommonError) {
        $hits = @(Find-Secrets $text)
        if ($hits.Count) {
            $F = New-Envelope
            $F.Summary = 'the rendered envelope held a secret; it was withheld (see Refused)'
            $F.Next = 'inspect the run folder by hand; never paste its raw files'
            foreach ($k in 'Vendor', 'Model', 'Session', 'Events', 'EnvelopeFile') { $F[$k] = $E[$k] }
            foreach ($h in $hits) { $F.Refused.Add("secret in envelope: $h") }
            $text = Format-Envelope $F
        }
    }
    if ($RunDir) {
        try { [IO.File]::WriteAllText((Join-Path $RunDir 'envelope.txt'), $text + "`n", $script:Utf8) }
        catch { [Console]::Error.WriteLine("Warning: envelope.txt not written: $($_.Exception.Message)") }
    }
    if ($script:PostLock) { Exit-FileLock $script:PostLock; $script:PostLock = $null }
    [Console]::Out.Write($text + "`n")
    [Console]::Out.Flush()
    exit $Code
}

function Stop-Usage([string]$Message, [string]$RunDir) {
    [Console]::Error.WriteLine("Usage error: $Message")
    [Console]::Error.WriteLine($script:Usage)
    $E = New-Envelope
    $E.Summary = "dispatcher usage error: $Message"
    $E.NotVerified.Add('codex not started')
    $E.Attempts = '0 - not counted (usage error)'
    $E.Next = 'fix the call or the brief, then run it again'
    Write-Final $E 64 $RunDir
}

function Stop-Internal([string]$Message, [string]$RunDir) {
    [Console]::Error.WriteLine("Failed: $Message")
    $E = New-Envelope
    $E.Summary = "dispatcher failure: $Message"
    $E.NotVerified.Add('the run could not be checked; treat the worktree as unreviewed')
    $E.Attempts = '0 - not counted (dispatcher failure)'
    $E.Next = 'inspect the run folder and the worktree before any retry'
    Write-Final $E 70 $RunDir
}

# =================================================================================================================
# Processes, JSON, git
# =================================================================================================================

# One child process from an argv array. Returns { Code; Out; Err; TimedOut; StartError }.
# -EnvMap replaces the child environment; -EnvAdd adds to a copy of this process's environment.
function Invoke-Proc {
    param([string]$Exe, [object[]]$Argv, [string]$Cwd, [Collections.IDictionary]$EnvMap, [hashtable]$EnvAdd,
        [int]$TimeoutSec = 120, [string]$Stdin)
    $r = [pscustomobject]@{ Code = $null; Out = ''; Err = ''; TimedOut = $false; StartError = $null }
    $psi = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($a in @($Argv)) { $psi.ArgumentList.Add([string]$a) }
    if ($Cwd) { $psi.WorkingDirectory = $Cwd }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $script:Utf8
    $psi.StandardErrorEncoding = $script:Utf8
    $psi.StandardInputEncoding = $script:Utf8
    if ($EnvMap) {
        $psi.Environment.Clear()
        foreach ($k in $EnvMap.Keys) { $psi.Environment[[string]$k] = [string]$EnvMap[$k] }
    }
    if ($EnvAdd) { foreach ($k in $EnvAdd.Keys) { $psi.Environment[[string]$k] = [string]$EnvAdd[$k] } }
    try { $p = [Diagnostics.Process]::Start($psi) } catch { $r.StartError = $_.Exception.Message; return $r }
    try {
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        try { if ($Stdin) { $p.StandardInput.Write($Stdin) }; $p.StandardInput.Close() } catch { }
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            $r.TimedOut = $true
            try { $p.Kill($true) } catch { }
            [void]$p.WaitForExit(10000)
        }
        else { $p.WaitForExit() }
        if ($outTask.Wait(10000)) { $r.Out = $outTask.Result }
        if ($errTask.Wait(10000)) { $r.Err = $errTask.Result }
        if (-not $r.TimedOut) { $r.Code = $p.ExitCode }
    }
    finally { $p.Dispose() }
    return $r
}

function ConvertFrom-JsonText([string]$Text) {
    if ($script:JsonDateKind) { return ($Text | ConvertFrom-Json -AsHashtable -NoEnumerate -DateKind String) }
    return ($Text | ConvertFrom-Json -AsHashtable -NoEnumerate)
}
function Read-JsonFile([string]$Path) {
    return (ConvertFrom-JsonText ([IO.File]::ReadAllText($Path, $script:Utf8)))
}
function Write-JsonFile([string]$Path, $Value) {
    $tmp = "$Path.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp"
    [IO.File]::WriteAllText($tmp, ($Value | ConvertTo-Json -Depth 12) + "`n", $script:Utf8)
    Move-Replace $tmp $Path
}
function Move-Replace([string]$From, [string]$To) {
    for ($i = 0; ; $i++) {
        try { [IO.File]::Move($From, $To, $true); return }
        catch {
            if ($i -ge 40) { Remove-Item -LiteralPath $From -Force -ErrorAction SilentlyContinue; throw }
            Start-Sleep -Milliseconds 25
        }
    }
}

function Invoke-Git([string]$Dir, [string[]]$GitArgs, [hashtable]$EnvAdd, [int]$TimeoutSec = 300) {
    $git = Get-GitExe
    if (-not $git) { throw 'git is not on PATH' }
    return (Invoke-Proc -Exe $git -Argv (@('-C', $Dir, '-c', 'core.quotepath=off') + $GitArgs) -EnvAdd $EnvAdd -TimeoutSec $TimeoutSec)
}
function Invoke-GitOrThrow([string]$Dir, [string[]]$GitArgs, [hashtable]$EnvAdd) {
    $r = Invoke-Git $Dir $GitArgs $EnvAdd
    if ($r.Code -ne 0) { throw "git $($GitArgs -join ' ') in $Dir exited $($r.Code): $($r.Err.Trim())" }
    return $r.Out
}

function ConvertTo-NormPath([string]$Path) { return (([IO.Path]::GetFullPath($Path)) -replace '\\', '/').TrimEnd('/') }

# The main checkout of the current directory (a linked worktree resolves to its main checkout), or $null.
function Resolve-MainCheckout {
    $cwd = (Get-Location).ProviderPath
    try { $r = Invoke-Git $cwd @('rev-parse', '--show-toplevel') } catch { return $null }
    if ($r.Code -ne 0) { return $null }
    try { $main = Get-BugsRoot ([IO.Path]::GetFullPath($r.Out.Trim())) } catch { return $null }
    return ([IO.Path]::GetFullPath($main)).TrimEnd('\', '/')
}

function Resolve-Commit([string]$Dir, [string]$Ref) {
    $r = Invoke-Git $Dir @('rev-parse', '--verify', '--quiet', '--end-of-options', "$Ref^{commit}")
    if ($r.Code -ne 0) { return $null }
    return $r.Out.Trim()
}

function Get-FileSha([string]$Root, [string]$Rel) {
    if ($Rel.EndsWith('/')) { return 'dir' }
    $full = Join-Path $Root $Rel
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return 'missing' }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $fs = [IO.File]::Open($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try { return ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $fs.Dispose() }
    }
    catch { return 'unreadable' }
    finally { $sha.Dispose() }
}

# `git status --porcelain=v1 -z --untracked-files=all` as { path -> "XY|sha256" }; .tmp-codex/ is left out.
function Get-WtStatus([string]$Root) {
    $out = Invoke-GitOrThrow $Root @('status', '--porcelain=v1', '-z', '--untracked-files=all')
    $map = @{}
    $tokens = $out -split "`0"
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $t = $tokens[$i]
        if ($t.Length -lt 4) { continue }
        $xy = $t.Substring(0, 2); $paths = @($t.Substring(3))
        if ($xy -match '[RC]') { $i++; if ($i -lt $tokens.Count) { $paths += $tokens[$i] } }
        foreach ($p in $paths) {
            if (-not $p -or $p.StartsWith('.tmp-codex/')) { continue }
            $map[$p] = $xy + '|' + (Get-FileSha $Root $p)
        }
    }
    return $map
}

# Paths whose status or content differs between two Get-WtStatus maps, sorted.
function Get-ChangedPaths($Before, $After) {
    $set = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($k in @($Before.Keys)) { if (-not $After.Contains($k) -or [string]$After[$k] -ne [string]$Before[$k]) { [void]$set.Add([string]$k) } }
    foreach ($k in @($After.Keys)) { if (-not $Before.Contains($k)) { [void]$set.Add([string]$k) } }
    return @($set)
}

# Ignored, untracked entries of a checkout (`--directory` collapses ignored folders), or $null when git fails.
function Get-IgnoredEntries([string]$Root, [switch]$Files, [string[]]$Pathspec) {
    $a = @('ls-files', '-z', '--others', '--ignored', '--exclude-standard')
    if (-not $Files) { $a += @('--directory', '--no-empty-directory') }
    if ($Pathspec) { $a += '--'; $a += $Pathspec }
    $r = Invoke-Git $Root $a
    if ($r.Code -ne 0) { return $null }
    # The leading comma keeps an empty list a list: $null means the scan failed.
    return , @($r.Out -split "`0" | Where-Object { $_ })
}

# =================================================================================================================
# vendors.json, routing, vendor status
# =================================================================================================================

function New-Rx([string]$Pattern) { return [regex]::new($Pattern, [Text.RegularExpressions.RegexOptions]::None, [TimeSpan]::FromSeconds(1)) }
function Test-RxMatch([string]$Pattern, [string]$Text) {
    try { return (New-Rx $Pattern).Match($Text) } catch [Text.RegularExpressions.RegexMatchTimeoutException] {
        [Console]::Error.WriteLine("Warning: pattern timed out: $Pattern"); return [Text.RegularExpressions.Match]::Empty
    }
}

function Read-Vendors([string]$Main) {
    $p = Join-Path $Main '.claude/vendors/vendors.json'
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "no vendors.json at $p" }
    $cfg = Read-JsonFile $p
    if (-not ($cfg -is [Collections.IDictionary]) -or $cfg.version -ne 1 -or -not $cfg.vendors -or -not $cfg.vendors.codex) {
        throw "$p is not version 1 or has no vendors.codex"
    }
    # Every pattern compiles now, so a broken one fails closed before anything starts.
    $c = $cfg.vendors.codex
    $all = @($c.limit_patterns) + @($c.model_missing_patterns) + @(foreach ($rp in @($c.reset_patterns)) { $rp.regex; if ($rp.strip) { $rp.strip } })
    if ($c.unavailable_patterns) { foreach ($k in @($c.unavailable_patterns.Keys)) { $all += @($c.unavailable_patterns[$k]) } }
    foreach ($pat in $all) { if ($pat) { [void](New-Rx ([string]$pat)) } }
    return $cfg
}
function Get-VendorsOrStop([string]$Main) {
    try { return (Read-Vendors $Main) } catch { Stop-Internal "vendors.json: $($_.Exception.Message)" }
}

function Get-RoleCfg($Cfg, [string]$RoleName) {
    if ($Cfg.roles -and $Cfg.roles.Contains($RoleName)) { return $Cfg.roles[$RoleName] }
    return $null
}

# The agent file's frontmatter (text between the first two --- lines), or ''.
function Get-Frontmatter([string]$Text) {
    $m = [regex]::Match($Text, '\A---\r?\n(.*?)\r?\n---\r?\n', 'Singleline')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function Get-AgentModel([string]$Main, [string]$RoleName) {
    $f = Join-Path $Main ".claude/agents/$RoleName.md"
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return $null }
    $m = [regex]::Match((Get-Frontmatter ([IO.File]::ReadAllText($f, $script:Utf8))), '(?m)^model:\s*([A-Za-z0-9._-]+)\s*$')
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

# { model; effort; tier } for the role's Codex tier, or $null. Role effort overrides the tier's.
function Get-CodexTier($Cfg, [string]$Main, [string]$RoleName) {
    $rc = Get-RoleCfg $Cfg $RoleName
    $tierName = if ($rc -and $rc.tier) { [string]$rc.tier } else { Get-AgentModel $Main $RoleName }
    if (-not $tierName -or -not $Cfg.tiers -or -not $Cfg.tiers.Contains($tierName)) { return $null }
    $t = $Cfg.tiers[$tierName]
    if (-not $t.codex -or -not $t.codex.model) { return $null }
    $effort = if ($rc -and $rc.effort) { [string]$rc.effort } else { [string]$t.codex.effort }
    return @{ model = [string]$t.codex.model; effort = $effort; tier = $tierName }
}

function Get-ChainName($Cfg, [string]$RoleName, [string]$StepName) {
    if ($StepName -eq 'fix') { return 'fix-impl' }
    if ($StepName -eq 'framework') { return 'framework-impl' }
    $rc = Get-RoleCfg $Cfg $RoleName
    if ($rc -and $rc.class) { return [string]$rc.class }
    return 'gate'
}

# The chain in walk order. Claude saver puts every non-downgrade codex entry first (routing.md: Claude saver).
function Get-OrderedChain($Cfg, [string]$ChainName, [string]$ClaudeState) {
    $chain = @()
    if ($Cfg.chains -and $Cfg.chains.Contains($ChainName)) { $chain = @($Cfg.chains[$ChainName]) }
    if ($ClaudeState -ne 'saver') { return $chain }
    $first = @($chain | Where-Object { $_.vendor -eq 'codex' -and -not $_.downgrade })
    $restOf = @($chain | Where-Object { -not ($_.vendor -eq 'codex' -and -not $_.downgrade) })
    return @($first + $restOf)
}

$script:SizeRank = @{ S = 1; M = 2; L = 3 }

# Why a step of this role may not go to codex, or $null when it may (AC17 role, gate, risk and size rules).
function Get-Ineligible($Cfg, [string]$RoleName, [string]$SizeName, [string]$RiskName) {
    $rc = Get-RoleCfg $Cfg $RoleName
    if (-not $rc) { return "role $RoleName is not in vendors.json roles" }
    if ([string]$rc.class -eq 'gate') { return "gate agent $RoleName stays on claude" }
    if (-not $rc.codex) { return "role $RoleName is not enabled for codex" }
    if ($RiskName -eq 'yes' -and $rc.claude_on_risk) { return "risk flag keeps $RoleName on claude" }
    if ($rc.max_size -and $script:SizeRank[$SizeName] -gt $script:SizeRank[[string]$rc.max_size]) {
        return "$RoleName at Size $SizeName stays on claude (max_size $($rc.max_size))"
    }
    return $null
}

function ConvertTo-Time([string]$Text) {
    if (-not $Text) { return $null }
    $o = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$o)) { return $o }
    return $null
}
function Format-Time([DateTimeOffset]$Time) {
    return $Time.ToLocalTime().ToString("yyyy-MM-dd'T'HH:mm:sszzz", [Globalization.CultureInfo]::InvariantCulture)
}

function Get-StatusPath([string]$Main) { return (Join-Path $Main '.workflow/vendor-status.json') }

# The status document, an empty one when the file is absent, or $null when it cannot be read as one.
function Read-StatusDoc([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ version = 1; vendors = @{} } }
    $text = $null
    for ($i = 0; $i -lt 40 -and $null -eq $text; $i++) {
        try { $text = [IO.File]::ReadAllText($Path, $script:Utf8) } catch { Start-Sleep -Milliseconds 25 }
    }
    if ($null -eq $text) { return $null }
    try { $doc = ConvertFrom-JsonText $text } catch { return $null }
    if (-not ($doc -is [Collections.IDictionary]) -or -not ($doc.vendors -is [Collections.IDictionary])) { return $null }
    return $doc
}
function Get-VendorEntry($Doc, [string]$Vendor) {
    if ($Doc -and $Doc.vendors -and $Doc.vendors.Contains($Vendor)) { return $Doc.vendors[$Vendor] }
    return $null
}
# The state as it reads now: exhausted or unavailable past reset_at reads ok; off never expires.
function Get-EffectiveState($Doc, [string]$Vendor) {
    $e = Get-VendorEntry $Doc $Vendor
    if (-not $e -or -not $e.state) { return 'ok' }
    $s = [string]$e.state
    if ($s -in 'exhausted', 'unavailable') {
        $t = ConvertTo-Time ([string]$e.reset_at)
        if (-not $t -or $t -le [DateTimeOffset]::Now) { return 'ok' }
    }
    return $s
}
function Format-StateText($Doc, [string]$Vendor) {
    $st = Get-EffectiveState $Doc $Vendor
    $e = Get-VendorEntry $Doc $Vendor
    $txt = "$Vendor $st"
    if ($st -eq 'unavailable' -and $e.class) { $txt = "$Vendor unavailable: $($e.class)" }
    if ($st -notin 'ok', 'off' -and $e -and $e.reset_at) { $txt += " until $($e.reset_at)" }
    return $txt
}

# The lock is an open handle, not a file's presence: <lock> opened OpenOrCreate with FileShare.None and held for the
# critical section. A second opener fails (sharing violation, or delete pending) and retries. A holder that dies
# releases the lock with its handle, so there is no age-based steal; a leftover file nobody holds is simply taken.
# Windows: DeleteOnClose, so the file goes with the last handle. Elsewhere the file stays: unlinking a flock()ed file
# lets a late opener lock the orphaned inode while a new file is locked too. statusline.ps1 takes the same lock.
# Returns the open stream, or $null when the lock is held.
function Open-LockFile([string]$Lock) {
    $opt = if ($IsWindows) { [IO.FileOptions]::DeleteOnClose } else { [IO.FileOptions]::None }
    try { return [IO.FileStream]::new($Lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1, $opt) }
    catch [IO.DirectoryNotFoundException] { throw }
    catch [IO.IOException], [UnauthorizedAccessException] { return $null }
}
function Enter-FileLock([string]$Lock, [double]$WaitSec) {
    $deadline = [DateTime]::UtcNow.AddSeconds($WaitSec)
    while ($true) {
        $fs = Open-LockFile $Lock
        if ($fs) { return $fs }
        if ([DateTime]::UtcNow -ge $deadline) { throw "$Lock is held by another writer" }
        Start-Sleep -Milliseconds 20
    }
}
function Exit-FileLock($Stream) {
    if ($Stream) { try { $Stream.Dispose() } catch { } }
}

# Writes one vendor's entry under the lock, temp file then rename. The later reset_at wins: the same state keeps the
# later one, and a run event never cuts short an exhausted or unavailable entry whose reset_at is still ahead and later
# than its own (that entry's state, class and reset_at stay). A run event never replaces `off` (only -SetStatus does).
# Returns the entry as written (or kept).
function Update-VendorStatus([string]$Path, [string]$Vendor, [hashtable]$New, [switch]$Manual) {
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    $lock = Enter-FileLock "$Path.lock" 2
    try {
        $doc = Read-StatusDoc $Path
        if (-not $doc) { $doc = @{ version = 1; vendors = @{} } }
        $old = Get-VendorEntry $doc $Vendor
        if (-not $Manual -and $old -and [string]$old.state -eq 'off') { return $old }
        $entry = [ordered]@{
            state = [string]$New.state; reset_at = $New.reset_at; used_pct = $null; auto = $false
            class = $New.class; source = [string]$New.source; updated_at = (Format-Time ([DateTimeOffset]::Now))
        }
        if ($old) {
            if ($old.Contains('used_pct')) { $entry.used_pct = $old.used_pct }
            if ($old.Contains('auto')) { $entry.auto = [bool]$old.auto }
            $a = ConvertTo-Time ([string]$old.reset_at); $b = ConvertTo-Time ([string]$entry.reset_at)
            if ([string]$old.state -eq $entry.state -and $a -and $b -and $a -gt $b) {
                $entry.reset_at = [string]$old.reset_at; if ($old.class) { $entry.class = $old.class }
            }
            elseif (-not $Manual -and [string]$old.state -in 'exhausted', 'unavailable' -and $a -and $a -gt [DateTimeOffset]::Now -and (-not $b -or $a -gt $b)) {
                $entry.state = [string]$old.state; $entry.reset_at = [string]$old.reset_at; $entry.class = $old.class
                if ($old.source) { $entry.source = [string]$old.source }
            }
        }
        $vendors = [ordered]@{}
        foreach ($k in @($doc.vendors.Keys | Sort-Object)) { $vendors[[string]$k] = $doc.vendors[$k] }
        $vendors[$Vendor] = $entry
        Write-JsonFile $Path ([ordered]@{ version = 1; vendors = $vendors })
        return $entry
    }
    finally { Exit-FileLock $lock }
}

# The vendor to try next after codex stops: the first chain entry, in walk order, that is not codex and is usable.
function Get-NextVendor($Cfg, [string]$ChainName, $Doc) {
    $claude = Get-EffectiveState $Doc 'claude'
    foreach ($e in (Get-OrderedChain $Cfg $ChainName $claude)) {
        $v = [string]$e.vendor
        if ($v -eq 'codex') { continue }
        $st = Get-EffectiveState $Doc $v
        if ($v -eq 'claude') { if ($st -eq 'stop') { continue }; return 'claude' }
        if ($st -ne 'ok') { continue }
        return $v
    }
    return 'none'
}

function Get-RouteLine($Cfg, [string]$Main, [string]$RoleName, [string]$StepName, [string]$SizeName, [string]$RiskName, $Doc) {
    $claude = Get-EffectiveState $Doc 'claude'
    if ($claude -eq 'stop') { return 'Route: none - claude stop' }
    $why = Get-Ineligible $Cfg $RoleName $SizeName $RiskName
    if ($why) { return "Route: claude - $why" }
    $chainName = Get-ChainName $Cfg $RoleName $StepName
    $tier = Get-CodexTier $Cfg $Main $RoleName
    $skipped = [Collections.Generic.List[string]]::new()
    foreach ($e in (Get-OrderedChain $Cfg $ChainName $claude)) {
        $v = [string]$e.vendor
        $reason = "$chainName chain"
        if ($claude -eq 'saver') { $reason += ', claude saver' }
        if ($v -eq 'claude') {
            if ($skipped.Count) { $reason += ', ' + ($skipped -join ', ') }
            return "Route: claude - $reason"
        }
        if ($v -eq 'codex') {
            $st = Get-EffectiveState $Doc 'codex'
            if ($st -ne 'ok') { $t = Format-StateText $Doc 'codex'; if (-not $skipped.Contains($t)) { $skipped.Add($t) }; continue }
            if (-not $tier -and -not $e.model) { $t = "no codex tier for $RoleName"; if (-not $skipped.Contains($t)) { $skipped.Add($t) }; continue }
            $model = if ($e.model) { [string]$e.model } else { $tier.model }
            $effort = if ($e.effort) { [string]$e.effort } elseif ($tier) { $tier.effort } else { 'medium' }
            if ($skipped.Count) { $reason += ', ' + ($skipped -join ', ') }
            if ($e.downgrade) { $reason += ', downgrade entry: needs AskUserQuestion and a vendor-downgrade decision' }
            return "Route: codex $model/$effort - $reason"
        }
    }
    if (-not $skipped.Count) { $skipped.Add("no usable entry in the $chainName chain") }
    return 'Route: none - ' + ($skipped -join ', ')
}

# =================================================================================================================
# Brief and prompt
# =================================================================================================================

function Get-Marker([string]$Text, [string]$Name) {
    $m = [regex]::Match($Text, '(?im)^[ \t*_>-]*' + [regex]::Escape($Name) + '[*_]*:[ \t]*(.*?)[ \t]*$')
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value.Trim().Trim('`').Trim()
}

function ConvertTo-RelPath([string]$Path, [string]$Root) {
    $p = (([string]$Path).Trim().Trim('`', '"', "'")) -replace '\\', '/'
    $r = ($Root -replace '\\', '/').TrimEnd('/') + '/'
    if ($p.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)) { $p = $p.Substring($r.Length) }
    while ($p.StartsWith('./')) { $p = $p.Substring(2) }
    return $p
}

# True when $Path is listed: an entry ending in / (or a bare folder name) covers everything under it; * and ? glob.
function Test-PathListed([string]$Path, [string[]]$List) {
    foreach ($e in @($List)) {
        if (-not $e) { continue }
        if ($e.EndsWith('/')) { if ($Path.StartsWith($e, [StringComparison]::OrdinalIgnoreCase)) { return $true }; continue }
        if ($e.Contains('*') -or $e.Contains('?')) { if ($Path -like $e) { return $true }; continue }
        if ([string]::Equals($Path, $e, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($Path.StartsWith($e + '/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

# The brief's markers, validated. Any problem is a usage error (exit 64).
function Read-Brief([string]$Text) {
    $b = @{}
    $need = { param($n) $v = Get-Marker $Text $n; if (-not $v) { Stop-Usage "the brief has no '${n}:' line" }; $v }

    $b.Role = & $need 'Role'
    if ($b.Role -cnotmatch '^[a-z-]+$') { Stop-Usage "Role: '$($b.Role)' is not a role name (^[a-z-]+$)" }
    $vendor = & $need 'Vendor'
    $vm = [regex]::Match($vendor, '^codex(?:[ :]+(?<m>[A-Za-z0-9._-]+)/(?<e>[a-z]+))?$')
    if (-not $vm.Success) { Stop-Usage "Vendor: '$vendor' - this dispatcher sends steps to codex only (Vendor: codex[ <model>/<effort>])" }
    $b.ModelOverride = if ($vm.Groups['m'].Success) { $vm.Groups['m'].Value } else { $null }
    $b.EffortOverride = if ($vm.Groups['e'].Success) { $vm.Groups['e'].Value } else { $null }

    $wt = & $need 'Worktree'
    if (-not [IO.Path]::IsPathRooted($wt)) { Stop-Usage "Worktree: '$wt' is not an absolute path" }
    $b.Worktree = ([IO.Path]::GetFullPath($wt)).TrimEnd('\', '/')
    $b.Base = & $need 'Base'
    if ($b.Base -notmatch '^[0-9a-fA-F]{7,64}$') { Stop-Usage "Base: '$($b.Base)' is not a commit sha" }
    $att = & $need 'Attempt'
    $am = [regex]::Match($att, '^(\d{1,4})(?:\s*/\s*(\d{1,4}))?')
    if (-not $am.Success -or [int]$am.Groups[1].Value -lt 1) { Stop-Usage "Attempt: '$att' is not n/budget" }
    $b.Attempt = [int]$am.Groups[1].Value
    $b.Budget = if ($am.Groups[2].Success) { [int]$am.Groups[2].Value } else { $null }
    $b.Size = (& $need 'Size').ToUpperInvariant()
    if ($b.Size -notin 'S', 'M', 'L') { Stop-Usage "Size: '$($b.Size)' is not S, M or L" }
    $b.Risk = (& $need 'Risk flag').ToLowerInvariant()
    if ($b.Risk -notin 'yes', 'no') { Stop-Usage "Risk flag: '$($b.Risk)' is not yes or no" }
    $b.Step = (& $need 'Step').ToLowerInvariant()
    if ($b.Step -notin 'serial', 'lanes', 'fix', 'framework') { Stop-Usage "Step: '$($b.Step)' is not serial, lanes, fix or framework" }
    $scopeRaw = Get-Marker $Text 'Files-in-scope'
    if ($null -eq $scopeRaw) { Stop-Usage "the brief has no 'Files-in-scope:' line" }
    # Entries are separated by , or ; only: a path may hold spaces (a Unity Assets/ tree often does).
    $b.Scope = @(foreach ($s in ($scopeRaw -split '[,;]')) {
            $p = ConvertTo-RelPath $s.Trim() $b.Worktree
            if ($p -and $p -ne 'none') { $p }
        })

    $feature = Get-Marker $Text 'Feature'
    if ($feature -eq 'none') { $feature = $null }
    $bug = Get-Marker $Text 'Bug'
    if ($bug -eq 'none') { $bug = $null }
    $b.Bug = $null
    if ($bug) {
        $bm = [regex]::Match($bug, '^BUG-(\d{1,6})$')
        if (-not $bm.Success) { Stop-Usage "Bug: '$bug' is not BUG-####" }
        $b.Bug = $bug; $b.BugNumber = $bm.Groups[1].Value
    }
    if ($feature) {
        $slug = [IO.Path]::GetFileNameWithoutExtension(($feature -replace '\\', '/').Split('/')[-1])
        if ($slug -cnotmatch '^[a-z0-9][a-z0-9._-]*$') { Stop-Usage "Feature: '$feature' names no feature slug" }
        $b.Folder = $slug
    }
    elseif ($b.Bug) { $b.Folder = "bug-$($b.BugNumber)" }
    else { $b.Folder = 'adhoc' }

    $b.TestArgv = $null
    $tc = Get-Marker $Text 'Test-command'
    if ($tc -and $tc -ne 'none') {
        if (-not $tc.StartsWith('[')) { Stop-Usage 'Test-command: must be a JSON argv array, such as ["dotnet","test"]' }
        try { $arr = $tc | ConvertFrom-Json -NoEnumerate } catch { Stop-Usage "Test-command: is not valid JSON: $tc" }
        $argv = @($arr)
        if (-not $argv.Count -or @($argv | Where-Object { -not ($_ -is [string]) -or $_ -eq '' }).Count) {
            Stop-Usage 'Test-command: must be a non-empty JSON array of non-empty strings'
        }
        $b.TestArgv = [string[]]$argv
    }
    $rs = Get-Marker $Text 'Resume-session'
    $b.Resume = $null
    if ($rs -and $rs -ne 'none') {
        if ($rs -notmatch '^[0-9A-Za-z-]{8,64}$') { Stop-Usage "Resume-session: '$rs' is not a session id" }
        $b.Resume = $rs
    }
    $b.PartialState = [regex]::IsMatch($Text, '(?im)^[ \t*_>-]*Partial state from\b[^:\n]*:')
    $da = Get-Marker $Text 'Downgrade-approved'
    $b.Downgrade = $null
    if ($da -and $da -ne 'none') {
        if ($da -notmatch '^D-\d{3,}$') { Stop-Usage "Downgrade-approved: '$da' is not a decision id (D-###)" }
        $b.Downgrade = $da
    }
    return $b
}

# { Text; Front; Path } for the role: its agent file, else its vendors.json body file; $null when neither exists.
function Get-RoleSource([string]$Main, [string]$RoleName, $RoleCfg) {
    $agent = Join-Path $Main ".claude/agents/$RoleName.md"
    if (Test-Path -LiteralPath $agent -PathType Leaf) {
        $t = [IO.File]::ReadAllText($agent, $script:Utf8) -replace "`r`n", "`n"
        $front = Get-Frontmatter $t
        $body = [regex]::Replace($t, '\A---\n.*?\n---\n', '', 'Singleline').Trim()
        return @{ Text = $body; Front = $front; Path = $agent }
    }
    if ($RoleCfg -and $RoleCfg.body) {
        $rel = ([string]$RoleCfg.body) -replace '\\', '/'
        if ($rel -match '(^|/)\.\.(/|$)' -or [IO.Path]::IsPathRooted($rel)) { return $null }
        $p = Join-Path $Main $rel
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            return @{ Text = ([IO.File]::ReadAllText($p, $script:Utf8) -replace "`r`n", "`n").Trim(); Front = ''; Path = $p }
        }
    }
    return $null
}

# Skill names: the agent frontmatter `skills:` list, else the body's `## Skills` bullets.
function Get-RoleSkills($Source) {
    $names = [Collections.Generic.List[string]]::new()
    $m = [regex]::Match($Source.Front, '(?ms)^skills:[ \t]*(?:\[(?<inline>[^\]]*)\]|\n(?<list>(?:[ \t]+-[ \t]*\S+[ \t]*\n?)+))')
    if ($m.Success) {
        $raw = if ($m.Groups['inline'].Success) { $m.Groups['inline'].Value -split ',' } else { $m.Groups['list'].Value -split "`n" }
        foreach ($r in $raw) { $n = ($r -replace '^[\s-]+', '').Trim().Trim('"', "'"); if ($n -cmatch '^[a-z0-9][a-z0-9-]*$') { $names.Add($n) } }
    }
    else {
        $s = [regex]::Match($Source.Text, '(?ms)^## Skills[ \t]*\n(.*?)(?=^## |\z)')
        if ($s.Success) { foreach ($x in [regex]::Matches($s.Groups[1].Value, '(?m)^[ \t]*-[ \t]*`?([a-z0-9][a-z0-9-]*)`?')) { $names.Add($x.Groups[1].Value) } }
    }
    return @($names)
}

function New-Prompt([string]$RoleName, $Source, [string]$Wt, [string]$BriefText) {
    $skills = @(foreach ($s in (Get-RoleSkills $Source)) {
            if (Test-Path -LiteralPath (Join-Path $Wt ".agents/skills/$s/SKILL.md") -PathType Leaf) { ".agents/skills/$s/SKILL.md" }
        })
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('# External worker run')
    $lines.Add("You are the $RoleName role, started headless by dispatch-external.ps1 in a git worktree (your working folder). Follow AGENTS.md (Worker rules) and the role below. Your final message is the JSON envelope only.")
    $lines.Add('')
    $lines.Add("## Role: $RoleName")
    $lines.Add($Source.Text)
    $lines.Add('')
    $lines.Add('## Skills to read first')
    if ($skills.Count) { foreach ($s in $skills) { $lines.Add("- $s") } } else { $lines.Add('- none') }
    $lines.Add('')
    $lines.Add('## Brief')
    $lines.Add($BriefText.Trim())
    return (($lines -join "`n") + "`n")
}

# =================================================================================================================
# Read deny, deny canary, child environment
# =================================================================================================================

function Get-HomeDir {
    foreach ($n in 'USERPROFILE', 'HOME') { $v = [Environment]::GetEnvironmentVariable($n); if ($v) { return $v } }
    return [Environment]::GetFolderPath('UserProfile')
}

# { Profile; Paths; ExecArgs; SandboxArgs; Problem } from vendors.codex.read_deny (D-016, D-020, D-022):
# the home paths, then <main>/<read_deny.main_paths>, then $MainRel (ignored Editor caches and secret-path files the
# main-checkout scan found). Folders are folder entries; a file is a file entry (its parent may be the main checkout,
# which holds the worktree). Missing paths are skipped. An entry that holds, or sits in, the worktree fails closed.
# $ExtraAbs: absolute paths added last (the canary folder of the pre-flight).
function Get-ReadDeny($Codex, [string]$Main, [string]$Wt, [string[]]$MainRel, [string[]]$ExtraAbs) {
    $rd = $Codex.read_deny
    $res = @{ Profile = $null; Paths = @(); ExecArgs = @(); SandboxArgs = @(); Problem = $null }
    if (-not $rd) { $res.Problem = 'vendors.codex.read_deny is missing (D-017: every workspace-write run passes the deny)'; return $res }
    $name = [string]$rd.profile
    if ($name -cnotmatch '^[A-Za-z0-9_-]{1,40}$') { $res.Problem = "read_deny.profile '$name' is not a profile name"; return $res }

    $homeDir = Get-HomeDir
    $paths = @(foreach ($p in @($rd.paths)) {
            $s = [string]$p
            if ($s -eq '~' -or $s.StartsWith('~/') -or $s.StartsWith('~\')) { $s = Join-Path $homeDir $s.Substring([Math]::Min(2, $s.Length)) }
            $full = [IO.Path]::GetFullPath($s).TrimEnd('\', '/')
            if ($rd.skip_missing -and -not (Test-Path -LiteralPath $full)) { continue }
            $full
        })
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $paths) { [void]$seen.Add($p) }
    $wtNorm = (ConvertTo-NormPath $Wt) + '/'
    $mainFull = ([IO.Path]::GetFullPath($Main)).TrimEnd('\', '/')
    $mainPaths = [Collections.Generic.List[string]]::new()
    foreach ($rel in (@($rd.main_paths) + @($MainRel))) {
        if (-not $rel) { continue }
        $r = (([string]$rel) -replace '\\', '/').TrimEnd('/')
        if (-not $r -or [IO.Path]::IsPathRooted($r) -or $r -match '(^|/)\.\.(/|$)') { $res.Problem = "main read-deny entry '$rel' is not a path inside the main checkout"; return $res }
        $full = ([IO.Path]::GetFullPath((Join-Path $mainFull $r))).TrimEnd('\', '/')
        if (-not (Test-Path -LiteralPath $full)) { continue }
        $norm = (ConvertTo-NormPath $full) + '/'
        if ($wtNorm.StartsWith($norm, [StringComparison]::OrdinalIgnoreCase) -or $norm.StartsWith($wtNorm, [StringComparison]::OrdinalIgnoreCase)) {
            $res.Problem = "main read-deny entry $full would hold or sit in the worktree $Wt"; return $res
        }
        if ($seen.Add($full)) { $mainPaths.Add($full) }
    }
    foreach ($x in @($ExtraAbs)) { if ($x) { $full = ([IO.Path]::GetFullPath($x)).TrimEnd('\', '/'); if ($seen.Add($full)) { $mainPaths.Add($full) } } }
    $paths = @($paths) + @($mainPaths)
    foreach ($p in $paths) { if ($p.Contains("'")) { $res.Problem = "read-deny path holds a quote, which a TOML literal cannot carry: $p"; return $res } }
    $entryTpl = if ($rd.entry) { [string]$rd.entry } else { "'<abs>'='deny'" }
    $entries = (@($paths | ForEach-Object { $entryTpl.Replace('<abs>', $_) }) -join ', ')
    $execArgs = @(foreach ($a in @($rd.args)) { ([string]$a).Replace('<name>', $name).Replace('<entries>', $entries) })
    $res.Profile = $name
    $res.Paths = $paths
    $res.ExecArgs = $execArgs
    # codex sandbox takes the permissions table only, then -P <profile>.
    $res.SandboxArgs = @(for ($i = 0; $i -lt $execArgs.Count - 1; $i++) {
            if ($execArgs[$i] -eq '-c' -and $execArgs[$i + 1].StartsWith("permissions.$name=")) { '-c'; $execArgs[$i + 1] }
        })
    return $res
}

# The Windows sandbox backend pair from exec_args (D-022): @('-c', 'windows.sandbox="mxc"'), or $null when absent or
# not mxc. The same pair goes to every `codex sandbox` call so one backend serves the run, the canary and the re-run.
function Get-BackendArgs($Codex) {
    $a = @($Codex.exec_args)
    for ($i = 0; $i -lt $a.Count - 1; $i++) {
        if ([string]$a[$i] -eq '-c' -and ([string]$a[$i + 1]).StartsWith('windows.sandbox=')) {
            if ([string]$a[$i + 1] -ne 'windows.sandbox="mxc"') { return $null }
            return @('-c', [string]$a[$i + 1])
        }
    }
    return $null
}

# The first error line of a run's stderr (timestamp dropped), else the last error event; secret-scanned.
function Get-ErrorCause([string]$Stderr, $Messages) {
    $lines = @($Stderr -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $pick = @($lines | Where-Object { $_ -match '^Error:' } | Select-Object -First 1)
    if (-not $pick.Count) { $pick = @($lines | Where-Object { $_ -match '(?i)\berror\b' } | Select-Object -First 1) }
    if (-not $pick.Count -and @($Messages).Count) { $pick = @(@($Messages)[-1]) }
    if (-not $pick.Count) { return $null }
    $c = ConvertTo-OneLine ([regex]::Replace([string]$pick[0], '^\d{4}-\d\d-\d\dT[\d:.]+Z?\s+', '')) 600
    if (@(Find-Secrets $c).Count) { return '(the error line holds a secret; read stderr.txt in the run folder)' }
    return $c
}

# D-022 pre-flight with no model call. A canary file in a new folder under $CanaryRoot (the run folder: outside the
# worktree and outside %TEMP%) must be readable under :workspace (control), and must not be readable under the run's
# deny profile plus that folder. Returns $null when the deny holds, else @{ Why; Mxc } (Mxc: the backend itself failed
# or is missing, as opposed to a deny that did not hold). The canary folder is always removed.
function Test-DenyCanary([string]$Exe, $Codex, [string[]]$BackendArgs, [string]$Main, [string]$Wt, [string[]]$MainRel, [string]$CanaryRoot, $EnvMap) {
    $bytes = [byte[]]::new(8)
    [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    $hex = ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
    $dir = Join-Path $CanaryRoot "canary-$hex"
    $file = Join-Path $dir 'canary.txt'
    $canaryText = "MVW_CANARY_$hex"
    New-Item -ItemType Directory -Force $dir | Out-Null
    [IO.File]::WriteAllText($file, $canaryText + "`n", $script:Utf8)
    try {
        $deny = Get-ReadDeny $Codex $Main $Wt $MainRel @($dir)
        if ($deny.Problem) { return @{ Why = $deny.Problem; Mxc = $false } }
        $read = if ($IsWindows) { @('--', (Join-Path ([Environment]::SystemDirectory) 'cmd.exe'), '/c', 'type', $file) }
        else { @('--', (Get-Command cat -CommandType Application | Select-Object -First 1).Source, $file) }
        $first = { param($r) @(($r.Err + "`n" + $r.Out) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 1) -join '' }
        $ctl = Invoke-Proc -Exe $Exe -Argv (@('sandbox') + $BackendArgs + @('-P', ':workspace', '-C', $Wt) + $read) -Cwd $Wt -EnvMap $EnvMap -TimeoutSec 90
        if ($ctl.StartError -or $ctl.TimedOut) { return @{ Why = "codex sandbox did not run: $(if ($ctl.TimedOut) { 'timed out' } else { $ctl.StartError })"; Mxc = $true } }
        if ($ctl.Code -ne 0 -or -not ($ctl.Out + $ctl.Err).Contains($canaryText)) {
            return @{ Why = "the control read of the canary failed (exit $($ctl.Code)): $(ConvertTo-OneLine (& $first $ctl) 300)"; Mxc = $true }
        }
        $den = Invoke-Proc -Exe $Exe -Argv (@('sandbox') + $BackendArgs + @($deny.SandboxArgs) + @('-P', $deny.Profile, '-C', $Wt) + $read) -Cwd $Wt -EnvMap $EnvMap -TimeoutSec 90
        if ($den.StartError -or $den.TimedOut) { return @{ Why = "codex sandbox did not run: $(if ($den.TimedOut) { 'timed out' } else { $den.StartError })"; Mxc = $true } }
        $all = $den.Out + "`n" + $den.Err
        if ($all.Contains($canaryText)) { return @{ Why = 'the canary was read through the deny profile'; Mxc = $false } }
        if ($den.Code -eq 0 -or $all -notmatch '(?i)access is denied|access denied|permission denied') {
            return @{ Why = "the deny read did not report access denied (exit $($den.Code)): $(ConvertTo-OneLine (& $first $den) 300)"; Mxc = ($den.Code -ne 0) }
        }
        return $null
    }
    finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
}
# This process's environment minus credentials and Claude session data; TEMP/TMP/TMPDIR into the worktree.
function Get-ChildEnv([string]$TempDir) {
    $map = @{}
    foreach ($e in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
        $n = [string]$e.Key
        if ($n -match '^(?:CLAUDE_|ANTHROPIC_)' -or $n -match 'TOKEN|SECRET|PASSWORD' -or $n -match '_KEY$') { continue }
        if ($n -match '^GIT_(?:DIR|WORK_TREE|INDEX_FILE|OBJECT_DIRECTORY|COMMON_DIR|NAMESPACE|PREFIX)$') { continue }
        $map[$n] = [string]$e.Value
    }
    if ($TempDir) { foreach ($n in 'TEMP', 'TMP', 'TMPDIR') { $map[$n] = $TempDir } }
    # Review r1 S1 residual: a hook command resolved through cmd.exe must not pick a worker-planted exe from the
    # worktree (the cwd) before PATH.
    $map['NoDefaultCurrentDirectoryInExePath'] = '1'
    return $map
}

# { Path; Problem } for the vendor exe: an absolute file, or the first Application on PATH. Batch files are refused:
# cmd.exe re-parses their arguments.
function Resolve-VendorExe($Codex) {
    $exe = [string]$Codex.exe
    $path = $null
    if (-not $exe) { return @{ Path = $null; Problem = 'vendors.codex.exe is empty' } }
    if ([IO.Path]::IsPathRooted($exe)) { if (Test-Path -LiteralPath $exe -PathType Leaf) { $path = $exe } }
    else {
        $c = Get-Command $exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($c) { $path = $c.Source }
    }
    if (-not $path) { return @{ Path = $null; Problem = "codex exe '$exe' not found" } }
    if ($path -match '(?i)\.(?:cmd|bat)$') { return @{ Path = $null; Problem = "codex exe $path is a batch file; its argv cannot pass through cmd.exe safely" } }
    return @{ Path = $path; Problem = $null }
}

# =================================================================================================================
# Run folder: runner, wait, post-checks
# =================================================================================================================

function New-RunId {
    $bytes = [byte[]]::new(3)
    [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    return (Get-Date -Format 'yyyyMMddTHHmmss') + '-' + (([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant())
}

function Save-ExitInfo([string]$RunDir, [hashtable]$Info) {
    $file = Join-Path $RunDir 'exit.json'
    $tmp = "$file.$PID.tmp"
    $Info.endedAt = Format-Time ([DateTimeOffset]::Now)
    [IO.File]::WriteAllText($tmp, ($Info | ConvertTo-Json -Depth 4), $script:Utf8)
    try { [IO.File]::Move($tmp, $file, $false) } catch { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# One codex process: argv, prompt on stdin, stdout to events.jsonl, stderr to stderr.txt, working folder = the
# worktree (exec resume has no --cd). Kills the process tree at $Deadline. Returns { code; timedOut; startError }.
function Invoke-CodexOnce($Ctx, [string]$RunDir, [object[]]$Argv, [string]$Prompt, [DateTime]$Deadline) {
    $info = @{ code = $null; timedOut = $false; startError = $null }
    $psi = [Diagnostics.ProcessStartInfo]::new([string]$Ctx.exe)
    foreach ($a in @($Argv)) { $psi.ArgumentList.Add([string]$a) }
    $psi.WorkingDirectory = [string]$Ctx.wt
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $script:Utf8
    $psi.StandardErrorEncoding = $script:Utf8
    $psi.StandardInputEncoding = $script:Utf8
    $envMap = Get-ChildEnv ([string]$Ctx.tmpDir)
    $psi.Environment.Clear()
    foreach ($k in $envMap.Keys) { $psi.Environment[$k] = $envMap[$k] }
    try { $p = [Diagnostics.Process]::Start($psi) }
    catch { $info.startError = $_.Exception.Message; return $info }
    $events = [IO.StreamWriter]::new((Join-Path $RunDir 'events.jsonl'), $false, $script:Utf8)
    $events.AutoFlush = $true
    try {
        $errTask = $p.StandardError.ReadToEndAsync()
        try { $p.StandardInput.Write($Prompt); $p.StandardInput.Close() } catch { }
        $timedOut = $false
        while (-not $timedOut) {
            $t = $p.StandardOutput.ReadLineAsync()
            while (-not $t.Wait(500)) { if ([DateTime]::UtcNow -ge $Deadline) { $timedOut = $true; break } }
            if ($timedOut) { break }
            $line = $t.Result
            if ($null -eq $line) { break }
            $events.WriteLine($line)
        }
        if (-not $timedOut) {
            $left = [Math]::Max(1000, ($Deadline - [DateTime]::UtcNow).TotalMilliseconds)
            if (-not $p.WaitForExit([int][Math]::Min($left, [int]::MaxValue))) { $timedOut = $true }
        }
        if ($timedOut) {
            $info.timedOut = $true
            try { $p.Kill($true) } catch { }
            [void]$p.WaitForExit(15000)
        }
        else { $p.WaitForExit(); $info.code = $p.ExitCode }
        $errText = if ($errTask.Wait(10000)) { $errTask.Result } else { '' }
        [IO.File]::WriteAllText((Join-Path $RunDir 'stderr.txt'), $errText, $script:Utf8)
    }
    finally { $events.Dispose(); $p.Dispose() }
    return $info
}

# True when a resume never got going: a non-zero exit with no thread or turn event, or a session-not-found error.
function Test-ResumeFailed([string]$RunDir, $Info) {
    if ($Info.timedOut -or $Info.startError -or $null -eq $Info.code -or [int]$Info.code -eq 0) { return $false }
    $err = ''
    $errPath = Join-Path $RunDir 'stderr.txt'
    if (Test-Path -LiteralPath $errPath) { $err = [IO.File]::ReadAllText($errPath, $script:Utf8) }
    if ($err -match '(?i)(?:no (?:session|rollout|conversation|thread) found|(?:session|rollout|conversation|thread)[^\r\n]{0,80}not found|could not find (?:session|rollout|conversation|thread)|unknown session)') { return $true }
    $evPath = Join-Path $RunDir 'events.jsonl'
    if (Test-Path -LiteralPath $evPath) {
        foreach ($line in [IO.File]::ReadLines($evPath, $script:Utf8)) { if ($line -match '"type"\s*:\s*"(?:thread|turn)\.') { return $false } }
    }
    return $true
}

# -RunWorker: the detached runner. Starts codex, enforces the total cap (kills the process tree), writes exit.json.
# A resume that fails to start is retried once as a fresh exec in the same worktree (AC36); the first try's files are
# kept as resume-*. Writes nothing to stdout.
function Invoke-Runner([string]$RunDir) {
    $info = @{ code = $null; timedOut = $false; startError = $null; runnerError = $null }
    try {
        $ctx = Read-JsonFile (Join-Path $RunDir 'context.json')
        $deadline = [DateTime]::UtcNow.AddSeconds([double]$ctx.totalTimeoutSec)
        $once = Invoke-CodexOnce $ctx $RunDir @($ctx.argv) ([string]$ctx.prompt) $deadline
        foreach ($k in @($once.Keys)) { $info[$k] = $once[$k] }
        if ($ctx.fallbackArgv -and (Test-ResumeFailed $RunDir $once)) {
            $cause = Get-ErrorCause ([IO.File]::ReadAllText((Join-Path $RunDir 'stderr.txt'), $script:Utf8)) @()
            foreach ($n in 'events.jsonl', 'stderr.txt', 'result.json') {
                $src = Join-Path $RunDir $n
                if (Test-Path -LiteralPath $src) { Move-Item -LiteralPath $src -Destination (Join-Path $RunDir "resume-$n") -Force }
            }
            $resumeCode = $info.code
            $once = Invoke-CodexOnce $ctx $RunDir @($ctx.fallbackArgv) ([string]$ctx.fallbackPrompt) $deadline
            foreach ($k in @($once.Keys)) { $info[$k] = $once[$k] }
            $info.resumeFailed = $true
            $info.resumeCause = $(if ($cause) { $cause } else { "codex exec resume exited $resumeCode" })
        }
    }
    catch { $info.runnerError = $_.Exception.Message }
    Save-ExitInfo $RunDir $info
}
function Start-Runner([string]$RunDir) {
    $psi = [Diagnostics.ProcessStartInfo]::new($script:Pwsh)
    foreach ($a in @('-NoProfile', '-NonInteractive', '-File', $PSCommandPath, '-RunWorker', $RunDir)) { $psi.ArgumentList.Add($a) }
    if ($IsWindows) {
        # ShellExecute starts it with no inherited handles: the caller's stdout pipe closes when this process exits.
        $psi.UseShellExecute = $true
        $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    }
    else {
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    }
    $p = [Diagnostics.Process]::Start($psi)
    if (-not $IsWindows) { try { $p.StandardInput.Close() } catch { } }
    $launch = @{ runnerPid = $p.Id; runnerStart = $p.StartTime.ToUniversalTime().ToString('o') }
    Write-JsonFile (Join-Path $RunDir 'launch.json') $launch
}

function Test-RunnerAlive([string]$RunDir) {
    $f = Join-Path $RunDir 'launch.json'
    if (-not (Test-Path -LiteralPath $f)) { return $false }
    try { $l = Read-JsonFile $f } catch { return $false }
    $p = Get-Process -Id ([int]$l.runnerPid) -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    try { return ($p.StartTime.ToUniversalTime().ToString('o') -eq [string]$l.runnerStart) } catch { return $true }
}

# The newest envelope.txt under <main>/.workflow/evidence/<folder>/ whose Session: is $Session, as { Text (its Summary
# and Changed); RunDir; Wt (the worktree in the context.json beside it, or $null) }, or $null. AC36 uses Wt to decide
# whether the session can be resumed and Text as the earlier work when it cannot.
function Get-PreviousEnvelope([string]$Main, [string]$Folder, [string]$Session) {
    $root = Join-Path $Main ".workflow/evidence/$Folder"
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return $null }
    $rx = '(?m)^Session: ' + [regex]::Escape($Session) + '\s*$'
    foreach ($f in (Get-ChildItem -LiteralPath $root -Recurse -File -Filter 'envelope.txt' -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)) {
        $text = [IO.File]::ReadAllText($f.FullName, $script:Utf8) -replace "`r`n", "`n"
        if ($text -notmatch $rx) { continue }
        $out = [Collections.Generic.List[string]]::new()
        $m = [regex]::Match($text, '(?m)^Summary: (.*)$')
        $out.Add('Summary: ' + $(if ($m.Success) { $m.Groups[1].Value } else { 'none' }))
        $c = [regex]::Match($text, '(?m)^Changed:(?: (none))?\n?((?:- .*\n?)*)')
        if (-not $c.Success -or $c.Groups[1].Success) { $out.Add('Changed: none') }
        else { $out.Add('Changed:'); foreach ($l in ($c.Groups[2].Value -split "`n" | Where-Object { $_ })) { $out.Add($l) } }
        $origin = $null
        try {
            $pc = Read-JsonFile (Join-Path $f.DirectoryName 'context.json')
            if ($pc -and $pc.wt) { $origin = ([IO.Path]::GetFullPath([string]$pc.wt)).TrimEnd('\', '/') }
        }
        catch { $origin = $null }
        return @{ Text = ($out -join "`n"); RunDir = $f.DirectoryName; Wt = $origin }
    }
    return $null
}

# Run ids whose codex process is still going: a pointer in <main>/.workflow/runs, no exit.json, a live runner.
function Get-LiveRuns([string]$Main) {
    $dir = Join-Path $Main '.workflow/runs'
    $live = [Collections.Generic.List[string]]::new()
    if (Test-Path -LiteralPath $dir -PathType Container) {
        foreach ($f in (Get-ChildItem -LiteralPath $dir -File)) {
            if ($f.Name -notmatch $script:RunIdPattern) { continue }
            try { $rd = ([IO.File]::ReadAllText($f.FullName, $script:Utf8)).Trim() } catch { continue }
            if (-not $rd -or -not (Test-Path -LiteralPath (Join-Path $rd 'context.json'))) { continue }
            if (Test-Path -LiteralPath (Join-Path $rd 'exit.json')) { continue }
            if (Test-RunnerAlive $rd) { $live.Add($f.Name) }
        }
    }
    return , @($live)
}

# $true when the run has ended (exit.json present, or the runner died and exit.json was written for it).
function Wait-RunDone([string]$RunDir, [int]$WaitSec) {
    $exitFile = Join-Path $RunDir 'exit.json'
    $deadline = [DateTime]::UtcNow.AddSeconds($WaitSec)
    while ($true) {
        if (Test-Path -LiteralPath $exitFile) { return $true }
        if (-not (Test-RunnerAlive $RunDir)) {
            Start-Sleep -Milliseconds 500
            if (Test-Path -LiteralPath $exitFile) { return $true }
            Save-ExitInfo $RunDir @{ code = $null; timedOut = $false; startError = $null; runnerError = 'the runner process ended without writing exit.json' }
            return $true
        }
        if ([DateTime]::UtcNow -ge $deadline) { return $false }
        Start-Sleep -Milliseconds 250
    }
}

# Messages from error events, failed turns and error items, in order.
function Read-Events([string]$Path) {
    $res = @{ Session = $null; Messages = [Collections.Generic.List[string]]::new(); Count = 0 }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $res }
    foreach ($line in [IO.File]::ReadLines($Path, $script:Utf8)) {
        if (-not $line.Trim()) { continue }
        try { $ev = ConvertFrom-JsonText $line } catch { continue }
        if (-not ($ev -is [Collections.IDictionary])) { continue }
        $res.Count++
        switch ([string]$ev.type) {
            'thread.started' { if (-not $res.Session -and $ev.thread_id) { $res.Session = [string]$ev.thread_id } }
            'error' { if ($ev.message) { $res.Messages.Add([string]$ev.message) } }
            'turn.failed' { if ($ev.error -is [Collections.IDictionary] -and $ev.error.message) { $res.Messages.Add([string]$ev.error.message) } }
            default {
                if ($ev.item -is [Collections.IDictionary] -and [string]$ev.item.type -eq 'error' -and $ev.item.message) { $res.Messages.Add([string]$ev.item.message) }
            }
        }
    }
    return $res
}

# Errors of $Value against the strict JSON-schema subset of envelope.schema.json (object, array, string, enum).
function Test-Schema($S, $V, [string]$Path, $Errors) {
    switch ([string]$S.type) {
        'object' {
            if (-not ($V -is [Collections.IDictionary])) { $Errors.Add("${Path}: not an object"); return }
            $props = if ($S.properties -is [Collections.IDictionary]) { $S.properties } else { @{} }
            $propNames = @($props.Keys)
            foreach ($r in @($S.required)) { if (@($V.Keys) -cnotcontains [string]$r) { $Errors.Add("$Path.${r}: missing") } }
            $closed = $S.Contains('additionalProperties') -and $S.additionalProperties -eq $false
            foreach ($k in @($V.Keys)) {
                if ($propNames -ccontains [string]$k) { Test-Schema $props[$k] $V[$k] "$Path.$k" $Errors }
                elseif ($closed) { $Errors.Add("$Path.${k}: not allowed") }
            }
        }
        'array' {
            if ($null -eq $V -or $V -is [string] -or $V -is [Collections.IDictionary] -or -not ($V -is [Collections.IList])) { $Errors.Add("${Path}: not an array"); return }
            $i = 0
            foreach ($x in $V) { if ($S.items) { Test-Schema $S.items $x "$Path[$i]" $Errors }; $i++ }
        }
        'string' {
            if (-not ($V -is [string])) { $Errors.Add("${Path}: not a string"); return }
            if ($S.Contains('enum') -and @($S.enum) -cnotcontains $V) { $Errors.Add("${Path}: '$V' is not one of $(@($S.enum) -join ', ')") }
        }
        default { $Errors.Add("${Path}: schema type '$($S.type)' is not supported by the dispatcher") }
    }
}

# The worktree's change against Base through a temporary index: partial.patch, the added-lines text and raw changes.
# The worktree's own index is never touched. The worker's temp folder goes first: it is scratch, never part of the change.
function Get-WorktreeDiff([string]$Wt, [string]$Base, [string]$RunDir) {
    $res = @{ Text = ''; Changes = @(); Patch = $null }
    Remove-Item -LiteralPath (Join-Path $Wt '.tmp-codex') -Recurse -Force -ErrorAction SilentlyContinue
    $idxPath = (Invoke-GitOrThrow $Wt @('rev-parse', '--path-format=absolute', '--git-path', 'index')).Trim()
    $tmpIdx = Join-Path $RunDir 'index.tmp'
    if (Test-Path -LiteralPath $idxPath -PathType Leaf) { Copy-Item -LiteralPath $idxPath -Destination $tmpIdx -Force }
    $envAdd = @{ GIT_INDEX_FILE = $tmpIdx }
    $opts = @('--no-ext-diff', '--no-textconv', '--no-color', '--no-relative', '--src-prefix=a/', '--dst-prefix=b/')
    $tmpText = Join-Path $RunDir 'diff.tmp'
    try {
        [void](Invoke-GitOrThrow $Wt @('add', '-A', '--', '.') $envAdd)
        [void](Invoke-GitOrThrow $Wt (@('diff', '--cached', '--raw', '-z', '--no-abbrev', '--no-renames') + $opts + @($Base, "--output=$tmpText")) $envAdd)
        $tokens = [IO.File]::ReadAllText($tmpText, $script:Utf8) -split "`0"
        $changes = @(for ($i = 0; $i -lt $tokens.Count - 1; $i++) {
                $m = [regex]::Match($tokens[$i].Trim(), '^:\d+ (\d+) [0-9a-f]+ ([0-9a-f]+) ([A-Z])\d*$')
                if (-not $m.Success) { continue }
                $i++
                [pscustomobject]@{ Path = $tokens[$i]; Status = $m.Groups[3].Value; Mode = $m.Groups[1].Value; Blob = $m.Groups[2].Value }
            })
        $res.Changes = $changes
        if ($changes.Count) {
            [void](Invoke-GitOrThrow $Wt (@('diff', '--cached', '--text', '--unified=0') + $opts + @($Base, "--output=$tmpText")) $envAdd)
            $res.Text = [IO.File]::ReadAllText($tmpText, $script:Utf8)
            $patch = Join-Path $RunDir 'partial.patch'
            [void](Invoke-GitOrThrow $Wt (@('diff', '--cached', '--binary', '--full-index') + $opts + @($Base, "--output=$patch")) $envAdd)
            $res.Patch = $patch
        }
    }
    finally {
        Remove-Item -LiteralPath $tmpIdx, $tmpText -Force -ErrorAction SilentlyContinue
    }
    return $res
}

# The first message (events first, then stderr) that matches any of the patterns, as { Match; Text }, or $null.
function Find-PatternHit([string[]]$Patterns, [string[]]$Texts) {
    foreach ($t in $Texts) {
        if (-not $t) { continue }
        foreach ($p in $Patterns) {
            if (-not $p) { continue }
            $m = Test-RxMatch $p $t
            if ($m.Success) { return @{ Match = $m; Text = $t } }
        }
    }
    return $null
}

# reset_at from the limit message per vendors.json reset_patterns (local time), else now + cooldown_minutes.
function Get-ResetAt($Codex, [string]$Text) {
    $now = [DateTimeOffset]::Now
    foreach ($rp in @($Codex.reset_patterns)) {
        $m = Test-RxMatch ([string]$rp.regex) $Text
        if (-not $m.Success) { continue }
        switch ([string]$rp.kind) {
            'at' {
                $when = [regex]::Replace($m.Groups['when'].Value, '[\s\u00A0\u202F]+', ' ').Trim()
                if ($rp.strip) { $when = (New-Rx ([string]$rp.strip)).Replace($when, '') }
                foreach ($f in @($rp.formats)) {
                    $dt = [DateTime]::MinValue
                    if ([DateTime]::TryParseExact($when, [string]$f, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AllowWhiteSpaces, [ref]$dt)) {
                        if ([string]$f -notmatch 'y') {
                            $dt = [DateTime]::Today.Add($dt.TimeOfDay)
                            if ($dt -le $now.LocalDateTime) { $dt = $dt.AddDays(1) }
                        }
                        return [DateTimeOffset]::new([DateTime]::SpecifyKind($dt, [DateTimeKind]::Local))
                    }
                }
            }
            'in' {
                $n = [double]::Parse($m.Groups['n'].Value, [Globalization.CultureInfo]::InvariantCulture)
                $sec = if ($m.Groups['u'].Value -eq 'ms') { $n / 1000 } else { $n }
                return $now.AddSeconds([Math]::Max(1, $sec))
            }
            'later' { return $now.AddMinutes([double]$(if ($rp.cooldown_minutes) { $rp.cooldown_minutes } else { $Codex.cooldown_minutes })) }
        }
    }
    return $now.AddMinutes([double]$Codex.cooldown_minutes)
}

# Where the Test-command re-run goes (Security row 12: a host re-run is the main session's own trust). Host when the
# runner cannot work inside the MXC sandbox: codex sandbox missing; an exe under WindowsApps (Store pwsh and the
# app-execution aliases cannot start there, P4, L-020); `dotnet test` / `dotnet vstest` (the VSTest testhost talks to
# its runner over loopback, which the network-off sandbox blocks, L-021, L-029). Else the sandbox. Returns @{ Where; Why }.
function Get-RerunPlace($Ctx) {
    $exe = [string]$Ctx.testExe
    $name = [IO.Path]::GetFileNameWithoutExtension($exe)
    $sub = if (@($Ctx.testArgv).Count -gt 1) { ([string]@($Ctx.testArgv)[1]).ToLowerInvariant() } else { '' }
    if (-not [bool]$Ctx.sandboxAvailable) { return @{ Where = 'host'; Why = 'codex sandbox is not available' } }
    if ($exe -match '(?i)[\\/]WindowsApps[\\/]') { return @{ Where = 'host'; Why = 'a WindowsApps exe cannot start inside the sandbox' } }
    if ($name -ieq 'dotnet' -and $sub -in 'test', 'vstest') { return @{ Where = 'host'; Why = 'the VSTest testhost needs loopback, which the network-off sandbox blocks' } }
    return @{ Where = 'sandbox'; Why = $null }
}

# A sandbox re-run whose runner never got going: the exe did not start, or the output names a sandbox start failure
# (vendors.json unavailable_patterns.sandbox) or a blocked runner (testhost / loopback socket, access to the runner).
# A test that ran and failed is not one of these.
$script:SandboxBlockedPatterns = @(
    '(?i)\btesthost\b[^\r\n]*(?:connect|socket|exited|timed? ?out|failed|could not)',
    '(?i)(?:could not|failed to|unable to) (?:connect to|negotiate with) (?:the )?test ?host',
    '(?i)an attempt was made to access a socket in a way forbidden',
    '(?i)\bvstest\b[^\r\n]*(?:connection|socket)[^\r\n]*(?:refused|failed|timed? ?out)',
    '(?i)the system cannot (?:execute|run) the specified program',
    '(?i)(?:cannot|could not|failed to|unable to) (?:launch|start|create process|spawn)\b[^\r\n]*(?:access is denied|permission denied|sandbox)')
function Test-SandboxBlockedRun($R, $Codex) {
    if ($R.StartError) { return $true }
    if ($null -ne $R.Code -and [int]$R.Code -eq 0) { return $false }
    $text = [string]$R.Out + "`n" + [string]$R.Err
    if ($text.Length -gt 256KB) { $text = $text.Substring(0, 128KB) + "`n" + $text.Substring($text.Length - 128KB) }
    $pats = @($script:SandboxBlockedPatterns)
    if ($Codex -and $Codex.unavailable_patterns -and $Codex.unavailable_patterns.Contains('sandbox')) { $pats += @($Codex.unavailable_patterns['sandbox']) }
    return [bool](Find-PatternHit $pats @($text))
}

function Write-TestLog([string]$Path, $Ctx, [string]$Where, $R, [string]$Note) {
    $head = "# argv: $(@($Ctx.testArgv) | ConvertTo-Json -Compress)`n# where: $Where`n"
    if ($Note) { $head += "# note: $Note`n" }
    $head += "# exit: $($R.Code) timedOut: $($R.TimedOut) startError: $($R.StartError)`n"
    [IO.File]::WriteAllText($Path, $head + $R.Out + "`n# stderr`n" + $R.Err, $script:Utf8)
}

# Re-runs the Test-command in the worktree, in the sandbox or on the host (Get-RerunPlace). A sandbox run that could
# not start the runner is re-run once on the host; its log is kept as test-sandbox.log. test.log holds the run that
# gives the verdict, with `# where: host | sandbox`. Returns @{ Code; TimedOut; StartError; Where; Log; Note }.
function Invoke-TestRerun($Ctx, [string]$RunDir, $Codex) {
    $log = Join-Path $RunDir 'test.log'
    $envMap = Get-ChildEnv ([string]$Ctx.tmpDir)
    New-Item -ItemType Directory -Force ([string]$Ctx.tmpDir) | Out-Null
    $exe = [string]$Ctx.testExe
    $rest = @($Ctx.testArgv | Select-Object -Skip 1)
    $timeout = [int][Math]::Max(60, [Math]::Min([double]$Ctx.totalTimeoutSec, 1800))
    $place = Get-RerunPlace $Ctx
    $note = $place.Why
    if ($place.Where -eq 'sandbox') {
        $profileArgs = @($Ctx.backendArgs | Where-Object { $_ })
        $profileArgs += if ($Ctx.denyProfile) { @($Ctx.denySandboxArgs | Where-Object { $_ }) + @('-P', [string]$Ctx.denyProfile) } else { @('-P', ':workspace') }
        $argv = @('sandbox') + $profileArgs + @('-C', [string]$Ctx.wt, '--', $exe) + $rest
        $r = Invoke-Proc -Exe ([string]$Ctx.exe) -Argv $argv -Cwd ([string]$Ctx.wt) -EnvMap $envMap -TimeoutSec $timeout
        if (-not $r.TimedOut -and (Test-SandboxBlockedRun $r $Codex)) {
            $sbLog = Join-Path $RunDir 'test-sandbox.log'
            Write-TestLog $sbLog $Ctx 'sandbox' $r 'the runner could not start inside the sandbox; re-run on the host'
            $why = if ($r.StartError) { "did not start: $($r.StartError)" } else { "exit $($r.Code)" }
            $note = "the sandbox run could not start the runner ($why, log $sbLog)"
            $place = @{ Where = 'host'; Why = $note }
        }
        else { $note = $null }
    }
    if ($place.Where -eq 'host') {
        $r = Invoke-Proc -Exe $exe -Argv $rest -Cwd ([string]$Ctx.wt) -EnvMap $envMap -TimeoutSec $timeout
    }
    Write-TestLog $log $Ctx $place.Where $r $note
    return @{ Code = $r.Code; TimedOut = $r.TimedOut; StartError = $r.StartError; Where = $place.Where; Log = $log; Note = $note }
}

# True when a worker Partial has one open item only: the Test-command it could not start inside the sandbox
# (worker-rules.md: a `not_verified` entry starting `Test-command blocked by the sandbox:`; or, from an older worker,
# one naming the Test-command's exe or full argv text with a start failure). Every `not_verified` entry must be that
# item and every `verified` fail that same start failure; `limitations`, `infeasible` and `needs_main_gd` must be
# empty or none. The summary is not read. The dispatcher's re-run then gives the verdict.
function Test-SandboxOnlyPartial($Result, $Ctx) {
    if ([string]$Result.status -ne 'Partial' -or -not $Ctx.testArgv) { return $false }
    $isNone = { param($t) $s = ([string]$t).Trim(); (-not $s) -or $s -eq 'none' }
    foreach ($f in 'infeasible', 'needs_main_gd') { if (-not (& $isNone $Result[$f])) { return $false } }
    # Any limitation is an open item of its own.
    foreach ($x in @($Result.limitations)) { if (-not (& $isNone $x)) { return $false } }
    # An entry is the blocked Test-command when it starts with the worker-rules.md marker, or (older workers) names the
    # Test-command's exe or its full argv text together with a start failure. Wording that names neither does not count.
    $argv = @($Ctx.testArgv | ForEach-Object { [string]$_ })
    $exeRx = '(?i)(?<![\w.-])' + [regex]::Escape([IO.Path]::GetFileNameWithoutExtension($argv[0])) + '(?:\.exe)?(?![\w-])'
    $fullText = $argv -join ' '
    $cause = '(?i)sandbox|testhost|loopback|socket|access (?:is )?denied|permission denied|could not (?:launch|start|run|access)|cannot (?:launch|start|run|access)|failed to (?:launch|start)|did not start|not start'
    $isBlocked = {
        param($t)
        $s = [string]$t
        if ($s -match '(?i)^\s*Test-command blocked by the sandbox:') { return $true }
        $named = ($s -match $exeRx) -or $s.IndexOf($fullText, [StringComparison]::OrdinalIgnoreCase) -ge 0
        return ($named -and $s -match $cause)
    }
    $hit = $false
    # Every not_verified entry must be that blocked Test-command: any other entry is another open item.
    foreach ($x in @($Result.not_verified)) {
        if (& $isNone $x) { continue }
        if (& $isBlocked $x) { $hit = $true } else { return $false }
    }
    # Every verified fail must be that same start failure.
    foreach ($v in @($Result.verified)) {
        $res = [string]$v.result
        if ($res -notmatch '(?i)^\s*fail') { continue }
        if (& $isBlocked ("$($v.check) $res")) { $hit = $true } else { return $false }
    }
    return $hit
}

function Get-RunEnvelope([string]$RunDir) {
    $ctx = Read-JsonFile (Join-Path $RunDir 'context.json')
    $exitInfo = Read-JsonFile (Join-Path $RunDir 'exit.json')
    $cfg = Read-Vendors ([string]$ctx.main)
    $codex = $cfg.vendors.codex
    $wt = [string]$ctx.wt
    $E = New-Envelope
    $E.Model = "$($ctx.model)/$($ctx.effort)"
    $eventsPath = Join-Path $RunDir 'events.jsonl'
    if (Test-Path -LiteralPath $eventsPath) { $E.Events = $eventsPath }
    $attemptText = if ($ctx.budget) { "$($ctx.attempt)/$($ctx.budget)" } else { [string]$ctx.attempt }
    $partialNote = "worktree left as is: $wt"

    $ev = Read-Events $eventsPath
    if ($ev.Session -and $ev.Session -match '^[0-9A-Za-z-]{1,80}$') { $E.Session = $ev.Session }
    if ($ctx.resumeSkipped) { $E.NotVerified.Add("session not resumed ($($ctx.resumeSkipped))") }
    if ($exitInfo.resumeFailed) { $E.NotVerified.Add("session not resumed ($(ConvertTo-OneLine $exitInfo.resumeCause 400)); ran as a fresh exec with the earlier envelope as context") }
    $stderrPath = Join-Path $RunDir 'stderr.txt'
    $stderrText = ''
    if (Test-Path -LiteralPath $stderrPath) {
        $stderrText = [IO.File]::ReadAllText($stderrPath, $script:Utf8)
        if ($stderrText.Length -gt 1MB) { $stderrText = $stderrText.Substring($stderrText.Length - 1MB) }
    }
    $texts = @($ev.Messages) + @($stderrText)
    $cause = Get-ErrorCause $stderrText $ev.Messages

    # The worker's envelope, schema-checked.
    $result = $null
    $invalid = [Collections.Generic.List[string]]::new()
    $resultPath = Join-Path $RunDir 'result.json'
    if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) { $invalid.Add('no result.json (codex -o)') }
    else {
        try { $result = Read-JsonFile $resultPath } catch { $invalid.Add('result.json is not JSON') }
        if ($null -eq $result -and -not $invalid.Count) { $invalid.Add('result.json is empty') }
        if ($null -ne $result) {
            $schema = Read-JsonFile (Join-Path ([string]$ctx.main) '.claude/vendors/envelope.schema.json')
            Test-Schema $schema $result '$' $invalid
        }
    }
    $valid = ($invalid.Count -eq 0)

    # Row 3: what the worker really changed, and whether any of it is refused.
    $after = Get-WtStatus $wt
    $before = if ($ctx.before -is [Collections.IDictionary]) { $ctx.before } else { @{} }
    $actual = @(Get-ChangedPaths $before $after)
    $refused = [Collections.Generic.List[string]]::new()
    $diff = Get-WorktreeDiff $wt ([string]$ctx.base) $RunDir
    foreach ($p in @(Find-AddedSecrets $diff.Text -NoExempt)) { $refused.Add($p) }
    foreach ($p in @(Find-ForbiddenFiles $wt $diff.Changes)) { $refused.Add($p) }
    $always = @($cfg.always_refused)
    $protected = @($cfg.protected_paths)
    $scope = @($ctx.scope)
    foreach ($p in $actual) {
        if (Test-PathListed $p $always) { $refused.Add("$p - workers never write .workflow/") }
        elseif (Test-PathListed $p $script:GeneratedPaths) { $refused.Add("$p - generated output; the main session regenerates it") }
        elseif ((Test-PathListed $p $protected) -and -not (Test-PathListed $p $scope)) { $refused.Add("$p - protected path not in Files-in-scope") }
    }
    $ignoredNow = Get-IgnoredEntries $wt -Files -Pathspec $always
    if ($null -eq $ignoredNow) { $refused.Add('.workflow/ - the ignored-file check failed; the worktree cannot be cleared') }
    else {
        $was = @($ctx.beforeIgnored)
        foreach ($p in $ignoredNow) { if ($was -notcontains $p) { $refused.Add("$p - workers never write .workflow/ (ignored file)") } }
    }

    $timedOut = [bool]$exitInfo.timedOut
    $startError = [string]$exitInfo.startError
    $runnerError = [string]$exitInfo.runnerError
    $runFailed = $timedOut -or $startError -or $runnerError -or ($null -eq $exitInfo.code) -or ([int]$exitInfo.code -ne 0) -or -not $valid
    $statusPath = Get-StatusPath ([string]$ctx.main)
    $changedLines = @(foreach ($p in $actual) { "${p}: partial worker change, not reviewed" })
    $patchNote = if ($diff.Patch) { "partial.patch: $($diff.Patch)" } else { $null }

    # Row 3
    if ($refused.Count) {
        $E.Status = 'Failed'
        $E.Summary = "worker diff refused ($($refused.Count) finding(s)); nothing may be applied from this worktree"
        foreach ($r in $refused) { $E.Refused.Add($r) }
        foreach ($c in $changedLines) { $E.Changed.Add($c) }
        $E.Attempts = $attemptText
        $E.Limitations.Add($partialNote); if ($patchNote) { $E.Limitations.Add($patchNote) }
        $E.NotVerified.Add('test re-run skipped: the diff was refused')
        $E.Next = 'remove the refused change (new worktree), fix the brief scope, then dispatch again'
        return $E
    }
    $msgTexts = @($texts | Where-Object { $_ })
    # Row 4
    if ($runFailed) {
        $hit = Find-PatternHit @($codex.limit_patterns) $msgTexts
        if ($hit) {
            $reset = Get-ResetAt $codex $hit.Text
            $entry = $null
            try { $entry = Update-VendorStatus $statusPath 'codex' @{ state = 'exhausted'; reset_at = (Format-Time $reset); class = 'limit'; source = "run:$($ctx.runId)" } }
            catch { $E.Limitations.Add("vendor-status.json not written: $($_.Exception.Message)") }
            $until = if ($entry -and [string]$entry.state -eq 'exhausted' -and $entry.reset_at) { [string]$entry.reset_at } else { Format-Time $reset }
            $doc = Read-StatusDoc $statusPath
            $E.Status = 'Blocked'
            $E.Summary = "vendor exhausted until $until"
            foreach ($c in $changedLines) { $E.Changed.Add($c) }
            $E.NotVerified.Add('the worker stopped at the usage limit')
            $E.Attempts = '0 (quota) - not counted'
            $E.Limitations.Add($partialNote); if ($patchNote) { $E.Limitations.Add($patchNote) }
            $E.NextVendor = Get-NextVendor $cfg ([string]$ctx.chain) $doc
            $E.Next = 'Next-vendor in the same worktree, brief adds Partial state from codex: <Changed> (routing.md Stop rule)'
            return $E
        }
        # Row 5
        $hit = Find-PatternHit @($codex.model_missing_patterns) $msgTexts
        if ($hit) {
            $id = if ($hit.Match.Groups['model'].Success -and $hit.Match.Groups['model'].Value) { $hit.Match.Groups['model'].Value } else { [string]$ctx.model }
            $E.Status = 'Blocked'
            $E.Summary = "model retired: $id"
            $E.NotVerified.Add('codex refused the model before any work')
            $E.Attempts = '0 - not counted (model retired)'
            $E.NeedsMainGd = "codex model $id is not available: update tiers or chains in .claude/vendors/vendors.json"
            $E.Next = 'main GD edits .claude/vendors/vendors.json'
            $E.NextVendor = 'none'
            return $E
        }
        # Row 6
        $class = $null
        if ($startError) { $class = 'start' }
        else {
            $order = if ($codex.unavailable_order) { @($codex.unavailable_order) } else { @('sandbox', 'auth', 'server', 'network') }
            foreach ($c in $order) {
                if ($codex.unavailable_patterns -and $codex.unavailable_patterns.Contains($c) -and (Find-PatternHit @($codex.unavailable_patterns[$c]) $msgTexts)) { $class = [string]$c; break }
            }
        }
        if ($class) {
            $reset = [DateTimeOffset]::Now.AddMinutes([double]$codex.cooldown_minutes)
            try { [void](Update-VendorStatus $statusPath 'codex' @{ state = 'unavailable'; reset_at = (Format-Time $reset); class = $class; source = "run:$($ctx.runId)" }) }
            catch { $E.Limitations.Add("vendor-status.json not written: $($_.Exception.Message)") }
            $doc = Read-StatusDoc $statusPath
            $E.Status = 'Blocked'
            $E.Summary = "vendor unavailable: $class"
            foreach ($c in $changedLines) { $E.Changed.Add($c) }
            $E.NotVerified.Add($(if ($startError) { "codex did not start: $startError" } else { 'codex stopped before a result' }))
            $E.Attempts = "0 - not counted (vendor unavailable: $class)"
            if ($class -eq 'auth') { $E.NeedsMainGd = 'run codex login' }
            if ($class -eq 'start') { $E.NeedsMainGd = 'install codex' }
            if ($class -eq 'sandbox') { $E.NeedsMainGd = $script:MxcNeeds }
            if ($cause) { $E.Limitations.Add("cause: $cause") }
            if ($patchNote) { $E.Limitations.Add($patchNote) }
            $E.NextVendor = Get-NextVendor $cfg ([string]$ctx.chain) $doc
            $E.Next = 'Next-vendor in the same worktree (routing.md Stop rule)'
            return $E
        }
    }
    # Row 7
    if ($timedOut) {
        $E.Status = 'Failed'
        $E.Summary = 'worker timed out'
        foreach ($c in $changedLines) { $E.Changed.Add($c) }
        $E.Attempts = $attemptText
        $E.Limitations.Add("total cap $($ctx.totalTimeoutSec) s reached; the codex process tree was killed")
        $E.Limitations.Add($partialNote); if ($patchNote) { $E.Limitations.Add($patchNote) }
        $E.NotVerified.Add('no envelope: the run was killed')
        $E.Next = 'split the step or raise vendors.codex.total_timeout_min, then dispatch again'
        return $E
    }
    # Row 8
    if ($runnerError -or -not $valid) {
        $E.Status = 'Failed'
        $E.Summary = 'worker returned no valid envelope'
        if ($cause) { $E.Summary += " - $cause" }
        foreach ($c in $changedLines) { $E.Changed.Add($c) }
        $E.Attempts = $attemptText
        if ($runnerError) { $E.Limitations.Add("runner: $runnerError") }
        foreach ($x in @($invalid | Select-Object -First 6)) { $E.Limitations.Add("envelope: $x") }
        if ($null -ne $exitInfo.code) { $E.Limitations.Add("codex exit code $($exitInfo.code)") }
        $E.Limitations.Add($partialNote); if ($patchNote) { $E.Limitations.Add($patchNote) }
        $E.Next = 'read events.jsonl and stderr.txt in the run folder, then dispatch again'
        return $E
    }

    # Rows 9 and 10: the worker's envelope, checked against git and re-run.
    $ws = [string]$result.status
    $E.Status = $ws
    foreach ($c in @($result.changed)) { $E.Changed.Add("$(ConvertTo-OneLine $c.path 400): $(ConvertTo-OneLine $c.what)") }
    foreach ($v in @($result.verified)) { $E.Verified.Add("$(ConvertTo-OneLine $v.check 400): $(ConvertTo-OneLine $v.result)") }
    foreach ($x in @($result.not_verified)) { $E.NotVerified.Add([string]$x) }
    $E.Attempts = [string]$result.attempts
    foreach ($x in @($result.assumptions)) { $E.Assumptions.Add([string]$x) }
    foreach ($x in @($result.limitations)) { $E.Limitations.Add([string]$x) }
    foreach ($x in @($result.out_of_scope)) { $E.OutOfScope.Add([string]$x) }
    foreach ($x in @($result.fixes)) { $E.Fixes.Add([string]$x) }
    $E.NeedsMainGd = [string]$result.needs_main_gd
    $E.Next = [string]$result.next
    $E.Infeasible = [string]$result.infeasible
    foreach ($x in @($result.extras)) {
        $label = ConvertTo-OneLine $x.label 40
        if ($label -cnotmatch '^[A-Za-z][A-Za-z0-9 -]{0,39}$') { $label = 'Worker-extra' }
        elseif (@($script:ReservedLabels | Where-Object { $_ -ieq $label }).Count) { $label = "Worker-$label" }
        $E.Extras.Add("${label}: $(ConvertTo-OneLine $x.text)")
    }
    $findings = [Collections.Generic.List[string]]::new()

    $claimed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($c in @($result.changed)) { $p = ConvertTo-RelPath ([string]$c.path) $wt; if ($p) { [void]$claimed.Add($p) } }
    $actualSet = [Collections.Generic.HashSet[string]]::new([string[]]$actual, [StringComparer]::OrdinalIgnoreCase)
    $notChanged = @($claimed | Where-Object { -not $actualSet.Contains($_) } | Sort-Object)
    $notClaimed = @($actual | Where-Object { -not $claimed.Contains($_) })
    if ($notChanged.Count -or $notClaimed.Count) {
        $findings.Add('changed list differs from git status')
        $E.Verified.Add("dispatcher changed vs git status: fail - claimed but not changed: $(Format-Items $notChanged ', '); changed but not claimed: $(Format-Items $notClaimed ', ')")
    }
    else { $E.Verified.Add("dispatcher changed vs git status: pass ($($actual.Count) path(s))") }
    $outside = @($actual | Where-Object { -not (Test-PathListed $_ $scope) })
    if ($outside.Count) {
        $findings.Add('path outside Files-in-scope')
        $E.Verified.Add("dispatcher Files-in-scope: fail - outside: $(Format-Items $outside ', ')")
    }
    else { $E.Verified.Add('dispatcher Files-in-scope: pass') }
    $E.Verified.Add('dispatcher diff secret and protected-path scan: pass')

    # A Partial whose only open item is the Test-command the sandbox blocked is re-run too: a pass makes it Done.
    $sandboxOnly = Test-SandboxOnlyPartial $result $ctx
    if ($ctx.testArgv) {
        if ($ws -eq 'Done' -or $sandboxOnly) {
            $t = Invoke-TestRerun $ctx $RunDir $codex
            if ($t.Note) { $E.Verified.Add("dispatcher test re-run place: $($t.Where) - $($t.Note)") }
            if ($t.Code -eq 0) {
                $E.Verified.Add("dispatcher test re-run ($($t.Where)): pass - exit 0, log $($t.Log)")
                if ($sandboxOnly) {
                    $E.Status = 'Done'
                    $E.Verified.Add('dispatcher worker Partial -> Done: its only open item was the Test-command the sandbox blocked; the re-run above is the verdict')
                }
            }
            else {
                $why = if ($t.TimedOut) { 'timed out' } elseif ($t.StartError) { "did not start: $($t.StartError)" } else { "exit $($t.Code)" }
                $findings.Add("Test-command re-run failed ($why)")
                $E.Verified.Add("dispatcher test re-run ($($t.Where)): fail - $why, log $($t.Log)")
            }
        }
        else { $E.NotVerified.Add("dispatcher test re-run skipped: worker status $ws") }
    }
    else { $E.NotVerified.Add("no Test-command $script:EmDash verified by the main-session check after apply") }
    if ($ctx.restore) { $E.Verified.Add("dispatcher dotnet restore before the run: exit $($ctx.restore.code), log $($ctx.restore.log)") }

    if ($ctx.canary) { $E.Verified.Add("dispatcher read-deny canary before the run: $($ctx.canary)") }
    $summary = ConvertTo-OneLine $result.summary
    if ($findings.Count) {
        if ($E.Status -eq 'Done') { $E.Status = 'Partial' }
        $E.Summary = "Dispatcher: $($findings -join '; '). Worker: $summary"
        if ($patchNote) { $E.Limitations.Add($patchNote) }
    }
    elseif ($sandboxOnly -and $E.Status -eq 'Done') { $E.Summary = "Dispatcher: Done - the worker's Partial was only the Test-command the sandbox blocked, and the re-run passed. Worker: $summary" }
    else { $E.Summary = $summary }
    return $E
}

# Waits for the run, then post-checks it once (post.lock) and prints its envelope. Never returns.
# post.lock lives at <main>/.workflow/runs/<runId>.post.lock (ignored there; not the evidence folder, where a lock
# file left by a non-Windows run would show as untracked). Get-LiveRuns skips it: it is not a bare run id.
function Complete-Run([string]$Main, [string]$RunDir, [string]$RunId, [int]$WaitSec) {
    $envFile = Join-Path $RunDir 'envelope.txt'
    if (Test-Path -LiteralPath $envFile) { [Console]::Out.Write([IO.File]::ReadAllText($envFile, $script:Utf8)); exit 0 }
    $deadline = [DateTime]::UtcNow.AddSeconds($WaitSec)
    if (-not (Wait-RunDone $RunDir $WaitSec)) { [Console]::Out.WriteLine("Running: $RunId"); exit 3 }
    $runs = Join-Path $Main '.workflow/runs'
    New-Item -ItemType Directory -Force $runs | Out-Null
    $lock = Join-Path $runs "$RunId.post.lock"
    while ($true) {
        if (Test-Path -LiteralPath $envFile) { [Console]::Out.Write([IO.File]::ReadAllText($envFile, $script:Utf8)); exit 0 }
        $script:PostLock = Open-LockFile $lock
        if ($script:PostLock) { break }
        if ([DateTime]::UtcNow -ge $deadline) { [Console]::Out.WriteLine("Running: $RunId"); exit 3 }
        Start-Sleep -Milliseconds 250
    }
    # The holder before this one may have written the envelope just before it let go.
    if (Test-Path -LiteralPath $envFile) { Exit-FileLock $script:PostLock; [Console]::Out.Write([IO.File]::ReadAllText($envFile, $script:Utf8)); exit 0 }
    try { $E = Get-RunEnvelope $RunDir }
    catch { Stop-Internal "post-check failed: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber)); the worktree is unreviewed" $RunDir }
    try {
        $ctx = Read-JsonFile (Join-Path $RunDir 'context.json')
        Remove-Item -LiteralPath (Join-Path ([string]$ctx.wt) '.tmp-codex') -Recurse -Force -ErrorAction SilentlyContinue
    }
    catch { }
    Write-Final $E 0 $RunDir
}

# =================================================================================================================
# Modes
# =================================================================================================================

function Invoke-BriefMode([int]$WaitSec) {
    $main = Resolve-MainCheckout
    if (-not $main) { Stop-Usage 'run -BriefFile from inside the main checkout or one of its worktrees' }
    $cfg = Get-VendorsOrStop $main
    $codex = $cfg.vendors.codex
    $briefPath = [IO.Path]::GetFullPath($BriefFile, (Get-Location).ProviderPath)
    if (-not (Test-Path -LiteralPath $briefPath -PathType Leaf)) { Stop-Usage "no brief file at $briefPath" }
    if ((Get-Item -LiteralPath $briefPath).Length -gt 512KB) { Stop-Usage "the brief file is over 512 KB: $briefPath" }
    $briefText = [IO.File]::ReadAllText($briefPath, $script:Utf8) -replace "`r`n", "`n"
    $b = Read-Brief $briefText
    $roleCfg = Get-RoleCfg $cfg $b.Role
    $chainName = Get-ChainName $cfg $b.Role $b.Step
    $runId = New-RunId
    $runDir = [IO.Path]::GetFullPath((Join-Path $main (".workflow/evidence/{0}/attempt-{1}/{2}-codex-{3}" -f $b.Folder, $b.Attempt, $b.Role, $runId)))
    New-Item -ItemType Directory -Force $runDir | Out-Null
    $budget = if ($b.Budget) { $b.Budget } else { '?' }
    $notCounted = { param($why) "0/$budget - not counted ($why)" }

    $E = New-Envelope
    $E.Status = 'Blocked'
    $E.NotVerified.Add('codex not started')
    $statusPath = Get-StatusPath $main
    $doc = Read-StatusDoc $statusPath
    if (-not $doc) {
        $E.Summary = 'vendor-status.json is unreadable'
        $E.Refused.Add("$statusPath is not a vendor status document")
        $E.Attempts = & $notCounted 'vendor status'
        $E.NeedsMainGd = 'repair it with -SetStatus codex=ok (rewrites the file) or delete it'
        Write-Final $E 0 $runDir
    }

    # Row 1: vendor state before start.
    $cs = Get-EffectiveState $doc 'codex'
    if ($cs -ne 'ok') {
        $entry = Get-VendorEntry $doc 'codex'
        $E.Summary = switch ($cs) {
            'off' { 'vendor off' }
            'exhausted' { "vendor exhausted until $($entry.reset_at)" }
            'unavailable' { "vendor unavailable: $(if ($entry.class) { $entry.class } else { 'unknown' }) until $($entry.reset_at)" }
            default { "vendor state $cs" }
        }
        $E.Attempts = & $notCounted "codex $cs"
        $E.NextVendor = Get-NextVendor $cfg $chainName $doc
        $E.Next = 'Next-vendor in the same worktree (routing.md Stop rule)'
        Write-Final $E 0 $runDir
    }

    # Row 2: pre-start refusals (AC17).
    $refusals = [Collections.Generic.List[string]]::new()
    $eligibility = Get-Ineligible $cfg $b.Role $b.Size $b.Risk
    $model = $null; $effort = $null
    if ($eligibility) { $refusals.Add($eligibility) }
    else {
        $tier = Get-CodexTier $cfg $main $b.Role
        if ($b.ModelOverride) {
            $allowed = $false
            if ($tier -and $tier.model -eq $b.ModelOverride -and $tier.effort -eq $b.EffortOverride) { $allowed = $true }
            foreach ($e in @($cfg.chains[$chainName])) {
                if ($e.vendor -eq 'codex' -and $e.model -eq $b.ModelOverride -and $e.effort -eq $b.EffortOverride) {
                    if ($e.downgrade -and -not $b.Downgrade) { $refusals.Add("Vendor: codex $($b.ModelOverride)/$($b.EffortOverride) is a downgrade entry: the brief needs Downgrade-approved: D-### (routing.md Stop rule)") }
                    $allowed = $true
                }
            }
            if (-not $allowed) { $refusals.Add("Vendor: codex $($b.ModelOverride)/$($b.EffortOverride) is neither the role's tier nor a $chainName chain entry") }
            $model = $b.ModelOverride; $effort = $b.EffortOverride
        }
        elseif ($tier) { $model = $tier.model; $effort = $tier.effort }
        else { $refusals.Add("no codex tier for $($b.Role): add tier to its vendors.json role or model: to its agent file") }
    }
    foreach ($x in @($model, $effort)) { if ($x -and $x -cnotmatch '^[A-Za-z0-9._-]+$') { $refusals.Add("model or effort '$x' holds characters codex does not take") } }
    if ($model) { $E.Model = "$model/$effort" }

    $wt = $b.Worktree
    $wtProblem = $null
    if (-not (Test-Path -LiteralPath $wt -PathType Container)) { $wtProblem = "Worktree: $wt is not a folder" }
    else {
        $r = Invoke-Git $wt @('rev-parse', '--path-format=absolute', '--git-common-dir', '--git-dir', '--show-toplevel')
        $l = @($r.Out -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($r.Code -ne 0 -or $l.Count -ne 3) { $wtProblem = "Worktree: $wt is not a git checkout" }
        elseif ((ConvertTo-NormPath $l[0]) -ieq (ConvertTo-NormPath $l[1])) { $wtProblem = "Worktree: $wt is a main checkout, not a linked worktree" }
        elseif ((ConvertTo-NormPath (Split-Path $l[0] -Parent)) -ine (ConvertTo-NormPath $main)) { $wtProblem = "Worktree: $wt is not a linked worktree of $main" }
        elseif ((ConvertTo-NormPath $l[2]) -ine (ConvertTo-NormPath $wt)) { $wtProblem = "Worktree: $wt is not the top of its worktree ($($l[2]))" }
    }
    $baseSha = $null
    if ($wtProblem) { $refusals.Add($wtProblem) }
    else {
        $baseSha = Resolve-Commit $main $b.Base
        $head = Resolve-Commit $wt 'HEAD'
        if (-not $baseSha) { $refusals.Add("Base: $($b.Base) is not a commit in $main") }
        elseif ($head -ne $baseSha) { $refusals.Add("worktree HEAD $head is not Base $baseSha") }
        $dirty = @((Get-WtStatus $wt).Keys | Sort-Object)
        if ($dirty.Count -and $b.Attempt -eq 1 -and -not $b.PartialState) {
            $refusals.Add("worktree is dirty on attempt 1 without 'Partial state from': $(Format-Items @($dirty | Select-Object -First 5) ', ')")
        }
    }
    $mainDeny = [Collections.Generic.List[string]]::new()
    foreach ($place in @(@{ Root = $wt; Label = 'worktree'; Skip = [bool]$wtProblem }, @{ Root = $main; Label = 'main checkout'; Skip = $false })) {
        if ($place.Skip) { continue }
        $entries = Get-IgnoredEntries $place.Root
        if ($null -eq $entries) { $refusals.Add("the ignored-file scan of the $($place.Label) failed"); continue }
        # --directory collapses a wholly ignored folder: open every one that is not an Editor cache, so a keystore in
        # an ignored keys/ folder is still seen.
        $expanded = [Collections.Generic.List[string]]::new()
        foreach ($p in $entries) {
            if (-not $p.EndsWith('/') -or $p -match $script:EditorCacheRegex) { $expanded.Add($p); continue }
            $inner = Get-IgnoredEntries $place.Root -Files -Pathspec @($p)
            if ($null -eq $inner) { $refusals.Add("the ignored-file scan of $p in the $($place.Label) failed"); continue }
            foreach ($q in $inner) { $expanded.Add($q) }
        }
        $entries = $expanded
        foreach ($p in $entries) {
            $hit = ($p -match $script:SecretPathRegex) -or ($p -match $script:EditorCacheRegex)
            if (-not $hit) { continue }
            # D-020: in the main checkout they are read-denied for the run; in the worktree (never tracked there) refused.
            if ($place.Label -eq 'main checkout') { $mainDeny.Add($p); continue }
            if ($p -match $script:SecretPathRegex) { $refusals.Add("ignored secret-path file in the $($place.Label): $p") }
            else { $refusals.Add("ignored Editor cache in the $($place.Label): $p") }
        }
    }
    $source = Get-RoleSource $main $b.Role $roleCfg
    if (-not $source -and -not $eligibility) { $refusals.Add("no role body for $($b.Role): .claude/agents/$($b.Role).md or a vendors.json body file") }
    if ($refusals.Count) {
        $E.Summary = "codex not started: $($refusals.Count) pre-start refusal(s)"
        foreach ($x in $refusals) { $E.Refused.Add($x) }
        $E.Attempts = & $notCounted 'pre-start refusal'
        if ($eligibility) {
            $E.NextVendor = if ((Get-EffectiveState $doc 'claude') -ne 'stop') { 'claude' } else { 'none' }
            $E.Next = 'route the step to claude (routing.md Dispatch)'
        }
        else { $E.Next = 'fix the brief, the worktree or the ignored files, then dispatch again' }
        Write-Final $E 0 $runDir
    }

    # Row 2: the prompt is the egress point: scan it whole.
    $prompt = New-Prompt $b.Role $source $wt $briefText
    $hits = @(Find-Secrets $prompt)
    if ($hits.Count) {
        $E.Summary = 'codex not started: the prompt holds a secret'
        foreach ($h in $hits) { $E.Refused.Add("secret in brief: $h") }
        $E.Attempts = & $notCounted 'secret in brief'
        $E.Next = 'remove the secret from the brief (cite a secret-store id), then dispatch again'
        Write-Final $E 0 $runDir
    }

    $testExe = $null
    if ($b.TestArgv) {
        $name = $b.TestArgv[0]
        $baseName = if ($name -match '(?i)\.exe$') { $name.Substring(0, $name.Length - 4) } else { $name }
        if ($name -match '[\\/]' -or @($cfg.test_exes) -notcontains $baseName) {
            $E.Summary = 'codex not started: Test-command exe is not allowed'
            $E.Refused.Add("Test-command exe '$name' is not in vendors.json test_exes ($(@($cfg.test_exes) -join ', '))")
            $E.Attempts = & $notCounted 'Test-command'
            $E.Next = 'fix the Test-command, then dispatch again'
            Write-Final $E 0 $runDir
        }
        $cmd = Get-Command $baseName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) {
            $E.Summary = 'codex not started: Test-command exe not found'
            $E.Refused.Add("Test-command exe '$baseName' is not on PATH on this host")
            $E.Attempts = & $notCounted 'Test-command'
            $E.Next = 'install the test runner or drop the Test-command, then dispatch again'
            Write-Final $E 0 $runDir
        }
        $testExe = $cmd.Source
    }

    # Hook trust (D-015): only after vendor-sync -Check confirms the generated hooks are unmodified.
    $vsync = Join-Path $main '.claude/tools/vendor-sync.ps1'
    $vsOk = $false; $vsWhy = "$vsync is missing"
    if (Test-Path -LiteralPath $vsync -PathType Leaf) {
        $r = Invoke-Proc -Exe $script:Pwsh -Argv @('-NoProfile', '-NonInteractive', '-File', $vsync, '-Root', $main, '-Check') -Cwd $main -TimeoutSec 180
        if ($r.Code -eq 0) { $vsOk = $true }
        else {
            $first = @(($r.Out + "`n" + $r.Err) -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 1)
            $vsWhy = "vendor-sync.ps1 -Check exited $(if ($r.TimedOut) { 'by timeout' } else { $r.Code })$(if ($first) { ": $($first[0])" })"
        }
    }
    if (-not $vsOk) {
        $E.Summary = 'codex not started: the generated Codex hooks are not confirmed (D-015)'
        $E.Refused.Add("hook trust: $vsWhy")
        $E.Attempts = & $notCounted 'hook trust'
        $E.Next = 'main session runs vendor-sync.ps1, then dispatches again'
        Write-Final $E 0 $runDir
    }

    # AC34: a pre-start start, auth or sandbox failure marks codex unavailable (now + cooldown_minutes), so -Route and
    # the next dispatch skip it until then; Next-vendor comes from the document as re-read after the write.
    $markUnavailable = {
        param([string]$Class)
        $reset = [DateTimeOffset]::Now.AddMinutes([double]$codex.cooldown_minutes)
        try { [void](Update-VendorStatus $statusPath 'codex' @{ state = 'unavailable'; reset_at = (Format-Time $reset); class = $Class; source = "run:$runId" }) }
        catch { $E.Limitations.Add("vendor-status.json not written: $($_.Exception.Message)") }
        $d = Read-StatusDoc $statusPath
        if (-not $d) { $d = $doc }
        $E.NextVendor = Get-NextVendor $cfg $chainName $d
    }
    $exe = Resolve-VendorExe $codex
    $loginEnv = Get-ChildEnv $null
    $login = $null
    if (-not $exe.Problem) {
        $largs = @($codex.login_check | Select-Object -Skip 1)
        if (-not $largs.Count) { $largs = @('login', 'status') }
        $login = Invoke-Proc -Exe $exe.Path -Argv $largs -Cwd $main -EnvMap $loginEnv -TimeoutSec 60
        if ($login.StartError) { $exe.Problem = "codex did not start: $($login.StartError)" }
    }
    if ($exe.Problem) {
        & $markUnavailable 'start'
        $E.Summary = 'vendor unavailable: start'
        $E.Refused.Add($exe.Problem)
        $E.Attempts = & $notCounted 'vendor unavailable: start'
        $E.NeedsMainGd = 'install codex'
        $E.Next = 'Next-vendor in the same worktree (routing.md Stop rule)'
        Write-Final $E 0 $runDir
    }
    if ($login.TimedOut -or $login.Code -ne 0) {
        & $markUnavailable 'auth'
        $E.Summary = 'vendor unavailable: auth'
        $E.Verified.Add("codex login status: $(if ($login.TimedOut) { 'timed out' } else { "exit $($login.Code)" })")
        $E.Attempts = & $notCounted 'vendor unavailable: auth'
        $E.NeedsMainGd = 'run codex login'
        $E.Next = 'tell the main GD; Next-vendor in the same worktree meanwhile (routing.md Stop rule)'
        Write-Final $E 0 $runDir
    }

    # Read deny (D-016, D-017, D-020): home paths plus main-checkout caches and secret files, on every workspace-write run.
    $sandboxMode = if ($roleCfg.sandbox) { [string]$roleCfg.sandbox } else { 'workspace-write' }
    if ($sandboxMode -notin 'workspace-write', 'read-only') { Stop-Internal "vendors.json role $($b.Role) sandbox '$sandboxMode' is neither workspace-write nor read-only" $runDir }
    $deny = Get-ReadDeny $codex $main $wt @($mainDeny)
    if ($deny.Problem) {
        $E.Summary = 'codex not started: the read deny cannot be built'
        $E.Refused.Add($deny.Problem)
        $E.Attempts = & $notCounted 'read deny'
        $E.Next = 'fix vendors.codex.read_deny or the main-checkout files it names, then dispatch again'
        Write-Final $E 0 $runDir
    }
    if ($sandboxMode -eq 'read-only') {
        # --sandbox read-only reads outside the worktree (P4) and takes no deny profile: refuse rather than expose.
        if (@($deny.Paths).Count) {
            $E.Summary = 'codex not started: a read-only run cannot carry the read deny'
            $E.Refused.Add("read-only sandbox reads outside the worktree (P4) and takes no deny profile; $(@($deny.Paths).Count) deny path(s) apply: $(Format-Items @($deny.Paths | Select-Object -First 6) ', ')")
            $E.Attempts = & $notCounted 'read deny'
            $E.NextVendor = if ((Get-EffectiveState $doc 'claude') -ne 'stop') { 'claude' } else { 'none' }
            $E.Next = 'route the step to claude (routing.md Dispatch)'
            Write-Final $E 0 $runDir
        }
        $deny = $null
    }
    $backendArgs = @()
    $canaryNote = $null
    if ($deny) {
        $backendArgs = Get-BackendArgs $codex
        if ($IsWindows -and -not $backendArgs) {
            $E.Summary = 'codex not started: no MXC sandbox backend in exec_args (D-022)'
            $E.Refused.Add('vendors.codex.exec_args must hold -c windows.sandbox="mxc": the deny needs the MXC backend; no other backend is used')
            $E.Attempts = & $notCounted 'read deny'
            $E.Next = 'fix vendors.codex.exec_args, then dispatch again'
            Write-Final $E 0 $runDir
        }
        if (-not $backendArgs) { $backendArgs = @() }
        $bad = Test-DenyCanary $exe.Path $codex $backendArgs $main $wt @($mainDeny) $runDir $loginEnv
        if ($bad) {
            & $markUnavailable 'sandbox'
            $E.Summary = 'vendor unavailable: sandbox'
            $E.Refused.Add("read-deny canary: $($bad.Why)")
            $E.Attempts = & $notCounted 'vendor unavailable: sandbox'
            $E.NeedsMainGd = if ($bad.Mxc) { $script:MxcNeeds } else { 'the Codex read deny did not block the canary read (D-022): no Codex worker runs until it does' }
            $E.Next = 'tell the main GD; Next-vendor in the same worktree meanwhile (routing.md Stop rule)'
            Write-Final $E 0 $runDir
        }
        $canaryNote = "pass ($(if ($IsWindows) { 'mxc, ' })control read ok, deny read refused, $(@($deny.Paths).Count) deny path(s))"
    }

    # max_parallel: fail fast now; the definitive count runs under the dispatch lock just before the start.
    $maxParallel = if ($codex.max_parallel) { [int]$codex.max_parallel } else { 0 }
    $busy = {
        param($Live)
        $E.Summary = "vendor busy: $(@($Live).Count) codex run(s) live (max_parallel $maxParallel)"
        $E.Limitations.Add("live runs: $(@($Live) -join ', ')")
        $E.Attempts = & $notCounted 'vendor busy'
        $E.Next = 'dispatch again when a live run ends (-Attach <runId>), or route to claude'
    }
    if ($maxParallel -gt 0) {
        $live = Get-LiveRuns $main
        if ($live.Count -ge $maxParallel) { & $busy $live; Write-Final $E 0 $runDir }
    }

    $tmpDir = Join-Path $wt '.tmp-codex'
    New-Item -ItemType Directory -Force $tmpDir | Out-Null
    $restore = $null
    if ($testExe -and [IO.Path]::GetFileNameWithoutExtension($testExe) -ieq 'dotnet') {
        $rargs = @('restore')
        if ($b.TestArgv.Count -ge 3 -and $b.TestArgv[1] -in 'test', 'build' -and -not $b.TestArgv[2].StartsWith('-')) { $rargs += $b.TestArgv[2] }
        $rr = Invoke-Proc -Exe $testExe -Argv $rargs -Cwd $wt -EnvMap (Get-ChildEnv $tmpDir) -TimeoutSec 600
        $rlog = Join-Path $runDir 'restore.log'
        [IO.File]::WriteAllText($rlog, $rr.Out + "`n# stderr`n" + $rr.Err, $script:Utf8)
        $restore = @{ code = $rr.Code; log = $rlog }
    }
    $sandboxAvailable = $false
    if ($testExe) {
        $sh = Invoke-Proc -Exe $exe.Path -Argv @('sandbox', '--help') -Cwd $main -EnvMap $loginEnv -TimeoutSec 30
        $sandboxAvailable = ($sh.Code -eq 0)
    }
    $before = Get-WtStatus $wt
    $beforeIgnored = Get-IgnoredEntries $wt -Files -Pathspec @($cfg.always_refused)
    if ($null -eq $beforeIgnored) { Stop-Internal "the ignored-file scan of $wt failed" $runDir }


    # argv: `codex exec ... --cd <wt> ... -` or `codex exec resume <id> ... -` (resume takes no --cd and no --sandbox;
    # the process runs in the worktree either way). The prompt goes on stdin.
    $schemaPath = [IO.Path]::GetFullPath((Join-Path $main '.claude/vendors/envelope.schema.json'))
    if (-not (Test-Path -LiteralPath $schemaPath -PathType Leaf)) { Stop-Internal "no envelope schema at $schemaPath" $runDir }
    $mainLower = $main.ToLowerInvariant()
    if ($mainLower.Contains("'")) { Stop-Internal "the main checkout path holds a quote, which the inline trust table cannot carry: $main" $runDir }
    $newArgv = {
        param([string]$ResumeId)
        $l = [Collections.Generic.List[string]]::new()
        $l.Add('exec')
        if ($ResumeId) { $l.Add('resume'); $l.Add($ResumeId) }
        $l.Add('--json')
        if (-not $ResumeId) { $l.Add('--cd'); $l.Add($wt) }
        foreach ($a in @('-m', $model, '-c', "model_reasoning_effort=$effort", '--output-schema', $schemaPath, '-o', (Join-Path $runDir 'result.json'))) { $l.Add($a) }
        foreach ($a in @($codex.exec_args)) { $l.Add([string]$a) }
        if ($deny) { foreach ($a in $deny.ExecArgs) { $l.Add($a) } }
        else { $l.Add('-c'); $l.Add("sandbox_mode=`"$sandboxMode`"") }
        foreach ($a in @($codex.hook_trust.args)) { $l.Add(([string]$a).Replace('<main-lower>', $mainLower)) }
        $l.Add('-')
        return , $l
    }
    $fallbackArgv = $null; $fallbackPrompt = $null; $runPrompt = $prompt; $resumeSkipped = $null
    $resumeId = $b.Resume
    $earlier = $null; $ctxText = $null
    if ($b.Resume) {
        # AC36, D-023: a resumed session keeps its original write root, so resume only in the session's own worktree.
        $earlier = Get-PreviousEnvelope $main $b.Folder $b.Resume
        $ctxText = if ($earlier) { $earlier.Text } else { '(the earlier envelope was not found in the run folders; rely on the brief)' }
        if (@(Find-Secrets $ctxText).Count) { $ctxText = '(the earlier envelope is withheld: it held a secret)' }
        $cmp = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        $wtFull = ([IO.Path]::GetFullPath($wt)).TrimEnd('\', '/')
        if (-not $earlier -or -not $earlier.Wt) {
            $resumeSkipped = 'worktree changed: the session''s worktree is unknown; a resumed Codex session keeps its original write root'
        }
        elseif (-not [string]::Equals($earlier.Wt, $wtFull, $cmp)) {
            $resumeSkipped = 'worktree changed: a resumed Codex session keeps its original write root'
        }
        if ($resumeSkipped) {
            $resumeId = $null
            $runPrompt = $prompt + "`n## Earlier run (session $($b.Resume), not resumed: a new worktree)`nIts work is already in this worktree's Base commit; build on it. Its envelope said:`n" + $ctxText + "`n"
        }
    }
    $argv = & $newArgv $resumeId
    if ($resumeId) {
        # Every option must be one `codex exec resume` (0.172) accepts; anything else fails closed before start.
        $resumeFlags = @('--json', '-m', '-c', '--output-schema', '-o', '--ignore-user-config', '--disable', '--enable',
            '--dangerously-bypass-hook-trust', '--ephemeral', '--skip-git-repo-check', '--ignore-rules')
        $badFlags = @(for ($i = 3; $i -lt $argv.Count - 1; $i++) {
                $x = [string]$argv[$i]
                if ($x.StartsWith('-') -and $resumeFlags -cnotcontains $x) { $x }
                if ($x -in '-m', '-c', '--output-schema', '-o', '--disable', '--enable') { $i++ }
            })
        if ($badFlags.Count) {
            $E.Summary = 'codex not started: a flag codex exec resume does not take'
            foreach ($x in $badFlags) { $E.Refused.Add("resume argv: $x is not accepted by codex exec resume (vendors.json exec_args, read_deny or hook_trust args)") }
            $E.Attempts = & $notCounted 'resume argv'
            $E.Next = 'fix vendors.json, then dispatch again'
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
            Write-Final $E 0 $runDir
        }
        $fallbackArgv = & $newArgv $null
        $fallbackPrompt = $prompt + "`n## Earlier run (session $($b.Resume) could not be resumed)`nBuild on what it left in this worktree; its envelope said:`n" + $ctxText + "`n"
    }

    $total = [double]$codex.total_timeout_min
    if ($total -le 0) { $total = 60 }
    $ctx = [ordered]@{
        version = 1; runId = $runId; main = $main; wt = $wt; runDir = $runDir; base = $baseSha; role = $b.Role
        folder = $b.Folder; attempt = $b.Attempt; budget = $b.Budget; step = $b.Step; chain = $chainName
        scope = @($b.Scope); testArgv = $(if ($b.TestArgv) { @($b.TestArgv) } else { $null }); testExe = $testExe
        model = $model; effort = $effort; sandbox = $sandboxMode; exe = $exe.Path; argv = @($argv); prompt = $runPrompt
        fallbackArgv = $(if ($fallbackArgv) { , @($fallbackArgv) } else { $null }); fallbackPrompt = $fallbackPrompt; resumeSkipped = $resumeSkipped
        tmpDir = $tmpDir; totalTimeoutSec = [Math]::Round($total * 60, 1); before = $before; beforeIgnored = @($beforeIgnored)
        denyProfile = $(if ($deny) { $deny.Profile } else { $null }); denyPaths = @(if ($deny) { $deny.Paths })
        denySandboxArgs = @(if ($deny) { $deny.SandboxArgs }); backendArgs = @($backendArgs); canary = $canaryNote
        sandboxAvailable = $sandboxAvailable; restore = $restore; resume = $b.Resume
        partialState = $b.PartialState; startedAt = (Format-Time ([DateTimeOffset]::Now))
    }
    Write-JsonFile (Join-Path $runDir 'context.json') $ctx
    $runs = Join-Path $main '.workflow/runs'
    New-Item -ItemType Directory -Force $runs | Out-Null
    $dlock = Enter-FileLock (Join-Path $runs '.dispatch.lock') 20
    try {
        if ($maxParallel -gt 0) {
            $live = Get-LiveRuns $main
            if ($live.Count -ge $maxParallel) {
                Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
                & $busy $live
                Exit-FileLock $dlock
                Write-Final $E 0 $runDir
            }
        }
        [IO.File]::WriteAllText((Join-Path $runs $runId), $runDir + "`n", $script:Utf8)
        Start-Runner $runDir
    }
    finally { Exit-FileLock $dlock }
    Complete-Run $main $runDir $runId $WaitSec
}

function Invoke-AttachMode([int]$WaitSec) {
    if ($Attach -notmatch $script:RunIdPattern) { Stop-Usage "-Attach '$Attach' is not a run id (yyyyMMddTHHmmss-xxxxxx)" }
    $main = Resolve-MainCheckout
    if (-not $main) { Stop-Usage 'run -Attach from inside the main checkout or one of its worktrees' }
    $ptr = Join-Path $main ".workflow/runs/$Attach"
    if (-not (Test-Path -LiteralPath $ptr -PathType Leaf)) { Stop-Usage "no run $Attach in $main/.workflow/runs" }
    $runDir = ([IO.File]::ReadAllText($ptr, $script:Utf8)).Trim()
    $evRoot = (ConvertTo-NormPath (Join-Path $main '.workflow/evidence')) + '/'
    if (-not (Test-Path -LiteralPath (Join-Path $runDir 'context.json') -PathType Leaf) -or -not ((ConvertTo-NormPath $runDir) + '/').StartsWith($evRoot, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Usage "run $Attach points outside $evRoot or to a folder with no context.json"
    }
    Complete-Run $main $runDir $Attach $WaitSec
}

function Invoke-SetStatusMode {
    $m = [regex]::Match($SetStatus, '^(?<v>[a-z]+)=(?<s>[a-z]+)$')
    if (-not $m.Success) { Stop-Usage "-SetStatus '$SetStatus' is not <vendor>=<state>" }
    $v = $m.Groups['v'].Value; $s = $m.Groups['s'].Value
    $allowed = @{ claude = @('ok', 'saver', 'stop'); codex = @('ok', 'off') }
    if (-not $allowed.Contains($v) -or $allowed[$v] -notcontains $s) {
        Stop-Usage "-SetStatus ${v}=${s}: allowed are claude ok|saver|stop and codex ok|off"
    }
    $resetText = $null
    if ($ResetAt) {
        if ($v -eq 'codex' -and $s -eq 'off') { Stop-Usage '-SetStatus codex=off takes no -ResetAt: off lasts until codex=ok' }
        $t = ConvertTo-Time $ResetAt
        if (-not $t) { Stop-Usage "-ResetAt '$ResetAt' is not an ISO 8601 time" }
        $resetText = Format-Time $t
    }
    $main = Resolve-MainCheckout
    if (-not $main) { Stop-Usage 'run -SetStatus from inside the main checkout or one of its worktrees' }
    if ($v -eq 'claude') { Assert-ClaudeManual $main }
    try { $entry = Update-VendorStatus (Get-StatusPath $main) $v @{ state = $s; reset_at = $resetText; class = $null; source = 'manual' } -Manual }
    catch { Stop-Internal $_.Exception.Message }
    $line = "${v}: $($entry.state)"
    if ($entry.reset_at) { $line += " until $($entry.reset_at)" }
    [Console]::Out.WriteLine($line)
    exit 0
}

function Invoke-StatusMode {
    $main = Resolve-MainCheckout
    if (-not $main) { Stop-Usage 'run -Status from inside the main checkout or one of its worktrees' }
    $cfg = Get-VendorsOrStop $main
    $path = Get-StatusPath $main
    $doc = Read-StatusDoc $path
    if (-not $doc) { Stop-Internal "$path is not a vendor status document; -SetStatus rewrites it" }
    if ($Json) {
        $vendors = [ordered]@{}
        foreach ($n in $cfg.vendors.Keys) {
            $e = Get-VendorEntry $doc $n
            $st = Get-EffectiveState $doc $n
            # As the text mode: an expired entry (effective ok) shows no reset_at or class; off shows no reset_at.
            $vendors[$n] = [ordered]@{
                state = $st
                reset_at = $(if ($st -in 'ok', 'off') { $null } else { $e.reset_at })
                class = $(if ($st -eq 'ok') { $null } else { $e.class })
                auto = $e.auto
                source = $e.source
            }
        }
        $result = [ordered]@{ version = 1; vendors = $vendors }
        [Console]::Out.WriteLine((ConvertTo-Json -InputObject $result -Depth 4 -Compress))
        exit 0
    }
    $names = [Collections.Generic.List[string]]::new()
    foreach ($n in @('claude', 'codex') + @($cfg.vendors.Keys | Sort-Object) + @($doc.vendors.Keys | Sort-Object)) { if (-not $names.Contains([string]$n)) { $names.Add([string]$n) } }
    foreach ($n in $names) {
        $st = Get-EffectiveState $doc $n
        $e = Get-VendorEntry $doc $n
        $line = "${n}: $st"
        if ($st -eq 'unavailable' -and $e.class) { $line += " ($($e.class))" }
        if ($st -ne 'ok' -and $st -ne 'off' -and $e -and $e.reset_at) { $line += " until $($e.reset_at)" }
        [Console]::Out.WriteLine($line)
    }
    exit 0
}

function Invoke-RouteMode {
    if ($Role -cnotmatch '^[a-z-]+$') { Stop-Usage "-Role '$Role' is not a role name" }
    if ($Step -notin 'serial', 'lanes', 'fix', 'framework') { Stop-Usage "-Step '$Step' is not serial, lanes, fix or framework" }
    if ($Size -notin 'S', 'M', 'L') { Stop-Usage "-Size '$Size' is not S, M or L" }
    if ($Risk -notin 'yes', 'no') { Stop-Usage "-Risk '$Risk' is not yes or no" }
    $main = Resolve-MainCheckout
    if (-not $main) { Stop-Usage 'run -Route from inside the main checkout or one of its worktrees' }
    $cfg = Get-VendorsOrStop $main
    $doc = Read-StatusDoc (Get-StatusPath $main)
    if (-not $doc) { Stop-Internal 'vendor-status.json is not a vendor status document; -SetStatus rewrites it' }
    [Console]::Out.WriteLine((Get-RouteLine $cfg $main $Role $Step.ToLowerInvariant() $Size.ToUpperInvariant() $Risk.ToLowerInvariant() $doc))
    exit 0
}

# =================================================================================================================
# Auto saver toggle (-SetAuto, D-011)
# =================================================================================================================

$script:AutoScriptRel = '.claude/hooks/statusline.ps1'
$script:AutoSettingsRel = '.claude/settings.local.json'
# The marker: a statusLine of exactly { type: command, command: "<...>/pwsh[.exe]" -NoProfile [-ExecutionPolicy Bypass] -File <script> }.
$script:AutoCommandRx = '^"[^"\r\n]+[/\\]pwsh(?:\.exe)?" -NoProfile(?: -ExecutionPolicy Bypass)? -File \.claude/hooks/statusline\.ps1$'

# While claude.auto is true the statusline owns the claude state: a manual claude state is refused.
function Assert-ClaudeManual([string]$Main) {
    $e = Get-VendorEntry (Read-StatusDoc (Get-StatusPath $Main)) 'claude'
    if ($e -is [Collections.IDictionary] -and $e.Contains('auto') -and $e.auto -is [bool] -and $e.auto) {
        Stop-Usage '-SetStatus claude=... is refused while the auto saver is on (claude.auto true); run -SetAuto off first'
    }
}

# pwsh as PATH resolves it (an install-independent alias survives updates), else this process's own exe.
function Get-AutoStatusLine {
    $exe = $script:Pwsh
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source -and [IO.Path]::IsPathRooted($cmd.Source)) { $exe = $cmd.Source }
    $exe = $exe -replace '\\', '/'
    if (-not $exe -or $exe -match '["\r\n]') { throw "this pwsh path cannot be written as a statusLine command: $exe" }
    # Windows: a process-scope Bypass, as vendor-hook.ps1 does, so a Restricted or AllSigned user policy cannot stop the line
    # (a Group Policy still wins).
    $policy = ''
    if ($IsWindows) { $policy = ' -ExecutionPolicy Bypass' }
    return [ordered]@{ type = 'command'; command = "`"$exe`" -NoProfile$policy -File $script:AutoScriptRel" }
}
function Test-AutoStatusLine($Value) {
    if (-not ($Value -is [Collections.IDictionary]) -or @($Value.Keys).Count -ne 2) { return $false }
    return ($Value['type'] -is [string] -and $Value['type'] -ceq 'command' -and $Value['command'] -is [string] -and
        $Value['command'] -cmatch $script:AutoCommandRx)
}

# A minimal scanner over a JSON object's top level, so an edit splices text and leaves every other byte as it was.
function Skip-JsonWs([string]$T, [int]$I) {
    while ($I -lt $T.Length -and ($T[$I] -eq ' ' -or $T[$I] -eq "`t" -or $T[$I] -eq "`r" -or $T[$I] -eq "`n")) { $I++ }
    return $I
}
function Skip-JsonString([string]$T, [int]$I) {
    for ($I++; $I -lt $T.Length; $I++) {
        if ($T[$I] -eq '\') { $I++; continue }
        if ($T[$I] -eq '"') { return $I + 1 }
    }
    throw 'an unterminated string'
}
function Skip-JsonValue([string]$T, [int]$I) {
    if ($I -ge $T.Length) { throw 'a missing value' }
    $c = $T[$I]
    if ($c -eq '"') { return (Skip-JsonString $T $I) }
    if ($c -eq '{' -or $c -eq '[') {
        $depth = 0
        while ($I -lt $T.Length) {
            $c = $T[$I]
            if ($c -eq '"') { $I = Skip-JsonString $T $I; continue }
            if ($c -eq '/') { throw 'a comment' }
            if ($c -eq '{' -or $c -eq '[') { $depth++ }
            elseif ($c -eq '}' -or $c -eq ']') { $depth--; if ($depth -eq 0) { return $I + 1 } }
            $I++
        }
        throw 'an unterminated object or array'
    }
    $m = [regex]::new('\G(?:true|false|null|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)').Match($T, $I)
    if (-not $m.Success) { throw "an unexpected character at offset $I" }
    return $I + $m.Length
}
# { Open; Members = List of { Name; KeyStart; ValueEnd } } of a text holding one JSON object.
function Get-JsonTopMembers([string]$T) {
    $members = [Collections.Generic.List[object]]::new()
    $i = Skip-JsonWs $T 0
    if ($i -ge $T.Length -or $T[$i] -ne '{') { throw 'no top-level object' }
    $open = $i
    $i = Skip-JsonWs $T ($i + 1)
    if ($i -lt $T.Length -and $T[$i] -eq '}') { $close = $i }
    else {
        while ($true) {
            if ($i -ge $T.Length -or $T[$i] -ne '"') { throw "a key expected at offset $i" }
            $ks = $i
            $ke = Skip-JsonString $T $i
            $name = [string](ConvertFrom-JsonText $T.Substring($ks, $ke - $ks))
            $i = Skip-JsonWs $T $ke
            if ($i -ge $T.Length -or $T[$i] -ne ':') { throw "':' expected at offset $i" }
            $i = Skip-JsonWs $T ($i + 1)
            $ve = Skip-JsonValue $T $i
            $members.Add([pscustomobject]@{ Name = $name; KeyStart = $ks; ValueEnd = $ve })
            $i = Skip-JsonWs $T $ve
            if ($i -lt $T.Length -and $T[$i] -eq ',') { $i = Skip-JsonWs $T ($i + 1); continue }
            if ($i -lt $T.Length -and $T[$i] -eq '}') { $close = $i; break }
            throw "',' or '}' expected at offset $i"
        }
    }
    if ((Skip-JsonWs $T ($close + 1)) -ne $T.Length) { throw 'text after the top-level object' }
    return [pscustomobject]@{ Open = $open; Members = $members }
}
# Inserted as the first member, reusing the text's own indent, so removing it gives back the same bytes.
function Add-JsonTopMember([string]$T, $Scan, [string]$Member) {
    $at = $Scan.Open + 1
    if ($Scan.Members.Count) {
        $ws = $T.Substring($at, $Scan.Members[0].KeyStart - $at)
        return $T.Substring(0, $at) + $ws + $Member + ',' + $T.Substring($at)
    }
    $nl = "`n"
    if ($T.Contains("`r`n")) { $nl = "`r`n" }
    return $T.Substring(0, $at) + $nl + '  ' + $Member + $T.Substring($at)
}
function Remove-JsonTopMember([string]$T, $Scan, [int]$Index) {
    $ms = $Scan.Members
    if ($Index -lt $ms.Count - 1) { $from = $ms[$Index].KeyStart; $to = $ms[$Index + 1].KeyStart }
    elseif ($Index -gt 0) { $from = $ms[$Index - 1].ValueEnd; $to = $ms[$Index].ValueEnd }
    else { $from = $Scan.Open + 1; $to = $ms[$Index].ValueEnd }
    return $T.Substring(0, $from) + $T.Substring($to)
}

function Write-SettingsText([string]$Path, [string]$Text, [bool]$Bom) {
    $tmp = "$Path.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp"
    [IO.File]::WriteAllText($tmp, $Text, [Text.UTF8Encoding]::new($Bom))
    Move-Replace $tmp $Path
}

# Sets claude.auto under the status lock (temp file then rename); every other field and vendor stays.
function Set-ClaudeAuto([string]$Path, [bool]$On) {
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    $lock = Enter-FileLock "$Path.lock" 2
    try {
        $doc = Read-StatusDoc $Path
        if (-not $doc) { throw "$Path is not a vendor status document; -SetStatus codex=ok rewrites it" }
        $entry = [ordered]@{ state = 'ok'; reset_at = $null; used_pct = $null; auto = $false; class = $null; source = 'manual'; updated_at = $null }
        $old = Get-VendorEntry $doc 'claude'
        if ($old -is [Collections.IDictionary]) { foreach ($k in @($old.Keys)) { $entry[[string]$k] = $old[$k] } }
        $entry.auto = $On
        $entry.updated_at = Format-Time ([DateTimeOffset]::Now)
        $vendors = [ordered]@{}
        foreach ($k in @($doc.vendors.Keys | Sort-Object)) { $vendors[[string]$k] = $doc.vendors[$k] }
        $vendors['claude'] = $entry
        Write-JsonFile $Path ([ordered]@{ version = 1; vendors = $vendors })
        return $entry
    }
    finally { Exit-FileLock $lock }
}

function Invoke-SetAutoMode {
    if ($SetAuto -cnotin 'on', 'off') { Stop-Usage "-SetAuto '$SetAuto' is not on or off" }
    $on = $SetAuto -ceq 'on'
    $main = Resolve-MainCheckout
    if (-not $main) { Stop-Usage 'run -SetAuto from inside the main checkout or one of its worktrees' }
    $rel = $script:AutoSettingsRel
    $claudeDir = Join-Path $main '.claude'
    $path = Join-Path $main $rel
    foreach ($p in $claudeDir, $path) {
        if ((Test-Path -LiteralPath $p) -and ((Get-Item -LiteralPath $p -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Stop-Usage "$p is a link; -SetAuto edits only a plain $rel (nothing written)"
        }
    }
    if ((Invoke-GitOrThrow $main @('ls-files', '--', $rel)).Trim()) { Stop-Usage "$rel is tracked in $main; -SetAuto edits only an untracked file (nothing written)" }
    if ($on -and -not (Test-Path -LiteralPath (Join-Path $main $script:AutoScriptRel) -PathType Leaf)) {
        Stop-Usage "$main/$($script:AutoScriptRel) is missing (nothing written)"
    }
    $member = '"statusLine": ' + ((Get-AutoStatusLine) | ConvertTo-Json -Compress)
    $origBytes = $null; $bom = $false; $origText = $null; $newText = $null; $note = $null
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $origBytes = [IO.File]::ReadAllBytes($path)
        $bom = $origBytes.Length -ge 3 -and $origBytes[0] -eq 0xEF -and $origBytes[1] -eq 0xBB -and $origBytes[2] -eq 0xBF
        $skip = 0; if ($bom) { $skip = 3 }
        try {
            $origText = [Text.UTF8Encoding]::new($false, $true).GetString($origBytes, $skip, $origBytes.Length - $skip)
            $parsed = ConvertFrom-JsonText $origText
            if (-not ($parsed -is [Collections.IDictionary])) { throw 'no top-level object' }
            $scan = Get-JsonTopMembers $origText
        }
        catch { Stop-Usage "$path is not a plain UTF-8 JSON object ($($_.Exception.Message)); edit it by hand (nothing written)" }
        $idx = @(for ($k = 0; $k -lt $scan.Members.Count; $k++) { if ($scan.Members[$k].Name -ceq 'statusLine') { $k } })
        if ($idx.Count -gt 1) { Stop-Usage "$path holds statusLine more than once; fix it by hand (nothing written)" }
        $ours = $idx.Count -eq 1 -and (Test-AutoStatusLine $parsed['statusLine'])
        if ($on) {
            if ($idx.Count -eq 1 -and -not $ours) {
                Stop-Usage "$path already has a statusLine key that -SetAuto did not write; refused, nothing written (remove that key by hand to use the auto saver)"
            }
            if (-not $ours) { $newText = Add-JsonTopMember $origText $scan $member }
        }
        elseif ($ours) { $newText = Remove-JsonTopMember $origText $scan $idx[0] }
        elseif ($idx.Count -eq 1) { $note = 'the statusLine key there is not this tool''s; left as is' }
    }
    elseif (Test-Path -LiteralPath $path) { Stop-Usage "$path is not a file (nothing written)" }
    elseif ($on) { $newText = "{`n  $member`n}`n" }

    if ($null -ne $newText) {
        # Every other top-level key must come out equal, and statusLine must be ours (on) or gone (off).
        try { $check = ConvertFrom-JsonText $newText } catch { Stop-Internal "the edited $rel would not parse: $($_.Exception.Message) (nothing written)" }
        $before = @{}
        if ($null -ne $origText) { $before = ConvertFrom-JsonText $origText }
        $bad = $false
        foreach ($k in @($before.Keys) + @($check.Keys)) {
            if ([string]$k -ceq 'statusLine') { continue }
            if (-not $before.Contains($k) -or -not $check.Contains($k) -or
                (ConvertTo-Json -InputObject $before[$k] -Depth 100 -Compress) -cne (ConvertTo-Json -InputObject $check[$k] -Depth 100 -Compress)) { $bad = $true }
        }
        if ($on -and -not (Test-AutoStatusLine $check['statusLine'])) { $bad = $true }
        if (-not $on -and $check.Contains('statusLine')) { $bad = $true }
        if ($bad) { Stop-Internal "the edit of $rel did not keep the other keys as they were (nothing written)" }
    }

    $statusPath = Get-StatusPath $main
    if ($on) {
        if ($null -ne $newText) { Write-SettingsText $path $newText $bom }
        try { $entry = Set-ClaudeAuto $statusPath $true }
        catch {
            $msg = $_.Exception.Message
            if ($null -ne $newText) {
                if ($null -ne $origBytes) { $t = "$path.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp"; [IO.File]::WriteAllBytes($t, $origBytes); Move-Replace $t $path }
                else { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
            }
            Stop-Internal "claude.auto not set, $rel restored: $msg"
        }
    }
    else {
        try { $entry = Set-ClaudeAuto $statusPath $false } catch { Stop-Internal "claude.auto not cleared, $rel untouched: $($_.Exception.Message)" }
        if ($null -ne $newText) { Write-SettingsText $path $newText $bom }
    }
    [Console]::Out.WriteLine("auto: $SetAuto")
    if ($on -and $null -ne $newText) { [Console]::Out.WriteLine("statusLine: written to $path -> $($script:AutoScriptRel)") }
    elseif ($on) { [Console]::Out.WriteLine("statusLine: already set in $path") }
    elseif ($null -ne $newText) { [Console]::Out.WriteLine("statusLine: removed from $path") }
    elseif ($note) { [Console]::Out.WriteLine("statusLine: $note") }
    else { [Console]::Out.WriteLine("statusLine: none in $path") }
    $line = "claude: $($entry.state)"
    if ($entry.reset_at) { $line += " until $($entry.reset_at)" }
    [Console]::Out.WriteLine($line)
    exit 0
}

# =================================================================================================================
# Entry
# =================================================================================================================

if ($Rest -and @($Rest).Count) { Stop-Usage "unknown argument(s): $(@($Rest) -join ' ')" }
$modes = @()
if ($PSBoundParameters.ContainsKey('BriefFile')) { $modes += 'BriefFile' }
if ($PSBoundParameters.ContainsKey('Attach')) { $modes += 'Attach' }
if ($PSBoundParameters.ContainsKey('SetStatus')) { $modes += 'SetStatus' }
if ($Status) { $modes += 'Status' }
if ($Route) { $modes += 'Route' }
if ($PSBoundParameters.ContainsKey('SetAuto')) { $modes += 'SetAuto' }
if ($PSBoundParameters.ContainsKey('RunWorker')) { $modes += 'RunWorker' }
if ($modes.Count -ne 1) { Stop-Usage "pick exactly one of -BriefFile, -Attach, -SetStatus, -Status, -Route, -SetAuto (got $($modes.Count))" }
$mode = $modes[0]
$allowedParams = @{
    BriefFile = 'BriefFile', 'MaxWaitSec'
    Attach    = 'Attach', 'MaxWaitSec'
    SetStatus = 'SetStatus', 'ResetAt'
    Status    = 'Status', 'Json'
    Route     = 'Route', 'Role', 'Step', 'Size', 'Risk'
    SetAuto   = @('SetAuto')
    RunWorker = @('RunWorker')
}
foreach ($k in $PSBoundParameters.Keys) {
    if ($k -eq 'Rest') { continue }
    if ($allowedParams[$mode] -notcontains $k) { Stop-Usage "-$k does not go with -$mode" }
}
$wait = 540
if ($PSBoundParameters.ContainsKey('MaxWaitSec')) {
    if ($MaxWaitSec -notmatch '^\d{1,5}$' -or [int]$MaxWaitSec -gt 86400) { Stop-Usage "-MaxWaitSec '$MaxWaitSec' is not 0..86400 seconds" }
    $wait = [int]$MaxWaitSec
}

if ($mode -eq 'RunWorker') {
    if (-not (Test-Path -LiteralPath (Join-Path $RunWorker 'context.json') -PathType Leaf)) { exit 64 }
    try { Invoke-Runner ([IO.Path]::GetFullPath($RunWorker)) } catch { }
    exit 0
}
if ($script:CommonError) { Stop-Internal "common.ps1: $($script:CommonError)" }

try {
    switch ($mode) {
        'BriefFile' { Invoke-BriefMode $wait }
        'Attach' { Invoke-AttachMode $wait }
        'SetStatus' { Invoke-SetStatusMode }
        'Status' { Invoke-StatusMode }
        'Route' { Invoke-RouteMode }
        'SetAuto' { Invoke-SetAutoMode }
    }
}
catch {
    Stop-Internal "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
}
