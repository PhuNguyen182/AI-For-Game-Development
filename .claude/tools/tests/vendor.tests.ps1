#requires -Version 7
<#
.SYNOPSIS
Vendor suite (VS) runner for the multi-vendor worker layer: vendor-sync, dispatch-external, lane-worktree, framework-sync hooks.
Each part is a vendor.<name>.tests.ps1 file beside this runner, dot-sourced so it shares the helpers below.
-Only <name>: run only vendor.<name>.tests.ps1. Exit 1 on any failure.
#>
param([string]$Only)
# Continue, not Stop: a native command's stderr must not end the run.
$ErrorActionPreference = 'Continue'
$testsDir = $PSScriptRoot
$layer = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$repoRoot = Split-Path $layer -Parent
$shell = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('vendortest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$failures = 0
# Built at runtime so this file never holds a secret-shaped literal.
$fakeKey = 'AK' + 'IA' + ('Q' * 16)

function Join-Output($Lines) { return (@($Lines | ForEach-Object { [string]$_ }) -join "`n") }

function Check([string]$Name, $Actual, $Expected) {
    if ($Actual -eq $Expected) { Write-Output "PASS  $Name" }
    else { Write-Output "FAIL  $Name (got $Actual, expected $Expected)"; $script:failures++ }
}

# A behaviour the spec does not settle: printed for the reader, never a pass or a failure.
function Observe([string]$Name, $Actual) { Write-Output "OBS   $Name -> $Actual" }

# A throwaway git repo with an identity and no signing, so commits in fixtures never depend on the caller's config.
function New-Repo([string]$Path) {
    New-Item -ItemType Directory -Force $Path | Out-Null
    git -C $Path init -q -b main 2>&1 | Out-Null
    git -C $Path config user.email 'vendor-test@example.invalid' 2>&1 | Out-Null
    git -C $Path config user.name 'vendor-test' 2>&1 | Out-Null
    git -C $Path config commit.gpgsign false 2>&1 | Out-Null
    return $Path
}

$callerProjectDir = $env:CLAUDE_PROJECT_DIR
Remove-Item Env:CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue
try {
    New-Item -ItemType Directory -Force $tmp | Out-Null
    Write-Output "Shell: $shell ($($PSVersionTable.PSVersion))"
    $parts = @(Get-ChildItem -LiteralPath $testsDir -Filter 'vendor.*.tests.ps1' -File | Sort-Object Name)
    if ($Only) {
        $parts = @($parts | Where-Object { $_.Name -eq "vendor.$Only.tests.ps1" })
        if (-not $parts.Count) { Write-Output "FAIL  part '$Only': no vendor.$Only.tests.ps1 beside vendor.tests.ps1"; $failures++ }
    }
    elseif (-not $parts.Count) { Observe 'vendor parts' 'none yet' }
    foreach ($partFile in $parts) {
        Write-Output "Part: $($partFile.Name)"
        . $partFile.FullName
    }
}
catch {
    Write-Output "FAIL  vendor suite aborted: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    $failures++
}
finally {
    if ($null -ne $callerProjectDir) { $env:CLAUDE_PROJECT_DIR = $callerProjectDir }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($failures) { Write-Output "$failures failure(s)"; exit 1 }
Write-Output 'vendor: all tests passed'
exit 0
