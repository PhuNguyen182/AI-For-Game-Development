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

# ---- VS-LANE-CLEAN: -Clean removes only what is proven to be in -Into -------------------------------------------
function Invoke-LaneClean($Fx, [string[]]$More = @(), [string]$SlugName = 's', [string]$IntoRef = 'main') {
    return Invoke-LaneTool (@('-Clean', '-Slug', $SlugName, '-Into', $IntoRef, '-Repo', $Fx.Main) + $More)
}
function Test-LaneRef($Root, [string]$Ref) {
    git -C $Root show-ref --verify --quiet $Ref 2>$null
    return $LASTEXITCODE -eq 0
}
function Add-LaneCommit([string]$Root, [string]$Rel, [string]$Text) {
    Write-LaneFile $Root $Rel $Text
    git -C $Root add -- $Rel 2>&1 | Out-Null
    git -C $Root commit -q -m "add $Rel" 2>&1 | Out-Null
    return (Get-LaneGit $Root @('rev-parse', 'HEAD')).Trim()
}
# A worktree on lane/s/<task>-a1 whose change went back with -Apply and is uncommitted in the main checkout.
function New-LaneApplied($Fx, [string]$TaskName) {
    $x = New-LaneWorktree $Fx $TaskName
    Write-LaneFile $x.Path 'a.txt' "alpha from $TaskName`n"
    Remove-Item -LiteralPath (Join-Path $x.Path 'b.txt')
    Write-LaneFile $x.Path "new [$TaskName].txt" "new file`n"
    $a = Invoke-LaneTool @('-Apply', '-Worktree', $x.Path, '-Base', $x.Sha)
    if ($a.Code -ne 0) { throw "fixture -Apply failed: $($a.Text)" }
    return $x
}
function Save-LaneMain($Fx) {
    git -C $Fx.Main add -A 2>&1 | Out-Null
    git -C $Fx.Main commit -q -m 'lands the applied change' 2>&1 | Out-Null
}

# AC1 merged
$fx = New-LaneFixture 'c-merged'
$w = New-LaneWorktree $fx 'm'
$tip = Add-LaneCommit $w.Path 'feature.txt' "done`n"
git -C $fx.Main merge -q --ff-only 'lane/s/m-a1' 2>&1 | Out-Null
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-merged exit 0' $r.Code 0
Check 'VS-LANE-CLEAN-merged worktree removed by the merged proof' ($r.Text -match "(?m)^Removed worktree: .+ \(lane/s/m-a1, proof: merged $($tip.Substring(0, 12))\)$") $true
Check 'VS-LANE-CLEAN-merged directory gone' (Test-Path -LiteralPath $w.Path) $false
Check 'VS-LANE-CLEAN-merged branch deleted' (Test-LaneRef $fx.Main 'refs/heads/lane/s/m-a1') $false
Check 'VS-LANE-CLEAN-merged summary' ($r.Text -match '(?m)^Clean: 2 removed, 0 kept$') $true
# AC1: no --force. An ignored file does not stop a plain remove.
$w = New-LaneWorktree $fx 'ig'
Write-LaneFile $w.Path 'build/out.bin' "ignored`n"
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-merged a worktree with ignored files only is removed' ($r.Code -eq 0 -and -not (Test-Path -LiteralPath $w.Path)) $true
$w = New-LaneWorktree $fx 'gone'
Remove-Item -LiteralPath $w.Path -Recurse -Force
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-merged prunable worktree whose HEAD is in the target is removed' ($r.Code -eq 0 -and -not (Test-LaneRef $fx.Main 'refs/heads/lane/s/gone-a1')) $true
$w = New-LaneWorktree $fx 'gone2'
[void](Add-LaneCommit $w.Path 'only-here.txt' "unmerged`n")
Remove-Item -LiteralPath $w.Path -Recurse -Force
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-merged prunable worktree with an unmerged HEAD is kept' ($r.Code -eq 1 -and $r.Text -match 'directory is gone and HEAD' -and (Test-LaneRef $fx.Main 'refs/heads/lane/s/gone2-a1')) $true

# AC2 applied
$fx = New-LaneFixture 'c-applied'
$w = New-LaneApplied $fx 'ap'
$tip = Add-LaneCommit $w.Path 'b.txt' "throwaway`n"
git -C $w.Path reset -q --soft $fx.Base 2>&1 | Out-Null
git -C $w.Path rm -q --cached -f -- b.txt 2>&1 | Out-Null
Remove-Item -LiteralPath (Join-Path $w.Path 'b.txt') -ErrorAction SilentlyContinue
Save-LaneMain $fx
$landed = (Get-LaneGit $fx.Main @('rev-parse', 'HEAD')).Trim()
[void](Add-LaneCommit $fx.Main 'a.txt' "a later commit rewrites a.txt`n")
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-applied exit 0' $r.Code 0
Check 'VS-LANE-CLEAN-applied proof names the commit that holds the change, not the tip' ($r.Text -match "proof: applied $($landed.Substring(0, 12))\)") $true
Check 'VS-LANE-CLEAN-applied directory gone' (Test-Path -LiteralPath $w.Path) $false
Check 'VS-LANE-CLEAN-applied branch deleted' (Test-LaneRef $fx.Main 'refs/heads/lane/s/ap-a1') $false
# The worker committed before -Apply: the tip is not an ancestor of the target and the branch still goes.
$fx = New-LaneFixture 'c-applied2'
$w = New-LaneWorktree $fx 'ac'
$tip = Add-LaneCommit $w.Path 'worker.txt' "committed in the lane`n"
$a = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Save-LaneMain $fx
git -C $fx.Main merge-base --is-ancestor $tip main 2>$null
Check 'VS-LANE-CLEAN-applied fixture: the lane tip is not an ancestor' $LASTEXITCODE 1
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-applied unmerged tip: branch deleted' ($r.Code -eq 0 -and $r.Text -match '(?m)^Deleted branch: refs/heads/lane/s/ac-a1 ') $true

# AC3 trap
$fx = New-LaneFixture 'c-trap'
$w = New-LaneApplied $fx 'tr'
git -C $fx.Main merge-base --is-ancestor 'lane/s/tr-a1' main 2>$null
Check 'VS-LANE-CLEAN-trap fixture: the lane branch looks merged' $LASTEXITCODE 0
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-trap not committed: exit 1' $r.Code 1
Check 'VS-LANE-CLEAN-trap not committed: worktree kept with the reason' ($r.Text -match '(?m)^Kept worktree: .+ \(no commit in main holds the applied change\)$') $true
Check 'VS-LANE-CLEAN-trap not committed: branch kept' ((Test-Path -LiteralPath $w.Path) -and (Test-LaneRef $fx.Main 'refs/heads/lane/s/tr-a1')) $true
[void](Add-LaneCommit $fx.Main 'other.txt' "unrelated commit`n")
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-trap an unrelated commit proves nothing' ($r.Code -eq 1 -and (Test-Path -LiteralPath $w.Path)) $true
Write-LaneFile $fx.Main 'a.txt' "landed differently`n"
Save-LaneMain $fx
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-trap one touched path differs in every commit: kept' ($r.Code -eq 1 -and $r.Text -match 'no commit in main holds the applied change') $true
Check 'VS-LANE-CLEAN-trap worker file still there' ([IO.File]::ReadAllText((Join-Path $w.Path 'a.txt'))) "alpha from tr`n"
# Each path landed, but never together in one commit.
$fx = New-LaneFixture 'c-trap2'
$w = New-LaneApplied $fx 'sp'
git -C $fx.Main add -- a.txt 2>&1 | Out-Null
git -C $fx.Main commit -q -m 'half' 2>&1 | Out-Null
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-trap half the paths committed: kept' ($r.Code -eq 1 -and (Test-Path -LiteralPath $w.Path)) $true

# AC4 edited after -Apply
$fx = New-LaneFixture 'c-edited'
$w = New-LaneApplied $fx 'ed'
Save-LaneMain $fx
Write-LaneFile $w.Path 'late.txt' "written after -Apply`n"
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-edited new file after -Apply: kept' ($r.Code -eq 1 -and $r.Text -match '(?m)^Kept worktree: .+ \(changed since -Apply\)$') $true
Remove-Item -LiteralPath (Join-Path $w.Path 'late.txt')
Write-LaneFile $w.Path 'staged-only.txt' "staged, then removed from disk`n"
git -C $w.Path add -- staged-only.txt 2>&1 | Out-Null
Remove-Item -LiteralPath (Join-Path $w.Path 'staged-only.txt')
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-edited work that exists only in the index: kept' ($r.Code -eq 1 -and $r.Text -match 'changed since -Apply: the index differs') $true
git -C $w.Path reset -q 2>&1 | Out-Null
git -C $w.Path add -A 2>&1 | Out-Null
git -C $w.Path commit -q -m 'same tree' 2>&1 | Out-Null
$other = Add-LaneCommit $w.Path 'extra.txt' "a commit after -Apply`n"
git -C $w.Path rm -q --cached -- extra.txt 2>&1 | Out-Null
Remove-Item -LiteralPath (Join-Path $w.Path 'extra.txt')
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-edited a commit after -Apply, disk reverted: kept' ($r.Code -eq 1 -and $r.Text -match 'changed since -Apply: new commits' -and (Test-LaneRef $fx.Main 'refs/heads/lane/s/ed-a1')) $true

# Commits after -Apply whose net tree is the recorded one: C1's content would exist nowhere else.
$fx = New-LaneFixture 'c-revert'
$w = New-LaneApplied $fx 'rv'
Save-LaneMain $fx
git -C $w.Path add -A 2>&1 | Out-Null
git -C $w.Path commit -q -m 'the recorded tree' 2>&1 | Out-Null
$recTree = (Get-LaneGit $w.Path @('rev-parse', 'HEAD^{tree}')).Trim()
[void](Add-LaneCommit $w.Path 'c1.txt' "only in C1`n")
git -C $w.Path rm -q -- c1.txt 2>&1 | Out-Null
git -C $w.Path commit -q -m 'C2 reverts C1' 2>&1 | Out-Null
Check 'VS-LANE-CLEAN-edited fixture: the net tree equals the recorded one' ((Get-LaneGit $w.Path @('rev-parse', 'HEAD^{tree}')).Trim()) $recTree
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-edited a commit and its revert after -Apply: kept' ($r.Code -eq 1 -and $r.Text -match 'changed since -Apply: new commits' -and (Test-Path -LiteralPath $w.Path) -and (Test-LaneRef $fx.Main 'refs/heads/lane/s/rv-a1')) $true
git -C $w.Path reset -q --soft 'HEAD~2' 2>&1 | Out-Null
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-edited only the recorded tree committed after -Apply: removed' ($r.Code -eq 0 -and -not (Test-Path -LiteralPath $w.Path)) $true

# AC5 dirty, no record
$fx = New-LaneFixture 'c-dirty'
$w1 = New-LaneWorktree $fx 'd1'
Write-LaneFile $w1.Path 'a.txt' "modified`n"
$w2 = New-LaneWorktree $fx 'd2'
Write-LaneFile $w2.Path 'loose.txt' "untracked only`n"
$w3 = New-LaneWorktree $fx 'd3'
Write-LaneFile $w3.Path 'b.txt' "staged`n"
git -C $w3.Path add -- b.txt 2>&1 | Out-Null
$w4 = New-LaneWorktree $fx 'd4'
git -C $w4.Path update-index --assume-unchanged -- a.txt 2>&1 | Out-Null
Write-LaneFile $w4.Path 'a.txt' "hidden from status`n"
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-dirty exit 1, nothing removed' ($r.Code -eq 1 -and $r.Text -match '(?m)^Clean: 0 removed, 8 kept$') $true
Check 'VS-LANE-CLEAN-dirty modified, untracked-only and staged: kept with the reason' ([regex]::Matches($r.Text, '(?m)^Kept worktree: .+ \(uncommitted or untracked changes, no -Apply record\)$').Count) 3
Check 'VS-LANE-CLEAN-dirty assume-unchanged edit: kept' ($r.Text -match 'd4-a1 \(assume-unchanged or skip-worktree files can hide changes\)') $true
Check 'VS-LANE-CLEAN-dirty branches kept while checked out' ([regex]::Matches($r.Text, '(?m)^Kept branch: refs/heads/lane/s/d\d-a1 \(checked out at ').Count) 4
# A nested repository is never deleted with its worktree.
$fx = New-LaneFixture 'c-nested'
$w = New-LaneWorktree $fx 'ne'
[void](New-Repo (Join-Path $w.Path 'vendored'))
[void](Add-LaneCommit (Join-Path $w.Path 'vendored') 'x.txt' "nested`n")
$a = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-CLEAN-dirty nested repository: fixture -Apply exit 0' $a.Code 0
Save-LaneMain $fx
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-dirty nested repository: kept' ($r.Code -eq 1 -and (Test-Path -LiteralPath (Join-Path $w.Path 'vendored/x.txt'))) $true
Check 'VS-LANE-CLEAN-dirty nested repository: the reason' ($r.Text -match '(?m)^Kept worktree: .+ \(has a nested repository: .+vendored.\.git\)$') $true

# AC6 unmerged
$fx = New-LaneFixture 'c-unmerged'
$w = New-LaneWorktree $fx 'un'
$tip = Add-LaneCommit $w.Path 'work.txt' "not merged`n"
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-unmerged exit 1' $r.Code 1
Check 'VS-LANE-CLEAN-unmerged worktree kept with the reason' ($r.Text -match "(?m)^Kept worktree: .+ \(HEAD $($tip.Substring(0, 12)) is not in main, no -Apply record\)$") $true
Check 'VS-LANE-CLEAN-unmerged branch kept at its tip' ((Get-LaneGit $fx.Main @('rev-parse', 'refs/heads/lane/s/un-a1')).Trim()) $tip

# AC7 guards
$fx = New-LaneFixture 'c-guard'
$locked = New-LaneWorktree $fx 'lk'
git -C $fx.Main worktree lock $locked.Path 2>&1 | Out-Null
$here = New-LaneWorktree $fx 'cwd'
$self = New-LaneWorktree $fx 'self'
Write-LaneFile $self.Path 'build/lane-worktree.ps1' ([IO.File]::ReadAllText($laneTool))
$busyWt = New-LaneWorktree $fx 'busy'
$busyDir = (Get-LaneGit $busyWt.Path @('rev-parse', '--path-format=absolute', '--git-dir')).Trim()
[IO.File]::WriteAllText((Join-Path $busyDir 'MERGE_HEAD'), "$($fx.Base)`n")
git -C $fx.Main worktree add -q -b 'lane/s-b/t-a1' (Join-Path $fx.Main '.claude/worktrees/other-slug') $fx.Base 2>&1 | Out-Null
git -C $fx.Main branch 'lane/s-b/orphan-a1' $fx.Base 2>&1 | Out-Null
git -C $fx.Main tag 'backup/s-b/merge-1' $fx.Base 2>&1 | Out-Null
git -C $fx.Main tag 'backup/legacy-20260101T000000Z' $fx.Base 2>&1 | Out-Null
git -C $fx.Main worktree add -q -b 'bystander' (Join-Path $fx.Main '.claude/worktrees/bystander') $fx.Base 2>&1 | Out-Null
Push-Location $here.Path
$prevCwd = [Environment]::CurrentDirectory
[Environment]::CurrentDirectory = $here.Path
try {
    $out = & $shell -NoProfile -File (Join-Path $self.Path 'build/lane-worktree.ps1') -Clean -Slug s -Into main -Repo $fx.Main 2>&1
    $r = [pscustomobject]@{ Code = $LASTEXITCODE; Text = (Join-Output $out) }
} finally { [Environment]::CurrentDirectory = $prevCwd; Pop-Location }
Check 'VS-LANE-CLEAN-guard exit 1' $r.Code 1
Check 'VS-LANE-CLEAN-guard locked worktree kept' (($r.Text -match 's-lk-a1 \(locked\)') -and (Test-Path -LiteralPath $locked.Path)) $true
Check 'VS-LANE-CLEAN-guard worktree holding the cwd kept' (($r.Text -match 's-cwd-a1 \(holds the current directory\)') -and (Test-Path -LiteralPath $here.Path)) $true
Check 'VS-LANE-CLEAN-guard worktree holding the running script kept' (($r.Text -match 's-self-a1 \(holds the running script\)') -and (Test-Path -LiteralPath $self.Path)) $true
Check 'VS-LANE-CLEAN-guard worktree mid-merge kept' (($r.Text -match 's-busy-a1 \(merge, rebase or cherry-pick in progress \(MERGE_HEAD\)\)') -and (Test-Path -LiteralPath $busyWt.Path)) $true
Check 'VS-LANE-CLEAN-guard nothing removed' ($r.Text -match '(?m)^Clean: 0 removed, 8 kept$') $true
Check 'VS-LANE-CLEAN-guard other slug: worktree, branches and tag untouched' ((Test-Path -LiteralPath (Join-Path $fx.Main '.claude/worktrees/other-slug')) -and (Test-LaneRef $fx.Main 'refs/heads/lane/s-b/t-a1') -and (Test-LaneRef $fx.Main 'refs/heads/lane/s-b/orphan-a1') -and (Test-LaneRef $fx.Main 'refs/tags/backup/s-b/merge-1')) $true
Check 'VS-LANE-CLEAN-guard other slug: not even listed' ($r.Text -match 'lane/s-b/|backup/s-b/|other-slug') $false
Check 'VS-LANE-CLEAN-guard unrelated clean merged worktree untouched' ((Test-Path -LiteralPath (Join-Path $fx.Main '.claude/worktrees/bystander')) -and (Test-LaneRef $fx.Main 'refs/heads/bystander')) $true
Check 'VS-LANE-CLEAN-guard unscoped tag listed and kept' (($r.Text -match '(?m)^Unscoped tag: backup/legacy-20260101T000000Z \(not deleted: no slug\)$') -and (Test-LaneRef $fx.Main 'refs/tags/backup/legacy-20260101T000000Z')) $true
$fx = New-LaneFixture 'c-guard-main'
git -C $fx.Main tag 'backup/legacy-1' $fx.Base 2>&1 | Out-Null
git -C $fx.Main branch 'release' $fx.Base 2>&1 | Out-Null
git -C $fx.Main switch -q -c 'lane/s/inmain' 2>&1 | Out-Null
$r = Invoke-LaneClean $fx @() 's' 'release'
Check 'VS-LANE-CLEAN-guard main checkout on a lane branch: it and its branch stay' ($r.Code -eq 1 -and $r.Text -match '(?m)^Kept branch: refs/heads/lane/s/inmain \(checked out at ' -and (Test-Path -LiteralPath (Join-Path $fx.Main 'a.txt'))) $true
git -C $fx.Main switch -q main 2>&1 | Out-Null
git -C $fx.Main branch -q -D 'lane/s/inmain' 2>&1 | Out-Null
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-guard an unscoped tag does not change the exit code' ($r.Code -eq 0 -and $r.Text -match 'Unscoped tag: backup/legacy-1') $true
# A branch a rebase is standing on is listed as detached by git: it must stay.
$fx = New-LaneFixture 'c-guard-rebase'
$w = New-LaneWorktree $fx 'rb'
git -C $w.Path switch -q --detach 2>&1 | Out-Null
$rbDir = Join-Path (Get-LaneGit $w.Path @('rev-parse', '--path-format=absolute', '--git-dir')).Trim() 'rebase-merge'
New-Item -ItemType Directory -Force $rbDir | Out-Null
[IO.File]::WriteAllText((Join-Path $rbDir 'head-name'), "refs/heads/lane/s/rb-a1`n")
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-guard branch under a rebase in progress: kept' ($r.Code -eq 1 -and $r.Text -match 'lane/s/rb-a1 \(a rebase or bisect in progress uses it\)' -and (Test-LaneRef $fx.Main 'refs/heads/lane/s/rb-a1')) $true

# AC8 tags
$fx = New-LaneFixture 'c-tags'
git -C $fx.Main tag 'backup/s/merge-1' $fx.Base 2>&1 | Out-Null
git -C $fx.Main switch -q -c 'side' 2>&1 | Out-Null
$sameTree = Add-LaneCommit $fx.Main 'c.txt' "same content`n"
git -C $fx.Main tag 'backup/s/squash-1' $sameTree 2>&1 | Out-Null
$lost = Add-LaneCommit $fx.Main 'only-here.txt' "nowhere else`n"
git -C $fx.Main tag 'backup/s/reset-1' $lost 2>&1 | Out-Null
git -C $fx.Main tag -a 'backup/s/annotated-1' -m 'anchor' $lost 2>&1 | Out-Null
git -C $fx.Main tag 'backup/s/blob-1' (Get-LaneGit $fx.Main @('rev-parse', "${lost}:a.txt")).Trim() 2>&1 | Out-Null
git -C $fx.Main switch -q main 2>&1 | Out-Null
[void](Add-LaneCommit $fx.Main 'c.txt' "same content`n")
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-tags exit 1' $r.Code 1
Check 'VS-LANE-CLEAN-tags ancestor tag deleted' (($r.Text -match '(?m)^Deleted tag: refs/tags/backup/s/merge-1 ') -and -not (Test-LaneRef $fx.Main 'refs/tags/backup/s/merge-1')) $true
Check 'VS-LANE-CLEAN-tags tag whose tree is in the history deleted' (($r.Text -match '(?m)^Deleted tag: refs/tags/backup/s/squash-1 ') -and -not (Test-LaneRef $fx.Main 'refs/tags/backup/s/squash-1')) $true
Check 'VS-LANE-CLEAN-tags unproven tag kept with the reason' (($r.Text -match '(?m)^Kept tag: refs/tags/backup/s/reset-1 \(its commit is not proven in main\)$') -and (Test-LaneRef $fx.Main 'refs/tags/backup/s/reset-1')) $true
Check 'VS-LANE-CLEAN-tags unproven annotated tag kept' (Test-LaneRef $fx.Main 'refs/tags/backup/s/annotated-1') $true
Check 'VS-LANE-CLEAN-tags tag on a blob kept' (Test-LaneRef $fx.Main 'refs/tags/backup/s/blob-1') $true

# AC9 orphan branches
$fx = New-LaneFixture 'c-orphan'
git -C $fx.Main branch 'lane/s/in-a1' $fx.Base 2>&1 | Out-Null
git -C $fx.Main switch -q -c 'lane/s/out-a1' 2>&1 | Out-Null
$tip = Add-LaneCommit $fx.Main 'out.txt' "unmerged`n"
git -C $fx.Main switch -q main 2>&1 | Out-Null
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-orphan ancestor branch deleted' (($r.Text -match '(?m)^Deleted branch: refs/heads/lane/s/in-a1 ') -and -not (Test-LaneRef $fx.Main 'refs/heads/lane/s/in-a1')) $true
Check 'VS-LANE-CLEAN-orphan unmerged branch kept, exit 1' ($r.Code -eq 1 -and $r.Text -match "(?m)^Kept branch: refs/heads/lane/s/out-a1 \(tip $($tip.Substring(0, 12)) is not proven in main\)$") $true

# AC10 -FeatureBranch
$fx = New-LaneFixture 'c-feature'
git -C $fx.Main branch 'feature/s' $fx.Base 2>&1 | Out-Null
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-feature untouched without the switch' ($r.Code -eq 0 -and (Test-LaneRef $fx.Main 'refs/heads/feature/s')) $true
$r = Invoke-LaneClean $fx @('-FeatureBranch') 's' 'feature/s'
Check 'VS-LANE-CLEAN-feature kept when it is the -Into branch' ($r.Code -eq 1 -and $r.Text -match '\(it is the -Into branch\)' -and (Test-LaneRef $fx.Main 'refs/heads/feature/s')) $true
$fwt = Join-Path $fx.Main '.claude/worktrees/holds-feature'
git -C $fx.Main worktree add -q $fwt 'feature/s' 2>&1 | Out-Null
$r = Invoke-LaneClean $fx @('-FeatureBranch')
Check 'VS-LANE-CLEAN-feature kept while checked out' ($r.Code -eq 1 -and $r.Text -match 'refs/heads/feature/s \(checked out at ') $true
$r = Invoke-LaneClean $fx @('-Worktree', $fwt)
Check 'VS-LANE-CLEAN-feature an explicit worktree on feature/s goes, the branch stays' ($r.Code -eq 0 -and -not (Test-Path -LiteralPath $fwt) -and (Test-LaneRef $fx.Main 'refs/heads/feature/s')) $true
git -C $fx.Main switch -q 'feature/s' 2>&1 | Out-Null
[void](Add-LaneCommit $fx.Main 'f.txt' "feature work`n")
git -C $fx.Main switch -q main 2>&1 | Out-Null
$r = Invoke-LaneClean $fx @('-FeatureBranch')
Check 'VS-LANE-CLEAN-feature kept while unmerged' ($r.Code -eq 1 -and $r.Text -match 'refs/heads/feature/s \(tip [0-9a-f]+ is not proven in main\)') $true
git -C $fx.Main merge -q --no-ff -m 'merge feature' 'feature/s' 2>&1 | Out-Null
$r = Invoke-LaneClean $fx @('-FeatureBranch')
Check 'VS-LANE-CLEAN-feature deleted once merged' ($r.Code -eq 0 -and -not (Test-LaneRef $fx.Main 'refs/heads/feature/s')) $true

# The -Apply proof never frees feature/<s>: only ancestry does.
$fx = New-LaneFixture 'c-feature-applied'
$fwt = Join-Path $fx.Main '.claude/worktrees/feature-applied'
git -C $fx.Main worktree add -q -b 'feature/s' $fwt $fx.Base 2>&1 | Out-Null
$tip = Add-LaneCommit $fwt 'fw.txt' "unmerged feature commit`n"
$a = Invoke-LaneTool @('-Apply', '-Worktree', $fwt, '-Base', $fx.Base)
Check 'VS-LANE-CLEAN-feature applied fixture: -Apply exit 0' $a.Code 0
Save-LaneMain $fx
$r = Invoke-LaneClean $fx @('-FeatureBranch', '-Worktree', $fwt)
Check 'VS-LANE-CLEAN-feature applied worktree goes' (($r.Text -match 'proof: applied') -and -not (Test-Path -LiteralPath $fwt)) $true
Check 'VS-LANE-CLEAN-feature unmerged feature/s survives its applied worktree' ($r.Code -eq 1 -and $r.Text -match "refs/heads/feature/s \(tip $($tip.Substring(0, 12)) is not proven in main\)" -and (Get-LaneGit $fx.Main @('rev-parse', 'refs/heads/feature/s')).Trim() -eq $tip) $true

# AC11 (after CP2): uncommitted in the main checkout is no proof; the commit is.
$fx = New-LaneFixture 'c-commit'
$w = New-LaneApplied $fx 'fix'
$r = Invoke-LaneClean $fx @() 's' 'HEAD'
Check 'VS-LANE-CLEAN-worktree-mode applied but uncommitted: exit 1' $r.Code 1
Check 'VS-LANE-CLEAN-worktree-mode applied but uncommitted: worktree and branch kept' ((Test-Path -LiteralPath $w.Path) -and (Test-LaneRef $fx.Main 'refs/heads/lane/s/fix-a1')) $true
Save-LaneMain $fx
$r = Invoke-LaneClean $fx @() 's' 'HEAD'
Check 'VS-LANE-CLEAN-worktree-mode after the commit: the same command exits 0' $r.Code 0
Check 'VS-LANE-CLEAN-worktree-mode after the commit: worktree and branch gone' ((Test-Path -LiteralPath $w.Path) -or (Test-LaneRef $fx.Main 'refs/heads/lane/s/fix-a1')) $false

# AC12 explicit -Worktree
$fx = New-LaneFixture 'c-explicit'
$p1 = Join-Path $fx.Main '.claude/worktrees/agent-1'
$p2 = Join-Path $fx.Main '.claude/worktrees/agent-2'
$p3 = Join-Path $fx.Main '.claude/worktrees/agent-3'
git -C $fx.Main worktree add -q -b 'agent-one' $p1 $fx.Base 2>&1 | Out-Null
git -C $fx.Main worktree add -q -b 'agent-two' $p2 $fx.Base 2>&1 | Out-Null
git -C $fx.Main worktree add -q -b 'lane/zz/t-a1' $p3 $fx.Base 2>&1 | Out-Null
Write-LaneFile $p2 'wip.txt' "unfinished`n"
$r = Invoke-LaneClean $fx @('-Worktree', "$p1;$p2;$p3")
Check 'VS-LANE-CLEAN-explicit exit 1' $r.Code 1
Check 'VS-LANE-CLEAN-explicit proven one removed' (Test-Path -LiteralPath $p1) $false
Check 'VS-LANE-CLEAN-explicit its non-lane branch survives, merged or not' ((Test-LaneRef $fx.Main 'refs/heads/agent-one') -and $r.Text -notmatch 'agent-one \(') $true
Check 'VS-LANE-CLEAN-explicit dirty one kept with its branch' ((Test-Path -LiteralPath (Join-Path $p2 'wip.txt')) -and (Test-LaneRef $fx.Main 'refs/heads/agent-two')) $true
Check "VS-LANE-CLEAN-explicit another slug's lane kept" (($r.Text -match 'agent-3 \(lane of another slug\)') -and (Test-Path -LiteralPath $p3) -and (Test-LaneRef $fx.Main 'refs/heads/lane/zz/t-a1')) $true
Check 'VS-LANE-CLEAN-explicit the main checkout is a usage error (64)' (Invoke-LaneClean $fx @('-Worktree', $fx.Main)).Code 64
Check 'VS-LANE-CLEAN-explicit a plain directory is a usage error (64)' (Invoke-LaneClean $fx @('-Worktree', $tmp)).Code 64
Check 'VS-LANE-CLEAN-explicit a subdirectory of a worktree is a usage error (64)' (Invoke-LaneClean $fx @('-Worktree', (Join-Path $p2 '.claude'))).Code 64
# Only <main>/.claude/worktrees/ is in reach of -Worktree.
$outside = Join-Path $tmp 'lane-c-explicit-outside'
git -C $fx.Main worktree add -q -b 'mine' $outside $fx.Base 2>&1 | Out-Null
Write-LaneFile $outside 'build/secret.local' "ignored, only here`n"
$r = Invoke-LaneClean $fx @('-Worktree', $outside)
Check 'VS-LANE-CLEAN-explicit a clean merged worktree outside .claude/worktrees/ is a usage error (64)' $r.Code 64
Check 'VS-LANE-CLEAN-explicit ... it, its ignored file and its branch survive' ((Test-Path -LiteralPath (Join-Path $outside 'build/secret.local')) -and (Test-LaneRef $fx.Main 'refs/heads/mine')) $true
$dotdot = Join-Path $fx.Main '.claude/worktrees/../../../lane-c-explicit-outside'
Check 'VS-LANE-CLEAN-explicit .. out of .claude/worktrees/ is a usage error (64)' (Invoke-LaneClean $fx @('-Worktree', $dotdot)).Code 64
$link = Join-Path $fx.Main '.claude/worktrees/link-out'
New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $link -Target $outside | Out-Null
$r = Invoke-LaneClean $fx @('-Worktree', $link)
Check 'VS-LANE-CLEAN-explicit a link out of .claude/worktrees/ is a usage error (64)' ($r.Code -eq 64 -and $r.Text -match 'goes through a link') $true
Check 'VS-LANE-CLEAN-explicit ... and the target survives' (Test-Path -LiteralPath (Join-Path $outside 'build/secret.local')) $true
(Get-Item -LiteralPath $link -Force).Delete()
# A path below a linked parent directory inside .claude/worktrees/ is refused, even when the leaf does not exist.
$realDir = Join-Path $tmp 'lane-c-explicit-realdir'
New-Item -ItemType Directory -Force $realDir | Out-Null
$linkParent = Join-Path $fx.Main '.claude/worktrees/via'
New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $linkParent -Target $realDir | Out-Null
$r = Invoke-LaneClean $fx @('-Worktree', (Join-Path $linkParent 'wt'))
Check 'VS-LANE-CLEAN-explicit a linked parent directory is a usage error (64)' ($r.Code -eq 64 -and $r.Text -match 'goes through a link') $true
(Get-Item -LiteralPath $linkParent -Force).Delete()
# `main` held by an explicit worktree is never deleted, even as an ancestor of -Into.
$fx = New-LaneFixture 'c-explicit-main'
git -C $fx.Main switch -q -c 'feature/x' 2>&1 | Out-Null
$pm = Join-Path $fx.Main '.claude/worktrees/holds-main'
git -C $fx.Main worktree add -q $pm 'main' 2>&1 | Out-Null
$r = Invoke-LaneClean $fx @('-Worktree', $pm) 's' 'feature/x'
Check 'VS-LANE-CLEAN-explicit main held by an explicit worktree survives it' ($r.Code -eq 0 -and -not (Test-Path -LiteralPath $pm) -and (Test-LaneRef $fx.Main 'refs/heads/main')) $true

# The folder limit holds for worktrees picked by their lane branch too.
$fx = New-LaneFixture 'c-lane-outside'
$outLane = Join-Path $tmp 'lane-c-lane-outside-wt'
git -C $fx.Main worktree add -q -b 'lane/s/out-a1' $outLane $fx.Base 2>&1 | Out-Null
Write-LaneFile $outLane 'build/secret.local' "ignored, only here`n"
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-explicit lane worktree outside .claude/worktrees/: exit 1, nothing removed' ($r.Code -eq 1 -and $r.Text -match '(?m)^Clean: 0 removed, 2 kept$') $true
Check 'VS-LANE-CLEAN-explicit ... kept with the reason' ($r.Text -match '(?m)^Kept worktree: .+lane-c-lane-outside-wt \(not under .+\)$') $true
Check 'VS-LANE-CLEAN-explicit ... worktree and ignored file survive' (Test-Path -LiteralPath (Join-Path $outLane 'build/secret.local')) $true
Check 'VS-LANE-CLEAN-explicit ... branch survives' (($r.Text -match '(?m)^Kept branch: refs/heads/lane/s/out-a1 \(checked out at ') -and (Test-LaneRef $fx.Main 'refs/heads/lane/s/out-a1')) $true
Remove-Item -LiteralPath $outLane -Recurse -Force
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-explicit ... still kept, with its branch, when its directory is gone' ($r.Code -eq 1 -and $r.Text -match '(?m)^Clean: 0 removed, 2 kept$' -and (Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) -match 'lane/s/out-a1') $true
$fx = New-LaneFixture 'c-lane-link'
$linkTarget = Join-Path $tmp 'lane-c-lane-link-dir'
New-Item -ItemType Directory -Force $linkTarget, (Join-Path $fx.Main '.claude/worktrees') | Out-Null
$via = Join-Path $fx.Main '.claude/worktrees/via'
New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $via -Target $linkTarget | Out-Null
git -C $fx.Main worktree add -q -b 'lane/s/link-a1' (Join-Path $via 'wt') $fx.Base 2>&1 | Out-Null
Write-LaneFile (Join-Path $linkTarget 'wt') 'build/secret.local' "ignored, only here`n"
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-explicit lane worktree behind a link: kept with its file and branch' ($r.Code -eq 1 -and $r.Text -match '(?m)^Kept worktree: .+ \((goes through a link|not under) ' -and (Test-Path -LiteralPath (Join-Path $linkTarget 'wt/build/secret.local')) -and (Test-LaneRef $fx.Main 'refs/heads/lane/s/link-a1')) $true
(Get-Item -LiteralPath $via -Force).Delete()

# AC13 -DryRun
$fx = New-LaneFixture 'c-dryrun'
$w1 = New-LaneApplied $fx 'dr'
Save-LaneMain $fx
$w2 = New-LaneWorktree $fx 'dm'
git -C $fx.Main tag 'backup/s/merge-1' $fx.Base 2>&1 | Out-Null
git -C $fx.Main branch 'feature/s' $fx.Base 2>&1 | Out-Null
$indexFile = Join-Path (Get-LaneGit $w1.Path @('rev-parse', '--path-format=absolute', '--git-dir')).Trim() 'index'
$before = (Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) + (Get-LaneGit $fx.Main @('for-each-ref')) + (Get-FileHash $indexFile).Hash
$r = Invoke-LaneClean $fx @('-FeatureBranch', '-DryRun')
$after = (Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) + (Get-LaneGit $fx.Main @('for-each-ref')) + (Get-FileHash $indexFile).Hash
Check 'VS-LANE-CLEAN-dryrun exit 0, as the real run' $r.Code 0
Check 'VS-LANE-CLEAN-dryrun worktree list, refs and index unchanged' ($before -eq $after) $true
Check 'VS-LANE-CLEAN-dryrun directories still there' ((Test-Path -LiteralPath $w1.Path) -and (Test-Path -LiteralPath $w2.Path)) $true
Check 'VS-LANE-CLEAN-dryrun says would remove' ([regex]::Matches($r.Text, '(?m)^Would remove worktree: ').Count) 2
Check 'VS-LANE-CLEAN-dryrun says would delete the branches and the tag' ([regex]::Matches($r.Text, '(?m)^Would delete (branch|tag): ').Count) 4
Check 'VS-LANE-CLEAN-dryrun prints nothing as done' ($r.Text -match '(?m)^(Removed|Deleted) ') $false

# AC14 idempotent
$r = Invoke-LaneClean $fx @('-FeatureBranch')
Check 'VS-LANE-CLEAN-idempotent first run: 6 removed, exit 0' ($r.Code -eq 0 -and $r.Text -match '(?m)^Clean: 6 removed, 0 kept$') $true
$r = Invoke-LaneClean $fx @('-FeatureBranch')
Check 'VS-LANE-CLEAN-idempotent second run: exit 0' $r.Code 0
Check 'VS-LANE-CLEAN-idempotent second run: nothing to do' $r.Text 'Clean: 0 removed, 0 kept'

# AC15 usage
$fx = New-LaneFixture 'c-usage'
git -C $fx.Main branch 'lane/s/t-a1' $fx.Base 2>&1 | Out-Null
git -C $fx.Main tag 'backup/s/merge-1' $fx.Base 2>&1 | Out-Null
$R0 = @('-Clean', '-Repo', $fx.Main)
$usageCases = [ordered]@{
    'missing -Slug'               = @('-Into', 'main')
    'missing -Into'               = @('-Slug', 's')
    'empty -Into'                 = @('-Slug', 's', '-Into', '')
    '-IntoWorkingTree alone'      = @('-Slug', 's', '-IntoWorkingTree')
    '-IntoWorkingTree with -Into' = @('-Slug', 's', '-Into', 'main', '-IntoWorkingTree')
    'unresolvable -Into'          = @('-Slug', 's', '-Into', 'no-such-branch')
    '-Into under lane/s/'         = @('-Slug', 's', '-Into', 'lane/s/t-a1')
    '-Into a raw sha'             = @('-Slug', 's', '-Into', $fx.Base)
    '-Into a backup tag'          = @('-Slug', 's', '-Into', 'backup/s/merge-1')
    'slug with a slash'           = @('-Slug', 'a/b', '-Into', 'main')
    'with another mode'           = @('-Slug', 's', '-Into', 'main', '-New')
}
foreach ($k in $usageCases.Keys) { Check "VS-LANE-CLEAN-usage $k (64)" (Invoke-LaneTool ($R0 + $usageCases[$k])).Code 64 }
git -C $fx.Main switch -q --detach 2>&1 | Out-Null
Check 'VS-LANE-CLEAN-usage -Into HEAD while detached (64)' (Invoke-LaneTool ($R0 + @('-Slug', 's', '-Into', 'HEAD'))).Code 64
Check 'VS-LANE-CLEAN-usage nothing was deleted by any of them' ((Test-LaneRef $fx.Main 'refs/heads/lane/s/t-a1') -and (Test-LaneRef $fx.Main 'refs/tags/backup/s/merge-1')) $true

# AC16 the -Apply record
$fx = New-LaneFixture 'c-record'
$w = New-LaneWorktree $fx 'rec'
Write-LaneFile $w.Path 'a.txt' "recorded`n"
[void](Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha))
$recFile = Join-Path (Get-LaneGit $w.Path @('rev-parse', '--path-format=absolute', '--git-dir')).Trim() 'lane-apply.json'
$rec = if (Test-Path -LiteralPath $recFile) { [IO.File]::ReadAllText($recFile) | ConvertFrom-Json } else { $null }
Check "VS-LANE-APPLY-record written in the worktree's own git dir" ($rec.version -eq 1 -and $rec.base -eq $fx.Base -and [bool]$rec.utc) $true
Check 'VS-LANE-APPLY-record holds the applied tree' $rec.tree ((Get-LaneGit $w.Path @('write-tree')).Trim())
Check "VS-LANE-APPLY-record not in the worktree's status" ((Get-LaneGit $w.Path @('status', '--porcelain', '--untracked-files=all', '--ignored')) -match 'lane-apply') $false
Check "VS-LANE-APPLY-record not in the main checkout's status" ((Get-LaneGit $fx.Main @('status', '--porcelain', '--untracked-files=all', '--ignored')) -match 'lane-apply') $false

# AC17 settings.json
$perm = (Get-Content -LiteralPath (Join-Path $layer 'settings.json') -Raw | ConvertFrom-Json).permissions
foreach ($t in 'Bash', 'PowerShell') {
    Check "VS-LANE-CLEAN-settings $t allows -Clean through the script" (@($perm.allow) -ccontains "$t(pwsh -NoProfile -File .claude/tools/lane-worktree.ps1 -Clean *)") $true
    Check "VS-LANE-CLEAN-settings $t still asks for git worktree remove" (@($perm.ask) -ccontains "$t(git worktree remove*)") $true
    Check "VS-LANE-CLEAN-settings $t still asks for git update-ref -d" (@($perm.ask) -ccontains "$t(git update-ref -d*)") $true
}
Check 'VS-LANE-CLEAN-settings exactly two lane-worktree allow rules' @($perm.allow | Where-Object { $_ -match 'lane-worktree' }).Count 2

# ---- VS-LANE-CLEAN edge cases ------------------------------------------------------------------------------------
# E5: a repository cloned or created inside an ignored directory exists nowhere else; -Clean must keep its worktree.
$fx = New-LaneFixture 'c-nested-ignored'
$w = New-LaneWorktree $fx 'ni'
$clone = New-Repo (Join-Path $w.Path 'build/clone')
$cloneTip = Add-LaneCommit $clone 'only.txt' "exists only in the nested repository`n"
Check 'VS-LANE-CLEAN-E5 fixture: the nested repository has its own commit' ($cloneTip -match '^[0-9a-f]{40,64}$') $true
Check 'VS-LANE-CLEAN-E5 fixture: the lane worktree status is clean' (Get-LaneGit $w.Path @('status', '--porcelain', '--untracked-files=all')) ''
$r = Invoke-LaneClean $fx
Check "VS-LANE-CLEAN-E5 nested repository in an ignored directory: worktree kept, exit 1 [output: $($r.Text -replace "`n", ' | ')]" ($r.Code -eq 1 -and $r.Text -match '(?m)^Kept worktree: .+s-ni-a1 \(has a nested repository: .+clone.\.git\)') $true
Check 'VS-LANE-CLEAN-E5 nested repository: its file survives' (Test-Path -LiteralPath (Join-Path $clone 'only.txt')) $true
Check 'VS-LANE-CLEAN-E5 nested repository: its commit survives' ((Test-Path -LiteralPath (Join-Path $clone '.git')) -and (Get-LaneGit $clone @('rev-parse', 'HEAD')).Trim() -eq $cloneTip) $true

# E5b: the same repository next to an -Apply proof (the --force path): still kept.
$fx = New-LaneFixture 'c-nested-applied'
$w = New-LaneWorktree $fx 'na'
$tip = Add-LaneCommit $w.Path 'worker.txt' "committed in the lane`n"
$a = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
Check 'VS-LANE-CLEAN-E5b fixture: -Apply exit 0' $a.Code 0
Save-LaneMain $fx
$clone = New-Repo (Join-Path $w.Path 'build/clone')
$cloneTip = Add-LaneCommit $clone 'only.txt' "exists only in the nested repository`n"
$r = Invoke-LaneClean $fx
Check "VS-LANE-CLEAN-E5b nested repository with an -Apply proof: worktree kept with the path, exit 1 [output: $($r.Text -replace "`n", ' | ')]" ($r.Code -eq 1 -and $r.Text -match '(?m)^Kept worktree: .+s-na-a1 \(has a nested repository: .+clone.\.git\)') $true
Check 'VS-LANE-CLEAN-E5b ... its commit survives' ((Get-LaneGit $clone @('rev-parse', 'HEAD')).Trim()) $cloneTip
Check 'VS-LANE-CLEAN-E5b ... lane branch kept' ((Get-LaneGit $fx.Main @('rev-parse', '--verify', 'refs/heads/lane/s/na-a1')).Trim()) $tip

# E5c: a bare repository has no .git entry; it is kept on both proof paths.
foreach ($proof in 'merged', 'applied') {
    $fx = New-LaneFixture "c-nested-bare-$proof"
    $w = New-LaneWorktree $fx 'br'
    if ($proof -eq 'applied') {
        [void](Add-LaneCommit $w.Path 'worker.txt' "committed in the lane`n")
        $a = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
        Check "VS-LANE-CLEAN-E5c $proof fixture: -Apply exit 0" $a.Code 0
        Save-LaneMain $fx
    }
    $bare = Join-Path $w.Path 'build/mirror'
    git init -q --bare $bare 2>&1 | Out-Null
    $src = New-Repo (Join-Path $tmp "lane-bare-src-$proof")
    $bareTip = Add-LaneCommit $src 'only.txt' "exists only in the bare repository`n"
    git -C $bare fetch -q $src 'HEAD:refs/heads/main' 2>&1 | Out-Null
    Check "VS-LANE-CLEAN-E5c $proof fixture: the bare repository holds the commit" ((Get-LaneGit $bare @('rev-parse', '--verify', 'refs/heads/main')).Trim()) $bareTip
    Check "VS-LANE-CLEAN-E5c $proof fixture: the lane worktree status is clean" (Get-LaneGit $w.Path @('status', '--porcelain', '--untracked-files=all')) ''
    $r = Invoke-LaneClean $fx
    Check "VS-LANE-CLEAN-E5c $proof bare repository: worktree kept with the path, exit 1 [output: $($r.Text -replace "`n", ' | ')]" ($r.Code -eq 1 -and $r.Text -match '(?m)^Kept worktree: .+s-br-a1 \(has a nested repository: .+build.mirror\)') $true
    Check "VS-LANE-CLEAN-E5c $proof ... its commit still resolves" ((Get-LaneGit $bare @('rev-parse', '--verify', 'refs/heads/main')).Trim()) $bareTip
}

# E5d: a gitlink in the index with an empty directory and no nested .git: the index guard alone keeps it.
$fx = New-LaneFixture 'c-gitlink'
$w = New-LaneWorktree $fx 'gl'
git -C $w.Path update-index --add --cacheinfo "160000,$($w.Sha),sub" 2>&1 | Out-Null
New-Item -ItemType Directory -Force (Join-Path $w.Path 'sub') | Out-Null
git -C $w.Path commit -q -m 'add gitlink' 2>&1 | Out-Null
git -C $fx.Main merge -q --ff-only 'lane/s/gl-a1' 2>&1 | Out-Null
Check 'VS-LANE-CLEAN-E5d fixture: main holds the gitlink' ((Get-LaneGit $fx.Main @('ls-tree', 'main', 'sub')) -match '^160000 ') $true
Check 'VS-LANE-CLEAN-E5d fixture: the lane worktree status is clean' (Get-LaneGit $w.Path @('status', '--porcelain', '--untracked-files=all')) ''
$r = Invoke-LaneClean $fx
Check "VS-LANE-CLEAN-E5d gitlink without a nested .git: kept, exit 1 [output: $($r.Text -replace "`n", ' | ')]" ($r.Code -eq 1 -and $r.Text -match '(?m)^Kept worktree: .+s-gl-a1 \(has a submodule or nested repository\)') $true
Check 'VS-LANE-CLEAN-E5d ... directory still there' (Test-Path -LiteralPath (Join-Path $w.Path 'sub')) $true

# E5e: an ignored directory the scan cannot read keeps the worktree.
$fx = New-LaneFixture 'c-unreadable'
$w = New-LaneWorktree $fx 'ur'
$sealed = Join-Path $w.Path 'build/sealed'
Write-LaneFile $w.Path 'build/sealed/x.txt' "sealed`n"
if ($IsWindows) { icacls $sealed /deny '*S-1-1-0:(RD)' | Out-Null } else { chmod 000 $sealed }
try {
    $readable = $true
    try { [void]@([IO.DirectoryInfo]::new($sealed).EnumerateFileSystemInfos()) } catch { $readable = $false }
    if ($readable) { Observe 'VS-LANE-CLEAN-E5e' 'not run: this account reads the directory despite the deny' }
    else {
        $r = Invoke-LaneClean $fx
        Check "VS-LANE-CLEAN-E5e unreadable ignored directory: kept, exit 1 [output: $($r.Text -replace "`n", ' | ')]" ($r.Code -eq 1 -and $r.Text -match '(?m)^Kept worktree: .+s-ur-a1 \(nested repository scan failed: cannot read .+sealed') $true
        Check 'VS-LANE-CLEAN-E5e ... worktree still registered' ((Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) -match 'lane/s/ur-a1') $true
    }
} finally {
    if ($IsWindows) { icacls $sealed /remove:d '*S-1-1-0' | Out-Null } else { chmod 700 $sealed }
}

# E1: with the main checkout on a lane branch of the slug, -Into HEAD would prove that branch's work against itself.
$fx = New-LaneFixture 'c-into-head-lane'
git -C $fx.Main switch -q -c 'lane/s/x-a1' 2>&1 | Out-Null
$tip = Add-LaneCommit $fx.Main 'unmerged.txt' "only on the lane`n"
$sib = Join-Path $fx.Main '.claude/worktrees/s-y-a1'
git -C $fx.Main worktree add -q -b 'lane/s/y-a1' $sib $tip 2>&1 | Out-Null
git -C $fx.Main merge-base --is-ancestor $tip main 2>$null
Check 'VS-LANE-CLEAN-E1 fixture: the tip is not in main' $LASTEXITCODE 1
Check 'VS-LANE-CLEAN-E1 fixture: the other lane worktree is at that tip' ((Get-LaneGit $sib @('rev-parse', 'HEAD')).Trim()) $tip
$before = (Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) + "`n" + (Get-LaneGit $fx.Main @('for-each-ref'))
$r = Invoke-LaneClean $fx @() 's' 'HEAD'
Check 'VS-LANE-CLEAN-E1 -Into HEAD on a lane branch of the slug: exit 64' $r.Code 64
Check 'VS-LANE-CLEAN-E1 ... says it is a branch this run cleans' ($r.Text -match 'Usage error: -Into HEAD is a branch this run cleans') $true
Check 'VS-LANE-CLEAN-E1 ... worktree and directory still there' (Test-Path -LiteralPath (Join-Path $sib 'unmerged.txt')) $true
Check 'VS-LANE-CLEAN-E1 ... worktree list and all refs unchanged' ((Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) + "`n" + (Get-LaneGit $fx.Main @('for-each-ref'))) $before

# E2: removing the outer worktree would delete the registered worktree inside its ignored directory.
$fx = New-LaneFixture 'c-contains'
$w = New-LaneWorktree $fx 'outer'
$inner = Join-Path $w.Path 'build/inner'
git -C $fx.Main worktree add -q -b 'inner-work' $inner $fx.Base 2>&1 | Out-Null
Write-LaneFile $inner 'wip.txt' "unfinished`n"
Check 'VS-LANE-CLEAN-E2 fixture: the outer worktree status is clean' (Get-LaneGit $w.Path @('status', '--porcelain', '--untracked-files=all')) ''
Check 'VS-LANE-CLEAN-E2 fixture: the inner worktree is dirty' ((Get-LaneGit $inner @('status', '--porcelain')).Trim()) '?? wip.txt'
$r = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-E2 worktree containing another worktree: exit 1' $r.Code 1
Check 'VS-LANE-CLEAN-E2 ... outer kept with the reason' (($r.Text -match '(?m)^Kept worktree: .+s-outer-a1 \(contains another worktree: .+inner\)$') -and (Test-Path -LiteralPath $w.Path)) $true
Check 'VS-LANE-CLEAN-E2 ... inner file intact' ([IO.File]::ReadAllText((Join-Path $inner 'wip.txt'))) "unfinished`n"
Check 'VS-LANE-CLEAN-E2 ... inner registration intact' ((Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) -match '(?m)^branch refs/heads/inner-work$') $true
Check 'VS-LANE-CLEAN-E2 ... git still opens the inner worktree on its branch' ((Get-LaneGit $inner @('branch', '--show-current')).Trim()) 'inner-work'

# E3: a removal must not follow a link out of the worktree. Removed or kept, the target's content stays.
$fx = New-LaneFixture 'c-junction'
$w = New-LaneWorktree $fx 'jn'
$away = Join-Path $tmp 'lane-c-junction-away'
New-Item -ItemType Directory -Force $away, (Join-Path $w.Path 'build') | Out-Null
$sentinel = Join-Path $away 'sentinel.bin'
[IO.File]::WriteAllBytes($sentinel, [byte[]](7, 0, 255, 13, 10, 42))
$sentinelBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($sentinel))
$jl = Join-Path $w.Path 'build/link'
New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $jl -Target $away | Out-Null
try {
    Check 'VS-LANE-CLEAN-E3 fixture: the sentinel is reachable through the link' (Test-Path -LiteralPath (Join-Path $jl 'sentinel.bin')) $true
    Check 'VS-LANE-CLEAN-E3 fixture: the lane worktree status is clean' (Get-LaneGit $w.Path @('status', '--porcelain', '--untracked-files=all')) ''
    $r = Invoke-LaneClean $fx
    Observe 'VS-LANE-CLEAN-E3 run' "exit $($r.Code) | $($r.Text -replace "`n", ' | ')"
    Check 'VS-LANE-CLEAN-E3 the run reached a verdict for the worktree' ($r.Text -match '(?m)^(Removed|Kept) worktree: .+s-jn-a1 ') $true
    $sentinelAfter = if (Test-Path -LiteralPath $sentinel -PathType Leaf) { [Convert]::ToBase64String([IO.File]::ReadAllBytes($sentinel)) } else { 'missing' }
    Check 'VS-LANE-CLEAN-E3 ignored link to a directory outside the repo: sentinel byte-identical' $sentinelAfter $sentinelBefore
} finally {
    $left = Get-Item -LiteralPath $jl -Force -ErrorAction SilentlyContinue
    if ($left -and ($left.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $left.Delete() }
}

# E4: a removal that fails halfway must not free the branch through the -Apply proof. FileShare.None blocks a delete on Windows only.
if ($IsWindows) {
    $fx = New-LaneFixture 'c-held'
    $w = New-LaneWorktree $fx 'hd'
    $tip = Add-LaneCommit $w.Path 'worker.txt' "committed in the lane`n"
    $a = Invoke-LaneTool @('-Apply', '-Worktree', $w.Path, '-Base', $w.Sha)
    Check 'VS-LANE-CLEAN-E4 fixture: -Apply exit 0' $a.Code 0
    Save-LaneMain $fx
    git -C $fx.Main merge-base --is-ancestor $tip main 2>$null
    Check 'VS-LANE-CLEAN-E4 fixture: the lane tip is not an ancestor' $LASTEXITCODE 1
    Write-LaneFile $w.Path 'build/held.bin' "held open`n"
    $held = [IO.File]::Open((Join-Path $w.Path 'build/held.bin'), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
        $r = Invoke-LaneClean $fx
        Check 'VS-LANE-CLEAN-E4 ignored file held open: exit 1' $r.Code 1
        Check 'VS-LANE-CLEAN-E4 ... reported as a failed removal' ($r.Text -match '(?m)^Kept worktree: .+s-hd-a1 \(removal failed: ') $true
        Check 'VS-LANE-CLEAN-E4 ... no branch deletion printed' ($r.Text -match '(?m)^Deleted branch: ') $false
        Check 'VS-LANE-CLEAN-E4 ... lane branch still at its tip' ((Get-LaneGit $fx.Main @('rev-parse', '--verify', 'refs/heads/lane/s/hd-a1')).Trim()) $tip
        Check 'VS-LANE-CLEAN-E4 ... failure line says the directory remains and is no longer a registered worktree' ($r.Text -match '(?m)^Kept worktree: .+s-hd-a1 \(removal failed: .*the directory remains and is no longer a registered worktree\)') $true
        Check 'VS-LANE-CLEAN-E4 ... registration is gone' ((Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) -match 's-hd-a1') $false
        Check 'VS-LANE-CLEAN-E4 ... directory is still there' (Test-Path -LiteralPath $w.Path) $true
        Observe 'VS-LANE-CLEAN-E4 run' ($r.Text -replace "`n", ' | ')
        Observe 'VS-LANE-CLEAN-E4 still registered after the failed removal' ((Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) -match 'lane/s/hd-a1')
    } finally { $held.Dispose() }

    # E4b: a file held open in the worktree's git dir: git deletes the directory, then cannot drop the registration.
    $fx = New-LaneFixture 'c-held-admin'
    $w = New-LaneWorktree $fx 'ha'
    $admin = (Get-LaneGit $w.Path @('rev-parse', '--path-format=absolute', '--git-dir')).Trim()
    Write-LaneFile $admin '0-held' "held open`n"
    $held = [IO.File]::Open((Join-Path $admin '0-held'), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
        $r = Invoke-LaneClean $fx
        Observe 'VS-LANE-CLEAN-E4b run' ($r.Text -replace "`n", ' | ')
        Check 'VS-LANE-CLEAN-E4b failed removal, registration kept: exit 1' $r.Code 1
        Check 'VS-LANE-CLEAN-E4b ... failure line says it is still registered and the directory is gone' ($r.Text -match '(?m)^Kept worktree: .+s-ha-a1 \(removal failed: .*the directory is gone but it is still a registered worktree\)') $true
        Check 'VS-LANE-CLEAN-E4b ... still in the worktree list' ((Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) -match 's-ha-a1') $true
        Check 'VS-LANE-CLEAN-E4b ... lane branch kept' (Test-LaneRef $fx.Main 'refs/heads/lane/s/ha-a1') $true
    } finally { $held.Dispose() }
}

# E6a: -DryRun reports the exit code of the real run when an item is kept, and changes nothing.
$fx = New-LaneFixture 'c-dryrun-kept'
$w = New-LaneWorktree $fx 'ok'
git -C $fx.Main switch -q -c 'lane/s/left-a1' 2>&1 | Out-Null
[void](Add-LaneCommit $fx.Main 'left.txt' "unmerged`n")
git -C $fx.Main switch -q main 2>&1 | Out-Null
$before = (Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) + "`n" + (Get-LaneGit $fx.Main @('for-each-ref'))
$dry = Invoke-LaneClean $fx @('-DryRun')
Check 'VS-LANE-CLEAN-E6a -DryRun with one kept item: exit 1' $dry.Code 1
Check 'VS-LANE-CLEAN-E6a ... exactly one kept' ($dry.Text -match '(?m)^Clean: 2 removed, 1 kept$') $true
Check 'VS-LANE-CLEAN-E6a ... worktree list and refs unchanged' ((Get-LaneGit $fx.Main @('worktree', 'list', '--porcelain')) + "`n" + (Get-LaneGit $fx.Main @('for-each-ref'))) $before
Check 'VS-LANE-CLEAN-E6a ... directory still there' (Test-Path -LiteralPath (Join-Path $w.Path 'a.txt')) $true
$real = Invoke-LaneClean $fx
Check 'VS-LANE-CLEAN-E6a the real run exits with the same code' $real.Code $dry.Code
Check 'VS-LANE-CLEAN-E6a ... and keeps the same one item' ($real.Text -match '(?m)^Clean: 2 removed, 1 kept$') $true

# E6b: AC1 "without --force", read from git's own trace of the argv.
$fx = New-LaneFixture 'c-trace'
$w = New-LaneWorktree $fx 'tc'
$traceFile = Join-Path $tmp 'lane-c-trace.log'
$prevTrace = $env:GIT_TRACE
try {
    $env:GIT_TRACE = $traceFile
    $r = Invoke-LaneClean $fx
} finally {
    if ($null -eq $prevTrace) { Remove-Item Env:GIT_TRACE -ErrorAction SilentlyContinue } else { $env:GIT_TRACE = $prevTrace }
}
Check 'VS-LANE-CLEAN-E6b plain merged removal: exit 0' $r.Code 0
Check 'VS-LANE-CLEAN-E6b ... removed by the merged proof' (($r.Text -match '(?m)^Removed worktree: .+ \(lane/s/tc-a1, proof: merged ') -and -not (Test-Path -LiteralPath $w.Path)) $true
$traced = @(if (Test-Path -LiteralPath $traceFile) { [IO.File]::ReadAllLines($traceFile) | Where-Object { $_ -match 'trace: built-in: git .*\bworktree remove\b' } })
Check 'VS-LANE-CLEAN-E6b ... git traced exactly one worktree remove' $traced.Count 1
Check "VS-LANE-CLEAN-E6b ... its argv has no --force or -f [$($traced -join ' | ')]" (@($traced | Where-Object { $_ -match '(^|\s)(--force|-f)(\s|$)' }).Count) 0
