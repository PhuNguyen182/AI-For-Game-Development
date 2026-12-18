# Stop and SessionStart: keep graphify-out/graph.json in step with the code. Runs `graphify update .` (AST only,
# no LLM, no tokens) detached, and only when HEAD or a changed file differs from the last successful run.
# Does nothing without a graph or the graphify command: a graph is never built here. Never blocks.
# Only files graphify reads count, so saving a scene, prefab, asset or journal starts nothing.
param([ValidateSet('check', 'run')][string]$Mode = 'check')

. "$PSScriptRoot/common.ps1"

try {
    $hookInput = if ($Mode -eq 'check') { Read-HookInput } else { $null }
    $root = Get-ProjectRoot $hookInput
    $out = Join-Path $root 'graphify-out'
    if (-not (Test-Path -LiteralPath (Join-Path $out 'graph.json'))) { exit 0 }
    if (-not (Get-Command graphify -ErrorAction SilentlyContinue)) { exit 0 }

    $head = [string](git -C $root rev-parse HEAD 2>$null)
    if ($LASTEXITCODE -ne 0) { exit 0 }
    $status = @(git -C $root -c core.quotepath=false status --porcelain --untracked-files=all 2>$null)
    $source = '\.(cs|ps1|psm1|py|js|mjs|cjs|jsx|ts|tsx|java|kt|swift|m|mm|h|c|cc|cpp|hpp|go|rs|lua|rb|php|sh|sql|shader|hlsl|cginc|compute|json|md)"?$'
    $status = @($status | Where-Object { $_ -match $source })
    $files = foreach ($line in $status) {
        $path = Join-Path $root (($line.Substring(3) -split ' -> ')[-1].Trim('"'))
        $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        "$line|$(if ($item) { $item.LastWriteTimeUtc.Ticks })"
    }
    $state = (@($head) + @($files)) -join "`n"
    $stateFile = Join-Path $out '.hook_state'
    $old = if (Test-Path -LiteralPath $stateFile) { [IO.File]::ReadAllText($stateFile) } else { '' }
    if ($state -ceq $old) { exit 0 }

    $pidFile = Join-Path $out '.hook_pid'
    if ($Mode -eq 'check') {
        # One update at a time; a run still going leaves the state unsaved, so the next turn retries.
        if (Test-Path -LiteralPath $pidFile) {
            $running = Get-Process -Id ([int](Get-Content -LiteralPath $pidFile -TotalCount 1)) -ErrorAction SilentlyContinue
            if ($running -and $running.ProcessName -match '^(pwsh|powershell)$') { exit 0 }
        }
        $place = @{}
        if ($IsWindows -or $env:OS -eq 'Windows_NT') { $place.WindowStyle = 'Hidden' }
        $env:CLAUDE_PROJECT_DIR = $root
        $child = Start-Process (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-File', "`"$PSCommandPath`"", '-Mode', 'run') -PassThru @place
        [IO.File]::WriteAllText($pidFile, [string]$child.Id)
        exit 0
    }

    # graphify refuses to shrink a graph without --force: force only when files were removed or renamed.
    $removed = @($status | Where-Object { $_ -match '^.?[DR]' }).Count -gt 0
    $oldHead = ($old -split "`n")[0]
    if (-not $removed -and $oldHead -and $oldHead -ne $head) {
        $removed = @(git -C $root diff --name-only --diff-filter=DR $oldHead $head 2>$null).Count -gt 0
    }
    $updateArgs = @('update', '.')
    if ($removed) { $updateArgs += '--force' }
    # The update yields to the Editor and the build; on Windows graphify inherits this priority.
    try { (Get-Process -Id $PID).PriorityClass = 'BelowNormal' } catch {}
    Push-Location -LiteralPath $root
    try { & graphify @updateArgs *> (Join-Path $out '.hook.log'); $code = $LASTEXITCODE } finally { Pop-Location }
    if ($code -eq 0) { [IO.File]::WriteAllText($stateFile, $state) }
} catch {}
exit 0
