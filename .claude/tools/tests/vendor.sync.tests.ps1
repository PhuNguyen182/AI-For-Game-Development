# VS part: framework-sync.ps1 runs vendor-sync in the target and sets core.hooksPath (AC11 a-g, D-008).
# Dot-sourced by vendor.tests.ps1: uses its Check, New-Repo, Join-Output, $tmp, $shell, $layer, $repoRoot.
# The framework source is this checkout (read only); every target is a throwaway repo under $tmp. Git reads a temp
# global config (GIT_CONFIG_GLOBAL) and no system config, so the machine's own config neither leaks in nor gets written.

$fsTool = Join-Path $layer 'tools/framework-sync.ps1'
$syncGlobal = Join-Path $tmp 'sync-global.gitconfig'
$savedGlobal = $env:GIT_CONFIG_GLOBAL
$savedNoSystem = $env:GIT_CONFIG_NOSYSTEM
$utf8NoBom = New-Object Text.UTF8Encoding $false

function Write-SyncFile([string]$Root, [string]$Rel, [string]$Text) {
    $full = Join-Path $Root $Rel
    $dir = Split-Path $full -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    [IO.File]::WriteAllText($full, $Text, $utf8NoBom)
}

# A Unity-shaped target repo: Assets/, ProjectSettings/ and its own CLAUDE.md naming $Marker.
function New-SyncTarget([string]$Name, [string]$Marker = 'sync-test-project') {
    $t = New-Repo (Join-Path $tmp "sync-$Name")
    New-Item -ItemType Directory -Force (Join-Path $t 'Assets'), (Join-Path $t 'ProjectSettings') | Out-Null
    Write-SyncFile $t 'CLAUDE.md' "# CLAUDE.md - $Marker`n`n| Project | Value |`n|---|---|`n| Name | $Marker |`n"
    return $t
}

# Runs framework-sync as a child process from this checkout. Returns { Code; Text }.
function Invoke-FrameworkSync([string]$Target, [string]$Mode = 'Install', [switch]$DryRun) {
    $a = @('-NoProfile', '-File', $fsTool, '-Mode', $Mode, '-SourceRoot', $repoRoot, '-Target', $Target)
    if ($DryRun) { $a += '-DryRun' }
    $out = & $shell @a *>&1
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = (Join-Output $out) }
}

# The repo-local core.hooksPath, or '<unset>'.
function Get-LocalHooksPath([string]$Target) {
    $v = git -C $Target config --local --get core.hooksPath 2>$null
    if ($LASTEXITCODE -ne 0) { return '<unset>' }
    return ([string]$v).Trim()
}

function Get-HooksLine([string]$Text) { return [regex]::Match($Text, '(?m)^\s*git hooks: (.*?)\s*$').Groups[1].Value }
function Get-VendorLine([string]$Text) { return [regex]::Match($Text, '(?m)^\s*vendor files: (.*?)\s*$').Groups[1].Value }

# Git LFS 3.x's generated stub, as `git lfs install` writes it.
function Get-LfsStub([string]$Name) {
    return "#!/bin/sh`ncommand -v git-lfs >/dev/null 2>&1 || { printf >&2 ""\n%s\n\n"" ""This repository is configured for Git LFS but 'git-lfs' was not found on your path. If you no longer wish to use Git LFS, remove this hook by deleting the '$Name' file in the hooks directory (set by 'core.hookspath'; usually '.git/hooks').""; exit 2; }`ngit lfs $Name ""`$@""`n"
}

try {
    [IO.File]::WriteAllText($syncGlobal, '', $utf8NoBom)
    $env:GIT_CONFIG_GLOBAL = $syncGlobal
    $env:GIT_CONFIG_NOSYSTEM = '1'

    # ---- VS-SYNC-HOOKS-a: no hooksPath, only git's samples -> set ------------------------------------------------
    $ta = New-SyncTarget 'a' 'marker-alpha-7f3'
    $r = Invoke-FrameworkSync $ta
    Check 'VS-SYNC-HOOKS-a exit 0' $r.Code 0
    Check 'VS-SYNC-HOOKS-a local core.hooksPath is .githooks' (Get-LocalHooksPath $ta) '.githooks'
    Check 'VS-SYNC-HOOKS-a reports "git hooks: set"' (Get-HooksLine $r.Text) 'set'
    Check 'VS-SYNC-HOOKS-a .githooks/pre-commit generated' (Test-Path -LiteralPath (Join-Path $ta '.githooks/pre-commit') -PathType Leaf) $true
    Check 'VS-SYNC-HOOKS-a .githooks/pre-push generated' (Test-Path -LiteralPath (Join-Path $ta '.githooks/pre-push') -PathType Leaf) $true
    Check 'VS-SYNC-HOOKS-a reports vendor files written' ((Get-VendorLine $r.Text) -match '^written \d+$') $true
    Check 'VS-SYNC-HOOKS-a temp global config untouched' ([IO.File]::ReadAllText($syncGlobal)) ''

    # ---- VS-SYNC-HOOKS-b: already .githooks -> "already set" ---------------------------------------------------------
    $r = Invoke-FrameworkSync $ta 'Update'
    Check 'VS-SYNC-HOOKS-b exit 0' $r.Code 0
    Check 'VS-SYNC-HOOKS-b reports "already set"' (Get-HooksLine $r.Text) 'already set'
    Check 'VS-SYNC-HOOKS-b value kept' (Get-LocalHooksPath $ta) '.githooks'
    Check 'VS-SYNC-HOOKS-b vendor files up to date' (Get-VendorLine $r.Text) 'up to date'
    $tb = New-SyncTarget 'b2'
    git -C $tb config --local core.hooksPath './.githooks/' 2>&1 | Out-Null
    $r = Invoke-FrameworkSync $tb
    Check 'VS-SYNC-HOOKS-b ./.githooks/ spelling reads as already set' (Get-HooksLine $r.Text) 'already set'
    Check 'VS-SYNC-HOOKS-b ./.githooks/ spelling left as is' (Get-LocalHooksPath $tb) './.githooks/'

    # ---- VS-SYNC-HOOKS-c: another value (local, then global) -> refused, the rest syncs, exit 0 ----------------------
    $tc = New-SyncTarget 'c-local'
    git -C $tc config --local core.hooksPath 'custom-hooks' 2>&1 | Out-Null
    $r = Invoke-FrameworkSync $tc
    $line = Get-HooksLine $r.Text
    Check 'VS-SYNC-HOOKS-c local: exit 0' $r.Code 0
    Check 'VS-SYNC-HOOKS-c local: value unchanged' (Get-LocalHooksPath $tc) 'custom-hooks'
    Check 'VS-SYNC-HOOKS-c local: refusal names value and origin' ($line.StartsWith('refused: custom-hooks (local file:.git/config) - ', [StringComparison]::Ordinal)) $true
    Check 'VS-SYNC-HOOKS-c local: refusal says how to fix' ($line.EndsWith('chain .githooks/pre-commit and pre-push from your hooks, or unset it and re-run', [StringComparison]::Ordinal)) $true
    Check 'VS-SYNC-HOOKS-c local: framework files still synced' (Test-Path -LiteralPath (Join-Path $tc '.claude/.framework-manifest.json') -PathType Leaf) $true
    Check 'VS-SYNC-HOOKS-c local: vendor files still built' (Test-Path -LiteralPath (Join-Path $tc 'AGENTS.md') -PathType Leaf) $true

    $tg = New-SyncTarget 'c-global'
    $globalValue = Join-Path $tmp 'team hooks'
    git config --file $syncGlobal core.hooksPath $globalValue 2>&1 | Out-Null
    $globalBefore = [IO.File]::ReadAllText($syncGlobal)
    $r = Invoke-FrameworkSync $tg
    $line = Get-HooksLine $r.Text
    Check 'VS-SYNC-HOOKS-c global: exit 0' $r.Code 0
    Check 'VS-SYNC-HOOKS-c global: no local value written' (Get-LocalHooksPath $tg) '<unset>'
    Check 'VS-SYNC-HOOKS-c global: global config unchanged' ([IO.File]::ReadAllText($syncGlobal)) $globalBefore
    Check 'VS-SYNC-HOOKS-c global: refusal names value and global origin' ($line.StartsWith("refused: $globalValue (global file:$syncGlobal) - ", [StringComparison]::Ordinal)) $true
    Check 'VS-SYNC-HOOKS-c global: framework files still synced' (Test-Path -LiteralPath (Join-Path $tg '.claude/.framework-manifest.json') -PathType Leaf) $true
    [IO.File]::WriteAllText($syncGlobal, '', $utf8NoBom)

    # ---- VS-SYNC-HOOKS-d: a project hook in .git/hooks -> refused, nothing changed -----------------------------------
    $td = New-SyncTarget 'd'
    $ownHook = "#!/bin/sh`necho project hook`n"
    Write-SyncFile $td '.git/hooks/pre-commit' $ownHook
    $r = Invoke-FrameworkSync $td
    $line = Get-HooksLine $r.Text
    Check 'VS-SYNC-HOOKS-d exit 0' $r.Code 0
    Check 'VS-SYNC-HOOKS-d no hooksPath written' (Get-LocalHooksPath $td) '<unset>'
    Check 'VS-SYNC-HOOKS-d refusal names the hook' ($line.StartsWith('refused: .git/hooks/pre-commit ', [StringComparison]::Ordinal)) $true
    Check 'VS-SYNC-HOOKS-d project hook untouched' ([IO.File]::ReadAllText((Join-Path $td '.git/hooks/pre-commit'))) $ownHook

    # ---- VS-SYNC-HOOKS-e: only Git LFS stubs -> set, "LFS hooks chained" --------------------------------------------
    $te = New-SyncTarget 'e'
    foreach ($n in 'pre-push', 'post-checkout', 'post-commit', 'post-merge') { Write-SyncFile $te ".git/hooks/$n" (Get-LfsStub $n) }
    $r = Invoke-FrameworkSync $te
    Check 'VS-SYNC-HOOKS-e exit 0' $r.Code 0
    Check 'VS-SYNC-HOOKS-e local core.hooksPath is .githooks' (Get-LocalHooksPath $te) '.githooks'
    Check 'VS-SYNC-HOOKS-e reports "set (LFS hooks chained)"' (Get-HooksLine $r.Text) 'set (LFS hooks chained)'
    # A stub with one added command is the project's hook, not Git LFS's.
    $te2 = New-SyncTarget 'e-edited'
    Write-SyncFile $te2 '.git/hooks/pre-push' ((Get-LfsStub 'pre-push') + "./scripts/notify.sh`n")
    $r = Invoke-FrameworkSync $te2
    Check 'VS-SYNC-HOOKS-e edited LFS stub: refused' ((Get-HooksLine $r.Text).StartsWith('refused: .git/hooks/pre-push ', [StringComparison]::Ordinal)) $true
    Check 'VS-SYNC-HOOKS-e edited LFS stub: no hooksPath written' (Get-LocalHooksPath $te2) '<unset>'

    # ---- VS-SYNC-HOOKS-f: -DryRun changes no config and writes no vendor file ---------------------------------------
    $tf = New-SyncTarget 'f'
    $r = Invoke-FrameworkSync $tf -DryRun
    Check 'VS-SYNC-HOOKS-f exit 0' $r.Code 0
    Check 'VS-SYNC-HOOKS-f no hooksPath written' (Get-LocalHooksPath $tf) '<unset>'
    Check 'VS-SYNC-HOOKS-f reports set, dry run' (Get-HooksLine $r.Text) 'set (dry run: config unchanged)'
    Check 'VS-SYNC-HOOKS-f no .githooks written' (Test-Path -LiteralPath (Join-Path $tf '.githooks')) $false
    Check 'VS-SYNC-HOOKS-f no AGENTS.md written' (Test-Path -LiteralPath (Join-Path $tf 'AGENTS.md')) $false
    Check 'VS-SYNC-HOOKS-f vendor files reported from the source dry run' ((Get-VendorLine $r.Text) -match '^written \d+$') $true
    Check 'VS-SYNC-HOOKS-f temp global config untouched' ([IO.File]::ReadAllText($syncGlobal)) ''

    # ---- VS-SYNC-HOOKS-g: AGENTS.md from the target's CLAUDE.md; a project-owned AGENTS.md refused -------------------
    $agentsA = [IO.File]::ReadAllText((Join-Path $ta 'AGENTS.md'))
    Check 'VS-SYNC-HOOKS-g AGENTS.md holds the target CLAUDE.md' ($agentsA.Contains('marker-alpha-7f3')) $true
    Check 'VS-SYNC-HOOKS-g AGENTS.md is not the framework CLAUDE.md' ($agentsA.Contains('This repo is the agent framework')) $false
    Check 'VS-SYNC-HOOKS-g AGENTS.md listed in the target manifest' ((Get-Content -Raw -LiteralPath (Join-Path $ta '.agents/generated.json')).Contains('"AGENTS.md"')) $true
    $tw = New-SyncTarget 'g-owned'
    $ownAgents = "# Our own AGENTS.md`n`nHand-written by the project.`n"
    Write-SyncFile $tw 'AGENTS.md' $ownAgents
    $r = Invoke-FrameworkSync $tw
    Check 'VS-SYNC-HOOKS-g owned AGENTS.md: exit 0' $r.Code 0
    Check 'VS-SYNC-HOOKS-g owned AGENTS.md: left as is' ([IO.File]::ReadAllText((Join-Path $tw 'AGENTS.md'))) $ownAgents
    Check 'VS-SYNC-HOOKS-g owned AGENTS.md: refusal reported' ((Get-VendorLine $r.Text) -match '(^|\| )refused AGENTS\.md\b') $true
    Check 'VS-SYNC-HOOKS-g owned AGENTS.md: other vendor files built' (Test-Path -LiteralPath (Join-Path $tw '.codex/hooks.json') -PathType Leaf) $true
    Check 'VS-SYNC-HOOKS-g owned AGENTS.md: hooks still set' (Get-LocalHooksPath $tw) '.githooks'

    # ---- A framework source without the vendor layer: both steps skip, no warning, no hooksPath ---------------------
    $oldSrc = New-Repo (Join-Path $tmp 'old-framework-source')
    Write-SyncFile $oldSrc '.claude/settings.json' '{}'
    Write-SyncFile $oldSrc '.claude/x.md' "x`n"
    git -C $oldSrc add .claude 2>&1 | Out-Null
    $to = New-SyncTarget 'old-source'
    $out = & $shell -NoProfile -File $fsTool -Mode Install -SourceRoot $oldSrc -Target $to *>&1
    $text = Join-Output $out
    Check 'VS-SYNC-HOOKS no vendor layer: exit 0' $LASTEXITCODE 0
    Check 'VS-SYNC-HOOKS no vendor layer: no warning' ($text -match '(?i)warning') $false
    Check 'VS-SYNC-HOOKS no vendor layer: no hooksPath written' (Get-LocalHooksPath $to) '<unset>'
    Check 'VS-SYNC-HOOKS no vendor layer: no AGENTS.md written' (Test-Path -LiteralPath (Join-Path $to 'AGENTS.md')) $false
}
finally {
    if ($null -ne $savedGlobal) { $env:GIT_CONFIG_GLOBAL = $savedGlobal } else { Remove-Item Env:GIT_CONFIG_GLOBAL -ErrorAction SilentlyContinue }
    if ($null -ne $savedNoSystem) { $env:GIT_CONFIG_NOSYSTEM = $savedNoSystem } else { Remove-Item Env:GIT_CONFIG_NOSYSTEM -ErrorAction SilentlyContinue }
}
