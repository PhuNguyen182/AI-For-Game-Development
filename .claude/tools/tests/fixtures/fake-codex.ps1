#requires -Version 7
<#
.SYNOPSIS
Fake codex for the VS suite (vendor.disp.tests.ps1). Never calls a model or the network.

.DESCRIPTION
Started through fake-codex-shim.exe, which passes the real argv base64-encoded in FAKE_CODEX_ARGV.
  exec ...            reads the prompt from stdin, records argv and stdin, writes FAKE_CODEX_FILES into the --cd
                      folder, optionally adds a read-deny ACE, sleeps FAKE_CODEX_SLEEP seconds, then replays the events
                      FAKE_CODEX_MODE picks (built here at runtime) and writes the -o file.
  login status        exit 0 "Logged in using ChatGPT", or exit 1 "Not logged in" when FAKE_CODEX_LOGIN=out.
  sandbox --help      exit 0.
  sandbox ... -C <dir> -- <exe> <args...>   records argv, runs <exe> <args...> in <dir>, passes its exit code back.
                      Like MXC, it denies a command whose argument starts with a 'path'='deny' entry of the -P profile
                      ("Access is denied.", exit 1).

Environment:
  FAKE_CODEX_RECORD    folder: each call writes <nnn>-<kind>.argv.json, .stdin.txt and .pid
  FAKE_CODEX_MODE      ok (default) | invalid-json | limit | unauth | network | server | model | silent-fail |
                       startfail (the 2026-12-02 unelevated-sandbox stderr, no events, empty -o, exit 1) |
                       startfail-other (an unclassified thread/start error, same shape) |
                       tree (starts a sleeping grandchild, Windows PowerShell with "fake-codex-grandchild" on its
                       command line, writes its PID to <FAKE_CODEX_RECORD>/grandchild.pid, then goes on as ok)
  FAKE_CODEX_LIMIT_RESET  limit mode: the reset sentence after the usage-limit text (default "Try again at 3:45 PM.")
  FAKE_CODEX_SANDBOX   leak (sandbox ignores the deny) | nomxc (sandbox fails when asked for windows.sandbox="mxc") |
                       testhost (a command other than the canary read cannot start inside the sandbox: the VSTest
                       loopback socket error, exit 1, the exe never runs)
  dotnet test|vstest|restore|build ...   the same shim copied as dotnet.exe: records argv as <nnn>-dotnet, prints a
                       VSTest-like summary, exit FAKE_DOTNET_EXIT (default 0). No real dotnet runs.
  FAKE_CODEX_RESUME    notfound -> `exec resume` fails before any event (no rollout for the id), exit 1
`exec resume` rejects --cd and --sandbox exactly like codex 0.172 (exit 2, "error: unexpected argument '--cd' found").
Each record also gets <nnn>-<kind>.cwd: the working folder the call ran in.
  FAKE_CODEX_FILES     path to a JSON array of {path, text} (or {path, delete: true}), applied under --cd
  FAKE_CODEX_ENVELOPE  path to the JSON text the worker returns (ok mode); default: a Done envelope with no changes
  FAKE_CODEX_THREAD    thread id for thread.started (default: a new GUID)
  FAKE_CODEX_SLEEP     seconds to sleep before the result

  FAKE_CODEX_LOGIN     out -> login status fails
#>
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $utf8

$decoded = if ($env:FAKE_CODEX_ARGV) { $utf8.GetString([Convert]::FromBase64String($env:FAKE_CODEX_ARGV)) } else { '' }
$argv = @(if ($decoded) { $decoded -split "`0" })

function Save-Record([string]$Kind, $Stdin) {
    $dir = $env:FAKE_CODEX_RECORD
    if (-not $dir) { return }
    New-Item -ItemType Directory -Force $dir | Out-Null
    $n = @(Get-ChildItem -LiteralPath $dir -Filter '*.argv.json').Count + 1
    $base = Join-Path $dir ('{0:D3}-{1}' -f $n, $Kind)
    [IO.File]::WriteAllText("$base.argv.json", (ConvertTo-Json -InputObject @($argv) -Compress), $utf8)
    if ($null -ne $Stdin) { [IO.File]::WriteAllText("$base.stdin.txt", [string]$Stdin, $utf8) }
    [IO.File]::WriteAllText("$base.pid", [string]$PID, $utf8)
    [IO.File]::WriteAllText("$base.cwd", (Get-Location).ProviderPath, $utf8)
}

function Write-Event($Obj) {
    [Console]::Out.WriteLine((ConvertTo-Json -InputObject $Obj -Compress -Depth 8))
    [Console]::Out.Flush()
}

function Get-OptionValue([string]$Name) {
    for ($i = 0; $i -lt $argv.Count - 1; $i++) { if ($argv[$i] -ceq $Name) { return $argv[$i + 1] } }
    return $null
}

$verb = if ($argv.Count) { $argv[0] } else { '' }

if ($verb -eq 'login') {
    Save-Record 'login' $null
    if ($env:FAKE_CODEX_LOGIN -eq 'out') { [Console]::Out.WriteLine('Not logged in'); exit 1 }
    [Console]::Out.WriteLine('Logged in using ChatGPT')
    exit 0
}

if ($verb -eq 'sandbox') {
    if ($argv -contains '--help') { [Console]::Out.WriteLine('fake codex sandbox'); exit 0 }
    Save-Record 'sandbox' $null
    $sep = [Array]::IndexOf($argv, '--')
    $dir = Get-OptionValue '-C'
    if ($sep -lt 0 -or $sep -ge $argv.Count - 1 -or -not $dir) { [Console]::Error.WriteLine('fake codex sandbox: need -C <dir> -- <exe> ...'); exit 2 }
    $exe = $argv[$sep + 1]
    $rest = @($argv | Select-Object -Skip ($sep + 2))
    if ($env:FAKE_CODEX_SANDBOX -eq 'nomxc' -and $argv -ccontains 'windows.sandbox="mxc"') {
        [Console]::Error.WriteLine('windows sandbox failed: the MXC sandbox is not available on this Windows build'); exit 1
    }
    if ($env:FAKE_CODEX_SANDBOX -eq 'testhost' -and -not (@($rest) -match 'canary\.txt').Count) {
        [Console]::Out.WriteLine('Testhost process for source(s) exited with error: An attempt was made to access a socket in a way forbidden by its access permissions.')
        exit 1
    }
    $profileName = Get-OptionValue '-P'
    if ($env:FAKE_CODEX_SANDBOX -ne 'leak' -and $profileName -and -not $profileName.StartsWith(':')) {
        $denied = @(foreach ($a in $argv) {
                if (([string]$a).StartsWith("permissions.$profileName=")) { foreach ($m in [regex]::Matches([string]$a, "'([^']+)'='deny'")) { $m.Groups[1].Value } }
            })
        foreach ($a in $rest) {
            foreach ($d in $denied) {
                if (([string]$a).StartsWith($d, [StringComparison]::OrdinalIgnoreCase)) { [Console]::Error.WriteLine('Access is denied.'); exit 1 }
            }
        }
    }
    Push-Location -LiteralPath $dir
    try { & $exe @rest; $code = $LASTEXITCODE } finally { Pop-Location }
    exit $code
}

if ($verb -in 'test', 'vstest', 'restore', 'build') {
    Save-Record 'dotnet' $null
    $code = if ($env:FAKE_DOTNET_EXIT) { [int]$env:FAKE_DOTNET_EXIT } else { 0 }
    if ($verb -in 'test', 'vstest') {
        if ($code -eq 0) { [Console]::Out.WriteLine('Passed!  - Failed:     0, Passed:     1, Skipped:     0, Total:     1') }
        else { [Console]::Out.WriteLine('Failed!  - Failed:     1, Passed:     0, Skipped:     0, Total:     1') }
    }
    exit $code
}

if ($verb -ne 'exec') { [Console]::Error.WriteLine("fake codex: unknown command '$verb'"); exit 2 }

$isResume = $argv.Count -gt 1 -and $argv[1] -ceq 'resume'
if ($isResume) {
    foreach ($bad in '--cd', '--sandbox', '-C', '-s') {
        if ($argv -ccontains $bad) {
            Save-Record 'exec' $null
            [Console]::Error.WriteLine("error: unexpected argument '$bad' found")
            [Console]::Error.WriteLine('')
            [Console]::Error.WriteLine('Usage: codex exec resume [OPTIONS] [SESSION_ID] [PROMPT]')
            exit 2
        }
    }
}
$prompt = [Console]::In.ReadToEnd()
Save-Record 'exec' $prompt
if ($isResume -and $env:FAKE_CODEX_RESUME -eq 'notfound') {
    [Console]::Error.WriteLine("Error: thread/resume: no rollout found for thread id $($argv[2])")
    exit 1
}
$cd = Get-OptionValue '--cd'
if (-not $cd) { $cd = (Get-Location).ProviderPath }
$out = Get-OptionValue '-o'
$model = Get-OptionValue '-m'
$thread = if ($env:FAKE_CODEX_THREAD) { $env:FAKE_CODEX_THREAD } else { [guid]::NewGuid().ToString() }

# A start failure: stderr only, no event, an empty -o file (as codex 0.172 leaves it), exit 1.
if ($env:FAKE_CODEX_MODE -in 'startfail', 'startfail-other') {
    $cause = if ($env:FAKE_CODEX_MODE -eq 'startfail') {
        'failed to load AGENTS.md instructions for environment `local`: failed to prepare fs sandbox: failed to prepare Windows sandbox: windows unelevated restricted-token sandbox cannot enforce deny-read restrictions directly; refusing to run unsandboxed'
    }
    else { 'the fake session store is unreadable' }
    [Console]::Error.WriteLine('2026-12-02T12:17:15.928796Z ERROR codex_core::session: Failed to create session: ' + $cause)
    [Console]::Error.WriteLine('Error: thread/start: thread/start failed: error creating thread: ' + $cause + ' (code -32603)')
    if ($out) { [IO.File]::WriteAllText($out, '', $utf8) }
    exit 1
}

# tree: a grandchild that outlives this script unless the whole process tree is killed. Its stdio is redirected so it
# never holds the dispatcher's pipes open.
if ($env:FAKE_CODEX_MODE -eq 'tree') {
    $gpsi = [Diagnostics.ProcessStartInfo]::new((Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'))
    foreach ($a in '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 300 # fake-codex-grandchild') { $gpsi.ArgumentList.Add($a) }
    $gpsi.UseShellExecute = $false
    $gpsi.CreateNoWindow = $true
    $gpsi.RedirectStandardInput = $true
    $gpsi.RedirectStandardOutput = $true
    $gpsi.RedirectStandardError = $true
    $grandchild = [Diagnostics.Process]::Start($gpsi)
    if ($env:FAKE_CODEX_RECORD) { [IO.File]::WriteAllText((Join-Path $env:FAKE_CODEX_RECORD 'grandchild.pid'), [string]$grandchild.Id, $utf8) }
}

Write-Event @{ type = 'thread.started'; thread_id = $thread }
Write-Event @{ type = 'turn.started' }

if ($env:FAKE_CODEX_FILES -and $cd) {
    foreach ($f in @(Get-Content -Raw -LiteralPath $env:FAKE_CODEX_FILES | ConvertFrom-Json)) {
        $full = Join-Path $cd $f.path
        if ($f.delete) { Remove-Item -LiteralPath $full -Force; continue }
        $parent = Split-Path $full -Parent
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force $parent | Out-Null }
        [IO.File]::WriteAllText($full, [string]$f.text, $utf8)
    }
    Write-Event @{ type = 'item.completed'; item = @{ id = 'item_1'; type = 'file_change'; status = 'completed' } }
}

if ($env:FAKE_CODEX_SLEEP) { Start-Sleep -Seconds ([int]$env:FAKE_CODEX_SLEEP) }

function Stop-Failed([string]$Message) {
    Write-Event @{ type = 'error'; message = $Message }
    Write-Event @{ type = 'turn.failed'; error = @{ message = $Message } }
    exit 1
}

switch ($env:FAKE_CODEX_MODE) {
    'limit' { Stop-Failed ('You' + [char]0x2019 + 've hit your usage limit. ' + $(if ($env:FAKE_CODEX_LIMIT_RESET) { $env:FAKE_CODEX_LIMIT_RESET } else { 'Try again at 3:45 PM.' })) }
    'unauth' { Stop-Failed 'unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.example.invalid/v1/responses' }
    'network' { Stop-Failed 'stream disconnected before completion: error sending request for url (https://api.example.invalid/v1/responses)' }
    'server' { Stop-Failed 'unexpected status 503 Service Unavailable: upstream connect error' }
    'model' {
        Write-Event @{ type = 'item.completed'; item = @{ id = 'item_0'; type = 'error'; message = "Model metadata for ``$model`` not found. Defaulting to fallback metadata; this can degrade performance and cause issues." } }
        Stop-Failed "The '$model' model is not supported when using Codex with a ChatGPT account."
    }
    'silent-fail' { exit 1 }
}

$text = if ($env:FAKE_CODEX_MODE -eq 'invalid-json') { 'this is not json {' }
elseif ($env:FAKE_CODEX_ENVELOPE) { Get-Content -Raw -LiteralPath $env:FAKE_CODEX_ENVELOPE }
else {
    ConvertTo-Json -Compress -Depth 6 -InputObject ([ordered]@{
            status = 'Done'; summary = 'fake worker: nothing to do'; changed = @(); verified = @(); not_verified = @(); attempts = '1/4'
            assumptions = @(); limitations = @(); out_of_scope = @(); fixes = @(); needs_main_gd = 'none'; next = 'none'; infeasible = 'none'; extras = @()
        })
}
Write-Event @{ type = 'item.completed'; item = @{ id = 'item_2'; type = 'agent_message'; text = $text } }
if ($out) { [IO.File]::WriteAllText($out, $text, $utf8) }
Write-Event @{ type = 'turn.completed'; usage = @{ input_tokens = 1; output_tokens = 1 } }
exit 0
