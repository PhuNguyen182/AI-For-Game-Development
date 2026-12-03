#requires -Version 7
<#
.SYNOPSIS
Worktree steps for the main session: create a lane worktree, apply its change back to the main checkout, and catch
stray writes into the main checkout around a worktree dispatch.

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
  -Snapshot <file> [-Repo <dir>]
      Records `git status --porcelain=v1 -z --untracked-files=all` of the main checkout, a SHA-256 of every listed
      file, and HEAD into <file> (JSON). Take it right before a worktree dispatch; keep <file> outside the repo.
  -Stray <file>
      Compares the main checkout now against the snapshot in <file> and prints "Stray: <path> (<before> -> <after>)"
      for every path whose status or content changed, plus a HEAD move. Last line: "Stray paths: <n>".

  <main> is the main checkout of -Repo (default: the current directory); a linked worktree resolves to its main
  checkout. Writes only in the worktree (-New, -Apply staging), the main working tree (-Apply) and the snapshot file,
  plus temp files removed before exit. Every git call takes an argv array; no command string is built from input.

.NOTES
Exit codes:
  0   done (-Stray: no stray path)
  1   -Stray: one or more stray paths
  2   the secret scan could not run (common.ps1 fails closed): nothing was applied
  3   refused: -New on an existing path or branch; -Apply on HEAD != Base, a dirty touched path, a secret, a forbidden
      file or a failed apply --check. Nothing was applied
  64  usage error: no or several modes, a missing or malformed argument, an unknown argument, a path that is not a
      worktree of this checkout, a missing or unreadable snapshot
  70  git or internal failure
#>
param(
    [switch]$New,
    [switch]$Apply,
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

# One git call as an argv array. Returns { Code, Out, Err }; stdout and stderr decoded as UTF-8.
function Invoke-Git([string]$Dir, [string[]]$GitArgs) {
    $psi = [Diagnostics.ProcessStartInfo]::new('git')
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

# ---- argument checks -------------------------------------------------------------------------------------------
if ($Rest -and @($Rest).Count) { Stop-Usage "unknown argument(s): $(@($Rest) -join ' ')" }
$modes = @()
if ($New) { $modes += '-New' }
if ($Apply) { $modes += '-Apply' }
if ($PSBoundParameters.ContainsKey('Snapshot')) { $modes += '-Snapshot' }
if ($PSBoundParameters.ContainsKey('Stray')) { $modes += '-Stray' }
if ($modes.Count -ne 1) { Stop-Usage "pick exactly one of -New, -Apply, -Snapshot <file>, -Stray <file> (got $($modes.Count))" }
$mode = $modes[0]
$allowed = @{
    '-New'      = 'New', 'Slug', 'Task', 'Attempt', 'Base', 'Repo'
    '-Apply'    = 'Apply', 'Worktree', 'Base'
    '-Snapshot' = 'Snapshot', 'Repo'
    '-Stray'    = 'Stray'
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
            Write-Output "Applied: $($changes.Count) path(s) from $wt onto $main (Base $baseSha), unstaged"
            foreach ($c in ($changes | Sort-Object Path)) { Write-Output "  $($c.Status) $($c.Path)" }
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
