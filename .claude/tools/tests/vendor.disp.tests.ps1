# VS part: dispatch-external.ps1 (AC8c/f, AC12-AC17, AC21-AC23, AC29, AC30, AC34, AC36, AC37).
# Dot-sourced by vendor.tests.ps1: uses its Check, Observe, New-Repo, Join-Output, $tmp, $fakeKey, $shell, $layer, $testsDir.
# Every case runs in throwaway repos and worktrees under $tmp with a fake codex (fixtures/fake-codex.ps1 behind a shim
# exe compiled here); never this checkout, never a real codex, never the real home folder.

$dispTool = Join-Path $layer 'tools/dispatch-external.ps1'
$dispLane = Join-Path $layer 'tools/lane-worktree.ps1'
$dispFake = Join-Path $testsDir 'fixtures/fake-codex.ps1'
$dispShimSrc = Join-Path $testsDir 'fixtures/fake-codex-shim.cs'
$dispUtf8 = [Text.UTF8Encoding]::new($false)
$dispEm = [string][char]0x2014

if (-not $IsWindows) { Observe 'VS-DISP' 'skipped: the fake codex shim is compiled with Windows PowerShell'; return }

# ---- shim: a real exe, so the dispatcher starts the fake exactly as it starts codex ------------------------------
$dispShimDir = Join-Path $tmp 'disp-shim'
New-Item -ItemType Directory -Force $dispShimDir | Out-Null
$dispShim = Join-Path $dispShimDir 'codex.exe'
$env:DISP_SHIM_SRC = $dispShimSrc
$env:DISP_SHIM_OUT = $dispShim
& powershell.exe -NoProfile -NonInteractive -Command 'Add-Type -Path $env:DISP_SHIM_SRC -OutputAssembly $env:DISP_SHIM_OUT -OutputType ConsoleApplication' 2>&1 | Out-Null
Remove-Item Env:DISP_SHIM_SRC, Env:DISP_SHIM_OUT -ErrorAction SilentlyContinue
Check 'VS-DISP fake codex shim builds' (Test-Path -LiteralPath $dispShim) $true
if (-not (Test-Path -LiteralPath $dispShim)) { return }
# Store pwsh (7.7.1+): an unpackaged exe started under the fake USERPROFILE gets "Access is denied" on the package
# path, but the App Execution Alias still starts it.
$dispShell = $shell
$dispAlias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe'
if ($shell -match '\\WindowsApps\\Microsoft\.PowerShell_' -and (Test-Path -LiteralPath $dispAlias)) { $dispShell = $dispAlias }
[IO.File]::WriteAllLines("$dispShim.target", @($dispShell, $dispFake))

$dispHome = Join-Path $tmp 'disp-home'
New-Item -ItemType Directory -Force $dispHome | Out-Null

# A fake dotnet.exe (the same shim, same fake script) first on PATH for the C# re-run cases; never a real dotnet.
$dispDotnetDir = Join-Path $tmp 'disp-dotnet'
New-Item -ItemType Directory -Force $dispDotnetDir | Out-Null
Copy-Item -LiteralPath $dispShim -Destination (Join-Path $dispDotnetDir 'dotnet.exe')
[IO.File]::WriteAllLines((Join-Path $dispDotnetDir 'dotnet.exe.target'), @($dispShell, $dispFake))
$dispDotnetPath = $dispDotnetDir + [IO.Path]::PathSeparator + $env:PATH

function Write-DispFile([string]$Root, [string]$Rel, [string]$Text) {
    $full = Join-Path $Root $Rel
    $dir = Split-Path $full -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    [IO.File]::WriteAllText($full, $Text, $dispUtf8)
}
function Get-DispGit([string]$Root, [string[]]$GitArgs) { return (Join-Output (git -C $Root -c core.quotepath=off @GitArgs 2>$null)).Trim() }

function Write-DispAgent([string]$Main, [string]$Name, [string]$Model) {
    Write-DispFile $Main ".claude/agents/$Name.md" "---`nname: $Name`nmodel: $Model`nskills:`n  - agent-protocol`n  - csharp-standards`n---`n`n## Role`nROLE-BODY-MARKER $Name`n"
}

# A main checkout with agents, an exported skill and a committed source file; vendors.json (exe = the shim), the
# envelope schema and a vendor-sync stub sit untracked in it. $Patch edits the vendors.json hashtable.
function New-DispMain([string]$Name, [scriptblock]$Patch) {
    $main = New-Repo (Join-Path $tmp "disp-$Name")
    Write-DispFile $main '.gitignore' ".claude/worktrees/`n.tmp-codex/`n.workflow/briefs/`n.workflow/runs/`n.workflow/evidence/`n.workflow/vendor-status.json*`n.env`n*.keystore`nLibrary/`nTemp/`nLogs/`nUserSettings/`n"
    Write-DispFile $main 'src/Core.cs' "class Core { }`n"
    Write-DispFile $main 'README.md' "fixture`n"
    Write-DispAgent $main 'csharp-engineer' 'sonnet'
    Write-DispAgent $main 'backend-engineer' 'sonnet'
    Write-DispAgent $main 'netcode-engineer' 'opus'
    Write-DispAgent $main 'code-reviewer' 'opus'
    Write-DispAgent $main 'researcher' 'sonnet'
    Write-DispFile $main '.claude/vendors/roles/general-purpose.md' "# Role: framework implementer`nROLE-BODY-MARKER general-purpose`n`n## Skills`n- ``agent-protocol```n"
    Write-DispFile $main '.agents/skills/agent-protocol/SKILL.md' "---`nname: agent-protocol`ndescription: fixture`n---`n"
    git -C $main add -A 2>&1 | Out-Null
    git -C $main commit -q -m 'fixture' 2>&1 | Out-Null
    $cfg = Get-Content -Raw -LiteralPath (Join-Path $layer 'vendors/vendors.json') | ConvertFrom-Json -AsHashtable
    $cfg.vendors.codex.exe = $dispShim
    $cfg.test_exes = @($cfg.test_exes) + 'cmd'
    if ($Patch) { & $Patch $cfg }
    Write-DispFile $main '.claude/vendors/vendors.json' ($cfg | ConvertTo-Json -Depth 12)
    Copy-Item -LiteralPath (Join-Path $layer 'vendors/envelope.schema.json') -Destination (Join-Path $main '.claude/vendors/envelope.schema.json')
    Write-DispFile $main '.claude/tools/vendor-sync.ps1' "param([string]`$Root, [string]`$LayerRoot, [switch]`$Check, [switch]`$DryRun)`nif (`$env:FAKE_VSYNC_EXIT -and `$env:FAKE_VSYNC_EXIT -ne '0') { 'STALE AGENTS.md: hand-edited'; exit [int]`$env:FAKE_VSYNC_EXIT }`nexit 0`n"
    $full = [IO.Path]::GetFullPath((Get-DispGit $main @('rev-parse', '--show-toplevel')))
    return [pscustomobject]@{ Main = $main; Full = $full.TrimEnd('\', '/') }
}

# A lane worktree of $Fx at its HEAD; returns { Path; Sha }.
function New-DispWt($Fx, [string]$TaskName) {
    $out = Join-Output (& $shell -NoProfile -File $dispLane -New -Slug s -Task $TaskName -Attempt 1 -Base HEAD -Repo $Fx.Main 2>&1)
    return [pscustomobject]@{
        Path = [regex]::Match($out, '(?m)^Worktree: (.+?)\s*$').Groups[1].Value
        Sha  = [regex]::Match($out, '(?m)^Base: ([0-9a-f]+)\s*$').Groups[1].Value
    }
}

# A brief file under <main>/.workflow/briefs/; $Set overrides markers (a $null value drops the marker).
function New-DispBrief($Fx, $Wt, [hashtable]$Set, [string[]]$Extra) {
    $m = [ordered]@{
        'Feature' = '.workflow/features/s.md'; 'Vendor' = 'codex'; 'Role' = 'csharp-engineer'; 'Step' = 'serial'
        'Worktree' = $Wt.Path; 'Base' = $Wt.Sha; 'Attempt' = '1/4'; 'Size' = 'M'; 'Risk flag' = 'no'; 'Files-in-scope' = 'src/'
    }
    if ($Set) { foreach ($k in $Set.Keys) { if ($null -eq $Set[$k]) { $m.Remove($k) } else { $m[$k] = $Set[$k] } } }
    $lines = @('# Brief', 'Goal: change the core rule.') + @(foreach ($k in $m.Keys) { "${k}: $($m[$k])" }) + @($Extra | Where-Object { $_ })
    $p = Join-Path $Fx.Main ('.workflow/briefs/s/brief-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.md')
    Write-DispFile $Fx.Main ('.workflow/briefs/s/' + (Split-Path $p -Leaf)) (($lines -join "`n") + "`n")
    return $p
}

function New-DispJson($Value) {
    $p = Join-Path $tmp ('disp-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
    [IO.File]::WriteAllText($p, (ConvertTo-Json -InputObject $Value -Depth 8), $dispUtf8)
    return $p
}
function New-DispEnvelope([hashtable]$Set, [string[]]$Drop) {
    $e = [ordered]@{
        status = 'Done'; summary = 'fake worker change'; changed = @(); verified = @(); not_verified = @(); attempts = '1/4'
        assumptions = @(); limitations = @(); out_of_scope = @(); fixes = @(); needs_main_gd = 'none'; next = 'none'; infeasible = 'none'; extras = @()
    }
    if ($Set) { foreach ($k in $Set.Keys) { $e[$k] = $Set[$k] } }
    foreach ($k in @($Drop)) { if ($k) { $e.Remove($k) } }
    return New-DispJson $e
}

# Runs the dispatcher as a child in $Cwd with a temp home and only the given FAKE_* variables. Returns { Code; Text; Err }.
function Invoke-Disp([string]$Cwd, [string[]]$ToolArgs, [hashtable]$EnvSet, [int]$TimeoutSec = 300) {
    $psi = [Diagnostics.ProcessStartInfo]::new($shell)
    foreach ($a in @('-NoProfile', '-NonInteractive', '-File', $dispTool) + $ToolArgs) { $psi.ArgumentList.Add([string]$a) }
    $psi.WorkingDirectory = $Cwd
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $dispUtf8
    $psi.StandardErrorEncoding = $dispUtf8
    foreach ($k in @($psi.Environment.Keys)) { if ($k -like 'FAKE_*') { [void]$psi.Environment.Remove($k) } }
    $psi.Environment['USERPROFILE'] = $dispHome
    $psi.Environment['HOME'] = $dispHome
    if ($EnvSet) { foreach ($k in $EnvSet.Keys) { $psi.Environment[$k] = [string]$EnvSet[$k] } }
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill($true) } catch { } ; return [pscustomobject]@{ Code = -1; Text = 'TIMEOUT'; Err = '' } }
    $p.WaitForExit()
    return [pscustomobject]@{ Code = $p.ExitCode; Text = $o.Result; Err = $e.Result }
}

function Invoke-DispRun($Fx, $Wt, [hashtable]$Set, [string[]]$Extra, [hashtable]$EnvSet, [string]$Wait = '120') {
    $bp = New-DispBrief $Fx $Wt $Set $Extra
    return (Invoke-Disp $Fx.Main @('-BriefFile', $bp, '-MaxWaitSec', $Wait) $EnvSet)
}

function Get-DispField([string]$Text, [string]$Label) {
    $m = [regex]::Match($Text, '(?m)^' + [regex]::Escape($Label) + ': (.*?)\r?$')
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}
function Get-DispRecords([string]$Dir, [string]$Kind) {
    if (-not (Test-Path -LiteralPath $Dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $Dir -Filter "*-$Kind.argv.json" | Sort-Object Name | ForEach-Object {
            $stdin = $_.FullName -replace '\.argv\.json$', '.stdin.txt'
            [pscustomobject]@{
                Argv  = @(Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json)
                Stdin = $(if (Test-Path -LiteralPath $stdin) { [IO.File]::ReadAllText($stdin, $dispUtf8) } else { $null })
                Pid   = [int](Get-Content -Raw -LiteralPath ($_.FullName -replace '\.argv\.json$', '.pid'))
                Cwd   = [string](Get-Content -Raw -LiteralPath ($_.FullName -replace '\.argv\.json$', '.cwd') -ErrorAction SilentlyContinue)
            }
        })
}
function New-DispRec([string]$Name) { return (Join-Path $tmp "disp-rec-$Name") }
function Format-DispList($Items) { if (@($Items).Count) { return (@($Items) -join '; ') }; return 'none' }
# codex sandbox calls split into the D-022 canary pre-flight (reads canary.txt) and the rest (the test re-run).
function Get-DispCanary([string]$Dir) { return @(Get-DispRecords $Dir 'sandbox' | Where-Object { ($_.Argv -join ' ') -match 'canary\.txt' }) }
function Get-DispRerun([string]$Dir) { return @(Get-DispRecords $Dir 'sandbox' | Where-Object { ($_.Argv -join ' ') -notmatch 'canary\.txt' }) }
function Read-DispStatus($Fx) {
    $p = Join-Path $Fx.Main '.workflow/vendor-status.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return (Get-Content -Raw -LiteralPath $p | ConvertFrom-Json -AsHashtable -DateKind String)
}
function Test-DispSubsequence([object[]]$Hay, [object[]]$Needle) {
    for ($i = 0; $i -le $Hay.Count - $Needle.Count; $i++) {
        $ok = $true
        for ($j = 0; $j -lt $Needle.Count; $j++) { if ([string]$Hay[$i + $j] -cne [string]$Needle[$j]) { $ok = $false; break } }
        if ($ok) { return $true }
    }
    return $false
}
function Get-DispArgAfter([object[]]$Argv, [string]$Name) {
    $i = [Array]::IndexOf([object[]]$Argv, $Name)
    if ($i -ge 0 -and $i -lt $Argv.Count - 1) { return [string]$Argv[$i + 1] }
    return $null
}
function Get-DispRunDir([string]$Text) {
    $ev = Get-DispField $Text 'Envelope-file'
    if (-not $ev -or $ev -eq 'none') { return $null }
    return (Split-Path $ev -Parent)
}

# AC34 for a pre-start failure: codex stored unavailable (<class>, reset_at = now + 60 min), Next-vendor claude, and a
# following -Route skips codex. The status file is then removed, so later cases in $Fx start from codex ok.
function Test-DispUnavailableStored($Fx, $R, [string]$Class, [string]$Name) {
    $st = Read-DispStatus $Fx
    $resetT = [DateTimeOffset]::MinValue
    $resetMin = if ($st -and [DateTimeOffset]::TryParse([string]$st.vendors.codex.reset_at, [ref]$resetT)) { ($resetT - [DateTimeOffset]::Now).TotalMinutes } else { -1 }
    Check "$Name stored codex unavailable ($Class)" "$($st.vendors.codex.state)/$($st.vendors.codex.class)" "unavailable/$Class"
    Check "$Name stored reset_at = now + cooldown" ($resetMin -gt 55 -and $resetMin -le 61) $true
    Check "$Name Next-vendor: claude (from the re-read status)" (Get-DispField $R.Text 'Next-vendor') 'claude'
    $route = (Invoke-Disp $Fx.Main @('-Route', '-Role', 'csharp-engineer', '-Step', 'serial', '-Size', 'M', '-Risk', 'no') $null).Text.Trim()
    Check "$Name a following -Route skips codex" ($route -match "^Route: claude - core-impl chain, codex unavailable: $Class until ") $true
    Remove-Item -LiteralPath (Join-Path $Fx.Main '.workflow/vendor-status.json') -Force -ErrorAction SilentlyContinue
}

$realCfg = Get-Content -Raw -LiteralPath (Join-Path $layer 'vendors/vendors.json') | ConvertFrom-Json -AsHashtable
$fileJson = { param($Files) New-DispJson @($Files) }

# =================================================================================================================
$std = New-DispMain 'std' $null

# ---- VS-DISP-RENDER (AC12) + test re-run under codex sandbox ---------------------------------------------------
$wt = New-DispWt $std 'render'
$rec = New-DispRec 'render'
$thread = [guid]::NewGuid().ToString()
$envJson = New-DispEnvelope @{
    summary = 'Added X.'; changed = @(@{ path = 'src/Core.cs'; what = 'adds X' }); verified = @(@{ check = 'Suite'; result = 'pass - 3/3' })
    extras = @(@{ label = 'Repro'; text = 'BUG-0001 gone' })
}
$files = & $fileJson @(@{ path = 'src/Core.cs'; text = "class Core { int X; }`n" })
$r = Invoke-DispRun $std $wt @{ 'Test-command' = '["cmd","/c","exit 0"]' } $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_ENVELOPE = $envJson; FAKE_CODEX_FILES = $files; FAKE_CODEX_THREAD = $thread }
Check 'VS-DISP-RENDER exit 0' $r.Code 0
Check 'VS-DISP-RENDER Status: Done' (Get-DispField $r.Text 'Status') 'Done'
$labels = @(foreach ($l in ($r.Text.TrimEnd() -split "`n")) { if ($l.StartsWith('- ')) { '-' } else { ($l -split ':', 2)[0] } })
$expect = 'Status', 'Summary', 'Changed', '-', 'Verified', 'Attempts', 'Assumptions', 'Limitations', 'Out of scope', 'Fixes', 'Needs main GD', 'Next', 'Repro', 'Vendor', 'Model', 'Session', 'Events', 'Envelope-file', 'Next-vendor', 'Refused'
Check 'VS-DISP-RENDER every field in order, then Vendor..Refused' ($labels -join '|') ($expect -join '|')
Check 'VS-DISP-RENDER Changed line' ($r.Text -match '(?m)^- src/Core\.cs: adds X\r?$') $true
Check 'VS-DISP-RENDER Summary' (Get-DispField $r.Text 'Summary') 'Added X.'
Check 'VS-DISP-RENDER Repro extra' (Get-DispField $r.Text 'Repro') 'BUG-0001 gone'
Check 'VS-DISP-RENDER Vendor: codex' (Get-DispField $r.Text 'Vendor') 'codex'
Check 'VS-DISP-RENDER Model from the sonnet tier' (Get-DispField $r.Text 'Model') 'gpt-6.2-sol/medium'
Check 'VS-DISP-RENDER Session = thread.started id' (Get-DispField $r.Text 'Session') $thread
Check 'VS-DISP-RENDER Next-vendor none' (Get-DispField $r.Text 'Next-vendor') 'none'
Check 'VS-DISP-RENDER Refused none' (Get-DispField $r.Text 'Refused') 'none'
$runDir = Get-DispRunDir $r.Text
Check 'VS-DISP-RENDER Events file exists' (Test-Path -LiteralPath (Get-DispField $r.Text 'Events')) $true
Check 'VS-DISP-RENDER Envelope-file equals stdout' ([IO.File]::ReadAllText((Get-DispField $r.Text 'Envelope-file')).TrimEnd() -eq $r.Text.TrimEnd()) $true
Check 'VS-DISP-RENDER run folder under evidence/s/attempt-1/csharp-engineer-codex-<runId>' (($runDir -replace '\\', '/') -match '/\.workflow/evidence/s/attempt-1/csharp-engineer-codex-[0-9]{8}T[0-9]{6}-[0-9a-f]{6}$') $true
$runId = ((Split-Path $runDir -Leaf) -replace '^csharp-engineer-codex-', '')
$ptr = Join-Path $std.Main ".workflow/runs/$runId"
Check 'VS-DISP-RENDER .workflow/runs/<runId> points at the run folder' ((Test-Path -LiteralPath $ptr) -and ([IO.File]::ReadAllText($ptr).Trim() -eq $runDir)) $true
Check 'VS-DISP-RENDER test re-run passed' ($r.Text -match 'dispatcher test re-run \(sandbox\): pass') $true
Check 'VS-DISP-RENDER test.log says where: sandbox' ([IO.File]::ReadAllText((Join-Path $runDir 'test.log')) -match '(?m)^# where: sandbox\r?$') $true
$sb = @(Get-DispRerun $rec)
$sbOk = $sb.Count -eq 1 -and (Get-DispArgAfter $sb[0].Argv '-P') -eq 'fwworker' -and [IO.Path]::GetFullPath((Get-DispArgAfter $sb[0].Argv '-C')) -eq [IO.Path]::GetFullPath($wt.Path) -and
    ([string]$sb[0].Argv[[Array]::IndexOf([object[]]$sb[0].Argv, '--') + 1]) -match '(?i)^[a-z]:\\.*cmd\.exe$'
Check 'VS-DISP-RENDER re-run under codex sandbox -P fwworker -C <wt> -- <absolute exe>' $sbOk $true
Check 'VS-DISP-RENDER re-run on the MXC backend (D-022)' ($sb.Count -eq 1 -and (Test-DispSubsequence $sb[0].Argv @('-c', 'windows.sandbox="mxc"'))) $true
Check 'VS-DISP-RENDER .tmp-codex removed' (Test-Path -LiteralPath (Join-Path $wt.Path '.tmp-codex')) $false
Check 'VS-DISP-RENDER worktree change left in place (not applied)' ((Get-DispGit $std.Main @('status', '--porcelain', '--', 'src')) -eq '') $true

# ---- VS-DISP-INVALID-{field,enum,json} (AC12) ------------------------------------------------------------------
foreach ($case in @(
        @{ Name = 'field'; Env = @{ FAKE_CODEX_ENVELOPE = (New-DispEnvelope $null @('summary')) } },
        @{ Name = 'enum'; Env = @{ FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ status = 'Finished' }) } },
        @{ Name = 'json'; Env = @{ FAKE_CODEX_MODE = 'invalid-json' } })) {
    $wt = New-DispWt $std "inv-$($case.Name)"
    $r = Invoke-DispRun $std $wt $null $null $case.Env
    Check "VS-DISP-INVALID-$($case.Name) Status: Failed" (Get-DispField $r.Text 'Status') 'Failed'
    Check "VS-DISP-INVALID-$($case.Name) Summary" (Get-DispField $r.Text 'Summary') 'worker returned no valid envelope'
}

# ---- VS-DISP-MISMATCH, VS-DISP-TESTFAIL, VS-DISP-SCOPE (AC13) ---------------------------------------------------
$wt = New-DispWt $std 'mismatch'
$r = Invoke-DispRun $std $wt $null $null @{
    FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ changed = @(@{ path = 'src/Core.cs'; what = 'claimed' }) })
    FAKE_CODEX_FILES = (& $fileJson @(@{ path = 'src/B.cs'; text = "class B { }`n" }))
}
Check 'VS-DISP-MISMATCH Status: Partial' (Get-DispField $r.Text 'Status') 'Partial'
Check 'VS-DISP-MISMATCH names claimed-not-changed' ($r.Text -match 'claimed but not changed: src/Core\.cs') $true
Check 'VS-DISP-MISMATCH names changed-not-claimed' ($r.Text -match 'changed but not claimed: src/B\.cs') $true

$wt = New-DispWt $std 'testfail'
$r = Invoke-DispRun $std $wt @{ 'Test-command' = '["cmd","/c","exit 3"]' } $null @{
    FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ changed = @(@{ path = 'src/Core.cs'; what = 'x' }) })
    FAKE_CODEX_FILES = (& $fileJson @(@{ path = 'src/Core.cs'; text = "class Core { int Y; }`n" }))
}
Check 'VS-DISP-TESTFAIL Status: Partial' (Get-DispField $r.Text 'Status') 'Partial'
Check 'VS-DISP-TESTFAIL names exit 3' ($r.Text -match 'test re-run \(sandbox\): fail - exit 3') $true
Check 'VS-DISP-TESTFAIL a test that ran and failed is not re-run on the host' ($r.Text.Contains('test re-run place: host')) $false
$log = [regex]::Match($r.Text, 'fail - exit 3, log (\S+?test\.log)').Groups[1].Value
Check 'VS-DISP-TESTFAIL names an existing test.log' ([bool]$log -and (Test-Path -LiteralPath $log)) $true

$wt = New-DispWt $std 'scope'
$r = Invoke-DispRun $std $wt $null $null @{
    FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ changed = @(@{ path = 'docs/x.md'; what = 'doc' }) })
    FAKE_CODEX_FILES = (& $fileJson @(@{ path = 'docs/x.md'; text = "doc`n" }))
}
Check 'VS-DISP-SCOPE Status: Partial' (Get-DispField $r.Text 'Status') 'Partial'
Check 'VS-DISP-SCOPE names the path outside Files-in-scope' ($r.Text -match 'Files-in-scope: fail - outside: docs/x\.md') $true

# Files-in-scope entries split on , and ; only: a path with a space is one entry.
$wt = New-DispWt $std 'scope-space'
$r = Invoke-DispRun $std $wt @{ 'Files-in-scope' = '`Assets/My Game/Core.cs`; docs/' } $null @{
    FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ changed = @(@{ path = 'Assets/My Game/Core.cs'; what = 'x' }) })
    FAKE_CODEX_FILES = (& $fileJson @(@{ path = 'Assets/My Game/Core.cs'; text = "class C { }`n" }))
}
Check 'VS-DISP-SCOPE-SPACE a path with a space stays one entry: Done' "$(Get-DispField $r.Text 'Status')|$($r.Text -match 'dispatcher Files-in-scope: pass')" 'Done|True'

# ---- VS-DISP-RERUN-* (AC13, AC25, Security row 12): where the Test-command re-run runs, and a sandbox-only Partial --
# dotnet test goes to the host: its VSTest testhost needs loopback, which the network-off sandbox blocks.
$wt = New-DispWt $std 'rerun-dotnet'
$rec = New-DispRec 'rerun-dotnet'
$r = Invoke-DispRun $std $wt @{ 'Test-command' = '["dotnet","test"]' } $null @{ FAKE_CODEX_RECORD = $rec; PATH = $dispDotnetPath }
$runDir = Get-DispRunDir $r.Text
$tlog = if ($runDir) { Join-Path $runDir 'test.log' } else { '' }
Check 'VS-DISP-RERUN-HOST dotnet test: Done' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-RERUN-HOST Verified: dispatcher test re-run (host): pass' ($r.Text -match 'dispatcher test re-run \(host\): pass - exit 0') $true
Check 'VS-DISP-RERUN-HOST the place is named (testhost loopback)' ($r.Text -match 'test re-run place: host - the VSTest testhost needs loopback') $true
Check 'VS-DISP-RERUN-HOST no sandboxed re-run' (@(Get-DispRerun $rec).Count) 0
Check 'VS-DISP-RERUN-HOST the fake dotnet ran restore, then test' (@(Get-DispRecords $rec 'dotnet' | ForEach-Object { [string]$_.Argv[0] }) -join ',') 'restore,test'
Check 'VS-DISP-RERUN-HOST test.log says where: host' ([bool]$tlog -and (Test-Path -LiteralPath $tlog) -and ([IO.File]::ReadAllText($tlog) -match '(?m)^# where: host\r?$')) $true

# A Done whose sandboxed re-run cannot start the runner: re-run once on the host; that run is the verdict.
$wt = New-DispWt $std 'rerun-fallback'
$rec = New-DispRec 'rerun-fallback'
$r = Invoke-DispRun $std $wt @{ 'Test-command' = '["cmd","/c","exit 0"]' } $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_SANDBOX = 'testhost' }
$runDir = Get-DispRunDir $r.Text
Check 'VS-DISP-RERUN-FALLBACK Done' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-RERUN-FALLBACK the sandbox was tried once' (@(Get-DispRerun $rec).Count) 1
Check 'VS-DISP-RERUN-FALLBACK names the sandbox start failure' ($r.Text -match 'test re-run place: host - the sandbox run could not start the runner \(exit 1, log [^)]*test-sandbox\.log\)') $true
Check 'VS-DISP-RERUN-FALLBACK Verified: (host): pass' ($r.Text -match 'dispatcher test re-run \(host\): pass - exit 0') $true
Check 'VS-DISP-RERUN-FALLBACK test.log where: host, test-sandbox.log where: sandbox' "$([IO.File]::ReadAllText((Join-Path $runDir 'test.log')) -match '(?m)^# where: host\r?$')|$([IO.File]::ReadAllText((Join-Path $runDir 'test-sandbox.log')) -match '(?m)^# where: sandbox\r?$')" 'True|True'

# A Partial whose only open item is the sandbox-blocked Test-command: re-run on the host, pass -> Done.
$sbNote = 'Test-command blocked by the sandbox: the VSTest testhost could not connect (loopback socket denied)'
$partialEnv = {
    param([hashtable]$Set)
    $h = @{ status = 'Partial'; changed = @(@{ path = 'src/Core.cs'; what = 'adds Z' }); not_verified = @($sbNote) }
    foreach ($k in $Set.Keys) { $h[$k] = $Set[$k] }
    New-DispEnvelope $h
}
$coreFile = { & $fileJson @(@{ path = 'src/Core.cs'; text = "class Core { int Z; }`n" }) }
$wt = New-DispWt $std 'rerun-partial'
$r = Invoke-DispRun $std $wt @{ 'Test-command' = '["dotnet","test"]' } $null @{ PATH = $dispDotnetPath; FAKE_CODEX_ENVELOPE = (& $partialEnv @{}); FAKE_CODEX_FILES = (& $coreFile) }
Check 'VS-DISP-RERUN-PARTIAL sandbox-only Partial + host pass -> Done' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-RERUN-PARTIAL Verified: dispatcher test re-run (host): pass' ($r.Text -match 'dispatcher test re-run \(host\): pass - exit 0') $true
Check 'VS-DISP-RERUN-PARTIAL names the Partial -> Done verdict' ($r.Text -match 'dispatcher worker Partial -> Done') $true
Check 'VS-DISP-RERUN-PARTIAL the worker''s note stays under Not verified' ($r.Text.Contains($sbNote)) $true
# The older worker shape (L-020): a verified fail plus a note, both naming a runner that could not launch.
$wt = New-DispWt $std 'rerun-partial-legacy'
$r = Invoke-DispRun $std $wt @{ 'Test-command' = '["dotnet","test"]' } $null @{ PATH = $dispDotnetPath; FAKE_CODEX_FILES = (& $coreFile)
    FAKE_CODEX_ENVELOPE = (& $partialEnv @{ not_verified = @('The suite did not start: Windows denied access to the dotnet launcher.'); verified = @(@{ check = 'Suite'; result = 'fail - `dotnet test` could not launch inside the sandbox' }) })
}
Check 'VS-DISP-RERUN-PARTIAL legacy shape (verified fail = launch failure) -> Done' (Get-DispField $r.Text 'Status') 'Done'
# No upgrade unless the blocked Test-command is the only open item: another not_verified entry, any limitation, or
# loose wording that names neither the marker nor the Test-command's exe each keep the Partial (no re-run).
foreach ($c in @(
        @{ Name = 'second-entry'; Set = @{ not_verified = @($sbNote, 'AC3 not implemented: the armor cap rule is missing') } },
        @{ Name = 'limitation'; Set = @{ limitations = @('the armor cap is not handled yet') } },
        @{ Name = 'loose-wording'; Set = @{ not_verified = @('tests could not start in sandbox') } })) {
    $wt = New-DispWt $std "rerun-partial-$($c.Name)"
    $rec = New-DispRec "rerun-partial-$($c.Name)"
    $r = Invoke-DispRun $std $wt @{ 'Test-command' = '["dotnet","test"]' } $null @{ FAKE_CODEX_RECORD = $rec; PATH = $dispDotnetPath; FAKE_CODEX_FILES = (& $coreFile); FAKE_CODEX_ENVELOPE = (& $partialEnv $c.Set) }
    $tests = @(Get-DispRecords $rec 'dotnet' | Where-Object { [string]$_.Argv[0] -eq 'test' }).Count
    Check "VS-DISP-RERUN-PARTIAL-$($c.Name) stays Partial, no upgrade line, no re-run" "$(Get-DispField $r.Text 'Status')|$($r.Text.Contains('Partial -> Done'))|$($r.Text -match 'dispatcher test re-run skipped: worker status Partial')|$tests" 'Partial|False|True|0'
}
# A real failure on the host keeps it Partial.
$wt = New-DispWt $std 'rerun-partial-fail'
$r = Invoke-DispRun $std $wt @{ 'Test-command' = '["dotnet","test"]' } $null @{ PATH = $dispDotnetPath; FAKE_DOTNET_EXIT = '1'; FAKE_CODEX_ENVELOPE = (& $partialEnv @{}); FAKE_CODEX_FILES = (& $coreFile) }
Check 'VS-DISP-RERUN-PARTIAL host test fails -> Partial, exit named' "$(Get-DispField $r.Text 'Status')|$($r.Text -match 'dispatcher test re-run \(host\): fail - exit 1')" 'Partial|True'
$wt = New-DispWt $std 'rerun-done-fail'
$r = Invoke-DispRun $std $wt @{ 'Test-command' = '["dotnet","test"]' } $null @{ PATH = $dispDotnetPath; FAKE_DOTNET_EXIT = '1'; FAKE_CODEX_FILES = (& $coreFile)
    FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ changed = @(@{ path = 'src/Core.cs'; what = 'adds Z' }) })
}
Check 'VS-DISP-RERUN-HOST Done + host test fails -> Partial' "$(Get-DispField $r.Text 'Status')|$($r.Text -match 'dispatcher test re-run \(host\): fail - exit 1')" 'Partial|True'
# Another open item (a checklist fail) keeps the Partial and skips the re-run.
$wt = New-DispWt $std 'rerun-partial-other'
$rec = New-DispRec 'rerun-partial-other'
$r = Invoke-DispRun $std $wt @{ 'Test-command' = '["dotnet","test"]' } $null @{ FAKE_CODEX_RECORD = $rec; PATH = $dispDotnetPath; FAKE_CODEX_FILES = (& $coreFile)
    FAKE_CODEX_ENVELOPE = (& $partialEnv @{ verified = @(@{ check = 'Core boundary'; result = 'fail - Core references UnityEngine' }) })
}
Check 'VS-DISP-RERUN-PARTIAL another open item -> Partial, no re-run' "$(Get-DispField $r.Text 'Status')|$($r.Text -match 'dispatcher test re-run skipped: worker status Partial')|$(@(Get-DispRecords $rec 'dotnet' | Where-Object { [string]$_.Argv[0] -eq 'test' }).Count)" 'Partial|True|0'

# ---- VS-DISP-PROTECTED-{workflow,claude,inscope,generated} (AC14) ----------------------------------------------
$prot = @(
    @{ Name = 'workflow'; Path = '.workflow/x'; Scope = 'src/, .workflow/'; Expect = 'Failed' },
    @{ Name = 'claude'; Path = '.claude/rules/x.md'; Scope = 'src/'; Expect = 'Failed' },
    @{ Name = 'inscope'; Path = '.claude/rules/x.md'; Scope = 'src/, .claude/rules/x.md'; Expect = 'Done' },
    @{ Name = 'generated'; Path = 'AGENTS.md'; Scope = 'src/, AGENTS.md'; Expect = 'Failed' })
foreach ($c in $prot) {
    $wt = New-DispWt $std "prot-$($c.Name)"
    $r = Invoke-DispRun $std $wt @{ 'Files-in-scope' = $c.Scope } $null @{
        FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ changed = @(@{ path = $c.Path; what = 'x' }) })
        FAKE_CODEX_FILES = (& $fileJson @(@{ path = $c.Path; text = "x`n" }))
    }
    Check "VS-DISP-PROTECTED-$($c.Name) Status: $($c.Expect)" (Get-DispField $r.Text 'Status') $c.Expect
    if ($c.Expect -eq 'Failed') {
        Check "VS-DISP-PROTECTED-$($c.Name) Refused: $($c.Path)" ($r.Text -match ('(?m)^Refused: ' + [regex]::Escape($c.Path) + ' - ')) $true
        Check "VS-DISP-PROTECTED-$($c.Name) partial.patch saved" (Test-Path -LiteralPath (Join-Path (Get-DispRunDir $r.Text) 'partial.patch')) $true
        Check "VS-DISP-PROTECTED-$($c.Name) worktree left as is" (Test-Path -LiteralPath (Join-Path $wt.Path $c.Path)) $true
    }
}

# ---- VS-DISP-SECRET-{tracked,untracked} (AC8c), VS-DISP-PRECEDENCE (AC34 table: row 3 before row 4) ------------
foreach ($c in @(@{ Name = 'tracked'; Path = 'src/Core.cs' }, @{ Name = 'untracked'; Path = 'src/New.cs' })) {
    $wt = New-DispWt $std "secret-$($c.Name)"
    $r = Invoke-DispRun $std $wt $null $null @{
        FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ changed = @(@{ path = $c.Path; what = 'x' }) })
        FAKE_CODEX_FILES = (& $fileJson @(@{ path = $c.Path; text = "class C { string k = `"$fakeKey`"; }`n" }))
    }
    Check "VS-DISP-SECRET-$($c.Name) Status: Failed" (Get-DispField $r.Text 'Status') 'Failed'
    Check "VS-DISP-SECRET-$($c.Name) Refused names the file" ($r.Text -match ('(?m)^Refused: secret in ' + [regex]::Escape($c.Path))) $true
    Check "VS-DISP-SECRET-$($c.Name) redacted sample only" ($r.Text.Contains($fakeKey)) $false
}
$wt = New-DispWt $std 'precedence'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_MODE = 'limit'; FAKE_CODEX_FILES = (& $fileJson @(@{ path = 'src/P.cs'; text = "k=`"$fakeKey`"`n" })) }
Check 'VS-DISP-PRECEDENCE secret beats limit: Failed' (Get-DispField $r.Text 'Status') 'Failed'
Check 'VS-DISP-PRECEDENCE vendor status untouched' ($null -eq (Read-DispStatus $std)) $true

# ---- VS-DISP-BRIEF-SECRET (AC8f) -------------------------------------------------------------------------------
$wt = New-DispWt $std 'briefsecret'
$rec = New-DispRec 'briefsecret'
$r = Invoke-DispRun $std $wt $null @("Context: the key is $fakeKey") @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-BRIEF-SECRET Status: Blocked' (Get-DispField $r.Text 'Status') 'Blocked'
Check 'VS-DISP-BRIEF-SECRET Refused: secret in brief' ($r.Text -match '(?m)^Refused: secret in brief: ') $true
Check 'VS-DISP-BRIEF-SECRET codex never started' (@(Get-DispRecords $rec 'exec').Count) 0
Check 'VS-DISP-BRIEF-SECRET redacted sample only' ($r.Text.Contains($fakeKey)) $false

# ---- VS-DISP-ARGV (AC21, P-cfg, D-015, D-016, D-022) + VS-DISP-CANARY ----------------------------------------------
$homeDeny = Join-Path $tmp 'disp-home-deny'
New-Item -ItemType Directory -Force (Join-Path $homeDeny '.ssh'), (Join-Path $homeDeny '.aws') | Out-Null
$wt = New-DispWt $std 'argv'
$rec = New-DispRec 'argv'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_RECORD = $rec; USERPROFILE = $homeDeny; HOME = $homeDeny }
$ex = @(Get-DispRecords $rec 'exec')
Check 'VS-DISP-ARGV codex started once' $ex.Count 1
$a = @(if ($ex.Count) { $ex[0].Argv })
$runDir = Get-DispRunDir $r.Text
$trust = "projects={'" + $std.Full.ToLowerInvariant() + "'={trust_level='trusted'}}"
$denyEntry = "'" + [IO.Path]::GetFullPath((Join-Path $homeDeny '.ssh')) + "'='deny'"
$perm = @($a | Where-Object { ([string]$_).StartsWith('permissions.fwworker=') })
Check 'VS-DISP-ARGV argv[0] exec' ([string]$a[0]) 'exec'
Check 'VS-DISP-ARGV --json' ($a -ccontains '--json') $true
Check 'VS-DISP-ARGV --cd <worktree>' ([IO.Path]::GetFullPath((Get-DispArgAfter $a '--cd')) -eq [IO.Path]::GetFullPath($wt.Path)) $true
Check 'VS-DISP-ARGV -m <tier model>' (Get-DispArgAfter $a '-m') 'gpt-6.2-sol'
Check 'VS-DISP-ARGV -c model_reasoning_effort=medium' (Test-DispSubsequence $a @('-c', 'model_reasoning_effort=medium')) $true
Check 'VS-DISP-ARGV --output-schema <main>/.claude/vendors/envelope.schema.json' ([IO.Path]::GetFullPath((Get-DispArgAfter $a '--output-schema')) -eq [IO.Path]::GetFullPath((Join-Path $std.Full '.claude/vendors/envelope.schema.json'))) $true
Check 'VS-DISP-ARGV -o <run>/result.json' ([IO.Path]::GetFullPath((Get-DispArgAfter $a '-o')) -eq [IO.Path]::GetFullPath((Join-Path $runDir 'result.json'))) $true
Check 'VS-DISP-ARGV every vendors.json exec_args flag, in order' (Test-DispSubsequence $a @($realCfg.vendors.codex.exec_args)) $true
foreach ($flag in @('--ignore-user-config', 'apps', 'plugins', 'memories', 'image_generation', 'web_search="disabled"')) {
    Check "VS-DISP-ARGV holds $flag" ($a -ccontains $flag) $true
}
foreach ($d in 'apps', 'plugins', 'memories', 'image_generation') { Check "VS-DISP-ARGV --disable $d" (Test-DispSubsequence $a @('--disable', $d)) $true }
Check 'VS-DISP-ARGV read-deny permissions profile (existing paths only)' ($perm.Count -eq 1 -and $perm[0].Contains($denyEntry) -and $perm[0].Contains("extends=':workspace'") -and $perm[0].Contains('.aws') -and -not $perm[0].Contains('.gnupg')) $true
Check 'VS-DISP-ARGV -c default_permissions="fwworker"' (Test-DispSubsequence $a @('-c', 'default_permissions="fwworker"')) $true
Check 'VS-DISP-ARGV no --sandbox with the deny profile' ($a -ccontains '--sandbox') $false
Check 'VS-DISP-ARGV inline project trust for the main checkout' (Test-DispSubsequence $a @('-c', $trust)) $true
Check 'VS-DISP-ARGV --dangerously-bypass-hook-trust' ($a -ccontains '--dangerously-bypass-hook-trust') $true
Check 'VS-DISP-ARGV last element - (prompt on stdin)' ([string]$a[-1]) '-'
Check 'VS-DISP-ARGV -c windows.sandbox="mxc" (D-022)' (Test-DispSubsequence $a @('-c', 'windows.sandbox="mxc"')) $true
Check 'VS-DISP-ARGV Status: Done' (Get-DispField $r.Text 'Status') 'Done'

# Canary pre-flight (D-022): a control read under :workspace, then the same read under the run's deny profile plus
# the canary folder, both on MXC, before codex exec; the canary folder is removed afterwards.
$cn = @(Get-DispCanary $rec)
$ctl = @($cn | Where-Object { (Get-DispArgAfter $_.Argv '-P') -eq ':workspace' })
$den = @($cn | Where-Object { (Get-DispArgAfter $_.Argv '-P') -eq 'fwworker' })
$canFile = if ($den.Count) { [string]$den[0].Argv[-1] } else { '' }
$canDir = if ($canFile) { Split-Path $canFile -Parent } else { '' }
$denPerm = if ($den.Count) { [string](@($den[0].Argv | Where-Object { ([string]$_).StartsWith('permissions.fwworker=') }) | Select-Object -First 1) } else { '' }
Check 'VS-DISP-CANARY two sandbox reads (control, deny)' "$($ctl.Count)/$($den.Count)" '1/1'
Check 'VS-DISP-CANARY both on MXC' (@($cn | Where-Object { Test-DispSubsequence $_.Argv @('-c', 'windows.sandbox="mxc"') }).Count) 2
Check 'VS-DISP-CANARY deny profile = run entries + the canary folder' ($denPerm.Contains($denyEntry) -and $denPerm.Contains("'$canDir'='deny'")) $true
Check 'VS-DISP-CANARY folder outside the worktree, in the run folder' (([bool]$canDir) -and $canDir.StartsWith($runDir) -and -not $canDir.StartsWith($wt.Path)) $true
Check 'VS-DISP-CANARY folder removed' ([bool]$canDir -and -not (Test-Path -LiteralPath $canDir)) $true
$order = @(Get-ChildItem -LiteralPath $rec -Filter '*.argv.json' | Sort-Object Name | ForEach-Object { ($_.Name -split '-', 2)[1] -replace '\.argv\.json$', '' } | Where-Object { $_ -in 'sandbox', 'exec' })
Check 'VS-DISP-CANARY ran before codex exec' ($order -join ',') 'sandbox,sandbox,exec'
Check 'VS-DISP-CANARY Verified names the pass' ($r.Text -match 'read-deny canary before the run: pass \(mxc, control read ok, deny read refused, 2 deny path') $true
foreach ($c in @(
        @{ Name = 'leak'; Mode = 'leak'; Needs = 'the Codex read deny did not block the canary read (D-022): no Codex worker runs until it does'; Why = 'the canary was read through the deny profile' },
        @{ Name = 'nomxc'; Mode = 'nomxc'; Needs = 'Windows 11 24H2 26100.9278+ needed for the MXC sandbox'; Why = 'the control read of the canary failed' })) {
    $wt = New-DispWt $std "canary-$($c.Name)"
    $rec = New-DispRec "canary-$($c.Name)"
    $r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_SANDBOX = $c.Mode; USERPROFILE = $homeDeny; HOME = $homeDeny }
    Check "VS-DISP-CANARY-$($c.Name) Blocked: vendor unavailable: sandbox" "$(Get-DispField $r.Text 'Status')|$(Get-DispField $r.Text 'Summary')" 'Blocked|vendor unavailable: sandbox'
    Check "VS-DISP-CANARY-$($c.Name) Refused names the canary result" ($r.Text -match ('(?m)^Refused: read-deny canary: ' + [regex]::Escape($c.Why))) $true
    Check "VS-DISP-CANARY-$($c.Name) Needs main GD" (Get-DispField $r.Text 'Needs main GD') $c.Needs
    Check "VS-DISP-CANARY-$($c.Name) codex exec never started" (@(Get-DispRecords $rec 'exec').Count) 0
    Check "VS-DISP-CANARY-$($c.Name) no attempt counted" ((Get-DispField $r.Text 'Attempts') -match '^0/4 - not counted') $true
    Check "VS-DISP-CANARY-$($c.Name) canary folder removed" (@(Get-ChildItem -LiteralPath (Get-DispRunDir $r.Text) -Directory -Filter 'canary-*').Count) 0
    Test-DispUnavailableStored $std $r 'sandbox' "VS-DISP-CANARY-$($c.Name)"
}

# ---- VS-DISP-STARTFAIL: codex fails before any event (no envelope) ----------------------------------------------
$wt = New-DispWt $std 'startfail'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_MODE = 'startfail' }
Check 'VS-DISP-STARTFAIL sandbox start failure: Blocked vendor unavailable: sandbox' "$(Get-DispField $r.Text 'Status')|$(Get-DispField $r.Text 'Summary')" 'Blocked|vendor unavailable: sandbox'
Check 'VS-DISP-STARTFAIL Needs main GD: MXC build' (Get-DispField $r.Text 'Needs main GD') 'Windows 11 24H2 26100.9278+ needed for the MXC sandbox'
Check 'VS-DISP-STARTFAIL cause from stderr' ($r.Text -match 'cause: Error: thread/start: thread/start failed: .*refusing to run unsandboxed') $true
Check 'VS-DISP-STARTFAIL no attempt counted' ((Get-DispField $r.Text 'Attempts') -match '^0 - not counted \(vendor unavailable: sandbox\)') $true
$st = Read-DispStatus $std
Check 'VS-DISP-STARTFAIL state unavailable (sandbox)' ("$($st.vendors.codex.state)/$($st.vendors.codex.class)") 'unavailable/sandbox'
[void](Invoke-Disp $std.Main @('-SetStatus', 'codex=ok') $null)
Remove-Item -LiteralPath (Join-Path $std.Main '.workflow/vendor-status.json') -Force
$wt = New-DispWt $std 'startfail-other'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_MODE = 'startfail-other' }
Check 'VS-DISP-STARTFAIL other cause: Status: Failed (never none)' (Get-DispField $r.Text 'Status') 'Failed'
Check 'VS-DISP-STARTFAIL other cause: Summary names the stderr cause' (Get-DispField $r.Text 'Summary') 'worker returned no valid envelope - Error: thread/start: thread/start failed: error creating thread: the fake session store is unreadable (code -32603)'
Check 'VS-DISP-STARTFAIL other cause: Attempts from the brief' (Get-DispField $r.Text 'Attempts') '1/4'
Check 'VS-DISP-STARTFAIL other cause: empty result.json named' ($r.Text -match 'envelope: result\.json is empty') $true

# ---- VS-DISP-RESUME (AC36, D-023): a session is resumed only in the worktree it was created in ------------------
$wt = New-DispWt $std 'resume'
$sid = [guid]::NewGuid().ToString()
$r0 = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_THREAD = $sid }
Check 'VS-DISP-RESUME first run in W records the session' "$(Get-DispField $r0.Text 'Status')|$(Get-DispField $r0.Text 'Session')" "Done|$sid"
$rec = New-DispRec 'resume'
$r = Invoke-DispRun $std $wt @{ 'Resume-session' = $sid; 'Attempt' = '2/4' } $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_THREAD = $sid }
$ex = @(Get-DispRecords $rec 'exec')
$a = @(if ($ex.Count) { $ex[0].Argv })
Check 'VS-DISP-RESUME same worktree: one codex call' $ex.Count 1
Check 'VS-DISP-RESUME argv starts exec resume <id>' ((@($a | Select-Object -First 3)) -join ' ') "exec resume $sid"
Check 'VS-DISP-RESUME same exec_args flags' (Test-DispSubsequence $a @($realCfg.vendors.codex.exec_args)) $true
Check 'VS-DISP-RESUME --ignore-user-config' ($a -ccontains '--ignore-user-config') $true
Check 'VS-DISP-RESUME -c windows.sandbox="mxc"' (Test-DispSubsequence $a @('-c', 'windows.sandbox="mxc"')) $true
Check 'VS-DISP-RESUME deny profile and trust' ((Test-DispSubsequence $a @('-c', 'default_permissions="fwworker"')) -and ($a -ccontains '--dangerously-bypass-hook-trust')) $true
Check 'VS-DISP-RESUME no --cd (exec resume has none)' ($a -ccontains '--cd') $false
Check 'VS-DISP-RESUME no --sandbox (exec resume has none)' ($a -ccontains '--sandbox') $false
Check 'VS-DISP-RESUME runs in its worktree (working folder)' ($ex.Count -eq 1 -and [IO.Path]::GetFullPath($ex[0].Cwd.Trim()) -eq [IO.Path]::GetFullPath($wt.Path)) $true
Check 'VS-DISP-RESUME -m, effort, --json, -o, --output-schema kept' (($a -ccontains '--json') -and (Get-DispArgAfter $a '-m') -eq 'gpt-6.2-sol' -and (Test-DispSubsequence $a @('-c', 'model_reasoning_effort=medium')) -and [bool](Get-DispArgAfter $a '-o') -and [bool](Get-DispArgAfter $a '--output-schema')) $true
Check 'VS-DISP-RESUME prompt - last' ([string]$a[-1]) '-'
Check 'VS-DISP-RESUME no stale-path preamble' (([string]$ex[0].Stdin).Contains('earlier paths are stale')) $false
Check 'VS-DISP-RESUME Status: Done' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-RESUME no not-resumed note' ($r.Text.Contains('session not resumed')) $false

# ---- VS-DISP-RESUME-FALLBACK (AC36): same worktree, resume fails before any event -> one fresh exec ----------------
$wt = New-DispWt $std 'fb'
$fsid = [guid]::NewGuid().ToString()
$r0 = Invoke-DispRun $std $wt $null $null @{
    FAKE_CODEX_THREAD = $fsid
    FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ summary = 'FIRST-PASS-SUMMARY'; changed = @(@{ path = 'src/Core.cs'; what = 'first pass' }) })
    FAKE_CODEX_FILES = (& $fileJson @(@{ path = 'src/Core.cs'; text = "class Core { int F; }`n" }))
}
Check 'VS-DISP-RESUME-FALLBACK first run Done (session recorded)' "$(Get-DispField $r0.Text 'Status')|$(Get-DispField $r0.Text 'Session')" "Done|$fsid"
$rec = New-DispRec 'fb'
$r = Invoke-DispRun $std $wt @{ 'Resume-session' = $fsid; 'Attempt' = '2/4' } $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_RESUME = 'notfound' }
$ex = @(Get-DispRecords $rec 'exec')
Check 'VS-DISP-RESUME-FALLBACK resume tried once, then one fresh exec' (@($ex | ForEach-Object { if ([string]$_.Argv[1] -ceq 'resume') { 'resume' } else { 'exec' } }) -join ',') 'resume,exec'
$fresh = if ($ex.Count -eq 2) { $ex[1] } else { $null }
Check 'VS-DISP-RESUME-FALLBACK fresh exec in the same worktree (--cd)' ($fresh -and [IO.Path]::GetFullPath((Get-DispArgAfter $fresh.Argv '--cd')) -eq [IO.Path]::GetFullPath($wt.Path)) $true
Check 'VS-DISP-RESUME-FALLBACK fresh prompt carries the earlier Summary and Changed' ($fresh -and $fresh.Stdin.Contains('could not be resumed') -and $fresh.Stdin.Contains('Summary: FIRST-PASS-SUMMARY') -and $fresh.Stdin.Contains('- src/Core.cs: first pass')) $true
Check 'VS-DISP-RESUME-FALLBACK Status: Done' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-RESUME-FALLBACK Not verified: session not resumed (<cause>)' ($r.Text -match ('Not verified: session not resumed \(Error: thread/resume: no rollout found for thread id ' + [regex]::Escape($fsid) + '\)')) $true
Check 'VS-DISP-RESUME-FALLBACK the resume try is kept as resume-stderr.txt' (Test-Path -LiteralPath (Join-Path (Get-DispRunDir $r.Text) 'resume-stderr.txt')) $true

# ---- VS-DISP-RESUME-MOVED (AC36, D-023): another worktree, or an unknown session -> no resume, one fresh exec ------
$w1 = New-DispWt $std 'moved-1'
$msid = [guid]::NewGuid().ToString()
$r0 = Invoke-DispRun $std $w1 $null $null @{
    FAKE_CODEX_THREAD = $msid
    FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ summary = 'MOVED-FIRST-SUMMARY'; changed = @(@{ path = 'src/Core.cs'; what = 'moved first pass' }) })
    FAKE_CODEX_FILES = (& $fileJson @(@{ path = 'src/Core.cs'; text = "class Core { int M; }`n" }))
}
Check 'VS-DISP-RESUME-MOVED first run in W1 Done' (Get-DispField $r0.Text 'Status') 'Done'
foreach ($c in @(@{ Name = 'moved'; Sid = $msid; Cause = 'worktree changed: a resumed Codex session keeps its original write root' },
        @{ Name = 'unknown'; Sid = [guid]::NewGuid().ToString(); Cause = 'worktree changed: the session''s worktree is unknown' })) {
    $w2 = New-DispWt $std "moved-2-$($c.Name)"
    $rec = New-DispRec "moved-$($c.Name)"
    $r = Invoke-DispRun $std $w2 @{ 'Resume-session' = $c.Sid; 'Attempt' = '2/4' } $null @{ FAKE_CODEX_RECORD = $rec }
    $ex = @(Get-DispRecords $rec 'exec')
    $a = @(if ($ex.Count) { $ex[0].Argv })
    $stdin = if ($ex.Count) { [string]$ex[0].Stdin } else { '' }
    Check "VS-DISP-RESUME-MOVED-$($c.Name) exactly one codex call, not resume" "$($ex.Count)|$([string]$a[1])" '1|--json'
    Check "VS-DISP-RESUME-MOVED-$($c.Name) --cd = the brief's worktree" ([bool](Get-DispArgAfter $a '--cd') -and [IO.Path]::GetFullPath((Get-DispArgAfter $a '--cd')) -eq [IO.Path]::GetFullPath($w2.Path)) $true
    Check "VS-DISP-RESUME-MOVED-$($c.Name) envelope: Not verified: session not resumed (worktree changed ...)" ($r.Text.Contains("session not resumed ($($c.Cause)")) $true
    Check "VS-DISP-RESUME-MOVED-$($c.Name) Status: Done" (Get-DispField $r.Text 'Status') 'Done'
    if ($c.Name -eq 'moved') {
        Check 'VS-DISP-RESUME-MOVED-moved stdin holds the earlier Summary and Changed' ($stdin.Contains('Summary: MOVED-FIRST-SUMMARY') -and $stdin.Contains('- src/Core.cs: moved first pass')) $true
        Check 'VS-DISP-RESUME-MOVED-moved stdin says the earlier work is in the Base commit' ($stdin.Contains("Its work is already in this worktree's Base commit")) $true
    }
    else { Check 'VS-DISP-RESUME-MOVED-unknown stdin says the earlier envelope was not found' ($stdin.Contains('the earlier envelope was not found')) $true }
}
# ---- VS-DISP-HOOKTRUST (D-015): stale generated hooks -> no start ----------------------------------------------
$wt = New-DispWt $std 'hooktrust'
$rec = New-DispRec 'hooktrust'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_RECORD = $rec; FAKE_VSYNC_EXIT = '1' }
Check 'VS-DISP-HOOKTRUST Status: Blocked' (Get-DispField $r.Text 'Status') 'Blocked'
Check 'VS-DISP-HOOKTRUST Refused names vendor-sync -Check' ($r.Text -match '(?m)^Refused: hook trust: vendor-sync\.ps1 -Check exited 1') $true
Check 'VS-DISP-HOOKTRUST codex never started' (@(Get-DispRecords $rec 'exec').Count) 0

# ---- VS-DISP-STDIN (AC21) + VS-DISP-NOMIRROR (AC29) -------------------------------------------------------------
$wt = New-DispWt $std 'stdin'
$rec = New-DispRec 'stdin'
$r = Invoke-DispRun $std $wt $null @('Note: "; rm -rf x') @{ FAKE_CODEX_RECORD = $rec }
$ex = @(Get-DispRecords $rec 'exec')
$stdin = if ($ex.Count) { [string]$ex[0].Stdin } else { '' }
Check 'VS-DISP-STDIN brief value arrives literal on stdin' ($stdin.Contains('Note: "; rm -rf x')) $true
Check 'VS-DISP-STDIN no argv element carries brief text' ($ex.Count -eq 1 -and @($ex[0].Argv | Where-Object { ([string]$_).Contains('rm -rf') }).Count -eq 0) $true
Check 'VS-DISP-STDIN prompt holds the role body' ($stdin.Contains('ROLE-BODY-MARKER csharp-engineer')) $true
Check 'VS-DISP-STDIN prompt lists the exported skill' ($stdin.Contains('.agents/skills/agent-protocol/SKILL.md')) $true
Check 'VS-DISP-STDIN unexported skill not listed' ($stdin.Contains('csharp-standards/SKILL.md')) $false
Check 'VS-DISP-NOMIRROR worker status kept (Done)' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-NOMIRROR Not verified line' ($r.Text.Contains("Not verified: no Test-command $dispEm verified by the main-session check after apply")) $true
Check 'VS-DISP-NOMIRROR no re-run' (@(Get-DispRerun $rec).Count) 0

# ---- VS-DISP-FIX (AC30) ----------------------------------------------------------------------------------------
$wt = New-DispWt $std 'fix'
$r = Invoke-DispRun $std $wt @{ 'Feature' = $null; 'Bug' = 'BUG-0042'; 'Step' = 'fix' } $null @{ FAKE_CODEX_ENVELOPE = (New-DispEnvelope @{ fixes = @('BUG-0042') }) }
Check 'VS-DISP-FIX Status: Done' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-FIX evidence under bug-<n>/attempt-1' (((Get-DispField $r.Text 'Events') -replace '\\', '/') -match '/\.workflow/evidence/bug-0042/attempt-1/csharp-engineer-codex-') $true
Check 'VS-DISP-FIX Fixes: BUG-0042' (Get-DispField $r.Text 'Fixes') 'BUG-0042'

# ---- VS-DISP-MODEL (AC16) --------------------------------------------------------------------------------------
$wt = New-DispWt $std 'model'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_MODE = 'model' }
Check 'VS-DISP-MODEL Status: Blocked' (Get-DispField $r.Text 'Status') 'Blocked'
Check 'VS-DISP-MODEL Summary: model retired: <id>' (Get-DispField $r.Text 'Summary') 'model retired: gpt-6.2-sol'
Check 'VS-DISP-MODEL Next: main GD edits vendors.json' (Get-DispField $r.Text 'Next') 'main GD edits .claude/vendors/vendors.json'
Check 'VS-DISP-MODEL vendor status unchanged' ($null -eq (Read-DispStatus $std)) $true
Check 'VS-DISP-MODEL no other model: Next-vendor none' (Get-DispField $r.Text 'Next-vendor') 'none'

# ---- VS-DISP-LOGIN (P-u) ---------------------------------------------------------------------------------------
$wt = New-DispWt $std 'login'
$rec = New-DispRec 'login'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_LOGIN = 'out' }
Check 'VS-DISP-LOGIN Status: Blocked' (Get-DispField $r.Text 'Status') 'Blocked'
Check 'VS-DISP-LOGIN Needs main GD: run codex login' (Get-DispField $r.Text 'Needs main GD') 'run codex login'
Check 'VS-DISP-LOGIN Summary: vendor unavailable: auth' (Get-DispField $r.Text 'Summary') 'vendor unavailable: auth'
Check 'VS-DISP-LOGIN codex exec never started' (@(Get-DispRecords $rec 'exec').Count) 0
Check 'VS-DISP-LOGIN login status was asked' (@(Get-DispRecords $rec 'login').Count) 1
Check 'VS-DISP-LOGIN no attempt counted' ((Get-DispField $r.Text 'Attempts') -match '^0/4 - not counted \(vendor unavailable: auth\)') $true
Test-DispUnavailableStored $std $r 'auth' 'VS-DISP-LOGIN'

# ---- VS-DISP-REFUSE-* (AC17) -----------------------------------------------------------------------------------
$other = New-Repo (Join-Path $tmp 'disp-other')
Write-DispFile $other 'a.txt' "a`n"
git -C $other add -A 2>&1 | Out-Null
git -C $other commit -q -m 'other' 2>&1 | Out-Null
$otherWt = Join-Path $other '.claude/worktrees/o'
git -C $other worktree add -q -b lane/o $otherWt 2>&1 | Out-Null
$refuse = @(
    @{ Name = 'role'; Set = @{ 'Role' = 'researcher' }; Pattern = 'not enabled for codex'; NextVendor = 'claude' },
    @{ Name = 'role-unknown'; Set = @{ 'Role' = 'playtest-tester' }; Pattern = 'not in vendors\.json roles'; NextVendor = 'claude' },
    @{ Name = 'gate'; Set = @{ 'Role' = 'code-reviewer' }; Pattern = 'gate agent code-reviewer'; NextVendor = 'claude' },
    @{ Name = 'risk'; Set = @{ 'Role' = 'backend-engineer'; 'Risk flag' = 'yes' }; Pattern = 'risk flag keeps backend-engineer on claude'; NextVendor = 'claude' },
    @{ Name = 'netcodeL'; Set = @{ 'Role' = 'netcode-engineer'; 'Size' = 'L' }; Pattern = 'netcode-engineer at Size L stays on claude'; NextVendor = 'claude' },
    @{ Name = 'worktree-main'; Set = @{ 'Worktree' = $std.Full }; Pattern = 'is a main checkout, not a linked worktree'; NextVendor = 'none' },
    @{ Name = 'worktree-other'; Set = @{ 'Worktree' = $otherWt }; Pattern = 'is not a linked worktree of'; NextVendor = 'none' })
foreach ($c in $refuse) {
    $wt = New-DispWt $std "ref-$($c.Name)"
    $rec = New-DispRec "ref-$($c.Name)"
    $r = Invoke-DispRun $std $wt $c.Set $null @{ FAKE_CODEX_RECORD = $rec }
    Check "VS-DISP-REFUSE-$($c.Name) Status: Blocked" (Get-DispField $r.Text 'Status') 'Blocked'
    Check "VS-DISP-REFUSE-$($c.Name) Refused line" ($r.Text -match ('(?m)^Refused: .*' + $c.Pattern)) $true
    Check "VS-DISP-REFUSE-$($c.Name) codex never started" (@(Get-DispRecords $rec 'exec').Count + @(Get-DispRecords $rec 'login').Count) 0
    Check "VS-DISP-REFUSE-$($c.Name) Next-vendor" (Get-DispField $r.Text 'Next-vendor') $c.NextVendor
}
# Base: the worktree HEAD moved past Base.
$wt = New-DispWt $std 'ref-base'
git -C $wt.Path commit -q --allow-empty -m 'moved' 2>&1 | Out-Null
$rec = New-DispRec 'ref-base'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-REFUSE-base Status: Blocked' (Get-DispField $r.Text 'Status') 'Blocked'
Check 'VS-DISP-REFUSE-base Refused: HEAD is not Base' ($r.Text -match '(?m)^Refused: worktree HEAD [0-9a-f]+ is not Base') $true
Check 'VS-DISP-REFUSE-base codex never started' (@(Get-DispRecords $rec 'exec').Count) 0
# Dirty on attempt 1, then the same with Partial state from.
$wt = New-DispWt $std 'ref-dirty'
Write-DispFile $wt.Path 'src/Partial.cs' "class Partial { }`n"
$rec = New-DispRec 'ref-dirty'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-REFUSE-dirty Status: Blocked' (Get-DispField $r.Text 'Status') 'Blocked'
Check 'VS-DISP-REFUSE-dirty Refused names the dirty path' ($r.Text -match "(?m)^Refused: worktree is dirty on attempt 1 without 'Partial state from': src/Partial\.cs") $true
Check 'VS-DISP-REFUSE-dirty codex never started' (@(Get-DispRecords $rec 'exec').Count) 0
$r = Invoke-DispRun $std $wt $null @('Partial state from codex: src/Partial.cs - review before building on it') @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-REFUSE-dirty with Partial state from: runs, Done' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-REFUSE-dirty with Partial state from: earlier change not counted' ($r.Text -match 'changed vs git status: pass \(0 path') $true
# Ignored secret-path files. Main checkout (D-020): no refusal, the file is read-denied for the run (a file entry,
# also in the canary's deny profile). Worktree: still refused.
$envFile = Join-Path $std.Full '.env'
Write-DispFile $std.Main '.env' "NAME=value`n"
$wt = New-DispWt $std 'ref-secretfile'
$rec = New-DispRec 'ref-secretfile'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
$ex = @(Get-DispRecords $rec 'exec')
$a = @(if ($ex.Count) { $ex[0].Argv })
Remove-Item -LiteralPath $envFile -Force
Check 'VS-DISP-REFUSE-secretfile main: not refused, runs (Done)' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-REFUSE-secretfile main: .env is a read-deny file entry' (@($a | Where-Object { ([string]$_).StartsWith('permissions.fwworker=') -and ([string]$_).Contains("'$envFile'='deny'") }).Count) 1
Check 'VS-DISP-REFUSE-secretfile main: the canary ran with it' ($r.Text -match 'read-deny canary before the run: pass \(mxc, control read ok, deny read refused, 1 deny path') $true
$wt = New-DispWt $std 'ref-secretfile-wt'
Write-DispFile $wt.Path 'keys/release.keystore' 'binary'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-REFUSE-secretfile worktree: Blocked' (Get-DispField $r.Text 'Status') 'Blocked'
Check 'VS-DISP-REFUSE-secretfile worktree: Refused names the keystore' ($r.Text -match '(?m)^Refused: ignored secret-path file in the worktree: keys/release\.keystore') $true
Check 'VS-DISP-REFUSE-secretfile worktree: codex never started' (@(Get-DispRecords $rec 'exec').Count) 1

# ---- VS-DISP-DENY-MAIN (D-020, D-022): a Unity-like main checkout -> exact deny argv, canary over every entry -----
$uni = New-DispMain 'unity' $null
foreach ($rel in 'Library/ArtifactDB', 'Temp/UnityLockfile', 'Logs/Editor.log', 'UserSettings/EditorUserSettings.asset') { Write-DispFile $uni.Main $rel "cache`n" }
Write-DispFile $uni.Main '.env' "NAME=value`n"
$wt = New-DispWt $uni 'denymain'
$rec = New-DispRec 'denymain'
$denyFull = @(foreach ($rel in 'Library', 'Temp', 'Logs', 'UserSettings', '.env') { Join-Path $uni.Full $rel })
$r = Invoke-DispRun $uni $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
$ex = @(Get-DispRecords $rec 'exec')
$a = @(if ($ex.Count) { $ex[0].Argv })
$expectPerm = "permissions.fwworker={extends=':workspace', filesystem={" + (@($denyFull | ForEach-Object { "'$_'='deny'" }) -join ', ') + '}}'
Check 'VS-DISP-DENY-MAIN not refused: codex started' $ex.Count 1
Check 'VS-DISP-DENY-MAIN exact deny argv: -c <profile with the 4 cache folders and .env>' (Test-DispSubsequence $a @('-c', $expectPerm)) $true
Check 'VS-DISP-DENY-MAIN -c default_permissions="fwworker"' (Test-DispSubsequence $a @('-c', 'default_permissions="fwworker"')) $true
Check 'VS-DISP-DENY-MAIN no --sandbox' ($a -ccontains '--sandbox') $false
Check 'VS-DISP-DENY-MAIN Status: Done' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-DENY-MAIN -c windows.sandbox="mxc"' (Test-DispSubsequence $a @('-c', 'windows.sandbox="mxc"')) $true
$den = @(Get-DispCanary $rec | Where-Object { (Get-DispArgAfter $_.Argv '-P') -eq 'fwworker' })
$denPerm = if ($den.Count) { [string](@($den[0].Argv | Where-Object { ([string]$_).StartsWith('permissions.fwworker=') }) | Select-Object -First 1) } else { '' }
$canDir = if ($den.Count) { Split-Path ([string]$den[0].Argv[-1]) -Parent } else { '' }
$expectCanary = "permissions.fwworker={extends=':workspace', filesystem={" + (@(@($denyFull) + @($canDir) | ForEach-Object { "'$_'='deny'" }) -join ', ') + '}}'
Check 'VS-DISP-DENY-MAIN canary profile = the 5 entries + the canary folder, in order' $denPerm $expectCanary
Check 'VS-DISP-DENY-MAIN canary passed over 5 entries' ($r.Text -match 'read-deny canary before the run: pass \(mxc, control read ok, deny read refused, 5 deny path') $true

# ---- VS-DISP-READONLY: --sandbox read-only takes no deny, so a read-only run is refused while deny entries apply ---
$ro = New-DispMain 'ro' { param($c) $c.roles['csharp-engineer'].sandbox = 'read-only' }
$wt = New-DispWt $ro 'ro-clean'
$rec = New-DispRec 'ro'
$r = Invoke-DispRun $ro $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
$ex = @(Get-DispRecords $rec 'exec')
$a = @(if ($ex.Count) { $ex[0].Argv })
Check 'VS-DISP-READONLY no deny entry: -c sandbox_mode="read-only", no --sandbox' ((Test-DispSubsequence $a @('-c', 'sandbox_mode="read-only"')) -and -not ($a -ccontains '--sandbox') -and -not @($a | Where-Object { ([string]$_).StartsWith('permissions.') }).Count) $true
Write-DispFile $ro.Main 'Library/ArtifactDB' "cache`n"
$wt = New-DispWt $ro 'ro-cache'
$r = Invoke-DispRun $ro $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-READONLY with a main Editor cache: Blocked' (Get-DispField $r.Text 'Status') 'Blocked'
Check 'VS-DISP-READONLY Refused names the read-only gap' ($r.Text -match '(?m)^Refused: read-only sandbox reads outside the worktree .*Library') $true
Check 'VS-DISP-READONLY codex not started again' (@(Get-DispRecords $rec 'exec').Count) 1

# ---- VS-DISP-PARALLEL: max_parallel live runs, then Blocked vendor busy (no attempt, no status change) ------------
$par = New-DispMain 'par' { param($c) $c.vendors.codex.max_parallel = 1 }
$wt1 = New-DispWt $par 'par1'
$wt2 = New-DispWt $par 'par2'
$rec = New-DispRec 'par'
$r1 = Invoke-DispRun $par $wt1 $null $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_SLEEP = '10' } '0'
$rid = [regex]::Match($r1.Text, '(?m)^Running: (\S+)\s*$').Groups[1].Value
Check 'VS-DISP-PARALLEL first run is live (exit 3)' $r1.Code 3
# Leftover post-check lock files in .workflow/runs (a non-Windows run keeps them) are never counted as live runs.
foreach ($n in "$rid.post.lock", '20200101T000000-abcdef.post.lock') { Write-DispFile $par.Main ".workflow/runs/$n" '' }
$r2 = Invoke-DispRun $par $wt2 $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-PARALLEL second run: Blocked' (Get-DispField $r2.Text 'Status') 'Blocked'
Check 'VS-DISP-PARALLEL Summary: vendor busy' (Get-DispField $r2.Text 'Summary') 'vendor busy: 1 codex run(s) live (max_parallel 1)'
Check 'VS-DISP-PARALLEL names the live run' ($r2.Text -match "live runs: $rid") $true
Check 'VS-DISP-PARALLEL no attempt counted' ((Get-DispField $r2.Text 'Attempts') -match '^0/4 - not counted \(vendor busy\)') $true
Check 'VS-DISP-PARALLEL vendor status unchanged' ($null -eq (Read-DispStatus $par)) $true
Check 'VS-DISP-PARALLEL codex started once' (@(Get-DispRecords $rec 'exec').Count) 1
Check 'VS-DISP-PARALLEL no .tmp-codex left in the refused worktree' (Test-Path -LiteralPath (Join-Path $wt2.Path '.tmp-codex')) $false
$ra = Invoke-Disp $par.Main @('-Attach', $rid, '-MaxWaitSec', '90') $null
Check 'VS-DISP-PARALLEL first run completes (Done)' (Get-DispField $ra.Text 'Status') 'Done'
$r3 = Invoke-DispRun $par $wt2 $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-PARALLEL slot free again: the dispatch runs (Done)' (Get-DispField $r3.Text 'Status') 'Done'

# ---- VS-DISP-ATTACH (AC22) -------------------------------------------------------------------------------------
$wt = New-DispWt $std 'attach'
$r = Invoke-DispRun $std $wt $null $null @{ FAKE_CODEX_SLEEP = '6' } '1'
$rid = [regex]::Match($r.Text, '(?m)^Running: (\S+)\s*$').Groups[1].Value
Check 'VS-DISP-ATTACH exit 3 while running' $r.Code 3
Check 'VS-DISP-ATTACH prints Running: <runId>' ($rid -match '^[0-9]{8}T[0-9]{6}-[0-9a-f]{6}$') $true
# The post-check lock is <main>/.workflow/runs/<runId>.post.lock: while another holder has it, -Attach waits, then
# prints Running again; released, the post-check runs. Nothing is left in the run folder or in runs/.
$postLock = Join-Path $std.Main ".workflow/runs/$rid.post.lock"
$heldPost = [IO.FileStream]::new($postLock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
try {
    $rh = Invoke-Disp $std.Main @('-Attach', $rid, '-MaxWaitSec', '15') $null
    Check 'VS-DISP-ATTACH post.lock held in .workflow/runs: Running again (exit 3)' "$($rh.Code)|$($rh.Text.Trim())" "3|Running: $rid"
}
finally { $heldPost.Dispose() }
$r2 = Invoke-Disp $std.Main @('-Attach', $rid, '-MaxWaitSec', '90') $null
Check 'VS-DISP-ATTACH -Attach returns the envelope (exit 0)' $r2.Code 0
Check 'VS-DISP-ATTACH Status: Done' (Get-DispField $r2.Text 'Status') 'Done'
Check 'VS-DISP-ATTACH no post.lock left (runs/ or the run folder)' "$(Test-Path -LiteralPath $postLock)|$(Test-Path -LiteralPath (Join-Path (Get-DispRunDir $r2.Text) 'post.lock'))" 'False|False'
$r3 = Invoke-Disp $std.Main @('-Attach', $rid, '-MaxWaitSec', '5') $null
Check 'VS-DISP-ATTACH a second -Attach prints the same envelope' ($r3.Text -eq $r2.Text) $true
Check 'VS-DISP-ATTACH unknown run id is a usage error (64)' (Invoke-Disp $std.Main @('-Attach', '20200101T000000-abcdef') $null).Code 64

# ---- VS-DISP-TIMEOUT (AC22) ------------------------------------------------------------------------------------
$tmo = New-DispMain 'tmo' { param($c) $c.vendors.codex.total_timeout_min = 0.05 }
$wt = New-DispWt $tmo 'timeout'
$rec = New-DispRec 'timeout'
$r = Invoke-DispRun $tmo $wt $null $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_SLEEP = '90' } '60'
Check 'VS-DISP-TIMEOUT Status: Failed' (Get-DispField $r.Text 'Status') 'Failed'
Check 'VS-DISP-TIMEOUT Summary: worker timed out' (Get-DispField $r.Text 'Summary') 'worker timed out'
$ex = @(Get-DispRecords $rec 'exec')
Check 'VS-DISP-TIMEOUT fake codex process killed' ($ex.Count -eq 1 -and -not (Get-Process -Id $ex[0].Pid -ErrorAction SilentlyContinue)) $true

# ---- VS-DISP-TIMEOUT-TREE (AC22): past total_timeout_min the whole tree dies, a grandchild of the worker too ------
# The run is checked live first (positive control: grandchild and fake codex both running), then -Attach waits for the
# timeout and both must be gone.
# 'alive' only while the PID still runs a command line with the marker, so a reused PID is never taken for (or killed
# as) a fixture process; 'gone' when no such process; 'query failed: ...' when Win32_Process cannot be read, which
# fails every check instead of reading as dead.
function Get-DispProcState([int]$Id, [string]$Marker) {
    if ($Id -le 0) { return 'no pid' }
    try { $p = Get-CimInstance Win32_Process -Filter "ProcessId=$Id" -ErrorAction Stop }
    catch { return "query failed: $($_.Exception.Message)" }
    if ($p -and ([string]$p.CommandLine).Contains($Marker)) { return 'alive' }
    return 'gone'
}
$tmt = New-DispMain 'tmotree' { param($c) $c.vendors.codex.total_timeout_min = 0.25 }
$wt = New-DispWt $tmt 'timeout-tree'
$rec = New-DispRec 'timeout-tree'
$gcFile = Join-Path $rec 'grandchild.pid'
$gcPid = 0
$fakePid = 0
$rid = $null
try {
    $r = Invoke-DispRun $tmt $wt $null $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_MODE = 'tree'; FAKE_CODEX_SLEEP = '90' } '1'
    $rid = [regex]::Match($r.Text, '(?m)^Running: (\S+)\s*$').Groups[1].Value
    Check 'VS-DISP-TIMEOUT-TREE exit 3 while running' $r.Code 3
    Check 'VS-DISP-TIMEOUT-TREE prints Running: <runId>' ($rid -match '^[0-9]{8}T[0-9]{6}-[0-9a-f]{6}$') $true
    $until = [DateTime]::UtcNow.AddSeconds(8)
    while (-not ((Test-Path -LiteralPath $gcFile) -and @(Get-DispRecords $rec 'exec').Count) -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 200 }
    $ex = @(Get-DispRecords $rec 'exec')
    if ($ex.Count) { $fakePid = $ex[0].Pid }
    if (Test-Path -LiteralPath $gcFile) { $gcPid = [int](Get-Content -Raw -LiteralPath $gcFile) }
    Check 'VS-DISP-TIMEOUT-TREE fake codex pid recorded' ($fakePid -gt 0) $true
    Check 'VS-DISP-TIMEOUT-TREE grandchild pid recorded' ($gcPid -gt 0) $true
    Check 'VS-DISP-TIMEOUT-TREE grandchild alive before the timeout' (Get-DispProcState $gcPid 'fake-codex-grandchild') 'alive'
    Check 'VS-DISP-TIMEOUT-TREE fake codex alive before the timeout' (Get-DispProcState $fakePid 'fake-codex.ps1') 'alive'
    $ra = Invoke-Disp $tmt.Main @('-Attach', $rid, '-MaxWaitSec', '60') $null
    Check 'VS-DISP-TIMEOUT-TREE Status: Failed' (Get-DispField $ra.Text 'Status') 'Failed'
    Check 'VS-DISP-TIMEOUT-TREE Summary: worker timed out' (Get-DispField $ra.Text 'Summary') 'worker timed out'
    # Kill($true) returns once each process is told to end; give the OS a moment to reap them.
    $until = [DateTime]::UtcNow.AddSeconds(5)
    while ((Get-DispProcState $gcPid 'fake-codex-grandchild') -eq 'alive' -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 200 }
    Check 'VS-DISP-TIMEOUT-TREE grandchild killed with the tree' (Get-DispProcState $gcPid 'fake-codex-grandchild') 'gone'
    Check 'VS-DISP-TIMEOUT-TREE fake codex killed' (Get-DispProcState $fakePid 'fake-codex.ps1') 'gone'
}
finally {
    # Whatever the dispatcher left alive dies here, so no fixture process outlives the suite. A run still live (an
    # early failure above) is waited out first (an ended run returns at once), so the PIDs below are final.
    if ($rid) { [void](Invoke-Disp $tmt.Main @('-Attach', $rid, '-MaxWaitSec', '60') $null) }
    if ($gcPid -le 0 -and (Test-Path -LiteralPath $gcFile)) { $gcPid = [int](Get-Content -Raw -LiteralPath $gcFile) }
    if ($fakePid -le 0) { $ex = @(Get-DispRecords $rec 'exec'); if ($ex.Count) { $fakePid = $ex[0].Pid } }
    if ((Get-DispProcState $gcPid 'fake-codex-grandchild') -eq 'alive') { Stop-Process -Id $gcPid -Force -ErrorAction SilentlyContinue }
    if ((Get-DispProcState $fakePid 'fake-codex.ps1') -eq 'alive') { Stop-Process -Id $fakePid -Force -ErrorAction SilentlyContinue }
}

# ---- VS-DISP-LIMIT, VS-DISP-SKIP-EXHAUSTED, VS-DISP-RESET (AC15) -----------------------------------------------
$lim = New-DispMain 'lim' $null
$wt = New-DispWt $lim 'limit'
$rec = New-DispRec 'limit'
$r = Invoke-DispRun $lim $wt $null $null @{ FAKE_CODEX_RECORD = $rec; FAKE_CODEX_MODE = 'limit'; FAKE_CODEX_FILES = (& $fileJson @(@{ path = 'src/Partial.cs'; text = "class P { }`n" })) }
$at = [DateTime]::Today.AddHours(15).AddMinutes(45)
if ($at -le [DateTime]::Now) { $at = $at.AddDays(1) }
$expectReset = ([DateTimeOffset]::new($at)).ToString("yyyy-MM-dd'T'HH:mm:sszzz", [Globalization.CultureInfo]::InvariantCulture)
$st = Read-DispStatus $lim
Check 'VS-DISP-LIMIT Status: Blocked' (Get-DispField $r.Text 'Status') 'Blocked'
Check 'VS-DISP-LIMIT Summary: vendor exhausted until <3:45 PM local>' (Get-DispField $r.Text 'Summary') "vendor exhausted until $expectReset"
Check 'VS-DISP-LIMIT vendor-status codex exhausted' ([string]$st.vendors.codex.state) 'exhausted'
Check 'VS-DISP-LIMIT vendor-status reset_at parsed from the message' ([string]$st.vendors.codex.reset_at) $expectReset
Check 'VS-DISP-LIMIT Next-vendor: claude' (Get-DispField $r.Text 'Next-vendor') 'claude'
Check 'VS-DISP-LIMIT partial.patch saved' (Test-Path -LiteralPath (Join-Path (Get-DispRunDir $r.Text) 'partial.patch')) $true
Check 'VS-DISP-LIMIT Changed lists the partial file' ($r.Text -match '(?m)^- src/Partial\.cs: partial worker change') $true
$wt = New-DispWt $lim 'skip'
$r = Invoke-DispRun $lim $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-SKIP-EXHAUSTED Blocked before start' (Get-DispField $r.Text 'Summary') "vendor exhausted until $expectReset"
Check 'VS-DISP-SKIP-EXHAUSTED codex not started again' (@(Get-DispRecords $rec 'exec').Count) 1
$past = ([DateTimeOffset]::Now.AddMinutes(-1)).ToString("yyyy-MM-dd'T'HH:mm:sszzz", [Globalization.CultureInfo]::InvariantCulture)
Write-DispFile $lim.Main '.workflow/vendor-status.json' (@{ version = 1; vendors = @{ codex = @{ state = 'exhausted'; reset_at = $past; class = 'limit'; source = 'test' } } } | ConvertTo-Json -Depth 4)
$wt = New-DispWt $lim 'reset'
$r = Invoke-DispRun $lim $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-DISP-RESET after reset_at the dispatch runs (Done)' (Get-DispField $r.Text 'Status') 'Done'
Check 'VS-DISP-RESET codex started' (@(Get-DispRecords $rec 'exec').Count) 2

# ---- VS-DISP-LIMIT-WORDING-{later,dated,am,pm} (AC15): the other reset wordings of probe P-d -------------------
# "Try again later." -> now + cooldown_minutes; "Try again at Dec 18th, 2026 3:45 PM." (%b %-d<ord>, %Y %-I:%M %p,
# local) -> that date and time; "12:05 AM" / "12:05 PM" -> the next 00:05 / 12:05. The dated case is 3 days ahead, so
# it never goes stale. Each case starts with no vendor-status.json. The dispatcher picks "the next h:mm" when it parses,
# so am/pm accept the next occurrence as of the run's start or as of its end (the time may pass during the run).
$lw = New-DispMain 'limword' $null
$inv = [Globalization.CultureInfo]::InvariantCulture
$fmtAt = { param([DateTime]$T) ([DateTimeOffset]::new($T)).ToString("yyyy-MM-dd'T'HH:mm:sszzz", $inv) }
$nextAt = { param([int]$H, [int]$M, [DateTime]$Ref) $t = $Ref.Date.AddHours($H).AddMinutes($M); if ($t -le $Ref) { $t = $t.AddDays(1) }; $t }
$day = [DateTime]::Today.AddDays(3)
$ord = if (($day.Day % 100) -in 11..13) { 'th' } else { switch ($day.Day % 10) { 1 { 'st' } 2 { 'nd' } 3 { 'rd' } default { 'th' } } }
$dated = $day.ToString('MMM d', $inv) + $ord + ', ' + $day.ToString('yyyy', $inv) + ' 3:45 PM'
foreach ($c in @(
        @{ Name = 'later'; Reset = 'Try again later.' },
        @{ Name = 'dated'; Reset = "Try again at $dated."; At = $day.AddHours(15).AddMinutes(45) },
        @{ Name = 'am'; Reset = 'Try again at 12:05 AM.'; H = 0; M = 5 },
        @{ Name = 'pm'; Reset = 'Try again at 12:05 PM.'; H = 12; M = 5 })) {
    $n = "VS-DISP-LIMIT-WORDING-$($c.Name)"
    Remove-Item -LiteralPath (Join-Path $lw.Main '.workflow/vendor-status.json') -Force -ErrorAction SilentlyContinue
    $wt = New-DispWt $lw "limword-$($c.Name)"
    $before = [DateTimeOffset]::Now
    $r = Invoke-DispRun $lw $wt $null $null @{ FAKE_CODEX_MODE = 'limit'; FAKE_CODEX_LIMIT_RESET = $c.Reset }
    $after = [DateTimeOffset]::Now
    $st = Read-DispStatus $lw
    $resetText = [string]$st.vendors.codex.reset_at
    Check "$n Status: Blocked" (Get-DispField $r.Text 'Status') 'Blocked'
    Check "$n vendor-status codex exhausted (limit)" "$($st.vendors.codex.state)/$($st.vendors.codex.class)" 'exhausted/limit'
    if ($c.At) { Check "$n reset_at = that date and time (local)" $resetText (& $fmtAt $c.At) }
    elseif ($c.Contains('H')) {
        $expectBefore = & $fmtAt (& $nextAt $c.H $c.M $before.LocalDateTime)
        $expectAfter = & $fmtAt (& $nextAt $c.H $c.M $after.LocalDateTime)
        Check "$n reset_at = the next $($c.H.ToString('00')):$($c.M.ToString('00')) local" $resetText $(if ($resetText -eq $expectAfter) { $expectAfter } else { $expectBefore })
    }
    else {
        # reset_at is written to the second; the window is [start + 60 min, end + 60 min], 5 s slack either side.
        $lo = $before.AddMinutes(60).AddSeconds(-5)
        $hi = $after.AddMinutes(60).AddSeconds(5)
        $resetT = [DateTimeOffset]::MinValue
        $ok = [DateTimeOffset]::TryParse($resetText, [ref]$resetT) -and $resetT -ge $lo -and $resetT -le $hi
        Check "$n reset_at = now + cooldown_minutes.codex (60)" $(if ($ok) { 'in window' } else { "'$resetText' outside [$(& $fmtAt $lo.LocalDateTime), $(& $fmtAt $hi.LocalDateTime)]" }) 'in window'
    }
    Check "$n Summary: vendor exhausted until <reset_at>" (Get-DispField $r.Text 'Summary') "vendor exhausted until $(if ($resetText) { $resetText } else { '<no reset_at stored>' })"
}
Remove-Item -LiteralPath (Join-Path $lw.Main '.workflow/vendor-status.json') -Force -ErrorAction SilentlyContinue

# ---- VS-STATUS-KEEP (AC15): the later reset_at wins across states. A run that ends unavailable (now + 60 min) while
# another run set codex exhausted until later keeps that exhausted entry; an earlier one is replaced.
foreach ($c in @(@{ Name = 'later'; Hours = 3; Keep = $true }, @{ Name = 'earlier'; Hours = 0.1; Keep = $false })) {
    Remove-Item -LiteralPath (Join-Path $lim.Main '.workflow/vendor-status.json') -Force -ErrorAction SilentlyContinue
    $wt = New-DispWt $lim "keep-$($c.Name)"
    $r = Invoke-DispRun $lim $wt $null $null @{ FAKE_CODEX_MODE = 'unauth'; FAKE_CODEX_SLEEP = '8' } '0'
    $rid = [regex]::Match($r.Text, '(?m)^Running: (\S+)\s*$').Groups[1].Value
    Check "VS-STATUS-KEEP-$($c.Name) the run is live (exit 3)" $r.Code 3
    $other = ([DateTimeOffset]::Now.AddHours($c.Hours)).ToString("yyyy-MM-dd'T'HH:mm:sszzz", [Globalization.CultureInfo]::InvariantCulture)
    Write-DispFile $lim.Main '.workflow/vendor-status.json' (@{ version = 1; vendors = @{ codex = @{ state = 'exhausted'; reset_at = $other; class = 'limit'; source = 'run:other' } } } | ConvertTo-Json -Depth 4)
    $ra = Invoke-Disp $lim.Main @('-Attach', $rid, '-MaxWaitSec', '90') $null
    $st = Read-DispStatus $lim
    Check "VS-STATUS-KEEP-$($c.Name) the run itself reports vendor unavailable: auth" (Get-DispField $ra.Text 'Summary') 'vendor unavailable: auth'
    if ($c.Keep) { Check 'VS-STATUS-KEEP-later the later exhausted entry stays (state, class, reset_at)' "$($st.vendors.codex.state)/$($st.vendors.codex.class)/$($st.vendors.codex.reset_at)" "exhausted/limit/$other" }
    else { Check 'VS-STATUS-KEEP-earlier the earlier exhausted entry is replaced' "$($st.vendors.codex.state)/$($st.vendors.codex.class)/$($st.vendors.codex.reset_at -ne $other)" 'unavailable/auth/True' }
}

# ---- VS-DISP-UNAVAILABLE-{auth,network,server,start} (AC34) ----------------------------------------------------
$unav = New-DispMain 'unav' $null
foreach ($c in @(@{ Mode = 'unauth'; Class = 'auth'; Needs = 'run codex login' }, @{ Mode = 'network'; Class = 'network'; Needs = 'none' }, @{ Mode = 'server'; Class = 'server'; Needs = 'none' })) {
    $wt = New-DispWt $unav "unav-$($c.Class)"
    $r = Invoke-DispRun $unav $wt $null $null @{ FAKE_CODEX_MODE = $c.Mode }
    $st = Read-DispStatus $unav
    $resetT = [DateTimeOffset]::MinValue
    $resetMin = if ($st -and [DateTimeOffset]::TryParse([string]$st.vendors.codex.reset_at, [ref]$resetT)) { ($resetT - [DateTimeOffset]::Now).TotalMinutes } else { -1 }
    Check "VS-DISP-UNAVAILABLE-$($c.Class) Status: Blocked" (Get-DispField $r.Text 'Status') 'Blocked'
    Check "VS-DISP-UNAVAILABLE-$($c.Class) Summary" (Get-DispField $r.Text 'Summary') "vendor unavailable: $($c.Class)"
    Check "VS-DISP-UNAVAILABLE-$($c.Class) state unavailable" ([string]$st.vendors.codex.state) 'unavailable'
    Check "VS-DISP-UNAVAILABLE-$($c.Class) reset_at = now + cooldown" ($resetMin -gt 55 -and $resetMin -le 61) $true
    Check "VS-DISP-UNAVAILABLE-$($c.Class) Next-vendor: claude" (Get-DispField $r.Text 'Next-vendor') 'claude'
    Check "VS-DISP-UNAVAILABLE-$($c.Class) Needs main GD" (Get-DispField $r.Text 'Needs main GD') $c.Needs
    Check "VS-DISP-UNAVAILABLE-$($c.Class) no attempt counted" ((Get-DispField $r.Text 'Attempts') -match '^0 ') $true
    [void](Invoke-Disp $unav.Main @('-SetStatus', 'codex=ok') $null)
}
$nostart = New-DispMain 'nostart' { param($c) $c.vendors.codex.exe = (Join-Path $tmp 'no-such-dir/codex.exe') }
$wt = New-DispWt $nostart 'start'
$r = Invoke-DispRun $nostart $wt $null $null $null
$st = Read-DispStatus $nostart
Check 'VS-DISP-UNAVAILABLE-start Summary' (Get-DispField $r.Text 'Summary') 'vendor unavailable: start'
Check 'VS-DISP-UNAVAILABLE-start Needs main GD: install codex' (Get-DispField $r.Text 'Needs main GD') 'install codex'
Check 'VS-DISP-UNAVAILABLE-start state unavailable (start)' ("$($st.vendors.codex.state)/$($st.vendors.codex.class)") 'unavailable/start'

# ---- VS-STATUS-SET, VS-STATUS-OFF, VS-STATUS-RACE, VS-STATUS-JSON (AC15, AC23) ---------------------------------
$sm = New-DispMain 'status' $null
$r = Invoke-Disp $sm.Main @('-SetStatus', 'claude=saver') $null
$st = Read-DispStatus $sm
Check 'VS-STATUS-SET claude=saver exit 0' $r.Code 0
Check 'VS-STATUS-SET claude=saver written' ([string]$st.vendors.claude.state) 'saver'
$s = Invoke-Disp $sm.Main @('-Status') $null
Check 'VS-STATUS-SET -Status prints claude: saver' ($s.Text -match '(?m)^claude: saver\r?$') $true
Check 'VS-STATUS-SET -Status prints codex: ok' ($s.Text -match '(?m)^codex: ok\r?$') $true
$future = ([DateTimeOffset]::Now.AddHours(3)).ToString("yyyy-MM-dd'T'HH:mm:sszzz", [Globalization.CultureInfo]::InvariantCulture)
[void](Invoke-Disp $sm.Main @('-SetStatus', 'claude=stop', '-ResetAt', $future) $null)
$st = Read-DispStatus $sm
Check 'VS-STATUS-SET claude=stop -ResetAt stored' ("$($st.vendors.claude.state) $($st.vendors.claude.reset_at)") "stop $future"
$s = Invoke-Disp $sm.Main @('-Status') $null
Check 'VS-STATUS-SET -Status prints the reset time' ($s.Text -match ('(?m)^claude: stop until ' + [regex]::Escape($future))) $true
[void](Invoke-Disp $sm.Main @('-SetStatus', 'claude=ok') $null)
Check 'VS-STATUS-SET claude=ok' ([string](Read-DispStatus $sm).vendors.claude.state) 'ok'
foreach ($bad in 'codex=saver', 'claude=off', 'foo=ok', 'claude') {
    Check "VS-STATUS-SET -SetStatus $bad is a usage error (64)" (Invoke-Disp $sm.Main @('-SetStatus', $bad) $null).Code 64
}
$r = Invoke-Disp $sm.Main @('-SetStatus', 'codex=off', '-ResetAt', $future) $null
Check 'VS-STATUS-OFF codex=off -ResetAt is a usage error (64)' $r.Code 64
Check 'VS-STATUS-OFF usage error still prints a Failed envelope' (Get-DispField $r.Text 'Status') 'Failed'
[void](Invoke-Disp $sm.Main @('-SetStatus', 'codex=off') $null)
$st = Read-DispStatus $sm
Check 'VS-STATUS-OFF codex off, no reset_at' ("$($st.vendors.codex.state)|$($st.vendors.codex.reset_at)") 'off|'
Check 'VS-STATUS-OFF -Status prints codex: off' ((Invoke-Disp $sm.Main @('-Status') $null).Text -match '(?m)^codex: off\r?$') $true
$wt = New-DispWt $sm 'off'
$rec = New-DispRec 'off'
$r = Invoke-DispRun $sm $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-STATUS-OFF dispatch Blocked: vendor off' ("$(Get-DispField $r.Text 'Status')|$(Get-DispField $r.Text 'Summary')") 'Blocked|vendor off'
Check 'VS-STATUS-OFF codex never started' (@(Get-DispRecords $rec 'exec').Count + @(Get-DispRecords $rec 'login').Count) 0
[void](Invoke-Disp $sm.Main @('-SetStatus', 'codex=ok') $null)
$r = Invoke-DispRun $sm $wt $null $null @{ FAKE_CODEX_RECORD = $rec }
Check 'VS-STATUS-OFF codex=ok -> the dispatch runs (Done)' (Get-DispField $r.Text 'Status') 'Done'

# RACE: six concurrent writers, five rounds; each round the latest reset_at wins and the file stays valid JSON.
$fmt = { param($t) $t.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [Globalization.CultureInfo]::InvariantCulture) }
$smLock = Join-Path $sm.Main '.workflow/vendor-status.json.lock'
$raceBad = [Collections.Generic.List[string]]::new()
foreach ($round in 1..5) {
    [void](Invoke-Disp $sm.Main @('-SetStatus', 'claude=ok') $null)
    $baseT = [DateTimeOffset]::Now.AddDays($round)
    $procs = foreach ($h in 3, 6, 1, 5, 2, 4) {
        $psi = [Diagnostics.ProcessStartInfo]::new($shell)
        foreach ($x in @('-NoProfile', '-NonInteractive', '-File', $dispTool, '-SetStatus', 'claude=saver', '-ResetAt', (& $fmt $baseT.AddHours($h)))) { $psi.ArgumentList.Add($x) }
        $psi.WorkingDirectory = $sm.Main
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        [Diagnostics.Process]::Start($psi)
    }
    $codes = @(foreach ($p in $procs) { [void]$p.StandardOutput.ReadToEnd(); [void]$p.StandardError.ReadToEnd(); $p.WaitForExit(); $p.ExitCode })
    $st = $null
    try { $st = Read-DispStatus $sm } catch { }
    if (@($codes | Where-Object { $_ -ne 0 }).Count) { $raceBad.Add("round ${round}: exit codes $($codes -join ',')") }
    if ($null -eq $st) { $raceBad.Add("round ${round}: invalid JSON") }
    elseif ([string]$st.vendors.claude.reset_at -ne (& $fmt $baseT.AddHours(6))) { $raceBad.Add("round ${round}: reset_at $($st.vendors.claude.reset_at)") }
    if (Test-Path -LiteralPath $smLock) { $raceBad.Add("round ${round}: lock left behind") }
}
Check 'VS-STATUS-RACE 5 rounds of 6 writers: every exit 0, valid JSON, the later reset_at wins, no lock left' (Format-DispList $raceBad) 'none'
# The lock is the held handle: a leftover lock file nobody holds is taken at once (no age wait); a held one is
# waited on, then the writer fails and leaves it alone.
[IO.File]::WriteAllText($smLock, '', $dispUtf8)
$sw = [Diagnostics.Stopwatch]::StartNew()
$r = Invoke-Disp $sm.Main @('-SetStatus', 'claude=saver') $null
$sw.Stop()
Check 'VS-STATUS-RACE a leftover lock file with no holder is taken, then gone' "$($r.Code)|$([string](Read-DispStatus $sm).vendors.claude.state)|$(Test-Path -LiteralPath $smLock)" '0|saver|False'
Check 'VS-STATUS-RACE ... without waiting for the old 30 s stale age' ($sw.Elapsed.TotalSeconds -lt 20) $true
$held = [IO.FileStream]::new($smLock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
try {
    $r = Invoke-Disp $sm.Main @('-SetStatus', 'claude=ok') $null
    Check 'VS-STATUS-RACE a held lock: the writer fails (70) and writes nothing' "$($r.Code)|$([string](Read-DispStatus $sm).vendors.claude.state)" '70|saver'
    Check 'VS-STATUS-RACE a held lock is left alone' (Test-Path -LiteralPath $smLock) $true
}
finally { $held.Dispose() }
Check 'VS-STATUS-RACE the released lock is gone' (Test-Path -LiteralPath $smLock) $false
[void](Invoke-Disp $sm.Main @('-SetStatus', 'claude=ok') $null)

$j = Invoke-Disp $sm.Main @('-Status', '-Json') $null
$jsonOk = $false
try { $doc = $j.Text | ConvertFrom-Json -AsHashtable; $jsonOk = ($j.Code -eq 0 -and $doc.vendors.codex.state -eq 'ok' -and $doc.vendors.claude.state -eq 'ok') } catch { }
Check 'VS-STATUS-JSON -Status -Json prints vendor states as JSON' $jsonOk $true

$js = New-DispMain 'status-json' { param($c) $c.vendors['extra'] = @{} }
$cfg = Get-Content -Raw -LiteralPath (Join-Path $js.Main '.claude/vendors/vendors.json') | ConvertFrom-Json -AsHashtable
$statusRel = '.workflow/vendor-status.json'
$statusPath = Join-Path $js.Main $statusRel
$statusDoc = @{ version = 1; vendors = @{
        codex = @{ state = 'exhausted'; reset_at = $future; class = 'limit'; auto = $false; source = 'test' }
        claude = @{ state = 'unavailable'; reset_at = $past; class = 'server'; auto = $true; source = 'test' }
    } }
$statusText = $statusDoc | ConvertTo-Json -Depth 4
Write-DispFile $js.Main $statusRel $statusText
$j = Invoke-Disp $js.Main @('-Status', '-Json') $null
$doc = $j.Text | ConvertFrom-Json -AsHashtable -DateKind String
Check 'VS-STATUS-JSON exit 0' $j.Code 0
Check 'VS-STATUS-JSON version 1' $doc.version 1
Check 'VS-STATUS-JSON every configured vendor appears' (($doc.vendors.Keys | Sort-Object) -join ',') (($cfg.vendors.Keys | Sort-Object) -join ',')
Check 'VS-STATUS-JSON missing entry defaults to ok with null metadata' ($doc.vendors['extra'] | ConvertTo-Json -Compress) '{"state":"ok","reset_at":null,"class":null,"auto":null,"source":null}'
Check 'VS-STATUS-JSON future exhaustion keeps state and metadata' ($doc.vendors.codex | ConvertTo-Json -Compress) ('{"state":"exhausted","reset_at":"' + $future + '","class":"limit","auto":false,"source":"test"}')
Check 'VS-STATUS-JSON expired unavailability reads ok' $doc.vendors.claude.state 'ok'
Check 'VS-STATUS-JSON effective ok: reset_at and class null (as the text mode)' "$($null -eq $doc.vendors.claude.reset_at)|$($null -eq $doc.vendors.claude.class)|$($doc.vendors.claude.auto)|$($doc.vendors.claude.source)" 'True|True|True|test'
Check 'VS-STATUS-JSON reads status without modifying it' ([IO.File]::ReadAllText($statusPath) -ceq $statusText) $true

$statusDoc.vendors.codex.reset_at = $past
Write-DispFile $js.Main $statusRel ($statusDoc | ConvertTo-Json -Depth 4)
$j = Invoke-Disp $js.Main @('-Status', '-Json') $null
$doc = $j.Text | ConvertFrom-Json -AsHashtable -DateKind String
Check 'VS-STATUS-JSON expired exhaustion reads ok' $doc.vendors.codex.state 'ok'
Check 'VS-STATUS-JSON expired exhaustion: reset_at and class null' "$($null -eq $doc.vendors.codex.reset_at)|$($null -eq $doc.vendors.codex.class)" 'True|True'

$statusDoc.vendors.codex.state = 'off'
Write-DispFile $js.Main $statusRel ($statusDoc | ConvertTo-Json -Depth 4)
$j = Invoke-Disp $js.Main @('-Status', '-Json') $null
$doc = $j.Text | ConvertFrom-Json -AsHashtable -DateKind String
Check 'VS-STATUS-JSON off stays off past reset_at' $doc.vendors.codex.state 'off'
Check 'VS-STATUS-JSON off: reset_at null, class kept' "$($null -eq $doc.vendors.codex.reset_at)|$($doc.vendors.codex.class)" 'True|limit'

# ---- VS-ROUTE-* (AC37) -----------------------------------------------------------------------------------------
$rm = New-DispMain 'route' $null
function Get-DispRoute([string]$RoleName, [string]$StepName, [string]$SizeName = 'M', [string]$RiskName = 'no') {
    return ((Invoke-Disp $rm.Main @('-Route', '-Role', $RoleName, '-Step', $StepName, '-Size', $SizeName, '-Risk', $RiskName) $null).Text.Trim())
}
Check 'VS-ROUTE-default csharp-engineer serial -> codex at the sonnet tier' ((Get-DispRoute 'csharp-engineer' 'serial') -match '^Route: codex gpt-6\.2-sol/medium - core-impl chain') $true
Check 'VS-ROUTE-default netcode-engineer M -> codex, effort override xhigh' ((Get-DispRoute 'netcode-engineer' 'serial') -match '^Route: codex gpt-6\.2-sol/xhigh - ') $true
Check 'VS-ROUTE-netcodeL netcode-engineer L -> claude' ((Get-DispRoute 'netcode-engineer' 'serial' 'L') -match '^Route: claude - netcode-engineer at Size L') $true
Check 'VS-ROUTE-risk backend-engineer risk yes -> claude' ((Get-DispRoute 'backend-engineer' 'serial' 'M' 'yes') -match '^Route: claude - risk flag') $true
Check 'VS-ROUTE-risk backend-engineer risk no -> codex' ((Get-DispRoute 'backend-engineer' 'serial') -match '^Route: codex ') $true
Check 'VS-ROUTE-gate code-reviewer -> claude' ((Get-DispRoute 'code-reviewer' 'serial') -match '^Route: claude - gate agent') $true
Check 'VS-ROUTE-default Editor role (not in vendors.json) -> claude' ((Get-DispRoute 'playtest-tester' 'serial') -match '^Route: claude - ') $true
Check 'VS-ROUTE-fix fix step starts with claude' ((Get-DispRoute 'csharp-engineer' 'fix') -match '^Route: claude - fix-impl chain') $true
Check 'VS-ROUTE-framework framework step starts with claude' ((Get-DispRoute 'general-purpose' 'framework') -match '^Route: claude - framework-impl chain') $true
[void](Invoke-Disp $rm.Main @('-SetStatus', 'claude=saver') $null)
Check 'VS-ROUTE-saver fix step -> codex first' ((Get-DispRoute 'csharp-engineer' 'fix') -match '^Route: codex gpt-6\.2-sol/medium - fix-impl chain, claude saver') $true
Check 'VS-ROUTE-saver framework step -> codex (general-purpose tier sonnet)' ((Get-DispRoute 'general-purpose' 'framework') -match '^Route: codex gpt-6\.2-sol/medium - framework-impl chain, claude saver') $true
Check 'VS-ROUTE-saver risk rule still wins' ((Get-DispRoute 'backend-engineer' 'serial' 'M' 'yes') -match '^Route: claude - risk flag') $true
[void](Invoke-Disp $rm.Main @('-SetStatus', 'claude=stop') $null)
Check 'VS-ROUTE-stop -> Route: none - claude stop' (Get-DispRoute 'csharp-engineer' 'serial') 'Route: none - claude stop'
[void](Invoke-Disp $rm.Main @('-SetStatus', 'claude=ok') $null)
[void](Invoke-Disp $rm.Main @('-SetStatus', 'codex=off') $null)
Check 'VS-ROUTE-off codex off -> claude' ((Get-DispRoute 'csharp-engineer' 'serial') -match '^Route: claude - core-impl chain, codex off') $true
[void](Invoke-Disp $rm.Main @('-SetStatus', 'codex=ok') $null)
$soon = ([DateTimeOffset]::Now.AddHours(2)).ToString("yyyy-MM-dd'T'HH:mm:sszzz", [Globalization.CultureInfo]::InvariantCulture)
$doc = Read-DispStatus $rm
$doc.vendors['codex'] = @{ state = 'exhausted'; reset_at = $soon; class = 'limit'; source = 'test' }
Write-DispFile $rm.Main '.workflow/vendor-status.json' ($doc | ConvertTo-Json -Depth 5)
Check 'VS-ROUTE-exhausted codex exhausted -> claude, reason names the reset' ((Get-DispRoute 'csharp-engineer' 'serial') -match ('^Route: claude - core-impl chain, codex exhausted until ' + [regex]::Escape($soon))) $true
Check 'VS-ROUTE-usage missing -Size is a usage error (64)' (Invoke-Disp $rm.Main @('-Route', '-Role', 'csharp-engineer', '-Step', 'serial', '-Risk', 'no') $null).Code 64
Check 'VS-DISP-USAGE no mode is a usage error (64)' (Invoke-Disp $rm.Main @() $null).Code 64
