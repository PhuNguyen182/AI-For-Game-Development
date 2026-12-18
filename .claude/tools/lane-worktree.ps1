#requires -Version 7
<#
.SYNOPSIS
Worktree steps for the main session: create a lane worktree, apply its change back to the main checkout, catch
stray writes into the main checkout around a worktree dispatch, and clean up a slug's worktrees, branches and tags.

.DESCRIPTION
  -New -Slug <s> -Task <t> -Attempt <n> -Base <ref> [-Repo <dir>]
      Creates the linked worktree <main>/.claude/worktrees/<s>-<t>-a<n> on the new branch lane/<s>/<t>-a<n> at <ref>.
      Refuses an existing path or branch. Prints:
        Worktree: <absolute path>
        Branch: lane/<s>/<t>-a<n>
        Base: <full sha>
      Warns on stderr when <main>/.gitignore does not ignore .claude/worktrees/.
  -Apply -Worktree <path> -Base <sha>
      Stages everything in the worktree (git add -A), takes its change against Base (tracked, untracked, binary), scans
      it with Find-AddedSecrets -NoExempt (no file is exempt: the change is agent output) and Find-ForbiddenFiles
      (.claude/hooks/common.ps1), then git apply --check and git apply
      into the main checkout's working tree. Nothing is staged or committed in the main checkout; nothing is ever reset.
      Refuses when the main checkout's HEAD is not Base, when a touched path is dirty (modified, staged or untracked) in
      the main checkout, on a secret or forbidden file, or when git apply --check fails. Prints one result line
      ("Applied: <n> path(s) ..." or "Refused: <reason>") and the touched paths, one "  <status> <path>" line each.
      A successful apply records {version, base, head, tree, utc} as lane-apply.json in the worktree's own git dir
      (the latest -Apply overwrites it): what -Clean later proves against.
  -Snapshot <file> [-Repo <dir>]
      Records `git status --porcelain=v1 -z --untracked-files=all` of the main checkout, a SHA-256 of every listed
      file, and HEAD into <file> (JSON). Take it right before a worktree dispatch; keep <file> outside the repo.
  -Stray <file>
      Compares the main checkout now against the snapshot in <file> and prints "Stray: <path> (<before> -> <after>)"
      for every path whose status or content changed, plus a HEAD move. Last line: "Stray paths: <n>".
  -Clean -Slug <s> -Into <ref> [-Worktree "<p1>;<p2>"] [-FeatureBranch] [-DryRun] [-Repo <dir>]
      Removes what slug <s> left behind, and only what is proven to be in <ref> (a local branch, or HEAD of the main
      checkout while it is on a branch). Scope: worktrees on a lane/<s>/* branch, the linked worktrees named in
      -Worktree (";"-separated; only under <main>/.claude/worktrees/, no link on the way; their branch goes only when
      it is a lane/<s>/* one), lane/<s>/* branches, backup/<s>/* tags, and feature/<s> with -FeatureBranch only.
      A worktree goes when it is clean and its HEAD is in <ref> (git worktree remove), or when it is still exactly
      what -Apply recorded and one commit in <base>..<ref> holds that change at every touched path (git worktree
      remove --force). Ignored files go with it. Never removed: a worktree outside <main>/.claude/worktrees/ or reached
      through a link, whatever its branch (its directory gone included), the main checkout, a locked worktree, one holding the
      cwd or this script, one mid merge/rebase/cherry-pick, one with a submodule or nested repository. A nested
      repository is a `.git` entry, or a bare or mirror one (HEAD file, objects/ and refs/), anywhere below the
      worktree, ignored directories included.
      A branch goes when no remaining worktree holds it and its tip is in <ref> or its worktree passed the -Apply
      proof; a tag when its commit is in <ref> or its tree is the tree of a commit there; feature/<s> when it is in
      <ref>, is not <ref> and is not checked out. Anything unproven, or whose check fails, is kept with a reason.
      Run it only while no dispatch of the slug is running: a fresh clean worktree counts as merged.
      One line per item (Removed/Deleted/Kept/Unscoped tag; -DryRun: Would remove/Would delete), last line
      "Clean: <r> removed, <k> kept".

  <main> is the main checkout of -Repo (default: the current directory); a linked worktree resolves to its main
  checkout. Writes only in the worktree (-New, -Apply staging and record), the main working tree (-Apply), the snapshot
  file and, for -Clean, the proven worktrees and refs, plus temp files removed before exit. Every git call takes an
  argv array; no command string is built from input.

.NOTES
Exit codes:
  0   done (-Stray: no stray path; -Clean: nothing kept)
  1   -Stray: one or more stray paths. -Clean: one or more items kept, a failed removal included
  2   the secret scan could not run (common.ps1 fails closed): nothing was applied
  3   refused: -New on an existing path or branch; -Apply on HEAD != Base, a dirty touched path, a secret, a forbidden
      file or a failed apply --check. Nothing was applied
  64  usage error: no or several modes, a missing or malformed argument, an unknown argument, a path that is not a
      worktree of this checkout, a missing or unreadable snapshot, an -Into that is not a local branch
  70  git or internal failure
#>
param(
    [switch]$New,
    [switch]$Apply,
    [switch]$Clean,
    [string]$Into,
    [switch]$IntoWorkingTree,
    [switch]$FeatureBranch,
    [switch]$DryRun,
    [string]$Snapshot,
    [string]$Stray,
    [string]$Slug,
    [string]$Task,
    [string]$Attempt,
    [string]$Base,
    [string]$Worktree,
    [string]$Repo,
    [Parameter(ValueFromRemainingArguments = $true)][object[]]$Rest
)
$ErrorActionPreference = 'Stop'

# A caller's GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE would override every -C below.
foreach ($v in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_OBJECT_DIRECTORY', 'GIT_COMMON_DIR', 'GIT_NAMESPACE', 'GIT_PREFIX') {
    Remove-Item "Env:$v" -ErrorAction SilentlyContinue
}

$Usage = @'
Usage:
  lane-worktree.ps1 -New -Slug <s> -Task <t> -Attempt <n> -Base <ref> [-Repo <dir>]
  lane-worktree.ps1 -Apply -Worktree <path> -Base <sha>
  lane-worktree.ps1 -Snapshot <file> [-Repo <dir>]
  lane-worktree.ps1 -Stray <file>
  lane-worktree.ps1 -Clean -Slug <s> -Into <ref> [-Worktree "<p1>;<p2>"] [-FeatureBranch] [-DryRun] [-Repo <dir>]
'@

function Stop-Usage([string]$Message) {
    [Console]::Error.WriteLine("Usage error: $Message")
    [Console]::Error.WriteLine($Usage)
    exit 64
}
function Stop-Refused([string[]]$Reasons) {
    foreach ($r in $Reasons) { Write-Output "Refused: $r" }
    exit 3
}
function Stop-Failure([string]$Message) {
    [Console]::Error.WriteLine("Failed: $Message")
    exit 70
}

$utf8 = New-Object Text.UTF8Encoding $false

# One git call as an argv array. Returns { Code, Out, Err }; stdout and stderr decoded as UTF-8. -IndexFile runs it
# against that index instead of the checkout's own.
function Invoke-Git([string]$Dir, [string[]]$GitArgs, [string]$IndexFile = '') {
    $psi = [Diagnostics.ProcessStartInfo]::new('git')
    if ($IndexFile) { $psi.Environment['GIT_INDEX_FILE'] = $IndexFile }
    foreach ($a in @('-C', $Dir, '-c', 'core.quotepath=off') + $GitArgs) { $psi.ArgumentList.Add([string]$a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8
    $psi.StandardErrorEncoding = $utf8
    $p = [Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $out = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{ Code = $p.ExitCode; Out = $out; Err = $errTask.Result.Trim() }
}
function Invoke-GitOrFail([string]$Dir, [string[]]$GitArgs) {
    $r = Invoke-Git $Dir $GitArgs
    if ($r.Code -ne 0) { Stop-Failure "git $($GitArgs -join ' ') in $Dir exited $($r.Code): $($r.Err)" }
    return $r.Out
}

# { Main; Top; Linked } for a directory inside a checkout. Main is the main checkout (the parent of the common .git).
function Resolve-Checkout([string]$Dir) {
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { Stop-Usage "not a directory: $Dir" }
    $r = Invoke-Git $Dir @('rev-parse', '--path-format=absolute', '--git-common-dir', '--git-dir', '--show-toplevel')
    if ($r.Code -ne 0) { Stop-Usage "not inside a git checkout: $Dir" }
    $lines = @($r.Out -split "`n" | ForEach-Object { $_.TrimEnd("`r") } | Where-Object { $_ })
    if ($lines.Count -ne 3) { Stop-Usage "not a checkout with a working tree: $Dir" }
    $common = $lines[0].TrimEnd('/'); $gitDir = $lines[1].TrimEnd('/'); $top = $lines[2].TrimEnd('/')
    if ((Split-Path $common -Leaf) -ne '.git') { Stop-Usage "the common git folder is not <checkout>/.git (bare repo or submodule): $common" }
    return [pscustomobject]@{
        Main   = (Split-Path $common -Parent) -replace '\\', '/'
        Top    = $top
        Linked = -not [string]::Equals($common, $gitDir, [StringComparison]::OrdinalIgnoreCase)
    }
}

# A commit-ish resolved to its full sha in $Dir, or $null.
function Resolve-Commit([string]$Dir, [string]$Ref) {
    $r = Invoke-Git $Dir @('rev-parse', '--verify', '--quiet', '--end-of-options', "$Ref^{commit}")
    if ($r.Code -ne 0) { return $null }
    return $r.Out.Trim()
}

# Entries of `git status --porcelain=v1 -z --untracked-files=all` as { XY; Path; Orig }.
function Get-StatusEntries([string]$Root) {
    $out = Invoke-GitOrFail $Root @('status', '--porcelain=v1', '-z', '--untracked-files=all')
    $tokens = $out -split "`0"
    $entries = @()
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $t = $tokens[$i]
        if ($t.Length -lt 4) { continue }
        $xy = $t.Substring(0, 2); $path = $t.Substring(3); $orig = $null
        if ($xy -match '[RC]') { $i++; if ($i -lt $tokens.Count) { $orig = $tokens[$i] } }
        $entries += [pscustomobject]@{ XY = $xy; Path = $path; Orig = $orig }
    }
    return $entries
}

function Get-ContentHash([string]$Root, [string]$Path) {
    if ($Path.EndsWith('/')) { return 'dir' }
    $full = Join-Path $Root $Path
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return 'missing' }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $fs = [IO.File]::Open($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try { return ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $fs.Dispose() }
    } catch { return 'unreadable' } finally { $sha.Dispose() }
}

function Get-Head([string]$Root) {
    $r = Invoke-Git $Root @('rev-parse', '--verify', '--quiet', 'HEAD')
    if ($r.Code -ne 0) { return '' }
    return $r.Out.Trim()
}

# ---- -Clean helpers --------------------------------------------------------------------------------------------
function Get-NormPath([string]$Path) { return [IO.Path]::GetFullPath($Path).TrimEnd('\', '/') }
function Test-Inside([string]$Child, [string]$Parent) {
    $c = Get-NormPath $Child; $p = Get-NormPath $Parent
    return $c.Equals($p, [StringComparison]::OrdinalIgnoreCase) -or $c.StartsWith($p + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
}
function Get-Short([string]$Sha) { if ($Sha.Length -gt 12) { return $Sha.Substring(0, 12) }; return $Sha }
function Join-Err([string]$Text) { return (@($Text -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join '; ') }

# 'yes' | 'no' | 'error'. Anything but a clear yes keeps the item.
function Test-Ancestor([string]$Dir, [string]$Commit, [string]$Of) {
    if ($Commit -notmatch '^[0-9a-f]{40,64}$') { return 'error' }
    $r = Invoke-Git $Dir @('merge-base', '--is-ancestor', $Commit, $Of)
    switch ($r.Code) { 0 { return 'yes' } 1 { return 'no' } default { return 'error' } }
}

# Entries of `git worktree list` as { Path; Head; Branch; Locked; Prunable; IsMain }. The first one is the main checkout.
function Get-WorktreeList([string]$Root) {
    $list = @(); $cur = $null
    foreach ($t in ((Invoke-GitOrFail $Root @('worktree', 'list', '--porcelain', '-z')) -split "`0")) {
        if ($t.StartsWith('worktree ')) {
            $cur = [pscustomobject]@{ Path = (Get-NormPath $t.Substring(9)); Head = ''; Branch = ''; Locked = $false; Prunable = $false; IsMain = ($list.Count -eq 0) }
            $list += $cur
        }
        elseif (-not $cur) { continue }
        elseif ($t.StartsWith('HEAD ')) { $cur.Head = $t.Substring(5) }
        elseif ($t.StartsWith('branch ')) { $cur.Branch = $t.Substring(7) }
        elseif ($t -eq 'locked' -or $t.StartsWith('locked ')) { $cur.Locked = $true }
        elseif ($t -eq 'prunable' -or $t.StartsWith('prunable ')) { $cur.Prunable = $true }
    }
    if (-not $list.Count) { Stop-Failure "git worktree list returned nothing in $Root" }
    return $list
}

# Branches a rebase or bisect in any worktree will return to: git lists such a worktree as detached.
function Get-BusyBranches([string]$Root) {
    $common = Join-Path $Root '.git'
    $dirs = @($common)
    $admin = Join-Path $common 'worktrees'
    if (Test-Path -LiteralPath $admin) { $dirs += @(Get-ChildItem -LiteralPath $admin -Directory -Force | ForEach-Object FullName) }
    $busy = @()
    foreach ($d in $dirs) {
        foreach ($f in 'rebase-merge/head-name', 'rebase-apply/head-name', 'BISECT_START') {
            $file = Join-Path $d $f
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
            $name = ([IO.File]::ReadAllText($file)).Trim()
            if ($name -and -not $name.StartsWith('refs/')) { $name = "refs/heads/$name" }
            if ($name) { $busy += $name }
        }
    }
    return $busy
}

# Why a worktree path (named in -Worktree or picked by its lane branch) may not be cleaned, or $null. $Full is already normalised (no ..); a junction or symlink
# anywhere below the main checkout could lead out of .claude/worktrees/.
function Find-WorktreePathProblem([string]$Full, [string]$Root) {
    $top = Get-NormPath $Root
    $home_ = Get-NormPath (Join-Path $top '.claude/worktrees')
    $cmp = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if (-not $Full.StartsWith($home_ + [IO.Path]::DirectorySeparatorChar, $cmp)) { return "not under $home_" }
    for ($p = $Full; $p.Length -gt $top.Length; $p = Split-Path $p -Parent) {
        $item = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return "goes through a link: $p" }
    }
    return $null
}

function New-Verdict([string]$Action, [string]$Detail, [string]$Head = '') {
    return [pscustomobject]@{ Action = $Action; Detail = $Detail; Head = $Head }
}

# The -Apply proof. Verdict 'applied' with the proving commit, or 'keep' with the reason.
function Test-Applied([string]$Root, [string]$Path, [string]$GitDir, [string]$Head, [string]$HeadInTarget, [string]$Target, [string]$IntoName, [string]$Unproven) {
    $recordFile = Join-Path $GitDir 'lane-apply.json'
    if (-not (Test-Path -LiteralPath $recordFile -PathType Leaf)) { return New-Verdict 'keep' "$Unproven, no -Apply record" }
    try { $rec = [IO.File]::ReadAllText($recordFile, $utf8) | ConvertFrom-Json } catch { return New-Verdict 'keep' 'unreadable -Apply record' }
    $hex = '^[0-9a-f]{40,64}$'
    if (-not $rec -or $rec.version -ne 1 -or [string]$rec.base -notmatch $hex -or [string]$rec.head -notmatch $hex -or [string]$rec.tree -notmatch $hex) { return New-Verdict 'keep' 'malformed -Apply record' }
    $base = [string]$rec.base; $tree = [string]$rec.tree
    if ((Invoke-Git $Root @('cat-file', '-e', "$base^{commit}")).Code -ne 0 -or (Invoke-Git $Root @('cat-file', '-e', "$tree^{tree}")).Code -ne 0) { return New-Verdict 'keep' 'the objects of the -Apply record are gone' }

    $headTree = Invoke-Git $Path @('rev-parse', '--verify', '--quiet', "$Head^{tree}")
    if ($headTree.Code -ne 0) { return New-Verdict 'keep' 'git cannot read the HEAD tree' }
    $headTree = $headTree.Out.Trim()
    # Commits made after -Apply may hold work a later commit reverted: each one must be the recorded tree.
    if ($Head -ne [string]$rec.head -and $HeadInTarget -ne 'yes') {
        $since = Invoke-Git $Path @('log', '--no-show-signature', '--format=%T', "$([string]$rec.head)..$Head", '--')
        if ($since.Code -ne 0) { return New-Verdict 'keep' "git log failed: $(Join-Err $since.Err)" }
        $sinceTrees = @($since.Out -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not $sinceTrees.Count -or @($sinceTrees | Where-Object { $_ -ne $tree }).Count) { return New-Verdict 'keep' 'changed since -Apply: new commits' }
    }

    # In a throwaway copy of the index: the tree staged now, then the tree on disk now.
    $index = [IO.Path]::GetTempFileName()
    try {
        $own = Join-Path $GitDir 'index'
        if (-not (Test-Path -LiteralPath $own -PathType Leaf)) { return New-Verdict 'keep' 'the worktree has no index' }
        Copy-Item -LiteralPath $own -Destination $index -Force
        $staged = Invoke-Git $Path @('write-tree') $index
        if ($staged.Code -ne 0) { return New-Verdict 'keep' "git write-tree failed: $(Join-Err $staged.Err)" }
        if ($staged.Out.Trim() -notin $tree, $headTree) { return New-Verdict 'keep' 'changed since -Apply: the index differs' }
        $add = Invoke-Git $Path @('add', '-A', '--', '.') $index
        if ($add.Code -ne 0) { return New-Verdict 'keep' "git add into a temporary index failed: $(Join-Err $add.Err)" }
        $now = Invoke-Git $Path @('write-tree') $index
        if ($now.Code -ne 0) { return New-Verdict 'keep' "git write-tree failed: $(Join-Err $now.Err)" }
        if ($now.Out.Trim() -ne $tree) { return New-Verdict 'keep' 'changed since -Apply' }
    } finally { Remove-Item -LiteralPath $index, "$index.lock" -Force -ErrorAction SilentlyContinue }

    $entries = Invoke-Git $Root @('ls-tree', '-r', '-z', $tree)
    if ($entries.Code -ne 0) { return New-Verdict 'keep' "git ls-tree failed: $(Join-Err $entries.Err)" }
    if (@($entries.Out -split "`0" | Where-Object { $_.StartsWith('160000 ') }).Count) { return New-Verdict 'keep' 'has a submodule or nested repository' }

    $diff = Invoke-Git $Root @('diff', '--no-renames', '--no-ext-diff', '--no-relative', '--name-only', '-z', $base, $tree, '--')
    if ($diff.Code -ne 0) { return New-Verdict 'keep' "git diff failed: $(Join-Err $diff.Err)" }
    $paths = @($diff.Out -split "`0" | Where-Object { $_ })
    if (-not $paths.Count) { return New-Verdict 'keep' "-Apply recorded no change and HEAD $(Get-Short $Head) is not proven in $IntoName" }
    # Pathspecs in chunks: the Windows command line is limited.
    $chunks = @(); $chunk = @(); $len = 0
    foreach ($p in $paths) {
        if ($chunk.Count -and $len + $p.Length -gt 16000) { $chunks += , $chunk; $chunk = @(); $len = 0 }
        $chunk += $p; $len += $p.Length + 3
    }
    $chunks += , $chunk

    $revs = Invoke-Git $Root @('rev-list', '--max-count=2001', "$base..$Target")
    if ($revs.Code -ne 0) { return New-Verdict 'keep' "git rev-list failed: $(Join-Err $revs.Err)" }
    $commits = @($revs.Out -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($commits.Count -gt 2000) { return New-Verdict 'keep' "more than 2000 commits between the -Apply base and $IntoName" }
    foreach ($c in $commits) {
        $same = $true
        foreach ($set in $chunks) {
            $r = Invoke-Git $Root (@('--literal-pathspecs', 'diff-tree', '-r', '--quiet', '--no-renames', $tree, $c, '--') + $set)
            if ($r.Code -eq 1) { $same = $false; break }
            if ($r.Code -ne 0) { return New-Verdict 'keep' "git diff-tree failed: $(Join-Err $r.Err)" }
        }
        if ($same) { return New-Verdict 'applied' $c $Head }
    }
    return New-Verdict 'keep' "no commit in $IntoName holds the applied change"
}

# First repository below a worktree root, ignored directories included: a `.git` file or folder, or a bare or mirror
# repository (a directory with a HEAD file, objects/ and refs/). The root's own `.git` is skipped.
# Links and junctions are listed, never entered. Returns a path, '' for none, or 'ERR:<reason>' when a directory cannot be read.
function Find-NestedGit([string]$Root) {
    $stack = [Collections.Generic.Stack[string]]::new()
    $stack.Push($Root)
    while ($stack.Count) {
        $dir = $stack.Pop()
        try { $items = @([IO.DirectoryInfo]::new($dir).EnumerateFileSystemInfos('*', [IO.SearchOption]::TopDirectoryOnly)) }
        catch { return "ERR:cannot read $dir ($($_.Exception.Message))" }
        $hasHead = $hasObjects = $hasRefs = $false    # flags, not a count: a case-sensitive disk can hold HEAD and head
        foreach ($i in $items) {
            $isDir = [bool]($i.Attributes -band [IO.FileAttributes]::Directory)
            if ($i.Name -ieq 'HEAD' -and -not $isDir) { $hasHead = $true }
            elseif ($i.Name -ieq 'objects' -and $isDir) { $hasObjects = $true }
            elseif ($i.Name -ieq 'refs' -and $isDir) { $hasRefs = $true }
            if ($i.Name -ieq '.git') { if ($dir -ne $Root) { return $i.FullName }; continue }
            if ($isDir -and -not ($i.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $stack.Push($i.FullName) }
        }
        if ($hasHead -and $hasObjects -and $hasRefs -and $dir -ne $Root) { return $dir }
    }
    return ''
}

# Whether one worktree may go: verdict 'merged' | 'applied' | 'keep'. Removes nothing.
function Test-Worktree($Entry, $All, [string]$Root, [string]$Target, [string]$IntoName, [string]$LanePrefix) {
    if ($Entry.IsMain) { return New-Verdict 'keep' 'main checkout' }
    if ($Entry.Branch.StartsWith('refs/heads/lane/') -and -not $Entry.Branch.StartsWith($LanePrefix, [StringComparison]::Ordinal)) { return New-Verdict 'keep' 'lane of another slug' }
    # Before any proof, a gone directory included: a worktree placed elsewhere is the main GD's own, whatever its branch.
    $outside = Find-WorktreePathProblem $Entry.Path $Root
    if ($outside) { return New-Verdict 'keep' $outside }
    if ($Entry.Locked) { return New-Verdict 'keep' 'locked' }
    foreach ($cwd in (Get-Location).ProviderPath, [Environment]::CurrentDirectory) {
        if ($cwd -and (Test-Inside $cwd $Entry.Path)) { return New-Verdict 'keep' 'holds the current directory' }
    }
    if (Test-Inside $PSScriptRoot $Entry.Path) { return New-Verdict 'keep' 'holds the running script' }
    foreach ($o in $All) {
        if ($o.Path -ne $Entry.Path -and (Test-Inside $o.Path $Entry.Path)) { return New-Verdict 'keep' "contains another worktree: $($o.Path)" }
    }
    if (-not (Test-Path -LiteralPath $Entry.Path)) {
        if ((Test-Ancestor $Root $Entry.Head $Target) -eq 'yes') { return New-Verdict 'merged' $Entry.Head $Entry.Head }
        return New-Verdict 'keep' "directory is gone and HEAD $(Get-Short $Entry.Head) is not proven in $IntoName"
    }
    if ($Entry.Prunable) { return New-Verdict 'keep' 'git marks it prunable but the directory exists' }
    # Before any removal proof: a repository inside an ignored directory is invisible to git status and the index.
    $nested = Find-NestedGit $Entry.Path
    if ($nested.StartsWith('ERR:')) { return New-Verdict 'keep' "nested repository scan failed: $($nested.Substring(4))" }
    if ($nested) { return New-Verdict 'keep' "has a nested repository: $nested" }
    $rp = Invoke-Git $Entry.Path @('rev-parse', '--path-format=absolute', '--git-dir', '--show-toplevel')
    if ($rp.Code -ne 0) { return New-Verdict 'keep' "git cannot read it: $(Join-Err $rp.Err)" }
    $lines = @($rp.Out -split "`n" | ForEach-Object { $_.TrimEnd("`r") } | Where-Object { $_ })
    if ($lines.Count -ne 2 -or (Get-NormPath $lines[1]) -ne $Entry.Path) { return New-Verdict 'keep' 'git resolves the directory to another checkout' }
    $gitDir = $lines[0]
    foreach ($m in 'MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply', 'sequencer', 'BISECT_LOG') {
        if (Test-Path -LiteralPath (Join-Path $gitDir $m)) { return New-Verdict 'keep' "merge, rebase or cherry-pick in progress ($m)" }
    }
    $head = Resolve-Commit $Entry.Path 'HEAD'
    if (-not $head) { return New-Verdict 'keep' 'HEAD is not a commit' }
    $flags = Invoke-Git $Entry.Path @('ls-files', '-v', '-z')
    if ($flags.Code -ne 0) { return New-Verdict 'keep' "git ls-files failed: $(Join-Err $flags.Err)" }
    if (@($flags.Out -split "`0" | Where-Object { $_ -cmatch '^[a-zS] ' }).Count) { return New-Verdict 'keep' 'assume-unchanged or skip-worktree files can hide changes' }
    $staged = Invoke-Git $Entry.Path @('ls-files', '-s', '-z')
    if ($staged.Code -ne 0) { return New-Verdict 'keep' "git ls-files failed: $(Join-Err $staged.Err)" }
    if (@($staged.Out -split "`0" | Where-Object { $_.StartsWith('160000 ') }).Count) { return New-Verdict 'keep' 'has a submodule or nested repository' }
    $status = Invoke-Git $Entry.Path @('status', '--porcelain=v1', '-z', '--untracked-files=all', '--ignore-submodules=none')
    if ($status.Code -ne 0) { return New-Verdict 'keep' "git status failed: $(Join-Err $status.Err)" }
    $inTarget = Test-Ancestor $Root $head $Target
    if (-not $status.Out -and $inTarget -eq 'yes') { return New-Verdict 'merged' $head $head }
    $unproven = if ($status.Out) { 'uncommitted or untracked changes' } else { "HEAD $(Get-Short $head) is not in $IntoName" }
    return Test-Applied $Root $Entry.Path $gitDir $head $inTarget $Target $IntoName $unproven
}

# ---- argument checks -------------------------------------------------------------------------------------------
if ($Rest -and @($Rest).Count) { Stop-Usage "unknown argument(s): $(@($Rest) -join ' ')" }
$modes = @()
if ($New) { $modes += '-New' }
if ($Apply) { $modes += '-Apply' }
if ($Clean) { $modes += '-Clean' }
if ($PSBoundParameters.ContainsKey('Snapshot')) { $modes += '-Snapshot' }
if ($PSBoundParameters.ContainsKey('Stray')) { $modes += '-Stray' }
if ($modes.Count -ne 1) { Stop-Usage "pick exactly one of -New, -Apply, -Clean, -Snapshot <file>, -Stray <file> (got $($modes.Count))" }
$mode = $modes[0]
$allowed = @{
    '-New'      = 'New', 'Slug', 'Task', 'Attempt', 'Base', 'Repo'
    '-Apply'    = 'Apply', 'Worktree', 'Base'
    '-Snapshot' = 'Snapshot', 'Repo'
    '-Stray'    = 'Stray'
    '-Clean'    = 'Clean', 'Slug', 'Into', 'Worktree', 'FeatureBranch', 'DryRun', 'Repo'
}
foreach ($k in $PSBoundParameters.Keys) {
    if ($k -eq 'Rest') { continue }
    if ($allowed[$mode] -notcontains $k) { Stop-Usage "-$k does not go with $mode" }
}
$repoDir = if ($Repo) { $Repo } else { (Get-Location).Path }

try {
    switch ($mode) {
        # ---- -New ----------------------------------------------------------------------------------------------
        '-New' {
            $namePart = '^[A-Za-z0-9][A-Za-z0-9._-]*$'
            if (-not $Slug -or $Slug -notmatch $namePart -or $Slug.Contains('..')) { Stop-Usage '-Slug <s>: letters, digits, . _ - (no leading punctuation, no ..)' }
            if (-not $Task -or $Task -notmatch $namePart -or $Task.Contains('..')) { Stop-Usage '-Task <t>: letters, digits, . _ - (no leading punctuation, no ..)' }
            if (-not $Attempt -or $Attempt -notmatch '^[1-9][0-9]{0,3}$') { Stop-Usage '-Attempt <n>: a whole number from 1' }
            if (-not $Base -or $Base.StartsWith('-')) { Stop-Usage '-Base <ref>: a commit-ish, not an option' }
            $co = Resolve-Checkout $repoDir
            $main = $co.Main
            $sha = Resolve-Commit $main $Base
            if (-not $sha) { Stop-Usage "-Base $Base is not a commit in $main" }
            $name = "$Slug-$Task-a$Attempt"
            $branch = "lane/$Slug/$Task-a$Attempt"
            if ((Invoke-Git $main @('check-ref-format', '--branch', $branch)).Code -ne 0) { Stop-Usage "not a valid branch name: $branch" }
            $path = [IO.Path]::GetFullPath((Join-Path $main ".claude/worktrees/$name"))
            $refused = @()
            if (Test-Path -LiteralPath $path) { $refused += "path exists: $path" }
            if ((Invoke-Git $main @('show-ref', '--verify', '--quiet', "refs/heads/$branch")).Code -eq 0) { $refused += "branch exists: $branch" }
            if ($refused.Count) { Stop-Refused $refused }
            if ((Invoke-Git $main @('check-ignore', '-q', '--no-index', ".claude/worktrees/$name/x")).Code -ne 0) {
                [Console]::Error.WriteLine("Warning: $main/.gitignore does not ignore .claude/worktrees/ - the worktree shows as untracked in the main checkout.")
            }
            [void](Invoke-GitOrFail $main @('worktree', 'add', '-b', $branch, '--', $path, $sha))
            Write-Output "Worktree: $path"
            Write-Output "Branch: $branch"
            Write-Output "Base: $sha"
            exit 0
        }

        # ---- -Apply --------------------------------------------------------------------------------------------
        '-Apply' {
            if (-not $Worktree) { Stop-Usage '-Worktree <path> is required' }
            if (-not $Base -or $Base -notmatch '^[0-9a-fA-F]{7,64}$') { Stop-Usage '-Base <sha>: the hex sha -New printed' }
            $co = Resolve-Checkout $Worktree
            if (-not $co.Linked) { Stop-Usage "-Worktree is a main checkout, not a linked worktree: $Worktree" }
            $wt = $co.Top
            $main = $co.Main
            $mainCo = Resolve-Checkout $main
            if ($mainCo.Linked) { Stop-Usage "the main checkout of $Worktree is not a checkout: $main" }
            $baseSha = Resolve-Commit $main $Base
            if (-not $baseSha) { Stop-Usage "-Base $Base is not a commit in $main" }

            # 1. The main checkout must still sit on Base: a change taken against Base applies only there.
            $head = Get-Head $main
            if ($head -ne $baseSha) { Stop-Refused @("main checkout HEAD $head is not Base $baseSha") }

            # 2. The worktree's whole change, tracked and untracked, staged in the worktree's own index.
            [void](Invoke-GitOrFail $wt @('add', '-A', '--', '.'))
            # common.ps1 functions call git directly and Block (exit 2) on failure: the scan fails closed.
            . (Join-Path $PSScriptRoot '../hooks/common.ps1')
            $diffOpts = @('--no-ext-diff', '--no-textconv', '--no-color', '--no-relative', '--src-prefix=a/', '--dst-prefix=b/')
            $changes = @(Get-GitRawChanges $wt (@('diff', '--cached') + $diffOpts + @($baseSha)))
            if ($changes.Count -eq 0) {
                Write-Output "Applied: 0 paths (the worktree has no change against Base $baseSha)"
                exit 0
            }

            # 3. Secrets and files that never enter git. Samples are redacted by Find-Secrets. -NoExempt: the worktree is an
            # agent's output, so the files the hooks exempt (.claude/hooks/*.ps1 and the rest) are scanned too.
            $problems = @()
            $textDiff = Get-GitDiffText $wt (@('diff', '--cached', '--text', '--unified=0') + $diffOpts + @($baseSha))
            $problems += @(Find-AddedSecrets $textDiff -NoExempt)
            $problems += @(Find-ForbiddenFiles $wt $changes)
            if ($problems.Count) { Stop-Refused $problems }

            # 4. A touched path that is dirty in the main checkout would be overwritten or merged blind.
            $dirty = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $dirtyDirs = @()
            foreach ($e in (Get-StatusEntries $main)) {
                foreach ($p in @($e.Path, $e.Orig)) {
                    if (-not $p) { continue }
                    if ($p.EndsWith('/')) { $dirtyDirs += $p } else { [void]$dirty.Add($p) }
                }
            }
            $overlap = @()
            foreach ($c in $changes) {
                $p = $c.Path
                $hit = $dirty.Contains($p)
                if (-not $hit) { foreach ($d in $dirtyDirs) { if ($p.StartsWith($d, [StringComparison]::OrdinalIgnoreCase)) { $hit = $true; break } } }
                if ($hit) { $overlap += "touched path is dirty in the main checkout: $p" }
            }
            if ($overlap.Count) { Stop-Refused $overlap }

            # 5. The binary patch, checked then applied to the main working tree only (no --index: nothing staged).
            $patch = [IO.Path]::GetTempFileName()
            try {
                [void](Invoke-GitOrFail $wt (@('diff', '--cached', '--binary', '--full-index') + $diffOpts + @($baseSha, "--output=$patch")))
                $check = Invoke-Git $main @('apply', '--check', '--whitespace=nowarn', '--', $patch)
                if ($check.Code -ne 0) {
                    $why = (@($check.Err -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join '; ')
                    Stop-Refused @("git apply --check failed: $why")
                }
                $applied = Invoke-Git $main @('apply', '--whitespace=nowarn', '--', $patch)
                if ($applied.Code -ne 0) { Stop-Failure "git apply failed after a clean --check (inspect the main checkout before any retry): $($applied.Err)" }
            } finally { Remove-Item -LiteralPath $patch -Force -ErrorAction SilentlyContinue }
            # What -Clean proves against. The change is already applied, so a failure here only costs that proof.
            try {
                $gitDir = (Invoke-Git $wt @('rev-parse', '--path-format=absolute', '--git-dir')).Out.Trim()
                $tree = Invoke-Git $wt @('write-tree')
                if (-not $gitDir -or $tree.Code -ne 0) { throw "git: $($tree.Err)" }
                $record = [ordered]@{ version = 1; base = $baseSha; head = (Get-Head $wt); tree = $tree.Out.Trim(); utc = [DateTime]::UtcNow.ToString('o') }
                [IO.File]::WriteAllText((Join-Path $gitDir 'lane-apply.json'), ($record | ConvertTo-Json), $utf8)
            } catch {
                [Console]::Error.WriteLine("Warning: the -Apply record was not written ($($_.Exception.Message)); -Clean will keep this worktree.")
            }
            Write-Output "Applied: $($changes.Count) path(s) from $wt onto $main (Base $baseSha), unstaged"
            foreach ($c in ($changes | Sort-Object Path)) { Write-Output "  $($c.Status) $($c.Path)" }
            exit 0
        }

        # ---- -Clean --------------------------------------------------------------------------------------------
        '-Clean' {
            $namePart = '^[A-Za-z0-9][A-Za-z0-9._-]*$'
            if (-not $Slug -or $Slug -notmatch $namePart -or $Slug.Contains('..')) { Stop-Usage '-Slug <s>: letters, digits, . _ - (no leading punctuation, no ..)' }
            if (-not $Into -or $Into.StartsWith('-')) { Stop-Usage '-Into <ref>: the branch that must already hold the work' }
            $env:GIT_OPTIONAL_LOCKS = '0'          # status must not rewrite a worktree's index
            $env:GIT_NO_REPLACE_OBJECTS = '1'      # proofs read the real history
            $main = (Resolve-Checkout $repoDir).Main
            $lanePrefix = "refs/heads/lane/$Slug/"
            $tagPrefix = "refs/tags/backup/$Slug/"
            if ($Into -match "^(refs/heads/)?lane/$([regex]::Escape($Slug))/") { Stop-Usage "-Into $Into is a branch this run cleans" }
            $target = Resolve-Commit $main $Into
            if (-not $target) { Stop-Usage "-Into $Into is not a commit in $main" }
            # Only a branch proves anything: a sha, a tag or a detached HEAD may be the very work being deleted.
            $intoRef = (Invoke-Git $main @('rev-parse', '--symbolic-full-name', $Into)).Out.Trim()
            if (-not $intoRef.StartsWith('refs/heads/')) { Stop-Usage "-Into $Into is not a local branch (nor HEAD on one)" }
            if ($intoRef.StartsWith($lanePrefix, [StringComparison]::OrdinalIgnoreCase)) { Stop-Usage "-Into $Into is a branch this run cleans" }
            $intoName = $intoRef.Substring(11)

            $all = @(Get-WorktreeList $main)
            $scope = @($all | Where-Object { -not $_.IsMain -and $_.Branch.StartsWith($lanePrefix, [StringComparison]::Ordinal) })
            if ($PSBoundParameters.ContainsKey('Worktree')) {
                $given = @($Worktree -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                if (-not $given.Count) { Stop-Usage '-Worktree "<p1>;<p2>": at least one path' }
                foreach ($g in $given) {
                    $full = Get-NormPath ([IO.Path]::GetFullPath($g, (Get-Location).ProviderPath))
                    $bad = Find-WorktreePathProblem $full $main
                    if ($bad) { Stop-Usage "-Worktree $g is $bad" }
                    $hit = $all | Where-Object { $_.Path -eq $full } | Select-Object -First 1
                    if (-not $hit) { Stop-Usage "-Worktree is not a linked worktree of $($main): $g" }
                    if ($hit.IsMain) { Stop-Usage "-Worktree is the main checkout, not a linked worktree: $g" }
                    if (-not @($scope | Where-Object { $_.Path -eq $hit.Path }).Count) { $scope += $hit }
                }
            }

            $removed = 0; $kept = 0
            $gone = @()            # paths removed (under -DryRun: that would be)
            $appliedTips = @{}     # branch ref -> the HEAD that passed the -Apply proof in this run
            foreach ($e in $scope) {
                $label = if ($e.Branch) { $e.Branch.Substring(11) } else { 'detached' }
                try { $v = Test-Worktree $e $all $main $target $intoName $lanePrefix }
                catch { $v = New-Verdict 'keep' "check failed: $($_.Exception.Message)" }
                if ($v.Action -eq 'keep') { Write-Output "Kept worktree: $($e.Path) ($($v.Detail))"; $kept++; continue }
                $proof = "$($v.Action) $(Get-Short $v.Detail)"
                if ($DryRun) { Write-Output "Would remove worktree: $($e.Path) ($label, proof: $proof)" }
                else {
                    # One --force at most: git still refuses a locked worktree.
                    $rmArgs = @('worktree', 'remove') + @(if ($v.Action -eq 'applied') { '--force' }) + @('--', $e.Path)
                    $rm = Invoke-Git $main $rmArgs
                    if ($rm.Code -ne 0) {
                        # git may have dropped the directory, the registration, both or neither.
                        # Not Get-WorktreeList: it exits on failure, and the other items still need their turn.
                        $list = Invoke-Git $main @('worktree', 'list', '--porcelain', '-z')
                        if ($list.Code -ne 0) { $state = 'state unknown' }
                        else {
                            $still = @($list.Out -split "`0" | Where-Object { $_.StartsWith('worktree ') -and (Get-NormPath $_.Substring(9)) -eq $e.Path }).Count
                            $there = Test-Path -LiteralPath $e.Path
                            $state = if ($still -and $there) { 'the directory remains and it is still a registered worktree' }
                                elseif ($still) { 'the directory is gone but it is still a registered worktree' }
                                elseif ($there) { 'the directory remains and is no longer a registered worktree' }
                                else { 'the directory is gone and it is no longer a registered worktree' }
                        }
                        Write-Output "Kept worktree: $($e.Path) (removal failed: $(Join-Err $rm.Err); $state)"; $kept++; continue
                    }
                    Write-Output "Removed worktree: $($e.Path) ($label, proof: $proof)"
                }
                $removed++; $gone += $e.Path
                if ($v.Action -eq 'applied' -and $e.Branch) { $appliedTips[$e.Branch] = $v.Head }
            }

            $remaining = @(Get-WorktreeList $main | Where-Object { $gone -notcontains $_.Path })
            $busy = @(Get-BusyBranches $main)
            $refs = @(foreach ($line in ((Invoke-GitOrFail $main @('for-each-ref', '--format=%(objectname) %(refname)', 'refs/heads/', 'refs/tags/backup/')) -split "`n")) {
                if ($line -match '^([0-9a-f]+) (.+?)\s*$') { [pscustomobject]@{ Oid = $Matches[1]; Name = $Matches[2] } }
            })

            $branches = @($refs | Where-Object { $_.Name.StartsWith($lanePrefix, [StringComparison]::Ordinal) })
            if ($FeatureBranch) { $branches += @($refs | Where-Object { $_.Name -ceq "refs/heads/feature/$Slug" }) }
            foreach ($b in $branches) {
                $holder = $remaining | Where-Object { $_.Branch -ceq $b.Name } | Select-Object -First 1
                $why = $null
                if ($b.Name -ceq $intoRef) { $why = 'it is the -Into branch' }
                elseif ($holder) { $why = "checked out at $($holder.Path)" }
                elseif ($busy -ccontains $b.Name) { $why = 'a rebase or bisect in progress uses it' }
                # The -Apply proof frees a lane branch only; feature/<s> goes by ancestry alone.
                elseif ((Test-Ancestor $main $b.Oid $target) -ne 'yes' -and -not ($b.Name.StartsWith($lanePrefix, [StringComparison]::Ordinal) -and $appliedTips.ContainsKey($b.Name) -and $appliedTips[$b.Name] -ceq $b.Oid)) { $why = "tip $(Get-Short $b.Oid) is not proven in $intoName" }
                if ($why) { Write-Output "Kept branch: $($b.Name) ($why)"; $kept++; continue }
                if ($DryRun) { Write-Output "Would delete branch: $($b.Name) ($(Get-Short $b.Oid))" }
                else {
                    $del = Invoke-Git $main @('update-ref', '-d', $b.Name, $b.Oid)
                    if ($del.Code -ne 0) { Write-Output "Kept branch: $($b.Name) (deletion failed: $(Join-Err $del.Err))"; $kept++; continue }
                    Write-Output "Deleted branch: $($b.Name) ($(Get-Short $b.Oid))"
                }
                $removed++
            }

            $trees = $null
            foreach ($t in @($refs | Where-Object { $_.Name.StartsWith('refs/tags/backup/', [StringComparison]::Ordinal) })) {
                if (-not $t.Name.Substring(17).Contains('/')) { Write-Output "Unscoped tag: $($t.Name.Substring(10)) (not deleted: no slug)"; continue }
                if (-not $t.Name.StartsWith($tagPrefix, [StringComparison]::Ordinal)) { continue }
                $commit = Resolve-Commit $main $t.Oid
                $proven = $false
                if ($commit) {
                    if ((Test-Ancestor $main $commit $target) -eq 'yes') { $proven = $true }
                    else {
                        if ($null -eq $trees) {
                            $trees = [Collections.Generic.HashSet[string]]::new()
                            $log = Invoke-Git $main @('log', '--no-show-signature', '--format=%T', $target, '--')
                            if ($log.Code -eq 0) { foreach ($x in ($log.Out -split "`n")) { if ($x.Trim()) { [void]$trees.Add($x.Trim()) } } }
                        }
                        $tt = Invoke-Git $main @('rev-parse', '--verify', '--quiet', "$commit^{tree}")
                        $proven = $tt.Code -eq 0 -and $trees.Contains($tt.Out.Trim())
                    }
                }
                if (-not $proven) { Write-Output "Kept tag: $($t.Name) (its commit is not proven in $intoName)"; $kept++; continue }
                if ($DryRun) { Write-Output "Would delete tag: $($t.Name) ($(Get-Short $t.Oid))" }
                else {
                    $del = Invoke-Git $main @('update-ref', '-d', $t.Name, $t.Oid)
                    if ($del.Code -ne 0) { Write-Output "Kept tag: $($t.Name) (deletion failed: $(Join-Err $del.Err))"; $kept++; continue }
                    Write-Output "Deleted tag: $($t.Name) ($(Get-Short $t.Oid))"
                }
                $removed++
            }

            Write-Output "Clean: $removed removed, $kept kept"
            if ($kept) { exit 1 }
            exit 0
        }

        # ---- -Snapshot -----------------------------------------------------------------------------------------
        '-Snapshot' {
            if (-not $Snapshot) { Stop-Usage '-Snapshot <file> needs a file path' }
            $main = (Resolve-Checkout $repoDir).Main
            $file = [IO.Path]::GetFullPath($Snapshot, (Get-Location).Path)
            if (Test-Path -LiteralPath $file -PathType Container) { Stop-Usage "-Snapshot names a directory: $file" }
            $entries = @(foreach ($e in (Get-StatusEntries $main)) {
                [ordered]@{ xy = $e.XY; path = $e.Path; orig = $e.Orig; hash = (Get-ContentHash $main $e.Path) }
            })
            $doc = [ordered]@{ version = 1; root = $main; head = (Get-Head $main); entries = $entries }
            $dir = Split-Path $file -Parent
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
            [IO.File]::WriteAllText($file, ($doc | ConvertTo-Json -Depth 5), $utf8)
            Write-Output "Snapshot: $file ($($entries.Count) dirty path(s) in $main)"
            exit 0
        }

        # ---- -Stray --------------------------------------------------------------------------------------------
        '-Stray' {
            if (-not $Stray) { Stop-Usage '-Stray <file> needs a file path' }
            $file = [IO.Path]::GetFullPath($Stray, (Get-Location).Path)
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Stop-Usage "no snapshot at $file" }
            try { $doc = [IO.File]::ReadAllText($file, $utf8) | ConvertFrom-Json } catch { Stop-Usage "unreadable snapshot: $file" }
            if (-not $doc -or $doc.version -ne 1 -or -not $doc.root) { Stop-Usage "not a lane-worktree snapshot: $file" }
            $main = [string]$doc.root
            $mainCo = Resolve-Checkout $main
            if ($mainCo.Linked) { Stop-Usage "the snapshot root is not a main checkout: $main" }
            # The snapshot file itself, when it sits inside the checkout, is not a stray.
            $rootSlash = ($main -replace '\\', '/').TrimEnd('/') + '/'
            $fileSlash = $file -replace '\\', '/'
            $self = if ($fileSlash.StartsWith($rootSlash, [StringComparison]::OrdinalIgnoreCase)) { $fileSlash.Substring($rootSlash.Length) } else { $null }

            $before = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
            foreach ($e in @($doc.entries)) { if ($e) { $before[[string]$e.path] = $e } }
            $after = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
            foreach ($e in (Get-StatusEntries $main)) {
                $after[$e.Path] = [pscustomobject]@{ xy = $e.XY; path = $e.Path; orig = $e.Orig; hash = (Get-ContentHash $main $e.Path) }
            }
            $keys = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
            foreach ($k in $before.Keys) { [void]$keys.Add($k) }
            foreach ($k in $after.Keys) { [void]$keys.Add($k) }
            $n = 0
            foreach ($k in $keys) {
                if ($self -and [string]::Equals($k, $self, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $b = if ($before.ContainsKey($k)) { $before[$k] } else { $null }
                $a = if ($after.ContainsKey($k)) { $after[$k] } else { $null }
                $bs = if ($b) { "'$($b.xy)'" } else { 'clean' }
                $as = if ($a) { "'$($a.xy)'" } else { 'clean' }
                if ($b -and $a -and $b.xy -eq $a.xy -and $b.hash -eq $a.hash -and [string]$b.orig -eq [string]$a.orig) { continue }
                if ($b -and $a -and $b.xy -eq $a.xy) { $as += ' content changed' }
                Write-Output "Stray: $k ($bs -> $as)"
                $n++
            }
            $head = Get-Head $main
            if ($head -ne [string]$doc.head) { Write-Output "Stray: HEAD ($($doc.head) -> $head)"; $n++ }
            Write-Output "Stray paths: $n"
            if ($n) { exit 1 }
            exit 0
        }
    }
}
catch {
    Stop-Failure "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
}
