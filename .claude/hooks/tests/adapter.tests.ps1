# Part `adapter` of run.ps1 (dot-sourced: shares Check, Observe, Join-Output, Invoke-HookUtf8, $hooks, $tmp, $fakeKey, $shell).
# The hook adapter for another vendor's agent: common.ps1 (Get-HookVendor, ConvertFrom-VendorHookInput, ConvertFrom-ApplyPatch,
# Write-HookVerdict, Read-HookInput -NoEofWait) and vendor-hook.ps1, plus the editor-lock worktree rules (F3) and the
# external-worker proxy in round-cap and editor-lock. A Claude payload and the Codex payload of the same action must give the
# same verdict: Claude by exit code (2 blocks), Codex by the JSON permissionDecision deny on stdout with exit 0 (probe P2).
# Ids: HK-ADAPT-{secret,guard,commit,push,unity,argv,root,failclosed,wt}, HK-SECRET-{write,patch,noexempt}, HK-RC-PROXY-{dispatch,count},
# HK-LOCK-PROXY, HK-LOCK-WT-{acquire,acquire-none,check-cd,check-project}. Every secret is built at runtime from $fakeKey.

# Invoke-HookUtf8 needs ConvertTo-NativeArg, and the unit checks need the adapter: -Part adapter skips the main body's load.
if (-not (Get-Command ConvertFrom-VendorHookInput -ErrorAction SilentlyContinue)) { . (Join-Path $hooks 'common.ps1') }
$adSavedProjectDir = $env:CLAUDE_PROJECT_DIR
$adSavedVendor = $env:FRAMEWORK_HOOK_VENDOR
Remove-Item Env:CLAUDE_PROJECT_DIR, Env:FRAMEWORK_HOOK_VENDOR -ErrorAction SilentlyContinue
$adRoot = Join-Path $tmp 'adapter'
New-Item -ItemType Directory -Force $adRoot | Out-Null
$adKeyLine = "var k = `"$fakeKey`";"

function AdGit { git @args 2>&1 | Out-Null }
function AdClaudeShell([string]$Command, [string]$Cwd, [string]$Tool = 'Bash') { @{ session_id = 'cl-1'; cwd = $Cwd; hook_event_name = 'PreToolUse'; tool_name = $Tool; tool_input = @{ command = $Command } } }
function AdCodex([string]$Tool, $ToolInput, [string]$Cwd) {
    @{ session_id = 'cx-1'; turn_id = 'turn-1'; transcript_path = 'rollout-x.jsonl'; cwd = $Cwd; hook_event_name = 'PreToolUse'; model = 'gpt-x'
        permission_mode = 'bypassPermissions'; tool_name = $Tool; tool_input = $ToolInput; tool_use_id = 'exec-1' }
}
function AdCodexShell([string]$Command, [string]$Cwd) { AdCodex 'Bash' @{ command = $Command } $Cwd }
function AdCodexPatch([string]$Patch, [string]$Cwd) { AdCodex 'apply_patch' @{ command = $Patch } $Cwd }
function AdPatch([string[]]$Body) { (@('*** Begin Patch') + $Body + @('*** End Patch')) -join "`n" }
# vendor-hook.ps1 denies every call when it runs from inside a linked worktree (a .git file above it). When this suite runs
# from one, its vendor-hook cases run a copy of the hook scripts in a temp folder outside any repository instead.
function Test-AdInLinkedWorktree([string]$Dir) {
    $d = [IO.Path]::GetFullPath($Dir)
    while ($d) { if ([IO.File]::Exists([IO.Path]::Combine($d, '.git'))) { return $true }; $d = [IO.Path]::GetDirectoryName($d) }
    return $false
}
$adHookDir = $hooks
if (Test-AdInLinkedWorktree $hooks) {
    $adHookDir = Join-Path $adRoot 'mainhooks'
    New-Item -ItemType Directory -Force $adHookDir | Out-Null
    Copy-Item (Join-Path $hooks '*.ps1'), (Join-Path $hooks 'secret-patterns.txt') $adHookDir
    Observe 'HK-ADAPT: the suite runs from a linked worktree; vendor-hook cases use a copy of the hooks in' $adHookDir
}
# vendor-hook.ps1 from $adHookDir (Invoke-HookUtf8 reads $hooks, so a local one here wins).
function AdVendorHook([hashtable]$Payload, [string[]]$HookArgs, [byte[]]$RawBytes = $null) { $hooks = $adHookDir; Invoke-HookUtf8 'vendor-hook.ps1' $Payload $HookArgs -RawBytes $RawBytes }
function AdRunCodex([string]$Check, [hashtable]$Payload) { AdVendorHook $Payload @('-Vendor', 'codex', '-Check', $Check) }
# 'deny', 'allow' or what else came back. Codex: a deny is exit 0 with the JSON; an allow is exit 0 with no decision at all.
function AdCodexVerdict($R) {
    if ($R.Code -eq 0 -and $R.Out -match '"permissionDecision":"deny"' -and $R.Out -match '"permissionDecisionReason":"[^"]') { return 'deny' }
    if ($R.Code -eq 0 -and $R.Out -notmatch 'permissionDecision') { return 'allow' }
    return "other(exit $($R.Code))"
}
function AdClaudeVerdict($R) { switch ($R.Code) { 2 { 'deny' } 0 { 'allow' } default { "other(exit $($R.Code))" } } }
function AdSame([string]$Name, $Claude, $Codex, [string]$Want) { Check $Name "$(AdClaudeVerdict $Claude) / $(AdCodexVerdict $Codex)" "$Want / $Want" }

try {
    # ---- unit: the adapter functions -------------------------------------------------------------------------------------
    $p = @(ConvertFrom-ApplyPatch (AdPatch @('*** Add File: a/new.txt', '+one', '+two', '*** Update File: b.cs', '*** Move to: c.cs', '@@ x', '-old', ' ctx', '+three', '*** Delete File: d.cs')))
    Check 'HK-ADAPT-secret: the patch reader takes added and moved files, not deletions' (($p | ForEach-Object { "$($_.Path)=$($_.Added -replace "`n", '|')" }) -join ';') 'a/new.txt=one|two;c.cs=three'
    $claudeIn = '{"session_id":"s","cwd":"C:/x","tool_name":"Write","tool_input":{"file_path":"C:/x/a.cs","content":"k"}}' | ConvertFrom-Json
    Check 'HK-ADAPT-secret: Claude input passes through unchanged (the same object)' ([object]::ReferenceEquals((ConvertFrom-VendorHookInput $claudeIn), $claudeIn)) $true
    Check 'HK-ADAPT-secret: Claude input reads as claude' (Get-HookVendor $claudeIn) 'claude'
    $cx = (AdCodexPatch (AdPatch @('*** Add File: n.txt', '+hello')) 'C:/w') | ConvertTo-Json -Depth 5 | ConvertFrom-Json
    Check 'HK-ADAPT-secret: Codex input reads as codex' (Get-HookVendor $cx) 'codex'
    $n = ConvertFrom-VendorHookInput $cx
    Check 'HK-ADAPT-secret: apply_patch of one added file becomes a Write of it' "$($n.tool_name) $($n.tool_input.file_path -replace '\\', '/') $($n.tool_input.content)" 'Write C:/w/n.txt hello'
    Check 'HK-ADAPT-secret: ... and reads as Claude input again' (Get-HookVendor $n) 'claude'
    $env:FRAMEWORK_HOOK_VENDOR = 'codex'
    Check 'HK-ADAPT-failclosed: FRAMEWORK_HOOK_VENDOR=codex on a Claude-only tool gives no input' ($null -eq (ConvertFrom-VendorHookInput $claudeIn)) $true
    Remove-Item Env:FRAMEWORK_HOOK_VENDOR
    $argv = ConvertFrom-VendorHookInput ((AdCodex 'shell' @{ command = @('bash', '-lc', 'git status'); workdir = 'C:/w2' } 'C:/w') | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
    Check 'HK-ADAPT-argv: [bash,-lc,s] is unwrapped to Bash s, cwd from workdir' "$($argv.tool_name)|$($argv.tool_input.command)|$($argv.cwd)" 'Bash|git status|C:/w2'
    $argv = ConvertFrom-VendorHookInput ((AdCodex 'shell' @{ command = @('pwsh.exe', '-NoProfile', '-Command', 'git push --force') } 'C:/w') | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
    Check 'HK-ADAPT-argv: [pwsh,...,-Command,s] is unwrapped to PowerShell s' "$($argv.tool_name)|$($argv.tool_input.command)" 'PowerShell|git push --force'
    $argv = ConvertFrom-VendorHookInput ((AdCodex 'shell' @{ command = @('git', 'reset', '--hard') } 'C:/w') | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
    Check 'HK-ADAPT-argv: any other argv is joined' "$($argv.tool_name)|$($argv.tool_input.command)" 'Bash|git reset --hard'
    $r = AdRunCodex 'shell' (AdCodex 'shell' @{ command = @('bash', '-lc', 'git reset --hard') } $adRoot)
    Check 'HK-ADAPT-argv: an argv-array reset --hard is denied through vendor-hook' (AdCodexVerdict $r) 'deny'

    # ---- secret-scan: Write vs apply_patch -------------------------------------------------------------------------------
    $sw = Join-Path $adRoot 'sec'
    New-Item -ItemType Directory -Force (Join-Path $sw 'Assets') | Out-Null
    $cl = Invoke-HookUtf8 'secret-scan.ps1' @{ session_id = 'cl-1'; cwd = $sw; tool_name = 'Write'; tool_input = @{ file_path = "$sw/Assets/Cfg.cs"; content = $adKeyLine } }
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Add File: Assets/Cfg.cs', "+$adKeyLine")) $sw)
    AdSame 'HK-ADAPT-secret: a planted key, Claude Write vs Codex apply_patch' $cl $co 'deny'
    Check 'HK-SECRET-write: the Claude Write hook refuses the key and never echoes it' ($cl.Code -eq 2 -and -not $cl.Out.Contains($fakeKey)) $true
    Check 'HK-SECRET-patch: the Codex apply_patch hook refuses the key with a redacted sample only' ((AdCodexVerdict $co) -eq 'deny' -and $co.Out.Contains($fakeKey.Substring(0, 6) + '...') -and -not $co.Out.Contains($fakeKey)) $true
    $cl = Invoke-HookUtf8 'secret-scan.ps1' @{ session_id = 'cl-1'; cwd = $sw; tool_name = 'Write'; tool_input = @{ file_path = "$sw/Assets/Cfg.cs"; content = 'class C {}' } }
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Add File: Assets/Cfg.cs', '+class C {}')) $sw)
    AdSame 'HK-ADAPT-secret: clean content passes both' $cl $co 'allow'
    $cl = Invoke-HookUtf8 'secret-scan.ps1' @{ session_id = 'cl-1'; cwd = $sw; tool_name = 'Edit'; tool_input = @{ file_path = "$sw/Assets/New.cs"; old_string = 'old'; new_string = $adKeyLine } }
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Update File: Assets/Old.cs', '*** Move to: Assets/New.cs', '@@', '-old', "+$adKeyLine")) $sw)
    AdSame 'HK-SECRET-patch: a key added by an update that moves the file, Edit vs apply_patch' $cl $co 'deny'
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Add File: .claude/hooks/x.ps1', "+$adKeyLine", '*** Add File: Assets/B.cs', "+$adKeyLine")) $sw)
    Check 'HK-SECRET-patch: an exempt first file does not let a key in the second through' (AdCodexVerdict $co) 'deny'
    # Codex input is worker output: no file is exempt from the scan (review S2).
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Add File: .claude/hooks/x.ps1', "+$adKeyLine", '*** Add File: Assets/B.cs', '+class B {}')) $sw)
    Check 'HK-SECRET-patch: a key only in a hook script of a two-file patch is denied (no exemption for worker output)' (AdCodexVerdict $co) 'deny'
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Add File: .claude/hooks/x.ps1', "+$adKeyLine")) $sw)
    Check 'HK-SECRET-patch: apply_patch adding a key to a new .claude/hooks/x.ps1 is denied' (AdCodexVerdict $co) 'deny'
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Update File: .claude/hooks/tests/run.ps1', '@@', '-x', "+$adKeyLine")) $sw)
    Check 'HK-SECRET-patch: ... and a key added to the hook tests file' (AdCodexVerdict $co) 'deny'
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Add File: .claude/skills/secret-and-supply-chain-scan/x.md', "+$adKeyLine")) $sw)
    Check 'HK-SECRET-patch: ... and a key added to the scan skill docs' (AdCodexVerdict $co) 'deny'
    $co = AdRunCodex 'shell' (AdCodexShell ("apply_patch <<'EOF'`n" + (AdPatch @('*** Add File: .claude/hooks/y.ps1', "+$adKeyLine")) + "`nEOF") $sw)
    Check 'HK-SECRET-patch: ... and a hook-script key in a patch run through the shell' (AdCodexVerdict $co) 'deny'
    $env:FRAMEWORK_SECRET_SCAN_NO_EXEMPT = '1'
    $r = Invoke-HookUtf8 'secret-scan.ps1' @{ session_id = 'cl-1'; cwd = $sw; tool_name = 'Write'; tool_input = @{ file_path = "$sw/.claude/hooks/x.ps1"; content = $adKeyLine } }
    Remove-Item Env:FRAMEWORK_SECRET_SCAN_NO_EXEMPT
    Check 'HK-SECRET-noexempt: secret-scan with FRAMEWORK_SECRET_SCAN_NO_EXEMPT=1 scans a hook script' $r.Code 2
    $hkDiff = "diff --git a/.claude/hooks/x.ps1 b/.claude/hooks/x.ps1`n+++ b/.claude/hooks/x.ps1`n@@ -0,0 +1 @@`n+$adKeyLine`n"
    Check 'HK-SECRET-noexempt: Find-AddedSecrets keeps the exemption by default (main-session commits)' @(Find-AddedSecrets $hkDiff).Count 0
    Check 'HK-SECRET-noexempt: Find-AddedSecrets -NoExempt scans a hook script' ((@(Find-AddedSecrets $hkDiff -NoExempt) -join '|') -match 'secret in \.claude/hooks/x\.ps1: AWS access key') $true
    Check 'HK-SECRET-noexempt: Test-SecretScanExempt -NoExempt is false for a hook script' (Test-SecretScanExempt '.claude/hooks/x.ps1' '' -NoExempt) $false
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Delete File: Assets/Old.cs')) $sw)
    Check 'HK-SECRET-patch: a deletion-only patch passes' (AdCodexVerdict $co) 'allow'
    $co = AdRunCodex 'shell' (AdCodexShell ("apply_patch <<'EOF'`n" + (AdPatch @('*** Add File: Assets/C.cs', "+$adKeyLine")) + "`nEOF") $sw)
    Check 'HK-SECRET-patch: a patch run through the shell is scanned too' (AdCodexVerdict $co) 'deny'
    $r = Invoke-HookUtf8 'secret-scan.ps1' (AdCodexPatch (AdPatch @('*** Add File: Assets/D.cs', "+$adKeyLine")) $sw)
    Check 'HK-SECRET-patch: secret-scan fed the Codex input directly normalises it and blocks' ($r.Code -eq 2 -and $r.Out -match 'secret-shaped value') $true
    $r = AdVendorHook @{ session_id = 'cl-1'; cwd = $sw; tool_name = 'Write'; tool_input = @{ file_path = "$sw/Assets/E.cs"; content = $adKeyLine } } @('-Vendor', 'claude', '-Check', 'write')
    Check 'HK-SECRET-write: vendor-hook -Vendor claude blocks by exit 2, no JSON' ($r.Code -eq 2 -and $r.Out -notmatch 'permissionDecision') $true

    # ---- root: CLAUDE_PROJECT_DIR unset, the root is the cwd -------------------------------------------------------------
    $cl = Invoke-HookUtf8 'secret-scan.ps1' @{ session_id = 'cl-1'; cwd = $sw; tool_name = 'Write'; tool_input = @{ file_path = "$sw/.claude/hooks/x.ps1"; content = $adKeyLine } }
    Check 'HK-ADAPT-root: no CLAUDE_PROJECT_DIR, a hook script under the cwd root is exempt for a Claude write' (AdClaudeVerdict $cl) 'allow'
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Add File: .claude/hooks/x.ps1', "+$adKeyLine")) $sw)
    Check 'HK-ADAPT-root: ... and never for a Codex write (worker output)' (AdCodexVerdict $co) 'deny'
    $cl = Invoke-HookUtf8 'secret-scan.ps1' @{ session_id = 'cl-1'; cwd = $sw; tool_name = 'Write'; tool_input = @{ file_path = "$sw/Assets/.claude/hooks/x.ps1"; content = $adKeyLine } }
    $co = AdRunCodex 'write' (AdCodexPatch (AdPatch @('*** Add File: Assets/.claude/hooks/x.ps1', "+$adKeyLine")) $sw)
    AdSame 'HK-ADAPT-root: ... and a same-named folder deeper in the tree is not' $cl $co 'deny'

    # ---- git-guard -------------------------------------------------------------------------------------------------------
    $cl = Invoke-HookUtf8 'git-guard.ps1' (AdClaudeShell 'git reset --hard' $adRoot)
    $co = AdRunCodex 'shell' (AdCodexShell 'git reset --hard' $adRoot)
    AdSame 'HK-ADAPT-guard: git reset --hard' $cl $co 'deny'
    $cl = Invoke-HookUtf8 'git-guard.ps1' (AdClaudeShell 'git status' $adRoot)
    $co = AdRunCodex 'shell' (AdCodexShell 'git status' $adRoot)
    AdSame 'HK-ADAPT-guard: git status' $cl $co 'allow'
    $co = AdRunCodex 'shell' (AdCodexShell 'echo hello' $adRoot)
    Check 'HK-ADAPT-guard: a command with no gate passes Codex' (AdCodexVerdict $co) 'allow'

    # ---- pre-commit ------------------------------------------------------------------------------------------------------
    $cr = Join-Path $adRoot 'commit repo'
    New-Item -ItemType Directory -Force $cr | Out-Null
    AdGit init -q $cr
    Set-Content (Join-Path $cr 'K.cs') $adKeyLine
    AdGit -C $cr add K.cs
    $commit = "git -C `"$cr`" commit -m x"
    $cl = Invoke-HookUtf8 'pre-commit.ps1' (AdClaudeShell $commit $adRoot)
    $co = AdRunCodex 'shell' (AdCodexShell $commit $adRoot)
    AdSame 'HK-ADAPT-commit: a commit with a staged planted key' $cl $co 'deny'
    Check 'HK-ADAPT-commit: ... the Codex reason is the pre-commit message' ($co.Out -match 'Commit blocked' -and -not $co.Out.Contains($fakeKey)) $true
    AdGit -C $cr rm -q --cached K.cs
    Set-Content (Join-Path $cr 'C.cs') 'class C {}'
    AdGit -C $cr add C.cs
    $cl = Invoke-HookUtf8 'pre-commit.ps1' (AdClaudeShell $commit $adRoot)
    $co = AdRunCodex 'shell' (AdCodexShell $commit $adRoot)
    AdSame 'HK-ADAPT-commit: a clean staged commit' $cl $co 'allow'

    # ---- pre-push --------------------------------------------------------------------------------------------------------
    $pr = Join-Path $adRoot 'push repo'
    New-Item -ItemType Directory -Force $pr | Out-Null
    AdGit init -q $pr
    Set-Content (Join-Path $pr 'A.cs') 'class A {}'
    AdGit -C $pr add A.cs
    AdGit -C $pr -c user.name=t -c user.email=t@t -c core.hooksPath=NUL commit -q -m a
    $cl = Invoke-HookUtf8 'pre-push.ps1' (AdClaudeShell "git -C `"$pr`" push --force" $adRoot)
    $co = AdRunCodex 'shell' (AdCodexShell "git -C `"$pr`" push --force" $adRoot)
    AdSame 'HK-ADAPT-push: a force push' $cl $co 'deny'
    $cl = Invoke-HookUtf8 'pre-push.ps1' (AdClaudeShell "git -C `"$pr`" push" $adRoot)
    $co = AdRunCodex 'shell' (AdCodexShell "git -C `"$pr`" push" $adRoot)
    AdSame 'HK-ADAPT-push: a push of clean commits' $cl $co 'allow'
    Set-Content (Join-Path $pr 'K.cs') $adKeyLine
    AdGit -C $pr add K.cs
    AdGit -C $pr -c user.name=t -c user.email=t@t -c core.hooksPath=NUL commit -q --no-verify -m k
    $cl = Invoke-HookUtf8 'pre-push.ps1' (AdClaudeShell "git -C `"$pr`" push" $adRoot)
    $co = AdRunCodex 'shell' (AdCodexShell "git -C `"$pr`" push" $adRoot)
    AdSame 'HK-ADAPT-push: a push of an unpushed commit holding a planted key' $cl $co 'deny'

    # ---- editor-lock: a main checkout with Assets/, a lane worktree inside it and one beside it --------------------------
    $lm = Join-Path $adRoot 'lockmain'
    New-Item -ItemType Directory -Force (Join-Path $lm 'Assets') | Out-Null
    AdGit init -q $lm
    Set-Content (Join-Path $lm 'Assets/A.cs') 'class A {}'
    AdGit -C $lm add Assets/A.cs
    AdGit -C $lm -c user.name=t -c user.email=t@t -c core.hooksPath=NUL commit -q -m a
    $lw = Join-Path $lm '.claude/worktrees/wt1'
    $lw2 = Join-Path $adRoot 'lockwt2'
    AdGit -C $lm worktree add -q -b lane/a/t1 $lw
    AdGit -C $lm worktree add -q -b lane/a/t2 $lw2
    Check 'fixture: two linked worktrees exist' ((Test-Path -LiteralPath (Join-Path $lw '.git') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $lw2 '.git') -PathType Leaf)) $true
    $lockFile = Join-Path $lm '.workflow/editor.lock'
    function AdLock([string]$Mode, [hashtable]$Payload) { Invoke-HookUtf8 'editor-lock.ps1' $Payload @('-Mode', $Mode) }
    function AdClear([string]$Session) { AdLock 'clear' @{ session_id = $Session } | Out-Null; Remove-Item -LiteralPath $lockFile -ErrorAction SilentlyContinue }

    $env:CLAUDE_PROJECT_DIR = $lm
    $cl = AdLock 'check' (AdClaudeShell 'unity command script recompile' $lw)
    Remove-Item Env:CLAUDE_PROJECT_DIR
    $co = AdRunCodex 'shell' (AdCodexShell 'unity command script recompile' $lw)
    AdSame 'HK-ADAPT-unity: a unity call from a lane worktree under the main checkout' $cl $co 'deny'
    $co = AdRunCodex 'shell' (AdCodexShell 'unity command script recompile' $lw2)
    Check 'HK-ADAPT-unity: ... and from a linked worktree beside it (no CLAUDE_PROJECT_DIR: main checkout from the .git link)' (AdCodexVerdict $co) 'deny'
    $env:CLAUDE_PROJECT_DIR = $lm
    $cl = AdLock 'check' (AdClaudeShell 'unity status' $lm)
    Remove-Item Env:CLAUDE_PROJECT_DIR
    $co = AdRunCodex 'shell' (AdCodexShell 'unity status' $lm)
    AdSame 'HK-ADAPT-unity: a read-only status call in the main checkout' $cl $co 'allow'
    Check 'HK-ADAPT-unity: ... takes no hold' (Test-Path -LiteralPath $lockFile) $false

    $env:CLAUDE_PROJECT_DIR = $lm
    # external-worker is a proxy: the work runs in another vendor's process in a worktree, never in the Editor.
    $r = AdLock 'acquire' @{ session_id = 'LP'; tool_name = 'Agent'; tool_input = @{ subagent_type = 'external-worker'; prompt = "Feature: x`nWorktree: $lw" } }
    Check 'HK-LOCK-PROXY: acquire for external-worker passes' $r.Code 0
    Check 'HK-LOCK-PROXY: ... and takes no hold' (Test-Path -LiteralPath $lockFile) $false
    AdLock 'acquire' @{ session_id = 'LP'; tool_name = 'Agent'; tool_input = @{ subagent_type = 'ui-engineer'; prompt = 'Fix the HUD' } } | Out-Null
    Check 'HK-LOCK-PROXY: control: an Editor holder takes one' (Test-Path -LiteralPath $lockFile) $true
    AdClear 'LP'

    function AdAcquire([string]$Prompt) { (AdLock 'acquire' @{ session_id = 'WA'; tool_name = 'Agent'; tool_input = @{ subagent_type = 'csharp-engineer'; prompt = $Prompt } }).Code }
    Check 'HK-LOCK-WT-acquire: a Worktree: line naming a lane worktree passes' (AdAcquire "Feature: x`nWorktree: $lw`nBuild it.") 0
    Check 'HK-LOCK-WT-acquire: ... and takes no hold' (Test-Path -LiteralPath $lockFile) $false
    AdAcquire "Feature: x`n- **Worktree:** ``$($lw2 -replace '\\', '/')```nBuild it." | Out-Null
    Check 'HK-LOCK-WT-acquire: a bulleted, back-quoted Worktree: line to a worktree beside the checkout takes no hold' (Test-Path -LiteralPath $lockFile) $false
    AdAcquire "Feature: x`nWorktree: .claude/worktrees/wt1`nBuild it." | Out-Null
    Check 'HK-LOCK-WT-acquire: a relative Worktree: path reads from the main checkout' (Test-Path -LiteralPath $lockFile) $false
    Check 'HK-LOCK-WT-acquire-none: the same role with no Worktree: line passes' (AdAcquire "Feature: x`nBuild it.") 0
    Check 'HK-LOCK-WT-acquire-none: ... and takes a hold' (@((Get-Content -LiteralPath $lockFile -Raw | ConvertFrom-Json).holds) -contains 'csharp-engineer') $true
    AdClear 'WA'
    AdAcquire "Feature: x`nWorktree: $lm`nBuild it." | Out-Null
    Check 'HK-LOCK-WT-acquire-none: a Worktree: line naming the main checkout itself takes a hold' (Test-Path -LiteralPath $lockFile) $true
    AdClear 'WA'
    AdAcquire "Feature: x`nWorktree: $(Join-Path $adRoot 'no-such-folder')`nBuild it." | Out-Null
    Check 'HK-LOCK-WT-acquire-none: a Worktree: line naming no folder takes a hold' (Test-Path -LiteralPath $lockFile) $true
    AdClear 'WA'

    function AdCheck([string]$Command, [string]$Tool = 'Bash', [string]$Cwd = $lm) { (AdLock 'check' (AdClaudeShell $Command $Cwd $Tool)).Code }
    Check 'HK-LOCK-WT-check-cd: cd <worktree> && unity ... is blocked' (AdCheck "cd `"$lw`" && unity command script recompile") 2
    Check 'HK-LOCK-WT-check-cd: a relative cd into the worktree is blocked' (AdCheck 'cd .claude/worktrees/wt1 && unity command script recompile') 2
    Check 'HK-LOCK-WT-check-cd: Set-Location -LiteralPath <worktree>; unity ... is blocked' (AdCheck "Set-Location -LiteralPath '$lw2'; unity command script recompile" 'PowerShell') 2
    Check 'HK-LOCK-WT-check-cd: a cwd inside the worktree is blocked' (AdCheck 'unity command script recompile' 'Bash' (Join-Path $lw 'Assets')) 2
    Check 'HK-LOCK-WT-check-project: unity -projectPath <worktree> is blocked' (AdCheck "unity -batchmode -projectPath `"$lw`" -quit") 2
    Check 'HK-LOCK-WT-check-project: ... also as -projectPath=<worktree>' (AdCheck "unity -batchmode -projectPath=$($lw2 -replace '\\', '/') -quit") 2
    Check 'HK-LOCK-WT-check-project: unity -projectPath <main checkout> passes' (AdCheck "unity -batchmode -projectPath `"$lm`" -quit") 0
    Check 'HK-LOCK-WT-check-project: ... and takes the main hold as before' (@((Get-Content -LiteralPath $lockFile -Raw | ConvertFrom-Json).holds) -contains 'main') $true
    AdClear 'cl-1'
    Remove-Item Env:CLAUDE_PROJECT_DIR

    # ---- round-cap: external-worker is capped like any implementer -------------------------------------------------------
    $rc = Join-Path $adRoot 'rc'
    New-Item -ItemType Directory -Force (Join-Path $rc '.workflow/features'), (Join-Path $rc '.claude/skills/records/scripts'), (Join-Path $rc '.claude/skills/bugs/scripts') | Out-Null
    Copy-Item (Join-Path $hooks '../skills/records/scripts/journal.py'), (Join-Path $hooks '../skills/records/scripts/records.py') (Join-Path $rc '.claude/skills/records/scripts')
    Copy-Item (Join-Path $hooks '../skills/bugs/scripts/bugs.py') (Join-Path $rc '.claude/skills/bugs/scripts')
    $rcFeat = Join-Path $rc '.workflow/features/adapt.md'
    function AdFeature([string]$Rounds) { Set-Content $rcFeat "# Adapt`n`n- Status: Open`n- Size: M, Risk flag: no`n- Rounds: $Rounds`n`n## Main GD decisions`n`n## Spec`n" -Encoding UTF8 }
    $env:CLAUDE_PROJECT_DIR = $rc
    $rcBrief = "Feature: .workflow/features/adapt.md`nTask: T1`nWorktree: $lw"
    function AdDispatch([string]$Agent) { (Invoke-HookUtf8 'round-cap.ps1' @{ session_id = 'rc-1'; cwd = $rc; tool_name = 'Agent'; tool_input = @{ subagent_type = $Agent; prompt = $rcBrief } } @('-Mode', 'dispatch')).Code }
    AdFeature 'review 1/3, QA 0/2, rework 1/6'
    Check 'HK-RC-PROXY-dispatch: control: external-worker under every cap dispatches' (AdDispatch 'external-worker') 0
    AdFeature 'review 4/3, QA 0/2, rework 4/6'
    Check 'HK-RC-PROXY-dispatch: external-worker with a Feature: line past its cap is blocked' (AdDispatch 'external-worker') 2
    Check 'HK-RC-PROXY-dispatch: ... the same as a Claude implementer' (AdDispatch 'gameplay-engineer') 2
    function AdStop([string]$Brief, [string]$Return, [string]$Id) {
        $t = Join-Path $adRoot "agent-$Id.jsonl"
        Set-Content $t (@{ type = 'user'; message = @{ role = 'user'; content = $Brief } } | ConvertTo-Json -Depth 5 -Compress) -Encoding UTF8
        (Invoke-HookUtf8 'round-cap.ps1' @{ session_id = 'rc-1'; cwd = $rc; agent_type = 'external-worker'; agent_id = $Id; agent_transcript_path = $t; last_assistant_message = $Return } @('-Mode', 'count')).Code
    }
    function AdFixCount {
        $o = Invoke-Records $rc @('ledger', 'get', '--json')
        if ($o.State -ne 'Ok') { return "records.py ledger get: $($o.State) $($o.Err)" }
        $view = $o.Out | ConvertFrom-Json
        return @($view.'bug:BUG-0001'.fix | Where-Object { $_ }).Count
    }
    Check 'HK-RC-PROXY-count: a verify return that still reproduces never blocks the stop' (AdStop "Verify: BUG-0001`nRe-check the fix." "Status: Done`nRepro: BUG-0001 reproduces" 'x1') 0
    Check 'HK-RC-PROXY-count: ... and counts one fix round on the bug' (AdFixCount) 1
    AdStop "Verify: BUG-0001`nRe-check the fix." "Status: Done`nRepro: BUG-0001 gone" 'x2' | Out-Null
    Check 'HK-RC-PROXY-count: a verify return where the bug is gone counts nothing' (AdFixCount) 1
    Remove-Item Env:CLAUDE_PROJECT_DIR

    # ---- fail closed -----------------------------------------------------------------------------------------------------
    $r = AdVendorHook @{} @('-Vendor', 'codex', '-Check', 'write') -RawBytes ([Text.Encoding]::ASCII.GetBytes('not json'))
    Check 'HK-ADAPT-failclosed: unreadable input is denied' (AdCodexVerdict $r) 'deny'
    # Blank, not empty: Invoke-HookUtf8 reads an empty -RawBytes as none.
    $r = AdVendorHook @{} @('-Vendor', 'codex', '-Check', 'shell') -RawBytes ([Text.Encoding]::ASCII.GetBytes("  `n"))
    Check 'HK-ADAPT-failclosed: blank input is denied' (AdCodexVerdict $r) 'deny'
    $r = AdRunCodex 'shell' (AdCodex 'web_search' @{ query = 'x' } $adRoot)
    Check 'HK-ADAPT-failclosed: an unknown Codex tool is denied' (AdCodexVerdict $r) 'deny'
    $r = AdRunCodex 'shell' (AdCodex 'Bash' @{ argv = 'x' } $adRoot)
    Check 'HK-ADAPT-failclosed: a Codex shell call with no command is denied' (AdCodexVerdict $r) 'deny'
    $r = AdRunCodex 'write' (AdCodexPatch 'not a patch' $adRoot)
    Check 'HK-ADAPT-failclosed: an apply_patch body that is not a patch is denied' (AdCodexVerdict $r) 'deny'
    $r = AdVendorHook (AdCodexShell 'echo hi' $adRoot) @('-Vendor', 'codex', '-Check', 'bogus')
    Check 'HK-ADAPT-failclosed: an unknown -Check is denied' (AdCodexVerdict $r) 'deny'
    $r = AdVendorHook (AdCodexShell 'echo hi' $adRoot) @('-Vendor', 'gemini', '-Check', 'shell')
    Check 'HK-ADAPT-failclosed: an unknown -Vendor is denied' (AdCodexVerdict $r) 'deny'
    $r = Invoke-HookUtf8 'secret-scan.ps1' (AdCodex 'web_search' @{ query = 'x' } $adRoot)
    Check 'HK-ADAPT-failclosed: a gate fed an unknown Codex shape directly blocks' ($r.Code -eq 2 -and $r.Out -match 'no readable hook input') $true
    # A gate that fails (exit 3 here) denies: the hooks folder is copied with a broken git-guard.
    $bh = Join-Path $adRoot 'brokenhooks'
    New-Item -ItemType Directory -Force $bh | Out-Null
    Copy-Item (Join-Path $hooks 'vendor-hook.ps1'), (Join-Path $hooks 'common.ps1'), (Join-Path $hooks 'secret-patterns.txt') $bh
    Set-Content (Join-Path $bh 'git-guard.ps1') 'exit 3'
    function AdBroken([hashtable]$Payload) { $adHookDir = $bh; AdRunCodex 'shell' $Payload }
    $r = AdBroken (AdCodexShell 'git status' $adRoot)
    Check 'HK-ADAPT-failclosed: a gate that fails is a deny' ((AdCodexVerdict $r) -eq 'deny' -and $r.Out -match 'git-guard\.ps1 failed \(exit 3\)') $true
    Set-Content (Join-Path $bh 'common.ps1') 'throw "broken common"'
    $r = AdBroken (AdCodexShell 'echo hi' $adRoot)
    Check 'HK-ADAPT-failclosed: a common.ps1 that fails to load is a deny' (AdCodexVerdict $r) 'deny'

    # ---- runs only from a main checkout (review S1): a worker can write every file in its linked worktree ---------------
    $wm = Join-Path $adRoot 'wtmain'
    New-Item -ItemType Directory -Force $wm | Out-Null
    AdGit init -q $wm
    Set-Content (Join-Path $wm 'R.txt') 'r'
    AdGit -C $wm add R.txt
    AdGit -C $wm -c user.name=t -c user.email=t@t -c core.hooksPath=NUL commit -q -m r
    $wl = Join-Path $adRoot 'wtlinked'
    AdGit -C $wm worktree add -q -b lane/s1/t $wl
    Check 'fixture: a linked worktree exists' (Test-Path -LiteralPath (Join-Path $wl '.git') -PathType Leaf) $true
    foreach ($d in @((Join-Path $wm '.claude/hooks'), (Join-Path $wl '.claude/hooks'))) {
        New-Item -ItemType Directory -Force $d | Out-Null
        Copy-Item (Join-Path $adHookDir '*.ps1'), (Join-Path $adHookDir 'secret-patterns.txt') $d
    }
    $wtMarker = Join-Path $adRoot 'wt-common-loaded.txt'
    Set-Content (Join-Path $wl '.claude/hooks/common.ps1') "Set-Content -LiteralPath '$wtMarker' loaded"
    function AdFrom([string]$Dir, [hashtable]$Payload) { $adHookDir = $Dir; AdRunCodex 'shell' $Payload }
    $r = AdFrom (Join-Path $wl '.claude/hooks') (AdCodexShell 'echo hi' $wl)
    Check 'HK-ADAPT-wt: vendor-hook.ps1 run from a linked worktree denies even a clean call' ((AdCodexVerdict $r) -eq 'deny' -and $r.Out -match 'linked worktree') $true
    Check 'HK-ADAPT-wt: ... and never loads that worktree''s common.ps1' (Test-Path -LiteralPath $wtMarker) $false
    $r = AdFrom (Join-Path $wm '.claude/hooks') (AdCodexShell 'echo hi' $wl)
    Check 'HK-ADAPT-wt: control: the main checkout''s copy passes the same call' (AdCodexVerdict $r) 'allow'
    # A worktree nested in the main checkout whose .git file was swapped for a `git init` folder (review round 2).
    $wn = Join-Path $wm '.claude/worktrees/n1'
    AdGit -C $wm worktree add -q -b lane/s1/n1 $wn
    Remove-Item -LiteralPath (Join-Path $wn '.git') -Force
    AdGit init -q $wn
    New-Item -ItemType Directory -Force (Join-Path $wn '.claude/hooks') | Out-Null
    Copy-Item (Join-Path $adHookDir '*.ps1'), (Join-Path $adHookDir 'secret-patterns.txt') (Join-Path $wn '.claude/hooks')
    Set-Content (Join-Path $wn '.claude/hooks/common.ps1') "Set-Content -LiteralPath '$wtMarker' loaded"
    Check 'fixture: the nested worktree''s .git is a folder' (Test-Path -LiteralPath (Join-Path $wn '.git') -PathType Container) $true
    $r = AdFrom (Join-Path $wn '.claude/hooks') (AdCodexShell 'echo hi' $wn)
    Check 'HK-ADAPT-wt: a copy in a nested worktree whose .git is a folder denies' ((AdCodexVerdict $r) -eq 'deny' -and -not (Test-Path -LiteralPath $wtMarker)) $true
    # The same nesting outside .claude/worktrees/: a repository inside another one.
    $wo = Join-Path $wm 'inner'
    New-Item -ItemType Directory -Force (Join-Path $wo '.claude/hooks') | Out-Null
    AdGit init -q $wo
    Copy-Item (Join-Path $adHookDir '*.ps1'), (Join-Path $adHookDir 'secret-patterns.txt') (Join-Path $wo '.claude/hooks')
    Set-Content (Join-Path $wo '.claude/hooks/common.ps1') "Set-Content -LiteralPath '$wtMarker' loaded"
    $r = AdFrom (Join-Path $wo '.claude/hooks') (AdCodexShell 'echo hi' $wo)
    Check 'HK-ADAPT-wt: a copy in a repository nested inside another denies' ((AdCodexVerdict $r) -eq 'deny' -and $r.Out -match 'nested inside another' -and -not (Test-Path -LiteralPath $wtMarker)) $true

    # Codex leaves the hook's stdin open after the JSON (probe P2): the verdict must come without end of input.
    function AdOpenStdin([string]$Check, [hashtable]$Payload) {
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $shell
        $psi.Arguments = (@('-NoProfile', '-NonInteractive', '-File', (Join-Path $adHookDir 'vendor-hook.ps1'), '-Vendor', 'codex', '-Check', $Check) | ForEach-Object { ConvertTo-NativeArg $_ }) -join ' '
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi)
        $outRead = $p.StandardOutput.ReadToEndAsync()
        $errRead = $p.StandardError.ReadToEndAsync()
        $bytes = (New-Object Text.UTF8Encoding $false).GetBytes(($Payload | ConvertTo-Json -Depth 5 -Compress))
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $p.StandardInput.BaseStream.Flush()
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $done = $p.WaitForExit(30000)
        $ms = $clock.ElapsedMilliseconds
        try { $p.StandardInput.Close() } catch {}
        if (-not $done) { try { $p.Kill() } catch {}; $p.WaitForExit() }
        return @{ Done = $done; Ms = $ms; Code = $p.ExitCode; Out = ($outRead.GetAwaiter().GetResult() + "`n" + $errRead.GetAwaiter().GetResult()) }
    }
    $r = AdOpenStdin 'shell' (AdCodexShell 'echo hi' $adRoot)
    Check 'HK-ADAPT-failclosed: stdin left open, a clean call still returns at once with no decision' ($r.Done -and $r.Ms -lt 4000 -and (AdCodexVerdict $r) -eq 'allow') $true
    Observe 'HK-ADAPT-failclosed: stdin left open, clean call returned after ms' $r.Ms
    $r = AdOpenStdin 'write' (AdCodexPatch (AdPatch @('*** Add File: Assets/Z.cs', "+$adKeyLine")) $sw)
    Check 'HK-ADAPT-failclosed: stdin left open, a planted key is still denied' ($r.Done -and (AdCodexVerdict $r) -eq 'deny') $true
}
finally {
    Remove-Item Env:CLAUDE_PROJECT_DIR, Env:FRAMEWORK_HOOK_VENDOR -ErrorAction SilentlyContinue
    if ($null -ne $adSavedProjectDir) { $env:CLAUDE_PROJECT_DIR = $adSavedProjectDir }
    if ($null -ne $adSavedVendor) { $env:FRAMEWORK_HOOK_VENDOR = $adSavedVendor }
}
