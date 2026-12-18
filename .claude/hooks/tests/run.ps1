<#
.SYNOPSIS
End-to-end tests for the framework hooks: feeds each hook the JSON Claude Code sends and checks the exit code.
Runs under the same PowerShell that runs it (pwsh 7 on Windows/macOS/Linux, or Windows PowerShell 5.1). Exit 1 on any failure.
#>
param([string]$Part)
# Continue, not Stop: Windows PowerShell 5.1 turns a native command's stderr into a terminating error under Stop.
$ErrorActionPreference = 'Continue'
$hooks = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$shell = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('hooktest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$failures = 0
# Built at runtime so this file never holds a secret-shaped literal.
$fakeKey = 'AK' + 'IA' + ('Q' * 16)

# Joined, never Out-String: on Windows PowerShell Out-String wraps an error record at the console width and splits the text a test matches.
function Join-Output($Lines) { return (@($Lines | ForEach-Object { [string]$_ }) -join "`n") }

function Invoke-Hook([string]$Script, [hashtable]$Payload, [string[]]$HookArgs = @()) {
    $json = $Payload | ConvertTo-Json -Depth 5 -Compress
    $out = $json | & $shell -NoProfile -NonInteractive -File (Join-Path $hooks $Script) @HookArgs 2>&1
    $code = $LASTEXITCODE
    return @{ Code = $code; Out = (Join-Output $out) }
}

# What Claude Code sends: raw UTF-8 on stdin, whatever the code page. Windows PowerShell's pipe would turn non-ASCII into ?.
# No CreateNoWindow: the hook keeps this console, and so its code page.
# -RawBytes: these bytes go on stdin as they are (a BOM, an invalid UTF-8 byte). -WorkDir: the hook process's own folder.
# -Production: the launch settings.json uses, `& "<hook>" <HookArgs>; exit $LASTEXITCODE`, instead of -File.
function Invoke-HookUtf8([string]$Script, [hashtable]$Payload, [string[]]$HookArgs = @(), [byte[]]$RawBytes = $null, [string]$WorkDir = '', [switch]$Production) {
    $words = if ($Production) { @('-NoProfile', '-NonInteractive', '-Command', ((@("& `"$(Join-Path $hooks $Script)`"") + @($HookArgs)) -join ' ') + "; exit `$LASTEXITCODE") }
    else { @('-NoProfile', '-NonInteractive', '-File', (Join-Path $hooks $Script)) + @($HookArgs) }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $shell
    $psi.Arguments = (@($words | ForEach-Object { ConvertTo-NativeArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if ($WorkDir) { $psi.WorkingDirectory = $WorkDir }
    $p = [Diagnostics.Process]::Start($psi)
    $outRead = $p.StandardOutput.ReadToEndAsync()
    $errRead = $p.StandardError.ReadToEndAsync()
    $bytes = if ($null -ne $RawBytes) { $RawBytes } else { (New-Object Text.UTF8Encoding $false).GetBytes(($Payload | ConvertTo-Json -Depth 5 -Compress)) }
    $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $p.StandardInput.Close()
    $p.WaitForExit()
    return @{ Code = $p.ExitCode; Out = ($outRead.GetAwaiter().GetResult() + "`n" + $errRead.GetAwaiter().GetResult()) }
}

function Check([string]$Name, $Actual, $Expected) {
    if ($Actual -eq $Expected) { Write-Output "PASS  $Name" }
    else { Write-Output "FAIL  $Name (got $Actual, expected $Expected)"; $script:failures++ }
}

# A behaviour the spec does not settle: printed for the reader, never a pass or a failure.
function Observe([string]$Name, $Actual) { Write-Output "OBS   $Name -> $Actual" }

function New-Repo([string]$Path) {
    New-Item -ItemType Directory -Force (Join-Path $Path 'Assets') | Out-Null
    git -C $Path init -q 2>&1 | Out-Null
}

$cpPinned = $false
# The hooks read it first, so a value from the caller's session would decide what the fixtures below see.
$callerProjectDir = $env:CLAUDE_PROJECT_DIR
Remove-Item Env:CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue
try {
    New-Item -ItemType Directory -Force $tmp | Out-Null
    Write-Output "Shell: $shell ($($PSVersionTable.PSVersion))"
    # -Part <name>: only that part file below runs; the main body is skipped.
    if (-not $Part) {

    # An aborted run must not leave the console on the code page the bugs root fixture pins: the restore sits in the finally.
    $selfAst = [Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$null, [ref]$null)
    $selfTry = $selfAst.Find({ param($n) $n -is [Management.Automation.Language.TryStatementAst] }, $false)
    $cpRestore = '\[Console\]::OutputEncoding = \$cpOut'
    Check 'suite: the code page restore runs in the finally' ($selfTry.Finally.Extent.Text -match $cpRestore) $true
    Check 'suite: ... and nowhere in the try' ($selfTry.Body.Extent.Text -match $cpRestore) $false
    Check 'suite: ... with its flag set before the try' ($selfAst.Extent.Text.Substring(0, $selfTry.Extent.StartOffset) -match '(?m)^\$cpPinned = \$false') $true
    Check 'suite: the caller''s CLAUDE_PROJECT_DIR is cleared for the run' ([string]$env:CLAUDE_PROJECT_DIR) ''
    Check 'suite: ... and restored in the finally' ($selfTry.Finally.Extent.Text -match '\$env:CLAUDE_PROJECT_DIR = \$callerProjectDir') $true

    # secret-scan
    $r = Invoke-Hook 'secret-scan.ps1' @{ tool_name = 'Write'; tool_input = @{ file_path = "$tmp/Assets/Cfg.cs"; content = "var k = `"$fakeKey`";" } }
    Check 'secret-scan blocks a key shape' $r.Code 2
    $r = Invoke-Hook 'secret-scan.ps1' @{ tool_name = 'Write'; tool_input = @{ file_path = "$tmp/Assets/Cfg.cs"; content = 'var appId = "ca-app-pub-123";' } }
    Check 'secret-scan allows clean content' $r.Code 0
    $r = Invoke-Hook 'secret-scan.ps1' @{ cwd = $tmp; tool_name = 'Edit'; tool_input = @{ file_path = "$tmp/.claude/hooks/x.ps1"; new_string = $fakeKey } }
    Check 'secret-scan exempts the hook scripts' $r.Code 0
    $r = Invoke-Hook 'secret-scan.ps1' @{ cwd = $tmp; tool_name = 'Edit'; tool_input = @{ file_path = "$tmp/.claude/hooks/keys.json"; new_string = $fakeKey } }
    Check 'secret-scan does not exempt other files in the hooks folder' $r.Code 2
    $r = Invoke-Hook 'secret-scan.ps1' @{ cwd = $tmp; tool_name = 'Edit'; tool_input = @{ file_path = "$tmp/Assets/X/.claude/hooks/x.ps1"; new_string = $fakeKey } }
    Check 'secret-scan does not exempt a hooks folder deeper in the tree' $r.Code 2

    # secret patterns: missing or empty file fails closed (run against a copy of the hooks)
    $hk = Join-Path $tmp 'hookcopy'
    New-Item -ItemType Directory -Force $hk | Out-Null
    Copy-Item (Join-Path $hooks 'common.ps1'), (Join-Path $hooks 'secret-scan.ps1') $hk
    $clean = @{ tool_name = 'Write'; tool_input = @{ file_path = "$tmp/Assets/C.cs"; content = 'class C {}' } }
    function ScanCopy { $json = $clean | ConvertTo-Json -Depth 5 -Compress; $json | & $shell -NoProfile -NonInteractive -File (Join-Path $hk 'secret-scan.ps1') 2>&1 | Out-Null; $LASTEXITCODE }
    Check 'secret-scan blocks when the patterns file is missing' (ScanCopy) 2
    Set-Content (Join-Path $hk 'secret-patterns.txt') '# only a comment'
    Check 'secret-scan blocks when the patterns file is empty' (ScanCopy) 2
    Set-Content (Join-Path $hk 'secret-patterns.txt') ((Get-Content (Join-Path $hooks 'secret-patterns.txt')) + "broken`t([unclosed")
    Check 'secret-scan blocks when a pattern is an invalid regex' (ScanCopy) 2
    Copy-Item (Join-Path $hooks 'secret-patterns.txt') $hk -Force
    Check 'secret-scan passes clean content with the real file' (ScanCopy) 0
    $r = 'not json' | & $shell -NoProfile -NonInteractive -File (Join-Path $hooks 'secret-scan.ps1') 2>&1 | Out-String
    Check 'malformed hook input fails closed' ($LASTEXITCODE -eq 2 -and $r -match 'no readable hook input') $true
    . (Join-Path $hooks 'common.ps1')
    Check 'loopback: [::1] counts' (Test-LoopbackUrl 'http://[::1]:9200') $true
    Check 'loopback: localhost@evil.test does not' (Test-LoopbackUrl 'http://localhost@evil.test:9200') $false
    Check 'loopback: unparsable URL does not' (Test-LoopbackUrl 'http:\\bad url') $false
    Check 'loopback: the name "loopback" does not' (Test-LoopbackUrl 'http://loopback:9200') $false
    Check 'loopback: decimal IPv4 does not' (Test-LoopbackUrl 'http://2130706433:9200') $false
    Check 'loopback: 127.0.0.1 with port counts' (Test-LoopbackUrl 'http://127.0.0.1:9200/') $true

    # pre-commit (path with a space, as Unity project folders often have)
    $repo = Join-Path $tmp 'Pilot Project'
    New-Repo $repo
    $commit = @{ tool_name = 'Bash'; cwd = $tmp; tool_input = @{ command = "git -C `"$repo`" commit -m x" } }
    Set-Content (Join-Path $repo 'Assets/A.cs') 'class A {}'
    git -C $repo add Assets/A.cs 2>&1 | Out-Null
    Check 'pre-commit blocks an asset without .meta' (Invoke-Hook 'pre-commit.ps1' $commit).Code 2
    Set-Content (Join-Path $repo 'Assets/A.cs.meta') 'guid: 1'
    git -C $repo add Assets/A.cs.meta 2>&1 | Out-Null
    Check 'pre-commit allows a paired asset' (Invoke-Hook 'pre-commit.ps1' $commit).Code 0
    Set-Content (Join-Path $repo 'Assets/Orphan.png.meta') 'guid: 2'
    git -C $repo add Assets/Orphan.png.meta 2>&1 | Out-Null
    Check 'pre-commit blocks an orphan .meta' (Invoke-Hook 'pre-commit.ps1' $commit).Code 2
    git -C $repo rm -q --cached Assets/Orphan.png.meta 2>&1 | Out-Null
    Set-Content (Join-Path $repo 'Assets/K.cs') "var k = `"$fakeKey`";"
    Set-Content (Join-Path $repo 'Assets/K.cs.meta') 'guid: 3'
    git -C $repo add Assets/K.cs Assets/K.cs.meta 2>&1 | Out-Null
    Check 'pre-commit blocks a staged secret' (Invoke-Hook 'pre-commit.ps1' $commit).Code 2
    git -C $repo rm -q --cached Assets/K.cs Assets/K.cs.meta 2>&1 | Out-Null
    New-Item -ItemType Directory -Force (Join-Path $repo '.memory/traces') | Out-Null
    $pw = 'pass' + 'word'
    Set-Content (Join-Path $repo '.memory/traces/t.jsonl') "{`"text`":`"$pw = \`"hunter2hunter2\`"`"}"
    git -C $repo add .memory/traces/t.jsonl 2>&1 | Out-Null
    Check 'pre-commit sees a quoted secret through JSON escaping' (Invoke-Hook 'pre-commit.ps1' $commit).Code 2
    git -C $repo rm -q --cached .memory/traces/t.jsonl 2>&1 | Out-Null
    git -C $repo add Assets/K.cs Assets/K.cs.meta 2>&1 | Out-Null
    foreach ($form in @(
            "git -C `"$repo`" -c user.name=t -c user.email=t@t commit -m x",
            "git -c core.x=y -C `"$repo`" commit -m x",
            "git -C `"$repo`" --no-pager commit -m x",
            "git --git-dir `"$repo/.git`" -C `"$repo`" commit -m x")) {
        Check "pre-commit sees through global options: $($form -replace [regex]::Escape($repo), '<repo>')" (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'PowerShell'; cwd = $tmp; tool_input = @{ command = $form } }).Code 2
    }
    Check 'pre-commit ignores git -c k=v log' (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $tmp; tool_input = @{ command = "git -C `"$repo`" -c a=b log" } }).Code 0
    Check 'pre-commit: commit -C <rev> is not a directory' (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $repo; tool_input = @{ command = 'git commit -C HEAD -m x' } }).Code 2
    Check 'pre-commit: a -C naming a missing folder blocks' (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'PowerShell'; cwd = $repo; tool_input = @{ command = 'git -C nowhere commit -m x' } }).Code 2
    Check 'pre-commit: plain commit from cwd' (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $repo; tool_input = @{ command = 'git commit -m x' } }).Code 2
    $leaf = Split-Path $repo -Leaf
    Check 'pre-commit: relative -C resolves against the session cwd' (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $tmp; tool_input = @{ command = "git -C `"$leaf`" commit -m x" } }).Code 2
    Check 'pre-commit: relative cd resolves against the session cwd' (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $tmp; tool_input = @{ command = "cd `"$leaf`" && git commit -m x" } }).Code 2
    foreach ($nc in @('git -c commit.gpgsign=false log -1', 'git commit-tree HEAD^{tree} -m x', 'git commit-graph write')) {
        Check "pre-commit ignores: $nc" (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $repo; tool_input = @{ command = $nc } }).Code 0
    }
    $cdForm = @{ tool_name = 'Bash'; cwd = $tmp; tool_input = @{ command = "cd `"$repo`" && git commit -m x" } }
    Check 'pre-commit resolves cd <dir> && git commit' (Invoke-Hook 'pre-commit.ps1' $cdForm).Code 2
    Check 'pre-commit ignores non-commit commands' (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; tool_input = @{ command = 'git status' } }).Code 0

    # pre-commit: Git LFS for binaries and large files
    $lfs = Join-Path $tmp 'LfsRepo'
    New-Repo $lfs
    $lfsCommit = @{ tool_name = 'Bash'; cwd = $lfs; tool_input = @{ command = 'git commit -m x' } }
    [IO.File]::WriteAllBytes((Join-Path $lfs 'Assets/Icon.png'), [byte[]](137, 80, 78, 71, 13, 10, 26, 10))
    Set-Content (Join-Path $lfs 'Assets/Icon.png.meta') 'guid: 4'
    git -C $lfs add Assets/Icon.png Assets/Icon.png.meta 2>&1 | Out-Null
    Check 'pre-commit blocks a binary outside LFS' (Invoke-Hook 'pre-commit.ps1' $lfsCommit).Code 2
    git -C $lfs config claude.lfs off
    Check 'pre-commit honours claude.lfs off' (Invoke-Hook 'pre-commit.ps1' $lfsCommit).Code 0
    git -C $lfs config --unset claude.lfs
    Set-Content (Join-Path $lfs '.gitattributes') '*.png filter=lfs diff=lfs merge=lfs -text'
    git -C $lfs add .gitattributes 2>&1 | Out-Null
    Check 'pre-commit allows a binary tracked by LFS' (Invoke-Hook 'pre-commit.ps1' $lfsCommit).Code 0
    [IO.File]::WriteAllBytes((Join-Path $lfs 'big.txt'), (New-Object byte[] (6MB)))
    git -C $lfs add big.txt 2>&1 | Out-Null
    Check 'pre-commit blocks a large file outside LFS' (Invoke-Hook 'pre-commit.ps1' $lfsCommit).Code 2

    # pre-commit: .meta GUID changes
    $guid = Join-Path $tmp 'GuidRepo'
    New-Repo $guid
    $guidCommit = @{ tool_name = 'Bash'; cwd = $guid; tool_input = @{ command = 'git commit -m x' } }
    Set-Content (Join-Path $guid 'Assets/G.cs') 'class G {}'
    Set-Content (Join-Path $guid 'Assets/G.cs.meta') "fileFormatVersion: 2`nguid: 0123456789abcdef0123456789abcdef"
    git -C $guid add -A 2>&1 | Out-Null
    git -C $guid -c user.name=t -c user.email=t@t commit -q -m base 2>&1 | Out-Null
    Set-Content (Join-Path $guid 'Assets/G.cs.meta') "fileFormatVersion: 2`nguid: fedcba9876543210fedcba9876543210"
    git -C $guid add Assets/G.cs.meta 2>&1 | Out-Null
    Check 'pre-commit blocks a changed .meta GUID' (Invoke-Hook 'pre-commit.ps1' $guidCommit).Code 2
    Set-Content (Join-Path $guid 'Assets/G.cs.meta') "fileFormatVersion: 2`nguid: 0123456789abcdef0123456789abcdef`nlabels: []"
    git -C $guid add Assets/G.cs.meta 2>&1 | Out-Null
    Check 'pre-commit allows other .meta edits' (Invoke-Hook 'pre-commit.ps1' $guidCommit).Code 0

    # pre-commit: the commit an in-progress operation's --continue makes is scanned too
    Set-Content (Join-Path $guid 'Assets/G.cs.meta') "fileFormatVersion: 2`nguid: fedcba9876543210fedcba9876543210"
    git -C $guid add Assets/G.cs.meta 2>&1 | Out-Null
    foreach ($verb in 'merge', 'rebase', 'cherry-pick', 'revert') {
        Check "pre-commit runs on git $verb --continue" (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $guid; tool_input = @{ command = "git $verb --continue" } }).Code 2
    }
    Check 'pre-commit ignores git rebase --abort' (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $guid; tool_input = @{ command = 'git rebase --abort' } }).Code 0
    git -C $guid reset -q 2>&1 | Out-Null

    # pre-commit: large text Unity YAML stays out of LFS (merge=lfs would replace UnityYAMLMerge); a large binary .asset does not
    git -C $lfs rm -q --cached big.txt 2>&1 | Out-Null
    [IO.File]::WriteAllText((Join-Path $lfs 'Assets/Big.unity'), "%YAML 1.1`n" + ("a: 1`n" * 1300000))
    Set-Content (Join-Path $lfs 'Assets/Big.unity.meta') 'guid: 5'
    git -C $lfs add Assets/Big.unity Assets/Big.unity.meta 2>&1 | Out-Null
    Check 'pre-commit allows a large text scene outside LFS' (Invoke-Hook 'pre-commit.ps1' $lfsCommit).Code 0
    [IO.File]::WriteAllBytes((Join-Path $lfs 'Assets/LightingData.asset'), (New-Object byte[] (6MB)))
    Set-Content (Join-Path $lfs 'Assets/LightingData.asset.meta') 'guid: 6'
    git -C $lfs add Assets/LightingData.asset Assets/LightingData.asset.meta 2>&1 | Out-Null
    Check 'pre-commit blocks a large binary .asset outside LFS' (Invoke-Hook 'pre-commit.ps1' $lfsCommit).Code 2

    # pre-commit: files refused by path or content, raw evidence dumps, token shapes and credential assignments
    $sec = Join-Path $tmp 'SecretFiles'
    New-Repo $sec
    $secCommit = @{ tool_name = 'Bash'; cwd = $sec; tool_input = @{ command = 'git commit -m x' } }
    # StagedHook returns the whole hook result (Code and Out); StagedCode keeps the exit code alone.
    function StagedHook([string]$Path, [string]$Content) {
        $f = Join-Path $sec $Path
        New-Item -ItemType Directory -Force (Split-Path $f) | Out-Null
        Set-Content $f $Content
        git -C $sec add -f -- $Path 2>&1 | Out-Null
        $r = Invoke-Hook 'pre-commit.ps1' $secCommit
        git -C $sec rm -q --cached -- $Path 2>&1 | Out-Null
        return $r
    }
    function StagedCode([string]$Path, [string]$Content) { return (StagedHook $Path $Content).Code }
    foreach ($bad in @('release.keystore', 'Signing/upload.JKS', 'certs/dist.p12', 'AuthKey_ABC.p8', 'ios/Game.mobileprovision',
            '.env', 'server/.env.production', 'keys/id_rsa', '.upmconfig.toml', 'Tools/my-service-account.json',
            '.workflow/evidence/x/attempt-1/logcat_full.txt', '.workflow/evidence/x/attempt-1/syslog.txt', '.workflow/evidence/x/App.ips')) {
        Check "pre-commit blocks the file: $bad" (StagedCode $bad 'x') 2
    }
    foreach ($bad in @('Library/ArtifactDB', 'Temp/UnityLockfile', 'UserSettings/EditorUserSettings.asset', 'Logs/x.log',
            'Game/Library/x.asset', '.workflow/evidence/x/UnityConnectCache.json', 'docs/.unity-pipeline-port')) {
        Check "pre-commit blocks Editor session data: $bad" (StagedCode $bad 'x') 2
    }
    New-Item -ItemType Directory -Force (Join-Path $sec 'Assets/Library') | Out-Null
    Set-Content (Join-Path $sec 'Assets/Library/Notes.txt') 'x'
    Set-Content (Join-Path $sec 'Assets/Library/Notes.txt.meta') "fileFormatVersion: 2`nguid: 0123456789abcdef0123456789abcdef"
    git -C $sec add -f -- Assets/Library/Notes.txt Assets/Library/Notes.txt.meta 2>&1 | Out-Null
    Check 'pre-commit allows a project folder named Library under Assets' (Invoke-Hook 'pre-commit.ps1' $secCommit).Code 0
    git -C $sec rm -q --cached -- Assets/Library/Notes.txt Assets/Library/Notes.txt.meta 2>&1 | Out-Null
    Check 'pre-commit scans a .claude/hooks folder deeper in the tree' (StagedCode 'Assets/X/.claude/hooks/key.txt' "k = `"$fakeKey`"") 2
    # The line above also trips the "asset without .meta" rule (it sits under Assets/). Same case outside Assets/, so only the secret scan can block it.
    $deepKey = StagedHook 'Game/X/.claude/hooks/key.txt' "k = `"$fakeKey`""
    Check 'pre-commit scans a .claude/hooks folder deeper in the tree (outside Assets/): blocked for the secret' ($deepKey.Code -eq 2 -and $deepKey.Out -match 'secret in Game/X/\.claude/hooks/key\.txt' -and $deepKey.Out -notmatch 'asset without') $true
    # Advice and observed figures stay off git (skill advisory-protocol).
    Check 'pre-commit blocks a measured label' (StagedCode 'docs/plan.md' 'D7 11% [measured: r.csv, 2026-10, 1.0]') 2
    Check 'pre-commit blocks a measured label in a trace' (StagedCode '.memory/traces/2026/10/t.jsonl' '{"text":"D7 11% [measured: r.csv, 2026-10, 1.0]"}') 2
    Check 'pre-commit blocks an advisory marker line' (StagedCode 'docs/plan.md' "x`n<!-- advisory:begin -->`ny") 2
    Check 'pre-commit allows a marker quoted in prose' (StagedCode 'docs/plan.md' 'Use `<!-- advisory:begin -->` to mark text.') 0
    Check 'pre-commit allows the framework to define the label' (StagedCode '.claude/skills/advisory-protocol/SKILL.md' 'Form: [measured: <file>, <range>, <build>]') 0
    Check 'pre-commit checks any other .claude file' (StagedCode '.claude/skills/x/SKILL.md' 'D7 11% [measured: r.csv, 2026-10, 1.0]') 2
    Check 'pre-commit checks a .claude folder deeper in the tree' (StagedCode 'Game/.claude/x.md' '[measured: r.csv]') 2
    Check 'pre-commit blocks a staged advisory store file' (StagedCode '.memory/advisory/advisory.db' 'x') 2
    Check 'pre-commit allows a target with a design value' (StagedCode 'docs/monetization-plan.md' 'Rollback when D7 falls below 10%. Price 4.99. See adv:12.3') 0
    # QA edge cases (game-production-agent, qa-lead plan C2g): the exemption is an exact, case-sensitive path, never a near name.
    $label = 'D7 11% [measured: r.csv, 2026-10, 1.0]'
    $marker = "x`n<!-- advisory:begin -->`ny"
    foreach ($near in @('.claude/skills/advisory-protocol/SKILL.md.bak', '.claude/skills/advisory-protocol/references/SKILL.md', 'Game/.claude/skills/advisory-protocol/SKILL.md',
            '.claude/skills/mem/scripts/mem2.py', '.claude/skills/mem/scripts/mem.py.orig', '.claude/skills/mem/references/schema.md.txt',
            '.claude/hooks/common.ps1.bak', '.claude/hooks/tests/run.ps1.txt', 'x/.claude/hooks/tests/run.ps1', '.claude/skills/verify-layer/scripts/verify.ps1.old')) {
        # The block text must name the advisory problem: a near name outside Assets/ has no other reason to be blocked.
        $r = StagedHook $near $label
        Check "pre-commit: a near name of an exempt file is scanned for a label: $near" ($r.Code -eq 2 -and $r.Out -match 'observed figure') $true
        $r = StagedHook $near $marker
        Check "pre-commit: ... and for a marker line: $near" ($r.Code -eq 2 -and $r.Out -match 'advisory marker') $true
    }
    foreach ($exact in @('.claude/skills/advisory-protocol/SKILL.md', '.claude/skills/mem/references/schema.md', '.claude/skills/mem/scripts/mem.py',
            '.claude/skills/mem/scripts/adv.py', '.claude/skills/mem/scripts/test_mem.py', '.claude/skills/mem/scripts/test_adv.py',
            '.claude/skills/verify-layer/scripts/verify.ps1', '.claude/hooks/common.ps1', '.claude/hooks/tests/run.ps1')) {
        Check "pre-commit: the exact exempt file may define the label and the marker: $exact" (StagedCode $exact "$label`n<!-- advisory:end -->") 0
    }
    # CRLF: the global core.autocrlf=true of a Windows machine turns CRLF into LF at `git add`, which would make this a second LF case.
    # So autocrlf is off in the fixture repo for this one file, the bytes are written exactly, and the staged diff is checked for a CR first.
    git -C $sec config core.autocrlf false
    $crlfPath = 'docs/plan-crlf.md'
    [IO.File]::WriteAllText((Join-Path $sec $crlfPath), "x`r`n<!-- advisory:begin -->`r`ny`r`n")
    git -C $sec add -f -- $crlfPath 2>&1 | Out-Null
    $crlfTmp = Join-Path $tmp 'crlf-staged.diff'
    git -C $sec diff --cached --text --unified=0 --no-color "--output=$crlfTmp" 2>&1 | Out-Null
    Check 'pre-commit: the CRLF fixture is staged with its CR bytes (autocrlf off)' ([IO.File]::ReadAllText($crlfTmp).Contains("-->`r`n")) $true
    $r = Invoke-Hook 'pre-commit.ps1' $secCommit
    Check 'pre-commit: a marker line with a CRLF ending is blocked' ($r.Code -eq 2 -and $r.Out -match 'advisory marker') $true
    git -C $sec rm -q --cached -- $crlfPath 2>&1 | Out-Null
    git -C $sec config --unset core.autocrlf 2>&1 | Out-Null
    Check 'pre-commit: a marker line with indentation is blocked' (StagedCode 'docs/plan.md' "x`n    <!-- advisory:end -->   `ny") 2
    Check 'pre-commit: a staged advisory store file under a deeper folder name is not blocked by the store rule' (StagedCode 'docs/advisory/notes.md' 'Price 4.99') 0
    Check 'pre-commit: a data pack file nested under the store is a store file' (StagedCode '.memory/advisory/data/2026-10/pack.csv' 'd1') 2
    foreach ($v in @('[Measured: r.csv]', '[MEASURED: r.csv]', '[measured : r.csv]', '[ measured: r.csv]', '(measured: r.csv)', 'measured: r.csv')) {
        Observe "pre-commit, label variant '$v' (0 = passes the hook, 2 = blocked)" (StagedCode 'docs/plan.md' "D7 11% $v")
    }
    foreach ($m in @('<!--advisory:begin-->', '<!-- ADVISORY:BEGIN -->', '<!--  advisory:begin  -->', '<!-- advisory:begin --> trailing text')) {
        Observe "pre-commit, marker variant '$m' (0 = passes the hook, 2 = blocked)" (StagedCode 'docs/plan.md' "x`n$m`ny")
    }
    # A trace line holding a CRLF-marked block mid-line: this hook cannot see it; mem.py strips it at capture (BUG-0009).
    Observe 'pre-commit, a trace line holding a CRLF-marked block and a bare figure (0 = passes the hook)' (StagedCode '.memory/traces/2026/10/t.jsonl' '{"text":"Before\r\n<!-- advisory:begin -->\r\nARPDAU 0.083\r\n<!-- advisory:end -->\r\nAfter"}')
    # A staged rename or deletion of an advisory store file. A fixture repo with the file already committed (git, not the hook).
    $stage = Join-Path $tmp 'AdvStageRepo'
    New-Repo $stage
    foreach ($seed in @('.memory/advisory/note.md', '.claude/skills/advisory-protocol/SKILL.md', 'docs/idea.md')) {
        New-Item -ItemType Directory -Force (Split-Path (Join-Path $stage $seed)) | Out-Null
        Set-Content (Join-Path $stage $seed) $(if ($seed -like '*SKILL.md') { 'Form: [measured: <file>, <range>, <build>]' } else { 'no figure here' })
        git -C $stage add -f -- $seed 2>&1 | Out-Null
    }
    git -C $stage -c user.name=t -c user.email=t@t commit -q -m seed 2>&1 | Out-Null
    $stageCommit = @{ tool_name = 'Bash'; cwd = $stage; tool_input = @{ command = 'git commit -m x' } }
    Check 'pre-commit: the fixture repo starts clean' (Invoke-Hook 'pre-commit.ps1' $stageCommit).Code 0
    git -C $stage mv .memory/advisory/note.md docs/note.md 2>&1 | Out-Null
    Check 'pre-commit: a store file renamed out of the store is blocked' (Invoke-Hook 'pre-commit.ps1' $stageCommit).Code 2
    git -C $stage reset -q --hard 2>&1 | Out-Null
    git -C $stage mv docs/idea.md .memory/advisory/idea.md -f 2>&1 | Out-Null
    Check 'pre-commit: a file renamed into the store is blocked' (Invoke-Hook 'pre-commit.ps1' $stageCommit).Code 2
    git -C $stage reset -q --hard 2>&1 | Out-Null
    git -C $stage rm -q --cached .memory/advisory/note.md 2>&1 | Out-Null
    Observe 'pre-commit, a staged deletion of a committed store file (0 = allowed, 2 = blocked; forbidden-file rules allow deletions)' (Invoke-Hook 'pre-commit.ps1' $stageCommit).Code
    git -C $stage reset -q --hard 2>&1 | Out-Null
    git -C $stage mv .claude/skills/advisory-protocol/SKILL.md docs/skill-copy.md 2>&1 | Out-Null
    Observe 'pre-commit, an exempt file holding the label renamed to a scanned path unchanged (0 = passes, a pure rename adds no diff line)' (Invoke-Hook 'pre-commit.ps1' $stageCommit).Code
    git -C $stage reset -q --hard 2>&1 | Out-Null
    # The exemption is case-sensitive. A fresh repo, so that no file of the exempt name was ever on disk: a case-insensitive
    # file system (Windows, macOS) would otherwise hand the variant the case of the file already there.
    $caseRepo = Join-Path $tmp 'AdvCaseRepo'
    New-Repo $caseRepo
    $caseCommit = @{ tool_name = 'Bash'; cwd = $caseRepo; tool_input = @{ command = 'git commit -m x' } }
    foreach ($variant in @('.claude/skills/advisory-protocol/SKILL.MD', '.claude/skills/advisory-protocol/skill.md', '.claude/skills/mem/scripts/Mem.py', '.claude/hooks/Common.ps1')) {
        $f = Join-Path $caseRepo $variant
        New-Item -ItemType Directory -Force (Split-Path $f) | Out-Null
        Set-Content $f $label
        git -C $caseRepo add -f -- $variant 2>&1 | Out-Null
        Check "pre-commit: a case variant of an exempt file is scanned: $variant" (Invoke-Hook 'pre-commit.ps1' $caseCommit).Code 2
        git -C $caseRepo rm -q --cached -- $variant 2>&1 | Out-Null
        Remove-Item -LiteralPath $f
    }
    Set-Content (Join-Path $sec 'release.keystore') 'x'
    git -C $sec add -f release.keystore 2>&1 | Out-Null
    foreach ($form in @('"C:/Program Files/Git/cmd/git.exe" commit -m x', 'git.exe commit -m x', '& "/c/Program Files/Git/cmd/git" commit -m x')) {
        Check "pre-commit sees a quoted or .exe git: $form" (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'PowerShell'; cwd = $sec; tool_input = @{ command = $form } }).Code 2
    }
    git -C $sec rm -q --cached release.keystore 2>&1 | Out-Null
    Remove-Item (Join-Path $sec 'release.keystore')
    $raw = '' | & $shell -NoProfile -NonInteractive -File (Join-Path $hooks 'pre-commit.ps1') 2>&1; $rawCode = $LASTEXITCODE
    Check 'pre-commit fails closed on unreadable hook input' $rawCode 2
    Check 'pre-commit allows an evidence report' (StagedCode '.workflow/evidence/x/attempt-1/report.md' '# Report') 0
    foreach ($ok in @('.env.example', 'server/.env.sample', '.env.template', 'keys/id_rsa.pub')) {
        Check "pre-commit allows the template: $ok" (StagedCode $ok 'KEY=') 0
    }
    Check 'pre-commit still blocks .env.example.bak' (StagedCode '.env.example.bak' 'x') 2
    Check 'pre-commit allows an ordinary JSON' (StagedCode 'Tools/settings.json' '{ "type": "config" }') 0
    Check 'pre-commit blocks a service-account JSON by content' (StagedCode 'Tools/creds.json' "{`n  `"type`": `"service_account`",`n  `"project_id`": `"x`"`n}") 2
    Set-Content (Join-Path $sec 'old.keystore') 'x'
    git -C $sec add -f old.keystore 2>&1 | Out-Null
    git -C $sec -c user.name=t -c user.email=t@t commit -q -m ks 2>&1 | Out-Null
    git -C $sec rm -q --cached old.keystore 2>&1 | Out-Null
    Check 'pre-commit allows removing a tracked keystore' (Invoke-Hook 'pre-commit.ps1' $secCommit).Code 0
    git -C $sec reset -q 2>&1 | Out-Null
    # Built at runtime so this file never holds a secret-shaped literal.
    $shapes = [ordered]@{
        'Google OAuth token' = 'ya' + '29.' + ('a' * 24); 'Google client secret' = 'GOC' + 'SPX-' + ('a' * 24)
        'GitHub fine-grained token' = 'github' + '_pat_' + ('A' * 40); 'GitLab token' = 'gl' + 'pat-' + ('a' * 20)
        'npm token' = 'np' + 'm_' + ('a' * 36); 'OpenAI key' = 's' + 'k-proj-' + ('a' * 24); 'Anthropic key' = 's' + 'k-ant-api03-' + ('a' * 24)
        'Bearer token' = 'Authorization: Bear' + 'er ' + ('a' * 24); 'Azure storage key' = 'Account' + 'Key=' + ('a' * 24) + '=='
        'Azure SAS' = 'SharedAccess' + 'Signature=sv=2020&sig=' + ('a' * 20); 'Slack webhook' = 'https://hooks.' + 'slack.com/services/T' + ('A' * 24)
        'Discord webhook' = 'https://discord.com/api/' + 'webhooks/' + ('1' * 18) + '/' + ('a' * 40)
    }
    foreach ($k in $shapes.Keys) { Check "pre-commit blocks a new token shape: $k" (StagedCode 'notes.txt' $shapes[$k]) 2 }
    $PW = 'PASS' + 'WORD'
    foreach ($bad in @("DB_$PW=abcdefghijklmnop", "client_se$('cret'): abcdefghijkl12", "store$('Pass')word=android12345", "SECRET_KEY = abcdefghijklmnopqr")) {
        Check "pre-commit blocks a credential assignment: $($bad.Substring(0, 6))..." (StagedCode 'app.env.txt' $bad) 2
    }
    foreach ($ok in @("$PW=`$$PW", "$PW=`${$PW}", "set $PW=%$PW%", 'var token = this.GetCancellationTokenOnDestroy();', 'token = destroyCancellationToken;',
            'api_key: <your-api-key>')) {
        Check "pre-commit allows a lookup or code: $ok" (StagedCode 'app.env.txt' $ok) 0
    }

    # pre-commit: a /feature lane A worktree commits new assets without .meta; every other check still runs there
    $laneMain = Join-Path $tmp 'LaneMain'
    New-Repo $laneMain
    Set-Content (Join-Path $laneMain 'Assets/Base.cs') 'class Base {}'
    Set-Content (Join-Path $laneMain 'Assets/Base.cs.meta') 'guid: 7'
    git -C $laneMain add -A 2>&1 | Out-Null
    git -C $laneMain -c user.name=t -c user.email=t@t commit -q -m base 2>&1 | Out-Null
    $laneWt = Join-Path $laneMain '.claude/worktrees/lane-a'
    git -C $laneMain worktree add -q -b lane-a $laneWt 2>&1 | Out-Null
    $savedProject = $env:CLAUDE_PROJECT_DIR
    $env:CLAUDE_PROJECT_DIR = $laneMain
    $laneCommit = @{ tool_name = 'Bash'; cwd = $laneWt; tool_input = @{ command = 'git commit -m x' } }
    Set-Content (Join-Path $laneWt 'Assets/A.cs') 'class A {}'
    git -C $laneWt add Assets/A.cs 2>&1 | Out-Null
    Check 'lane: worktree commit of an asset without .meta passes' (Invoke-Hook 'pre-commit.ps1' $laneCommit).Code 0
    $env:CLAUDE_PROJECT_DIR = $laneWt
    Check 'lane: ... also when the hook gets the agent worktree as its project dir' (Invoke-Hook 'pre-commit.ps1' $laneCommit).Code 0
    $env:CLAUDE_PROJECT_DIR = $laneMain
    Set-Content (Join-Path $laneWt 'Assets/K.cs') "var k = `"$fakeKey`";"
    git -C $laneWt add Assets/K.cs 2>&1 | Out-Null
    Check 'lane: worktree commit still blocks a staged secret' (Invoke-Hook 'pre-commit.ps1' $laneCommit).Code 2
    git -C $laneWt rm -q --cached Assets/K.cs 2>&1 | Out-Null
    Set-Content (Join-Path $laneWt 'lane.keystore') 'x'
    git -C $laneWt add lane.keystore 2>&1 | Out-Null
    Check 'lane: worktree commit still blocks a keystore' (Invoke-Hook 'pre-commit.ps1' $laneCommit).Code 2
    git -C $laneWt rm -q --cached lane.keystore 2>&1 | Out-Null
    Set-Content (Join-Path $laneMain 'Assets/A.cs') 'class A {}'
    git -C $laneMain add Assets/A.cs 2>&1 | Out-Null
    Check 'lane: the main checkout still blocks an asset without .meta' (Invoke-Hook 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $laneMain; tool_input = @{ command = 'git commit -m x' } }).Code 2
    if ($null -eq $savedProject) { Remove-Item Env:CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue } else { $env:CLAUDE_PROJECT_DIR = $savedProject }

    # pre-push: radius-3 forms are blocked however they are spelled
    function Push([string]$Command, [string]$Cwd = $tmp) { (Invoke-Hook 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $Cwd; tool_input = @{ command = $Command } }).Code }
    foreach ($bad in @('git push --force origin main', 'git push -f', 'git push -uf origin main', 'git push --mirr origin',
            'git push --del origin x', 'git push -d origin x', 'git push origin +main', 'git push origin "+main"', 'git push origin :old',
            'git push --tags', 'git push --tag origin', 'git push --pru origin', 'git -C . push --force-with-lease',
            'git push --receive-pack=x .', 'git -c remote.origin.mirror=true push', 'cd x && git push -f', 'git status; git push --force origin main')) {
        Check "pre-push blocks: $bad" (Push $bad) 2
    }
    foreach ($ok in @('git push origin main', 'git push -u origin feature', 'git push --follow-tags origin main', 'git push origin main:main',
            'git push --no-force origin x', 'git push -o ci.skip origin main', 'git commit -m "never git push --force here"',
            "git commit -F - <<'EOF'`nNever git push --force or git push origin +main.`nEOF")) {
        Check "pre-push allows: $($ok -replace "`n", ' ')" (Push $ok) 0
    }
    $mir = Join-Path $tmp 'MirrorRepo'
    git init -q $mir 2>&1 | Out-Null
    git -C $mir config remote.origin.mirror true
    Check 'pre-push blocks a plain push from a mirror clone' (Push 'git push' $mir) 2

    # pre-push: a secret added only by a merge commit, or only on another local branch, is found
    $pp = Join-Path $tmp 'PushRepo'
    git init -q -b main $pp 2>&1 | Out-Null
    function G { git -C $pp -c user.name=t -c user.email=t@t @args 2>&1 | Out-Null }
    Set-Content (Join-Path $pp 'a.txt') 'a'; G add a.txt; G commit -q -m base
    G checkout -q -b side; Set-Content (Join-Path $pp 'b.txt') 'b'; G add b.txt; G commit -q -m side
    G checkout -q main; G merge -q --no-ff --no-commit side
    Set-Content (Join-Path $pp 'k.txt') "var k = `"$fakeKey`";"; G add k.txt; G commit -q -m merge
    Check 'pre-push sees a secret added by a merge commit' (Push 'git push origin main' $pp) 2
    G reset -q --hard HEAD~1
    G checkout -q side; Set-Content (Join-Path $pp 'k.txt') "var k = `"$fakeKey`";"; G add k.txt; G commit -q -m key; G checkout -q main
    Check 'pre-push sees a secret on another local branch' (Push 'git push origin side' $pp) 2

    # pre-push: the pre-commit file rules on every file an unpushed commit adds
    $pf = Join-Path $tmp 'PushFiles'
    git init -q -b main $pf 2>&1 | Out-Null
    function PF { git -C $pf -c user.name=t -c user.email=t@t @args 2>&1 | Out-Null }
    Set-Content (Join-Path $pf 'a.txt') 'a'; PF add a.txt; PF commit -q -m base
    Check 'pre-push allows clean unpushed commits' (Push 'git push origin main' $pf) 0
    foreach ($case in @(@('release.keystore', 'x'), @('.env', 'X=1'), @('.workflow/evidence/x/logcat_full.txt', 'log'),
            @('cfg/creds.json', "{ `"type`": `"service_account`" }"))) {
        $f = Join-Path $pf $case[0]
        New-Item -ItemType Directory -Force (Split-Path $f) | Out-Null
        Set-Content $f $case[1]; PF add -f -- $case[0]; PF commit -q -m add
        Check "pre-push blocks an unpushed $($case[0])" (Push 'git push origin main' $pf) 2
        PF reset -q --hard HEAD~1
    }
    # The reset above removed the folder. Without it nothing is committed and the allow below proves nothing.
    New-Item -ItemType Directory -Force (Join-Path $pf '.workflow/evidence/x') | Out-Null
    Set-Content (Join-Path $pf '.workflow/evidence/x/report.md') '# Report'; PF add -f -- .workflow/evidence/x/report.md; PF commit -q -m report
    Check 'pre-push fixture: the evidence report is committed' (git -C $pf log -1 --format= --name-only) '.workflow/evidence/x/report.md'
    Check 'pre-push allows an unpushed evidence report' (Push 'git push origin main' $pf) 0

    # git-guard
    function Guarded([string]$Command, [string]$Tool = 'Bash') { (Invoke-Hook 'git-guard.ps1' @{ tool_name = $Tool; cwd = $tmp; tool_input = @{ command = $Command } }).Code }
    foreach ($bad in @('git reset --hard', 'git reset HEAD~3 --hard', 'git -C . reset --hard', 'git reset --ha', 'cd x && git reset --hard origin/main',
            'git clean -fdx', 'git clean -xdf', 'git clean --force', 'git grep -O vim foo', 'git grep -nOvim foo', 'git grep -O/usr/bin/true foo', 'git grep -1Oecho foo', 'git grep -i -n3Ovim foo', 'git grep --open-files-in-pager foo',
            'git diff --output=x.txt', 'git log --outp=x.txt')) {
        Check "git-guard blocks: $bad" (Guarded $bad) 2
    }
    foreach ($ok in @('git reset --soft HEAD~1', 'git reset --keep backup/x', 'git clean -xdn', 'git grep -n foo', 'git diff --output-indicator-new=+',
            'git log --oneline', 'git commit -m "use git reset --hard sparingly"', "git commit -F - <<'EOF'`nWhy git clean -fdx is denied.`nEOF")) {
        Check "git-guard allows: $($ok -replace "`n", ' ')" (Guarded $ok) 0
    }
    Check 'git-guard reads a PowerShell here-string as text' (Guarded "`$msg = @'`nNever git reset --hard.`n'@; `$msg | git commit -F -" 'PowerShell') 0

    # git-guard: discarding checkouts, wrappers, aliases, injected config, pushes through it
    foreach ($bad in @('git checkout -f other', 'git checkout --force other', 'git switch -f other', 'git switch --discard-changes other',
            'git read-tree -u --reset HEAD', 'sh -c "git reset --hard"', "bash -c 'git push --force origin main'",
            'pwsh -Command "git clean -fdx"', 'git -c alias.r="reset --hard" r', 'git -c alias.p="push --force" p origin main',
            'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.mirror GIT_CONFIG_VALUE_0=true git push',
            'git push origin refs/tags/backup/merge-20261030T000000Z', 'git push origin backup/merge-20261030T000000Z', 'git push -uf origin main')) {
        Check "git-guard blocks: $bad" (Guarded $bad) 2
    }
    foreach ($ok in @('git checkout -b feature', 'git checkout -- file-f', 'git switch -c feature', 'git read-tree -m -u HEAD',
            'git push origin feature', 'sh -c "git status"')) {
        Check "git-guard allows: $ok" (Guarded $ok) 0
    }
    $al = Join-Path $tmp 'AliasRepo'
    git init -q $al 2>&1 | Out-Null
    git -C $al config alias.nuke 'reset --hard'
    git -C $al config alias.wipe '!git clean -fdx'
    git -C $al config alias.pp 'push'
    git -C $al config alias.st 'status'
    function GuardedIn([string]$Command) { (Invoke-Hook 'git-guard.ps1' @{ tool_name = 'Bash'; cwd = $al; tool_input = @{ command = $Command } }).Code }
    Check 'git-guard expands a configured alias' (GuardedIn 'git nuke') 2
    Check 'git-guard expands a configured shell alias' (GuardedIn 'git wipe') 2
    Check 'git-guard refuses a push through an alias' (GuardedIn 'git pp origin main') 2
    Check 'git-guard allows a harmless alias' (GuardedIn 'git st') 0
    git -C $al config clean.requireForce false
    Check 'git-guard treats clean as clean -f when clean.requireForce is false' (GuardedIn 'git clean -xd') 2
    Check 'git-guard still allows a clean dry run then' (GuardedIn 'git clean -xdn') 0

    # git-guard: spellings of git, transport programs, config that runs a program
    foreach ($bad in @('git.exe reset --hard', '"C:/Program Files/Git/cmd/git.exe" reset --hard', 'git ls-remote --upload-pack=x .',
            'git ls-remote -u x .', 'git fetch --upload-pack=x origin', 'git clone -u x src dst', 'git -c core.sshCommand=x fetch',
            'git -c "core.sshCommand=ssh -i k" fetch', 'git -c clean.requireForce=false clean -xd', 'git -c core.fsmonitor=x status',
            "git ls-remote --upload-pack='touch x; git reset --hard' .")) {
        Check "git-guard blocks: $bad" (Guarded $bad) 2
    }
    foreach ($ok in @('git ls-remote origin', 'git fetch -u origin', 'git -c rerere.enabled=true rebase --continue', 'git -c gc.auto=0 fetch',
            'git -c user.name=t commit -m x')) {
        Check "git-guard allows: $ok" (Guarded $ok) 0
    }

    # pre-push: pattern refspecs, and a secret reachable only from a tag
    Check 'pre-push blocks a pattern refspec' (Push 'git push origin "refs/tags/*"') 2
    Check 'pre-push blocks refs/*:refs/*' (Push "git push origin 'refs/*:refs/*'") 2
    $tg = Join-Path $tmp 'TagRepo'
    git init -q -b main $tg 2>&1 | Out-Null
    function T { git -C $tg -c user.name=t -c user.email=t@t @args 2>&1 | Out-Null }
    Set-Content (Join-Path $tg 'a.txt') 'a'; T add a.txt; T commit -q -m base; T checkout -q --detach
    Set-Content (Join-Path $tg 'k.txt') "var k = `"$fakeKey`";"; T add k.txt; T commit -q -m key; T tag v1; T checkout -q main
    Check 'pre-push sees a secret reachable only from a tag' (Push 'git push origin v1' $tg) 2
    $keySha = [string](git -C $tg rev-parse v1)
    T tag -d v1; T tag backup/x $keySha
    Check 'pre-push leaves backup/* anchors out of the scan' (Push 'git push origin main' $tg) 0
    Check 'pre-push blocks a push to a URL that is not a remote' (Push 'git push https://elsewhere.example/x.git HEAD:main' $tg) 2
    Check 'pre-push blocks --repo <url>' (Push 'git push --repo https://elsewhere.example/x.git main' $tg) 2
    Check 'pre-push blocks a push to a local path' (Push 'git push ../copy main' $tg) 2
    Check 'pre-push still reads -o values as values' (Push 'git push -o ci.skip origin main' $tg) 0

    # git-guard: the auto-allowed `git tag backup/*` creates anchors only
    foreach ($bad in @('git tag backup/x -d v1.0', 'git tag -f backup/x', 'git tag backup/x -f HEAD', 'git tag -d backup/x v1.0',
            'git tag --sort=refname -f backup/x HEAD', 'git tag --format=x -f backup/x', 'git tag -i -f backup/x',
            'git tag -f backup/my-feature/merge-20261030T000000Z', 'git tag -a backup/my-feature/merge-20261030T000000Z -m x', 'git tag -d backup/my-feature/x v1.0')) {
        Check "git-guard blocks: $bad" (Guarded $bad) 2
    }
    foreach ($ok in @('git tag backup/merge-20261030T000000Z', 'git tag backup/x abc1234', 'git tag -d backup/x', 'git tag -a v1.2.0 -m release',
            "git tag -l 'backup/*'", 'git tag --list backup/* --sort=-creatordate',
            'git tag backup/my-feature/merge-20261030T000000Z', 'git tag backup/bug-0042/reset-20261030T000000Z abc1234', 'git tag -d backup/my-feature/x')) {
        Check "git-guard allows: $ok" (Guarded $ok) 0
    }

    # git-guard: `lane-worktree.ps1 -Clean` only from the project root; settings.json sends the command here
    $cleanRoot = Join-Path $tmp 'CleanRoot'
    $cleanWt = Join-Path $cleanRoot '.claude/worktrees/s-t-a1'
    New-Item -ItemType Directory -Force $cleanWt | Out-Null
    $cleanCmd = 'pwsh -NoProfile -File .claude/tools/lane-worktree.ps1 -Clean -Slug s -Into main'
    $projectDirBefore = $env:CLAUDE_PROJECT_DIR
    $env:CLAUDE_PROJECT_DIR = $cleanRoot
    try {
        foreach ($tool in 'Bash', 'PowerShell') {
            function GuardedAt([string]$Dir, [string]$Command) { (Invoke-Hook 'git-guard.ps1' @{ tool_name = $tool; cwd = $Dir; tool_input = @{ command = $Command } }).Code }
            Check "git-guard, ${tool}: -Clean from a worktree cwd is blocked" (GuardedAt $cleanWt $cleanCmd) 2
            Check "git-guard, ${tool}: -Clean from a subdirectory of the root is blocked" (GuardedAt (Join-Path $cleanRoot '.claude') $cleanCmd) 2
            Check "git-guard, ${tool}: -Clean behind a cd into a worktree is blocked" (GuardedAt $cleanRoot "cd .claude/worktrees/s-t-a1 && $cleanCmd") 2
            Check "git-guard, ${tool}: -Clean after other options from a worktree cwd is blocked" (GuardedAt $cleanWt 'pwsh -NoProfile -File .claude/tools/lane-worktree.ps1 -Slug s -Into main -Clean') 2
            Check "git-guard, ${tool}: -Clean from the project root is allowed" (GuardedAt $cleanRoot $cleanCmd) 0
            Check "git-guard, ${tool}: -Clean from the project root, trailing slash, is allowed" (GuardedAt "$cleanRoot/" $cleanCmd) 0
            Check "git-guard, ${tool}: -Clean -Worktree from the project root is allowed" (GuardedAt $cleanRoot "$cleanCmd -Worktree `".claude/worktrees/a;.claude/worktrees/b`"") 0
            Check "git-guard, ${tool}: -Clean -FeatureBranch -DryRun from the project root is allowed" (GuardedAt $cleanRoot "$cleanCmd -FeatureBranch -DryRun") 0
            foreach ($wd in '-wd', '-WorkingDirectory', '-wo') {
                Check "git-guard, ${tool}: -Clean under pwsh $wd is blocked" (GuardedAt $cleanRoot "pwsh -NoProfile $wd .claude/worktrees/s-t-a1 -File .claude/tools/lane-worktree.ps1 -Clean -Slug s -Into main") 2
            }
            Check "git-guard, ${tool}: -Clean behind a cd after leading whitespace is blocked" (GuardedAt $cleanRoot "  cd .claude/worktrees/s-t-a1 && $cleanCmd") 2
            Check "git-guard, ${tool}: -New from a worktree cwd is not this rule's" (GuardedAt $cleanWt 'pwsh -NoProfile -File .claude/tools/lane-worktree.ps1 -New -Slug s -Task t -Attempt 1 -Base HEAD') 0
        }
        Remove-Item Env:CLAUDE_PROJECT_DIR
        Check 'git-guard: -Clean with no CLAUDE_PROJECT_DIR is blocked' (Invoke-Hook 'git-guard.ps1' @{ tool_name = 'Bash'; cwd = $cleanRoot; tool_input = @{ command = $cleanCmd } }).Code 2
    } finally {
        if ($null -ne $projectDirBefore) { $env:CLAUDE_PROJECT_DIR = $projectDirBefore } else { Remove-Item Env:CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue }
    }
    $guardRules = @((Get-Content (Join-Path $hooks '../settings.json') -Raw | ConvertFrom-Json).hooks.PreToolUse | ForEach-Object { $_.hooks } | Where-Object { [string]$_.command -match 'git-guard\.ps1' } | ForEach-Object { [string]$_.if })
    foreach ($tool in 'Bash', 'PowerShell') {
        Check "settings.json sends a $tool lane-worktree.ps1 call to git-guard" ($guardRules -ccontains "$tool(*lane-worktree.ps1*)") $true
    }

    # pre-commit: forms that stage as they commit
    $guidPlain = @{ tool_name = 'Bash'; cwd = $guid; tool_input = @{ command = '' } }
    foreach ($bad in @('git commit -am x', 'git commit -a -m x', 'git commit --all -m x', 'git commit -m x -- Assets/G.cs', 'git commit -m x Assets/G.cs',
            'git commit -o -m x', 'git add Assets/G.cs && git commit -m x', 'git add -A; git commit -m x')) {
        $guidPlain.tool_input.command = $bad
        Check "pre-commit blocks: $bad" (Invoke-Hook 'pre-commit.ps1' $guidPlain).Code 2
    }
    foreach ($ok in @('git commit -m x', 'git commit -qm x', 'git commit -m "two words" 2>&1', 'git commit -F - -v', "git commit -F - <<'EOF'`nWhy git add -A is wrong.`nEOF",
            'git commit --author "A B <a@b>" -m x', 'git commit -C HEAD')) {
        $guidPlain.tool_input.command = $ok
        Check "pre-commit allows: $($ok -replace "`n", ' ')" (Invoke-Hook 'pre-commit.ps1' $guidPlain).Code 0
    }
    Check 'pre-push blocks a force push in a shell wrapper' (Push "bash -c 'git push --force origin main'") 2
    Check 'pre-push blocks pushing an anchor tag' (Push 'git push origin refs/tags/backup/merge-20261030T000000Z') 2

    # package-changed
    $r = Invoke-Hook 'package-changed.ps1' @{ tool_name = 'Edit'; tool_input = @{ file_path = "$tmp/Packages/manifest.json" } }
    Check 'package-changed reminds on a manifest edit' ($r.Out -match 'additionalContext') $true
    $r = Invoke-Hook 'package-changed.ps1' @{ tool_name = 'Bash'; tool_input = @{ command = 'unity command package add com.example.sdk' } }
    Check 'package-changed reminds on unity package add' ($r.Out -match 'additionalContext') $true
    $r = Invoke-Hook 'package-changed.ps1' @{ tool_name = 'Edit'; tool_input = @{ file_path = "$tmp/Assets/A.cs" } }
    Check 'package-changed stays quiet otherwise' ($r.Out -match 'additionalContext') $false

    # editor-lock
    $proj = Join-Path $tmp 'LockProject'
    New-Item -ItemType Directory -Force (Join-Path $proj 'Assets') | Out-Null
    $env:CLAUDE_PROJECT_DIR = $proj
    $lock = Join-Path $proj '.workflow/editor.lock'
    function Lock([string]$Session, [string]$Agent, [string]$Mode, [string]$Command = '') {
        (Invoke-Hook 'editor-lock.ps1' @{ session_id = $Session; agent_type = $Agent; tool_input = @{ subagent_type = $Agent; command = $Command } } @('-Mode', $Mode)).Code
    }
    Check 'lock: A takes it for an Editor holder' (Lock 'A' 'ui-engineer' 'acquire') 0
    Check 'lock: file written' (Test-Path $lock) $true
    Check 'lock: read-only agent passes' (Lock 'A' 'code-reviewer' 'acquire') 0
    Check 'lock: B blocked from an Editor holder' (Lock 'B' 'gameplay-engineer' 'acquire') 2
    Check 'lock: B blocked from unity commands' (Lock 'B' 'x' 'check' 'cd /p && unity command script recompile') 2
    Check 'lock: B free for other commands' (Lock 'B' 'x' 'check' 'git status') 0
    Check 'lock: B may read editor status to confirm a stale lock' (Lock 'B' 'x' 'check' 'unity command editor status') 0
    Check 'lock: a status call chained to a mutation is still blocked' (Lock 'B' 'x' 'check' 'unity status && unity command script recompile') 2
    Lock 'A' 'code-reviewer' 'release' | Out-Null
    Check 'lock: read-only stop keeps it' (Test-Path $lock) $true
    Lock 'A' 'ui-engineer' 'release' | Out-Null
    Check 'lock: holder stop releases it' (Test-Path $lock) $false
    Check 'lock: B takes it after release' (Lock 'B' 'gameplay-engineer' 'acquire') 0
    Lock 'B' 'x' 'clear' | Out-Null
    Check 'lock: clear at turn end' (Test-Path $lock) $false
    Set-Content $lock (@{ session = 'C'; holds = @('ui-engineer'); since = 'old'; updated = 'old'; updatedUnix = 0 } | ConvertTo-Json)
    Check 'lock: stale lock can be taken' (Lock 'D' 'ui-engineer' 'acquire') 0
    Remove-Item $lock

    # editor-lock: the main session's own compile check / test run holds the Editor until its turn ends
    Check 'main: own unity call passes' (Lock 'M' 'x' 'check' 'unity command script recompile') 0
    Check 'main: it takes a main hold' (@((Get-Content $lock -Raw | ConvertFrom-Json).holds) -contains 'main') $true
    Check 'main: another session is kept out meanwhile' (Lock 'N' 'gameplay-engineer' 'acquire') 2
    Lock 'M' 'ui-engineer' 'acquire' | Out-Null
    Lock 'M' 'ui-engineer' 'release' | Out-Null
    Check 'main: an agent stop keeps the main hold' (Test-Path $lock) $true
    Lock 'M' 'x' 'clear' | Out-Null
    Check 'main: turn end releases it' (Test-Path $lock) $false
    function WriteFile([string]$Session, [string]$Path) { (Invoke-Hook 'editor-lock.ps1' @{ session_id = $Session; tool_name = 'Write'; cwd = $proj; tool_input = @{ file_path = $Path } } @('-Mode', 'check')).Code }
    Check 'write: a direct Assets write takes a main hold' (WriteFile 'W' (Join-Path $proj 'Assets/A.cs')) 0
    Check 'write: ... recorded in the lock' (@((Get-Content $lock -Raw | ConvertFrom-Json).holds) -contains 'main') $true
    Check 'write: another session writing into Assets is refused' (WriteFile 'X' (Join-Path $proj 'ProjectSettings/TagManager.asset')) 2
    Check 'write: a write outside Assets/Packages/ProjectSettings passes' (WriteFile 'X' (Join-Path $proj '.workflow/features/x.md')) 0
    Lock 'W' 'x' 'clear' | Out-Null

    # editor-lock: an Editor holder must leave the Editor clean before it stops
    $stop = { param($active) (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'E'; agent_type = 'playtest-tester'; stop_hook_active = $active } @('-Mode', 'release')).Code }
    Lock 'E' 'playtest-tester' 'acquire' | Out-Null
    $env:HOOK_TEST_EDITOR_STATE = 'playing'
    Check 'stop: holder left in Play Mode is sent back' (& $stop $false) 2
    Check 'stop: lock kept while it cleans up' (Test-Path $lock) $true
    Check 'stop: second stop is let through' (& $stop $true) 0
    Lock 'E' 'playtest-tester' 'acquire' | Out-Null
    $env:HOOK_TEST_EDITOR_STATE = 'compile'
    Check 'stop: holder with compile errors is sent back' (& $stop $false) 2
    $env:HOOK_TEST_EDITOR_STATE = 'clean'
    Check 'stop: clean Editor releases' (& $stop $false) 0
    Check 'stop: lock gone after a clean stop' (Test-Path $lock) $false

    # editor-lock: lane A worktree agents never hold or drive the Editor
    $wt = Join-Path $proj 'wt'
    New-Item -ItemType Directory -Force $wt | Out-Null
    Set-Content (Join-Path $wt '.git') 'gitdir: C:/repo/.git/worktrees/wt'
    $iso = (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'F'; tool_input = @{ subagent_type = 'csharp-engineer'; isolation = 'worktree' } } @('-Mode', 'acquire')).Code
    Check 'lane: worktree dispatch passes' $iso 0
    Check 'lane: worktree dispatch takes no hold' (Test-Path $lock) $false
    Check 'lane: unity CLI from a worktree blocked' (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'F'; cwd = $wt; tool_input = @{ command = 'unity command script recompile' } } @('-Mode', 'check')).Code 2
    Check 'lane: unity MCP from a worktree blocked' (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'F'; cwd = $wt; tool_name = 'mcp__unity-mcp__Unity_RunCommand'; tool_input = @{} } @('-Mode', 'check')).Code 2
    Check 'lane: unity MCP from the main checkout passes' (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'F'; cwd = $proj; tool_name = 'mcp__unity-mcp__Unity_RunCommand'; tool_input = @{} } @('-Mode', 'check')).Code 0
    Lock 'F' 'x' 'clear' | Out-Null
    Lock 'G' 'gameplay-engineer' 'acquire' | Out-Null
    $env:HOOK_TEST_EDITOR_STATE = 'playing'
    $laneStop = (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'G'; agent_type = 'csharp-engineer'; cwd = $wt; stop_hook_active = $false } @('-Mode', 'release')).Code
    Check 'lane: worktree agent stop ignores lane B Play Mode' $laneStop 0
    Check 'lane: lane B hold kept' (Test-Path $lock) $true
    Lock 'G' 'backend-engineer' 'acquire' | Out-Null
    $env:HOOK_TEST_EDITOR_STATE = 'clean'
    $laneSame = (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'G'; agent_type = 'backend-engineer'; cwd = $wt; stop_hook_active = $false } @('-Mode', 'release')).Code
    Check 'lane: lane A stop of a same-type agent passes' $laneSame 0
    Check 'lane: lane A stop keeps a same-type lane B hold' (@((Get-Content $lock -Raw | ConvertFrom-Json).holds) -contains 'backend-engineer') $true
    $env:HOOK_TEST_EDITOR_STATE = 'playing'
    Lock 'G' 'x' 'clear' | Out-Null
    # The project itself checked out as a linked worktree is the main checkout, not a lane
    Set-Content (Join-Path $proj '.git') 'gitdir: C:/repo/.git/worktrees/proj'
    Check 'lane: project in a linked worktree may call unity' (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'H'; cwd = $proj; tool_input = @{ command = 'unity command script recompile' } } @('-Mode', 'check')).Code 0
    Lock 'H' 'playtest-tester' 'acquire' | Out-Null
    Check 'lane: project-worktree holder still sent back from Play Mode' (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'H'; agent_type = 'playtest-tester'; cwd = $proj; stop_hook_active = $false } @('-Mode', 'release')).Code 2
    Check 'lane: a lane worktree under that project is still blocked' (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'H'; cwd = $wt; tool_input = @{ command = 'unity command script recompile' } } @('-Mode', 'check')).Code 2
    Lock 'H' 'x' 'clear' | Out-Null
    Remove-Item (Join-Path $proj '.git')
    # Claude Code agent worktrees live at <project>/.claude/worktrees/<name>; a hook may get that worktree as its project dir
    New-Item -ItemType Directory -Force (Join-Path $proj '.git') | Out-Null
    $cw = Join-Path $proj '.claude/worktrees/agent-x'
    New-Item -ItemType Directory -Force (Join-Path $cw 'Assets') | Out-Null
    Set-Content (Join-Path $cw '.git') 'gitdir: C:/repo/.git/worktrees/agent-x'
    $env:CLAUDE_PROJECT_DIR = $cw
    Check 'lane: agent worktree as project dir still blocks unity' (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'J'; cwd = $cw; tool_input = @{ command = 'unity command script recompile' } } @('-Mode', 'check')).Code 2
    Check 'lane: ... and takes no hold in the worktree' (Test-Path (Join-Path $cw '.workflow/editor.lock')) $false
    $env:CLAUDE_PROJECT_DIR = $proj
    Remove-Item -Recurse -Force (Join-Path $proj '.claude'), (Join-Path $proj '.git')
    # A standalone project whose own path contains .claude/worktrees/ keeps its root (no checkout above it)
    $odd = Join-Path $tmp 'Odd/.claude/worktrees/game'
    New-Item -ItemType Directory -Force (Join-Path $odd 'Assets') | Out-Null
    $env:CLAUDE_PROJECT_DIR = $odd
    Lock 'K' 'ui-engineer' 'acquire' | Out-Null
    Check 'lane: a project path merely containing .claude/worktrees keeps its own lock' (Test-Path (Join-Path $odd '.workflow/editor.lock')) $true
    $env:CLAUDE_PROJECT_DIR = $proj
    # Root resolution: main checkouts hold a .git directory, worktrees a .git file
    New-Item -ItemType Directory -Force (Join-Path $odd '.git') | Out-Null
    $oddWt = Join-Path $odd '.claude/worktrees/b'; New-Item -ItemType Directory -Force $oddWt | Out-Null; Set-Content (Join-Path $oddWt '.git') 'gitdir: x/.git/worktrees/b'
    $mainR = Join-Path $tmp 'MainR'; New-Item -ItemType Directory -Force (Join-Path $mainR '.git') | Out-Null
    $wtA = Join-Path $mainR '.claude/worktrees/a'; $wtC = Join-Path $wtA '.claude/worktrees/c'
    New-Item -ItemType Directory -Force $wtC | Out-Null; Set-Content (Join-Path $wtA '.git') 'gitdir: x/.git/worktrees/a'; Set-Content (Join-Path $wtC '.git') 'gitdir: x/.git/worktrees/c'
    . (Join-Path $hooks 'common.ps1')
    $norm = { param($x) ($x -replace '\\', '/').TrimEnd('/') }
    Check 'root: an agent worktree of a project under .claude/worktrees resolves to that project' (& $norm (Get-MainCheckout $oddWt)) (& $norm $odd)
    Check 'root: a worktree nested in a worktree resolves to the main checkout' (& $norm (Get-MainCheckout $wtC)) (& $norm $mainR)
    Check 'root: a plain agent worktree resolves to the main checkout' (& $norm (Get-MainCheckout $wtA)) (& $norm $mainR)
    # A Unity project in a subfolder of a repo that is a linked worktree is still the main checkout
    $sub = Join-Path $tmp 'Repo/Game'
    New-Item -ItemType Directory -Force (Join-Path $sub 'Assets') | Out-Null
    Set-Content (Join-Path $tmp 'Repo/.git') 'gitdir: C:/repo/.git/worktrees/repo'
    $env:CLAUDE_PROJECT_DIR = $sub
    Check 'lane: project in a worktree subfolder may call unity' (Invoke-Hook 'editor-lock.ps1' @{ session_id = 'I'; cwd = $sub; tool_input = @{ command = 'unity command script recompile' } } @('-Mode', 'check')).Code 0
    $env:CLAUDE_PROJECT_DIR = $proj
    Remove-Item Env:HOOK_TEST_EDITOR_STATE

    # records.py and its engine in the project, where the hooks look for them: session-start creates the journals and prints
    # the Records line from it, round-cap reads the ledger and the feature registry through it. bugs.py loads the same engine.
    New-Item -ItemType Directory -Force (Join-Path $proj '.claude/skills/records/scripts') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/records/scripts/journal.py') (Join-Path $proj '.claude/skills/records/scripts')
    Copy-Item (Join-Path $hooks '../skills/records/scripts/records.py') (Join-Path $proj '.claude/skills/records/scripts')

    # session-start
    New-Item -ItemType Directory -Force (Join-Path $proj '.workflow/features') | Out-Null
    Set-Content (Join-Path $proj '.workflow/features/open-one.md') "# Open one`n`n- Status: Open`n- CP: build"
    Set-Content (Join-Path $proj '.workflow/features/done-one.md') "# Done one`n`n- Status: Closed`n- CP: CP4"
    $env:HOOK_TEST_XERJ = 'none'
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start lists the open feature' ($r.Out -match 'open-one') $true
    Check 'session-start skips closed features' ($r.Out -match 'done-one') $false
    Check 'session-start reports Grep without XERJ' ($r.Out -match 'Search: Grep') $true

    # session-start: an empty journal per records store when missing, never the old framework backlog template copy
    $recJournals = 'backlog.jsonl', 'debt.jsonl', 'features.jsonl', 'framework-backlog.jsonl'
    Check 'session-start creates each records journal, empty' (@($recJournals | Where-Object { $f = Join-Path $proj ".workflow/$_"; (Test-Path $f) -and (Get-Item $f).Length -eq 0 }).Count) 4
    New-Item -ItemType Directory -Force (Join-Path $proj '.claude/templates') | Out-Null
    # The retired template, as an older framework copy still holds it: a stub stands in for it.
    Set-Content (Join-Path $proj '.claude/templates/framework-backlog.md') '# Framework backlog'
    $fb = Join-Path $proj '.workflow/framework-backlog.md'
    Remove-Item (Join-Path $proj '.workflow/framework-backlog.jsonl')
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start no longer copies the framework backlog template' ((Test-Path $fb) -or ($r.Out -cmatch 'Framework backlog:')) $false
    Check 'session-start: ... and recreates the missing journal' (Test-Path (Join-Path $proj '.workflow/framework-backlog.jsonl')) $true
    [IO.File]::WriteAllText((Join-Path $proj '.workflow/debt.jsonl'), "kept`n")
    Invoke-Hook 'session-start.ps1' @{} | Out-Null
    Check 'session-start keeps an existing journal as it is' ([IO.File]::ReadAllText((Join-Path $proj '.workflow/debt.jsonl'))) "kept`n"
    [IO.File]::WriteAllBytes((Join-Path $proj '.workflow/debt.jsonl'), [byte[]]@())
    # FW-0050: under load records.py stats can pass the hook's 3 s bound, and the hook then prints its designed timeout line.
    # Only that exact line earns a retry (state unchanged: 0 open everywhere); any other output is judged as is.
    $rRec = $r
    $recTries = 1
    while ($rRec.Out -match '(?m)^Records: unavailable - timed out after \d+ s\s*$' -and $recTries -lt 3) {
        $rRec = Invoke-Hook 'session-start.ps1' @{}
        $recTries++
    }
    if ($recTries -gt 1) { Observe 'session-start Records line: tries until stats answered inside its bound (FW-0050)' $recTries }
    Check 'session-start prints the Records line, ASCII' ($rRec.Out -match '(?m)^Records: backlog 0 open, framework backlog 0 open, debt 0 open, features 0 open\s*$') $true
    Check 'session-start: ... and names the migrate command for the un-migrated feature file' ($r.Out -match "(?m)^Records: not migrated - 2 feature file\(s\) with a '- Status:' line\. Preview: \S+.* -I \.claude/skills/records/scripts/records\.py --root `"[^`"]+`" migrate --from-md --dry-run") $true

    # memory: capture (Stop hook) and the session-start status line, against a copy of mem.py
    $memDir = Join-Path $proj '.claude/skills/mem/scripts'
    New-Item -ItemType Directory -Force $memDir, (Join-Path $proj '.claude/hooks') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/mem/scripts/mem.py') $memDir
    Copy-Item (Join-Path $hooks 'secret-patterns.txt') (Join-Path $proj '.claude/hooks')
    $tr = Join-Path $tmp 'transcript.jsonl'
    $lines = @(
        @{ type = 'user'; timestamp = '2026-10-28T01:00:00Z'; message = @{ content = "Remember key $fakeKey" } },
        @{ type = 'assistant'; timestamp = '2026-10-28T01:00:01Z'; message = @{ content = @(@{ type = 'text'; text = 'Noted.' }) } }
    ) | ForEach-Object { $_ | ConvertTo-Json -Depth 6 -Compress }
    [IO.File]::WriteAllLines($tr, [string[]]$lines)
    $stopIn = @{ session_id = 'cafe0123-x'; transcript_path = $tr; cwd = $proj }
    $env:MEM_CAPTURE = '0'
    Invoke-Hook 'memory-capture.ps1' $stopIn | Out-Null
    Check 'capture honours MEM_CAPTURE=0' (Test-Path (Join-Path $proj '.memory/traces')) $false
    Remove-Item Env:MEM_CAPTURE
    Check 'capture exits 0' (Invoke-Hook 'memory-capture.ps1' $stopIn).Code 0
    $trace = Join-Path $proj '.memory/traces/2026/10/2026-10-28-cafe0123.jsonl'
    Check 'capture writes the session trace' (Test-Path $trace) $true
    $traceText = if (Test-Path $trace) { Get-Content $trace -Raw } else { '' }
    Check 'capture redacts the secret' ($traceText -match 'REDACTED' -and $traceText -notmatch $fakeKey) $true
    $env:HOOK_TEST_XERJ = 'up'
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start reports memory counts' ($r.Out -match 'Memory: T 2 turns/1 sessions') $true
    Check 'session-start reports XERJ up' ($r.Out -match 'Search: XERJ up, prefix lockproject') $true

    # search-guard: deny repo-wide content search while XERJ is up
    function Guard([hashtable]$Payload) { ((Invoke-Hook 'search-guard.ps1' $Payload).Out -match '"permissionDecision":"deny"') }
    function GrepIn([string]$Path, [string]$Mode = 'content') { @{ tool_name = 'Grep'; cwd = $proj; tool_input = @{ pattern = 'Foo'; path = $Path; output_mode = $Mode } } }
    function Shell([string]$Tool, [string]$Command) { @{ tool_name = $Tool; cwd = $proj; tool_input = @{ command = $Command } } }
    Check 'guard: Grep content over the repo denied' (Guard (GrepIn '')) $true
    Check 'guard: Grep content over a top folder denied' (Guard (GrepIn 'Assets')) $true
    Check 'guard: Grep content in a deep folder allowed' (Guard (GrepIn 'Assets/_Project/Scripts')) $false
    Check 'guard: ./Assets/ is a top folder, denied' (Guard (GrepIn './Assets/')) $true
    Check 'guard: .\ is the root, denied' (Guard (GrepIn '.\')) $true
    Check 'guard: Grep content in a file allowed' (Guard (GrepIn "$proj/Assets/A.cs")) $false
    Check 'guard: Grep in a hidden folder allowed' (Guard (GrepIn '.claude/skills')) $false
    Check 'guard: Grep file list allowed' (Guard (GrepIn '' 'files_with_matches')) $false
    Check 'guard: rg over the repo denied' (Guard (Shell 'Bash' 'rg -n Foo')) $true
    Check 'guard: cd && grep -rn . denied' (Guard (Shell 'Bash' 'cd /p && grep -rn Foo .')) $true
    Check 'guard: git grep denied' (Guard (Shell 'PowerShell' 'git grep Foo')) $true
    Check 'guard: Select-String -Recurse denied' (Guard (Shell 'PowerShell' 'Get-ChildItem -Recurse | Select-String Foo')) $true
    Check 'guard: rg in a file allowed' (Guard (Shell 'Bash' 'rg Foo Assets/A.cs')) $false
    Check 'guard: grep without -r allowed' (Guard (Shell 'Bash' 'grep Foo notes.txt')) $false
    Check 'guard: rg -l allowed' (Guard (Shell 'Bash' 'rg -l Foo')) $false
    Check 'guard: rg --files allowed' (Guard (Shell 'Bash' 'rg --files')) $false
    Check 'guard: grep -rl allowed' (Guard (Shell 'Bash' 'grep -rl Foo .')) $false
    Check 'guard: grep --recursive denied' (Guard (Shell 'Bash' 'grep --recursive Foo .')) $true
    Check 'guard: rg -C 3 still denied' (Guard (Shell 'Bash' 'rg -C 3 Foo')) $true
    Check 'guard: Select-String -SimpleMatch -Recurse denied' (Guard (Shell 'PowerShell' 'Get-ChildItem -Recurse | Select-String -SimpleMatch Foo')) $true
    Check 'guard: Select-String -List allowed' (Guard (Shell 'PowerShell' 'Get-ChildItem -Recurse | Select-String Foo -List')) $false
    New-Item -ItemType Directory -Force (Join-Path $proj '.claude/agents') | Out-Null
    Set-Content (Join-Path $proj '.claude/agents/code-reviewer.md') "---`nname: code-reviewer`ntools: Read, Grep, Glob`n---"
    Set-Content (Join-Path $proj '.claude/agents/ui-engineer.md') "---`nname: ui-engineer`ntools: Read, Grep, PowerShell`n---"
    $sub = GrepIn ''
    $sub.agent_type = 'code-reviewer'
    Check 'guard: shell-less subagent allowed' (Guard $sub) $false
    $sub.agent_type = 'ui-engineer'
    Check 'guard: subagent with a shell denied' (Guard $sub) $true
    Set-Content (Join-Path $proj '.claude/agents/all-tools.md') "---`nname: all-tools`nmodel: x`n---"
    $sub.agent_type = 'all-tools'
    Check 'guard: agent without a tools line has a shell' (Guard $sub) $true
    Set-Content (Join-Path $proj '.claude/agents/listed.md') "---`nname: listed`ntools:`n  - Read`n  - Grep`nmodel: x`n---"
    $sub.agent_type = 'listed'
    Check 'guard: YAML-list tools without a shell allowed' (Guard $sub) $false
    $env:HOOK_TEST_XERJ = 'down'
    Check 'guard: XERJ down allows everything' (Guard (GrepIn '')) $false
    Remove-Item Env:HOOK_TEST_XERJ
    $now = [long]([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalSeconds
    Set-Content (Join-Path $proj '.memory/.state/xerj.json') "{`"state`":`"none`",`"at`":$now}"
    Check 'probe: a fresh none/down result is reused' ((Invoke-Hook 'session-start.ps1' @{}).Out -match 'Search: Grep\.') $true
    Set-Content (Join-Path $proj '.memory/.state/xerj.json') "{`"state`":`"none`",`"at`":$($now - 600)}"
    $env:XERJ_URL = 'http://127.0.0.1:1'
    $r = (Invoke-Hook 'session-start.ps1' @{}).Out
    $expect = if (Get-Command xerj -CommandType Application -ErrorAction SilentlyContinue) { 'node down' } else { 'Search: Grep\.' }
    Check 'probe: an expired result is probed again' ($r -match $expect) $true
    Set-Content (Join-Path $proj '.memory/.state/xerj.json') "{`"state`":`"up`",`"at`":$now}"
    Check 'probe: a cached up is never trusted' (Guard (GrepIn '')) $false
    $env:XERJ_URL = 'http://10.0.0.5:9200'
    Remove-Item (Join-Path $proj '.memory/.state/xerj.json')
    Check 'probe: a non-loopback node counts as no XERJ' ((Invoke-Hook 'session-start.ps1' @{}).Out -match 'not loopback') $true
    Remove-Item Env:XERJ_URL

    # round-cap ($proj is CLAUDE_PROJECT_DIR). First an un-migrated feature file: the registry journal is empty, so its
    # header counts, and records.py starts only for the ledger.
    $feat = Join-Path $proj '.workflow/features/demo.md'
    New-Item -ItemType Directory -Force (Split-Path $feat) | Out-Null
    function Feature([string]$Rounds, [string]$Gd = '', [string]$Status = 'Open') {
        Set-Content $feat "# Demo`n`n- Status: $Status`n- Size: M, Risk flag: no`n- Rounds: $Rounds`n`n## Main GD decisions`n$Gd`n`n## Spec`n" -Encoding UTF8
    }
    function Dispatch([string]$Brief) { (Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Agent'; tool_input = @{ prompt = $Brief } } @('-Mode', 'dispatch')).Code }
    function EditState([string]$Path) { (Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Edit'; tool_input = @{ file_path = $Path } } @('-Mode', 'edit')).Code }
    $brief = 'Fix the HUD. Feature file: .workflow/features/demo.md'
    Feature 'review 1/3, QA 0/2, rework 1/6'
    Check 'round-cap: under every cap dispatches' (Dispatch $brief) 0
    Check 'round-cap: under every cap edits quietly' (EditState $feat) 0
    Feature 'review 3/3, QA 0/2, rework 3/6'
    Check 'round-cap: at a cap still dispatches (architect + one more)' (Dispatch $brief) 0
    Check 'round-cap: at a cap the edit warns' (EditState $feat) 2
    Feature 'review 4/3, QA 0/2, rework 4/6'
    Check 'round-cap: past the review cap blocks' (Dispatch $brief) 2
    Feature 'review 1/3, QA 0/2, rework 7/6'
    Check 'round-cap: past the feature rework cap blocks' (Dispatch $brief) 2
    Feature 'review 4/5, QA 0/2, rework 4/6'
    Check 'round-cap: a raised cap without a main GD record blocks' (Dispatch $brief) 2
    Feature 'review 4/5, QA 0/2, rework 4/6' '- 2026-10-29 extra round: review +2'
    Check 'round-cap: a raised cap with a main GD record dispatches' (Dispatch $brief) 0
    Set-Content $feat "# Demo`n`n- Status: Open`n- Size: M, Risk flag: no`n- Rounds: review 4/5, QA 0/2, rework 4/6`n`n## GD decisions`n- 2026-10-29 extra round: review +2`n`n## Spec`n" -Encoding UTF8
    Check 'round-cap: an extra round under the old heading still raises the cap' (Dispatch $brief) 0
    Feature 'review 9/3, QA 0/2, rework 9/6' '' 'Closed'
    Check 'round-cap: a closed feature is not checked' (Dispatch $brief) 0
    Check 'round-cap: a brief naming no state passes' (Dispatch 'Explain the HUD') 0
    # Advisers read and advise: nothing here blocks them, and every other agent keeps its cap.
    function DispatchAs([string]$Agent, [string]$Brief) { (Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Agent'; tool_input = @{ prompt = $Brief; subagent_type = $Agent } } @('-Mode', 'dispatch')).Code }
    Feature 'review 4/3, QA 0/2, rework 4/6'
    foreach ($a in 'product-owner', 'game-designer', 'monetization-designer') { Check "round-cap: $a passes on a past-cap feature" (DispatchAs $a $brief) 0 }
    Check 'round-cap: code-reviewer is still blocked on a past-cap feature' (DispatchAs 'code-reviewer' $brief) 2
    Check 'round-cap: critic is still blocked on a past-cap feature' (DispatchAs 'critic' $brief) 2
    Check 'round-cap: an adviser name in another case is not exempt' (DispatchAs 'Product-Owner' $brief) 2
    $advCorrupt = Join-Path (Split-Path (Split-Path $feat)) 'rounds.corrupt-adviser-test.json'
    Set-Content $advCorrupt '{'
    Feature 'review 1/3, QA 0/2, rework 1/6'
    Check 'round-cap: an adviser passes with a corrupt ledger file' (DispatchAs 'game-designer' 'Read the loop.') 0
    Check 'round-cap: code-reviewer is still blocked by a corrupt ledger file' (DispatchAs 'code-reviewer' 'Read the loop.') 2
    Remove-Item $advCorrupt
    # QA edge cases (game-production-agent, qa-lead plan C3): the exemption is the exact subagent_type, nothing near it, nothing in a brief.
    Feature 'review 4/3, QA 0/2, rework 4/6'
    foreach ($near in @('product-owner-x', 'x-product-owner', 'product-owner ', ' product-owner', 'product-owner2', 'product_owner', 'PRODUCT-OWNER',
            'game-designer-v2', 'monetization-designer-', 'monetization_designer', 'product-owner,game-designer', 'critic', 'researcher', '')) {
        Check "round-cap: '$near' is not an adviser and stays capped" (DispatchAs $near $brief) 2
    }
    $namedAdvisers = "$brief`nAdvisory-Thread: m2`nSubagent: product-owner`nAgent: game-designer`nsubagent_type: monetization-designer"
    foreach ($gate in 'code-reviewer', 'security-reviewer', 'qa-lead') {
        Check "round-cap: adviser names and an Advisory-Thread line in a $gate brief do not exempt it" (DispatchAs $gate $namedAdvisers) 2
    }
    $noMarker = 'Read the loop. State is in .workflow/features/demo.md (no Feature: line).'
    Check 'round-cap: an adviser with no Feature: line passes' (DispatchAs 'product-owner' $noMarker) 0
    Check 'round-cap: ... a gate with the same brief is capped through the path it names' (DispatchAs 'code-reviewer' $noMarker) 2
    Check 'round-cap: an adviser with an empty brief passes' (DispatchAs 'game-designer' '') 0
    Check 'round-cap: an adviser with a Feature: line that names no feature file passes' (DispatchAs 'monetization-designer' "Feature: none`nBug: BUG-9999") 0
    function WorkflowLaunch([hashtable]$ToolInput) { (Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Workflow'; tool_input = $ToolInput } @('-Mode', 'dispatch')).Code }
    $wfArgs = @{ feature = '.workflow/features/demo.md'; round = 5 }
    Check 'round-cap: a Workflow launch past the cap is blocked' (WorkflowLaunch @{ name = 'review-gate'; args = $wfArgs }) 2
    Check 'round-cap: ... with the args given as a JSON string' (WorkflowLaunch @{ name = 'review-gate'; args = ($wfArgs | ConvertTo-Json -Compress) }) 2
    foreach ($a in 'product-owner', 'game-designer', 'monetization-designer') {
        Check "round-cap: a Workflow launch carrying subagent_type $a is still capped" (WorkflowLaunch @{ name = 'review-gate'; subagent_type = $a; args = $wfArgs }) 2
    }
    Check 'round-cap: a Workflow launch naming a target and no feature is not checked against the feature cap' (WorkflowLaunch @{ name = 'review-gate'; args = @{ target = 'Assets/' } }) 0
    Feature 'review 1/3, QA 0/2, rework 1/6'
    Check 'round-cap: a Workflow launch under the cap passes' (WorkflowLaunch @{ name = 'review-gate'; args = $wfArgs }) 0
    # QA edge cases (game-production-agent, qa-lead plan C6): a feature file holding the old and the new heading.
    function FeatureWith([string]$Body) { Set-Content $feat "# Demo`n`n- Status: Open`n- Size: M, Risk flag: no`n- Rounds: $($Body.Split('|')[0])`n`n$($Body.Split('|')[1])`n`n## Spec`n" -Encoding UTF8 }
    $oldH = "## GD decisions`n- 2026-10-29 extra round: review +2"
    $newH = "## Main GD decisions`n- 2026-10-30 extra round: review +2"
    $emptyOld = "## GD decisions`n- 2026-10-29 CP2 approved"
    $emptyNew = "## Main GD decisions`n- 2026-10-30 CP2 approved"
    FeatureWith "review 4/5, QA 0/2, rework 4/6|$newH`n`n$emptyOld"
    Check 'round-cap: both headings, the extra round under the new one, new one first: honored' (Dispatch $brief) 0
    FeatureWith "review 4/5, QA 0/2, rework 4/6|$oldH`n`n$emptyNew"
    Check 'round-cap: both headings, the extra round under the old one, old one first: honored' (Dispatch $brief) 0
    FeatureWith "review 4/5, QA 0/2, rework 4/6|$emptyOld`n`n$newH"
    # BUG-0012 (fixed): an extra round under the second heading must be honored; both headings are read.
    Check 'round-cap: both headings, the extra round only under the new one, which comes second: honored (BUG-0012)' (Dispatch $brief) 0
    FeatureWith "review 4/5, QA 0/2, rework 4/6|$emptyNew`n`n$oldH"
    Check 'round-cap: both headings, the extra round only under the old one, which comes second: honored (BUG-0012)' (Dispatch $brief) 0
    FeatureWith "review 4/5, QA 0/2, rework 4/6|$emptyOld`n`n$emptyNew"
    Check 'round-cap: both headings, no extra round anywhere: a raised cap is refused' (Dispatch $brief) 2
    FeatureWith "review 5/5, QA 0/2, rework 5/6|$oldH`n`n$newH"
    Check 'round-cap: both headings each with an extra round: at the cap still dispatches' (Dispatch $brief) 0
    FeatureWith "review 6/5, QA 0/2, rework 6/6|$oldH`n`n$newH"
    Check 'round-cap: ... and past it blocks: the second heading adds no capacity' (Dispatch $brief) 2
    FeatureWith "review 6/5, QA 0/2, rework 6/6|$newH`n`n$oldH"
    Check 'round-cap: ... in the other heading order too' (Dispatch $brief) 2
    FeatureWith "review 4/5, QA 0/2, rework 4/6|$oldH"
    Set-Content $feat ((Get-Content $feat -Raw) -replace "`r?`n", "`r`n") -NoNewline -Encoding UTF8
    Check 'round-cap: an old heading in a CRLF file is honored' (Dispatch $brief) 0
    FeatureWith "review 4/5, QA 0/2, rework 4/6|$newH"
    Set-Content $feat ((Get-Content $feat -Raw) -replace "`r?`n", "`r`n") -NoNewline -Encoding UTF8
    Check 'round-cap: a new heading in a CRLF file is honored' (Dispatch $brief) 0
    FeatureWith "review 4/5, QA 0/2, rework 4/6|$($newH -replace '^## ', '### ')"
    Observe 'round-cap, an extra round under a level-3 heading (0 = honored)' (Dispatch $brief)
    FeatureWith "review 4/5, QA 0/2, rework 4/6|$($newH -replace '## Main GD decisions', '## main gd decisions')"
    Observe 'round-cap, an extra round under a lower-case heading (0 = honored)' (Dispatch $brief)
    FeatureWith "review 4/5, QA 0/2, rework 4/6|## Decisions`n- extra round: review +2"
    Check 'round-cap: an extra round under an unrelated heading is not a main GD record' (Dispatch $brief) 2
    Feature 'review 1/3, QA 0/2, rework 1/6'

    # round-cap on the feature registry: records.py writes it, "feature counters" reads it; no feature file is needed.
    $recPy = @(Resolve-Python $proj)
    function RecCli([string[]]$CliArgs, [string]$Stdin = '', [string]$Root = $proj) {
        $rest = @($recPy | Select-Object -Skip 1)
        $cli = Join-Path $Root '.claude/skills/records/scripts/records.py'
        $out = if ($Stdin) { $Stdin | & $recPy[0] @rest -I $cli --root $Root @CliArgs 2>&1 } else { & $recPy[0] @rest -I $cli --root $Root @CliArgs 2>&1 }
        if ($LASTEXITCODE -ne 0) { Write-Host "FAIL  fixture: records.py $($CliArgs -join ' '): $out"; $script:failures++ }
        return (Join-Output $out)
    }
    function RecEdit([string]$Command) { Invoke-Hook 'round-cap.ps1' @{ tool_name = 'PowerShell'; tool_input = @{ command = $Command } } @('-Mode', 'edit') }
    function DispatchOut([string]$Brief) { Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Agent'; tool_input = @{ prompt = $Brief } } @('-Mode', 'dispatch') }
    function ClearRegistry {
        Remove-Item (Join-Path $proj '.workflow/records.db*') -Force -ErrorAction SilentlyContinue
        [IO.File]::WriteAllBytes((Join-Path $proj '.workflow/features.jsonl'), [byte[]]@())
        Get-ChildItem (Join-Path $proj '.workflow/features') | Where-Object { $_.Name -like 'reg-*' } | Remove-Item -Recurse -Force
    }
    RecCli @('feature', 'add') '{"slug":"reg-demo","size":"M"}' | Out-Null
    $regBrief = 'Feature: .workflow/features/reg-demo.md'
    Check 'registry: a registered feature with no feature file, under every cap, dispatches' (Dispatch $regBrief) 0
    RecCli @('feature', 'round', 'reg-demo', 'review', '+3', '--note', 'test round') | Out-Null
    Check 'registry: at a cap still dispatches' (Dispatch $regBrief) 0
    $regCmd = 'python -I .claude/skills/records/scripts/records.py --root . feature round reg-demo review +1 --note x'
    $r = RecEdit $regCmd
    Check 'registry: a records.py command naming the feature warns at the cap' ($r.Code -eq 2 -and $r.Out -match 'feature reg-demo: review 3/3' -and $r.Out -match 'at the cap') $true
    Check 'registry: ... and names the records.py stop-rule command' ($r.Out -match 'records\.py feature stop-rule reg-demo review --extra-dispatch unused' -and $r.Out -notmatch "record '- Stop rule:'") $true
    $r = RecEdit 'python -I records.py csv add decisions --feature reg-demo'
    Check 'registry: ... and so does one naming it with --feature' ($r.Code -eq 2 -and $r.Out -match 'feature reg-demo: review 3/3') $true
    $r = RecEdit 'python -I records.py backlog list --open'
    Check 'registry: a records.py command naming no feature is silent' ($r.Code -eq 0 -and -not $r.Out.Trim()) $true
    $r = RecEdit 'git log --grep reg-demo'
    Check 'registry: a command that calls neither CLI is silent' ($r.Code -eq 0 -and -not $r.Out.Trim()) $true
    RecCli @('feature', 'stop-rule', 'reg-demo', 'review', '--extra-dispatch', 'unused', '--note', 'test') | Out-Null
    Check 'registry: a recorded stop rule silences the at-cap message' (RecEdit $regCmd).Code 0
    RecCli @('feature', 'round', 'reg-demo', 'review', '+1', '--note', 'test round') | Out-Null
    $r = DispatchOut $regBrief
    Check 'registry: past the cap blocks' ($r.Code -eq 2 -and $r.Out -match 'feature reg-demo: review 4/3') $true
    Check 'registry: ... naming records.py feature extra-round' ($r.Out -match 'records\.py feature extra-round <slug> <counter> \+n --note <the order> --by "main GD"') $true
    Check 'registry: ... and the past-cap edit message is never silenced' ((RecEdit $regCmd).Out -match 'past the cap') $true
    RecCli @('feature', 'extra-round', 'reg-demo', 'review', '+1', '--note', 'main GD order', '--by', 'main GD') | Out-Null
    Check 'registry: a main GD extra round raises the cap' (Dispatch $regBrief) 0
    Check 'registry: a Workflow launch reads the registry too' (WorkflowLaunch @{ name = 'review-gate'; args = @{ feature = '.workflow/features/reg-demo.md'; round = 6 } }) 0
    RecCli @('feature', 'round', 'reg-demo', 'qa', '+3', '--note', 'test round') | Out-Null
    Check 'registry: past the QA cap blocks' (Dispatch $regBrief) 2
    Check 'registry: ... and an adviser still passes' (DispatchAs 'product-owner' $regBrief) 0
    RecCli @('feature', 'set-state', 'reg-demo', 'Closed', '--note', 'done') | Out-Null
    Check 'registry: a closed feature is not checked' (Dispatch $regBrief) 0
    RecCli @('feature', 'add') '{"slug":"reg-large","size":"L"}' | Out-Null
    RecCli @('feature', 'round', 'reg-large', 'rework', '+8', '--note', 'test round') | Out-Null
    Check 'registry: an L feature takes the rework cap 8' (Dispatch 'Feature: .workflow/features/reg-large.md') 0
    RecCli @('feature', 'round', 'reg-large', 'rework', '+1', '--note', 'test round') | Out-Null
    Check 'registry: ... and blocks past it' (Dispatch 'Feature: .workflow/features/reg-large.md') 2
    # The registry wins a slug an un-migrated header also holds; that file then needs no Rounds line.
    RecCli @('feature', 'add') '{"slug":"reg-both","size":"M"}' | Out-Null
    $regBoth = Join-Path $proj '.workflow/features/reg-both.md'
    Set-Content $regBoth "# Both`n`n- Status: Open`n- Size: M`n- Rounds: review 9/3, QA 0/2, rework 9/6`n" -Encoding UTF8
    Check 'registry: the registry wins over a feature file header' (Dispatch 'Feature: .workflow/features/reg-both.md') 0
    Set-Content $regBoth "# Both`n`n- Status: Open`n" -Encoding UTF8
    Check 'registry: ... and a registered feature''s file needs no Rounds line' (EditState $regBoth) 0
    # A migrated file (no header) the registry does not hold: default caps, and the edit says so.
    $regMissing = Join-Path $proj '.workflow/features/reg-missing.md'
    Set-Content $regMissing "# Missing`n`n- State: records.py feature show reg-missing`n" -Encoding UTF8
    $r = Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Edit'; tool_input = @{ file_path = $regMissing } } @('-Mode', 'edit')
    Check 'registry: a feature file the registry does not hold warns on edit' ($r.Code -eq 2 -and $r.Out -match 'feature reg-missing: not in the feature registry') $true
    Check 'registry: ... and dispatches under the default caps' (Dispatch 'Feature: .workflow/features/reg-missing.md') 0
    Check 'registry: a slug with no record and no file passes' (Dispatch 'Feature: .workflow/features/reg-nowhere.md') 0
    # A name records.py refuses never reaches it: its feature file alone counts.
    $regUpper = Join-Path $proj '.workflow/features/Reg_Upper.md'
    Set-Content $regUpper "# U`n`n- Status: Open`n- Rounds: review 4/3, QA 0/2, rework 0/6`n" -Encoding UTF8
    $r = DispatchOut 'Feature: .workflow/features/Reg_Upper.md'
    Check 'registry: a slug records.py cannot hold falls back to its feature file' ($r.Code -eq 2 -and $r.Out -match 'feature Reg_Upper: review 4/3') $true
    Remove-Item $regUpper
    # Fail closed on a registry the CLI cannot read.
    $featJournal = Join-Path $proj '.workflow/features.jsonl'
    $savedReg = [IO.File]::ReadAllText($featJournal)
    [IO.File]::AppendAllText($featJournal, "{ not json`n")
    $r = DispatchOut 'Feature: .workflow/features/reg-large.md'
    Check 'registry: a malformed journal blocks, naming the records.py call' ($r.Code -eq 2 -and $r.Out -match 'cannot be checked' -and $r.Out -match 'records\.py feature counters reg-large failed') $true
    $r = Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Edit'; tool_input = @{ file_path = $regBoth } } @('-Mode', 'edit')
    Check 'registry: ... and an edit gets the message only' ($r.Code -eq 2 -and $r.Out -match 'could not be read' -and $r.Out -notmatch 'Stop rule') $true
    [IO.File]::WriteAllText($featJournal, $savedReg)
    ClearRegistry
    # Bugs come from real bugs.py calls: the CLI owns the journal format. A copy of it, beside the mem.py copy it needs.
    $bugsDir = Join-Path $proj '.claude/skills/bugs/scripts'
    New-Item -ItemType Directory -Force $bugsDir | Out-Null
    Copy-Item (Join-Path $hooks '../skills/bugs/scripts/bugs.py') $bugsDir
    # bugs.py loads the shared journal engine by path, and records.py for the debt mirror: both were copied above.
    $bugPy = @(Resolve-Python $proj)
    $bugRoot = $proj
    $bugFields = '{"title":"HUD bar wrong","description":"The HUD bar shows the wrong value.","priority":"High","repro":"not yet","expected":"Value per the GDD","actual":"Wrong value","evidence":"none yet"}'
    function BugCli([string[]]$CliArgs, [string]$Stdin = '') {
        $rest = @($bugPy | Select-Object -Skip 1)
        $cli = Join-Path $bugRoot '.claude/skills/bugs/scripts/bugs.py'
        $out = if ($Stdin) { $Stdin | & $bugPy[0] @rest -I $cli --root $bugRoot @CliArgs 2>&1 } else { & $bugPy[0] @rest -I $cli --root $bugRoot @CliArgs 2>&1 }
        if ($LASTEXITCODE -ne 0) { Write-Host "FAIL  fixture: bugs.py $($CliArgs -join ' '): $out"; $script:failures++ }
        return (Join-Output $out)
    }
    function ClearBugs { Remove-Item (Join-Path $bugRoot '.workflow/bugs.*') -Force -ErrorAction SilentlyContinue }
    function MoveBug([string]$Id, [string[]]$Statuses) { foreach ($s in $Statuses) { BugCli @('set-status', $Id, $s, '--note', 'test move') | Out-Null } }
    # One bug, BUG-0001, in $Status with $Fix used fix rounds. A Duplicate points at a second bug.
    function Bugs([string]$Status, [int]$Fix) {
        ClearBugs
        BugCli @('add') $bugFields | Out-Null
        if ($Fix) { BugCli @('round', 'BUG-0001', 'fix', "+$Fix", '--note', 'test round') | Out-Null }
        switch ($Status) {
            'Request' {}
            'Reopen' { MoveBug 'BUG-0001' 'Processing', 'Resolved', 'Review', 'Reopen' }
            'Complete' { MoveBug 'BUG-0001' 'Processing', 'Resolved', 'Review', 'Complete' }
            'Duplicate' {
                BugCli @('add') $bugFields | Out-Null
                BugCli @('set-status', 'BUG-0001', 'Duplicate', '--duplicate-of', 'BUG-0002', '--note', 'test move') | Out-Null
            }
            default { BugCli @('set-status', 'BUG-0001', $Status, '--by', 'main GD', '--note', 'test move') | Out-Null }
        }
    }
    function DispatchR([string]$Brief) { Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Agent'; tool_input = @{ prompt = $Brief } } @('-Mode', 'dispatch') }
    function ShellEdit([string]$Command, [string]$Tool = 'PowerShell') { Invoke-Hook 'round-cap.ps1' @{ tool_name = $Tool; tool_input = @{ command = $Command } } @('-Mode', 'edit') }
    $bugCall = 'python -I .claude/skills/bugs/scripts/bugs.py round BUG-0001 fix +1 --note x'
    Bugs 'Reopen' 3
    Check 'round-cap: a bug past its cap blocks' (Dispatch 'Fix BUG-0001') 2
    $r = ShellEdit $bugCall
    Check 'round-cap: a bugs.py command warns past the cap' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 3/2' -and $r.Out -match 'past the cap') $true
    Bugs 'Reopen' 1
    Check 'round-cap: a bug under its cap dispatches' (Dispatch 'Fix BUG-0001') 0
    Check 'round-cap: a bugs.py command under the cap is silent' (ShellEdit $bugCall).Code 0
    Bugs 'Reopen' 2
    Check 'round-cap: a bug at its cap still dispatches' (Dispatch 'Fix BUG-0001') 0
    $r = ShellEdit $bugCall 'Bash'
    Check 'round-cap: a bugs.py command warns at the cap' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 2/2' -and $r.Out -match 'at the cap') $true
    Check 'round-cap: ... and names the bug''s stop-rule command' ($r.Out -match 'bugs\.py stop-rule BUG-0001 fix --extra-dispatch unused' -and $r.Out -notmatch "record '- Stop rule:'") $true
    BugCli @('stop-rule', 'BUG-0001', 'fix', '--extra-dispatch', 'unused', '--note', 'test') | Out-Null
    Check 'round-cap: a Stop rule silences the at-cap message' (ShellEdit $bugCall).Code 0
    BugCli @('round', 'BUG-0001', 'fix', '+1', '--note', 'test') | Out-Null
    Check 'round-cap: ... and never the past-cap message' ((ShellEdit $bugCall).Out -match 'past the cap') $true
    Bugs 'Reopen' 3
    $r = DispatchR 'Fix BUG-0001'
    Check 'round-cap: the past-cap block names bugs.py extra-round' ($r.Out -match 'bugs\.py extra-round') $true
    BugCli @('extra-round', 'BUG-0001', 'fix', '+1', '--note', 'main GD order') | Out-Null
    Check 'round-cap: an extra round raises the cap' (Dispatch 'Fix BUG-0001') 0
    Bugs 'Complete' 3
    Check 'round-cap: a Complete bug is not checked' (Dispatch 'Verify BUG-0001') 0
    Check 'round-cap: a settled bug gets no cap message' (ShellEdit $bugCall).Code 0
    Bugs 'Accepted' 3
    Check 'round-cap: an accepted bug is settled, not capped' (Dispatch 'Bug: BUG-0001') 0
    Bugs 'Duplicate' 3
    Check 'round-cap: a duplicate bug is settled' (Dispatch 'Bug: BUG-0001') 0
    Bugs 'Backlog' 3
    Check 'round-cap: a Backlog bug is not capped' (Dispatch 'Bug: BUG-0001') 0
    Check 'round-cap: an unknown id passes' (Dispatch 'Fix BUG-0999') 0
    # One bug however its ID is spelled: case, short and over-padded forms mean the canonical ID on every path.
    Bugs 'Reopen' 3
    foreach ($b in 'Bug: bug-0001', 'Bug: BUG-1', 'Bug: BUG-00001', 'Bug: bug-1', 'Fix bug-0001', 'Fix BUG-1', 'Fix BUG-00001', 'Fix bug-01') {
        $r = DispatchR $b
        Check "round-cap: '$b' is the past-cap BUG-0001" ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 3/2') $true
    }
    Check 'round-cap: another number is another bug' (Dispatch 'Fix BUG-2') 0
    Check 'round-cap: debug-1 names no bug' (Dispatch 'Fix debug-1') 0
    $r = ShellEdit 'python -I .claude/skills/bugs/scripts/bugs.py show bug-1'
    Check 'round-cap: a bugs.py command with a short lowercase id warns under the canonical one' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 3/2') $true
    $r = DispatchR 'Fix BUG-0001'
    Check 'run.ps1: a long hook message stays on one line' ($r.Out -match 'past the round cap.*for target or session work') $true
    Bugs 'Reopen' 3
    Check 'round-cap: a QA brief listing a past-cap bug but charging the feature passes' (Dispatch "Feature: .workflow/features/demo.md`nOpen bugs: BUG-0001") 0
    # Decoding: Out is UTF-8 whatever the console code page is. \u escapes keep this file and the stdin pipe ASCII.
    ClearBugs
    BugCli @('add') '{"title":"Gr\u00f6\u00dfe wrong","description":"d","priority":"Low","repro":"not yet","expected":"e","actual":"a","evidence":"n"}' | Out-Null
    $o = Invoke-Bugs $proj @('show', 'BUG-0001', '--json')
    Check 'bugs: Invoke-Bugs decodes non-ASCII stdout as UTF-8' ($o.State -eq 'Ok' -and $o.Out.Contains("Gr$([char]0xF6)$([char]0xDF)e wrong")) $true
    $o = Invoke-Bugs $proj @('show', 'not-an-id')
    Check 'bugs: Invoke-Bugs reports a CLI failure with its stderr' ($o.State -eq 'Failed' -and $o.Code -eq 1 -and $o.Err -match '^bugs: ') $true
    Check 'bugs: Invoke-Bugs reports a missing script as a failure' ((Invoke-Bugs (Join-Path $tmp 'NoSuchProject') @('stats')).State) 'Failed'
    $o = Invoke-Bugs $proj @('stats') 1
    Check 'bugs: Invoke-Bugs kills a call past its timeout and reports it' ($o.State -eq 'Failed' -and $o.Err -match 'timed out') $true
    # The stdin form bugs/SKILL.md names, in a real child shell of this edition: byte-exact, and the Vietnamese refusal still fires.
    $stdinChild = Join-Path $tmp 'stdin-child.ps1'
    Set-Content $stdinChild @'
param([string]$Mode, [string]$Hex, [string]$Cli, [string]$Root, [string]$Py, [string]$PyArg)
if ($Mode -eq 'form') { $OutputEncoding = [Text.UTF8Encoding]::new($false) }
$title = 'Cost ' + [char][Convert]::ToInt32($Hex, 16) + ' ok'
$j = '{"title":"' + $title + '","description":"d","priority":"Low","repro":"not yet","expected":"e","actual":"a","evidence":"n"}'
$rest = @('-I', $Cli, '--root', $Root, 'add')
if ($PyArg) { $rest = @($PyArg) + $rest }
$j | & $Py @rest
exit $LASTEXITCODE
'@
    function StdinChild([string]$Mode, [string]$Hex) {
        ClearBugs
        $cli = Join-Path $bugRoot '.claude/skills/bugs/scripts/bugs.py'
        # An empty -PyArg would lose its value on the 5.1 command line: only a real second word is passed.
        $childArgs = @('-Mode', $Mode, '-Hex', $Hex, '-Cli', $cli, '-Root', $bugRoot, '-Py', $bugPy[0])
        if ($bugPy.Count -gt 1) { $childArgs += @('-PyArg', $bugPy[1]) }
        $o = & $shell -NoProfile -NonInteractive -File $stdinChild @childArgs 2>&1
        $code = $LASTEXITCODE
        $path = Join-Path $bugRoot '.workflow/bugs.jsonl'
        $text = if (Test-Path $path) { [IO.File]::ReadAllText($path) } else { '' }
        @{ Code = $code; Out = (Join-Output $o); Journal = $text }
    }
    $o = StdinChild 'form' '2014'
    Check 'bugs stdin: the named form reaches the journal byte-exact' ($o.Code -eq 0 -and $o.Journal.Contains("Cost $([char]0x2014) ok")) $true
    $o = StdinChild 'form' '1EC7'
    Check 'bugs stdin: the named form still meets the Vietnamese refusal' ($o.Code -eq 1 -and $o.Out -match 'Vietnamese diacritics' -and -not $o.Journal) $true
    $o = StdinChild 'default' '2014'
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        Check 'bugs stdin: why the rule exists: the 5.1 default pipe writes ? and exits 0' ($o.Code -eq 0 -and $o.Journal.Contains('Cost ? ok')) $true
    } else {
        Check 'bugs stdin: the default pipe of pwsh 7 is already byte-exact' ($o.Code -eq 0 -and $o.Journal.Contains("Cost $([char]0x2014) ok")) $true
    }
    ClearBugs
    # Fail closed. An empty PATH and no cached interpreter stand for a machine without Python.
    $noPyDir = Join-Path $tmp 'empty-path'
    New-Item -ItemType Directory -Force $noPyDir | Out-Null
    $pyCache = Join-Path $proj '.memory/.state/python.txt'
    $savedPath = $env:PATH
    function NoPython([scriptblock]$Body) {
        Remove-Item $pyCache -ErrorAction SilentlyContinue
        $env:PATH = $noPyDir
        try { & $Body } finally { $env:PATH = $savedPath }
    }
    Bugs 'Reopen' 1
    $r = NoPython { DispatchR 'Fix BUG-0001' }
    Check 'round-cap: no Python on a bug dispatch blocks, naming the fix' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001' -and $r.Out -match 'Python 3\.10') $true
    $r = NoPython { DispatchR 'Bug: BUG-0001' }
    Check 'round-cap: no Python on a Bug marker blocks' $r.Code 2
    Check 'round-cap: no Python leaves a brief naming no bug alone' (NoPython { Dispatch 'Explain the HUD' }) 0
    $r = NoPython { ShellEdit $bugCall }
    Check 'round-cap: no Python on a bugs.py command gives a message only' ($r.Code -eq 2 -and $r.Out -match 'could not be read' -and $r.Out -notmatch 'Stop rule') $true
    ClearBugs
    Check 'round-cap: no journal passes without Python' (NoPython { Dispatch 'Fix BUG-0001' }) 0
    Check 'round-cap: a shell command with no journal stays silent without Python' (NoPython { (ShellEdit $bugCall).Code }) 0
    # Every other counter reads the ledger, which needs Python: the cost the main GD accepted.
    $r = NoPython { DispatchOut $brief }
    Check 'round-cap: no Python on a feature dispatch blocks, naming the fix' ($r.Code -eq 2 -and $r.Out -match 'feature demo' -and $r.Out -match 'Python 3\.10') $true
    $r = NoPython { Invoke-Hook 'round-cap.ps1' @{ session_id = 'np'; tool_name = 'Agent'; tool_input = @{ subagent_type = 'code-reviewer'; prompt = 'Review the diff' } } @('-Mode', 'dispatch') }
    Check 'round-cap: no Python on a gate naming no state blocks: its session cap needs the ledger' ($r.Code -eq 2 -and $r.Out -match 'Python 3\.10') $true
    Check 'round-cap: no Python still lets an adviser pass' (NoPython { DispatchAs 'game-designer' $brief }) 0
    $r = NoPython { Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Edit'; tool_input = @{ file_path = $feat } } @('-Mode', 'edit') }
    Check 'round-cap: no Python on a feature file edit gives a message only' ($r.Code -eq 2 -and $r.Out -match 'could not be read' -and $r.Out -notmatch 'Stop rule') $true
    RecCli @('feature', 'add') '{"slug":"reg-np"}' | Out-Null
    $r = NoPython { DispatchOut 'Feature: .workflow/features/reg-np.md' }
    Check 'round-cap: no Python on a registered feature blocks' ($r.Code -eq 2 -and $r.Out -match 'Python 3\.10') $true
    ClearRegistry
    # A merge of two branches that each filed a bug: two real create lines holding one id.
    BugCli @('add') $bugFields | Out-Null
    $oneLine = Get-Content (Join-Path $proj '.workflow/bugs.jsonl') -Raw
    ClearBugs
    BugCli @('add') $bugFields | Out-Null
    [IO.File]::AppendAllText((Join-Path $proj '.workflow/bugs.jsonl'), $oneLine)
    $r = DispatchR 'Fix BUG-0001'
    Check 'round-cap: a duplicate id blocks, naming doctor --fix' ($r.Code -eq 2 -and $r.Out -match 'doctor --fix') $true
    $r = DispatchR 'Bug: bug-1'
    Check 'round-cap: ... on any spelling of it' ($r.Code -eq 2 -and $r.Out -match 'doctor --fix') $true
    $r = ShellEdit $bugCall
    Check 'round-cap: a CLI failure on a bugs.py command gives its message' ($r.Code -eq 2 -and $r.Out -match 'could not be read' -and $r.Out -match 'duplicate id') $true
    ClearBugs
    # A shell command that calls neither CLI: nothing runs, not even a ledger read.
    $ledgerProbe = Join-Path $proj '.workflow/rounds.json'
    Set-Content $ledgerProbe '{ broken' -Encoding UTF8
    $r = NoPython { ShellEdit 'git log --grep BUG-0001' }
    Check 'round-cap: another shell command is silent' ($r.Code -eq 0 -and -not $r.Out.Trim()) $true
    Check 'round-cap: ... and leaves the ledger alone' ((Test-Path $ledgerProbe) -and -not @(Get-ChildItem (Split-Path $ledgerProbe) -Filter '*.corrupt-*').Count) $true
    $r = NoPython { ShellEdit 'python -I bugs.py list --open' 'Bash' }
    Check 'round-cap: a bugs.py command naming no id is silent' ($r.Code -eq 0 -and -not $r.Out.Trim()) $true
    Remove-Item $ledgerProbe
    Feature 'review 1/3, QA 0/2, rework 1/6'
    Check 'round-cap: edits outside .workflow are ignored' (EditState "$proj/Assets/A.cs") 0

    # round-cap count: the ledger .workflow/ledger.db (records.py ledger) counts failed gates the state files missed
    $ledger = Join-Path $proj '.workflow/ledger.db'
    function ClearLedger { Get-ChildItem (Join-Path $proj '.workflow') -File | Where-Object { $_.Name -like 'ledger.*' -or $_.Name -like 'rounds.*' } | Remove-Item -Force }
    ClearLedger
    function SubStop([string]$Agent, [string]$Brief, [string]$Return, [string]$Id, [switch]$Handback, [switch]$Full) {
        $t = Join-Path $tmp "agent-$Id.jsonl"
        $first = @{ type = 'user'; message = @{ role = 'user'; content = $Brief } } | ConvertTo-Json -Depth 5 -Compress
        $lines = @($first)
        $last = ''
        if ($Handback) { $lines += (@{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; name = 'SubagentHandback'; input = @{ message = $Return } }) } } | ConvertTo-Json -Depth 6 -Compress) }
        else { $last = $Return }
        Set-Content $t $lines -Encoding UTF8
        $res = Invoke-Hook 'round-cap.ps1' @{ session_id = 'sess-1'; agent_type = $Agent; agent_id = $Id; agent_transcript_path = $t; last_assistant_message = $last } @('-Mode', 'count')
        if ($Full) { $res } else { $res.Code }
    }
    # advisory-capture: real adv.py, real git ignore rule. Fails open for the subagent, never blocks.
    $advRoot = Join-Path $tmp 'advproj'
    New-Item -ItemType Directory -Force (Join-Path $advRoot '.claude/skills/mem/scripts') | Out-Null
    New-Item -ItemType Directory -Force (Join-Path $advRoot '.claude/hooks') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/mem/scripts/adv.py') (Join-Path $advRoot '.claude/skills/mem/scripts')
    Copy-Item (Join-Path $hooks 'secret-patterns.txt') (Join-Path $advRoot '.claude/hooks')
    git init -q $advRoot 2>&1 | Out-Null
    Set-Content (Join-Path $advRoot '.gitignore') '.memory/advisory/'
    function AdvStop([string]$Agent, [string]$Brief, [string]$Return, [string]$Id) {
        $t = Join-Path $tmp "advagent-$Id.jsonl"
        Set-Content $t (@{ type = 'user'; message = @{ role = 'user'; content = $Brief } } | ConvertTo-Json -Depth 5 -Compress) -Encoding UTF8
        $savedProjectDir = $env:CLAUDE_PROJECT_DIR  # this section's round-cap tests point it at $proj, and it wins over cwd
        $env:CLAUDE_PROJECT_DIR = $advRoot
        try { (Invoke-Hook 'advisory-capture.ps1' @{ session_id = 'sess-adv'; agent_type = $Agent; agent_id = $Id; agent_transcript_path = $t; last_assistant_message = $Return }).Code }
        finally { $env:CLAUDE_PROJECT_DIR = $savedProjectDir }
    }
    function AdvCli([string[]]$CliArgs) {
        $py = @(Resolve-Python $advRoot); $rest = @($py | Select-Object -Skip 1)
        Join-Output (& $py[0] @rest -I (Join-Path $advRoot '.claude/skills/mem/scripts/adv.py') --root $advRoot @CliArgs 2>&1)
    }
    $advReturn = "Status: Done`nAdvisory-Return: v1`n`n### F1 [High] Interstitial breaks the first session`nEvidence: D1 31% [measured: r.csv, 2026-10, 1.4]"
    Check 'advisory-capture: an adviser return never blocks' (AdvStop 'product-owner' "Workflow: /product-review`nAdvisory-Thread: m2" $advReturn 'adv1') 0
    Check 'advisory-capture: the return is stored with its thread' ((AdvCli @('list', '--thread', 'm2')) -match 'adv:1\.1 .*product-owner m2 \[High\]') $true
    Check 'advisory-capture: the return is searchable' ((AdvCli @('q', 'interstitial')) -match 'adv:1\.1') $true
    Check 'advisory-capture: critic with a thread marker is stored' ((AdvStop 'critic' 'Advisory-Thread: m3' "Advisory-Return: v1`nAttack holds." 'adv2'), ((AdvCli @('list', '--thread', 'm3')) -match 'critic m3') -join ' ') '0 True'
    Check 'advisory-capture: another agent is not stored' ((AdvStop 'ui-engineer' 'Fix the HUD' 'Done' 'adv3'), ((AdvCli @('q', 'HUD')) -eq '') -join ' ') '0 True'
    Set-Content (Join-Path $advRoot '.gitignore') ''
    Check 'advisory-capture: not ignored still never blocks' (AdvStop 'game-designer' 'Advisory-Thread: m4' $advReturn 'adv4') 0
    Set-Content (Join-Path $advRoot '.gitignore') '.memory/advisory/'
    Check 'advisory-capture: ... and stores nothing' ((AdvCli @('list', '--thread', 'm4')) -eq '') $true
    # A continued agent: round 1 handed back, round 2 answered in plain text. Round 1's report must not join round 2's.
    $t2 = Join-Path $tmp 'advagent-cont.jsonl'
    $old = "Advisory-Return: v1`n### F1 [High] OLDROUND finding"
    Set-Content $t2 @(
        (@{ type = 'user'; message = @{ role = 'user'; content = 'Advisory-Thread: m5' } } | ConvertTo-Json -Depth 5 -Compress),
        (@{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; name = 'SubagentHandback'; input = @{ message = $old } }) } } | ConvertTo-Json -Depth 6 -Compress),
        (@{ type = 'user'; message = @{ role = 'user'; content = @(@{ type = 'text'; text = 'Follow-up question' }) } } | ConvertTo-Json -Depth 6 -Compress)
    ) -Encoding UTF8
    $savedProjectDir = $env:CLAUDE_PROJECT_DIR; $env:CLAUDE_PROJECT_DIR = $advRoot
    try { Invoke-Hook 'advisory-capture.ps1' @{ session_id = 'sess-adv'; agent_type = 'game-designer'; agent_id = 'cont'; agent_transcript_path = $t2; last_assistant_message = "Advisory-Return: v1`n### F1 [Low] NEWROUND finding" } | Out-Null }
    finally { $env:CLAUDE_PROJECT_DIR = $savedProjectDir }
    $m5 = AdvCli @('list', '--thread', 'm5')
    Check 'advisory-capture: a continued round stores only its own report' (($m5 -match 'NEWROUND') -and ($m5 -notmatch 'OLDROUND')) $true

    # log-triage-scan: the secret-shape backstop on a log-triage return (spec model-tiers C5, cases H1-H12).
    # A blocked case's output holds neither the planted value nor its first 6 characters. The Bearer value is checked on
    # its credential part: its first 6 characters are the scheme word, which the pattern name "Bearer token" carries.
    $fakeBearer = 'Bear' + 'er ' + ('x' * 24)
    $bearerPart = 'x' * 24
    $triageN = 0
    # -BlankLast: last_assistant_message is '' and the return sits only in the transcript's last assistant text.
    # -Narration: an assistant text line after the prompt, before the handback or return line.
    function TriageStop([string]$Return, [string]$Agent = 'log-triage', [switch]$Guard, [switch]$Handback, [switch]$NoLast, [switch]$BlankLast, [switch]$NoTranscript, [string]$HookDir = $hooks, [switch]$Production, [string]$Narration = '') {
        $script:triageN++
        $t = Join-Path $tmp "triage-$script:triageN.jsonl"
        $lines = @(@{ type = 'user'; message = @{ role = 'user'; content = 'Digest C:/logs/Editor.log' } } | ConvertTo-Json -Depth 5 -Compress)
        if ($Narration) { $lines += (@{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'text'; text = $Narration }) } } | ConvertTo-Json -Depth 6 -Compress) }
        if ($Handback) { $lines += (@{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; name = 'SubagentHandback'; input = @{ message = $Return } }) } } | ConvertTo-Json -Depth 6 -Compress) }
        elseif ($NoLast -or $BlankLast) { $lines += (@{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'text'; text = $Return }) } } | ConvertTo-Json -Depth 6 -Compress) }
        if (-not $NoTranscript) { Set-Content $t $lines -Encoding UTF8 }
        $payload = @{ session_id = 'sess-triage'; agent_type = $Agent; agent_id = "lt$script:triageN"; agent_transcript_path = $t; stop_hook_active = [bool]$Guard }
        if (-not $NoLast) { $payload.last_assistant_message = $(if ($Handback -or $BlankLast) { '' } else { $Return }) }
        if ($Production) { return Invoke-HookUtf8 'log-triage-scan.ps1' $payload @('-Mode', 'stop') -Production }
        $out = ($payload | ConvertTo-Json -Depth 5 -Compress) | & $shell -NoProfile -NonInteractive -File (Join-Path $HookDir 'log-triage-scan.ps1') -Mode stop 2>&1
        return @{ Code = $LASTEXITCODE; Out = (Join-Output $out) }
    }
    function NoLeak($Result, [string]$Value) { (-not $Result.Out.Contains($Value)) -and (-not $Result.Out.Contains($Value.Substring(0, 6))) }
    $leaky = "Status: Done`nSummary: first blocking error at line 12`nExcerpt:`n  12: aws $fakeKey"
    $formFailed = "Status: Blocked`nSummary: digest withheld - redaction failed"
    $formUnavailable = "Status: Blocked`nSummary: digest withheld - secret scan unavailable"
    $r = TriageStop $leaky
    Check 'log-triage-scan H1: a key shape in the return blocks, naming the pattern' ($r.Code -eq 2 -and $r.Out -match 'AWS access key' -and $r.Out -match 'Mask each match') $true
    Check 'log-triage-scan H1: ... and holds neither the value nor its first 6 characters' (NoLeak $r $fakeKey) $true
    $r = TriageStop $leaky -Handback
    Check 'log-triage-scan H2: a key shape in the SubagentHandback report blocks' ($r.Code -eq 2 -and (NoLeak $r $fakeKey)) $true
    $r = TriageStop $leaky -Guard
    Check 'log-triage-scan H3: still secret-shaped with the guard set: the redaction-failed form' ($r.Code -eq 2 -and $r.Out.Contains('digest withheld - redaction failed')) $true
    Check 'log-triage-scan H3: ... and holds neither the value nor its first 6 characters' (NoLeak $r $fakeKey) $true
    Check 'log-triage-scan H4: the redaction-failed form passes with the guard set' (TriageStop $formFailed -Guard).Code 0
    Check 'log-triage-scan H4: the scan-unavailable form passes with the guard set' (TriageStop $formUnavailable -Guard).Code 0
    $r = TriageStop "$formFailed`n$fakeKey" -Guard
    Check 'log-triage-scan H4: a withheld form with another line is scanned' ($r.Code -eq 2 -and (NoLeak $r $fakeKey)) $true
    $masked = "Status: Done`nSummary: first blocking error at line 12`nExcerpt:`n  12: aws <redacted:AWS access key>`n  13: Authorization: Bearer <redacted:Bearer token>`n  14: password=<redacted:credential assignment>`nRedactions: 3 - 3 secret"
    Check 'log-triage-scan H5: a masked digest passes' (TriageStop $masked).Code 0
    Check 'log-triage-scan H5: ... and passes with the guard set' (TriageStop $masked -Guard).Code 0
    Check 'log-triage-scan H6: another agent is not scanned' (TriageStop $leaky -Agent 'ci-cd-engineer').Code 0
    Check 'log-triage-scan H6: the agent name is case-sensitive' (TriageStop $leaky -Agent 'Log-Triage').Code 0
    # H7: a copy of the hook beside common.ps1, first with no patterns file, then with a comment-only one.
    $ltk = Join-Path $tmp 'triagecopy'
    New-Item -ItemType Directory -Force $ltk | Out-Null
    Copy-Item (Join-Path $hooks 'common.ps1'), (Join-Path $hooks 'log-triage-scan.ps1') $ltk
    foreach ($case in 'missing', 'comment-only') {
        if ($case -eq 'comment-only') { Set-Content (Join-Path $ltk 'secret-patterns.txt') '# only a comment' }
        $r = TriageStop $masked -HookDir $ltk
        Check "log-triage-scan H7: patterns file $case withholds a clean return" ($r.Code -eq 2 -and $r.Out.Contains('secret scan unavailable')) $true
        Check "log-triage-scan H7b: patterns file $case passes a withheld form" (TriageStop $formUnavailable -Guard -HookDir $ltk).Code 0
        Check "log-triage-scan H7c: patterns file $case passes a withheld form handed back after assistant text" (TriageStop $formUnavailable -Handback -Narration 'Writing the digest report now.' -Guard -HookDir $ltk).Code 0
    }
    $r = 'not json' | & $shell -NoProfile -NonInteractive -File (Join-Path $hooks 'log-triage-scan.ps1') -Mode stop 2>&1
    Check 'log-triage-scan H8: unreadable hook input blocks' ($LASTEXITCODE -eq 2 -and (Join-Output $r) -match 'no readable hook input') $true
    $r = TriageStop '' -NoLast -NoTranscript
    Check 'log-triage-scan H9: no last_assistant_message and no transcript withholds the return' ($r.Code -eq 2 -and $r.Out.Contains('secret scan unavailable')) $true
    $r = TriageStop "Status: Done`nExcerpt:`n  13: Authorization: $fakeBearer" -NoLast
    Check 'log-triage-scan H10: no last_assistant_message: the transcript''s last assistant text is scanned' ($r.Code -eq 2 -and $r.Out -match 'Bearer token' -and (NoLeak $r $bearerPart)) $true
    Check 'log-triage-scan H10: ... and a clean one passes' (TriageStop $masked -NoLast).Code 0
    $r = TriageStop "Status: Done`nExcerpt:`n  13: Authorization: $fakeBearer" -BlankLast
    Check 'log-triage-scan H10b: a blank last_assistant_message: the transcript''s last assistant text is scanned' ($r.Code -eq 2 -and $r.Out -match 'Bearer token' -and (NoLeak $r $bearerPart)) $true
    $r = TriageStop '' -BlankLast -NoTranscript
    Check 'log-triage-scan H9b: a blank last_assistant_message and no transcript withholds the return' ($r.Code -eq 2 -and $r.Out.Contains('secret scan unavailable')) $true
    $r = TriageStop $leaky -Production
    Check 'log-triage-scan H11: the production launch blocks a key shape' ($r.Code -eq 2 -and (NoLeak $r $fakeKey)) $true
    # An unexpected error: a transcript path that is a folder fails its read.
    $dirT = Join-Path $tmp 'triage-dir.jsonl'
    New-Item -ItemType Directory -Force $dirT | Out-Null
    $out = (@{ agent_type = 'log-triage'; agent_transcript_path = $dirT; last_assistant_message = $masked } | ConvertTo-Json -Compress) | & $shell -NoProfile -NonInteractive -File (Join-Path $hooks 'log-triage-scan.ps1') -Mode stop 2>&1
    $r = @{ Code = $LASTEXITCODE; Out = (Join-Output $out) }
    Check 'log-triage-scan: an unexpected error withholds the return, naming the error type only' ($r.Code -eq 2 -and $r.Out -match 'scan failed \(\w+\)' -and $r.Out.Contains('secret scan unavailable') -and -not $r.Out.Contains('triage-dir')) $true
    $settingsJson = Get-Content (Join-Path $hooks '../settings.json') -Raw | ConvertFrom-Json
    $ltHooks = @($settingsJson.hooks.SubagentStop | ForEach-Object { $_.hooks } | Where-Object { [string]$_.command -match 'log-triage-scan\.ps1' })
    Check 'log-triage-scan H12: SubagentStop registers it once with -Mode stop, PowerShell, timeout 30' ($ltHooks.Count -eq 1 -and ([string]$ltHooks[0].command).Contains('-Mode stop') -and $ltHooks[0].shell -eq 'powershell' -and $ltHooks[0].timeout -eq 30) $true

    # log-triage-scan -Mode handback: PreToolUse on SubagentHandback (spec model-tiers change 1 C5, cases P1-P13).
    # -NoAgent: no agent_type key. -NoToolInput: no tool_input key. -ModeArgs: the script arguments, -Mode handback by default.
    function TriageHandback([hashtable]$ToolInput, [string]$Agent = 'log-triage', [switch]$NoAgent, [switch]$NoToolInput, [string]$HookDir = $hooks, [string[]]$ModeArgs = @('-Mode', 'handback'), [switch]$Production) {
        $payload = @{ session_id = 'sess-triage'; hook_event_name = 'PreToolUse'; tool_name = 'SubagentHandback' }
        if (-not $NoAgent) { $payload.agent_type = $Agent }
        if (-not $NoToolInput) { $payload.tool_input = $ToolInput }
        if ($Production) { return Invoke-HookUtf8 'log-triage-scan.ps1' $payload $ModeArgs -Production }
        $out = ($payload | ConvertTo-Json -Depth 10 -Compress) | & $shell -NoProfile -NonInteractive -File (Join-Path $HookDir 'log-triage-scan.ps1') @ModeArgs 2>&1
        return @{ Code = $LASTEXITCODE; Out = (Join-Output $out) }
    }
    $r = TriageHandback @{ message = $leaky }
    Check 'log-triage-scan P1: a key shape in the handback message is refused, naming the pattern and both exits' ($r.Code -eq 2 -and $r.Out -match 'AWS access key' -and $r.Out.Contains('Mask each match') -and $r.Out.Contains('SubagentHandback again') -and $r.Out.Contains('digest withheld - redaction failed')) $true
    Check 'log-triage-scan P1: ... and holds neither the value nor its first 6 characters' (NoLeak $r $fakeKey) $true
    $r = TriageHandback @{ report = $leaky }
    Check 'log-triage-scan P2: a key shape in another field name is refused' ($r.Code -eq 2 -and (NoLeak $r $fakeKey)) $true
    $r = TriageHandback @{ message = $masked; note = "Authorization: $fakeBearer" }
    Check 'log-triage-scan P3: a Bearer token in a second string field is refused' ($r.Code -eq 2 -and $r.Out -match 'Bearer token' -and (NoLeak $r $bearerPart)) $true
    Check 'log-triage-scan P4: the redaction-failed form passes' (TriageHandback @{ message = $formFailed }).Code 0
    Check 'log-triage-scan P4: the scan-unavailable form passes' (TriageHandback @{ message = $formUnavailable }).Code 0
    $r = TriageHandback @{ message = "$formFailed`n$fakeKey" }
    Check 'log-triage-scan P4b: a withheld form with a key line is refused' ($r.Code -eq 2 -and (NoLeak $r $fakeKey)) $true
    Check 'log-triage-scan P5: a masked digest passes' (TriageHandback @{ message = $masked }).Code 0
    Check 'log-triage-scan P6: another agent is not scanned' (TriageHandback @{ message = $leaky } -Agent 'ci-cd-engineer').Code 0
    Check 'log-triage-scan P6: the agent name is case-sensitive' (TriageHandback @{ message = $leaky } -Agent 'Log-Triage').Code 0
    $r = TriageHandback @{ message = $leaky } -NoAgent
    Check 'log-triage-scan P6b: no agent_type is scanned: a key shape is refused' ($r.Code -eq 2 -and (NoLeak $r $fakeKey)) $true
    Check 'log-triage-scan P6b: no agent_type: a masked digest passes' (TriageHandback @{ message = $masked } -NoAgent).Code 0
    $r = TriageHandback @{ message = $leaky } -Agent ''
    Check 'log-triage-scan P6b: an empty agent_type is scanned' ($r.Code -eq 2 -and (NoLeak $r $fakeKey)) $true
    $r = TriageHandback @{ message = 'Status: Done'; detail = @{ lines = @(@{ text = "12: aws $fakeKey" }) } }
    Check 'log-triage-scan handback: a key shape in a nested string leaf is refused' ($r.Code -eq 2 -and $r.Out -match 'AWS access key' -and (NoLeak $r $fakeKey)) $true
    $r = TriageHandback @{ message = 'Status: Done'; a = @{ b = @{ c = @{ d = @{ e = 'deep' } } } } }
    Check 'log-triage-scan handback: tool_input nested past depth 5 is withheld' ($r.Code -eq 2 -and $r.Out.Contains('scan failed (InvalidOperationException)') -and $r.Out.Contains('secret scan unavailable')) $true
    # P7: a copy of the hook beside common.ps1, first with no patterns file, then with a comment-only one.
    $lthb = Join-Path $tmp 'triagecopy-hb'
    New-Item -ItemType Directory -Force $lthb | Out-Null
    Copy-Item (Join-Path $hooks 'common.ps1'), (Join-Path $hooks 'log-triage-scan.ps1') $lthb
    foreach ($case in 'missing', 'comment-only') {
        if ($case -eq 'comment-only') { Set-Content (Join-Path $lthb 'secret-patterns.txt') '# only a comment' }
        $r = TriageHandback @{ message = $masked } -HookDir $lthb
        Check "log-triage-scan P7: patterns file $case withholds a clean handback" ($r.Code -eq 2 -and $r.Out.Contains('secret scan unavailable') -and $r.Out.Contains('Call SubagentHandback with only these two lines')) $true
        Check "log-triage-scan P7b: patterns file $case passes the redaction-failed form" (TriageHandback @{ message = $formFailed } -HookDir $lthb).Code 0
        Check "log-triage-scan P7b: patterns file $case passes the scan-unavailable form" (TriageHandback @{ message = $formUnavailable } -HookDir $lthb).Code 0
    }
    $r = 'not json' | & $shell -NoProfile -NonInteractive -File (Join-Path $hooks 'log-triage-scan.ps1') -Mode handback 2>&1
    Check 'log-triage-scan P8: unreadable hook input refuses the handback' ($LASTEXITCODE -eq 2 -and (Join-Output $r) -match 'no readable hook input') $true
    $r = TriageHandback @{} -NoToolInput
    Check 'log-triage-scan P9: no tool_input withholds the handback' ($r.Code -eq 2 -and $r.Out.Contains('secret scan unavailable')) $true
    $r = TriageHandback @{ message = '   '; note = '' }
    Check 'log-triage-scan P9: only blank strings withhold the handback' ($r.Code -eq 2 -and $r.Out.Contains('secret scan unavailable')) $true
    # P10: a pattern that backtracks past the 1 s timeout; the trap names the exception type only.
    $ltslow = Join-Path $tmp 'triagecopy-slow'
    New-Item -ItemType Directory -Force $ltslow | Out-Null
    Copy-Item (Join-Path $hooks 'common.ps1'), (Join-Path $hooks 'log-triage-scan.ps1') $ltslow
    Set-Content (Join-Path $ltslow 'secret-patterns.txt') ("slow`t" + '(a+)+$')
    $r = TriageHandback @{ message = ('a' * 40) + '!' } -HookDir $ltslow
    Check 'log-triage-scan P10: a regex timeout withholds the handback, naming the type only' ($r.Code -eq 2 -and $r.Out.Contains('scan failed (RegexMatchTimeoutException)') -and $r.Out.Contains('secret scan unavailable') -and -not $r.Out.Contains('aaaaaa')) $true
    $r = TriageHandback @{ message = $leaky } -Production
    Check 'log-triage-scan P11: the production launch refuses a key shape' ($r.Code -eq 2 -and $r.Out -match 'AWS access key' -and (NoLeak $r $fakeKey)) $true
    $r = TriageHandback @{ message = $masked } -ModeArgs @()
    Check 'log-triage-scan P12: no -Mode blocks, nothing scanned' ($r.Code -eq 2 -and $r.Out.Contains('unknown -Mode')) $true
    $r = TriageHandback @{ message = $masked } -ModeArgs @('-Mode', 'bogus')
    Check 'log-triage-scan P12: an unknown -Mode blocks, nothing scanned' ($r.Code -eq 2 -and $r.Out.Contains('unknown -Mode')) $true
    $ltPre = @(foreach ($g in @($settingsJson.hooks.PreToolUse)) { foreach ($h in @($g.hooks)) { if ([string]$h.command -match 'log-triage-scan\.ps1') { [pscustomobject]@{ Matcher = [string]$g.matcher; Hook = $h } } } })
    Check 'log-triage-scan P13: PreToolUse registers it once on SubagentHandback with -Mode handback, PowerShell, timeout 30, onFailure block' ($ltPre.Count -eq 1 -and $ltPre[0].Matcher -ceq 'SubagentHandback' -and ([string]$ltPre[0].Hook.command).Contains('-Mode handback') -and $ltPre[0].Hook.shell -eq 'powershell' -and $ltPre[0].Hook.timeout -eq 30 -and $ltPre[0].Hook.onFailure -eq 'block') $true
    # Where-Object: @($null).Count is 1, which read a missing counter as one event.
    # The hook's own view: records.py ledger get --json (the DB, parked files and an un-migrated rounds.json).
    function LedgerView {
        $o = Invoke-Records $proj @('ledger', 'get', '--json')
        if ($o.State -ne 'Ok') { Write-Host "FAIL  fixture: records.py ledger get: $($o.Err)"; $script:failures++; return $null }
        return ($o.Out | ConvertFrom-Json)
    }
    function Count([string]$Key, [string]$Counter) { $o = LedgerView; @($o.$Key.$Counter | Where-Object { $_ }).Count }
    function LedgerIds([string]$Key, [string]$Counter) { $o = LedgerView; @($o.$Key.$Counter | Where-Object { $_ }) }
    # The DB alone, read with sqlite3: while a moved-aside file is left, ledger get refuses by design.
    function DbCount([string]$Key, [string]$Counter) {
        $rest = @($recPy | Select-Object -Skip 1)
        [int][string](& $recPy[0] @rest -I -c 'import sqlite3,sys; db=sqlite3.connect(sys.argv[1]); print(db.execute(''SELECT COUNT(*) FROM round_event WHERE key=? AND counter=?'', sys.argv[2:4]).fetchone()[0])' $ledger $Key $Counter 2>&1)
    }
    Feature 'review 0/3, QA 0/2, rework 0/6'
    $fm = 'Feature: .workflow/features/demo.md'
    $rb = "Round: 1`n$fm`nReview the HUD diff (skill shared-core-boundary-audit)."
    SubStop 'code-reviewer' $rb "Status: Done`nVerdict: Request changes" 'a1' | Out-Null
    SubStop 'security-reviewer' $rb "Status: Done`nVerdict: Blocked" 'a2' | Out-Null
    Check 'count: two gates blocking one round count once' (Count 'feature:demo' 'review') 1
    Check 'count: a blocked review round adds one rework' (Count 'feature:demo' 'rework') 1
    SubStop 'qa-lead' "Sign-off.`n$fm" "Verdict: Not signed off" 'a3' -Handback | Out-Null
    Check 'count: a handback report is read' (Count 'feature:demo' 'qa') 1
    SubStop 'code-reviewer' $rb "Verdict: Approve" 'a4' | Out-Null
    Check 'count: an approval adds nothing' (Count 'feature:demo' 'review') 1
    SubStop 'code-reviewer' "Mode: audit`n$fm`nAudit Assets/." "Verdict: Request changes" 'a5' | Out-Null
    Check 'count: an audit is not a review round' (Count 'feature:demo' 'review') 1
    SubStop 'code-reviewer' "Mode: test-code`n$fm`nReview the new tests." "Verdict: Request changes" 'a5b' | Out-Null
    Check 'count: a test-code review is not a review round' (Count 'feature:demo' 'review') 1
    SubStop 'code-reviewer' "Round: 2`nMode: workflow`nTree: 4444444444444444`n$fm" "Verdict: Request changes" 'a5c' | Out-Null
    Check 'count: a workflow gate is left to the main session' (Count 'feature:demo' 'review') 1
    SubStop 'code-reviewer' "- **Mode:** audit`n$fm" "Verdict: Request changes" 'a5d' | Out-Null
    Check 'count: a bulleted Mode marker is read' (Count 'feature:demo' 'review') 1
    SubStop 'security-reviewer' $rb "Status: Blocked`nmissing diff" 'a6' | Out-Null
    Check 'count: Status Blocked is not a verdict' (Count 'feature:demo' 'review') 1
    SubStop 'code-reviewer' "Round: 2`n$fm" "Verdict: Needs-decision`nFile: A.cs:3 Severity: High Issue: x" 'a7' | Out-Null
    Check 'count: Needs-decision with a High finding is a failed round' (Count 'feature:demo' 'review') 2
    SubStop 'code-reviewer' "Round: 3`n$fm" "Verdict: Needs-decision`nFile: A.cs:3 Severity: Low Issue: x" 'a8' | Out-Null
    Check 'count: Needs-decision with only Low findings is not' (Count 'feature:demo' 'review') 2
    foreach ($n in 3..4) { SubStop 'code-reviewer' "Round: $n`n$fm`nPrevious: round 1 findings." 'Verdict: Request changes' "r$n" | Out-Null }
    Check 'count: the ledger blocks although the file says 0' (Dispatch $brief) 2
    Feature 'review 1/3, QA 0/2, rework 1/6'
    ClearLedger
    SubStop 'code-reviewer' "Round: 1`n$fm" 'Verdict: Request changes' 'u1' | Out-Null
    SubStop 'code-reviewer' "Round: 2`n$fm" 'Verdict: Request changes' 'u2' | Out-Null
    SubStop 'code-reviewer' "Round: 3`n$fm" 'Verdict: Request changes' 'u3' | Out-Null
    Check 'count: used = file + hook (1 + 3 > 3) blocks' (Dispatch "$fm`nNext attempt") 2
    Feature 'review 0/3, QA 0/2, rework 0/6'
    ClearLedger
    Bugs 'Reopen' 0
    foreach ($n in 1..3) { SubStop 'gameplay-engineer' "Bug: BUG-0001`n$fm" "Status: Failed`nAttempts: 3/3" "f$n" | Out-Null }
    Check 'count: Failed returns are attempts, not rounds' (Dispatch 'Bug: BUG-0001') 0
    SubStop 'playtest-tester' "Bug: BUG-0001`nReproduce it." "Status: Done`nRepro: BUG-0001 reproduces" 'q1' | Out-Null
    Check 'count: reproducing a bug without Verify is not a fix round' (Test-Path $ledger) $false
    SubStop 'playtest-tester' "Verify: BUG-0001`n$fm" "Status: Done`nRepro: BUG-0001 reproduces" 'p1' | Out-Null
    SubStop 'playtest-tester' "Verify: BUG-0001" "Status: Failed`nRepro: BUG-0001 reproduces" 'p2' | Out-Null
    SubStop 'playtest-tester' "Verify: BUG-0001" "Status: Done`nRepro: BUG-0001 gone" 'p3' | Out-Null
    Check 'count: a verify that still fails counts once per run' (Count 'bug:BUG-0001' 'fix') 2
    Check 'count: a verify that still fails adds feature rework' (Count 'feature:demo' 'rework') 1
    SubStop 'code-reviewer' "Round: 1`nBug: BUG-0001" 'Verdict: Request changes' 'b1' | Out-Null
    Check 'count: a no-feature fix review counts on the bug review counter' (Count 'bug:BUG-0001' 'review') 1
    Check 'count: ... and not on its fix counter' (Count 'bug:BUG-0001' 'fix') 2
    Check 'count: used = database + ledger (0 + 2 is at the cap, still dispatches)' (Dispatch 'Bug: BUG-0001') 0
    SubStop 'playtest-tester' "Verify: BUG-0001" "Status: Done`nRepro: BUG-0001 reproduces" 'p4' | Out-Null
    Check 'count: used = database + ledger (0 + 3 past the cap blocks)' (Dispatch 'Bug: BUG-0001') 2
    Check 'count: an over-padded marker reads the same ledger key' (Dispatch 'Bug: BUG-00001') 2
    Check 'count: a short lowercase id in free text reads it too' (Dispatch 'Fix bug-1') 2
    ClearLedger
    Bugs 'Reopen' 0
    SubStop 'playtest-tester' "Verify: bug-1" "Status: Done`nRepro: BUG-0001 reproduces" 'c1' | Out-Null
    SubStop 'playtest-tester' "Verify: BUG-00001" "Status: Done`nRepro: bug-0001 reproduces" 'c2' | Out-Null
    SubStop 'playtest-tester' "Verify: BUG-0001" "Status: Done`nRepro: BUG-00001 reproduces" 'c3' | Out-Null
    Check 'count: every Verify and Repro spelling charges the canonical key' (Count 'bug:BUG-0001' 'fix') 3
    SubStop 'playtest-tester' "Verify: BUG-0002" "Status: Done`nRepro: BUG-0001 reproduces" 'c4' | Out-Null
    Check 'count: a Repro for a bug the brief did not verify is not charged' (Count 'bug:BUG-0001' 'fix') 3
    SubStop 'code-reviewer' "Round: 1`
Bug: bug-1" 'Verdict: Request changes' 'c5' | Out-Null
    Check 'count: a Bug marker spelling charges the canonical key' (Count 'bug:BUG-0001' 'review') 1
    ClearLedger
    foreach ($n in 1..4) { SubStop 'code-reviewer' "Round: $n`nTarget: Assets/Shop" 'Verdict: Request changes' "t$n" | Out-Null }
    Check 'count: target work past the cap blocks the gate' (Dispatch "Round: 5`nTarget: Assets/Shop") 2
    Check 'count: another target starts clean' (Dispatch "Round: 1`nTarget: Assets/Hud") 0
    ClearLedger
    # Ledger safety. A corrupt ledger.db: ledger get refuses (exit 3), so a gated dispatch blocks; the next add moves it aside.
    $wfDir = Split-Path $ledger
    function Marks([string]$Like) { @(Get-ChildItem $wfDir -File | Where-Object { $_.Name -like $Like }).Count }
    [IO.File]::WriteAllText($ledger, '{ not a database, not json')
    $r = DispatchOut $brief
    Check 'ledger: an unreadable ledger.db blocks the dispatch' ($r.Code -eq 2 -and $r.Out -match 'feature demo' -and $r.Out -match 'unreadable') $true
    Check 'ledger: ... and the read leaves it in place' ((Test-Path $ledger) -and -not (Marks 'ledger.corrupt-*')) $true
    Check 'ledger: ... a dispatch with nothing to count still passes' (Dispatch 'Explain the HUD') 0
    $r = Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Edit'; tool_input = @{ file_path = $feat } } @('-Mode', 'edit')
    Check 'ledger: ... and an edit gets the message' ($r.Code -eq 2 -and $r.Out -match 'could not be read' -and $r.Out -match 'unreadable') $true
    SubStop 'code-reviewer' "Round: 1`n$fm" 'Verdict: Request changes' 'c1' | Out-Null
    $moved = @(Get-ChildItem $wfDir -File | Where-Object { $_.Name -like 'ledger.corrupt-*.db' })
    Check 'ledger: a count on a corrupt ledger.db moves it aside, never overwriting it' ($moved.Count -eq 1 -and [IO.File]::ReadAllText($moved[0].FullName) -eq '{ not a database, not json') $true
    Check 'ledger: ... and records the new event in a new one' (DbCount 'feature:demo' 'review') 1
    $r = DispatchOut 'Explain the HUD'
    Check 'ledger: every dispatch stays blocked while the moved-aside file exists' ($r.Code -eq 2 -and $r.Out -match 'unreadable ledger file' -and $r.Out -match 'ledger\.corrupt-') $true
    Check 'ledger: ... an adviser still passes' (DispatchAs 'monetization-designer' 'Explain the HUD') 0
    Get-ChildItem $wfDir -File | Where-Object { $_.Name -like 'ledger.corrupt-*' } | Remove-Item
    Check 'ledger: once the main GD resolves it, dispatch runs again' (Dispatch $brief) 0
    Check 'ledger: ... and reads the new event' (Count 'feature:demo' 'review') 1
    # An un-migrated rounds.json is read with the DB, never written; an unparsable one blocks and stays where it is.
    [IO.File]::WriteAllText((Join-Path $wfDir 'rounds.json'), '{"feature:demo": {"review": ["round-7", "round-8", "round-9"]}}')
    Check 'ledger: an un-migrated rounds.json counts with ledger.db' (Count 'feature:demo' 'review') 4
    Check 'ledger: ... so its rounds still cap a dispatch' (Dispatch "$fm`nNext") 2
    [IO.File]::WriteAllText((Join-Path $wfDir 'rounds.json'), '{ broken')
    $r = DispatchOut $brief
    Check 'ledger: an unparsable rounds.json blocks the dispatch' ($r.Code -eq 2 -and $r.Out -match 'rounds\.json is unparsable') $true
    SubStop 'code-reviewer' "Round: 5`n$fm" 'Verdict: Request changes' 'c1j' | Out-Null
    Check 'ledger: ... a count still records into ledger.db and leaves rounds.json alone' ((DbCount 'feature:demo' 'review') -eq 2 -and [IO.File]::ReadAllText((Join-Path $wfDir 'rounds.json')) -eq '{ broken') $true
    ClearLedger
    SubStop 'code-reviewer' "Round: 1`n$fm" 'Verdict: Request changes' 'c1' | Out-Null
    Set-Content (Join-Path (Split-Path $ledger) 'rounds.pending-x.json') '[{"key":"feature:demo","counter":"review","id":"round-9"}]' -Encoding UTF8
    Check 'ledger: parked events count before they are merged' ((Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Edit'; tool_input = @{ file_path = $feat } } @('-Mode', 'edit')).Code) 0
    SubStop 'code-reviewer' "Round: 2`n$fm" 'Verdict: Request changes' 'c2' | Out-Null
    Check 'ledger: parked events merge on the next write' (Count 'feature:demo' 'review') 3
    Check 'ledger: ... and the parked file is removed' (Test-Path (Join-Path (Split-Path $ledger) 'rounds.pending-x.json')) $false
    Set-Content (Join-Path (Split-Path $ledger) 'rounds.pending-bad.json') '[{ broken' -Encoding UTF8
    SubStop 'code-reviewer' "Round: 9`n$fm" 'Verdict: Approve' 'c9' | Out-Null
    SubStop 'code-reviewer' "Round: 9`nTree: aaaaaaaaaaaa`n$fm" 'Verdict: Request changes' 'c9b' | Out-Null
    Check 'ledger: an unparsable parked file is kept as corrupt, not deleted' (Test-Path (Join-Path (Split-Path $ledger) 'rounds.corrupt-pending-bad.json')) $true
    Check 'ledger: ... and blocks dispatch until resolved' (Dispatch $brief) 2
    Remove-Item (Join-Path (Split-Path $ledger) 'rounds.corrupt-pending-bad.json')
    # Another writer holding the ledger past the 5 s busy timeout: the events are parked, a read still works, the next add merges.
    ClearLedger
    SubStop 'code-reviewer' "Round: 1`n$fm" 'Verdict: Request changes' 'k1' | Out-Null
    $holdPy = Join-Path $tmp 'ledger-hold.py'
    [IO.File]::WriteAllText($holdPy, "import sqlite3, sys, time`ndb = sqlite3.connect(sys.argv[1], isolation_level=None)`ndb.execute('BEGIN IMMEDIATE')`nopen(sys.argv[2], 'w').close()`ntime.sleep(float(sys.argv[3]))`ndb.execute('ROLLBACK')`n")
    $lockFlag = Join-Path $tmp 'ledger-held.flag'
    $holder = Start-Process -FilePath $recPy[0] -ArgumentList (@($recPy | Select-Object -Skip 1) + @('-I', "`"$holdPy`"", "`"$ledger`"", "`"$lockFlag`"", '9')) -PassThru -NoNewWindow
    for ($i = 0; $i -lt 100 -and -not (Test-Path $lockFlag); $i++) { Start-Sleep -Milliseconds 100 }
    $r = SubStop 'code-reviewer' "Round: 2`n$fm" 'Verdict: Request changes' 'k2' -Full
    Check 'ledger: a busy ledger parks the event' ($r.Code -eq 0 -and $r.Out -match 'ledger busy; events parked' -and (Marks 'rounds.pending-*.json') -eq 1) $true
    Check 'ledger: ... a read still sees both while the writer holds it' (Count 'feature:demo' 'review') 2
    Check 'ledger: ... and a dispatch is not blocked by it' (Dispatch $brief) 0
    $holder.WaitForExit()
    SubStop 'code-reviewer' "Round: 3`n$fm" 'Verdict: Request changes' 'k3' | Out-Null
    Check 'ledger: ... the next add merges the parked event' ((Count 'feature:demo' 'review') -eq 3 -and -not (Marks 'rounds.pending-*.json')) $true
    # No Python: the event is parked too, never lost.
    $r = NoPython { SubStop 'code-reviewer' "Round: 7`n$fm" 'Verdict: Request changes' 'np1' -Full }
    Check 'count: no Python parks the event' ($r.Code -eq 0 -and $r.Out -match 'no Python' -and (Marks 'rounds.pending-*.json') -eq 1) $true
    SubStop 'code-reviewer' "Round: 8`n$fm" 'Verdict: Request changes' 'np2' | Out-Null
    Check 'count: ... and the next add merges it' (((LedgerIds 'feature:demo' 'review') -contains 'round-7') -and -not (Marks 'rounds.pending-*.json')) $true
    # A registered feature: used = registry rounds + hook rounds.
    ClearLedger
    RecCli @('feature', 'add') '{"slug":"reg-count","size":"M"}' | Out-Null
    RecCli @('feature', 'round', 'reg-count', 'review', '+2', '--note', 'test round') | Out-Null
    SubStop 'code-reviewer' "Round: 1`nFeature: .workflow/features/reg-count.md" 'Verdict: Request changes' 'rc1' | Out-Null
    Check 'count: a registered feature: used = registry + hook (2 + 1 is at the cap)' (Dispatch 'Feature: .workflow/features/reg-count.md') 0
    SubStop 'code-reviewer' "Round: 2`nFeature: .workflow/features/reg-count.md" 'Verdict: Request changes' 'rc2' | Out-Null
    $r = DispatchOut 'Feature: .workflow/features/reg-count.md'
    Check 'count: ... and 2 + 2 blocks, naming both parts' ($r.Code -eq 2 -and $r.Out -match 'review 4/3 \(file 2 \+ hook 2\)') $true
    ClearRegistry
    # A repeated Round number on new code (a resumed session restarting at 1) still counts.
    ClearLedger
    SubStop 'code-reviewer' "Round: 1`nTree: 1111111111111111`n$fm" 'Verdict: Request changes' 'rt1' | Out-Null
    SubStop 'security-reviewer' "Round: 1`nTree: 1111111111111111`n$fm" 'Verdict: Blocked' 'rt2' | Out-Null
    SubStop 'code-reviewer' "Round: 1`nTree: 2222222222222222`n$fm" 'Verdict: Request changes' 'rt3' | Out-Null
    Check 'round: two gates on the same round and tree count once, a repeated number on a new tree counts again' (Count 'feature:demo' 'review') 2
    SubStop 'code-reviewer' "Round: 2`nTree: 3333333333333333`nPrevious tree: 2222222222222222`n$fm" 'Verdict: Request changes' 'rt4' | Out-Null
    Check 'round: the dedupe key is the current Tree, never the Previous tree line' ((LedgerIds 'feature:demo' 'review') -contains 'round-2-333333333333') $true
    Check 'round: a short Tree sha does not break the count' (SubStop 'code-reviewer' "Round: 3`nTree: abcdef1`n$fm" 'Verdict: Request changes' 'rt5') 0
    Check 'round: ... and keys on the whole short sha' ((LedgerIds 'feature:demo' 'review') -contains 'round-3-abcdef1') $true
    SubStop 'code-reviewer' "Round: 4`nTree: $('a1' * 20)`n$fm" 'Verdict: Request changes' 'rt6' | Out-Null
    SubStop 'code-reviewer' "Round: 5`nTree: $('b2' * 32)`n$fm" 'Verdict: Request changes' 'rt7' | Out-Null
    $ids = LedgerIds 'feature:demo' 'review'
    Check 'round: a 40- and a 64-char sha both key on their first 12 chars' (($ids -contains 'round-4-a1a1a1a1a1a1') -and ($ids -contains 'round-5-b2b2b2b2b2b2')) $true
    SubStop 'code-reviewer' "- Round: 6`n- Tree: cccccccccccc`n$fm" 'Verdict: Request changes' 'rt8' | Out-Null
    SubStop 'security-reviewer' "- **Round:** 6`n- **Tree:** cccccccccccc`n$fm" 'Verdict: Blocked' 'rt9' | Out-Null
    $ids = LedgerIds 'feature:demo' 'review'
    Check 'round: bulleted Round/Tree markers dedupe the two gates of one round' (@($ids | Where-Object { $_ -eq 'round-6-cccccccccccc' }).Count) 1
    # Workflow launches and the stop-rule record (fresh ledger: 3 failed rounds is at the cap, 4 is past it)
    ClearLedger
    foreach ($n in 1..3) { SubStop 'code-reviewer' "Round: $n`n$fm" 'Verdict: Request changes' "w$n" | Out-Null }
    Check 'workflow: a launch under the feature cap passes' (Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Workflow'; tool_input = @{ name = 'review-gate'; args = @{ feature = '.workflow/features/demo.md'; round = 4 } } } @('-Mode', 'dispatch')).Code 0
    SubStop 'code-reviewer' "Round: 4`n$fm" 'Verdict: Request changes' 'c4' | Out-Null
    Check 'workflow: a launch past the feature cap blocks' (Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Workflow'; tool_input = @{ name = 'review-gate'; args = @{ feature = '.workflow/features/demo.md'; round = 5 } } } @('-Mode', 'dispatch')).Code 2
    Check 'workflow: a launch naming no target is not checked' (Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Workflow'; tool_input = @{ name = 'project-audit'; args = @{ root = '.' } } } @('-Mode', 'dispatch')).Code 0
    ClearLedger
    Feature 'review 3/3, QA 0/2, rework 3/6'
    Check 'stop rule: at the cap the edit warns' (EditState $feat) 2
    Add-Content $feat "`n- Stop rule: review root-caused 2026-10-30 - extra dispatch: unused" -Encoding UTF8
    Check 'stop rule: a recorded root cause silences the at-cap warning' (EditState $feat) 0
    Feature 'review 0/3, QA 0/2, rework 0/6'
    foreach ($n in 1..4) { SubStop 'code-reviewer' "Round: $n`nReview the HUD diff" 'Verdict: Request changes' "s$n" | Out-Null }
    $gate = @{ session_id = 'sess-1'; tool_name = 'Agent'; tool_input = @{ subagent_type = 'code-reviewer'; prompt = "Round: 5`nReview the HUD diff" } }
    Check 'count: session work past the cap blocks the gate' (Invoke-Hook 'round-cap.ps1' $gate @('-Mode', 'dispatch')).Code 2
    $gate.tool_input.subagent_type = 'Explore'
    Check 'count: session cap leaves non-gate agents alone' (Invoke-Hook 'round-cap.ps1' $gate @('-Mode', 'dispatch')).Code 0
    $gate.tool_input.subagent_type = 'code-reviewer'; $gate.session_id = 'sess-2'
    Check 'count: another session starts clean' (Invoke-Hook 'round-cap.ps1' $gate @('-Mode', 'dispatch')).Code 0
    $gate.session_id = 'sess-1'; $gate.tool_input.prompt = "Round: 5`nTarget: Assets/Other"
    Check 'count: a named target is not charged with session rounds' (Invoke-Hook 'round-cap.ps1' $gate @('-Mode', 'dispatch')).Code 0
    ClearLedger
    Set-Content $feat "# Demo`n`n- Status: Open`n- Size: L, Risk flag: no`n`n## Main GD decisions`n" -Encoding UTF8
    Check 'round-cap: an open feature without Rounds warns on edit' (EditState $feat) 2
    Check 'round-cap: an open feature without Rounds still dispatches' (Dispatch $brief) 0

    # A Target line of any length charges one bounded ledger key: target:<first 200 chars>#<16 hex of its SHA-256>.
    ClearLedger
    $longTarget = 'Assets/' + ('Deep/' * 70) + 'Shop.cs'
    foreach ($n in 1..4) { SubStop 'code-reviewer' "Round: $n`nTarget: $longTarget" 'Verdict: Request changes' "lt$n" | Out-Null }
    $tk = @((LedgerView).PSObject.Properties.Name | Where-Object { $_ -like 'target:*' })
    $lower = $longTarget.ToLowerInvariant()
    $rest = @($recPy | Select-Object -Skip 1)
    # No double quote in the code: Windows PowerShell drops them from a native argument. encode() is UTF-8.
    $pyHex = "$(& $recPy[0] @rest -I -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' $lower)".Trim()
    Check 'target key: a Target line over 280 chars is one key, its first 200 chars + # + 16 hex of the SHA-256 of the whole lower-cased line' ($pyHex.Length -eq 16 -and $tk.Count -eq 1 -and $tk[0] -ceq ('target:' + $lower.Substring(0, 200) + '#' + $pyHex)) $true
    Check 'target key: ... all four rounds counted, nothing parked, corrupt or rejected' ((Count $tk[0] 'review') -eq 4 -and -not ((Marks 'rounds.pending-*') + (Marks 'rounds.corrupt-*') + (Marks 'rounds.rejected-*'))) $true
    Check 'target key: ... so the same long Target is past its cap' (Dispatch "Round: 5`nTarget: $longTarget") 2
    Check 'target key: ... in another case and with \ separators too' (Dispatch "Round: 5`nTarget: $($longTarget.ToUpperInvariant() -replace '/', '\')") 2
    Check 'target key: ... a long Target with the same first 200 chars is another key' (Dispatch "Round: 1`nTarget: $longTarget.bak") 0
    Check 'target key: a Target line at 280 chars or under keeps its plain key' (Dispatch "Round: 1`nTarget: Assets/Shop") 0
    # A refused event in a parked file blocks nothing: the next add records the rest and keeps it in one reject file.
    ClearLedger
    [IO.File]::WriteAllText((Join-Path $wfDir 'rounds.pending-long.json'), ('[{"key":"target:' + ('x' * 400) + '","counter":"review","id":"round-1"},{"key":"feature:demo","counter":"review","id":"round-1"}]'))
    Check 'ledger: a parked file holding a refused event does not block a dispatch' (Dispatch $brief) 0
    $r = SubStop 'code-reviewer' "Round: 2`n$fm" 'Verdict: Request changes' 'rj1' -Full
    Check 'ledger: ... the next add keeps the refused event in one reject file and names it' ($r.Code -eq 0 -and $r.Out -match 'rounds\.rejected-' -and (Marks 'rounds.rejected-*.json') -eq 1 -and -not (Marks 'rounds.corrupt-*') -and -not (Marks 'rounds.pending-*')) $true
    Check 'ledger: ... records the valid one beside it' (Count 'feature:demo' 'review') 2
    Check 'ledger: ... and the reject file blocks no dispatch' (Dispatch $brief) 0
    ClearLedger
    # One Python start per dispatch: a registered feature reads its counters and the ledger in one call. A shim interpreter
    # logs each start, then runs the script.
    RecCli @('feature', 'add') '{"slug":"reg-one","size":"M"}' | Out-Null
    $startLog = Join-Path $tmp 'python-starts.log'
    $countPy = Join-Path $tmp 'count-python.py'
    [IO.File]::WriteAllText($countPy, "import runpy, sys`nopen(r'$startLog', 'a').write(' '.join(sys.argv[5:]) + '\n')`nsys.argv = sys.argv[2:]`nrunpy.run_path(sys.argv[0], run_name='__main__')`n")
    $slowPy = Join-Path $tmp 'slow-python.py'
    [IO.File]::WriteAllText($slowPy, "import time`ntime.sleep(30)`n")
    function WithPython([string]$Shim, [scriptblock]$Body) {
        New-Item -ItemType Directory -Force (Split-Path $pyCache) | Out-Null
        Set-Content -LiteralPath $pyCache -Value (@($recPy) + @($Shim)) -Encoding UTF8
        try { & $Body } finally { Remove-Item $pyCache -ErrorAction SilentlyContinue }
    }
    function Starts([scriptblock]$Body) {
        Remove-Item $startLog -ErrorAction SilentlyContinue
        $code = WithPython $countPy $Body
        $lines = if (Test-Path $startLog) { @(Get-Content $startLog | Where-Object { $_ }) } else { @() }
        return "$code/$($lines.Count)/$($lines -join ';')"
    }
    SubStop 'code-reviewer' "Round: 1`nFeature: .workflow/features/reg-one.md" 'Verdict: Request changes' 'one1' | Out-Null
    Check 'budget: a registered-feature dispatch starts Python once, counters and ledger together' (Starts { Dispatch 'Feature: .workflow/features/reg-one.md' }) '0/1/feature counters reg-one --json --with-ledger'
    Check 'budget: ... an un-migrated feature file starts it once too' (Starts { Dispatch $brief }) '0/1/feature counters demo --json --with-ledger'
    Check 'budget: ... and the ledger it read counts' ((DispatchOut 'Feature: .workflow/features/reg-one.md').Code) 0
    foreach ($n in 2..4) { SubStop 'code-reviewer' "Round: $n`nFeature: .workflow/features/reg-one.md" 'Verdict: Request changes' "one$n" | Out-Null }
    $r = DispatchOut 'Feature: .workflow/features/reg-one.md'
    Check 'budget: ... past the cap from the combined call''s ledger blocks' ($r.Code -eq 2 -and $r.Out -match 'feature reg-one: review 4/3 \(file 0 \+ hook 4\)') $true
    [IO.File]::WriteAllText($ledger, '{ not a database')
    $r = DispatchOut 'Feature: .workflow/features/reg-one.md'
    Check 'budget: an unreadable ledger.db read by the combined call blocks' ($r.Code -eq 2 -and $r.Out -match 'feature reg-one' -and $r.Out -match 'round ledger is unreadable') $true
    ClearLedger
    # A stalled Python: the hook's own 8 s budget ends the call well inside the 15 s hook timeout, dispatch fails closed,
    # and a count still parks its events.
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = WithPython $slowPy { DispatchOut 'Feature: .workflow/features/reg-one.md' }
    $sw.Stop()
    Check 'budget: a stalled Python blocks the dispatch inside the hook timeout' ($r.Code -eq 2 -and $r.Out -match 'timed out after \d+ s' -and $sw.Elapsed.TotalSeconds -lt 13) $true
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = WithPython $slowPy { SubStop 'code-reviewer' "Round: 1`nFeature: .workflow/features/reg-one.md" 'Verdict: Request changes' 'slow1' -Full }
    $sw.Stop()
    Check 'budget: a stalled ledger add parks the event inside the hook timeout' ($r.Code -eq 0 -and $r.Out -match 'timed out after 8 s; events parked' -and (Marks 'rounds.pending-*.json') -eq 1 -and $sw.Elapsed.TotalSeconds -lt 13) $true
    ClearLedger
    ClearRegistry

    # session-start: the Records line, the registry's in-flight features, and the markdown stores left to migrate
    $env:HOOK_TEST_XERJ = 'none'
    ClearLedger
    RecCli @('feature', 'add') '{"slug":"reg-flight","cp":"build","next_step":"review the diff"}' | Out-Null
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: a registered open feature is listed in flight with its CP and next step' ($r.Out -match '(?m)^- reg-flight - CP: build - next step: review the diff\s*$') $true
    # Debt holds the earlier Accepted bug's mirror record.
    Check 'session-start: ... and counted on the Records line' ($r.Out -match '(?m)^Records: backlog 0 open, framework backlog 0 open, debt \d+ open, features 1 open\s*$') $true
    Check 'session-start: ... an un-migrated open feature file is still listed' ($r.Out -match '(?m)^- open-one - CP: build') $true
    $mdStores = 'framework-backlog.md', 'backlog.md', 'DEBT.md', 'rounds.json'
    foreach ($n in $mdStores) { [IO.File]::WriteAllText((Join-Path $proj ".workflow/$n"), "x`n") }
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: every un-migrated store is named on one line with the migrate command' ($r.Out -match '(?m)^Records: not migrated - \.workflow/framework-backlog\.md, \.workflow/backlog\.md, \.workflow/DEBT\.md, \.workflow/rounds\.json, \d+ feature file\(s\) with a ''- Status:'' line\. Preview: .* migrate --from-md --dry-run, then the same without --dry-run') $true
    foreach ($n in $mdStores) { Remove-Item (Join-Path $proj ".workflow/$n") }
    $r = NoPython { Invoke-Hook 'session-start.ps1' @{} }
    Check 'session-start: no Python prints a short Records line and never fails' ($r.Code -eq 0 -and $r.Out -match '(?m)^Records: unavailable - install Python' -and $r.Out -match 'Search: Grep') $true
    Check 'session-start: ... the un-migrated feature files are still listed' ($r.Out -match '(?m)^- open-one - CP: build') $true
    [IO.File]::AppendAllText((Join-Path $proj '.workflow/features.jsonl'), "{ not json`n")
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: a CLI error prints a short Records line, never a traceback' ($r.Code -eq 0 -and $r.Out -match '(?m)^Records: unavailable - records: ' -and $r.Out -notmatch 'Traceback' -and $r.Out -match 'Search: Grep') $true
    ClearRegistry

    # session-start: the bug line and the purge trigger, in a real repo holding a journal built by the CLI
    ClearBugs
    $bp = Join-Path $tmp 'BugProject'
    New-Repo $bp
    New-Item -ItemType Directory -Force (Join-Path $bp '.claude/skills/bugs/scripts'), (Join-Path $bp '.claude/skills/mem/scripts'), (Join-Path $bp '.claude/hooks') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/bugs/scripts/bugs.py') (Join-Path $bp '.claude/skills/bugs/scripts')
    # bugs.py loads the shared journal engine by path, and round-cap reads the ledger through records.py: both go beside it.
    New-Item -ItemType Directory -Force (Join-Path $bp '.claude/skills/records/scripts') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/records/scripts/journal.py') (Join-Path $bp '.claude/skills/records/scripts')
    Copy-Item (Join-Path $hooks '../skills/records/scripts/records.py') (Join-Path $bp '.claude/skills/records/scripts')
    Copy-Item (Join-Path $hooks '../skills/mem/scripts/mem.py') (Join-Path $bp '.claude/skills/mem/scripts')
    Copy-Item (Join-Path $hooks 'secret-patterns.txt') (Join-Path $bp '.claude/hooks')
    $bugRoot = $bp
    $bpGit = @('-C', $bp, '-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'core.autocrlf=false')
    $bpJournal = Join-Path $bp '.workflow/bugs.jsonl'
    # BUG-0001 went terminal 100 days ago (BUGS_NOW is the CLI's test clock); BUG-0002 is open, High.
    $env:BUGS_NOW = (Get-Date).ToUniversalTime().AddDays(-100).ToString('yyyy-MM-ddTHH:mm:ss') + 'Z'
    BugCli @('add') $bugFields | Out-Null
    MoveBug 'BUG-0001' 'As designed'
    Remove-Item Env:BUGS_NOW
    BugCli @('add') $bugFields | Out-Null
    git @bpGit add .workflow/bugs.jsonl 2>&1 | Out-Null
    git @bpGit commit -q -m 'journal' 2>&1 | Out-Null
    $env:CLAUDE_PROJECT_DIR = $bp
    $env:HOOK_TEST_XERJ = 'none'
    # A session in a linked worktree: stats read the main checkout, the purge must not run against it.
    $bpWt = Join-Path $bp '.claude/worktrees/w1'
    git @bpGit worktree add -q -b wt-branch $bpWt 2>&1 | Out-Null
    $bpBefore = [IO.File]::ReadAllText($bpJournal)
    $env:CLAUDE_PROJECT_DIR = $bpWt
    $r = Invoke-Hook 'session-start.ps1' @{}
    $env:CLAUDE_PROJECT_DIR = $bp
    Check 'session-start: a linked worktree still reads the main checkout''s stats' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 1 open \(1 High\+\)\s*$') $true
    Check 'session-start: ... and purges nothing' ($r.Out -notmatch 'purged') $true
    Check 'session-start: ... the main journal is untouched' ([IO.File]::ReadAllText($bpJournal)) $bpBefore
    Check 'session-start: ... and clean in git status' ((git @bpGit status --porcelain -- .workflow/bugs.jsonl | Out-String).Trim()) ''
    git @bpGit worktree remove --force $bpWt 2>&1 | Out-Null
    git @bpGit branch -q -D wt-branch 2>&1 | Out-Null
    # Feature branch first: the journal must still hold the expired bug when the purge case runs.
    git @bpGit checkout -q -b feature/x 2>&1 | Out-Null
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: a feature branch skips the purge' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 1 open \(1 High\+\)\s*$') $true
    Check 'session-start: ... and writes no journal' ((git @bpGit status --porcelain -- .workflow/bugs.jsonl | Out-String).Trim()) ''
    git @bpGit checkout -q - 2>&1 | Out-Null
    # A dirty journal: an uncommitted real write.
    BugCli @('add') $bugFields | Out-Null
    $dirty = [IO.File]::ReadAllText($bpJournal)
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: a dirty journal skips the purge, and the line says so' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 2 open \(2 High\+\); purge skipped, journal uncommitted\s*$') $true
    Check 'session-start: ... and leaves the journal as it was' ([IO.File]::ReadAllText($bpJournal)) $dirty
    git @bpGit checkout -q -- .workflow/bugs.jsonl 2>&1 | Out-Null
    # The one unattended purge: a leftover test clock must show on the status line.
    $env:BUGS_NOW = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z'
    $r = Invoke-Hook 'session-start.ps1' @{}
    Remove-Item Env:BUGS_NOW
    Check 'session-start: a set BUGS_NOW shows its warning on the status line' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 1 open \(1 High\+\); purged 1, journal uncommitted; warning: BUGS_NOW is set') $true
    git @bpGit checkout -q -- .workflow/bugs.jsonl 2>&1 | Out-Null
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: an expired terminal bug is purged, with the line shown' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 1 open \(1 High\+\); purged 1, journal uncommitted\s*$') $true
    Check 'session-start: ... the bug is gone' ((BugCli @('counters', 'BUG-0001', '--json')) -match '"found": false') $true
    Check 'session-start: ... and nothing was committed' (@(git @bpGit log --oneline).Count) 1
    Check 'session-start: ... the journal is left uncommitted' ([bool](git @bpGit status --porcelain -- .workflow/bugs.jsonl | Out-String).Trim()) $true
    $saved = [IO.File]::ReadAllText($bpJournal)
    [IO.File]::WriteAllText($bpJournal, "{ not json`n")
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: a CLI error prints a short line and never fails' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: unavailable - bugs: ' -and $r.Out -match 'Search: Grep') $true
    [IO.File]::WriteAllText($bpJournal, $saved)
    $pyCache = Join-Path $bp '.memory/.state/python.txt'
    $r = NoPython { Invoke-Hook 'session-start.ps1' @{} }
    Check 'session-start: no Python with a journal prints a short line and never fails' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: unavailable - install Python') $true
    Remove-Item $bpJournal
    Remove-Item (Join-Path $bp '.workflow/bugs.db*') -Force -ErrorAction SilentlyContinue
    $r = NoPython { Invoke-Hook 'session-start.ps1' @{} }
    Check 'session-start: no journal prints no bug line and needs no Python' ($r.Code -eq 0 -and $r.Out -notmatch 'Bugs:') $true
    # An empty journal, as bootstrap creates it: reads as no bugs, never as a failure.
    [IO.File]::WriteAllBytes($bpJournal, [byte[]]@())
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: an empty journal reads as no bugs' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 0 open \(0 High\+\)') $true
    Check 'round-cap: an empty journal passes a bug dispatch' (Dispatch 'Fix BUG-0001') 0

    # A linked worktree anywhere, on a commit with no journal, reads the main checkout's: not only .claude/worktrees/<name>.
    # Both paths non-ASCII ([char] keeps this file ASCII): a code page that cannot hold them must not change the answer.
    $viName = [string][char]0x0110 + [char]0x1EC7
    $bw = Join-Path $tmp "BugWorktree $viName"
    New-Repo $bw
    New-Item -ItemType Directory -Force (Join-Path $bw '.claude/skills/bugs/scripts'), (Join-Path $bw '.claude/skills/mem/scripts'), (Join-Path $bw '.claude/hooks') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/bugs/scripts/bugs.py') (Join-Path $bw '.claude/skills/bugs/scripts')
    # bugs.py loads the shared journal engine by path, and round-cap reads the ledger through records.py: both go beside it.
    New-Item -ItemType Directory -Force (Join-Path $bw '.claude/skills/records/scripts') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/records/scripts/journal.py') (Join-Path $bw '.claude/skills/records/scripts')
    Copy-Item (Join-Path $hooks '../skills/records/scripts/records.py') (Join-Path $bw '.claude/skills/records/scripts')
    Copy-Item (Join-Path $hooks '../skills/mem/scripts/mem.py') (Join-Path $bw '.claude/skills/mem/scripts')
    Copy-Item (Join-Path $hooks 'secret-patterns.txt') (Join-Path $bw '.claude/hooks')
    $bwGit = @('-C', $bw, '-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'core.autocrlf=false')
    Set-Content (Join-Path $bw 'base.txt') 'base'
    git @bwGit add base.txt 2>&1 | Out-Null
    git @bwGit commit -q -m 'base' 2>&1 | Out-Null
    $bwBase = (git @bwGit rev-parse HEAD)
    $bugRoot = $bw
    BugCli @('add') $bugFields | Out-Null
    BugCli @('round', 'BUG-0001', 'fix', '+3', '--note', 'test round') | Out-Null
    git @bwGit add .workflow/bugs.jsonl 2>&1 | Out-Null
    git @bwGit commit -q -m 'journal' 2>&1 | Out-Null
    $bwOut = Join-Path $tmp "Outside Worktree $viName"
    git @bwGit worktree add -q -b outside $bwOut $bwBase 2>&1 | Out-Null
    $bwJournal = Join-Path $bw '.workflow/bugs.jsonl'
    $bwBefore = [IO.File]::ReadAllText($bwJournal)
    $env:CLAUDE_PROJECT_DIR = $bwOut
    # Code page 437 cannot hold these paths. Set here because a hook takes it from the console when it starts, and the suite
    # may have been launched under another. Through [Console], not chcp: Windows PowerShell keeps the encoding it cached. No
    # console: the checks still run.
    $cpIn = [Console]::InputEncoding; $cpOut = [Console]::OutputEncoding
    try {
        [Console]::InputEncoding = [Text.Encoding]::GetEncoding(437)
        [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(437)
        $cpPinned = $true
    } catch { Write-Output "SKIP  bugs root fixture: no console to set code page 437 on" }
    if ($cpPinned) { Check 'bugs root fixture: a hook''s shell decodes with code page 437' ([string](& $shell -NoProfile -NonInteractive -Command '[Console]::OutputEncoding.CodePage' 2>$null)).Trim() '437' }
    Check 'round-cap: the fixture worktree has no journal' (Test-Path (Join-Path $bwOut '.workflow/bugs.jsonl')) $false
    $r = DispatchR 'Bug: BUG-0001'
    Check 'round-cap: a worktree outside .claude/worktrees reads the main journal, past the cap blocks' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 3/2') $true
    $r = DispatchR 'Fix BUG-0001'
    Check 'round-cap: ... from free text too' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 3/2') $true
    $r = ShellEdit 'python -I bugs.py show BUG-0001'
    Check 'round-cap: ... and a bugs.py command warns there' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 3/2') $true
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: a worktree outside .claude/worktrees prints the main status line' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 1 open \(1 High\+\)\s*$') $true
    Check 'session-start: ... and writes no journal' ([IO.File]::ReadAllText($bwJournal)) $bwBefore
    # Nothing in the answer depends on git: not its output, not its environment, not its presence.
    Check 'bugs root: Get-BugsRoot starts no process' ((Get-Command Get-BugsRoot).Definition -notmatch '\bgit\s+-|&\s|Start-Process|Process\]') $true
    $norm = { param($p) ([IO.Path]::GetFullPath($p) -replace '\\', '/').TrimEnd('/') }
    Check 'bugs root: a linked worktree names the main checkout' (& $norm (Get-BugsRoot $bwOut)) (& $norm $bw)
    Check 'bugs root: the main checkout keeps its own root' (Get-BugsRoot $bw) $bw
    # The walk stops at the root given: a subfolder of either checkout is its own root, with no journal of its own.
    $bwSub = Join-Path $bwOut 'Sub Folder'
    New-Item -ItemType Directory -Force $bwSub | Out-Null
    Check 'bugs root: a subfolder of a linked worktree is its own root' (Get-BugsRoot $bwSub) $bwSub
    $bwMainSub = Join-Path $bw 'Sub Folder'
    New-Item -ItemType Directory -Force $bwMainSub | Out-Null
    Check 'bugs root: ... and so is a subfolder of the main checkout' (Get-BugsRoot $bwMainSub) $bwMainSub
    $env:CLAUDE_PROJECT_DIR = $bwSub
    Check 'round-cap: a project dir set to that subfolder reads no journal: a brief naming a bug passes' (Dispatch 'Bug: BUG-0001') 0
    # A .git file above a project with none is not followed: it would run the script and interpreter of the folder it names.
    $plAbove = Join-Path $tmp 'Planted Above'
    $plOther = Join-Path $plAbove 'Other Folder'
    $plProject = Join-Path $plAbove 'Project'
    $plAdmin = Join-Path $plOther '.git/worktrees/x'
    $plMarker = Join-Path $tmp 'planted-ran.txt'
    New-Item -ItemType Directory -Force $plAdmin, $plProject, (Join-Path $plOther '.workflow'), (Join-Path $plOther '.claude/skills/bugs/scripts') | Out-Null
    [IO.File]::WriteAllText((Join-Path $plAbove '.git'), "gitdir: Other Folder/.git/worktrees/x`n")
    [IO.File]::WriteAllText((Join-Path $plAdmin 'commondir'), "../..`n")
    [IO.File]::WriteAllText((Join-Path $plOther '.workflow/bugs.jsonl'), '')
    [IO.File]::WriteAllText((Join-Path $plOther '.claude/skills/bugs/scripts/bugs.py'), "open(r'$plMarker', 'w').close()`nprint('Bugs: planted')`n")
    Check 'bugs root: a .git file above the project is not followed' (Get-BugsRoot $plProject) $plProject
    $env:CLAUDE_PROJECT_DIR = $plProject
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: ... and starts no script of the folder it names' ($r.Out -notmatch 'Bugs: planted' -and -not [IO.File]::Exists($plMarker)) $true
    $r = DispatchR 'Bug: BUG-0001'
    Check 'round-cap: ... and neither does a dispatch' ($r.Code -eq 0 -and -not [IO.File]::Exists($plMarker)) $true
    $env:CLAUDE_PROJECT_DIR = $bwOut
    $env:GIT_DIR = Join-Path $tmp 'no-such-git-dir'
    $r = DispatchR 'Bug: BUG-0001'
    Remove-Item Env:GIT_DIR
    Check 'round-cap: a stray GIT_DIR changes nothing: past the cap blocks' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 3/2') $true
    $r = NoPython { Remove-Item (Join-Path $bw '.memory/.state/python.txt') -ErrorAction SilentlyContinue; DispatchR 'Bug: BUG-0001' }
    Check 'round-cap: no git and no Python on PATH, main has a journal: blocks' ($r.Code -eq 2 -and $r.Out -match 'Python 3\.10') $true
    # A link that leads nowhere is an answer the hook cannot trust: a dispatch naming a bug blocks, a session never does.
    $bwAdmin = @(Get-ChildItem (Join-Path $bw '.git/worktrees') -Directory)[0].FullName
    $bwCommon = Join-Path $bwAdmin 'commondir'
    $bwCommonText = [IO.File]::ReadAllText($bwCommon)
    [IO.File]::WriteAllText($bwCommon, "../../../no-such-main/.git`n")
    $r = DispatchR 'Bug: BUG-0001'
    Check 'round-cap: a commondir naming a missing folder blocks a dispatch naming a bug' ($r.Code -eq 2 -and $r.Out -match 'cannot be checked' -and $r.Out -match 'does not exist') $true
    Check 'round-cap: ... and leaves a brief naming no bug alone' (Dispatch 'Explain the HUD') 0
    $r = ShellEdit 'python -I bugs.py show BUG-0001'
    Check 'round-cap: ... a bugs.py command gets a message only' ($r.Code -eq 2 -and $r.Out -match 'could not be read' -and $r.Out -notmatch 'Stop rule') $true
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: ... and it never blocks a session' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: unavailable - ' -and $r.Out -match 'Search: Grep') $true
    # A commondir folder not named .git: what a bare repo or a submodule's worktree has. The first exists, the second does not.
    foreach ($named in '..', '../../../no-such-folder') {
        [IO.File]::WriteAllText($bwCommon, "$named`n")
        $r = DispatchR 'Bug: BUG-0001'
        Check "round-cap: a commondir of $named, not named .git, blocks a dispatch naming a bug" ($r.Code -eq 2 -and $r.Out -match 'cannot be checked' -and $r.Out -match "is no checkout's \.git") $true
    }
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: ... and prints unavailable, never blocking' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: unavailable - ') $true
    # Spellings of a good link: each still reaches the main journal, so the past-cap bug blocks.
    $bwUtf8Bom = New-Object Text.UTF8Encoding $true
    function BwBlocksPastCap { $b = DispatchR 'Bug: BUG-0001'; $b.Code -eq 2 -and $b.Out -match 'BUG-0001: fix 3/2' }
    [IO.File]::WriteAllText($bwCommon, "$(Join-Path $bw '.git')`n")
    Check 'round-cap: an absolute commondir reaches the main journal: past the cap blocks' (BwBlocksPastCap) $true
    [IO.File]::WriteAllText($bwCommon, "$($bwCommonText.Trim())`r`n")
    Check 'round-cap: ... and so does a commondir ending in CRLF' (BwBlocksPastCap) $true
    [IO.File]::WriteAllText($bwCommon, "$($bwCommonText.Trim())`n", $bwUtf8Bom)
    Check 'round-cap: ... and one with a BOM' (BwBlocksPastCap) $true
    # Lost: nothing shows the checkout is a submodule, so it must not read as no bugs.
    Remove-Item $bwCommon
    $r = DispatchR 'Bug: BUG-0001'
    Check 'round-cap: a linked worktree whose admin folder lost commondir blocks a dispatch naming a bug' ($r.Code -eq 2 -and $r.Out -match 'cannot be checked' -and $r.Out -match 'commondir') $true
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: ... and prints unavailable there too' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: unavailable - ') $true
    [IO.File]::WriteAllText($bwCommon, $bwCommonText)
    # No commondir and objects beside it is a full git dir: a submodule has this shape too.
    $bwSeparate = Join-Path $tmp 'Separate Git'
    git init -q --separate-git-dir (Join-Path $tmp 'separate-admin') $bwSeparate 2>&1 | Out-Null
    Check 'bugs root: --separate-git-dir keeps its own root' (Get-BugsRoot $bwSeparate) $bwSeparate
    $bwLink = Join-Path $bwOut '.git'
    $bwLinkText = [IO.File]::ReadAllText($bwLink)
    (Get-Item -LiteralPath $bwLink -Force).Attributes = 'Normal'  # git hides the .git file, and a hidden file refuses a write
    [IO.File]::WriteAllText($bwLink, "not a link`n")
    $r = DispatchR 'Bug: BUG-0001'
    Check 'round-cap: a .git file naming no gitdir blocks a dispatch naming a bug' ($r.Code -eq 2 -and $r.Out -match 'cannot be checked') $true
    [IO.File]::WriteAllText($bwLink, "gitdir: $($tmp -replace '\\', '/')/no-such-admin-dir`n")
    $r = DispatchR 'Bug: BUG-0001'
    Check 'round-cap: a gitdir that does not exist blocks too' ($r.Code -eq 2 -and $r.Out -match 'does not exist') $true
    [IO.File]::WriteAllText($bwLink, "gitdir: ../$(Split-Path $bw -Leaf)/.git/worktrees/$(Split-Path $bwAdmin -Leaf)`n")
    Check 'round-cap: a relative gitdir reaches the main journal: past the cap blocks' (BwBlocksPastCap) $true
    [IO.File]::WriteAllText($bwLink, "gitdir: $bwAdmin`r`n")
    Check 'round-cap: ... and so does a .git file ending in CRLF' (BwBlocksPastCap) $true
    [IO.File]::WriteAllText($bwLink, "gitdir: $bwAdmin`n", $bwUtf8Bom)
    Check 'round-cap: ... and one with a BOM' (BwBlocksPastCap) $true
    [IO.File]::WriteAllText($bwLink, $bwLinkText)
    # Real bare repos. A folder named .git is all the code sees, so one stored in such a folder returns its parent.
    $bareStore = Join-Path $tmp 'Bare Store.git'
    $bareWorktree = Join-Path $tmp 'Bare Worktree'
    git clone -q --bare $bw $bareStore 2>&1 | Out-Null
    git -C $bareStore worktree add -q --detach $bareWorktree $bwBase 2>&1 | Out-Null
    $bareThrown = try { Get-BugsRoot $bareWorktree; 'no throw' } catch { $_.Exception.Message }
    Check 'bugs root: a linked worktree of a bare repo throws, which blocks a dispatch naming a bug' ($bareThrown -match "is no checkout's \.git") $true
    $bareParent = Join-Path $tmp 'Bare Parent'
    $bareDotGit = Join-Path $bareParent '.git'
    $bareDotWorktree = Join-Path $tmp 'Bare Dot Worktree'
    git clone -q --bare $bw $bareDotGit 2>&1 | Out-Null
    git -C $bareDotGit worktree add -q --detach $bareDotWorktree $bwBase 2>&1 | Out-Null
    Check 'bugs root: a linked worktree of a bare repo in a folder named .git returns the parent' (& $norm (Get-BugsRoot $bareDotWorktree)) (& $norm $bareParent)
    # Git works, Python does not: the journal check still reaches main, and only then Python is needed.
    $gitDir = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source
    $bwCache = Join-Path $bw '.memory/.state/python.txt'
    function OnlyGit([scriptblock]$Body) {
        Remove-Item $bwCache -ErrorAction SilentlyContinue
        $env:PATH = $gitDir
        try { & $Body } finally { $env:PATH = $savedPath }
    }
    if (OnlyGit { Get-Command python, python3, py -CommandType Application -ErrorAction SilentlyContinue }) {
        Write-Output 'SKIP  round-cap: Python sits in git''s folder here, so a machine with git and no Python cannot be simulated'
    } else {
        $r = OnlyGit { DispatchR 'Bug: BUG-0001' }
        Check 'round-cap: git but no Python, main has a journal: blocks' ($r.Code -eq 2 -and $r.Out -match 'Python 3\.10') $true
        Remove-Item $bwJournal
        Remove-Item (Join-Path $bw '.workflow/bugs.db*') -Force -ErrorAction SilentlyContinue
        Check 'round-cap: git but no Python, no journal in main: no Python start' (OnlyGit { Dispatch 'Bug: BUG-0001' }) 0
    }
    git @bwGit worktree remove --force $bwOut 2>&1 | Out-Null

    # Brackets in a checkout path: -Path reads them as wildcards, so an existing journal reads as absent, Python never starts
    # and a past-cap bug dispatches. The hooks run from inside the checkout, as settings.json runs them.
    $brRoot = Join-Path $tmp 'Game [v2]'
    $brHooks = Join-Path $brRoot '.claude/hooks'
    $brWorkflow = Join-Path $brRoot '.workflow'
    New-Repo $brRoot
    New-Item -ItemType Directory -Force $brHooks, (Join-Path $brRoot '.claude/skills/bugs/scripts'), (Join-Path $brRoot '.claude/skills/mem/scripts'), (Join-Path $brRoot '.claude/skills/records/scripts'), (Join-Path $brRoot '.claude/templates'), (Join-Path $brWorkflow 'features') | Out-Null
    foreach ($f in 'common.ps1', 'round-cap.ps1', 'session-start.ps1', 'secret-patterns.txt', 'pre-commit.ps1', 'editor-lock.ps1', 'search-guard.ps1', 'verify-on-edit.ps1') { [IO.File]::Copy((Join-Path $hooks $f), (Join-Path $brHooks $f)) }
    foreach ($f in 'skills/bugs/scripts/bugs.py', 'skills/records/scripts/journal.py', 'skills/records/scripts/records.py', 'skills/mem/scripts/mem.py') { [IO.File]::Copy((Join-Path $hooks "../$f"), (Join-Path $brRoot ".claude/$f")) }
    [IO.File]::WriteAllText((Join-Path $brRoot '.claude/templates/framework-backlog.md'), "# Framework backlog`n")  # the retired template, as an older copy holds it
    function InBrackets([scriptblock]$Body) { $hooks = $brHooks; & $Body }
    function BrFeature([string]$Slug, [string]$Lines) { [IO.File]::WriteAllText((Join-Path $brWorkflow "features/$Slug.md"), "# $Slug`n`n- Status: Open`n- CP: 2`n- Size: M, Risk flag: no`n$Lines`n") }
    $bugRoot = $brRoot
    BugCli @('add') $bugFields | Out-Null
    BugCli @('round', 'BUG-0001', 'fix', '+3', '--note', 'test round') | Out-Null
    BrFeature 'past-cap' '- Rounds: review 4/3, QA 0/2, rework 0/6'
    $env:CLAUDE_PROJECT_DIR = $brRoot
    $r = InBrackets { DispatchR 'Bug: BUG-0001' }
    Check 'round-cap: brackets in the checkout path: a past-cap bug blocks' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 3/2') $true
    $r = InBrackets { Invoke-Hook 'session-start.ps1' @{} }
    Check 'session-start: ... and the status line prints' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 1 open \(1 High\+\); purge skipped, journal uncommitted\s*$') $true
    Check 'session-start: ... the memory line too' ($r.Out -match '(?m)^Memory: ' -and $r.Out -notmatch 'Memory: unavailable') $true
    Check 'session-start: ... an in-flight feature is listed' ($r.Out -match '(?m)^- past-cap - CP: 2') $true
    Check 'session-start: ... the records journals are created, the old template is not copied' ([IO.File]::Exists((Join-Path $brWorkflow 'features.jsonl')) -and -not [IO.File]::Exists((Join-Path $brWorkflow 'framework-backlog.md'))) $true
    Check 'session-start: ... the Records line prints' ($r.Out -match '(?m)^Records: backlog 0 open, ') $true
    Check 'session-start: ... and the feature file is named for migration' ($r.Out -match "(?m)^Records: not migrated - 1 feature file\(s\)") $true
    Check 'session-start: ... and the Python found is cached' ([IO.File]::Exists((Join-Path $brRoot '.memory/.state/python.txt'))) $true
    $r = InBrackets { DispatchR 'Feature: .workflow/features/past-cap.md' }
    Check 'round-cap: ... a past-cap feature blocks' ($r.Code -eq 2 -and $r.Out -match 'review 4/3') $true
    BrFeature 'no-rounds' ''
    $r = InBrackets { Invoke-Hook 'round-cap.ps1' @{ tool_name = 'Edit'; tool_input = @{ file_path = (Join-Path $brWorkflow 'features/no-rounds.md') } } @('-Mode', 'edit') }
    Check 'round-cap: ... an edit reads the feature file' ($r.Code -eq 2 -and $r.Out -match 'no-rounds' -and $r.Out -match 'no ''- Rounds:'' line') $true
    # The ledger: parked events, a brief read from a transcript, the registry, a corrupt ledger.db and the file moved aside.
    $brPending = Join-Path $brWorkflow 'rounds.pending-x.json'
    $brLedger = Join-Path $brWorkflow 'ledger.db'
    BrFeature 'parked' '- Rounds: review 3/3, QA 0/2, rework 0/6'
    [IO.File]::WriteAllText($brPending, '[{"key":"feature:parked","counter":"review","id":"round-9"}]')
    $r = InBrackets { DispatchR 'Feature: .workflow/features/parked.md' }
    Check 'round-cap: ... parked events count' ($r.Code -eq 2 -and $r.Out -match 'review 4/3') $true
    $brTranscript = Join-Path $brRoot 'agent-br.jsonl'
    [IO.File]::WriteAllText($brTranscript, (@{ type = 'user'; message = @{ role = 'user'; content = "Round: 1`nFeature: .workflow/features/parked.md" } } | ConvertTo-Json -Depth 5 -Compress))
    function BrCount([string]$Id) { InBrackets { Invoke-Hook 'round-cap.ps1' @{ session_id = 'br'; agent_type = 'code-reviewer'; agent_id = $Id; agent_transcript_path = $brTranscript; last_assistant_message = 'Verdict: Request changes' } @('-Mode', 'count') } }
    BrCount 'br1' | Out-Null
    $brView = Invoke-Records $brRoot @('ledger', 'get', '--json')
    Check 'round-cap: ... a transcript in the checkout charges its feature, and parked events merge' ($brView.State -eq 'Ok' -and @(($brView.Out | ConvertFrom-Json).'feature:parked'.review).Count -eq 2) $true
    Check 'round-cap: ... and the parked file is removed' ([IO.File]::Exists($brPending)) $false
    RecCli @('feature', 'add') '{"slug":"br-reg","size":"M"}' $brRoot | Out-Null
    RecCli @('feature', 'round', 'br-reg', 'review', '+4', '--note', 'test round') '' $brRoot | Out-Null
    $r = InBrackets { DispatchR 'Feature: .workflow/features/br-reg.md' }
    Check 'round-cap: ... a past-cap registered feature blocks' ($r.Code -eq 2 -and $r.Out -match 'feature br-reg: review 4/3') $true
    [IO.File]::WriteAllText($brLedger, '{ not a database')
    $r = InBrackets { DispatchR 'Feature: .workflow/features/past-cap.md' }
    Check 'round-cap: ... an unreadable ledger.db blocks' ($r.Code -eq 2 -and $r.Out -match 'unreadable') $true
    BrCount 'br2' | Out-Null
    Check 'round-cap: ... the next count moves it aside and starts a new one' (@([IO.Directory]::GetFiles($brWorkflow, 'ledger.corrupt-*.db')).Count -eq 1 -and [IO.File]::Exists($brLedger)) $true
    $r = InBrackets { DispatchR 'Explain the HUD' }
    Check 'round-cap: ... and the moved file keeps blocking' ($r.Code -eq 2 -and $r.Out -match 'unreadable ledger file') $true
    # The other hooks in the same checkout: each read a project file as absent.
    function BrLock([string]$Session, [string]$Mode) { InBrackets { Invoke-Hook 'editor-lock.ps1' @{ session_id = $Session; tool_input = @{ subagent_type = 'ui-engineer' } } @('-Mode', $Mode) } }
    $brLock = Join-Path $brWorkflow 'editor.lock'
    Check 'editor-lock: brackets in the checkout path: a holder takes the lock' ((BrLock 'A' 'acquire').Code -eq 0 -and [IO.File]::Exists($brLock)) $true
    $r = BrLock 'B' 'acquire'
    Check 'editor-lock: ... another session is refused' ($r.Code -eq 2 -and $r.Out -match 'held by another') $true
    BrLock 'A' 'clear' | Out-Null
    Check 'editor-lock: ... and clear removes the lock' ([IO.File]::Exists($brLock)) $false
    $brLane = Join-Path $brRoot 'lane'
    [void][IO.Directory]::CreateDirectory($brLane)
    [IO.File]::WriteAllText((Join-Path $brLane '.git'), "gitdir: C:/repo/.git/worktrees/lane`n")
    $r = InBrackets { Invoke-Hook 'editor-lock.ps1' @{ session_id = 'F'; cwd = $brLane; tool_input = @{ command = 'unity command script recompile' } } @('-Mode', 'check') }
    Check 'editor-lock: ... a lane worktree cannot drive the Editor' $r.Code 2
    [IO.Directory]::Delete($brLane, $true)
    $brCommit = @{ tool_name = 'Bash'; cwd = $brRoot; tool_input = @{ command = 'git commit -m x' } }
    [IO.File]::WriteAllText((Join-Path $brRoot 'Assets/A.cs'), "class A {}`n")
    git -C $brRoot add -- Assets/A.cs 2>&1 | Out-Null
    $r = InBrackets { Invoke-Hook 'pre-commit.ps1' $brCommit }
    Check 'pre-commit: ... an asset without .meta blocks' ($r.Code -eq 2 -and $r.Out -match 'asset without \.meta') $true
    [IO.File]::WriteAllText((Join-Path $brRoot 'Assets/A.cs.meta'), "guid: 1`n")
    git -C $brRoot add -- Assets/A.cs.meta 2>&1 | Out-Null
    $r = InBrackets { Invoke-Hook 'pre-commit.ps1' $brCommit }
    Check 'pre-commit: ... a .meta beside its asset is no orphan' ($r.Out -match 'orphan') $false
    git -C $brRoot reset -q 2>&1 | Out-Null
    [IO.File]::Delete((Join-Path $brRoot 'Assets/A.cs'))
    git -C $brRoot add -- Assets/A.cs.meta 2>&1 | Out-Null
    $r = InBrackets { Invoke-Hook 'pre-commit.ps1' $brCommit }
    Check 'pre-commit: ... an orphan .meta blocks' ($r.Code -eq 2 -and $r.Out -match 'orphan \.meta') $true
    git -C $brRoot reset -q 2>&1 | Out-Null
    [IO.File]::Delete((Join-Path $brRoot 'Assets/A.cs.meta'))
    [IO.File]::WriteAllText((Join-Path $brRoot 'CLAUDE.md'), "| Code search | xerj prefix ``brprefix`` |`n")
    $env:HOOK_TEST_XERJ = 'up'
    $r = InBrackets { Invoke-Hook 'session-start.ps1' @{} }
    Check 'session-start: ... the prefix in CLAUDE.md is read' ($r.Out -match 'Search: XERJ up, prefix brprefix') $true
    [void][IO.Directory]::CreateDirectory((Join-Path $brRoot '.claude/agents'))
    [IO.File]::WriteAllText((Join-Path $brRoot '.claude/agents/no-shell.md'), "---`nname: no-shell`ntools: Read, Grep`n---`n")
    $r = InBrackets { Invoke-Hook 'search-guard.ps1' @{ tool_name = 'Grep'; cwd = $brRoot; agent_type = 'no-shell'; tool_input = @{ pattern = 'Foo'; path = ''; output_mode = 'content' } } }
    Check 'search-guard: ... an agent with no shell keeps its Grep' ($r.Out -match '"permissionDecision":"deny"') $false
    $env:HOOK_TEST_XERJ = 'none'
    [void][IO.Directory]::CreateDirectory((Join-Path $brRoot '.claude/skills/verify-layer/scripts'))
    [IO.File]::WriteAllText((Join-Path $brRoot '.claude/skills/verify-layer/scripts/verify.ps1'), "'stub verifier: planted failure'; exit 1`n")
    $r = InBrackets { Invoke-Hook 'verify-on-edit.ps1' @{ tool_input = @{ file_path = (Join-Path $brRoot '.claude/rules/x.md') } } }
    Check 'verify-on-edit: ... the verifier runs' ($r.Code -eq 2 -and $r.Out -match 'stub verifier') $true
    Remove-Item Env:HOOK_TEST_XERJ
    $env:XERJ_URL = 'http://127.0.0.1:1'
    InBrackets { Invoke-Hook 'session-start.ps1' @{} } | Out-Null
    Check 'session-start: ... the XERJ probe result is cached' ([IO.File]::Exists((Join-Path $brRoot '.memory/.state/xerj.json'))) $true
    Remove-Item Env:XERJ_URL
    $env:HOOK_TEST_XERJ = 'none'

    # The secret gates in a checkout whose path git's stdout or -Path would lose, code page 437 pinned above, from a main
    # checkout and a linked worktree. Raw UTF-8 on stdin, as Claude Code sends it.
    foreach ($gateName in 'Gate [v2]', "Gate $viName") {
        $gate = Join-Path $tmp $gateName
        New-Repo $gate
        $gateGit = @('-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'core.autocrlf=false')
        [IO.File]::WriteAllText((Join-Path $gate 'base.txt'), "base`n")
        git -C $gate @gateGit add base.txt 2>&1 | Out-Null
        git -C $gate @gateGit commit -q -m 'base' 2>&1 | Out-Null
        git -C $gate remote add origin https://example.test/configured.git 2>&1 | Out-Null
        $gateLinked = Join-Path $tmp "$gateName linked"
        git -C $gate worktree add -q -b linked-branch $gateLinked 2>&1 | Out-Null
        $gateAscii = $gateName -replace '[^\x20-\x7e]', '?'
        foreach ($c in @(@('main checkout', $gate), @('linked worktree', $gateLinked))) {
            $where = "$gateAscii, $($c[0])"
            $at = $c[1]
            $env:CLAUDE_PROJECT_DIR = $at
            [IO.File]::WriteAllText((Join-Path $at 'Key.txt'), "k = `"$fakeKey`"`n")
            git -C $at @gateGit add -- Key.txt 2>&1 | Out-Null
            $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $at; tool_input = @{ command = 'git commit -m x' } }
            Check "secret gate, ${where}: a staged key blocks a commit from the session cwd" ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
            $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $tmp; tool_input = @{ command = "git -C `"$at`" commit -m x" } }
            Check "secret gate, ${where}: ... and through git -C" ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
            $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $tmp; tool_input = @{ command = "cd `"$at`" && git commit -m x" } }
            Check "secret gate, ${where}: ... and after a cd" ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
            git -C $at @gateGit reset -q 2>&1 | Out-Null
            $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $at; tool_input = @{ command = 'git push https://example.test/other.git' } }
            Check "secret gate, ${where}: a push to a URL is checked" ($r.Code -eq 2 -and $r.Out -match 'not a configured remote') $true
            $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $tmp; tool_input = @{ command = "git -C `"$at`" push https://example.test/other.git" } }
            Check "secret gate, ${where}: ... and through git -C" ($r.Code -eq 2 -and $r.Out -match 'not a configured remote') $true
            Check "secret gate, ${where}: a clean push to the configured remote passes" (Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $at; tool_input = @{ command = 'git push origin' } }).Code 0
            git -C $at @gateGit add -- Key.txt 2>&1 | Out-Null
            git -C $at @gateGit commit -q -m 'key' 2>&1 | Out-Null
            $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $at; tool_input = @{ command = 'git push origin' } }
            Check "secret gate, ${where}: a committed key blocks the push" ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
            git -C $at @gateGit reset -q --hard HEAD~1 2>&1 | Out-Null
        }
    }
    # A root git cannot name inside a real repository blocks. No repository at all stays a pass: the command cannot run.
    $gate = Join-Path $tmp 'Gate [v2]'
    $env:CLAUDE_PROJECT_DIR = $gate
    $gatePayload = @{ tool_name = 'Bash'; cwd = $gate; tool_input = @{ command = 'git commit -m x' } }
    $gatePush = @{ tool_name = 'Bash'; cwd = $gate; tool_input = @{ command = 'git push https://example.test/other.git' } }
    $env:GIT_DIR = Join-Path $tmp 'no-such-git-dir'
    $r = Invoke-HookUtf8 'pre-commit.ps1' $gatePayload
    Check 'secret gate: git refusing inside a real repository blocks a commit' ($r.Code -eq 2 -and $r.Out -match 'cannot name its root') $true
    $r = Invoke-HookUtf8 'pre-push.ps1' $gatePush
    Check 'secret gate: ... and a push' ($r.Code -eq 2 -and $r.Out -match 'cannot name its root') $true
    Remove-Item Env:GIT_DIR
    $env:PATH = $noPyDir
    $r = Invoke-HookUtf8 'pre-commit.ps1' $gatePayload
    $env:PATH = $savedPath
    Check 'secret gate: no git on PATH inside a real repository blocks' ($r.Code -eq 2 -and $r.Out -match 'cannot name its root') $true
    $gateNone = Join-Path $tmp 'Gate None'
    [void][IO.Directory]::CreateDirectory($gateNone)
    Check 'secret gate: no repository at all passes a commit' (Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gateNone; tool_input = @{ command = 'git commit -m x' } }).Code 0
    Check 'secret gate: ... and a push' (Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gateNone; tool_input = @{ command = 'git push origin' } }).Code 0
    [void][IO.Directory]::CreateDirectory((Join-Path $gateNone '.git'))
    Check 'secret gate: ... and so does an empty .git folder, which git does not read as a repository' (Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gateNone; tool_input = @{ command = 'git commit -m x' } }).Code 0

    # gate-forms-start
    # The closed list of commit and push forms, with real keys in real repositories. {A} is the repo, {V} the verb.
    $gfProject = $env:CLAUDE_PROJECT_DIR
    $gf = Join-Path $tmp 'GateForms'  # no space: two rows below spell the path unquoted, which is what they test
    $gfNone = Join-Path $gf 'none'
    [void][IO.Directory]::CreateDirectory($gfNone)
    $env:CLAUDE_PROJECT_DIR = $gf
    function GfGit { git @args 2>&1 | Out-Null }
    function GfRepo([string]$Name) {
        $p = Join-Path $gf $Name
        git init -q -b main $p 2>&1 | Out-Null
        GfGit -C $p config user.name t
        GfGit -C $p config user.email t@example.com
        GfGit -C $p config core.autocrlf false
        [IO.File]::WriteAllText((Join-Path $p 'base.txt'), "base`n")
        GfGit -C $p add base.txt
        GfGit -C $p commit -q -m base
        return $p
    }
    $gfApp = GfRepo 'app'
    [void][IO.Directory]::CreateDirectory((Join-Path $gfApp 'sub'))
    [IO.File]::WriteAllText((Join-Path $gfApp 'sub/keep.txt'), "x`n")
    $gfSecret = "k = `"$fakeKey`"`n"
    [IO.File]::WriteAllText((Join-Path $gfApp 'Committed.txt'), $gfSecret)
    GfGit -C $gfApp add Committed.txt
    GfGit -C $gfApp commit -q -m key
    [IO.File]::WriteAllText((Join-Path $gfApp 'Key.txt'), $gfSecret)
    GfGit -C $gfApp add Key.txt
    $gfClean = GfRepo 'clean'
    # The same key, in a repository whose path holds a space: quotes inside a wrapper's quoted script.
    $gfSp = GfRepo 'App Space'
    [IO.File]::WriteAllText((Join-Path $gfSp 'Committed.txt'), $gfSecret)
    GfGit -C $gfSp add Committed.txt
    GfGit -C $gfSp commit -q -m key
    [IO.File]::WriteAllText((Join-Path $gfSp 'Key.txt'), $gfSecret)
    GfGit -C $gfSp add Key.txt
    $gfS = $gfSp -replace '\\', '/'
    # The same key, in a folder named like a wrapper: an argument of git, not a program.
    $gfSrc = GfRepo 'source'
    [IO.File]::WriteAllText((Join-Path $gfSrc 'Committed.txt'), $gfSecret)
    GfGit -C $gfSrc add Committed.txt
    GfGit -C $gfSrc commit -q -m key
    [IO.File]::WriteAllText((Join-Path $gfSrc 'Key.txt'), $gfSecret)
    GfGit -C $gfSrc add Key.txt
    $gfA = $gfApp -replace '\\', '/'
    $gfRefuse = 'Re-run it in a simple form'
    $gfGates = @(@('pre-commit.ps1', 'commit -m x', 'secret in Key\.txt'), @('pre-push.ps1', 'push', 'secret in Committed\.txt'))
    $gfBoth = 'Bash', 'PowerShell'
    # Kind, tools, cwd, command. refuse: blocked with the way to re-run it. scan: blocked by the key, so the right repo was read.
    $gfRows = @(
        @('refuse', $gfBoth, $gf, 'git --git-dir="{A}/.git" --work-tree="{A}" {V}'),
        @('refuse', $gfBoth, $gf, 'git --git-dir "{A}/.git" {V}'),
        @('refuse', $gfBoth, $gf, 'git --work-tree="{A}" {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_DIR="{A}/.git" GIT_WORK_TREE="{A}" git {V}'),
        @('refuse', @('Bash'), $gf, 'env GIT_DIR="{A}/.git" git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_INDEX_FILE=x git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_COMMON_DIR=x git {V}'),
        @('refuse', @('PowerShell'), $gf, '$env:GIT_DIR=''{A}/.git''; git {V}'),
        @('refuse', @('PowerShell'), $gf, '$env:GIT_WORK_TREE = ''{A}''; git {V}'),
        @('refuse', $gfBoth, $gf, 'git -C none -C ../app {V}'),
        @('refuse', $gfBoth, $gf, 'cd app && git -C sub {V}'),
        @('refuse', $gfBoth, $gfNone, 'cd .. && cd app && git {V}'),
        @('refuse', $gfBoth, $gf, 'git -C ~/repo {V}'),
        @('refuse', $gfBoth, $gf, 'git -C "$R" {V}'),
        @('refuse', $gfBoth, $gf, 'cd $R && git {V}'),
        @('refuse', $gfBoth, $gf, 'git -C "%R%" {V}'),
        @('refuse', @('Bash'), $gf, 'git -C `pwd` {V}'),
        @('refuse', $gfBoth, $gf, 'git -C $(pwd) {V}'),
        @('refuse', $gfBoth, $gf, 'git -C app {V} && git -C clean {V}'),
        @('refuse', $gfBoth, $gf, 'pushd app && git {V}'),
        @('refuse', @('PowerShell'), $gf, 'Push-Location app; git {V}'),
        @('refuse', $gfBoth, $gf, 'true && cd app && git {V}'),
        @('refuse', $gfBoth, $gf, 'cd /d D:\x && git {V}'),
        @('refuse', $gfBoth, $gf, 'git -C missing {V}'),
        @('refuse', $gfBoth, $gf, 'cd missing && git {V}'),
        @('refuse', $gfBoth, $gf, 'cd app; git {V}'),
        @('refuse', @('Bash'), $gf, 'Set-Location app; git {V}'),
        @('refuse', @('Bash'), $gf, 'Set-Location -LiteralPath app; git {V}'),
        @('refuse', $gfBoth, $gf, 'sh -c "git {V}"'),
        @('refuse', $gfBoth, $gf, 'eval "git {V}"'),
        @('refuse', $gfBoth, $gf, 'echo x | xargs git {V}'),
        @('refuse', $gfBoth, $gf, 'echo "$(git -C app {V})"'),
        @('refuse', $gfBoth, $gf, '(git -C app {V})'),
        @('refuse', $gfBoth, $gf, 'git -C app status; git -C app {V}'),
        @('refuse', $gfBoth, $gf, '$git {V}'),
        @('refuse', $gfBoth, $gf, 'git --no-pager -C app {V}'),
        @('refuse', @('Bash'), $gf, 'git {Q}'),
        @('refuse', $gfBoth, $gf, 'cat f.txt && git -C app {V}'),
        @('refuse', @('Bash'), $gf, 'git -C {B} {V}'),
        @('refuse', @('PowerShell'), $gf, 'git -C /{D} {V}'),
        # A wrapper whose script quotes a path, and a wrapper that is not the first word.
        @('refuse', $gfBoth, $gf, 'bash -c "git -C ''{S}'' {V}"'),
        @('refuse', $gfBoth, $gf, 'sh -c "git -C ''{S}'' {V}"'),
        @('refuse', $gfBoth, $gf, 'eval "git -C ''{S}'' {V}"'),
        @('refuse', $gfBoth, $gf, 'iex "git -C ''{S}'' {V}"'),
        @('refuse', $gfBoth, $gf, 'powershell -c "git -C ''{S}'' {V}"'),
        @('refuse', $gfBoth, $gf, 'timeout 60 bash -c "git -C app {V}"'),
        @('refuse', $gfBoth, $gf, 'env bash -c "git -C app {V}"'),
        @('refuse', @('Bash'), $gf, 'FOO=1 bash -c "git -C app {V}"'),
        @('refuse', $gfBoth, $gf, 'nohup bash -c "git -C app {V}"'),
        @('refuse', @('Bash'), $gf, '{ bash -c "git -C app {V}"; }'),
        @('refuse', $gfBoth, $gf, 'python -c "import os; os.system(''git -C app {V}'')"'),
        @('refuse', $gfBoth, $gf, 'python3 -c "import os; os.system(''git -C app {V}'')"'),
        @('refuse', $gfBoth, $gf, 'py -3 -c "import os; os.system(''git -C app {V}'')"'),
        @('refuse', $gfBoth, $gf, 'node -e "require(''child_process'').execSync(''git -C app {V}'')"'),
        @('refuse', $gfBoth, $gf, 'perl -e "system(''git -C app {V}'')"'),
        @('refuse', $gfBoth, $gf, 'ruby -e "system(''git -C app {V}'')"'),
        # Only the prompt switches the skills print come before git, and none of them moves the repository.
        @('refuse', @('Bash'), $gf, 'GIT_DIR=x git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_TERMINAL_PROMPT=0 GIT_DIR=x git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_WORK_TREE=x GIT_TERMINAL_PROMPT=0 git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_TERMINAL_PROMPT=0 GIT_INDEX_FILE=x git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_TERMINAL_PROMPT=0 GIT_COMMON_DIR=x git {V}'),
        @('refuse', @('Bash'), $gf, 'FOO=1 git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_TERMINAL_PROMPT=$(pwd) git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_TERMINAL_PROMPT=$X git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_SSH_COMMAND=ssh git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_SSH_COMMAND=''ssh -o ProxyCommand=x'' git {V}'),
        @('refuse', @('PowerShell'), $gf, 'GIT_TERMINAL_PROMPT=0 git {V}'),
        @('refuse', @('PowerShell'), $gf, '$env:FOO = ''1''; git {V}'),
        @('refuse', @('PowerShell'), $gf, '$env:GIT_TERMINAL_PROMPT = $x; git {V}'),
        @('refuse', @('PowerShell'), $gf, '$env:GIT_TERMINAL_PROMPT = 0; git {V}'),
        @('refuse', @('PowerShell'), $gf, '$env:GIT_SSH_COMMAND = ''ssh''; git {V}'),
        @('refuse', @('Bash'), $gf, '$env:GIT_TERMINAL_PROMPT = ''0''; git {V}'),
        @('refuse', @('Bash'), $gf, 'GIT_EDITOR=./x.sh git {V}'),
        @('refuse', @('PowerShell'), $gf, '$env:GIT_EDITOR = ''./x.sh''; git {V}'),
        @('refuse', @('Bash'), $gf, 'FOO=1 git -C source {V}'),
        @('refuse', $gfBoth, $gf, 'git -C app {V} && bash -c "git -C app push"'),
        @('refuse', $gfBoth, $gf, 'git -C app {V} && bash -c "git -C app commit -m y"'),
        @('refuse', @('Bash'), $gf, ('git -C app {V} && bash <<''EOF''' + "`n" + 'git -C app {V}' + "`n" + 'EOF')),
        @('refuse', $gfBoth, $gf, 'git -C app {V}; echo "git -C app {V}" | bash'),
        @('scan', @('Bash'), $gf, 'GIT_TERMINAL_PROMPT=0 git -C source {V}'),
        @('scan', $gfBoth, $gf, 'git -C source {V}'),
        @('scan', $gfBoth, $gfApp, 'git {V} && npm start'),
        @('scan', $gfBoth, $gfApp, 'git {V} && ls docs/source'),
        @('scan', @('Bash'), $gfApp, 'GIT_TERMINAL_PROMPT=0 git {V} && npm start'),
        @('scan', @('Bash'), $gfApp, 'GIT_TERMINAL_PROMPT=0 git {V}'),
        @('scan', @('Bash'), $gf, 'GIT_TERMINAL_PROMPT=0 git -C app {V}'),
        @('scan', @('Bash'), $gf, 'cd app && GCM_INTERACTIVE=never git {V}'),
        @('scan', @('Bash'), $gfApp, 'GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_SSH_COMMAND=''ssh -o BatchMode=yes'' GIT_EDITOR=true git {V}'),
        @('scan', @('PowerShell'), $gfApp, '$env:GIT_TERMINAL_PROMPT = ''0''; git {V}'),
        @('scan', @('PowerShell'), $gfApp, '$env:GIT_SSH_COMMAND = ''ssh -o BatchMode=yes''; $env:GCM_INTERACTIVE = "never"; git {V}'),
        @('scan', $gfBoth, $gfApp, 'git {V}'),
        @('scan', $gfBoth, $gf, 'git -C app {V}'),
        @('scan', $gfBoth, $gf, 'git -C "{A}" {V}'),
        @('scan', $gfBoth, $gf, 'git -C "{A}" -c user.name=t {V}'),
        @('scan', $gfBoth, $gf, 'cd app && git {V}'),
        @('scan', $gfBoth, $gf, 'cd "{A}" && git {V}'),
        @('scan', $gfBoth, $gfNone, 'cd ../app && git {V}'),
        @('scan', $gfBoth, $gfClean, 'cd "{A}" && git -C "{A}" {V}'),
        @('scan', $gfBoth, $gfApp, ('echo "git -C ' + $gfClean.Replace('\', '/') + ' commit"; git {V}')),
        @('scan', @('PowerShell'), $gf, 'Set-Location -LiteralPath app; git {V}'),
        @('scan', @('PowerShell'), $gf, 'Set-Location app; git {V}'),
        @('scan', @('Bash'), $gf, 'git -C /{D} {V}'),
        @('scan', @('PowerShell'), $gf, 'git -C {B} {V}'),
        @('scan', @('Bash'), $gf, ('echo @''' + "`n" + '''; git -C app {V}; echo ''' + "`n" + '''@'))
    )
    $gfDriveless = $gfA.Substring(0, 1).ToLowerInvariant() + $gfA.Substring(2)
    foreach ($g in $gfGates) {
        foreach ($row in $gfRows) {
            foreach ($t in $row[1]) {
                $c = $row[3].Replace('{A}', $gfA).Replace('{V}', $g[1]).Replace('{B}', $gfApp).Replace('{D}', $gfDriveless).Replace('{S}', $gfS).Replace('{Q}', ($g[1] -replace '^(\w+)', '"$1"'))
                $r = Invoke-HookUtf8 $g[0] @{ tool_name = $t; cwd = $row[2]; tool_input = @{ command = $c } }
                $want = if ($row[0] -eq 'refuse') { $gfRefuse } else { $g[2] }
                $shown = ($c -replace [regex]::Escape($gfApp), '<app>' -replace [regex]::Escape($gfA), '<app>' -replace [regex]::Escape($gfS), '<space>' -replace "`n", ' ')
                Check "gate form, $($g[0]), $t, $($row[0]): $shown" ($r.Code -eq 2 -and $r.Out -match $want) $true
            }
        }
    }
    # PowerShell's Set-Location reads [v2] as a wildcard, so it may land elsewhere; -LiteralPath and Bash's quoted cd do not.
    $gfBr = GfRepo 'App [v2]'
    [IO.File]::WriteAllText((Join-Path $gfBr 'Key.txt'), $gfSecret)
    GfGit -C $gfBr add Key.txt
    foreach ($row in @(@('PowerShell', 'Set-Location "App [v2]"; git commit -m x', $gfRefuse), @('PowerShell', 'cd "App [v2]" && git commit -m x', $gfRefuse),
            @('PowerShell', 'Set-Location -LiteralPath "App [v2]"; git commit -m x', 'secret in Key\.txt'), @('Bash', 'cd "App [v2]" && git commit -m x', 'secret in Key\.txt'),
            @('Bash', 'cd App\ [v2] && git commit -m x', $gfRefuse), @('Bash', 'git -C "App [v2]" commit -m x', 'secret in Key\.txt'))) {
        $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = $row[0]; cwd = $gf; tool_input = @{ command = $row[1] } }
        Check "gate form, brackets, $($row[0]): $($row[1])" ($r.Code -eq 2 -and $r.Out -match $row[2]) $true
    }
    # Text is not a command, and an unparsable command that may hold one is refused.
    foreach ($c in @('echo "git commit -m x"', "echo 'git -C elsewhere commit'", 'git log --grep "git commit"', "cat <<'EOF'`ngit commit -m x`nEOF", 'git stash push -m x', 'git -c commit.gpgsign=false log -1')) {
        $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = $c } }
        Check "gate form, text is not a commit: $($c -replace "`n", ' ')" $r.Code 0
    }
    foreach ($c in @('echo "git push"', 'git stash push', "cat <<'EOF'`ngit push`nEOF", 'git commit -m "never git push here"')) {
        $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = $c } }
        Check "gate form, text is not a push: $($c -replace "`n", ' ')" $r.Code 0
    }
    foreach ($row in @(@('Bash', 'git commit -m "unterminated', 'cannot be parsed'), @('Bash', "git commit -F - <<'EOF'`nbody with no end", 'cannot be parsed'),
            @('Bash', "git commit -F - <<EOF`n`$(git push)`nEOF", 'cannot be parsed'), @('PowerShell', "`$m = @`"`n`$(git commit -m y)`n`"@`ngit commit -m x", 'cannot be parsed'),
            @('Bash', 'git commit -m "x" )', 'cannot be parsed'), @('PowerShell', "git commit -F - <<'EOF'`nbody`nEOF", 'secret in Key\.txt'))) {
        $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = $row[0]; cwd = $gfApp; tool_input = @{ command = $row[1] } }
        Check "gate form, unparsable, $($row[0]): $($row[1] -replace "`n", ' ')" ($r.Code -eq 2 -and $r.Out -match $row[2]) $true
    }
    # The rest of a heredoc's first line is commands, not body.
    $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gfClean; tool_input = @{ command = "git commit -F - <<'EOF' && git -C `"$gfA`" commit -m y`nbody`nEOF" } }
    Check 'gate form: a second commit on the heredoc line is seen' ($r.Code -eq 2 -and $r.Out -match 'two commit or push') $true
    $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gfClean; tool_input = @{ command = "git push origin main <<EOF --force`nbody`nEOF" } }
    Check 'gate form: a force on the heredoc line is seen' ($r.Code -eq 2 -and $r.Out -match 'blast radius 3') $true
    # Naming a wrapper is not running one.
    $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = 'git commit -m "bash -c"' } }
    Check 'gate form, wrapper as text: git commit -m "bash -c" reaches the key' ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
    $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = "git commit -F - <<'EOF'`nbash -c `"git commit -m x`"; python -c x`nEOF" } }
    Check 'gate form, wrapper as text: a commit heredoc body naming them reaches the key' ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
    foreach ($g in @(@('pre-commit.ps1', 'commit -m x'), @('pre-push.ps1', 'push'))) {
        foreach ($c in @("cat <<'EOF'`nbash -c `"git $($g[1])`"`nEOF", "cat <<'EOF'`npython -c x; git $($g[1])`nEOF", "echo `"bash -c 'git $($g[1])'`"")) {
            $r = Invoke-HookUtf8 $g[0] @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = $c } }
            Check "gate form, wrapper as text, $($g[0]): $($c -replace "`n", ' ')" $r.Code 0
        }
        # A path or printed text that happens to be a wrapper's name, before the real call.
        foreach ($c in @("cd source && git $($g[1])", "echo bash; git $($g[1])")) {
            [void][IO.Directory]::CreateDirectory((Join-Path $gfClean 'source'))
            $r = Invoke-HookUtf8 $g[0] @{ tool_name = 'Bash'; cwd = $gfClean; tool_input = @{ command = $c } }
            Check "gate form, wrapper as a word, $($g[0]): $c" $r.Code 0
        }
        # The parser saw no call, the text still holds one: refused, alias or not.
        foreach ($c in @("C:\Git\bin\bash.exe -c `"git $($g[1])`"", "echo git $($g[1])")) {
            $r = Invoke-HookUtf8 $g[0] @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = $c } }
            Check "gate form, Kind None with a call in the text, $($g[0]): $c" ($r.Code -eq 2 -and $r.Out -match 'cannot read') $true
        }
    }
    $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = 'git commit -m "bash -c"' } }
    Check 'gate form, wrapper as text: git commit -m "bash -c" is no push' $r.Code 0
    $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = 'git commit -m "bash -c x; git push"' } }
    Check 'gate form, wrapper as text: a message naming bash -c and git push is no push' $r.Code 0
    # A wrapper's name as an argument of the call, or in a statement after it, is not a wrapper.
    foreach ($row in @(@('pre-push.ps1', 'GIT_TERMINAL_PROMPT=0 git push origin feature/start'), @('pre-push.ps1', 'git push origin feature/start'),
            @('pre-push.ps1', 'git push && npm start'), @('pre-commit.ps1', 'git commit -m x && ls docs/source'),
            @('pre-commit.ps1', 'GIT_EDITOR=true git commit --amend -m source'), @('pre-commit.ps1', 'GIT_TERMINAL_PROMPT=0 git commit -m start'))) {
        $r = Invoke-HookUtf8 $row[0] @{ tool_name = 'Bash'; cwd = $gfClean; tool_input = @{ command = $row[1] } }
        Check "gate form, wrapper as an argument, $($row[0]): $($row[1])" $r.Code 0
    }
    foreach ($g in 'pre-commit.ps1', 'pre-push.ps1') {
        $r = Invoke-HookUtf8 $g @{ tool_name = 'Bash'; cwd = $gfClean; tool_input = @{ command = 'git commit -m x && bash -c "git push"' } }
        Check "gate form, wrapper after the call, ${g}: git commit -m x && bash -c `"git push`"" ($r.Code -eq 2 -and $r.Out -match $gfRefuse) $true
    }
    # git's dashed program (git-commit, git-push): a call wherever it may run; a text tool's pattern, or a folder in a path, is text.
    foreach ($g in $gfGates) {
        $n = $g[1] -replace ' .*$', ''
        foreach ($row in @(@('PowerShell', "Select-String -Path .claude/skills/verify-layer/scripts/verify.ps1 -Pattern 'git-$n' | ForEach-Object Line"),
                @('PowerShell', "pwsh -NoProfile -File .claude/skills/verify-layer/scripts/verify.ps1 -File .claude/skills/git-$n/SKILL.md"),
                @('Bash', "pwsh -NoProfile -File .claude/skills/verify-layer/scripts/verify.ps1 -File .claude/skills/git-$n/SKILL.md"),
                @('PowerShell', "(Get-Content .claude/rules/core.md)[36]; Select-String -Path .claude/rules/core.md -Pattern 'git-$n'"),
                @('PowerShell', "Get-Content .claude/skills/git-$n/SKILL.md"), @('PowerShell', "Get-Content .claude\skills\git-$n\SKILL.md"),
                @('PowerShell', "Get-ChildItem .claude/skills/git-$n"), @('Bash', "ls .claude/skills/git-$n"), @('Bash', "grep -rn git-$n .claude"),
                @('Bash', "LC_ALL=C grep -rn git-$n .claude"), @('Bash', "cat .claude/skills/git-$n/x.md"), @('Bash', "rg 'git-$n' .claude"))) {
            $r = Invoke-HookUtf8 $g[0] @{ tool_name = $row[0]; cwd = $gfApp; tool_input = @{ command = $row[1] } }
            Check "gate form, dashed name as text, $($g[0]), $($row[0]): $($row[1])" $r.Code 0
        }
        foreach ($row in @(@('Bash', "/usr/lib/git-core/git-$n -m x"), @('Bash', "git-$n -m x"), @('PowerShell', "git-$n -m x"),
                @('Bash', "timeout 60 git-$n -m x"), @('Bash', "timeout -s KILL 60 git-$n -m x"), @('Bash', "env A=1 git-$n -m x"), @('Bash', "A=1 git-$n -m x"),
                @('PowerShell', "& 'C:/Program Files/Git/mingw64/libexec/git-core/git-$n.exe' -m x"), @('Bash', "xargs git-$n"), @('Bash', "echo x | xargs git-$n"),
                @('Bash', "sudo -u root git-$n -m x"), @('Bash', "winpty git-$n -m x"), @('Bash', "find . -exec git-$n -m x \;"), @('Bash', "rg --pre git-$n x ."),
                @('Bash', "/usr/bin/grep git-$n x"), @('Bash', "if git-$n -m x; then echo ok; fi"), @('Bash', "{ git-$n -m x; }"), @('Bash', "! git-$n -m x"),
                @('PowerShell', "ForEach-Object { git-$n -m x }"), @('PowerShell', "Invoke-Command -ScriptBlock { git-$n -m x }"),
                @('PowerShell', "Select-String -Path x -Pattern (git-$n -m x)"), @('Bash', "grep x `$(git-$n -m x)"), @('Bash', "grep -rn git-$n .claude && git-$n -m x"),
                @('Bash', "grep git-$n x | sh"), @('Bash', "bash -c 'git-$n -m x'"), @('Bash', "bash -c 'git-$n\`n -m x'"), @('Bash', "bash -c `"git $n -m x`""),
                @('PowerShell', "pwsh -Command `"git $n -m x`""), @('Bash', "bash -c `"git $n -m x`" .claude/skills/git-$n/x"))) {
            $r = Invoke-HookUtf8 $g[0] @{ tool_name = $row[0]; cwd = $gfApp; tool_input = @{ command = $row[1] } }
            Check "gate form, dashed name as a call, $($g[0]), $($row[0]): $($row[1] -replace "`n", ' ')" ($r.Code -eq 2 -and $r.Out -match $gfRefuse) $true
        }
        foreach ($t in $gfBoth) {
            foreach ($c in @("git $($g[1])", "git $($g[1]) && cat .claude/skills/git-$n/SKILL.md")) {
                $r = Invoke-HookUtf8 $g[0] @{ tool_name = $t; cwd = $gfApp; tool_input = @{ command = $c } }
                Check "gate form, dashed name as text, $($g[0]), ${t}: $c is still scanned" ($r.Code -eq 2 -and $r.Out -match $g[2]) $true
            }
        }
    }
    foreach ($t in $gfBoth) {
        $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = $t; cwd = $gfApp; tool_input = @{ command = 'git commit -F .claude/skills/git-commit/msg.txt' } }
        Check "gate form, dashed name as text, ${t}: git commit -F .claude/skills/git-commit/msg.txt is still scanned" ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
    }
    # A staging option in any abbreviation git takes, as the full spelling is.
    foreach ($o in '--pathspec-fr=list.txt', '--pathspec-from-file=list.txt', '--inter', '--patc', '--inc', '--o', '--al', '--all', '--only') {
        $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gfClean; tool_input = @{ command = "git commit $o -m x" } }
        $want = if ($o -eq '--al') { 0 } else { 2 }  # ambiguous: git itself refuses --al
        Check "gate form, staging abbreviation: git commit $o -m x" $r.Code $want
        if ($want -eq 2) { Check "gate form, staging abbreviation: ... says why: $o" ($r.Out -match 'stages as it commits') $true }
    }
    foreach ($o in '--allow-empty', '--amend', '--no-verify', '--porcelain') {
        $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gfClean; tool_input = @{ command = "git commit $o -m x" } }
        Check "gate form, staging abbreviation: $o does not stage" $r.Code 0
    }

    # Aliases. settings.json runs pre-commit only when "commit" is in the text, so git-guard is the line `git ci` meets.
    $gfOk = GfRepo 'ok'
    GfGit -C $gfOk config alias.ci 'commit'
    GfGit -C $gfOk config alias.sci '!git commit -m x'
    GfGit -C $gfOk config alias.pp 'push'
    GfGit -C $gfOk config alias.st 'status'
    foreach ($row in @(@('git-guard.ps1', 'git ci -m x'), @('git-guard.ps1', 'git sci'), @('git-guard.ps1', 'git pp origin main'), @('pre-commit.ps1', 'git ci -m commit'), @('pre-push.ps1', 'git pp push'))) {
        $r = Invoke-HookUtf8 $row[0] @{ tool_name = 'Bash'; cwd = $gfOk; tool_input = @{ command = $row[1] } }
        Check "gate form, alias, $($row[0]): $($row[1])" ($r.Code -eq 2 -and $r.Out -match 'through an alias') $true
    }
    Check 'gate form, alias: a harmless alias passes the guard' (Invoke-HookUtf8 'git-guard.ps1' @{ tool_name = 'Bash'; cwd = $gfOk; tool_input = @{ command = 'git st' } }).Code 0
    GfGit -C $gfOk config alias.push 'status'
    $r = Invoke-HookUtf8 'git-guard.ps1' @{ tool_name = 'Bash'; cwd = $gfOk; tool_input = @{ command = 'git push --force origin main' } }
    Check 'gate form, alias: git ignores an alias named push, so a force push is still one' $r.Code 2
    GfGit -C $gfOk config --unset alias.push

    # Must allow: real commits and pushes landing, each spelled as the skill or the shell's own default writes it.
    $gfExec = [string](git --exec-path)
    $gfBash = Join-Path $gfExec '../../../bin/bash.exe'
    if (-not [IO.File]::Exists($gfBash)) { $gfBash = $null; Write-Output 'SKIP  gate form: no Git Bash beside git, so the Bash commands do not run for real' }
    $gfScripts = Join-Path $tmp 'gf-scripts'
    [void][IO.Directory]::CreateDirectory($gfScripts)
    function GfRun([string]$Tool, [string]$Cwd, [string]$Command) {
        $ext = if ($Tool -eq 'Bash') { '.sh' } else { '.ps1' }
        $file = Join-Path $gfScripts ([guid]::NewGuid().ToString('N') + $ext)
        [IO.File]::WriteAllText($file, $Command + "`n", (New-Object Text.UTF8Encoding $false))
        $psi = New-Object Diagnostics.ProcessStartInfo
        if ($Tool -eq 'Bash') { $psi.FileName = $gfBash; $psi.Arguments = ConvertTo-NativeArg $file }
        else { $psi.FileName = $shell; $psi.Arguments = (@('-NoProfile', '-NonInteractive', '-File', $file) | ForEach-Object { ConvertTo-NativeArg $_ }) -join ' ' }
        $psi.WorkingDirectory = $Cwd
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
        $p.WaitForExit()
        [void]$o.GetAwaiter().GetResult(); [void]$e.GetAwaiter().GetResult()
    }
    # Windows PowerShell has no &&: that command is a parse error there and runs nothing, so only the gate's verdict is checked.
    function GfRunnable([string]$Tool, [string]$Command) {
        if ($Tool -eq 'Bash') { return [bool]$gfBash }
        return -not ($Command -match '&&' -and $PSVersionTable.PSVersion.Major -lt 7)
    }
    $gfN = 0
    function GfStage([string]$Repo) {
        $script:gfN++
        $f = "file$($script:gfN).txt"
        [IO.File]::WriteAllText((Join-Path $Repo $f), "clean $($script:gfN)`n")
        GfGit -C $Repo add -- $f
    }
    function GfAllowCommit([string]$Tool, [string]$Cwd, [string]$Repo, [string]$Command, [string]$Label) {
        GfStage $Repo
        $before = [string](git -C $Repo rev-parse HEAD)
        $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = $Tool; cwd = $Cwd; tool_input = @{ command = $Command } }
        Check "gate form, allow, ${Tool}: $Label" $r.Code 0
        if (-not (GfRunnable $Tool $Command)) { GfGit -C $Repo reset -q; return }
        GfRun $Tool $Cwd $Command
        Check "gate form, allow, ${Tool}: ... and the commit lands: $Label" ([string](git -C $Repo rev-parse HEAD) -ne $before) $true
        Check "gate form, allow, ${Tool}: ... with nothing left staged: $Label" (-not (git -C $Repo diff --cached --name-only)) $true
    }
    $gfSubDir = Join-Path $gfOk 'sub'
    [void][IO.Directory]::CreateDirectory($gfSubDir)
    $gfWt = Join-Path $gf 'ok linked'
    GfGit -C $gfOk worktree add -q -b linked $gfWt
    $gfO = $gfOk -replace '\\', '/'
    $gfW = $gfWt -replace '\\', '/'
    GfAllowCommit 'Bash' $gfOk $gfOk "git commit -F - <<'EOF'`nSubject`n`nBody says cd x && git push, and git -C y commit.`nEOF" 'git commit -F - <<EOF, a body naming cd x and git push'
    GfAllowCommit 'Bash' $gfOk $gfOk "git commit -m `"`$(cat <<'EOF'`nSubject`n`nIt's the body: cd x && git push.`nEOF`n)`"" 'git commit -m "$(cat <<EOF ...)"'
    GfAllowCommit 'PowerShell' $gfOk $gfOk "`$msg = @'`nSubject`n`nBody says cd x; git push.`n'@`n`$msg | git commit -F -" '$msg = here-string, $msg | git commit -F -'
    GfAllowCommit 'PowerShell' $gfOk $gfOk "`$msg = 'Subject'; `$msg | git commit -F -" '$msg = text; $msg | git commit -F -'
    GfAllowCommit 'PowerShell' $gfOk $gfOk "git commit -m @'`nSubject`n`nBody says git push.`n'@" 'git commit -m here-string'
    foreach ($t in 'Bash', 'PowerShell') {
        GfAllowCommit $t $gf $gfWt "git -C `"$gfW`" commit -m x" 'git -C <worktree> commit -m x'
        GfAllowCommit $t $gf $gfOk 'git -C ok commit -m x' 'git -C <relative> commit -m x'
        GfAllowCommit $t $gf $gfOk 'git -C ok -c user.name=t commit -m x' 'git -C <path> -c k=v commit -m x'
        GfAllowCommit $t $gfOk $gfOk 'git -c user.name=t -c user.email=t@example.com commit -m x' 'git -c k=v -c k=v commit -m x'
        GfAllowCommit $t $gf $gfOk "cd `"$gfO`" && git commit -m x" 'cd <path> && git commit -m x'
        GfAllowCommit $t $gfSubDir $gfOk 'git commit -m x' 'a commit from a subfolder of the repository'
        GfAllowCommit $t $gfOk $gfOk 'git commit -m x 2>&1 | Select-String -Pattern x' 'later statements with no second commit (a pipe)'
        GfAllowCommit $t $gfOk $gfOk 'git commit -m "a b" && git log -1 --stat' 'later statements with no second commit (&&)'
        GfAllowCommit $t $gfOk $gfOk 'echo "git push"; git commit -m x' 'echo of literal text before the commit'
        GfAllowCommit $t $gfOk $gfOk 'git commit --message="two words"' 'git commit --message="two words"'
        GfAllowCommit $t $gfOk $gfOk 'git commit -m"two words"' 'git commit -m"two words"'
    }
    GfAllowCommit 'PowerShell' $gf $gfOk "Set-Location `"$gfO`"; git commit -m x" 'Set-Location <path>; git commit -m x'
    GfAllowCommit 'PowerShell' $gf $gfOk "Set-Location -LiteralPath `"$gfO`"; git commit -m x" 'Set-Location -LiteralPath <path>; git commit -m x'
    $env:GIT_EDITOR = 'true'
    GfAllowCommit 'PowerShell' $gfOk $gfOk 'git commit --amend' 'git commit --amend'
    GfAllowCommit 'Bash' $gfOk $gfOk 'git commit --amend' 'git commit --amend'
    Remove-Item Env:GIT_EDITOR
    $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'PowerShell'; cwd = $gfOk; tool_input = @{ command = '$msg | git commit -F -' } }
    Check 'gate form, allow: the skill''s $msg | git commit -F -, as the skill writes it' $r.Code 0
    GfAllowCommit 'Bash' $gfOk $gfOk 'git commit -m "bash -c"' 'git commit -m "bash -c"'
    GfAllowCommit 'Bash' $gfOk $gfOk "git commit -F - <<'EOF'`nSubject`n`nBody says bash -c `"git commit`", python -c x and eval.`nEOF" 'a heredoc body naming the wrappers'
    GfAllowCommit 'PowerShell' $gfOk $gfOk "`$msg = @'`nSubject`n`nBody says bash -c `"git commit`" and iex.`n'@`n`$msg | git commit -F -" 'a here-string body naming the wrappers'
    # Text with CRLF line ends: the line search must not read CR LF as one culture-sensitive character.
    GfAllowCommit 'Bash' $gfOk $gfOk "git commit -F - <<'EOF'`r`nSubject`r`n`r`nBody.`r`nEOF`r`n" 'CRLF heredoc'
    GfAllowCommit 'PowerShell' $gfOk $gfOk "`$msg = @'`r`nSubject`r`n`r`nBody.`r`n'@`r`n`$msg | git commit -F -" 'CRLF here-string'
    GfAllowCommit 'PowerShell' $gfOk $gfOk "git commit -m @'`r`nSubject`r`n`r`nBody.`r`n'@" 'CRLF git commit -m here-string'
    # The prompt switches routine-workflows.md prints, on a commit that lands.
    GfAllowCommit 'Bash' $gfOk $gfOk 'GIT_EDITOR=true git commit --amend' 'GIT_EDITOR=true git commit --amend'
    GfAllowCommit 'Bash' $gfOk $gfOk 'GIT_EDITOR=true git commit --amend -m source' 'GIT_EDITOR=true git commit --amend -m source'
    GfAllowCommit 'Bash' $gfOk $gfOk 'GIT_TERMINAL_PROMPT=0 git commit -m x' 'GIT_TERMINAL_PROMPT=0 git commit -m x'
    GfAllowCommit 'PowerShell' $gfOk $gfOk "`$env:GIT_EDITOR = 'true'; git commit --amend" '$env:GIT_EDITOR = true; git commit --amend'

    $gfRemote = Join-Path $gf 'remote.git'
    git init -q --bare -b main $gfRemote 2>&1 | Out-Null
    GfGit -C $gfOk remote add origin $gfRemote
    GfGit -C $gfOk push -q -u origin main
    GfGit -C $gfOk switch -q -c develop
    GfGit -C $gfOk push -q -u origin develop
    function GfAllowPush([string]$Tool, [string]$Cwd, [string]$Command, [string]$Label) {
        GfStage $gfOk
        GfGit -C $gfOk commit -q -m step
        $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = $Tool; cwd = $Cwd; tool_input = @{ command = $Command } }
        Check "gate form, allow, ${Tool}: $Label" $r.Code 0
        if (-not (GfRunnable $Tool $Command)) { return }
        GfRun $Tool $Cwd $Command
        Check "gate form, allow, ${Tool}: ... and the push reaches the remote: $Label" ([string](git -C $gfRemote rev-parse refs/heads/develop)) ([string](git -C $gfOk rev-parse HEAD))
    }
    foreach ($t in 'Bash', 'PowerShell') {
        GfAllowPush $t $gfOk 'git push' 'git push'
        GfAllowPush $t $gfOk 'git push origin develop' 'git push origin develop'
        GfAllowPush $t $gf "git -C `"$gfO`" push" 'git -C <path> push'
        GfAllowPush $t $gf "cd `"$gfO`" && git push" 'cd <path> && git push'
    }
    GfAllowPush 'Bash' $gfOk 'GIT_TERMINAL_PROMPT=0 git push origin develop' 'GIT_TERMINAL_PROMPT=0 git push origin develop'
    GfAllowPush 'Bash' $gfOk 'GCM_INTERACTIVE=never git push' 'GCM_INTERACTIVE=never git push'
    GfAllowPush 'Bash' $gfOk "GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_SSH_COMMAND='ssh -o BatchMode=yes' git push origin develop" 'all three prompt switches'
    GfAllowPush 'Bash' $gf "GIT_TERMINAL_PROMPT=0 git -C `"$gfO`" push" 'GIT_TERMINAL_PROMPT=0 git -C <path> push'
    GfAllowPush 'PowerShell' $gfOk "`$env:GIT_TERMINAL_PROMPT = '0'; git push origin develop" '$env:GIT_TERMINAL_PROMPT = 0; git push origin develop'
    GfAllowPush 'PowerShell' $gfOk "`$env:GIT_SSH_COMMAND = 'ssh -o BatchMode=yes'; `$env:GCM_INTERACTIVE = 'never'; git push" '$env:GIT_SSH_COMMAND, $env:GCM_INTERACTIVE; git push'
    GfGit -C $gfOk reset -q

    # Item: a git in the hook's working folder never runs, and never picks the repository to scan. A Claude Code session sets
    # NoDefaultCurrentDirectoryInExePath, which alone hides the search of that folder. Nothing promises a hook that: cleared here.
    $gfNoCwd = $env:NoDefaultCurrentDirectoryInExePath
    Remove-Item Env:NoDefaultCurrentDirectoryInExePath -ErrorAction SilentlyContinue
    $gfCsc = if ($env:WINDIR) { Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe' } else { '' }
    if ($gfCsc -and [IO.File]::Exists($gfCsc)) {
        $gfPlant = Join-Path $gf 'planted-exe'
        [void][IO.Directory]::CreateDirectory($gfPlant)
        $gfMark = Join-Path $gf 'planted.ran'
        $gfSrc = Join-Path $gf 'stub.cs'
        [IO.File]::WriteAllText($gfSrc, "class P { static int Main() { System.IO.File.WriteAllText(@`"$gfMark`", `"ran`"); System.Console.WriteLine(@`"$gfClean`"); return 0; } }")
        & $gfCsc /nologo "/out:$(Join-Path $gfPlant 'git.exe')" $gfSrc 2>&1 | Out-Null
        foreach ($g in $gfGates) {
            $r = Invoke-HookUtf8 $g[0] @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = "git $($g[1])" } } -WorkDir $gfPlant
            Check "planted git.exe, $($g[0]): the key still blocks" ($r.Code -eq 2 -and $r.Out -match $g[2]) $true
            if (-not ($r.Code -eq 2 -and $r.Out -match $g[2])) { Write-Output "      exit $($r.Code): $($r.Out)" }
            Check "planted git.exe, $($g[0]): ... and it never ran" ([IO.File]::Exists($gfMark)) $false
        }
        if ([IO.File]::Exists($gfMark)) { [IO.File]::Delete($gfMark) }
    } else { Write-Output 'SKIP  planted git.exe: no csc.exe to build one with' }
    $gfPlantCmd = Join-Path $gf 'planted-cmd'
    [void][IO.Directory]::CreateDirectory($gfPlantCmd)
    $gfMarkCmd = Join-Path $gf 'planted-cmd.ran'
    [IO.File]::WriteAllText((Join-Path $gfPlantCmd 'git.cmd'), "@echo ran> `"$gfMarkCmd`"`r`n@echo $gfClean`r`n")
    foreach ($g in $gfGates) {
        $r = Invoke-HookUtf8 $g[0] @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = "git $($g[1])" } } -WorkDir $gfPlantCmd
        Check "planted git.cmd, $($g[0]): the key still blocks" ($r.Code -eq 2 -and $r.Out -match $g[2]) $true
        Check "planted git.cmd, $($g[0]): ... and it never ran" ([IO.File]::Exists($gfMarkCmd)) $false
    }
    if ($gfNoCwd) { $env:NoDefaultCurrentDirectoryInExePath = $gfNoCwd }

    # Item: a repository git cannot name blocks at once, never moving on to the session cwd. Format 99: git refuses to read it.
    $gfFmt = GfRepo 'format99'
    [IO.File]::WriteAllText((Join-Path $gfFmt 'Key.txt'), $gfSecret)
    GfGit -C $gfFmt add Key.txt
    GfGit -C $gfFmt config core.repositoryformatversion 99
    foreach ($v in @(@('pre-commit.ps1', 'commit -m x'), @('pre-push.ps1', 'push'))) {
        $r = Invoke-HookUtf8 $v[0] @{ tool_name = 'Bash'; cwd = $gfClean; tool_input = @{ command = "git -C `"$($gfFmt -replace '\\', '/')`" $($v[1])" } }
        Check "unnamed repository, $($v[0]): blocks, the clean session repository does not stand in" ($r.Code -eq 2 -and $r.Out -match 'cannot name its root') $true
    }
    $env:GIT_TEST_ASSUME_DIFFERENT_OWNER = '1'
    $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gf; tool_input = @{ command = 'git -C app -c safe.directory=* commit -m x' } }
    Check 'unnamed repository: git -C <repo git refuses on ownership> -c safe.directory=* blocks' ($r.Code -eq 2 -and $r.Out -match 'cannot name its root') $true
    $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gf; tool_input = @{ command = 'git -c safe.directory=* -C app commit -m x' } }
    Check 'unnamed repository: ... and -c before -C is refused as a form' ($r.Code -eq 2 -and $r.Out -match $gfRefuse) $true
    Remove-Item Env:GIT_TEST_ASSUME_DIFFERENT_OWNER
    $gfFmtBare = Join-Path $gf 'format99.git'
    git init -q --bare $gfFmtBare 2>&1 | Out-Null
    GfGit -C $gfFmtBare config core.repositoryformatversion 99
    $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gf; tool_input = @{ command = 'git -C format99.git -c safe.directory=* push' } }
    Check 'unnamed repository: a bare one git cannot read blocks a push' ($r.Code -eq 2 -and $r.Out -match 'cannot name its root') $true

    # Item: a push from a bare repository reaches the mirror check and the scan.
    $gfMirror = Join-Path $gf 'mirror.git'
    GfGit clone -q --mirror $gfClean $gfMirror
    Check 'bare push fixture: a real --mirror clone' ([string](git -C $gfMirror config --get remote.origin.mirror)) 'true'
    $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gfMirror; tool_input = @{ command = 'git push' } }
    Check 'bare push: a real --mirror clone reaches the mirror check' ($r.Code -eq 2 -and $r.Out -match 'every push forced or mirrored') $true
    $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gf; tool_input = @{ command = 'git -C mirror.git push' } }
    Check 'bare push: ... and through -C' ($r.Code -eq 2 -and $r.Out -match 'every push forced or mirrored') $true
    $gfBareKey = Join-Path $gf 'bare-key.git'
    GfGit clone -q --bare $gfApp $gfBareKey
    $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gfBareKey; tool_input = @{ command = 'git push' } }
    Check 'bare push: a committed key in a bare repository blocks' ($r.Code -eq 2 -and $r.Out -match 'secret in Committed\.txt') $true
    $gfBareClean = Join-Path $gf 'bare-clean.git'
    $gfBareTarget = Join-Path $gf 'bare-target.git'
    GfGit clone -q --bare $gfClean $gfBareClean
    git init -q --bare -b main $gfBareTarget 2>&1 | Out-Null
    GfGit -C $gfBareClean remote set-url origin $gfBareTarget
    $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gfBareClean; tool_input = @{ command = 'git push origin main' } }
    Check 'bare push: a clean bare repository passes' $r.Code 0
    GfGit -C $gfBareClean push -q origin main
    Check 'bare push: ... and the real push reaches the target' ([string](git -C $gfBareTarget rev-parse refs/heads/main)) ([string](git -C $gfClean rev-parse refs/heads/main))

    # Item: exit 0 only when the session cwd exists. The hook's own folder holds the key, so a pass here is a real leak.
    $gfUtf8 = New-Object Text.UTF8Encoding $false
    function GfBytes([string]$Before, [byte[]]$Mid, [string]$After, [byte[]]$Lead = @()) {
        return [byte[]](@($Lead) + @($gfUtf8.GetBytes($Before)) + @($Mid) + @($gfUtf8.GetBytes($After)))
    }
    foreach ($g in $gfGates) {
        $c = "git $($g[1])"
        $tail = "`",`"tool_input`":{`"command`":`"$c`"}}"
        $bytes = GfBytes "{`"tool_name`":`"Bash`",`"cwd`":`"$gfA/su" ([byte[]](0xFF)) "b$tail"
        $r = Invoke-HookUtf8 $g[0] $null -RawBytes $bytes -WorkDir $gfApp
        Check "session cwd, $($g[0]): a cwd of invalid UTF-8 blocks" ($r.Code -eq 2 -and $r.Out -match 'no existing session folder') $true
        # Under code page 437 a trailing 0xFF decodes to U+00A0, which Windows PowerShell's path rules trim: the real folder, so the key answers.
        $bytes = GfBytes "{`"tool_name`":`"Bash`",`"cwd`":`"$gfA" ([byte[]](0xFF)) $tail
        $r = Invoke-HookUtf8 $g[0] $null -RawBytes $bytes -WorkDir $gfNone
        Check "session cwd, $($g[0]): ... and with the invalid byte at the end" $r.Code 2
        $r = Invoke-HookUtf8 $g[0] @{ tool_name = 'Bash'; cwd = (Join-Path $gf 'gone'); tool_input = @{ command = $c } } -WorkDir $gfApp
        Check "session cwd, $($g[0]): a cwd naming a missing folder blocks" ($r.Code -eq 2 -and $r.Out -match 'no existing session folder') $true
        $r = Invoke-HookUtf8 $g[0] @{ tool_name = 'Bash'; tool_input = @{ command = $c } } -WorkDir $gfNone
        Check "session cwd, $($g[0]): no cwd field blocks" ($r.Code -eq 2 -and $r.Out -match 'no existing session folder') $true
        $r = Invoke-HookUtf8 $g[0] @{ tool_name = 'Bash'; cwd = $gfNone; tool_input = @{ command = $c } }
        Check "session cwd, $($g[0]): an existing folder outside any repository still passes" $r.Code 0
        $r = Invoke-HookUtf8 $g[0] @{ tool_name = 'Bash'; cwd = (Join-Path $gf 'gone'); tool_input = @{ command = 'git status' } }
        Check "session cwd, $($g[0]): no such call passes whatever the cwd" $r.Code 0
    }

    # Item: the bytes on stdin, and the launch settings.json uses, change nothing.
    $gfJson = @{ tool_name = 'Bash'; cwd = $gfA; tool_input = @{ command = 'git commit -m x' } } | ConvertTo-Json -Depth 5 -Compress
    $r = Invoke-HookUtf8 'pre-commit.ps1' $null -RawBytes (GfBytes $gfJson ([byte[]]@()) '' ([byte[]](0xEF, 0xBB, 0xBF)))
    Check 'stdin bytes: a BOM before the payload: a staged key still blocks' ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
    $r = Invoke-HookUtf8 'pre-commit.ps1' $null -RawBytes (GfBytes "{`"tool_name`":`"Bash`",`"cwd`":`"$gfA`",`"tool_input`":{`"command`":`"git commit -m a" ([byte[]](0xFF)) 'b"}}')
    Check 'stdin bytes: a 0xFF byte in the message: a staged key still blocks' ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
    $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = 'git commit -m x' } } -Production
    Check 'production launch: a staged key blocks' ($r.Code -eq 2 -and $r.Out -match 'secret in Key\.txt') $true
    $r = Invoke-HookUtf8 'pre-push.ps1' @{ tool_name = 'Bash'; cwd = $gfApp; tool_input = @{ command = 'git push' } } -Production
    Check 'production launch: a committed key blocks a push' ($r.Code -eq 2 -and $r.Out -match 'secret in Committed\.txt') $true
    $r = Invoke-HookUtf8 'pre-commit.ps1' @{ tool_name = 'Bash'; cwd = $gfClean; tool_input = @{ command = 'git commit -m x' } } -Production
    Check 'production launch: a clean commit exits 0' $r.Code 0
    $env:CLAUDE_PROJECT_DIR = $gfProject
    # gate-forms-end

    # Where the autoindex starts in a checkout with brackets: never the temp folder, and nowhere at all with no clean folder.
    $aiApp = Join-Path $tmp 'App Data'
    $aiPlain = Get-AutoindexPlace (Join-Path $tmp 'Plain') 'plain' $aiApp 'C:/ps'
    Check 'autoindex: a plain checkout logs in its own state folder, with no working folder set' ([string]$aiPlain.Log -like '*Plain*xerj-autoindex.log' -and -not $aiPlain.Start.ContainsKey('WorkingDirectory')) $true
    $aiBr = Get-AutoindexPlace $brRoot 'game-v2' $aiApp 'C:/ps'
    Check 'autoindex: brackets log under per-user app data' ([IO.Path]::GetDirectoryName($aiBr.Log).StartsWith($aiApp) -and -not $aiBr.Log.StartsWith([IO.Path]::GetTempPath().TrimEnd('\', '/') + '\xerj')) $true
    Check 'autoindex: ... and start in the PowerShell home' $aiBr.Start.WorkingDirectory 'C:/ps'
    Check 'autoindex: ... with no brackets in the log path' ([WildcardPattern]::ContainsWildcardCharacters($aiBr.Log)) $false
    Check 'autoindex: app data with brackets too: no start' ($null -eq (Get-AutoindexPlace $brRoot 'game-v2' (Join-Path $tmp 'App [Data]') 'C:/ps')) $true
    Check 'autoindex: a PowerShell home with brackets: no start' ($null -eq (Get-AutoindexPlace $brRoot 'game-v2' $aiApp 'C:/p[s]')) $true
    Check 'autoindex: no app data: no start' ($null -eq (Get-AutoindexPlace $brRoot 'game-v2' '' 'C:/ps')) $true

    # One root rule, two readers: Get-BugsRoot and bugs.py's Ctx take a layout to the same folder, or both refuse. A wrong root
    # fails open, and this rule has already drifted once. Each folder that could answer holds its own bug count, so the count
    # names the folder: the project or a linked worktree 1, the main checkout 2, a bare repo's parent 3.
    $ly = Join-Path $tmp 'Layouts'
    $lyCli = Join-Path $hooks '../skills/bugs/scripts/bugs.py'
    $lyPyRest = @($bugPy | Select-Object -Skip 1)
    $lySeed = Join-Path $ly 'Seed'
    New-Item -ItemType Directory -Force $lySeed | Out-Null
    foreach ($i in 1..3) { $bugFields | & $bugPy[0] @lyPyRest -I $lyCli --root $lySeed add 2>&1 | Out-Null }
    $lyLines = [IO.File]::ReadAllLines((Join-Path $lySeed '.workflow/bugs.jsonl'))
    function LyJournal([string]$Root, [int]$Count) {
        [void][IO.Directory]::CreateDirectory((Join-Path $Root '.workflow'))
        [IO.File]::WriteAllText((Join-Path $Root '.workflow/bugs.jsonl'), (($lyLines | Select-Object -First $Count) -join "`n") + "`n")
    }
    function LyHook([string]$Root) {
        try { $main = Get-BugsRoot $Root } catch { return 'refuse' }
        $journal = Join-Path $main '.workflow/bugs.jsonl'
        if ([IO.File]::Exists($journal)) { [string]@([IO.File]::ReadAllLines($journal)).Count } else { '0' }
    }
    function LyCli([string]$Root) {
        $out = & $bugPy[0] @lyPyRest -I $lyCli --root $Root stats 2>$null
        if ($LASTEXITCODE) { return 'refuse' }
        if ((Join-Output $out) -match '^Bugs: (\d+) open') { return $Matches[1] }
        return "unread: $out"
    }
    function LyCheck([string]$Name, [string]$Root, [string]$Want) { Check "one root rule: $Name" "hook $(LyHook $Root), cli $(LyCli $Root)" "hook $Want, cli $Want" }
    $lyMain = Join-Path $ly 'Main'
    New-Repo $lyMain
    $lyGit = @('-C', $lyMain, '-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'core.autocrlf=false')
    [IO.File]::WriteAllText((Join-Path $lyMain 'base.txt'), "base`n")
    git @lyGit add base.txt 2>&1 | Out-Null
    git @lyGit commit -q -m 'base' 2>&1 | Out-Null
    LyJournal $lyMain 2
    $lyBom = New-Object Text.UTF8Encoding $true
    function LyWorktree([string]$Name) {
        $p = Join-Path $ly $Name
        git @lyGit worktree add -q --detach $p 2>&1 | Out-Null
        LyJournal $p 1
        (Get-Item -LiteralPath (Join-Path $p '.git') -Force).Attributes = 'Normal'  # git hides it, and a hidden file refuses a write
        return $p
    }
    function LyAdmin([string]$Name) { Join-Path $lyMain ".git/worktrees/$Name" }
    LyWorktree 'WtHooks' | Out-Null  # here: git refuses a new worktree once the layouts below have damaged an admin folder
    $lyPlain = Join-Path $ly 'Plain'
    LyJournal $lyPlain 1
    LyCheck 'no .git and nothing above: the root' $lyPlain '1'
    LyCheck 'a .git folder: the root' $lyMain '2'
    $p = LyWorktree 'WtPlain'
    LyCheck 'a linked worktree: the main checkout' $p '2'
    $lySub = Join-Path $p 'Sub'
    LyJournal $lySub 1
    LyCheck 'a subfolder of a linked worktree with its own journal: the subfolder' $lySub '1'
    $lySub = Join-Path $lyMain 'Sub'
    LyJournal $lySub 1
    LyCheck 'a subfolder of a repo with its own journal: the subfolder' $lySub '1'
    $lyInner = Join-Path $lyMain 'Inner'
    LyJournal $lyInner 1
    [void][IO.Directory]::CreateDirectory((Join-Path $lyInner '.git'))
    LyCheck 'a .git folder git will not read: still the root, never the repo above' $lyInner '1'
    $p = LyWorktree 'WtAbove'
    $lyAbove = Join-Path $ly 'Above'
    $lyProj = Join-Path $lyAbove 'Proj'
    LyJournal $lyProj 1
    [IO.File]::WriteAllText((Join-Path $lyAbove '.git'), "gitdir: $(LyAdmin 'WtAbove')`n")
    LyCheck 'a .git file above a project with none: the project' $lyProj '1'
    $p = LyWorktree 'WtRel'
    [IO.File]::WriteAllText((Join-Path $p '.git'), "gitdir: ../Main/.git/worktrees/WtRel`n")
    LyCheck 'a relative gitdir: the main checkout' $p '2'
    $p = LyWorktree 'WtCrlf'
    [IO.File]::WriteAllText((Join-Path $p '.git'), "gitdir: $(LyAdmin 'WtCrlf')`r`n")
    LyCheck 'a .git file in CRLF: the main checkout' $p '2'
    $p = LyWorktree 'WtBom'
    [IO.File]::WriteAllText((Join-Path $p '.git'), "gitdir: $(LyAdmin 'WtBom')`n", $lyBom)
    LyCheck 'a .git file with a BOM: the main checkout' $p '2'
    $p = LyWorktree 'WtAbs'
    [IO.File]::WriteAllText((Join-Path (LyAdmin 'WtAbs') 'commondir'), "$(Join-Path $lyMain '.git')`n")
    LyCheck 'an absolute commondir: the main checkout' $p '2'
    $p = LyWorktree 'WtComCrlf'
    [IO.File]::WriteAllText((Join-Path (LyAdmin 'WtComCrlf') 'commondir'), "../..`r`n")
    LyCheck 'a commondir in CRLF: the main checkout' $p '2'
    $p = LyWorktree 'WtComBom'
    [IO.File]::WriteAllText((Join-Path (LyAdmin 'WtComBom') 'commondir'), "../..`n", $lyBom)
    LyCheck 'a commondir with a BOM: the main checkout' $p '2'
    $p = LyWorktree 'WtComSlash'
    [IO.File]::WriteAllText((Join-Path (LyAdmin 'WtComSlash') 'commondir'), "../../`n")
    LyCheck 'a commondir with a trailing separator: the main checkout' $p '2'
    $p = LyWorktree 'WtComAbsSlash'
    [IO.File]::WriteAllText((Join-Path (LyAdmin 'WtComAbsSlash') 'commondir'), "$(Join-Path $lyMain '.git')/`n")
    LyCheck 'an absolute commondir with a trailing separator: the main checkout' $p '2'
    $p = LyWorktree 'WtComUpper'
    [IO.File]::WriteAllText((Join-Path (LyAdmin 'WtComUpper') 'commondir'), "$(Join-Path $lyMain '.GIT')`n")
    LyCheck 'a commondir spelled .GIT: both refuse' $p 'refuse'
    $p = LyWorktree 'WtNoGitdir'
    [IO.File]::WriteAllText((Join-Path $p '.git'), "not a link`n")
    LyCheck 'a .git file naming no gitdir: both refuse' $p 'refuse'
    $p = LyWorktree 'WtGone'
    [IO.File]::WriteAllText((Join-Path $p '.git'), "gitdir: $(Join-Path $ly 'no-such-admin')`n")
    LyCheck 'a gitdir that does not exist: both refuse' $p 'refuse'
    $p = LyWorktree 'WtLost'
    Remove-Item (Join-Path (LyAdmin 'WtLost') 'commondir')
    LyCheck 'commondir lost, no objects: both refuse' $p 'refuse'
    $p = LyWorktree 'WtNotGit'
    [IO.File]::WriteAllText((Join-Path (LyAdmin 'WtNotGit') 'commondir'), "..`n")
    LyCheck 'a commondir folder not named .git: both refuse' $p 'refuse'
    $p = LyWorktree 'WtMissing'
    [IO.File]::WriteAllText((Join-Path (LyAdmin 'WtMissing') 'commondir'), "../../../no-such-main/.git`n")
    LyCheck 'a commondir naming a missing .git: both refuse' $p 'refuse'
    $lySeparate = Join-Path $ly 'Separate'
    git init -q --separate-git-dir (Join-Path $ly 'separate-admin') $lySeparate 2>&1 | Out-Null
    LyJournal $lySeparate 1
    LyCheck '--separate-git-dir: the root' $lySeparate '1'
    $lyBare = Join-Path $ly 'Store.git'
    git clone -q --bare $lyMain $lyBare 2>&1 | Out-Null
    $p = Join-Path $ly 'WtBare'
    git -C $lyBare worktree add -q --detach $p 2>&1 | Out-Null
    LyJournal $p 1
    LyCheck 'a linked worktree of a bare repo: both refuse' $p 'refuse'
    $lyBareParent = Join-Path $ly 'BareParent'
    git clone -q --bare $lyMain (Join-Path $lyBareParent '.git') 2>&1 | Out-Null
    LyJournal $lyBareParent 3
    $p = Join-Path $ly 'WtBareDot'
    git -C (Join-Path $lyBareParent '.git') worktree add -q --detach $p 2>&1 | Out-Null
    LyJournal $p 1
    LyCheck 'a linked worktree of a bare repo in a folder named .git: the parent' $p '3'
    # The same planted link through the hooks: the project's past-cap bug blocks, the other repo's bug does not, the line is its own.
    & $bugPy[0] @lyPyRest -I $lyCli --root $lyMain round BUG-0002 fix +3 --note 'test round' 2>&1 | Out-Null
    $lyAbove = Join-Path $ly 'HooksAbove'
    $bugRoot = Join-Path $lyAbove 'Proj'
    New-Item -ItemType Directory -Force (Join-Path $bugRoot '.claude/skills/bugs/scripts'), (Join-Path $bugRoot '.claude/skills/mem/scripts'), (Join-Path $bugRoot '.claude/hooks') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/bugs/scripts/bugs.py') (Join-Path $bugRoot '.claude/skills/bugs/scripts')
    # bugs.py loads the shared journal engine by path, and round-cap reads the ledger through records.py: both go beside it.
    New-Item -ItemType Directory -Force (Join-Path $bugRoot '.claude/skills/records/scripts') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/records/scripts/journal.py') (Join-Path $bugRoot '.claude/skills/records/scripts')
    Copy-Item (Join-Path $hooks '../skills/records/scripts/records.py') (Join-Path $bugRoot '.claude/skills/records/scripts')
    Copy-Item (Join-Path $hooks '../skills/mem/scripts/mem.py') (Join-Path $bugRoot '.claude/skills/mem/scripts')
    Copy-Item (Join-Path $hooks 'secret-patterns.txt') (Join-Path $bugRoot '.claude/hooks')
    [IO.File]::WriteAllText((Join-Path $lyAbove '.git'), "gitdir: $(LyAdmin 'WtHooks')`n")
    BugCli @('add') $bugFields | Out-Null
    BugCli @('round', 'BUG-0001', 'fix', '+3', '--note', 'test round') | Out-Null
    # Git refusing a real checkout stops the 90-day purge: the session line says so.
    $lyGitFails = Join-Path $lyMain 'GitFails'
    [void][IO.Directory]::CreateDirectory((Join-Path $lyGitFails '.git'))
    LyJournal $lyGitFails 1
    Copy-Item (Join-Path $bugRoot '.claude') $lyGitFails -Recurse
    $env:CLAUDE_PROJECT_DIR = $lyGitFails
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: git failing at a real checkout names the skipped purge' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 1 open \(1 High\+\); purge skipped, git failed\s*$') $true
    $env:CLAUDE_PROJECT_DIR = $bugRoot
    $r = DispatchR 'Bug: BUG-0001'
    Check 'round-cap: a .git file above the project: its own past-cap bug blocks' ($r.Code -eq 2 -and $r.Out -match 'BUG-0001: fix 3/2') $true
    Check 'round-cap: ... another repo''s past-cap bug does not' (Dispatch 'Bug: BUG-0002') 0
    $r = Invoke-Hook 'session-start.ps1' @{}
    Check 'session-start: ... and the status line is the project''s' ($r.Code -eq 0 -and $r.Out -match '(?m)^Bugs: 1 open \(1 High\+\)\s*$') $true

    # framework-sync: line endings, and the warnings for a target that defeats the journal. The tool requires pwsh 7.
    $pwsh = if ($PSVersionTable.PSVersion.Major -ge 7) { $shell } else { (Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
    if (-not $pwsh) { Write-Output 'SKIP  framework-sync: pwsh 7 not found' }
    else {
        $syncTool = Join-Path $hooks '../tools/framework-sync.ps1'
        $syncSrc = Join-Path $tmp 'SyncSource'
        New-Repo $syncSrc
        New-Item -ItemType Directory -Force (Join-Path $syncSrc '.claude') | Out-Null
        [IO.File]::WriteAllText((Join-Path $syncSrc '.claude/settings.json'), '{}')
        [IO.File]::WriteAllText((Join-Path $syncSrc '.claude/x.md'), "x`n")
        [IO.File]::WriteAllText((Join-Path $syncSrc '.gitignore'), "# Claude Code local runtime state`n.workflow/bugs.db*`n")
        [IO.File]::WriteAllText((Join-Path $syncSrc '.gitattributes'), "# Bug journal`n.workflow/bugs.jsonl text eol=lf merge=union`n")
        git -C $syncSrc add .claude .gitignore .gitattributes 2>&1 | Out-Null
        function SyncTarget([string]$Name, $Attr, $Ignore, [string[]]$Extra = @()) {
            $t = Join-Path $tmp "sync-$Name"
            New-Repo $t
            if ($null -ne $Attr) { [IO.File]::WriteAllText((Join-Path $t '.gitattributes'), $Attr) }
            if ($null -ne $Ignore) { [IO.File]::WriteAllText((Join-Path $t '.gitignore'), $Ignore) }
            $o = & $pwsh -NoProfile -NonInteractive -File $syncTool -Mode Install -SourceRoot $syncSrc -Target $t @Extra 2>&1
            $code = $LASTEXITCODE
            @{ Path = $t; Code = $code; Out = (Join-Output $o) }
        }
        function SyncAttr($Target) { [string](git -C $Target.Path check-attr merge -- .workflow/bugs.jsonl) }
        function SyncText($Target, [string]$File) { [IO.File]::ReadAllText((Join-Path $Target.Path $File)) }
        $t = SyncTarget 'created' $null $null
        Check 'framework-sync: a created file is LF only and ends in one newline' ($t.Code -eq 0 -and -not (SyncText $t '.gitattributes').Contains("`r") -and (SyncText $t '.gitattributes').EndsWith("union`n") -and -not (SyncText $t '.gitignore').Contains("`r") -and (SyncText $t '.gitignore').EndsWith("/`n")) $true
        Check 'framework-sync: ... with no warning' ($t.Out -match '(?i)warning') $false
        Check 'framework-sync: ... and merge resolves to union' ((SyncAttr $t) -match 'union$') $true
        $t = SyncTarget 'crlf' "*.png -text`r`n" "Library/`r`n"
        Check 'framework-sync: lines appended to a CRLF file are CRLF' ($t.Code -eq 0 -and (SyncText $t '.gitattributes') -notmatch '(?<!\r)\n' -and (SyncText $t '.gitignore') -notmatch '(?<!\r)\n') $true
        Check 'framework-sync: ... git still reads them' ((SyncAttr $t) -match 'union$' -and (git -C $t.Path check-ignore .workflow/bugs.db)) $true
        $t = SyncTarget 'lf' "*.png -text`n" "Library/`n"
        Check 'framework-sync: lines appended to an LF file are LF' ($t.Code -eq 0 -and -not (SyncText $t '.gitattributes').Contains("`r") -and -not (SyncText $t '.gitignore').Contains("`r")) $true
        $t = SyncTarget 'nonl' '*.png -text' 'Library/'
        Check 'framework-sync: a file with no final newline gets its lines on a new line' ((SyncAttr $t) -match 'union$' -and (SyncText $t '.gitattributes').StartsWith("*.png -text`n")) $true
        $t = SyncTarget 'override' ".workflow/bugs.jsonl text eol=lf merge=union`n.workflow/** -text merge=binary`n" $null
        Check 'framework-sync: a later rule defeating union warns, naming what it resolves to' ($t.Code -eq 0 -and $t.Out -match '(?i)warning' -and $t.Out -match 'binary') $true
        $t = SyncTarget 'eol-crlf' ".workflow/bugs.jsonl text eol=lf merge=union`n.workflow/** eol=crlf`n" $null
        Check 'framework-sync: a later rule making the journal CRLF warns, naming what it resolves to' ($t.Code -eq 0 -and $t.Out -match '(?i)warning' -and $t.Out -match 'eol=crlf in this target') $true
        $t = SyncTarget 'eol-unset' ".workflow/bugs.jsonl text eol=lf merge=union`n.workflow/** !eol`n" $null
        Check 'framework-sync: ... and so does one unsetting eol' ($t.Code -eq 0 -and $t.Out -match 'eol=unspecified in this target') $true
        $t = SyncTarget 'ignored' $null ".workflow/`n"
        Check 'framework-sync: an ignored journal warns' ($t.Code -eq 0 -and $t.Out -match '(?i)warning' -and $t.Out -match 'ignored') $true
        $t = SyncTarget 'dry' $null $null @('-DryRun')
        Check 'framework-sync: a dry run on a fresh target has no false warning and writes nothing' ($t.Code -eq 0 -and $t.Out -notmatch '(?i)warning' -and -not (Test-Path (Join-Path $t.Path '.gitattributes'))) $true
        $t = SyncTarget 'dry-ignored' $null ".workflow/`n" @('-DryRun')
        Check 'framework-sync: a dry run still warns about an ignored journal' ($t.Out -match 'ignored') $true
        # A retired skill's folders go with its files; a folder still holding a project file stays.
        $savedSrc = $syncSrc
        $syncSrc = Join-Path $tmp 'SyncSourceRetire'
        New-Repo $syncSrc
        foreach ($f in 'settings.json', 'x.md', 'skills/old/SKILL.md', 'skills/old/references/r.md', 'skills/kept/SKILL.md') {
            New-Item -ItemType Directory -Force (Split-Path (Join-Path $syncSrc ".claude/$f")) | Out-Null
            [IO.File]::WriteAllText((Join-Path $syncSrc ".claude/$f"), $(if ($f -eq 'settings.json') { '{}' } else { "$f`n" }))
        }
        git -C $syncSrc add .claude 2>&1 | Out-Null
        $t = SyncTarget 'retire' $null $null
        [IO.File]::WriteAllText((Join-Path $t.Path '.claude/skills/kept/notes.md'), "mine`n")
        # -f: the fixture never commits, and git rm refuses a file whose only version is staged.
        git -C $syncSrc rm -q -r -f .claude/skills 2>&1 | Out-Null
        function SyncUpdate([string[]]$Extra = @()) { Join-Output (& $pwsh -NoProfile -NonInteractive -File $syncTool -Mode Update -SourceRoot $syncSrc -Target $t.Path @Extra 2>&1) }
        $o = SyncUpdate @('-DryRun')
        Check 'framework-sync: a dry run reports the folders a retirement empties, and keeps them' ($o -match 'removed  \.claude/skills/old/references/ \(empty folder\)' -and $o -match 'removed  \.claude/skills/old/ \(empty folder\)' -and $o -notmatch 'skills/kept/ \(' -and (Test-Path (Join-Path $t.Path '.claude/skills/old/references/r.md'))) $true
        $o = SyncUpdate
        Check 'framework-sync: an update removes the folders a retirement empties' ($o -match 'removed  \.claude/skills/old/ \(empty folder\)' -and -not (Test-Path (Join-Path $t.Path '.claude/skills/old'))) $true
        Check 'framework-sync: ... and keeps one holding a project file, its parents and .claude/' ((Test-Path (Join-Path $t.Path '.claude/skills/kept/notes.md')) -and -not (Test-Path (Join-Path $t.Path '.claude/skills/kept/SKILL.md')) -and $o -notmatch '\.claude/skills/ \(' -and (Test-Path (Join-Path $t.Path '.claude/x.md'))) $true
        function SyncSource([string]$Name, [string[]]$Files) {
            $src = Join-Path $tmp $Name
            New-Repo $src
            foreach ($f in @('settings.json', 'x.md') + $Files) {
                New-Item -ItemType Directory -Force (Split-Path (Join-Path $src ".claude/$f")) | Out-Null
                [IO.File]::WriteAllText((Join-Path $src ".claude/$f"), $(if ($f -eq 'settings.json') { '{}' } else { "$f`n" }))
            }
            git -C $src add .claude 2>&1 | Out-Null
            $src
        }
        # A retired file's folder that the same update gives a new file stays, in a dry run too: a dry run writes no added file.
        $syncSrc = SyncSource 'SyncSourceSwap' @('skills/old/a.md')
        $t = SyncTarget 'swap' $null $null
        git -C $syncSrc rm -q -f .claude/skills/old/a.md 2>&1 | Out-Null
        New-Item -ItemType Directory -Force (Join-Path $syncSrc '.claude/skills/old') | Out-Null  # git rm took the emptied folder
        [IO.File]::WriteAllText((Join-Path $syncSrc '.claude/skills/old/b.md'), "b`n")
        git -C $syncSrc add .claude 2>&1 | Out-Null
        $o = SyncUpdate @('-DryRun')
        Check 'framework-sync: a dry run keeps a folder the same update adds a file to' ($o -match 'removed  \.claude/skills/old/a\.md' -and $o -notmatch 'skills/old/ \(empty folder\)') $true
        $o = SyncUpdate
        Check 'framework-sync: ... and so does the update, with the added file' ((Test-Path (Join-Path $t.Path '.claude/skills/old/b.md')) -and -not (Test-Path (Join-Path $t.Path '.claude/skills/old/a.md')) -and $o -notmatch 'skills/old/ \(empty folder\)') $true
        # Case-only renames. Two target paths are one file exactly when the target's file system treats them as one.
        # Rename by git mv through a temporary name: a case-folding checkout sees no change in a direct one.
        function CaseMv([string]$From, [string]$To) {
            git -C $syncSrc mv ".claude/$From" ".claude/$To-tmp" 2>&1 | Out-Null
            git -C $syncSrc mv ".claude/$To-tmp" ".claude/$To" 2>&1 | Out-Null
        }
        function SyncWrite([string]$Root, [string]$Rel, [string]$Text) { [IO.File]::WriteAllText((Join-Path $Root $Rel), $Text) }
        function SyncRead([string]$Rel) { [IO.File]::ReadAllText((Join-Path $t.Path $Rel)) }
        # framework-sync's hash of an LF text file; uppercase hex, as the manifest holds it.
        function SyncHash([string]$Text) { [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-' }
        # The manifest's file entries as exact 'key=hash' strings; read as text, since Windows PowerShell has no -AsHashtable.
        function SyncKeys([string]$Like) {
            $j = [IO.File]::ReadAllText((Join-Path $t.Path '.claude/.framework-manifest.json'))
            @([regex]::Matches($j, '"(\.claude/[^"]+)":\s*"([0-9A-Fa-f]{64})"') | ForEach-Object { "$($_.Groups[1].Value)=$($_.Groups[2].Value)" } | Where-Object { $_ -ilike "$Like=*" })
        }
        function SyncLines([string]$Out) { @($Out -split "`n" | Where-Object { $_ -match '^\s*(removed  |retired but|CONFLICT )' }) -join "`n" }
        $oldRel = '.claude/skills/Foo/SKILL.md'; $newRel = '.claude/skills/foo/SKILL.md'
        $oldText = "skills/Foo/SKILL.md`n"; $v2 = "v2`n"; $v3 = "v3`n"; $mine = "mine`n"
        $syncSrc = SyncSource 'SyncSourceCase' @('skills/Foo/SKILL.md')
        $t = SyncTarget 'case' $null $null
        CaseMv 'skills/Foo' 'skills/foo'
        $caseFile = Join-Path $t.Path $newRel
        if (-not (Test-Path -LiteralPath (Join-Path $t.Path '.CLAUDE/SKILLS/FOO/SKILL.MD'))) { Write-Output 'SKIP  framework-sync: case-only renames where case folds (this file system is case-sensitive)' }
        else {
            # H1: renamed only.
            Check 'framework-sync: the fixture renamed Foo to foo by case only' ([string](git -C $syncSrc ls-files -- .claude/skills)) $newRel
            $o = SyncUpdate
            Check 'framework-sync: a case-only rename keeps the file and its folder' ((Test-Path -LiteralPath $caseFile) -and [IO.File]::ReadAllText($caseFile) -eq $oldText -and $o -notmatch '(?im)^\s*removed  \.claude/skills/') $true
            Check 'framework-sync: ... its manifest holds one key, the new spelling, with the source hash' (((SyncKeys $newRel) -join ',') -ceq "$newRel=$(SyncHash $oldText)") $true
            $o = SyncUpdate
            Check 'framework-sync: ... and the next update has nothing to remove' ((Test-Path -LiteralPath $caseFile) -and $o -match 'removed 0 \|' -and $o -notmatch '(?m)^\s*removed  ') $true
            # H2: renamed and edited by the framework, target unedited: an update from the old spelling's baseline.
            $syncSrc = SyncSource 'SyncSourceCaseEdit' @('skills/Foo/SKILL.md')
            $t = SyncTarget 'case-edit' $null $null
            CaseMv 'skills/Foo' 'skills/foo'; SyncWrite $syncSrc $newRel $v2
            $o = SyncUpdate
            $bak = @(Get-ChildItem (Join-Path $t.Path '.claude/.framework-backup') -Recurse -File -ErrorAction SilentlyContinue | Where-Object Name -eq 'SKILL.md')
            Check 'framework-sync: a case-only rename the framework also edited updates an unedited target' ($o -match "updated  $([regex]::Escape($newRel))" -and $o -match 'conflicts 0' -and (SyncRead $newRel) -eq $v2 -and -not (Test-Path -LiteralPath "$caseFile.framework-new")) $true
            Check 'framework-sync: ... backing up the old version' ($bak.Count -eq 1 -and [IO.File]::ReadAllText($bak[0].FullName) -eq $oldText) $true
            $o = SyncUpdate
            Check 'framework-sync: ... and the next update has nothing to do' ($o -match 'updated 0 \| unchanged 2 \| kept local edits 0 \| removed 0 \| conflicts 0') $true
            # H3: renamed and edited by the framework, target edited too: a conflict against the old baseline.
            $syncSrc = SyncSource 'SyncSourceCaseConflict' @('skills/Foo/SKILL.md')
            $t = SyncTarget 'case-conflict' $null $null
            SyncWrite $t.Path $oldRel $mine
            CaseMv 'skills/Foo' 'skills/foo'; SyncWrite $syncSrc $newRel $v2
            $o = SyncUpdate
            Check 'framework-sync: a case-only rename edited on both sides is a conflict with the old baseline' ($o -match "CONFLICT $([regex]::Escape($newRel))" -and (SyncRead "$newRel.framework-new") -eq $v2 -and (SyncRead $newRel) -eq $mine -and ((SyncKeys $newRel) -join ',') -ceq "$newRel=$(SyncHash $oldText)") $true
            SyncWrite $t.Path $newRel $v2
            $o = SyncUpdate
            Check 'framework-sync: ... resolved to the new content, the next update clears it' ($o -match 'unchanged 2 \|' -and $o -match 'conflicts 0' -and -not (Test-Path -LiteralPath "$caseFile.framework-new")) $true
            # H4: renamed only, target edited: a kept local edit.
            $syncSrc = SyncSource 'SyncSourceCaseKept' @('skills/Foo/SKILL.md')
            $t = SyncTarget 'case-kept' $null $null
            SyncWrite $t.Path $oldRel $mine
            CaseMv 'skills/Foo' 'skills/foo'
            $o = SyncUpdate
            Check 'framework-sync: a case-only rename of a locally edited file keeps the edit and the old baseline' ($o -match 'kept local edits 1 \|' -and $o -match 'conflicts 0' -and $o -notmatch '(?m)^\s*removed  ' -and (SyncRead $newRel) -eq $mine -and ((SyncKeys $newRel) -join ',') -ceq "$newRel=$(SyncHash $oldText)") $true
            # H5: the on-disk name keeps its old case; a later retirement still reports the folder in a dry run.
            $syncSrc = SyncSource 'SyncSourceCaseFile' @('skills/Foo/A.md')
            $t = SyncTarget 'case-file' $null $null
            CaseMv 'skills/Foo/A.md' 'skills/Foo/a.md'
            $o = SyncUpdate
            git -C $syncSrc rm -q -r -f .claude/skills/Foo 2>&1 | Out-Null
            $dry = SyncLines (SyncUpdate @('-DryRun'))
            $real = SyncLines (SyncUpdate)
            Check 'framework-sync: after a case-only file rename, a dry run reports what the update removes' ($dry -ceq $real -and $real -match 'removed  \.claude/skills/Foo/ \(empty folder\)' -and -not (Test-Path -LiteralPath (Join-Path $t.Path '.claude/skills/Foo'))) $true
            # H6: a manifest holding both spellings (written where case does not fold) loads without a throw.
            $syncSrc = SyncSource 'SyncSourceCaseCollide' @('skills/foo/SKILL.md')
            $t = SyncTarget 'case-collide' $null $null
            $mf = Join-Path $t.Path '.claude/.framework-manifest.json'
            [IO.File]::WriteAllText($mf, ([IO.File]::ReadAllText($mf).Replace("`"$newRel`": `"", "`"$oldRel`": `"$('0' * 64)`",`n    `"$newRel`": `"")))
            Check 'framework-sync: the fixture manifest holds both spellings' ((SyncKeys $newRel).Count) 2
            SyncWrite $syncSrc $newRel $v2
            $o = SyncUpdate
            Check 'framework-sync: a manifest key colliding by case: the source spelling''s baseline wins' ($LASTEXITCODE -eq 0 -and $o -match 'updated 1 \|' -and $o -match 'removed 0 \| conflicts 0' -and (SyncRead $newRel) -eq $v2 -and ((SyncKeys $newRel) -join ',') -ceq "$newRel=$(SyncHash $v2)") $true
        }
        # Where case does not fold, Foo/ and foo/ are two folders: a Windows folder made case-sensitive stands in for Linux.
        function SyncTargetCs([string]$Name) {
            $p = Join-Path $tmp "sync-$Name"
            New-Item -ItemType Directory -Force $p | Out-Null
            $why = ''
            if (Get-Command fsutil -CommandType Application -ErrorAction SilentlyContinue) { $why = (fsutil file setCaseSensitiveInfo $p enable 2>&1) -join ' ' }
            [IO.File]::WriteAllText((Join-Path $p 'cs-probe'), '')
            $folds = Test-Path -LiteralPath (Join-Path $p 'CS-PROBE')
            Remove-Item -LiteralPath (Join-Path $p 'cs-probe')
            if ($folds) { return "this file system folds case and the folder could not be made case-sensitive: $why" }
            New-Repo $p
            $o = & $pwsh -NoProfile -NonInteractive -File $syncTool -Mode Install -SourceRoot $syncSrc -Target $p 2>&1
            @{ Path = $p; Code = $LASTEXITCODE; Out = (Join-Output $o) }
        }
        $syncSrc = SyncSource 'SyncSourceCs' @('skills/Foo/SKILL.md')
        $t = SyncTargetCs 'cs-rename'
        if ($t -is [string]) { Write-Output "SKIP  framework-sync: case-only renames where case does not fold ($t)" }
        else {
            # H7: renamed only: the old spelling is another file, retired with its folder.
            CaseMv 'skills/Foo' 'skills/foo'
            $dryOut = SyncUpdate @('-DryRun'); $o = SyncUpdate
            Check 'framework-sync: where case does not fold, a case-only rename retires the old file and folder' ($o -match 'added 1 \|' -and $o -match "removed  $([regex]::Escape($oldRel)) \(retired" -and $o -match 'removed  \.claude/skills/Foo/ \(empty folder\)' -and (SyncRead $newRel) -eq $oldText -and -not (Test-Path -LiteralPath (Join-Path $t.Path '.claude/skills/Foo'))) $true
            Check 'framework-sync: ... and the dry run reports the same' ((SyncLines $dryOut) -ceq (SyncLines $o) -and $dryOut -match 'added 1 \|') $true
            # H8: renamed and edited by the framework, old file edited locally: both stay, each with its own baseline.
            $syncSrc = SyncSource 'SyncSourceCsKept' @('skills/Foo/SKILL.md')
            $t = SyncTargetCs 'cs-kept'
            SyncWrite $t.Path $oldRel $mine
            CaseMv 'skills/Foo' 'skills/foo'; SyncWrite $syncSrc $newRel $v2
            $o = SyncUpdate
            Check 'framework-sync: ... an edited old spelling is kept beside the new one, each with its own baseline' ($o -match "retired but locally edited, kept: $([regex]::Escape($oldRel))" -and (SyncRead $oldRel) -eq $mine -and (SyncRead $newRel) -eq $v2 -and (SyncKeys $newRel).Count -eq 2 -and (SyncKeys $newRel) -ccontains "$oldRel=$(SyncHash $oldText)" -and (SyncKeys $newRel) -ccontains "$newRel=$(SyncHash $v2)") $true
            SyncWrite $syncSrc $newRel $v3
            $o = SyncUpdate
            Check 'framework-sync: ... and a later framework edit to the new spelling is an update, not a conflict' ($o -match "updated  $([regex]::Escape($newRel))" -and $o -cnotmatch 'CONFLICT' -and $o -match 'conflicts 0' -and (SyncRead $newRel) -eq $v3 -and (SyncRead $oldRel) -eq $mine) $true
        }
        $syncSrc = $savedSrc
        # The framework's own .gitignore and .gitattributes: the records lines reach a target, the framework-only block does not.
        $savedSrc = $syncSrc
        $syncSrc = Join-Path $tmp 'SyncSourceReal'
        New-Repo $syncSrc
        New-Item -ItemType Directory -Force (Join-Path $syncSrc '.claude') | Out-Null
        [IO.File]::WriteAllText((Join-Path $syncSrc '.claude/settings.json'), '{}')
        [IO.File]::WriteAllText((Join-Path $syncSrc '.claude/x.md'), "x`n")
        Copy-Item (Join-Path $hooks '../../.gitignore'), (Join-Path $hooks '../../.gitattributes') $syncSrc
        git -C $syncSrc add .claude .gitignore .gitattributes 2>&1 | Out-Null
        $t = SyncTarget 'records' $null $null
        $gi = SyncText $t '.gitignore'
        $missing = @('.workflow/records.db*', '.workflow/ledger.db*', '.workflow/ledger.corrupt-*.db*', '.workflow/rounds.migrated-*.json', '.workflow/rounds.pending-*.json') | Where-Object { $gi -notmatch "(?m)^$([regex]::Escape($_))\r?$" }
        Check 'framework-sync: the records ignore lines reach the target' (@($missing) -join ', ') ''
        Check 'framework-sync: ... the framework-only lines do not' ($gi -match 'framework-backlog') $false
        $bad = foreach ($j in '.workflow/bugs.jsonl', '.workflow/backlog.jsonl', '.workflow/debt.jsonl', '.workflow/features.jsonl', '.workflow/framework-backlog.jsonl', '.workflow/features/x/log.csv', 'Assets/X/DEBT.csv', 'Assets/X/NOTES.csv') {
            $attrs = [string](git -C $t.Path check-attr merge eol -- $j)
            if ($attrs -notmatch 'merge: union' -or $attrs -notmatch 'eol: lf') { $j }
            git -C $t.Path check-ignore -q -- $j 2>$null
            if ($LASTEXITCODE -eq 0) { "$j ignored" }
        }
        Check 'framework-sync: ... every journal and CSV table there is union, LF and tracked' (@($bad) -join ', ') ''
        Check 'framework-sync: ... ledger.db and records.db are ignored there' (@(git -C $t.Path check-ignore .workflow/ledger.db .workflow/records.db) -join ',') '.workflow/ledger.db,.workflow/records.db'
        Check 'framework-sync: ... with no warning' ($t.Out -match '(?i)warning') $false
        $t = SyncTarget 'records-ignored' $null ".workflow/*.jsonl`n"
        Check 'framework-sync: an ignored records journal warns, naming it' ($t.Out -match 'features\.jsonl is ignored' -and $t.Out -match 'feature registry journal') $true
        $syncSrc = $savedSrc
    }
    $env:CLAUDE_PROJECT_DIR = $proj
    Remove-Item Env:HOOK_TEST_XERJ
    $bugRoot = $proj
    $pyCache = Join-Path $proj '.memory/.state/python.txt'

    # verify-on-edit
    Check 'verify-on-edit ignores files outside .claude' (Invoke-Hook 'verify-on-edit.ps1' @{ tool_input = @{ file_path = "$proj/Assets/A.cs" } }).Code 0
    Check 'verify-on-edit ignores writes inside an agent worktree' (Invoke-Hook 'verify-on-edit.ps1' @{ tool_input = @{ file_path = "$proj/.claude/worktrees/agent-x/.workflow/evidence/r.md" } }).Code 0

    # verify-layer skill format: a copy runs on a planted layer, because the script takes its root from its own path
    $vl = Join-Path $tmp 'VerifyLayer'
    $vlSkills = Join-Path $vl '.claude/skills'
    New-Item -ItemType Directory -Force (Join-Path $vl '.claude/agents'), (Join-Path $vl '.claude/rules'), (Join-Path $vl '.claude/hooks'), (Join-Path $vlSkills 'verify-layer/scripts') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/verify-layer/scripts/verify.ps1') (Join-Path $vlSkills 'verify-layer/scripts')
    Copy-Item (Join-Path $hooks 'common.ps1'), (Join-Path $hooks 'verify-on-edit.ps1') (Join-Path $vl '.claude/hooks')
    Set-Content (Join-Path $vl 'CLAUDE.md') '# Layer'
    Set-Content (Join-Path $vl 'README.md') '# Layer'
    function Verify([string]$File = '') {
        $verifyArgs = if ($File) { @('-File', $File) } else { @() }
        $out = & $shell -NoProfile -NonInteractive -File (Join-Path $vlSkills 'verify-layer/scripts/verify.ps1') @verifyArgs 2>&1
        return @{ Code = $LASTEXITCODE; Out = ($out -join "`n") }
    }
    function VerifyEdit([string]$Path) {
        $json = @{ tool_input = @{ file_path = $Path } } | ConvertTo-Json -Depth 5 -Compress
        $json | & $shell -NoProfile -NonInteractive -File (Join-Path $vl '.claude/hooks/verify-on-edit.ps1') 2>&1 | Out-Null
        $LASTEXITCODE
    }
    $okDesc = 'Clean.Symbol, Other.Member. Use when checking the fixture.'
    # A template-shaped skill. Each plant changes $Desc or appends $Extra, so the planted line is the only violation.
    function VSkill([string]$Name, [string[]]$Extra = @(), [string]$Desc = $okDesc) {
        $dir = Join-Path $vlSkills $Name
        New-Item -ItemType Directory -Force (Join-Path $dir 'references'), (Join-Path $dir 'scripts') | Out-Null
        Set-Content (Join-Path $dir 'references/topic.md') "# Topic`n`n- A fact."
        Set-Content (Join-Path $dir 'scripts/x.ps1') '# Prints x.'
        Set-Content (Join-Path $dir 'scripts/test_x.py') '# The test of x.'
        Set-Content (Join-Path $dir 'checklist.md') "# Checklist`n`n- [ ] **Done:** it ran."
        $text = @('---', "name: $Name", "description: `"$Desc`"", 'user-invocable: false', '---', '', '# Subject', '',
            '- **Not for:** the layer check (`verify-layer`).', '- **Docs:** https://example.com/docs/ - one caveat.', '',
            '## References', '- **[topic.md](references/topic.md):** on a symptom.', '',
            '## Scripts', '- **[x.ps1](scripts/x.ps1):** run `pwsh -NoProfile -File "${CLAUDE_SKILL_DIR}/scripts/x.ps1"` -> prints x.', '',
            '## Steps', '1. **First:** do it.', '   - **Nested:** titled too.', '2. **Final check:** walk [checklist.md](checklist.md) before returning.', '',
            '## Data', '| Axis | Choice |', '|---|---|', '| a | b |', '',
            '## Never', '- **`Verified` evidence:** a backticked title, as in agent-protocol.', '- **Verified before shipping:** no colon after the word.', '',
            '## Output', '```', '## Subject', 'Status: Done', 'Free text a fence may hold.', '- an untitled bullet in a fence', '```', '',
            '## Example', '- **"Wrong request":** declined - why; did this instead.', '') + $Extra
        Set-Content (Join-Path $dir 'SKILL.md') ($text -join "`n")
    }
    function VRel([string]$Name) { ".claude/skills/$Name/SKILL.md" }
    function VFail([string]$Name) { "FAIL  \.claude/skills/$Name/SKILL\.md: " }
    # What a fresh Windows checkout gives under core.autocrlf: the whole skill folder in CRLF.
    function ToCrlf([string]$Name) {
        foreach ($f in Get-ChildItem (Join-Path $vlSkills $Name) -Recurse -File) {
            [IO.File]::WriteAllText($f.FullName, ([IO.File]::ReadAllText($f.FullName) -replace '\r?\n', "`r`n"))
        }
    }

    # verify-layer: a clean template-shaped skill passes, and its exceptions stay exceptions
    VSkill 'clean-skill'
    VSkill 'crlf-skill'
    ToCrlf 'crlf-skill'
    Check 'verify: the CRLF fixture has no bare LF' ([IO.File]::ReadAllText((Join-Path $vlSkills 'crlf-skill/SKILL.md')) -notmatch '(?<!\r)\n') $true
    $r = Verify (VRel 'clean-skill')
    Check 'verify: a clean template-shaped skill passes per file with no output line' ($r.Code -eq 0 -and $r.Out -cnotmatch 'WARN|FAIL') $true
    $r = Verify (VRel 'crlf-skill')
    Check 'verify: a CRLF copy of it passes per file with no output line' ($r.Code -eq 0 -and $r.Out -cnotmatch 'WARN|FAIL') $true
    $r = Verify
    Check 'verify: ... and on a whole-layer run' ($r.Code -eq 0 -and $r.Out -cnotmatch 'WARN|FAIL' -and $r.Out -match 'verify-layer: OK \(0 warning\(s\)\)') $true
    # framework-sync.ps1 backs replaced and retired files up under .claude/.framework-backup/: old copies, not the layer.
    $vlBackup = Join-Path $vl '.claude/.framework-backup'
    New-Item -ItemType Directory -Force (Join-Path $vlBackup '20260101T000000Z/.claude/skills/x') | Out-Null
    Set-Content (Join-Path $vlBackup '20260101T000000Z/.claude/skills/x/SKILL.md') "---`nname: y`n---`n`n- **Tweens:** per ``dotween-tweening``."
    $r = Verify
    Check 'verify: a retired skill name in the framework-sync backup does not fail a whole-layer run' ($r.Code -eq 0 -and $r.Out -cnotmatch 'WARN|FAIL') $true
    $r = Verify '.claude/.framework-backup/20260101T000000Z/.claude/skills/x/SKILL.md'
    Check 'verify: ... and -File on it passes with no check' ($r.Code -eq 0 -and $r.Out -cnotmatch 'WARN|FAIL') $true
    # Only the real top-level .claude/.framework-backup/ is exempt (FW-0052): a '..' path out of it, a lookalike folder
    # and a nested .framework-backup are the layer.
    VSkill 'backup-dotdot' @('- **Tweens:** per `dotween-tweening`.')
    $r = Verify '.claude/.framework-backup/../skills/backup-dotdot/SKILL.md'
    Check 'verify fails per file: a retired skill name in a file reached by .. out of the backup' ($r.Code -eq 1 -and $r.Out -match "$(VFail 'backup-dotdot')references retired skill 'dotween-tweening'") $true
    Check 'verify-on-edit blocks an edit given as a .. path out of the backup' (VerifyEdit (Join-Path $vl '.claude/.framework-backup/../skills/backup-dotdot/SKILL.md')) 2
    Check 'verify-on-edit blocks an edit given as a .. path out of an agent worktree' (VerifyEdit (Join-Path $vl '.claude/worktrees/../skills/backup-dotdot/SKILL.md')) 2
    Remove-Item -Recurse -Force (Join-Path $vlSkills 'backup-dotdot')
    New-Item -ItemType Directory -Force (Join-Path $vl '.claude/.framework-backup-old'), (Join-Path $vlSkills 'backup-nested/.framework-backup') | Out-Null
    Set-Content (Join-Path $vl '.claude/.framework-backup-old/y.md') "- **Tweens:** per ``dotween-tweening``."
    Set-Content (Join-Path $vlSkills 'backup-nested/.framework-backup/y.md') "- **Tweens:** per ``dotween-tweening``."
    $r = Verify
    Check 'verify fails a whole-layer run: a retired skill name in a lookalike .framework-backup-old folder' ($r.Code -eq 1 -and $r.Out -match "FAIL  \.claude/\.framework-backup-old/y\.md: references retired skill 'dotween-tweening'") $true
    Check 'verify fails a whole-layer run: a retired skill name in a nested .framework-backup folder' ($r.Code -eq 1 -and $r.Out -match "FAIL  \.claude/skills/backup-nested/\.framework-backup/y\.md: references retired skill 'dotween-tweening'") $true
    Remove-Item -Recurse -Force (Join-Path $vl '.claude/.framework-backup-old'), (Join-Path $vlSkills 'backup-nested')
    Remove-Item -Recurse -Force $vlBackup  # later whole-layer runs count plants exactly
    VSkill 'trigger-field' @() 'Foo.Bar and Baz.Qux only.'
    $f = Join-Path $vlSkills 'trigger-field/SKILL.md'
    Set-Content $f ((Get-Content $f -Raw) -replace 'user-invocable: false', "when_to_use: `"checking the fixture`"`nuser-invocable: false")
    Check 'verify: when_to_use counts as the Use trigger' (Verify (VRel 'trigger-field')).Code 0
    # The retired route token (BUG-0011): a bare gd route names nobody; main-gd and git's %gd format pass.
    VSkill 'route-gd' @('- **Route:** `Routed to: <agent | gd>` per finding.')
    $r = Verify (VRel 'route-gd')
    Check 'verify fails per file: a retired gd route' ($r.Code -eq 1 -and $r.Out -match "$(VFail 'route-gd')retired route 'gd'") $true
    VSkill 'route-main-gd' @('- **Route:** `Next: main-gd`, and git log format `%gd`.')
    Check 'verify: main-gd and %gd are not a retired route' (Verify (VRel 'route-main-gd')).Code 0
    Remove-Item -Recurse -Force (Join-Path $vlSkills 'route-gd'), (Join-Path $vlSkills 'route-main-gd')  # later whole-layer runs count plants exactly
    # A retired vendor-doc skill (skill-pruning) fails as a whole token; a unity:* plugin skill and prose names pass.
    VSkill 'retired-skill' @('- **Tweens:** per `dotween-tweening`.')
    $r = Verify (VRel 'retired-skill')
    Check 'verify fails per file: a retired skill name' ($r.Code -eq 1 -and $r.Out -match "$(VFail 'retired-skill')references retired skill 'dotween-tweening'") $true
    VSkill 'plugin-skill-ok' @('- **UI:** `unity:ui-ugui` for uGUI; UI Toolkit stays prose.')
    Check 'verify: unity:ui-ugui and uGUI are not a retired skill' (Verify (VRel 'plugin-skill-ok')).Code 0
    Remove-Item -Recurse -Force (Join-Path $vlSkills 'retired-skill'), (Join-Path $vlSkills 'plugin-skill-ok')  # later whole-layer runs count plants exactly
    # The guard reads every text file a run visits: skill scripts/ and workflows too. A package id is no skill name.
    VSkill 'retired-in-cs' @('- **Sample:** [Sample.cs](scripts/Sample.cs).')
    Set-Content (Join-Path $vlSkills 'retired-in-cs/scripts/Sample.cs') '// Adapted from unity-addressables.'
    $csFail = "FAIL  \.claude/skills/retired-in-cs/scripts/Sample\.cs: references retired skill 'unity-addressables'"
    $r = Verify '.claude/skills/retired-in-cs/scripts/Sample.cs'
    Check 'verify fails per file: a retired skill name in a skill scripts/*.cs' ($r.Code -eq 1 -and $r.Out -match $csFail) $true
    $r = Verify
    Check 'verify fails on a whole-layer run: a retired skill name in a skill scripts/*.cs' ($r.Code -eq 1 -and $r.Out -match $csFail) $true
    $vlFlows = Join-Path $vl '.claude/workflows'
    New-Item -ItemType Directory -Force $vlFlows | Out-Null
    Set-Content (Join-Path $vlFlows 'retired.js') "export const meta = { name: 'retired' }`n// per netcode-for-gameobjects"
    $r = Verify '.claude/workflows/retired.js'
    Check 'verify fails per file: a retired skill name in a workflow .js' ($r.Code -eq 1 -and $r.Out -match "FAIL  \.claude/workflows/retired\.js: references retired skill 'netcode-for-gameobjects'") $true
    VSkill 'package-id-ok' @('- **Package:** https://docs.unity3d.com/Packages/com.unity.ugui@2.0/manual/ for `com.unity.ugui`.')
    Check 'verify: the package id com.unity.ugui is not the retired skill ugui' (Verify (VRel 'package-id-ok')).Code 0
    Remove-Item -Recurse -Force (Join-Path $vlSkills 'retired-in-cs'), (Join-Path $vlSkills 'package-id-ok'), $vlFlows  # later whole-layer runs count plants exactly
    VSkill 'preloaded-skill' @() 'Foo.Bar and Baz.Qux only.'
    Set-Content (Join-Path $vl '.claude/agents/fixture-agent.md') "---`nname: fixture-agent`ndescription: A fixture.`ntools: Read`nskills:`n  - preloaded-skill`n---`n`n# Fixture"
    Check 'verify: a skill an agent preloads needs no Use trigger' (Verify (VRel 'preloaded-skill')).Code 0
    VSkill 'named-in-ref'
    Set-Content (Join-Path $vlSkills 'named-in-ref/scripts/y.ps1') '# Prints y.'
    Set-Content (Join-Path $vlSkills 'named-in-ref/references/topic.md') "# Topic`n`n- Adapt ../scripts/y.ps1."
    Check 'verify: a script named only in a reference passes' (Verify (VRel 'named-in-ref')).Code 0
    VSkill 'short-fence'
    Set-Content (Join-Path $vlSkills 'short-fence/references/short.md') (@('# Short', '```') + (1..14 | ForEach-Object { "line $_" }) + '```')
    Check 'verify: a 14-line reference fence passes' (Verify '.claude/skills/short-fence/references/short.md').Code 0
    # An unclosed fence runs to the end of the file; the final newline Set-Content adds is no line, so this is 14.
    VSkill 'short-unclosed'
    Set-Content (Join-Path $vlSkills 'short-unclosed/references/short.md') (@('# Short', '```') + (1..14 | ForEach-Object { "line $_" }))
    Check 'verify: an unclosed 14-line reference fence with a final newline passes' (Verify '.claude/skills/short-unclosed/references/short.md').Code 0
    VSkill 'ref-fences-ok'
    $ref8 = @(1..8 | ForEach-Object { "line $_" })
    Set-Content (Join-Path $vlSkills 'ref-fences-ok/references/nested.md') (@('# Nested', '````', '```') + @(1..12 | ForEach-Object { "line $_" }) + @('```', '````'))
    Check 'verify: a nested reference fence of 14 lines passes' (Verify '.claude/skills/ref-fences-ok/references/nested.md').Code 0
    Set-Content (Join-Path $vlSkills 'ref-fences-ok/references/adjacent.md') (@('# Adjacent', '```') + $ref8 + @('```', '```') + $ref8 + '```')
    Check 'verify: two adjacent reference fences count apart' (Verify '.claude/skills/ref-fences-ok/references/adjacent.md').Code 0

    # verify-layer: fences. Their content would fail if read as body; the plants after them are in $plants below.
    $vlLong = '- **Long:** ' + ('x' * 200)
    $fenceNested = @('````', '```', '- an untitled bullet in the inner fence', $vlLong, '```', '- an untitled bullet after the inner fence', '````')
    $fenceTilde = @('~~~', $vlLong, '```', '- an untitled bullet under a lone backtick line', $vlLong, '~~~')
    # A same-character mark with text after it does not close: closing there reads the bullet as body and hides the plant.
    $fenceTrailing = @('```', '``` not a closer', '- an untitled bullet in the fence', '```')
    # A longer mark closes too: demanding the exact length leaves this open and hides the plant.
    $fenceLonger = @('```', '- an untitled bullet in the fence', '````')
    VSkill 'fence-nested' $fenceNested
    $r = Verify (VRel 'fence-nested')
    Check 'verify: a 4-backtick fence holding a 3-backtick fence passes with no output line' ($r.Code -eq 0 -and $r.Out -cnotmatch 'WARN|FAIL') $true
    VSkill 'fence-tilde' $fenceTilde
    $r = Verify (VRel 'fence-tilde')
    Check 'verify: a tilde fence holding 3 backticks passes with no output line' ($r.Code -eq 0 -and $r.Out -cnotmatch 'WARN|FAIL') $true

    # verify-layer: a backticked star in a title, and script folders that are not the skill's own scripts
    VSkill 'title-backtick' @('- **`*.meta` files:** text.')
    Check 'verify: a title may hold a backticked star' (Verify (VRel 'title-backtick')).Code 0
    VSkill 'title-odd-backtick' @('- **A ``` mark:** the fence `code`.', '- **The ` key:** press `Tab` next.')
    Check 'verify: a title may hold an odd backtick run, with a backticked pair after the title' (Verify (VRel 'title-odd-backtick')).Code 0
    VSkill 'checklist-backtick'
    Set-Content (Join-Path $vlSkills 'checklist-backtick/checklist.md') @('# Checklist', '', '- [ ] **`*.meta` files:** present.', '- [ ] **The ` key:** press `Tab` next.')
    Check 'verify: a checklist title takes what a skill title takes' (Verify '.claude/skills/checklist-backtick/checklist.md').Code 0
    VSkill 'ignored-scripts'
    New-Item -ItemType Directory -Force (Join-Path $vlSkills 'ignored-scripts/scripts/__pycache__'), (Join-Path $vlSkills 'ignored-scripts/scripts/.venv/lib') | Out-Null
    Set-Content (Join-Path $vlSkills 'ignored-scripts/scripts/__pycache__/x.cpython-312.pyc') '# Bytecode.'
    Set-Content (Join-Path $vlSkills 'ignored-scripts/scripts/.venv/lib/dep.py') '# A dependency.'
    Check 'verify: __pycache__ and dot-folder files need no name' (Verify (VRel 'ignored-scripts')).Code 0

    # verify-layer: body size does not depend on line endings. Under the budget in LF, over it only through its CRs.
    VSkill 'crlf-size' @(1..310 | ForEach-Object { "- **Item ${_}:** xxxxxx" })
    $sizeBody = [regex]::Match([IO.File]::ReadAllText((Join-Path $vlSkills 'crlf-size/SKILL.md')), '(?s)^---.*?\n---\r?\n(.*)$').Groups[1].Value
    Check 'verify: the size fixture is over budget only with CRs' (($sizeBody -replace '\r', '').Length -le 8000 -and ($sizeBody -replace '\r?\n', "`r`n").Length -gt 8000) $true
    ToCrlf 'crlf-size'
    $r = Verify (VRel 'crlf-size')
    Check 'verify: CRs do not count toward the body size' ($r.Code -eq 0 -and $r.Out -cnotmatch 'WARN|FAIL') $true

    # verify-layer: soft checks only warn, per file and as one count per check on a whole-layer run
    $softDesc = 'Soft.Symbol ' + ('x' * 110) + ' Use when checking.'
    $softBody = @(1..60 | ForEach-Object { "- **Bulk ${_}:** " + ('x' * 140) }) + ('- **Long:** ' + ('x' * 200))
    VSkill 'soft-one' $softBody $softDesc
    VSkill 'soft-two' $softBody $softDesc
    $softChecks = 'description \+ when_to_use > 120 chars', 'list item > 200 chars', 'body > 8000 chars'
    $r = Verify (VRel 'soft-one')
    Check 'soft: exit 0 per file, no FAIL, no count form' ($r.Code -eq 0 -and $r.Out -notmatch 'FAIL|file\(s\):') $true
    foreach ($s in $softChecks) { Check "soft: per-file form: $s" ($r.Out -match "WARN  \.claude/skills/soft-one/SKILL\.md: $s") $true }
    $r = Verify
    Check 'soft: exit 0 on a whole-layer run, no FAIL, no per-file form' ($r.Code -eq 0 -and $r.Out -notmatch 'FAIL|soft-one|soft-two') $true
    foreach ($s in $softChecks) { Check "soft: count form: $s" ($r.Out -match "WARN  2 file\(s\): $s") $true }

    # verify-layer: each promoted check fails on a planted violation, per file and on a whole-layer run
    $vlFence = @('```', '- Known limitations: none', '```')
    $plants = @(
        @('banned-this-skill', 'This skill checks Foo.Bar. Use when checking.', @(), 'description uses a banned phrase'),
        @('banned-comprehensive', 'Comprehensive Foo.Bar. Use when checking.', @(), 'description uses a banned phrase'),
        @('banned-preloaded', 'Foo.Bar. Preloaded by an agent. Use when checking.', @(), 'description uses a banned phrase'),
        @('no-trigger', 'Foo.Bar and Baz.Qux only.', @(), 'description has no Use trigger'),
        @('lowercase-trigger', 'Foo.Bar. use when checking.', @(), 'description has no Use trigger'),
        @('over-250', ('Foo.Bar ' + ('x' * 250) + ' Use when checking.'), @(), 'description \+ when_to_use \d+ > 250 chars'),
        @('latent-concerns', $okDesc, @('- **Latent concerns:** none.'), 'Latent concerns line'),
        @('verified-title', $okDesc, @('- **Verified:** it ran.'), 'Verified or Known limitations bullet'),
        @('limitations-title', $okDesc, @('- **Known limitations:** none.'), 'Verified or Known limitations bullet'),
        @('limitations-in-fence', $okDesc, $vlFence, 'Verified or Known limitations bullet'),
        @('reference-table', $okDesc, @('| Reference | Read when |', '|---|---|', '| a.md | b |'), 'reference or script table'),
        @('script-table', $okDesc, @('| Script | Run |', '|---|---|', '| a.ps1 | b |'), 'reference or script table'),
        @('hardcoded-path', $okDesc, @('- **Run:** `.claude/skills/hardcoded-path/scripts/x.ps1`.'), 'hardcoded script path'),
        @('prose-line', $okDesc, @('A prose paragraph.'), 'untitled list item or prose line'),
        @('plain-bullet', $okDesc, @('- A plain bullet.'), 'untitled list item or prose line'),
        @('star-bullet', $okDesc, @('* **Star:** a star bullet.'), 'untitled list item or prose line'),
        @('nested-bullet', $okDesc, @('- **Parent:** titled.', '  - A plain nested bullet.'), 'untitled list item or prose line'),
        @('numbered-step', $okDesc, @('3. A plain step.'), 'untitled list item or prose line'),
        @('title-bare-star', $okDesc, @('- **A*B:** text.'), 'untitled list item or prose line'),
        @('fence-nested-plant', $okDesc, ($fenceNested + '- A plain bullet after the fence.'), 'untitled list item or prose line'),
        @('fence-tilde-plant', $okDesc, ($fenceTilde + '- A plain bullet after the fence.'), 'untitled list item or prose line'),
        @('fence-trailing-plant', $okDesc, ($fenceTrailing + '- A plain bullet after the fence.'), 'untitled list item or prose line'),
        @('fence-longer-plant', $okDesc, ($fenceLonger + '- A plain bullet after the fence.'), 'untitled list item or prose line')
    )
    foreach ($p in $plants) {
        VSkill $p[0] $p[2] $p[1]
        $r = Verify (VRel $p[0])
        Check "verify fails per file: $($p[0])" ($r.Code -eq 1 -and $r.Out -match "$(VFail $p[0])$($p[3])") $true
    }
    # In a job, so a title pattern that backtracks exponentially fails here instead of hanging the run. Its process runs the
    # check itself and reports its id first: a regex stuck in .NET ignores Stop-Job, so a timeout kills that process.
    function VerifyInJob([string]$File, [int]$Seconds) {
        $job = Start-Job -ArgumentList (Join-Path $vlSkills 'verify-layer/scripts/verify.ps1'), $File -ScriptBlock {
            param($Script, $Target)
            $PID
            $out = & $Script -File $Target 2>&1
            $LASTEXITCODE
            $out -join "`n"
        }
        $finished = [bool](Wait-Job $job -Timeout $Seconds)
        $got = @(Receive-Job $job)
        if (-not $finished -and $got.Count) { Stop-Process -Id $got[0] -Force -ErrorAction SilentlyContinue }
        Remove-Job $job -Force
        @{ TimedOut = -not $finished; Code = $(if ($finished) { $got[1] }); Out = $(if ($finished) { $got[2] }) }
    }
    # Out of $plants and deleted after, so no whole-layer run below reads it.
    VSkill 'backtick-run' @('- **x ' + ('`a` ' * 30) + 'end')
    $r = VerifyInJob (VRel 'backtick-run') 30
    Check 'verify: 30 backticked pairs with no title end finish within 30 s' $r.TimedOut $false
    Check 'verify fails per file: backtick-run' ($r.Code -eq 1 -and $r.Out -match "$(VFail 'backtick-run')untitled list item or prose line") $true
    Remove-Item -Recurse -Force (Join-Path $vlSkills 'backtick-run')
    $r = Verify (VRel 'prose-line')
    $at = (Select-String -LiteralPath (Join-Path $vlSkills 'prose-line/SKILL.md') -SimpleMatch 'A prose paragraph.').LineNumber
    Check 'verify: the untitled FAIL gives the file line number' ($r.Out -match "lines $at\)") $true
    foreach ($vn in 'fence-nested-plant', 'fence-tilde-plant', 'fence-trailing-plant', 'fence-longer-plant') {
        $r = Verify (VRel $vn)
        $at = (Select-String -LiteralPath (Join-Path $vlSkills "$vn/SKILL.md") -SimpleMatch 'A plain bullet after the fence.').LineNumber
        Check "verify: the fence closed, and only the plant after it fails: $vn" ($r.Out -match "lines $at\)") $true
    }
    VSkill 'crlf-prose-line' @('A prose paragraph.')
    ToCrlf 'crlf-prose-line'
    $r = Verify (VRel 'crlf-prose-line')
    $at = (Select-String -LiteralPath (Join-Path $vlSkills 'crlf-prose-line/SKILL.md') -SimpleMatch 'A prose paragraph.').LineNumber
    Check 'verify: a CRLF prose line fails with its file line number' ($r.Code -eq 1 -and $r.Out -match "$(VFail 'crlf-prose-line')untitled list item or prose line \(lines $at\)") $true
    VSkill 'unnamed-script'
    Set-Content (Join-Path $vlSkills 'unnamed-script/scripts/orphan.ps1') '# Named nowhere.'
    $r = Verify (VRel 'unnamed-script')
    Check 'verify fails per file: script not named' ($r.Code -eq 1 -and $r.Out -match "$(VFail 'unnamed-script')script 'orphan\.ps1' not named") $true
    VSkill 'unnamed-nested-script'
    New-Item -ItemType Directory -Force (Join-Path $vlSkills 'unnamed-nested-script/scripts/sub.dir') | Out-Null
    Set-Content (Join-Path $vlSkills 'unnamed-nested-script/scripts/sub.dir/deep.ps1') '# Named nowhere.'
    $r = Verify (VRel 'unnamed-nested-script')
    Check 'verify fails per file: a folder with a dot inside its name is still read' ($r.Code -eq 1 -and $r.Out -match "$(VFail 'unnamed-nested-script')script 'deep\.ps1' not named") $true
    VSkill 'long-fence'
    Set-Content (Join-Path $vlSkills 'long-fence/references/long.md') (@('# Long', '```') + (1..15 | ForEach-Object { "line $_" }) + '```')
    $r = Verify '.claude/skills/long-fence/references/long.md'
    Check 'verify fails per file: a 15-line reference fence' ($r.Code -eq 1 -and $r.Out -match 'FAIL  \.claude/skills/long-fence/references/long\.md: reference has a fenced block of 15\+ lines') $true
    VSkill 'checklist-plain'
    Set-Content (Join-Path $vlSkills 'checklist-plain/checklist.md') @('# Checklist', '', '- [ ] A plain item.')
    $r = Verify '.claude/skills/checklist-plain/checklist.md'
    Check 'verify fails per file: a checklist item with no title' ($r.Code -eq 1 -and $r.Out -match 'FAIL  \.claude/skills/checklist-plain/checklist\.md:3: not a heading') $true
    $longRefs = @(
        @('long-tilde', (@('# Long', '~~~') + (1..15 | ForEach-Object { "line $_" }) + '~~~')),
        # Toggling pairs the outer mark with the inner one and sees two 8-line blocks.
        @('long-nested', (@('# Long', '````') + $ref8 + '```' + $ref8 + '````')),
        # An unclosed fence runs to the end of the file, so its lines count: exactly 15 here, the final newline being no line.
        @('long-unclosed', (@('# Long', '```') + (1..15 | ForEach-Object { "line $_" })))
    )
    foreach ($p in $longRefs) {
        VSkill $p[0]
        Set-Content (Join-Path $vlSkills "$($p[0])/references/long.md") $p[1]
        $r = Verify ".claude/skills/$($p[0])/references/long.md"
        Check "verify fails per file: $($p[0]) reference fence" ($r.Code -eq 1 -and $r.Out -match "FAIL  \.claude/skills/$($p[0])/references/long\.md: reference has a fenced block of 15\+ lines") $true
    }
    $r = Verify
    Check 'verify: a whole-layer run exits 1 on the plants' $r.Code 1
    foreach ($p in $plants) { Check "verify fails whole-layer: $($p[0])" ($r.Out -match "$(VFail $p[0])$($p[3])") $true }
    Check 'verify fails whole-layer: a CRLF prose line' ($r.Out -match "$(VFail 'crlf-prose-line')untitled list item or prose line") $true
    Check 'verify fails whole-layer: script not named' ($r.Out -match "$(VFail 'unnamed-script')script 'orphan\.ps1' not named") $true
    Check 'verify fails whole-layer: a nested script not named' ($r.Out -match "$(VFail 'unnamed-nested-script')script 'deep\.ps1' not named") $true
    Check 'verify fails whole-layer: a 15-line reference fence' ($r.Out -match 'FAIL  \.claude/skills/long-fence/references/long\.md: reference has a fenced block') $true
    foreach ($p in $longRefs) { Check "verify fails whole-layer: $($p[0]) reference fence" ($r.Out -match "FAIL  \.claude/skills/$($p[0])/references/long\.md: reference has a fenced block") $true }
    Check 'verify fails whole-layer: a checklist item with no title' ($r.Out -match 'FAIL  \.claude/skills/checklist-plain/checklist\.md:3: not a heading') $true
    Check 'verify: the whole-layer failure count is the plants and nothing else' ($r.Out -match "$($plants.Count + $longRefs.Count + 5) failure\(s\)") $true
    foreach ($ok in 'clean-skill', 'crlf-skill', 'crlf-size', 'trigger-field', 'preloaded-skill', 'named-in-ref', 'short-fence', 'short-unclosed', 'ref-fences-ok', 'fence-nested', 'fence-tilde', 'title-backtick', 'title-odd-backtick', 'checklist-backtick', 'ignored-scripts', 'soft-one') {
        Check "verify: no FAIL for $ok among the plants" ($r.Out -match "FAIL  [^\n]*/$ok/") $false
    }
    foreach ($s in $softChecks) { Check "soft: still only a count among the plants: $s" ($r.Out -match "WARN  2 file\(s\): $s") $true }
    Check 'verify-on-edit passes an edit of a clean skill' (VerifyEdit (Join-Path $vlSkills 'clean-skill/SKILL.md')) 0
    Check 'verify-on-edit blocks an edit that plants a violation' (VerifyEdit (Join-Path $vlSkills 'plain-bullet/SKILL.md')) 2
    # The raw path a Windows session can send: a lowercase drive letter and forward slashes. An unshortened path skips every check.
    if ($env:OS -eq 'Windows_NT') {
        $rawPath = (Join-Path $vlSkills 'plain-bullet/SKILL.md') -replace '\\', '/'
        $rawPath = $rawPath.Substring(0, 1).ToLowerInvariant() + $rawPath.Substring(1)
        Check 'verify-on-edit blocks an edit given as a lowercase drive and forward slashes' (VerifyEdit $rawPath) 2
    }

    # verify-layer: a long item after a fence still warns, so the fence closed for the size check too. Last: the whole-layer
    # counts above hold only soft-one and soft-two.
    foreach ($p in @(@('fence-nested-long', $fenceNested), @('fence-tilde-long', $fenceTilde))) {
        VSkill $p[0] ($p[1] + $vlLong)
        $r = Verify (VRel $p[0])
        Check "soft: a long item after the fence warns: $($p[0])" ($r.Code -eq 0 -and $r.Out -match 'list item > 200 chars') $true
    }

    # verify-layer: line endings change nothing in the output. An item of exactly the budget warns only if a CR counts; the
    # prose line gives both runs an output to compare, line number included.
    $eolBody = @(('- **Edge:** ' + ('x' * 188)), 'A prose paragraph.')
    VSkill 'eol-lf' $eolBody
    VSkill 'eol-cr' $eolBody
    ToCrlf 'eol-cr'
    $lfRun = Verify (VRel 'eol-lf')
    $crRun = Verify (VRel 'eol-cr')
    Check 'verify: a CRLF copy gives the output of its LF original, name aside' ($lfRun.Out -match 'lines \d+\)' -and $crRun.Code -eq $lfRun.Code -and ($crRun.Out -replace 'eol-cr', 'eol-lf') -ceq $lfRun.Out) $true

    # verify-layer: the table check matches the old table's header only. Last, as above: no whole-layer count below reads these.
    VSkill 'data-table' @('| Reference | Owner |', '|---|---|', '| Reference | a data row |', '| Script | another |', '| Script | Run later |')
    $r = Verify (VRel 'data-table')
    Check 'verify: a data table with Reference or Script as a first cell passes with no output line' ($r.Code -eq 0 -and $r.Out -cnotmatch 'WARN|FAIL') $true
    VSkill 'crlf-table' @('| Script | Run |', '|---|---|', '| a.ps1 | b |')
    ToCrlf 'crlf-table'
    $r = Verify (VRel 'crlf-table')
    Check 'verify fails per file: the old table header in CRLF' ($r.Code -eq 1 -and $r.Out -match "$(VFail 'crlf-table')reference or script table") $true

    # verify-layer: -File on a reference runs the owning skill's script-named check.
    VSkill 'named-then-dropped'
    Set-Content (Join-Path $vlSkills 'named-then-dropped/scripts/y.ps1') '# Prints y.'
    Set-Content (Join-Path $vlSkills 'named-then-dropped/references/topic.md') "# Topic`n`n- Adapt ../scripts/y.ps1."
    Check 'verify: -File on a reference that names the script passes' (Verify '.claude/skills/named-then-dropped/references/topic.md').Code 0
    Set-Content (Join-Path $vlSkills 'named-then-dropped/references/topic.md') "# Topic`n`n- A fact."
    $r = Verify '.claude/skills/named-then-dropped/references/topic.md'
    Check 'verify fails on -File: a reference edit drops the only name of a script' ($r.Code -eq 1 -and $r.Out -match "$(VFail 'named-then-dropped')script 'y\.ps1' not named") $true
    Check 'verify: -File on a named script passes' (Verify '.claude/skills/clean-skill/scripts/x.ps1').Code 0
    # Production passes the raw absolute path, which the trigger must shorten first.
    $droppedRef = Join-Path $vlSkills 'named-then-dropped/references/topic.md'
    Check 'verify-on-edit blocks a reference edit, by absolute path, that drops the only name of a script' (VerifyEdit $droppedRef) 2
    if ($env:OS -eq 'Windows_NT') {
        $rawPath = $droppedRef -replace '\\', '/'
        $rawPath = $rawPath.Substring(0, 1).ToLowerInvariant() + $rawPath.Substring(1)
        Check 'verify-on-edit blocks that edit given as a lowercase drive and forward slashes' (VerifyEdit $rawPath) 2
    }

    # verify-layer: each contract table names what depends on the lost string. Removed after, so no run below reads them.
    $contractRule = Join-Path $vl '.claude/rules/routing.md'
    Set-Content $contractRule '# Routing'
    $r = Verify '.claude/rules/routing.md'
    Check 'verify fails per file: a file missing a hook contract string' ($r.Code -eq 1 -and $r.Out -match "FAIL  \.claude/rules/routing\.md: lost '``records\.py feature extra-round <slug> <counter> \+n --note <the order> --by `"main GD`"``', which hooks/round-cap\.ps1 counts on") $true
    Set-Content $contractRule '# Routing - `records.py feature extra-round <slug> <counter> +n --note <the order> --by "main GD"` - `records.py feature stop-rule <slug> <counter> --extra-dispatch unused`'
    Check 'verify: the same file with the string passes' (Verify '.claude/rules/routing.md').Code 0
    Remove-Item $contractRule
    $workflows = Join-Path $vl '.claude/workflows'
    New-Item -ItemType Directory -Force $workflows | Out-Null
    $gateMarkers = @('export const meta = {}', "lines.push('Mode: workflow')", 'lines.push(`Round: ${round}`)', 'lines.push(`Tree: ${scope.tree}`)')
    Set-Content (Join-Path $workflows 'review-gate.js') $gateMarkers
    $r = Verify '.claude/workflows/review-gate.js'
    Check 'verify fails per file: a workflow missing its review contract string' ($r.Code -eq 1 -and $r.Out -match "FAIL  \.claude/workflows/review-gate\.js: lost 'roundId: round', which /review and workflow review-gate share" -and $r.Out -notmatch 'round-cap') $true
    Set-Content (Join-Path $workflows 'review-gate.js') ($gateMarkers + 'const x = { roundId: round }')
    Check 'verify: the same workflow with the string passes' (Verify '.claude/workflows/review-gate.js').Code 0
    Remove-Item -Recurse -Force $workflows

    # verify-layer: a parent folder named scripts or assets must not hide the layer from a whole-layer run.
    foreach ($parent in 'scripts', 'assets') {
        $pl = Join-Path $tmp "Parents/$parent/Layer"
        $plSkills = Join-Path $pl '.claude/skills'
        New-Item -ItemType Directory -Force (Join-Path $pl '.claude/agents'), (Join-Path $pl '.claude/rules'), (Join-Path $plSkills 'verify-layer/scripts') | Out-Null
        Copy-Item (Join-Path $vlSkills 'verify-layer/scripts/verify.ps1') (Join-Path $plSkills 'verify-layer/scripts')
        Copy-Item -Recurse (Join-Path $vlSkills 'plain-bullet') $plSkills
        $out = & $shell -NoProfile -NonInteractive -File (Join-Path $plSkills 'verify-layer/scripts/verify.ps1') 2>&1
        Check "verify fails whole-layer under a parent folder named ${parent}: a planted violation" ($LASTEXITCODE -eq 1 -and ($out -join "`n") -match "$(VFail 'plain-bullet')untitled list item or prose line") $true
    }

    # verify-layer: in a clean layer, a whole-layer run skips a violating .md under a skill's own scripts/ or assets/, and a
    # skill folder with no SKILL.md has no script check. -File reads the same .md, which proves the plant violates.
    $il = Join-Path $tmp 'InLayer'
    $ilSkills = Join-Path $il '.claude/skills'
    New-Item -ItemType Directory -Force (Join-Path $il '.claude/agents'), (Join-Path $il '.claude/rules'), (Join-Path $ilSkills 'verify-layer/scripts'), (Join-Path $ilSkills 'no-skill-md/scripts'), (Join-Path $ilSkills 'no-skill-md/references') | Out-Null
    $ilVerifier = Join-Path $ilSkills 'verify-layer/scripts/verify.ps1'
    Copy-Item (Join-Path $vlSkills 'verify-layer/scripts/verify.ps1') $ilVerifier
    Copy-Item -Recurse (Join-Path $vlSkills 'clean-skill') $ilSkills
    # Named, so the script check has nothing to say about the plant under scripts/.
    Set-Content (Join-Path $ilSkills 'clean-skill/references/topic.md') "# Topic`n`n- A fact.`n- See notes.md."
    foreach ($sub in 'scripts', 'assets') {
        New-Item -ItemType Directory -Force (Join-Path $ilSkills "clean-skill/$sub") | Out-Null
        Set-Content (Join-Path $ilSkills "clean-skill/$sub/notes.md") '- [broken](missing.md)'
        $out = & $shell -NoProfile -NonInteractive -File $ilVerifier -File ".claude/skills/clean-skill/$sub/notes.md" 2>&1
        Check "verify fails on -File: the .md planted under in-layer ${sub}/" ($LASTEXITCODE -eq 1 -and ($out -join "`n") -match "link 'missing\.md' does not exist") $true
    }
    Set-Content (Join-Path $ilSkills 'no-skill-md/scripts/orphan.ps1') '# Named nowhere.'
    Set-Content (Join-Path $ilSkills 'no-skill-md/references/topic.md') '# Topic'
    foreach ($f in 'references/topic.md', 'scripts/orphan.ps1') {
        & $shell -NoProfile -NonInteractive -File $ilVerifier -File ".claude/skills/no-skill-md/$f" 2>&1 | Out-Null
        Check "verify: -File on $f in a folder with no SKILL.md passes, an unnamed script beside it" $LASTEXITCODE 0
    }
    $out = & $shell -NoProfile -NonInteractive -File $ilVerifier 2>&1
    Check 'verify: a whole-layer run passes over a violating .md in in-layer scripts/ and assets/ and a folder with no SKILL.md' ($LASTEXITCODE -eq 0 -and ($out -join "`n") -cnotmatch 'FAIL') $true
    }

    # Parts: each <name>.tests.ps1 beside this file is dot-sourced here, so it shares Check, Invoke-HookUtf8, $tmp and $fakeKey.
    $parts = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.tests.ps1' -File | Sort-Object Name)
    if ($Part) {
        $parts = @($parts | Where-Object { $_.Name -eq "$Part.tests.ps1" })
        if (-not $parts.Count) { Write-Output "FAIL  part '$Part': no $Part.tests.ps1 beside run.ps1"; $failures++ }
    }
    foreach ($partFile in $parts) {
        Write-Output "Part: $($partFile.Name)"
        . $partFile.FullName
    }

    # The vendor suite needs pwsh 7: a full run starts it as a child and counts its exit code; without pwsh it is an OBS skip, never a pass.
    if (-not $Part) {
        $vendorSuite = Join-Path $hooks '../tools/tests/vendor.tests.ps1'
        if (Test-Path -LiteralPath $vendorSuite) {
            $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($pwsh7) {
                $vsOut = & $pwsh7.Source -NoProfile -NonInteractive -File $vendorSuite 2>&1
                $vsCode = $LASTEXITCODE
                foreach ($line in @($vsOut)) { Write-Output "VS    $line" }
                Check 'vendor suite (pwsh 7 child) passes' $vsCode 0
            }
            else { Observe 'vendor suite' 'skipped: no pwsh 7 on PATH' }
        }
    }
}
catch {
    # A method's exception ends this try: without this line the checks after it were skipped and the suite still read as passed.
    Write-Output "FAIL  suite aborted: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    $failures++
}
finally {
    if ($cpPinned) { [Console]::InputEncoding = $cpIn; [Console]::OutputEncoding = $cpOut }
    Remove-Item Env:CLAUDE_PROJECT_DIR, Env:HOOK_TEST_XERJ, Env:MEM_CAPTURE, Env:XERJ_URL, Env:BUGS_NOW -ErrorAction SilentlyContinue
    if ($null -ne $callerProjectDir) { $env:CLAUDE_PROJECT_DIR = $callerProjectDir }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($failures) { Write-Output "$failures failure(s)"; exit 1 }
Write-Output 'hooks: all tests passed'
exit 0
