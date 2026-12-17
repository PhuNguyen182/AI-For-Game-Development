<#
.SYNOPSIS
Claude Code status line of the auto saver toggle (D-011). Prints one line:
`<model> <dot> 5h <x>% <dot> week <y>% <dot> <ok|saver|stop>`; an absent field prints `-`.

.DESCRIPTION
Installed only by `dispatch-external.ps1 -SetAuto on`, as the statusLine key of the untracked
.claude/settings.local.json of the main checkout; never reads or writes any settings file itself.
Reads the statusline JSON on stdin: model.display_name, rate_limits.five_hour.used_percentage/resets_at and
rate_limits.seven_day.used_percentage/resets_at (resets_at in epoch seconds; Pro/Max only, after the first API
response; each may be absent).
Writes only when <main>/.workflow/vendor-status.json has claude.auto true and at least one window is present:
claude.used_pct = the larger window, state `stop` at >= claude_saver.stop_pct, `saver` at >= claude_saver.enter_pct
(.claude/vendors/vendors.json of <main>), else `ok`; reset_at = that window's resets_at (none for `ok`). The write
follows dispatch-external.ps1's status-file contract: the lock is <file>.lock held open with FileShare.None
(DeleteOnClose on Windows; a dead holder releases it with its handle, no age-based steal), the document re-read under
the lock, vendors sorted by name, temp file then rename, UTF-8 without BOM. It never waits more than 0.5 s for the
lock and skips the write when the value is unchanged.
Never blocks the UI and never throws to it: any error prints the line with `-` as the state, writes nothing, exit 0.
ASCII source; runs on Windows PowerShell 5.1 and PowerShell 7.
#>
$ErrorActionPreference = 'Stop'
$Dot = [string][char]0x00B7
$Utf8 = New-Object Text.UTF8Encoding $false
$Inv = [Globalization.CultureInfo]::InvariantCulture
try { [Console]::OutputEncoding = $Utf8 } catch { }
$JsonDateKind = $false
try { $JsonDateKind = (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind') } catch { }

# PowerShell 7 turns ISO date strings into DateTime unless -DateKind String; 5.1 keeps them as strings.
function ConvertFrom-JsonText([string]$Text) {
    if ($JsonDateKind) { return ($Text | ConvertFrom-Json -DateKind String) }
    return ($Text | ConvertFrom-Json)
}

function Get-Prop($Obj, [string]$Name) {
    if ($null -eq $Obj -or $Obj -is [string] -or $Obj -is [ValueType]) { return $null }
    if ($Obj -is [Collections.IDictionary]) { if ($Obj.Contains($Name)) { return $Obj[$Name] }; return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function ConvertTo-Number($Value) {
    if ($null -eq $Value -or $Value -is [bool]) { return $null }
    $d = 0.0
    $text = [string]::Format($Inv, '{0}', $Value)
    if (-not [double]::TryParse($text, [Globalization.NumberStyles]::Float, $Inv, [ref]$d)) { return $null }
    if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $null }
    return $d
}

function Get-WindowPct($Window) {
    $d = ConvertTo-Number (Get-Prop $Window 'used_percentage')
    if ($null -eq $d -or $d -lt 0 -or $d -gt 1000) { return $null }
    return $d
}

function Format-Time([DateTimeOffset]$Time) {
    return $Time.ToLocalTime().ToString("yyyy-MM-dd'T'HH:mm:sszzz", $Inv)
}

# resets_at: epoch seconds (P-c); an ISO string is accepted too. Anything else reads as absent.
function Get-WindowReset($Window) {
    $v = Get-Prop $Window 'resets_at'
    $d = ConvertTo-Number $v
    if ($null -ne $d) {
        if ($d -le 0 -or $d -gt 253402300799) { return $null }
        return (Format-Time ([DateTimeOffset]::FromUnixTimeSeconds([long][math]::Floor($d))))
    }
    if ($v -is [string]) {
        $o = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($v, $Inv, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$o)) { return (Format-Time $o) }
    }
    return $null
}

function Format-Pct($Pct) {
    if ($null -eq $Pct) { return '-' }
    return ([string]::Format($Inv, '{0}%', [math]::Round([double]$Pct, [MidpointRounding]::AwayFromZero)))
}

# A ConvertFrom-Json object tree as ordered dictionaries, so it serialises like the dispatcher's hashtables.
function ConvertTo-Plain($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [Management.Automation.PSCustomObject]) {
        $o = [ordered]@{}
        foreach ($p in $Value.PSObject.Properties) { $o[$p.Name] = ConvertTo-Plain $p.Value }
        return $o
    }
    if ($Value -is [Array]) { return , @(foreach ($x in $Value) { ConvertTo-Plain $x }) }
    return $Value
}

# The status document as ordered dictionaries, $null when absent, or a throw when it is not a status document.
function Read-StatusDoc([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return $null }
    $text = $null
    for ($i = 0; $i -lt 10 -and $null -eq $text; $i++) {
        try { $text = [IO.File]::ReadAllText($Path, $Utf8) } catch { Start-Sleep -Milliseconds 25 }
    }
    if ($null -eq $text) { throw "$Path cannot be read" }
    $doc = ConvertTo-Plain (ConvertFrom-JsonText $text)
    if (-not ($doc -is [Collections.IDictionary]) -or -not ($doc['vendors'] -is [Collections.IDictionary])) { throw "$Path is not a vendor status document" }
    return $doc
}

# The dispatcher's lock (dispatch-external.ps1 Open-LockFile): <file>.lock held open OpenOrCreate with FileShare.None
# for the write, DeleteOnClose on Windows. A held lock fails to open; a dead holder's handle is gone with it, so a
# leftover file is simply taken; nothing is ever removed by age. Returns the open stream, or $null after 0.5 s.
function Enter-StatusLock([string]$Lock) {
    $onWindows = ($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows
    $opt = [IO.FileOptions]::None
    if ($onWindows) { $opt = [IO.FileOptions]::DeleteOnClose }
    $deadline = [DateTime]::UtcNow.AddMilliseconds(500)
    while ($true) {
        try {
            return (New-Object IO.FileStream -ArgumentList $Lock, ([IO.FileMode]::OpenOrCreate), ([IO.FileAccess]::ReadWrite), ([IO.FileShare]::None), 1, $opt)
        }
        catch { }
        if ([DateTime]::UtcNow -ge $deadline) { return $null }
        Start-Sleep -Milliseconds 20
    }
}

function Move-Replace([string]$From, [string]$To) {
    for ($i = 0; ; $i++) {
        try {
            if ($PSVersionTable.PSVersion.Major -ge 6) { [IO.File]::Move($From, $To, $true) }
            elseif ([IO.File]::Exists($To)) { [IO.File]::Replace($From, $To, [NullString]::Value) }
            else { [IO.File]::Move($From, $To) }
            return
        }
        catch {
            if ($i -ge 10) { Remove-Item -LiteralPath $From -Force -ErrorAction SilentlyContinue; throw }
            Start-Sleep -Milliseconds 25
        }
    }
}

function Test-AutoOn($Doc) {
    $c = $null
    if ($Doc) { $c = $Doc['vendors']['claude'] }
    return ($c -is [Collections.IDictionary] -and $c.Contains('auto') -and $c['auto'] -is [bool] -and $c['auto'])
}

function Get-StateText($Doc) {
    if (-not $Doc) { return 'ok' }
    $c = $Doc['vendors']['claude']
    if (-not ($c -is [Collections.IDictionary]) -or -not $c['state']) { return 'ok' }
    return [regex]::Replace([string]$c['state'], '[^a-z]', '')
}

# ---- read stdin (never waits more than 2 s; a terminal stdin reads as empty) -------------------------------------
$model = '-'; $fivePct = $null; $weekPct = $null; $fiveReset = $null; $weekReset = $null; $state = '-'
try {
    $raw = ''
    if ([Console]::IsInputRedirected) {
        $reader = New-Object IO.StreamReader -ArgumentList ([Console]::OpenStandardInput()), $Utf8
        $task = $reader.ReadToEndAsync()
        if ($task.Wait(2000)) { $raw = [string]$task.Result }
    }
    if ($raw.Trim()) {
        $in = ConvertFrom-JsonText $raw
        $m = Get-Prop $in 'model'
        $name = Get-Prop $m 'display_name'
        if (-not ($name -is [string]) -or -not $name.Trim()) { $name = Get-Prop $m 'id' }
        if ($name -is [string]) {
            $name = [regex]::Replace($name, ('[\x00-\x1F\x7F\x85' + [char]0x2028 + [char]0x2029 + ']+'), ' ').Trim()
            if ($name.Length -gt 40) { $name = $name.Substring(0, 40) }
            if ($name) { $model = $name }
        }
        $rl = Get-Prop $in 'rate_limits'
        $five = Get-Prop $rl 'five_hour'; $week = Get-Prop $rl 'seven_day'
        $fivePct = Get-WindowPct $five; $weekPct = Get-WindowPct $week
        $fiveReset = Get-WindowReset $five; $weekReset = Get-WindowReset $week
    }
}
catch { }

# ---- vendor state: read always, write only under auto ------------------------------------------------------------
try {
    . (Join-Path $PSScriptRoot 'common.ps1')
    $main = Get-BugsRoot ([IO.Path]::GetFullPath([IO.Path]::Combine($PSScriptRoot, '..', '..')))
    $statusPath = [IO.Path]::Combine($main, '.workflow', 'vendor-status.json')
    $doc = Read-StatusDoc $statusPath
    $shown = Get-StateText $doc
    if ((Test-AutoOn $doc) -and ($null -ne $fivePct -or $null -ne $weekPct)) {
        $cfg = ConvertFrom-JsonText ([IO.File]::ReadAllText([IO.Path]::Combine($main, '.claude', 'vendors', 'vendors.json'), $Utf8))
        $saver = Get-Prop $cfg 'claude_saver'
        $enter = ConvertTo-Number (Get-Prop $saver 'enter_pct'); $stop = ConvertTo-Number (Get-Prop $saver 'stop_pct')
        if ($null -eq $enter -or $null -eq $stop -or $enter -le 0 -or $enter -gt $stop -or $stop -gt 100) { throw 'vendors.json claude_saver is not 0 < enter_pct <= stop_pct <= 100' }
        $pct = $fivePct; $reset = $fiveReset
        if ($null -eq $pct -or ($null -ne $weekPct -and $weekPct -ge $pct)) { $pct = $weekPct; $reset = $weekReset }
        $derived = 'ok'
        if ($pct -ge $stop) { $derived = 'stop' } elseif ($pct -ge $enter) { $derived = 'saver' }
        if ($derived -eq 'ok') { $reset = $null }
        $used = [math]::Round([double]$pct, 1)
        $lockPath = "$statusPath.lock"
        $lock = Enter-StatusLock $lockPath
        if (-not $lock) { throw "$lockPath is held by another writer" }
        try {
            $doc = Read-StatusDoc $statusPath
            if (-not (Test-AutoOn $doc)) { $shown = Get-StateText $doc }
            else {
                $old = $doc['vendors']['claude']
                $oldPct = ConvertTo-Number $old['used_pct']
                $same = ([string]$old['state'] -ceq $derived) -and ([string]$old['reset_at'] -ceq [string]$reset) -and ($null -ne $oldPct) -and ($oldPct -eq $used)
                if (-not $same) {
                    $entry = [ordered]@{
                        state = $derived; reset_at = $reset; used_pct = $used; auto = $true
                        class = $null; source = 'auto'; updated_at = (Format-Time ([DateTimeOffset]::Now))
                    }
                    $vendors = [ordered]@{}
                    foreach ($k in @($doc['vendors'].Keys | Sort-Object)) { $vendors[[string]$k] = $doc['vendors'][$k] }
                    $vendors['claude'] = $entry
                    $tmpPath = "$statusPath.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp"
                    [IO.File]::WriteAllText($tmpPath, (ConvertTo-Json -InputObject ([ordered]@{ version = 1; vendors = $vendors }) -Depth 12) + "`n", $Utf8)
                    Move-Replace $tmpPath $statusPath
                }
                $shown = $derived
            }
        }
        finally { try { $lock.Dispose() } catch { } }
    }
    $state = $shown
}
catch { $state = '-' }

try {
    [Console]::Out.Write("$model $Dot 5h $(Format-Pct $fivePct) $Dot week $(Format-Pct $weekPct) $Dot $state`n")
    [Console]::Out.Flush()
}
catch { }
exit 0
