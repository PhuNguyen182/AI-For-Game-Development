# Part `githooks` of run.ps1 (dot-sourced: shares Check, Observe, Join-Output, Invoke-HookUtf8, $hooks, $tmp, $fakeKey, $shell).
# The native git hooks: the sh templates in .claude/vendors/githooks run by a real git through core.hooksPath, and
# pre-commit.ps1 / pre-push.ps1 -Native behind them. Every secret is built at runtime from $fakeKey.
# Ids: HK-NATIVE-COMMIT-{block,clean,nopwsh}, HK-NATIVE-PUSH, HK-NATIVE-SECRET-{commit,push}, HK-LFS-{chain,post,missing,none},
# HK-EVIDENCE-RAW-{jsonl,patch}.
#
# The tools each case may see are set through PATH. Git for Windows puts its own bin folders (one holds the real git-lfs)
# and $HOME/bin ahead of PATH for every hook: HOME points at a fixture folder whose bin/ holds the fake git-lfs, so the fake
# wins there, and the "no git-lfs" cases run the hook with sh directly, where PATH is exactly what the case sets.

# Invoke-HookUtf8 needs ConvertTo-NativeArg: the main body loads common.ps1, and -Part githooks skips that body.
if (-not (Get-Command ConvertTo-NativeArg -ErrorAction SilentlyContinue)) { . (Join-Path $hooks 'common.ps1') }
$ghOnWindows = $env:OS -eq 'Windows_NT'
$ghRoot = Join-Path $tmp 'githooks'
$ghHome = Join-Path $ghRoot 'home'
$ghFakeBin = Join-Path $ghHome 'bin'
$ghTemplates = (Resolve-Path (Join-Path $hooks '../vendors/githooks')).Path
$ghGitignore = (Resolve-Path (Join-Path $hooks '../../.gitignore')).Path
New-Item -ItemType Directory -Force $ghFakeBin | Out-Null

# git from its exec-path folder: that folder holds git and no git-lfs, unlike Git for Windows' bin and cmd folders.
$ghGitCore = [string](git --exec-path 2>$null)
$ghGitExe = Join-Path $ghGitCore $(if ($ghOnWindows) { 'git.exe' } else { 'git' })
if (-not (Test-Path -LiteralPath $ghGitExe)) { $ghGitExe = (Get-Command git -CommandType Application | Select-Object -First 1).Source }

# sh: on PATH, or Git for Windows' usr/bin above the exec-path folder.
$ghSh = $null
$ghShCmd = Get-Command sh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($ghShCmd) { $ghSh = $ghShCmd.Source }
else {
    $ghDir = $ghGitCore
    for ($ghI = 0; $ghI -lt 5 -and $ghDir -and -not $ghSh; $ghI++) {
        foreach ($ghRel in 'usr/bin/sh.exe', 'bin/sh.exe') { $ghTry = Join-Path $ghDir $ghRel; if (Test-Path -LiteralPath $ghTry) { $ghSh = $ghTry; break } }
        $ghDir = Split-Path $ghDir
    }
}
Check 'githooks: sh found to run the hook templates' ([bool]$ghSh) $true

# The PowerShell running this suite (pwsh 7, or Windows PowerShell 5.1), and Windows PowerShell for the fallback case.
$ghPsName = Split-Path $shell -Leaf
$ghPsCmd = Get-Command $ghPsName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$ghPsDir = if ($ghPsCmd) { Split-Path $ghPsCmd.Source } else { Split-Path $shell }
$ghWinPsDir = $null
if ($ghOnWindows) {
    $ghTry = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0'
    if (Test-Path -LiteralPath (Join-Path $ghTry 'powershell.exe')) { $ghWinPsDir = $ghTry }
}

# Off Windows the tool folders (/usr/bin) may hold git-lfs and every PowerShell: each case gets a folder of links instead.
function New-GhToolDir([string]$Name, [string[]]$Tools) {
    $d = Join-Path $ghRoot "tools-$Name"
    New-Item -ItemType Directory -Force $d | Out-Null
    foreach ($t in $Tools) {
        $src = Get-Command $t -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($src) { New-Item -ItemType SymbolicLink -Force -Path (Join-Path $d $t) -Target $src.Source | Out-Null }
    }
    return $d
}
$ghSep = [IO.Path]::PathSeparator
if ($ghOnWindows) {
    $ghShDir = Split-Path ([string]$ghSh)
    $ghPathPs = (@($ghFakeBin, $ghGitCore, $ghShDir, $ghPsDir) -join $ghSep)
    $ghPathWinPs = if ($ghWinPsDir) { @($ghFakeBin, $ghGitCore, $ghShDir, $ghWinPsDir) -join $ghSep } else { $null }
    $ghPathNoPs = (@($ghFakeBin, $ghGitCore, $ghShDir) -join $ghSep)
    $ghPathNoLfs = (@($ghGitCore, $ghShDir, $ghPsDir) -join $ghSep)
}
else {
    $ghBase = @('sh', 'cat', 'grep', 'git')
    $ghPathPs = (@($ghFakeBin, (New-GhToolDir 'ps' ($ghBase + $ghPsName)), $ghGitCore) -join $ghSep)
    $ghPathWinPs = $null
    $ghPathNoPs = (@($ghFakeBin, (New-GhToolDir 'nops' $ghBase), $ghGitCore) -join $ghSep)
    $ghPathNoLfs = (@((New-GhToolDir 'nolfs' ($ghBase + $ghPsName)), $ghGitCore) -join $ghSep)
}

# The fake git-lfs: one "ARGS <args>" line per call, the stdin lines for pre-push, then END.
$ghLfsLog = Join-Path $ghRoot 'lfs.log'
$ghFakeLfs = Join-Path $ghFakeBin 'git-lfs'
[IO.File]::WriteAllText($ghFakeLfs, "#!/bin/sh`n{`n    printf 'ARGS %s\n' `"`$*`"`n    if [ `"`$1`" = pre-push ]; then cat; fi`n    printf 'END\n'`n} >> `"`$GH_FAKE_LFS_LOG`"`nexit 0`n")
if (-not $ghOnWindows) { chmod +x $ghFakeLfs }
function Read-GhLfsLog { if (Test-Path -LiteralPath $ghLfsLog) { return ([IO.File]::ReadAllText($ghLfsLog) -replace "`r", '') }; return '' }
function Clear-GhLfsLog { Remove-Item -LiteralPath $ghLfsLog -Force -ErrorAction SilentlyContinue }

# git with the case's PATH, HOME on the fixture (no user config, the fake git-lfs first) and the fake's log file.
function Invoke-GhGit([string]$Repo, [string[]]$GitArgs, [string]$PathEnv = $ghPathPs) {
    $saved = @($env:PATH, $env:HOME, $env:GH_FAKE_LFS_LOG)
    $env:PATH = $PathEnv; $env:HOME = $ghHome; $env:GH_FAKE_LFS_LOG = ($ghLfsLog -replace '\\', '/')
    try {
        $out = & $ghGitExe -C $Repo -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c core.autocrlf=false @GitArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally { $env:PATH = $saved[0]; $env:HOME = $saved[1]; $env:GH_FAKE_LFS_LOG = $saved[2] }
    return @{ Code = $code; Out = (Join-Output $out) }
}

# A hook template run with sh directly, as git runs it (working folder = the repository root), with exactly $PathEnv.
function Invoke-GhHook([string]$Repo, [string]$Hook, [string[]]$HookArgs, [string]$Stdin, [string]$PathEnv) {
    $saved = @($env:PATH, $env:HOME, $env:GH_FAKE_LFS_LOG)
    $env:PATH = $PathEnv; $env:HOME = $ghHome; $env:GH_FAKE_LFS_LOG = ($ghLfsLog -replace '\\', '/')
    Push-Location -LiteralPath $Repo
    try {
        $out = $Stdin | & $ghSh ((Join-Path $Repo ".githooks/$Hook") -replace '\\', '/') @HookArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally { Pop-Location; $env:PATH = $saved[0]; $env:HOME = $saved[1]; $env:GH_FAKE_LFS_LOG = $saved[2] }
    return @{ Code = $code; Out = (Join-Output $out) }
}

# A repository (with a space in its path) whose core.hooksPath is .githooks, holding copies of the templates, of the hook
# scripts the templates call, and of the framework's .gitignore.
function New-GhRepo([string]$Name) {
    $r = Join-Path $ghRoot "$Name repo"
    New-Item -ItemType Directory -Force $r | Out-Null
    Invoke-GhGit $r @('init', '-q', '-b', 'main') | Out-Null
    Invoke-GhGit $r @('config', 'core.hooksPath', '.githooks') | Out-Null
    New-Item -ItemType Directory -Force (Join-Path $r '.githooks'), (Join-Path $r '.claude/hooks') | Out-Null
    Copy-Item (Join-Path $ghTemplates '*') (Join-Path $r '.githooks')
    if (-not $ghOnWindows) { chmod +x (Join-Path $r '.githooks/pre-commit') (Join-Path $r '.githooks/pre-push') (Join-Path $r '.githooks/post-checkout') (Join-Path $r '.githooks/post-commit') (Join-Path $r '.githooks/post-merge') }
    Copy-Item (Join-Path $hooks '*.ps1'), (Join-Path $hooks 'secret-patterns.txt') (Join-Path $r '.claude/hooks')
    Copy-Item -LiteralPath $ghGitignore (Join-Path $r '.gitignore')
    Add-Content -LiteralPath (Join-Path $r '.git/info/exclude') "/.claude/`n/.githooks/"
    return $r
}
function Get-GhHead([string]$Repo) {
    $h = Invoke-GhGit $Repo @('rev-parse', '-q', '--verify', 'HEAD')
    if ($h.Code -ne 0) { return '' }
    return $h.Out.Trim()
}
function Set-GhFile([string]$Repo, [string]$Rel, [string]$Text) {
    $p = Join-Path $Repo $Rel
    New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null
    [IO.File]::WriteAllText($p, $Text + "`n")
}
$ghKeyLine = "var k = `"$fakeKey`";"

if ($ghSh) {
    # HK-NATIVE-COMMIT-block: a real git commit of a staged planted secret exits non-zero with pre-commit's message, no commit.
    $ghA = New-GhRepo 'native-commit'
    Set-GhFile $ghA 'Cfg.cs' $ghKeyLine
    Invoke-GhGit $ghA @('add', 'Cfg.cs') | Out-Null
    $r = Invoke-GhGit $ghA @('commit', '-q', '-m', 'key')
    Check 'HK-NATIVE-COMMIT-block: a staged planted secret fails the commit with the pre-commit message' ($r.Code -ne 0 -and $r.Out -match 'Commit blocked' -and $r.Out -match 'Cfg\.cs') $true
    Check 'HK-NATIVE-COMMIT-block: ... and no commit is made' (Get-GhHead $ghA) ''
    Check 'HK-NATIVE-COMMIT-block: ... and the key never reaches the output' ($r.Out.Contains($fakeKey)) $false

    # HK-NATIVE-COMMIT-clean: the same repository, the secret unstaged and a clean file committed.
    Invoke-GhGit $ghA @('rm', '-q', '--cached', 'Cfg.cs') | Out-Null
    Remove-Item -LiteralPath (Join-Path $ghA 'Cfg.cs')
    Set-GhFile $ghA 'Clean.cs' 'class Clean {}'
    Invoke-GhGit $ghA @('add', 'Clean.cs') | Out-Null
    $r = Invoke-GhGit $ghA @('commit', '-q', '-m', 'clean')
    Check 'HK-NATIVE-COMMIT-clean: a clean commit succeeds' ($r.Code -eq 0 -and (Get-GhHead $ghA) -ne '') $true

    # HK-NATIVE-SECRET-commit: commit -a stages as it commits; the native hook scans the index git is about to commit.
    $ghHeadA = Get-GhHead $ghA
    Set-GhFile $ghA 'Clean.cs' $ghKeyLine
    $r = Invoke-GhGit $ghA @('commit', '-q', '-a', '-m', 'key via -a')
    Check 'HK-NATIVE-SECRET-commit: commit -a of a planted key in a tracked file is refused' ($r.Code -ne 0 -and $r.Out -match 'Commit blocked' -and $r.Out -match 'Clean\.cs') $true
    Check 'HK-NATIVE-SECRET-commit: ... HEAD is unchanged' ((Get-GhHead $ghA) -eq $ghHeadA) $true
    Set-GhFile $ghA 'Clean.cs' 'class Clean {}'

    # HK-NATIVE-COMMIT-nopwsh: no pwsh -> Windows PowerShell runs the scan; no PowerShell at all -> the hook refuses.
    if ($ghPathWinPs) {
        $ghB = New-GhRepo 'nopwsh'
        Set-GhFile $ghB 'K.cs' $ghKeyLine
        Invoke-GhGit $ghB @('add', 'K.cs') | Out-Null
        $r = Invoke-GhGit $ghB @('commit', '-q', '-m', 'key') $ghPathWinPs
        Check 'HK-NATIVE-COMMIT-nopwsh: without pwsh, powershell.exe runs the scan and blocks a staged secret' ($r.Code -ne 0 -and $r.Out -match 'Commit blocked' -and (Get-GhHead $ghB) -eq '') $true
        Invoke-GhGit $ghB @('rm', '-q', '--cached', 'K.cs') | Out-Null
        Set-GhFile $ghB 'C.cs' 'class C {}'
        Invoke-GhGit $ghB @('add', 'C.cs') | Out-Null
        $r = Invoke-GhGit $ghB @('commit', '-q', '-m', 'clean') $ghPathWinPs
        Check 'HK-NATIVE-COMMIT-nopwsh: ... and passes a clean commit' ($r.Code -eq 0 -and (Get-GhHead $ghB) -ne '') $true
    }
    else { Observe 'HK-NATIVE-COMMIT-nopwsh: powershell.exe fallback' 'skipped: no Windows PowerShell on this OS' }
    $ghC = New-GhRepo 'nops'
    Set-GhFile $ghC 'C.cs' 'class C {}'
    Invoke-GhGit $ghC @('add', 'C.cs') | Out-Null
    $r = Invoke-GhGit $ghC @('commit', '-q', '-m', 'clean') $ghPathNoPs
    Check 'HK-NATIVE-COMMIT-nopwsh: with no PowerShell at all, the commit is refused (exit 1, named)' ($r.Code -eq 1 -and $r.Out -match 'no PowerShell' -and (Get-GhHead $ghC) -eq '') $true

    # HK-NATIVE-PUSH: a clean commit pushed to a local bare remote passes; HK-LFS-chain: git-lfs pre-push gets the same lines.
    $ghRemote = Join-Path $ghRoot 'remote.git'
    Invoke-GhGit $ghRoot @('init', '-q', '--bare', $ghRemote) | Out-Null
    $ghRemoteUrl = $ghRemote -replace '\\', '/'
    Invoke-GhGit $ghA @('remote', 'add', 'origin', $ghRemoteUrl) | Out-Null
    # A local push runs the remote side as "git-receive-pack" through sh. Git for Windows 2.5x (ucrt64) keeps that dashed
    # program only in its bin and cmd folders, beside the real git-lfs, which the case PATHs leave out: run it as
    # "git receive-pack" through the exec-path git instead. The hooks under test are unchanged by this.
    Invoke-GhGit $ghA @('config', 'remote.origin.receivepack', 'git receive-pack') | Out-Null
    $ghZero = '0' * 40
    Clear-GhLfsLog
    $ghHeadA = Get-GhHead $ghA
    $r = Invoke-GhGit $ghA @('push', '-q', 'origin', 'main')
    $ghRemoteHead = (Invoke-GhGit $ghRemote @('rev-parse', '-q', '--verify', 'refs/heads/main')).Out.Trim()
    Check 'HK-NATIVE-PUSH: a clean push to a local bare remote succeeds' ($r.Code -eq 0 -and $ghRemoteHead -eq $ghHeadA) $true
    $ghLog = Read-GhLfsLog
    Check 'HK-LFS-chain: pre-push calls git lfs pre-push <remote> <url>' ($ghLog -match "(?m)^ARGS pre-push origin $([regex]::Escape($ghRemoteUrl))$") $true
    Check 'HK-LFS-chain: ... with the ref line git sent on stdin' ($ghLog -match "(?m)^refs/heads/main $ghHeadA refs/heads/main $ghZero$") $true
    # A second push: the line now carries the remote's old sha, and exactly one line reaches git-lfs.
    Set-GhFile $ghA 'Two.cs' 'class Two {}'
    Invoke-GhGit $ghA @('add', 'Two.cs') | Out-Null
    Invoke-GhGit $ghA @('commit', '-q', '-m', 'two') | Out-Null
    $ghHeadA2 = Get-GhHead $ghA
    Clear-GhLfsLog
    $r = Invoke-GhGit $ghA @('push', '-q', 'origin', 'main')
    $ghLog = Read-GhLfsLog
    $ghLines = @(($ghLog -split "`n") | Where-Object { $_ -match '^refs/' })
    Check 'HK-LFS-chain: a second push passes the line with the remote''s old sha, once' ($r.Code -eq 0 -and $ghLines.Count -eq 1 -and $ghLines[0] -eq "refs/heads/main $ghHeadA2 refs/heads/main $ghHeadA") $true

    # HK-NATIVE-SECRET-push: a commit made with --no-verify skips pre-commit, and the native pre-push refuses it.
    Set-GhFile $ghA 'Leak.cs' $ghKeyLine
    Invoke-GhGit $ghA @('add', 'Leak.cs') | Out-Null
    $r = Invoke-GhGit $ghA @('commit', '-q', '--no-verify', '-m', 'leak')
    Check 'HK-NATIVE-SECRET-push: --no-verify commits the planted key (pre-commit skipped)' ($r.Code -eq 0) $true
    Clear-GhLfsLog
    $r = Invoke-GhGit $ghA @('push', '-q', 'origin', 'main')
    $ghRemoteHead = (Invoke-GhGit $ghRemote @('rev-parse', '-q', '--verify', 'refs/heads/main')).Out.Trim()
    Check 'HK-NATIVE-SECRET-push: the push is refused with the pre-push message' ($r.Code -ne 0 -and $r.Out -match 'Push blocked' -and $r.Out -match 'Leak\.cs') $true
    Check 'HK-NATIVE-SECRET-push: ... the remote keeps its old head' ($ghRemoteHead -eq $ghHeadA2) $true
    Check 'HK-NATIVE-SECRET-push: ... and git-lfs is never reached' ((Read-GhLfsLog) -match 'ARGS pre-push') $false
    Check 'HK-NATIVE-SECRET-push: ... and the key never reaches the output' ($r.Out.Contains($fakeKey)) $false
    # A deletion-only line has nothing to scan.
    $r = Invoke-GhHook $ghA 'pre-push' @('origin', $ghRemoteUrl) "(delete) $ghZero refs/heads/gone $ghHeadA" $ghPathPs
    Check 'HK-NATIVE-PUSH: a deletion-only ref line passes the scan' $r.Code 0
    $r = Invoke-GhHook $ghA 'pre-push' @('origin', $ghRemoteUrl) 'not a ref line' $ghPathPs
    Check 'HK-NATIVE-PUSH: an unreadable ref line blocks (fail closed)' ($r.Code -ne 0 -and $r.Out -match 'cannot read the ref line') $true

    # HK-LFS-post: post-checkout, post-commit and post-merge forward their arguments to git lfs.
    Clear-GhLfsLog
    Invoke-GhGit $ghA @('reset', '-q', '--hard', $ghHeadA2) | Out-Null
    Invoke-GhGit $ghA @('checkout', '-q', '-b', 'side') | Out-Null
    Set-GhFile $ghA 'Side.cs' 'class Side {}'
    Invoke-GhGit $ghA @('add', 'Side.cs') | Out-Null
    Invoke-GhGit $ghA @('commit', '-q', '-m', 'side') | Out-Null
    Invoke-GhGit $ghA @('checkout', '-q', 'main') | Out-Null
    Invoke-GhGit $ghA @('merge', '-q', '--no-ff', '--no-edit', 'side') | Out-Null
    $ghLog = Read-GhLfsLog
    Check 'HK-LFS-post: post-checkout forwards <old> <new> <flag>' ($ghLog -match "(?m)^ARGS post-checkout $ghHeadA2 $ghHeadA2 1$") $true
    Check 'HK-LFS-post: post-commit forwards (no arguments)' ($ghLog -match '(?m)^ARGS post-commit$') $true
    Check 'HK-LFS-post: post-merge forwards <squash flag>' ($ghLog -match '(?m)^ARGS post-merge 0$') $true

    # HK-LFS-missing / HK-LFS-none: no git-lfs anywhere on PATH, the hook run as git runs it.
    $ghD = New-GhRepo 'nolfs'
    Set-GhFile $ghD 'C.cs' 'class C {}'
    Invoke-GhGit $ghD @('add', 'C.cs') | Out-Null
    Invoke-GhGit $ghD @('commit', '-q', '-m', 'clean') | Out-Null
    $ghHeadD = Get-GhHead $ghD
    $ghLine = "refs/heads/main $ghHeadD refs/heads/main $ghZero"
    Clear-GhLfsLog
    $r = Invoke-GhHook $ghD 'pre-push' @('origin', $ghRemoteUrl) $ghLine $ghPathNoLfs
    Check 'HK-LFS-none: no git-lfs and no filter=lfs: pre-push passes' $r.Code 0
    Check 'HK-LFS-none: ... and calls no git-lfs' ((Read-GhLfsLog) -eq '') $true
    Set-GhFile $ghD 'Leak.cs' $ghKeyLine
    Invoke-GhGit $ghD @('add', 'Leak.cs') | Out-Null
    Invoke-GhGit $ghD @('commit', '-q', '--no-verify', '-m', 'leak') | Out-Null
    $r = Invoke-GhHook $ghD 'pre-push' @('origin', $ghRemoteUrl) "refs/heads/main $(Get-GhHead $ghD) refs/heads/main $ghZero" $ghPathNoLfs
    Check 'HK-LFS-none: ... the secret scan still runs without git-lfs' ($r.Code -ne 0 -and $r.Out -match 'Push blocked') $true
    Set-GhFile $ghD '.gitattributes' '*.bin filter=lfs diff=lfs merge=lfs -text'
    $r = Invoke-GhHook $ghD 'pre-push' @('origin', $ghRemoteUrl) $ghLine $ghPathNoLfs
    Check 'HK-LFS-missing: filter=lfs and no git-lfs: pre-push exits 2 naming git-lfs' ($r.Code -eq 2 -and $r.Out -match 'git-lfs') $true
    Set-GhFile $ghD '.gitattributes' '# *.bin filter=lfs diff=lfs merge=lfs -text'
    $r = Invoke-GhHook $ghD 'pre-push' @('origin', $ghRemoteUrl) $ghLine $ghPathNoLfs
    Check 'HK-LFS-none: a commented-out filter=lfs line does not count' $r.Code 0
    foreach ($ghPost in 'post-checkout', 'post-commit', 'post-merge') {
        $r = Invoke-GhHook $ghD $ghPost @() '' $ghPathNoLfs
        Check "HK-LFS-none: $ghPost with no git-lfs exits 0" $r.Code 0
    }

    # HK-EVIDENCE-RAW-{jsonl,patch}: gitignored, and a forced add is refused on both pre-commit paths.
    foreach ($ghCase in @(@{ Id = 'jsonl'; Rel = '.workflow/evidence/demo/attempt-1/csharp-engineer-codex-r1/events.jsonl'; Text = '{"type":"thread.started"}' },
                          @{ Id = 'patch'; Rel = '.workflow/evidence/demo/attempt-1/csharp-engineer-codex-r1/partial.patch'; Text = 'diff --git a/x b/x' })) {
        $ghE = New-GhRepo "evidence-$($ghCase.Id)"
        Set-GhFile $ghE $ghCase.Rel $ghCase.Text
        $r = Invoke-GhGit $ghE @('check-ignore', '-q', '--', $ghCase.Rel)
        Check "HK-EVIDENCE-RAW-$($ghCase.Id): the framework .gitignore ignores it" $r.Code 0
        Invoke-GhGit $ghE @('add', '-f', '--', $ghCase.Rel) | Out-Null
        $r = Invoke-GhGit $ghE @('commit', '-q', '-m', 'evidence')
        Check "HK-EVIDENCE-RAW-$($ghCase.Id): git add -f then a native commit is refused as raw evidence" ($r.Code -ne 0 -and $r.Out -match 'raw evidence' -and (Get-GhHead $ghE) -eq '') $true
        $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $ghRoot; tool_input = @{ command = "git -C `"$ghE`" commit -m evidence" } }
        Check "HK-EVIDENCE-RAW-$($ghCase.Id): ... and the Claude Code pre-commit hook refuses it too" ($r.Code -eq 2 -and $r.Out -match 'raw evidence') $true
    }
}
