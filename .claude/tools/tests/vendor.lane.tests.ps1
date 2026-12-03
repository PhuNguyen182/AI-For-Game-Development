# VS part: lane-worktree.ps1 (AC28 worktree and apply-back, AC8g secret refusal, AC32 stray check).
# Dot-sourced by vendor.tests.ps1: uses its Check, New-Repo, Join-Output, $tmp, $fakeKey, $shell, $layer.
# Every case runs in a throwaway repo under $tmp; nothing here touches this checkout.

$laneTool = Join-Path $layer 'tools/lane-worktree.ps1'

# Runs the tool as a child process. Returns { Code; Text }.
function Invoke-LaneTool([string[]]$ToolArgs) {
    $out = & $shell -NoProfile -File $laneTool @ToolArgs 2>&1
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = (Join-Output $out) }
}

function Write-LaneFile([string]$Root, [string]$Rel, [string]$Text) {
    $full = Join-Path $Root $Rel
    $dir = Split-Path $full -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    [IO.File]::WriteAllText($full, $Text, (New-Object Text.UTF8Encoding $false))
}

function Get-LaneGit([string]$Root, [string[]]$GitArgs) { return (Join-Output (git -C $Root -c core.quotepath=off @GitArgs 2>$null)) }

# A main checkout with three tracked files (text, text, binary) and .claude/worktrees/ ignored; returns { Main; Base }.
function New-LaneFixture([string]$Name) {
    $main = New-Repo (Join-Path $tmp "lane-$Name")
    Write-LaneFile $main '.gitignore' ".claude/worktrees/`nbuild/`n"
    Write-LaneFile $main 'a.txt' "alpha`nline 2`n"
    Write-LaneFile $main 'b.txt' "bravo`n"
    [IO.File]::WriteAllBytes((Join-Path $main 'bin.dat'), [byte[]](0, 1, 2, 3, 255, 0, 10, 13, 0))
    git -C $main add -A 2>&1 | Out-Null
    git -C $main commit -q -m 'fixture' 2>&1 | Out-Null
    return [pscustomobject]@{ Main = $main; Base = (Get-LaneGit $main @('rev-parse', 'HEAD')).Trim() }
}

# -New for slug s, the given task, attempt 1; returns { Code; Text; Path; Sha }.
function New-LaneWorktree($Fx, [string]$TaskName) {
    $r = Invoke-LaneTool @('-New', '-Slug', 's', '-Task', $TaskName, '-Attempt', '1', '-Base', $Fx.Base, '-Repo', $Fx.Main)
    $path = [regex]::Match($r.Text, '(?m)^Worktree: (.+?)\s*$').Groups[1].Value
    $sha = [regex]::Match($r.Text, '(?m)^Base: ([0-9a-f]+)\s*$').Groups[1].Value
    return [pscustomobject]@{ Code = $r.Code; Text = $r.Text; Path = $path; Sha = $sha }
}

# ---- VS-LANE-NEW ------------------------------------------------------------------------------------------------
$fx = New-LaneFixture 'new'
$w = New-LaneWorktree $fx 't1'
$expectPath = [IO.Path]::GetFullPath((Join-Path $fx.Main '.claude/worktrees/s-t1-a1'))
Check 'VS-LANE-NEW exit 0' $w.Code 0
Check 'VS-LANE-NEW prints the worktree path' ([IO.Path]::GetFullPath($w.Path) -eq $expectPath) $true
Check 'VS-LANE-NEW prints Base: <sha>' $w.Sha $fx.Base
Check 'VS-LANE-NEW worktree HEAD is Base' ((Get-LaneGit $expectPath @('rev-parse', 'HEAD')).Trim()) $fx.Base
Check 'VS-LANE-NEW branch lane/s/t1-a1' ((Get-LaneGit $expectPath @('branch', '--show-current')).Trim()) 'lane/s/t1-a1'
Check 'VS-LANE-NEW main checkout stays clean' (Get-LaneGit $fx.Main @('status', '--porcelain')) ''
$again = Invoke-LaneTool @('-New', '-Slug', 's', '-Task', 't1', '-Attempt', '1', '-Base', $fx.Base, '-Repo', $fx.Main)
Check 'VS-LANE-NEW refuses an existing path (exit 3)' $again.Code 3
git -C $fx.Main branch 'lane/s/t2-a1' $fx.Base 2>&1 | Out-Null
$br = Invoke-LaneTool @('-New', '-Slug', 's', '-Task', 't2', '-Attempt', '1', '-Base', $fx.Base, '-Repo', $fx.Main)
Check 'VS-LANE-NEW refuses an existing branch (exit 3)' $br.Code 3
Check 'VS-LANE-NEW existing branch: no worktree made' (Test-Path -LiteralPath (Join-Path $fx.Main '.claude/worktrees/s-t2-a1')) $false
Check 'VS-LANE-NEW missing -Slug is a usage error (64)' (Invoke-LaneTool @('-New', '-Task', 't', '-Attempt', '1', '-Base', 'HEAD', '-Repo', $fx.Main)).Code 64
Check 'VS-LANE-NEW slug with a slash is a usage error (64)' (Invoke-LaneTool @('-New', '-Slug', 'a/b', '-Task', 't', '-Attempt', '1', '-Base', 'HEAD', '-Repo', $fx.Main)).Code 64
Check 'VS-LANE-NEW option-shaped -Base is a usage error (64)' (Invoke-LaneTool @('-New', '-Slug', 's', '-Task', 't3', '-Attempt', '1', '-Base', '--all', '-Repo', $fx.Main)).Code 64
Check 'VS-LANE-USAGE no mode (64)' (Invoke-LaneTool @()).Code 64
Check 'VS-LANE-USAGE two modes (64)' (Invoke-LaneTool @('-New', '-Apply')).Code 64

# ---- VS-LANE-APPLY-{exact,untracked,binary} ---------------------------------------------------------------------
$fx = New-LaneFixture 'apply'
$w = New-LaneWorktree $fx 'ap'
Write-LaneFile $w.Path 'a.txt' "alpha changed`nline 2`nline 3`n"          # modified, left unstaged
Remove-Item -LiteralPath (Join-Path $w.Path 'b.txt')                       # deleted
Write-LaneFile $w.Path 'src/new.cs' "class N {}`n"                         # untracked new file
Write-LaneFile $w.Path 'staged.txt' "staged`n"
git -C $w.Path add -- staged.txt 2>&1 | Out-Null                           # staged new file
[IO.File]::WriteAllBytes((Join-Path $w.Path 'bin.dat'), [byte[]](9, 0, 8, 0, 7, 255, 254))   # binary modified
New-Item -ItemType Directory -Force (Join-Path $w.Path 'img') | Out-Null
[IO.File]::WriteAllBytes((Join-Path $w.Path 'img/new.bin'), [byte[]](0, 0, 1, 2, 3, 0, 200))   # binary new
$r = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-APPLY exit 0' $r.Code 0
Check 'VS-LANE-APPLY result line' ($r.Text -match '(?m)^Applied: 6 path\(s\)') $true
Check 'VS-LANE-APPLY lists the paths' (($r.Text -match '(?m)^  M a\.txt$') -and ($r.Text -match '(?m)^  D b\.txt$') -and ($r.Text -match '(?m)^  A img/new\.bin$')) $true
Check 'VS-LANE-APPLY main HEAD unchanged' ((Get-LaneGit $fx.Main @('rev-parse', 'HEAD')).Trim()) $fx.Base
Check 'VS-LANE-APPLY nothing staged in main' (Get-LaneGit $fx.Main @('diff', '--cached', '--name-only')) ''
$st = Get-LaneGit $fx.Main @('status', '--porcelain', '--untracked-files=all')
Check 'VS-LANE-APPLY-untracked new files are untracked in main' (($st -match '(?m)^\?\? src/new\.cs$') -and ($st -match '(?m)^\?\? staged\.txt$') -and ($st -match '(?m)^\?\? img/new\.bin$')) $true
Check 'VS-LANE-APPLY-binary modified binary is byte-identical' ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fx.Main 'bin.dat')))) ([Convert]::ToBase64String([byte[]](9, 0, 8, 0, 7, 255, 254)))
Check 'VS-LANE-APPLY-binary new binary is byte-identical' ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fx.Main 'img/new.bin')))) ([Convert]::ToBase64String([byte[]](0, 0, 1, 2, 3, 0, 200)))
# Exact: main's diff plus its untracked files, staged here only to compare, equals the worktree's change against Base.
$wtDiff = Get-LaneGit $w.Path @('diff', '--cached', '--binary', $w.Sha)
git -C $fx.Main add -A 2>&1 | Out-Null
$mainDiff = Get-LaneGit $fx.Main @('diff', '--cached', '--binary', $w.Sha)
Check 'VS-LANE-APPLY-exact main change equals the worktree change' ($mainDiff -eq $wtDiff -and $mainDiff.Length -gt 0) $true
$empty = New-LaneWorktree $fx 'empty'
git -C $fx.Main reset -q 2>&1 | Out-Null
Check 'VS-LANE-APPLY no change: exit 0' (Invoke-LaneTool @('-Apply', '-Worktree', $empty.Path, '-Base', $empty.Sha)).Code 0
Check 'VS-LANE-APPLY main checkout as -Worktree is a usage error (64)' (Invoke-LaneTool @('-Apply', '-Worktree', $fx.Main, '-Base', $fx.Base)).Code 64
Check 'VS-LANE-APPLY ref-shaped -Base is a usage error (64)' (Invoke-LaneTool @('-Apply', '-Worktree', $empty.Path, '-Base', 'HEAD')).Code 64

# ---- VS-LANE-APPLY-REFUSE-head ----------------------------------------------------------------------------------
$fx = New-LaneFixture 'head'
$w = New-LaneWorktree $fx 'h'
Write-LaneFile $w.Path 'a.txt' "from worktree`n"
Write-LaneFile $fx.Main 'later.txt' "later`n"
git -C $fx.Main add -- later.txt 2>&1 | Out-Null
git -C $fx.Main commit -q -m 'moves HEAD' 2>&1 | Out-Null
$r = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-APPLY-REFUSE-head exit 3' $r.Code 3
Check 'VS-LANE-APPLY-REFUSE-head says why' ($r.Text -match 'Refused: main checkout HEAD') $true
Check 'VS-LANE-APPLY-REFUSE-head main untouched' (Get-LaneGit $fx.Main @('status', '--porcelain')) ''

# ---- VS-LANE-APPLY-REFUSE-overlap -------------------------------------------------------------------------------
$fx = New-LaneFixture 'overlap'
$w = New-LaneWorktree $fx 'o'
Write-LaneFile $w.Path 'a.txt' "from worktree`n"
Write-LaneFile $fx.Main 'a.txt' "main's own edit`n"
$r = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-APPLY-REFUSE-overlap modified path: exit 3' $r.Code 3
Check 'VS-LANE-APPLY-REFUSE-overlap names the path' ($r.Text -match 'dirty in the main checkout: a\.txt') $true
Check "VS-LANE-APPLY-REFUSE-overlap main's edit kept" ([IO.File]::ReadAllText((Join-Path $fx.Main 'a.txt'))) "main's own edit`n"
$fx = New-LaneFixture 'overlap2'
$w = New-LaneWorktree $fx 'o2'
Write-LaneFile $w.Path 'n.txt' "from worktree`n"
Write-LaneFile $fx.Main 'n.txt' "untracked in main`n"
$r = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-APPLY-REFUSE-overlap untracked path: exit 3' $r.Code 3
Check 'VS-LANE-APPLY-REFUSE-overlap untracked file kept' ([IO.File]::ReadAllText((Join-Path $fx.Main 'n.txt'))) "untracked in main`n"

# ---- VS-LANE-APPLY-REFUSE-check ---------------------------------------------------------------------------------
# build/ is ignored in main, so main's build/out.txt is not dirty; the worktree un-ignores it and adds the same path.
$fx = New-LaneFixture 'check'
$w = New-LaneWorktree $fx 'c'
Write-LaneFile $fx.Main 'build/out.txt' "main build output`n"
Write-LaneFile $w.Path '.gitignore' ".claude/worktrees/`n"
Write-LaneFile $w.Path 'build/out.txt' "worktree version`n"
$r = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-APPLY-REFUSE-check exit 3' $r.Code 3
Check 'VS-LANE-APPLY-REFUSE-check says apply --check' ($r.Text -match 'Refused: git apply --check failed') $true
Check 'VS-LANE-APPLY-REFUSE-check main untouched' ((Get-LaneGit $fx.Main @('status', '--porcelain')) -eq '' -and [IO.File]::ReadAllText((Join-Path $fx.Main 'build/out.txt')) -eq "main build output`n") $true

# ---- VS-LANE-APPLY-SECRET (AC8g) and forbidden files --------------------------------------------------------------
$fx = New-LaneFixture 'secret'
$w = New-LaneWorktree $fx 'k'
Write-LaneFile $w.Path 'config.txt' "aws_key = $fakeKey`n"
Write-LaneFile $w.Path 'ok.txt' "fine`n"
$r = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-APPLY-SECRET exit 3' $r.Code 3
Check 'VS-LANE-APPLY-SECRET names the file and kind' ($r.Text -match 'Refused: secret in config\.txt: AWS access key') $true
Check 'VS-LANE-APPLY-SECRET never echoes the key' ($r.Text.Contains($fakeKey)) $false
Check 'VS-LANE-APPLY-SECRET nothing applied' (Get-LaneGit $fx.Main @('status', '--porcelain', '--untracked-files=all')) ''
# The hooks exempt their own scripts from the scan; worktree output gets no exemption (review S2).
$fx = New-LaneFixture 'secret-hook'
$w = New-LaneWorktree $fx 'kh'
Write-LaneFile $w.Path '.claude/hooks/x.ps1' "`$k = '$fakeKey'`n"
$r = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-APPLY-SECRET-hook a key in a new .claude/hooks/x.ps1: exit 3' $r.Code 3
Check 'VS-LANE-APPLY-SECRET-hook names the hook script' ($r.Text -match 'Refused: secret in \.claude/hooks/x\.ps1: AWS access key') $true
Check 'VS-LANE-APPLY-SECRET-hook never echoes the key' ($r.Text.Contains($fakeKey)) $false
Check 'VS-LANE-APPLY-SECRET-hook nothing applied' (Get-LaneGit $fx.Main @('status', '--porcelain', '--untracked-files=all')) ''
$fx = New-LaneFixture 'secret-hooktests'
$w = New-LaneWorktree $fx 'kt'
Write-LaneFile $w.Path '.claude/hooks/tests/run.ps1' "`$k = '$fakeKey'`n"
$r = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-APPLY-SECRET-hook ... and in the hook tests file: exit 3' $r.Code 3
$fx = New-LaneFixture 'forbidden'
$w = New-LaneWorktree $fx 'f'
Write-LaneFile $w.Path 'cfg/.env' "MODE=dev`n"
$r = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-APPLY-FORBIDDEN .env: exit 3' $r.Code 3
Check 'VS-LANE-APPLY-FORBIDDEN nothing applied' (Get-LaneGit $fx.Main @('status', '--porcelain', '--untracked-files=all')) ''

# ---- VS-LANE-STRAY (AC32) ---------------------------------------------------------------------------------------
$fx = New-LaneFixture 'stray'
$w = New-LaneWorktree $fx 'st'
Write-LaneFile $fx.Main 'a.txt' "dirty before dispatch`n"
$snap = Join-Path $tmp 'lane-stray-snap.json'
$s = Invoke-LaneTool @('-Snapshot', $snap, '-Repo', $fx.Main)
Check 'VS-LANE-STRAY snapshot exit 0' $s.Code 0
Write-LaneFile $w.Path 'b.txt' "worker writes only in its worktree`n"
$clean = Invoke-LaneTool @('-Stray', $snap)
Check 'VS-LANE-STRAY clean: exit 0' $clean.Code 0
Check 'VS-LANE-STRAY clean: no stray' ($clean.Text -match '(?m)^Stray paths: 0') $true
Write-LaneFile $fx.Main 'stray/new.txt' "written into the main checkout`n"
Write-LaneFile $fx.Main 'a.txt' "dirty, then changed again`n"
$hit = Invoke-LaneTool @('-Stray', $snap)
Check 'VS-LANE-STRAY stray: exit 1' $hit.Code 1
Check 'VS-LANE-STRAY lists the new file' ($hit.Text -match '(?m)^Stray: stray/new\.txt ') $true
Check 'VS-LANE-STRAY lists the re-edited dirty file' ($hit.Text -match '(?m)^Stray: a\.txt .*content changed') $true
Check 'VS-LANE-STRAY count' ($hit.Text -match '(?m)^Stray paths: 2') $true
# A snapshot file kept inside the checkout is not itself a stray.
$fx = New-LaneFixture 'stray-inside'
$inSnap = Join-Path $fx.Main 'scratch/snap.json'
Check 'VS-LANE-STRAY snapshot inside the repo: exit 0' (Invoke-LaneTool @('-Snapshot', $inSnap, '-Repo', $fx.Main)).Code 0
Check 'VS-LANE-STRAY snapshot inside the repo is not a stray' (Invoke-LaneTool @('-Stray', $inSnap)).Code 0
Check 'VS-LANE-STRAY missing snapshot is a usage error (64)' (Invoke-LaneTool @('-Stray', (Join-Path $tmp 'no-such-snap.json'))).Code 64
