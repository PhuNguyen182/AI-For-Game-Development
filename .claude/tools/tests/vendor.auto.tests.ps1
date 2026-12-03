# VS part: the auto saver toggle (AC38, D-011): dispatch-external.ps1 -SetAuto on|off and hooks/statusline.ps1.
# Dot-sourced by vendor.tests.ps1: uses its Check, Observe, New-Repo, Join-Output, $tmp, $shell, $layer, $repoRoot.
# Every case runs in throwaway main checkouts under $tmp with a fake home folder; never this checkout's settings,
# never the real home folder. Statusline input is shaped per probe P-c (rate_limits.five_hour / seven_day).

$autoTool = Join-Path $layer 'tools/dispatch-external.ps1'
$autoUtf8 = [Text.UTF8Encoding]::new($false)
$autoDot = [string][char]0x00B7
$autoInv = [Globalization.CultureInfo]::InvariantCulture

$autoHome = Join-Path $tmp 'auto-home'
New-Item -ItemType Directory -Force (Join-Path $autoHome '.claude') | Out-Null
$autoHomeSettings = Join-Path $autoHome '.claude/settings.json'
[IO.File]::WriteAllText($autoHomeSettings, "{`n  `"statusLine`": { `"type`": `"command`", `"command`": `"echo personal`" }`n}`n", $autoUtf8)

function Get-AutoHash([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 'absent' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}
$autoRealLocal = Join-Path $repoRoot '.claude/settings.local.json'
$autoRealLocalHash = Get-AutoHash $autoRealLocal
$autoRealShared = Join-Path $repoRoot '.claude/settings.json'
$autoRealSharedHash = Get-AutoHash $autoRealShared

function Write-AutoFile([string]$Root, [string]$Rel, [string]$Text) {
    $full = Join-Path $Root $Rel
    $dir = Split-Path $full -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    [IO.File]::WriteAllText($full, $Text, $autoUtf8)
}

# A main checkout holding the statusline (with common.ps1 and the secret patterns it loads), vendors.json and a
# tracked .claude/settings.json; .claude/settings.local.json is ignored unless $TrackLocal.
function New-AutoMain([string]$Name, $LocalText, [switch]$TrackLocal) {
    $main = New-Repo (Join-Path $tmp "auto-$Name")
    $ignore = ".workflow/vendor-status.json*`n"
    if (-not $TrackLocal) { $ignore = ".claude/settings.local.json`n" + $ignore }
    Write-AutoFile $main '.gitignore' $ignore
    Write-AutoFile $main '.claude/settings.json' "{`n  `"permissions`": { `"allow`": [`"Bash(git status)`"] }`n}`n"
    New-Item -ItemType Directory -Force (Join-Path $main '.claude/hooks'), (Join-Path $main '.claude/vendors') | Out-Null
    foreach ($f in 'statusline.ps1', 'common.ps1', 'secret-patterns.txt') {
        Copy-Item -LiteralPath (Join-Path $layer "hooks/$f") -Destination (Join-Path $main ".claude/hooks/$f")
    }
    Copy-Item -LiteralPath (Join-Path $layer 'vendors/vendors.json') -Destination (Join-Path $main '.claude/vendors/vendors.json')
    if ($null -ne $LocalText) { Write-AutoFile $main '.claude/settings.local.json' $LocalText }
    git -C $main add -A 2>&1 | Out-Null
    if ($TrackLocal) { git -C $main add -f -- .claude/settings.local.json 2>&1 | Out-Null }
    git -C $main commit -q -m 'fixture' 2>&1 | Out-Null
    return $main
}

function Start-AutoProc([string]$Exe, [string[]]$ArgList, [string]$Cwd, [string]$Stdin) {
    $psi = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($a in $ArgList) { $psi.ArgumentList.Add([string]$a) }
    $psi.WorkingDirectory = $Cwd
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $autoUtf8
    $psi.StandardErrorEncoding = $autoUtf8
    $psi.Environment['USERPROFILE'] = $autoHome
    $psi.Environment['HOME'] = $autoHome
    # A host started with -ExecutionPolicy passes it on in this variable; without it the child sees the machine's
    # own policy (Windows PowerShell 5.1: Restricted when every scope is Undefined), whoever runs the suite.
    [void]$psi.Environment.Remove('PSExecutionPolicyPreference')
    $p = [Diagnostics.Process]::Start($psi)
    if ($Stdin) {
        $bytes = $autoUtf8.GetBytes($Stdin)
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    }
    $p.StandardInput.Close()
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(120000)) { try { $p.Kill($true) } catch { }; return [pscustomobject]@{ Code = -1; Text = 'TIMEOUT'; Err = '' } }
    $p.WaitForExit()
    return [pscustomobject]@{ Code = $p.ExitCode; Text = $o.Result; Err = $e.Result }
}

function Invoke-AutoTool([string]$Main, [string[]]$ToolArgs) {
    return (Start-AutoProc $shell (@('-NoProfile', '-NonInteractive', '-File', $autoTool) + $ToolArgs) $Main $null)
}
# The flags -SetAuto on writes into the statusLine command (Bypass on Windows), plus -NonInteractive.
$autoPolicyArgs = @()
if ($IsWindows) { $autoPolicyArgs = @('-ExecutionPolicy', 'Bypass') }
function Invoke-AutoLine([string]$Main, [string]$Stdin, [string]$Exe = $shell) {
    $r = Start-AutoProc $Exe (@('-NoProfile', '-NonInteractive') + $autoPolicyArgs + @('-File', (Join-Path $Main '.claude/hooks/statusline.ps1'))) $Main $Stdin
    $r | Add-Member -NotePropertyName Line -NotePropertyValue ($r.Text -replace '\r?\n$', '')
    return $r
}

# Statusline stdin per P-c; a $null percentage drops that window, -NoLimits drops rate_limits.
function New-AutoInput($Five, $Week, [long]$FiveReset = 0, [long]$WeekReset = 0, [switch]$NoLimits) {
    $in = [ordered]@{
        session_id = 'auto-test'; model = [ordered]@{ id = 'claude-opus-5-5'; display_name = 'Opus' }
        workspace = [ordered]@{ current_dir = 'C:/x'; project_dir = 'C:/x' }; version = '2.1.0'
    }
    if (-not $NoLimits) {
        $rl = [ordered]@{}
        if ($null -ne $Five) { $rl.five_hour = [ordered]@{ used_percentage = $Five; resets_at = $FiveReset } }
        if ($null -ne $Week) { $rl.seven_day = [ordered]@{ used_percentage = $Week; resets_at = $WeekReset } }
        $in.rate_limits = $rl
    }
    return ($in | ConvertTo-Json -Depth 5 -Compress)
}
function Format-AutoReset([long]$Epoch) {
    return [DateTimeOffset]::FromUnixTimeSeconds($Epoch).ToLocalTime().ToString("yyyy-MM-dd'T'HH:mm:sszzz", $autoInv)
}

function Get-AutoStatusPath([string]$Main) { return (Join-Path $Main '.workflow/vendor-status.json') }
function Read-AutoStatus([string]$Main) {
    $p = Get-AutoStatusPath $Main
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return (Get-Content -Raw -LiteralPath $p | ConvertFrom-Json -AsHashtable -DateKind String)
}
function Read-AutoLocal([string]$Main) {
    return (Get-Content -Raw -LiteralPath (Join-Path $Main '.claude/settings.local.json') | ConvertFrom-Json -AsHashtable -DateKind String)
}
function Get-AutoBytes([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 'absent' }
    return [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path))
}
function Get-AutoField([string]$Text, [string]$Label) {
    $m = [regex]::Match($Text, '(?m)^' + [regex]::Escape($Label) + ': (.*?)\r?$')
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

$autoNow = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$autoFiveReset = $autoNow + 3600
$autoWeekReset = $autoNow + 4 * 86400
$autoPolicyText = ''
if ($IsWindows) { $autoPolicyText = ' -ExecutionPolicy Bypass' }
$autoOurCmd = '^"[^"]+/pwsh(\.exe)?" -NoProfile' + [regex]::Escape($autoPolicyText) + ' -File \.claude/hooks/statusline\.ps1$'
$autoLocalText = "{`n  `"permissions`": {`n    `"allow`": [`"Bash(pwsh -NoProfile -File .claude/tools/x.ps1)`"],`n    `"deny`": []`n  },`n  `"env`": { `"FOO`": `"bar`" },`n  `"enableAllProjectMcpServers`": false`n}`n"

# ---- VS-AUTO-off-default: nothing on until -SetAuto on ----------------------------------------------------------
$m1 = New-AutoMain 'off-default' $null
$r = Invoke-AutoLine $m1 (New-AutoInput 75 20 $autoFiveReset $autoWeekReset)
Check 'VS-AUTO-off-default statusline exits 0' $r.Code 0
Check 'VS-AUTO-off-default statusline prints the line' $r.Line "Opus $autoDot 5h 75% $autoDot week 20% $autoDot ok"
Check 'VS-AUTO-off-default no vendor-status.json written' (Test-Path -LiteralPath (Get-AutoStatusPath $m1)) $false
Check 'VS-AUTO-off-default no settings.local.json written' (Test-Path -LiteralPath (Join-Path $m1 '.claude/settings.local.json')) $false
[void](Invoke-AutoTool $m1 @('-SetStatus', 'claude=saver'))
$before = Get-AutoBytes (Get-AutoStatusPath $m1)
$r = Invoke-AutoLine $m1 (New-AutoInput 95 95 $autoFiveReset $autoWeekReset)
Check 'VS-AUTO-off-default auto false: statusline writes nothing at 95%' (Get-AutoBytes (Get-AutoStatusPath $m1)) $before
Check 'VS-AUTO-off-default auto false: statusline shows the manual state' $r.Line "Opus $autoDot 5h 95% $autoDot week 95% $autoDot saver"
Check 'VS-AUTO-off-default -SetStatus claude=ok still allowed' (Invoke-AutoTool $m1 @('-SetStatus', 'claude=ok')).Code 0

# ---- VS-AUTO-on --------------------------------------------------------------------------------------------------
$m2 = New-AutoMain 'on' $autoLocalText
$localPath2 = Join-Path $m2 '.claude/settings.local.json'
$sharedHash2 = Get-AutoHash (Join-Path $m2 '.claude/settings.json')
$homeHash = Get-AutoHash $autoHomeSettings
$r = Invoke-AutoTool $m2 @('-SetAuto', 'on')
Check 'VS-AUTO-on exit 0' $r.Code 0
Check 'VS-AUTO-on prints auto: on' (Get-AutoField $r.Text 'auto') 'on'
$loc = Read-AutoLocal $m2
$orig = $autoLocalText | ConvertFrom-Json -AsHashtable
Check 'VS-AUTO-on statusLine type command' ([string]$loc.statusLine.type) 'command'
Check 'VS-AUTO-on statusLine runs pwsh -NoProfile [-ExecutionPolicy Bypass on Windows] -File .claude/hooks/statusline.ps1' ([string]$loc.statusLine.command -cmatch $autoOurCmd) $true
$autoExe = [regex]::Match([string]$loc.statusLine.command, '^"([^"]+)"').Groups[1].Value
Check 'VS-AUTO-on statusLine names an existing pwsh' ($autoExe -and (Test-Path -LiteralPath $autoExe -PathType Leaf)) $true
# The command exactly as written (its flags after the quoted exe, the script path relative to the main checkout).
$autoCmdArgs = @(([string]$loc.statusLine.command).Substring($autoExe.Length + 2).Trim() -split ' ')
$r = Start-AutoProc $autoExe $autoCmdArgs $m2 (New-AutoInput 30 20 $autoFiveReset $autoWeekReset)
Check 'VS-AUTO-on the written statusLine command runs from the main checkout' "$($r.Code)|$($r.Text -replace '\r?\n$', '')|$($r.Err)" "0|Opus $autoDot 5h 30% $autoDot week 20% $autoDot ok|"
Check 'VS-AUTO-on statusLine holds only type and command' (@($loc.statusLine.Keys).Count) 2
$same = $true
foreach ($k in $orig.Keys) { if ((ConvertTo-Json $orig[$k] -Depth 10 -Compress) -cne (ConvertTo-Json $loc[$k] -Depth 10 -Compress)) { $same = $false } }
Check 'VS-AUTO-on every other key kept' ($same -and @($loc.Keys).Count -eq @($orig.Keys).Count + 1) $true
Check 'VS-AUTO-on other keys byte-equal (text minus the inserted member)' (([IO.File]::ReadAllText($localPath2, $autoUtf8)) -replace '\n  "statusLine": \{[^\n]*\},', '') $autoLocalText
Check 'VS-AUTO-on claude.auto true' ((Read-AutoStatus $m2).vendors.claude.auto) $true
Check 'VS-AUTO-on .claude/settings.json untouched' (Get-AutoHash (Join-Path $m2 '.claude/settings.json')) $sharedHash2
Check 'VS-AUTO-on ~/.claude/settings.json untouched' (Get-AutoHash $autoHomeSettings) $homeHash
Check 'VS-AUTO-on no temp or lock file left' (@(Get-ChildItem -LiteralPath (Join-Path $m2 '.claude'), (Join-Path $m2 '.workflow') -File | Where-Object { $_.Name -match '\.(tmp|lock)$' }).Count) 0
$onBytes = Get-AutoBytes $localPath2
$r = Invoke-AutoTool $m2 @('-SetAuto', 'on')
Check 'VS-AUTO-on again: exit 0, file unchanged' "$($r.Code)|$((Get-AutoBytes $localPath2) -eq $onBytes)" '0|True'
Check 'VS-AUTO-on git status shows nothing (the file is ignored)' (Join-Output (git -C $m2 status --porcelain 2>$null)) ''
Check 'VS-AUTO-on -SetAuto bogus is a usage error (64)' (Invoke-AutoTool $m2 @('-SetAuto', 'maybe')).Code 64

$m3 = New-AutoMain 'on-fresh' $null
$r = Invoke-AutoTool $m3 @('-SetAuto', 'on')
$loc3 = Read-AutoLocal $m3
Check 'VS-AUTO-on fresh: settings.local.json created with only statusLine' "$($r.Code)|$(@($loc3.Keys) -join ',')" '0|statusLine'

# ---- VS-AUTO-statusline-writes (derive, per P-c) -----------------------------------------------------------------
$st2 = Get-AutoStatusPath $m2
$r = Invoke-AutoLine $m2 (New-AutoInput 75 20 $autoFiveReset $autoWeekReset)
$c = (Read-AutoStatus $m2).vendors.claude
Check 'VS-AUTO-statusline-writes 75% prints saver' $r.Line "Opus $autoDot 5h 75% $autoDot week 20% $autoDot saver"
Check 'VS-AUTO-statusline-writes 75% -> saver, used_pct 75, 5 h reset' "$($c.state)|$($c.used_pct)|$($c.reset_at)|$($c.auto)" "saver|75|$(Format-AutoReset $autoFiveReset)|True"
$r = Invoke-AutoLine $m2 (New-AutoInput 50 92 $autoFiveReset $autoWeekReset)
$c = (Read-AutoStatus $m2).vendors.claude
Check 'VS-AUTO-statusline-writes 92% weekly -> stop, used_pct 92, weekly reset' "$($c.state)|$($c.used_pct)|$($c.reset_at)" "stop|92|$(Format-AutoReset $autoWeekReset)"
Check 'VS-AUTO-statusline-writes 92% prints stop' ($r.Line.EndsWith("$autoDot stop")) $true
Check 'VS-AUTO-statusline-writes -Status reads the derived state' ((Invoke-AutoTool $m2 @('-Status')).Text -match '(?m)^claude: stop until ') $true
$r = Invoke-AutoLine $m2 (New-AutoInput $null 80 0 $autoWeekReset)
$c = (Read-AutoStatus $m2).vendors.claude
Check 'VS-AUTO-statusline-writes weekly only 80% -> saver' "$($c.state)|$($c.used_pct)|$($r.Line)" "saver|80|Opus $autoDot 5h - $autoDot week 80% $autoDot saver"
$r = Invoke-AutoLine $m2 (New-AutoInput 69.96 12 $autoFiveReset $autoWeekReset)
$c = (Read-AutoStatus $m2).vendors.claude
Check 'VS-AUTO-statusline-writes 69.96% -> ok, no reset_at' "$($c.state)|$($c.used_pct)|$($c.reset_at)" 'ok|70|'
$before = Get-AutoBytes $st2
[void](Invoke-AutoLine $m2 (New-AutoInput 69.96 12 $autoFiveReset $autoWeekReset))
Check 'VS-AUTO-statusline-writes the same value is not rewritten' (Get-AutoBytes $st2) $before
$r = Invoke-AutoLine $m2 (New-AutoInput $null $null -NoLimits)
Check 'VS-AUTO-statusline-writes absent fields -> no write' (Get-AutoBytes $st2) $before
Check 'VS-AUTO-statusline-writes absent fields print -' $r.Line "Opus $autoDot 5h - $autoDot week - $autoDot ok"
$r = Invoke-AutoLine $m2 '{"model": {"display_name": "Opus"}, "rate_limits": {"five_hour": {"used_percentage": "abc"}, "seven_day": null}}'
Check 'VS-AUTO-statusline-writes non-numeric fields -> no write' "$($r.Code)|$((Get-AutoBytes $st2) -eq $before)" '0|True'
$r = Invoke-AutoLine $m2 '{not json'
Check 'VS-AUTO-statusline-writes malformed stdin: exit 0, line printed, no write' "$($r.Code)|$($r.Line)|$((Get-AutoBytes $st2) -eq $before)" "0|- $autoDot 5h - $autoDot week - $autoDot ok|True"
$r = Invoke-AutoLine $m2 ''
Check 'VS-AUTO-statusline-writes empty stdin: exit 0, no write' "$($r.Code)|$((Get-AutoBytes $st2) -eq $before)" '0|True'
# The lock is a held handle (dispatch-external.ps1 Open-LockFile): an open FileShare.None stream blocks the write.
$lock2 = "$st2.lock"
$held2 = [IO.FileStream]::new($lock2, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
try {
    $r = Invoke-AutoLine $m2 (New-AutoInput 95 10 $autoFiveReset $autoWeekReset)
    Check 'VS-AUTO-statusline-writes lock held: no write, state shown as -, exit 0' "$($r.Code)|$((Get-AutoBytes $st2) -eq $before)|$($r.Line.EndsWith("$autoDot -"))" '0|True|True'
    Check 'VS-AUTO-statusline-writes lock held: the other writer''s lock is left alone' (Test-Path -LiteralPath $lock2) $true
}
finally { $held2.Dispose() }
# A leftover lock file nobody holds (a dead holder) is taken at once and goes with the write; no age-based steal.
[IO.File]::WriteAllText($lock2, '', $autoUtf8)
$r = Invoke-AutoLine $m2 (New-AutoInput 95 10 $autoFiveReset $autoWeekReset)
Check 'VS-AUTO-statusline-writes leftover lock with no holder: taken, written, gone' "$($r.Code)|$([string](Read-AutoStatus $m2).vendors.claude.state)|$(Test-Path -LiteralPath $lock2)" '0|stop|False'
[void](Invoke-AutoLine $m2 (New-AutoInput 69.96 12 $autoFiveReset $autoWeekReset))
[void](Invoke-AutoTool $m2 @('-SetStatus', 'codex=off'))
[void](Invoke-AutoLine $m2 (New-AutoInput 95 10 $autoFiveReset $autoWeekReset))
$d = Read-AutoStatus $m2
Check 'VS-AUTO-statusline-writes keeps the codex entry' "$($d.vendors.claude.state)|$($d.vendors.codex.state)" 'stop|off'
Check 'VS-AUTO-statusline-writes no temp or lock file left' (@(Get-ChildItem -LiteralPath (Join-Path $m2 '.workflow') -File | Where-Object { $_.Name -match '\.(tmp|lock)$' }).Count) 0
[void](Invoke-AutoTool $m2 @('-SetStatus', 'codex=ok'))
$ps51 = Get-Command powershell.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($ps51) {
    $r = Invoke-AutoLine $m2 (New-AutoInput 40 91 $autoFiveReset $autoWeekReset) $ps51.Source
    $c = (Read-AutoStatus $m2).vendors.claude
    Check 'VS-AUTO-statusline-writes Windows PowerShell 5.1: line and write' "$($r.Code)|$($r.Line)|$($c.state)|$($c.used_pct)|$($r.Err.Trim())" "0|Opus $autoDot 5h 40% $autoDot week 91% $autoDot stop|stop|91|"
    Check 'VS-AUTO-statusline-writes Windows PowerShell 5.1: the dispatcher still reads the file' ((Invoke-AutoTool $m2 @('-Status')).Text -match '(?m)^codex: ok\r?$') $true
}
else { Observe 'VS-AUTO-statusline-writes Windows PowerShell 5.1' 'skipped: powershell.exe not found' }

# ---- VS-AUTO-manual-refused --------------------------------------------------------------------------------------
$stateBefore = [string](Read-AutoStatus $m2).vendors.claude.state
$r = Invoke-AutoTool $m2 @('-SetStatus', 'claude=ok')
Check 'VS-AUTO-manual-refused -SetStatus claude=ok while auto on is refused (64)' "$($r.Code)|$(Get-AutoField $r.Text 'Status')" '64|Failed'
Check 'VS-AUTO-manual-refused claude state unchanged' ([string](Read-AutoStatus $m2).vendors.claude.state) $stateBefore
Check 'VS-AUTO-manual-refused -SetStatus codex=off still allowed' (Invoke-AutoTool $m2 @('-SetStatus', 'codex=off')).Code 0
[void](Invoke-AutoTool $m2 @('-SetStatus', 'codex=ok'))

# ---- VS-AUTO-refuse-existing -------------------------------------------------------------------------------------
$foreign = "{`n  `"statusLine`": { `"type`": `"command`", `"command`": `"~/.claude/my-status.sh`" },`n  `"env`": {}`n}`n"
$m4 = New-AutoMain 'refuse' $foreign
$localPath4 = Join-Path $m4 '.claude/settings.local.json'
$b4 = Get-AutoBytes $localPath4
$r = Invoke-AutoTool $m4 @('-SetAuto', 'on')
Check 'VS-AUTO-refuse-existing foreign statusLine -> refused (64)' "$($r.Code)|$(Get-AutoField $r.Text 'Status')" '64|Failed'
Check 'VS-AUTO-refuse-existing message names the existing key' ($r.Text -match 'already has a statusLine key') $true
Check 'VS-AUTO-refuse-existing file unchanged' (Get-AutoBytes $localPath4) $b4
Check 'VS-AUTO-refuse-existing claude.auto not set' (Test-Path -LiteralPath (Get-AutoStatusPath $m4)) $false
$ourCmd = '"' + ($shell -replace '\\', '/') + '" -NoProfile' + $autoPolicyText + ' -File .claude/hooks/statusline.ps1'
$lookalike = '{"statusLine": {"type": "command", "command": ' + (ConvertTo-Json $ourCmd) + ', "padding": 0}}'
Write-AutoFile $m4 '.claude/settings.local.json' $lookalike
$r = Invoke-AutoTool $m4 @('-SetAuto', 'on')
Check 'VS-AUTO-refuse-existing a lookalike with an extra key is not ours -> refused' "$($r.Code)|$([IO.File]::ReadAllText($localPath4, $autoUtf8) -ceq $lookalike)" '64|True'
Write-AutoFile $m4 '.claude/settings.local.json' '{"a": 1,}'
$r = Invoke-AutoTool $m4 @('-SetAuto', 'on')
Check 'VS-AUTO-refuse-existing a file that is not plain JSON -> refused, unchanged' "$($r.Code)|$([IO.File]::ReadAllText($localPath4, $autoUtf8))" '64|{"a": 1,}'
Write-AutoFile $m4 '.claude/settings.local.json' "{ // personal`n}"
$r = Invoke-AutoTool $m4 @('-SetAuto', 'on')
Check 'VS-AUTO-refuse-existing a commented file -> refused, unchanged' "$($r.Code)|$([IO.File]::ReadAllText($localPath4, $autoUtf8))" "64|{ // personal`n}"
Write-AutoFile $m4 '.claude/settings.local.json' ''
$r = Invoke-AutoTool $m4 @('-SetAuto', 'on')
Check 'VS-AUTO-refuse-existing an empty file -> refused, unchanged' "$($r.Code)|$([IO.File]::ReadAllText($localPath4, $autoUtf8))" '64|'
$m5 = New-AutoMain 'tracked' '{ "env": {} }' -TrackLocal
$r = Invoke-AutoTool $m5 @('-SetAuto', 'on')
Check 'VS-AUTO-refuse-existing a tracked settings.local.json -> refused, unchanged' "$($r.Code)|$([IO.File]::ReadAllText((Join-Path $m5 '.claude/settings.local.json'), $autoUtf8))" '64|{ "env": {} }'

# ---- VS-AUTO-off -------------------------------------------------------------------------------------------------
$r = Invoke-AutoTool $m2 @('-SetAuto', 'off')
Check 'VS-AUTO-off exit 0' $r.Code 0
Check 'VS-AUTO-off file byte-equal to before -SetAuto on' ([IO.File]::ReadAllText($localPath2, $autoUtf8)) $autoLocalText
Check 'VS-AUTO-off claude.auto false' ((Read-AutoStatus $m2).vendors.claude.auto) $false
$before = Get-AutoBytes $st2
$r = Invoke-AutoLine $m2 (New-AutoInput 10 10 $autoFiveReset $autoWeekReset)
Check 'VS-AUTO-off statusline writes nothing afterwards' "$($r.Code)|$((Get-AutoBytes $st2) -eq $before)" '0|True'
Check 'VS-AUTO-off -SetStatus claude=ok allowed again' (Invoke-AutoTool $m2 @('-SetStatus', 'claude=ok')).Code 0
$r = Invoke-AutoTool $m2 @('-SetAuto', 'off')
Check 'VS-AUTO-off again: exit 0, file unchanged' "$($r.Code)|$([IO.File]::ReadAllText($localPath2, $autoUtf8) -ceq $autoLocalText)" '0|True'
Check 'VS-AUTO-off .claude/settings.json and ~/.claude/settings.json untouched' "$(Get-AutoHash (Join-Path $m2 '.claude/settings.json'))|$(Get-AutoHash $autoHomeSettings)" "$sharedHash2|$homeHash"
Write-AutoFile $m4 '.claude/settings.local.json' $foreign
$r = Invoke-AutoTool $m4 @('-SetAuto', 'off')
Check 'VS-AUTO-off a foreign statusLine is left alone' "$($r.Code)|$((Get-AutoBytes $localPath4) -eq $b4)" '0|True'
$r = Invoke-AutoTool $m3 @('-SetAuto', 'off')
Check 'VS-AUTO-off fresh file: only the key removed' "$($r.Code)|$([IO.File]::ReadAllText((Join-Path $m3 '.claude/settings.local.json'), $autoUtf8))" "0|{`n}`n"
# Byte round trips: BOM + CRLF + compact, an empty object, and our key moved last by hand.
$cases = [ordered]@{
    'bom-crlf-compact' = ([byte[]](0xEF, 0xBB, 0xBF) + $autoUtf8.GetBytes("{`"a`":1,`"b`":[1,{`"c`":`"x\`"y`"}]}`r`n"))
    'empty-object'     = $autoUtf8.GetBytes('{}')
}
foreach ($name in $cases.Keys) {
    [IO.File]::WriteAllBytes((Join-Path $m3 '.claude/settings.local.json'), $cases[$name])
    $r1 = Invoke-AutoTool $m3 @('-SetAuto', 'on')
    $mid = Read-AutoLocal $m3
    $r2 = Invoke-AutoTool $m3 @('-SetAuto', 'off')
    $after = [IO.File]::ReadAllBytes((Join-Path $m3 '.claude/settings.local.json'))
    Check "VS-AUTO-off round trip ${name}: on adds the key, off gives back the same bytes" "$($r1.Code)|$($r2.Code)|$([string]$mid.statusLine.command -cmatch $autoOurCmd)|$([Convert]::ToBase64String($after) -eq [Convert]::ToBase64String($cases[$name]))" '0|0|True|True'
}
$lastText = "{`n  `"env`": {},`n  `"statusLine`": {`"type`":`"command`",`"command`":" + (ConvertTo-Json $ourCmd) + "}`n}`n"
Write-AutoFile $m3 '.claude/settings.local.json' $lastText
$r = Invoke-AutoTool $m3 @('-SetAuto', 'off')
Check 'VS-AUTO-off our key moved last by hand: removed, rest kept' "$($r.Code)|$([IO.File]::ReadAllText((Join-Path $m3 '.claude/settings.local.json'), $autoUtf8))" "0|{`n  `"env`": {}`n}`n"

Check 'VS-AUTO this checkout''s .claude/settings.local.json untouched' (Get-AutoHash $autoRealLocal) $autoRealLocalHash
Check 'VS-AUTO this checkout''s .claude/settings.json untouched' (Get-AutoHash $autoRealShared) $autoRealSharedHash
