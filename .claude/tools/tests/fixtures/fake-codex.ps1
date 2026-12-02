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

Environment:
  FAKE_CODEX_RECORD    folder: each call writes <nnn>-<kind>.argv.json, .stdin.txt and .pid
  FAKE_CODEX_MODE      ok (default) | invalid-json | limit | unauth | network | server | model | silent-fail
  FAKE_CODEX_FILES     path to a JSON array of {path, text} (or {path, delete: true}), applied under --cd
  FAKE_CODEX_ENVELOPE  path to the JSON text the worker returns (ok mode); default: a Done envelope with no changes
  FAKE_CODEX_THREAD    thread id for thread.started (default: a new GUID)
  FAKE_CODEX_SLEEP     seconds to sleep before the result
  FAKE_CODEX_ACE       ;-separated paths that get a DENY (R) ACE for the Anonymous Logon SID (stands in for the sandbox ACE)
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
    Push-Location -LiteralPath $dir
    try { & $exe @rest; $code = $LASTEXITCODE } finally { Pop-Location }
    exit $code
}

if ($verb -ne 'exec') { [Console]::Error.WriteLine("fake codex: unknown command '$verb'"); exit 2 }

$prompt = [Console]::In.ReadToEnd()
Save-Record 'exec' $prompt
$cd = Get-OptionValue '--cd'
$out = Get-OptionValue '-o'
$model = Get-OptionValue '-m'
$thread = if ($env:FAKE_CODEX_THREAD) { $env:FAKE_CODEX_THREAD } else { [guid]::NewGuid().ToString() }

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
if ($env:FAKE_CODEX_ACE) {
    foreach ($acePath in ($env:FAKE_CODEX_ACE -split ';' | Where-Object { $_ })) {
        & (Join-Path ([Environment]::SystemDirectory) 'icacls.exe') $acePath '/deny' '*S-1-5-7:(R)' | Out-Null
    }
}
if ($env:FAKE_CODEX_SLEEP) { Start-Sleep -Seconds ([int]$env:FAKE_CODEX_SLEEP) }

function Stop-Failed([string]$Message) {
    Write-Event @{ type = 'error'; message = $Message }
    Write-Event @{ type = 'turn.failed'; error = @{ message = $Message } }
    exit 1
}

switch ($env:FAKE_CODEX_MODE) {
    'limit' { Stop-Failed ('You' + [char]0x2019 + 've hit your usage limit. Try again at 3:45 PM.') }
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
