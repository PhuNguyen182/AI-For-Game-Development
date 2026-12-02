# PreToolUse Bash|PowerShell on `git push`: block a radius-3 push form, and block when a commit not yet on any
# remote adds a secret, a secret-bearing file (keystore, .env, service-account JSON) or a raw evidence dump.
# -Native <remote> <url>: git's own pre-push hook (.githooks/pre-push), for a push made outside Claude Code. It reads the
# ref lines git sends on stdin and runs the secret and file scans only: radius-3 forms are refused on the Claude path and by
# the Codex rules, and --no-verify stays a human bypass.
param([switch]$Native, [string]$Remote, [string]$Url)
. "$PSScriptRoot/common.ps1"
# Fail closed: an unexpected error must block the push, not let it through unscanned.
trap { Block "Blocked: pre-push scan failed ($_) - the push was not scanned." }

if ($Native) {
    $root = Resolve-GitRoot @((Get-Location).Path) 'push' -AllowBare
    if (-not $root) { Block 'Blocked: pre-push (native) could not name the repository - the push was not scanned.' }
    # One line per ref: <local ref> <local sha> <remote ref> <remote sha>. A deletion sends an all-zero local sha.
    $buffer = New-Object IO.MemoryStream
    $stdin = [Console]::OpenStandardInput()
    try { $stdin.CopyTo($buffer) } finally { $stdin.Dispose() }
    $shas = @()
    foreach ($line in ((New-Object Text.UTF8Encoding $false).GetString($buffer.ToArray()) -split "`r?`n")) {
        if (-not $line.Trim()) { continue }
        $f = @($line.Trim() -split '\s+')
        if ($f.Count -ne 4 -or $f[1] -notmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { Block "Blocked: pre-push (native) cannot read the ref line '$line' git sent - the push was not scanned." }
        if ($f[1] -match '^0+$') { continue }
        $shas += $f[1]
    }
    if (-not $shas.Count) { exit 0 }  # only deletions, or nothing to push
    # Every commit the pushed refs reach that no remote-tracking ref has: what this push can send.
    $range = @('log') + @($shas | Select-Object -Unique) + @('--not', '--remotes', '--diff-merges=first-parent', '--format=')
}
else {
$in = Read-HookInput
if (-not $in) { Block 'Blocked: pre-push received no readable hook input - the push was not scanned.' }
$cmd = [string]$in.tool_input.command
$tool = [string]$in.tool_name
$cwd = Get-GateCwd $in $tool

# The closed list of forms (Read-GateCommand in common.ps1): quoted text and heredoc bodies are not commands, anything else
# that pushes is accepted only in a form whose repository is certain, and refused with the way to re-run it.
$form = Read-GateCommand $cmd $tool $cwd 'push'

# Radius-3 push forms (Find-PushRadius3 in common.ps1), read through quoting, shell wrappers and aliases. First, so a force
# push hears that it is one, not that its spelling is unusual.
$radius = 'a force, delete, mirror, prune, all-tags or anchor-tag push is blast radius 3'
foreach ($p in (Get-GitCalls $cmd ([string](First $cwd (Get-Location).Path)))) {
    $why = if ($p.Why) { $p.Why } elseif ($p.Verb -eq 'push') { Find-PushRadius3 $p.Globals $p.Rest }
    if ($why) { Block "Push blocked: $why ($radius). The main GD runs it: put the exact command under ``Needs main GD``." }
}
if ($form.Kind -eq 'None') {
    # A push through an alias: git-guard refuses it too, but this hook holds the same line when "push" is in the text.
    foreach ($p in (Get-GitCalls $cmd $cwd)) {
        if ($p.Alias -and $p.Verb -eq 'push') { Block 'Push blocked: a push through an alias, which the scan cannot read. Spell out git push.' }
    }
    if (Test-GateCallHit $cmd $cwd 'push') { Block 'Push blocked: a git push in a form the scan cannot read. Re-run it in a simple form: git push ..., git -C <path> push ..., or cd <path> && git push ...' }
    exit 0
}
if ($form.Why) { Block "Push blocked: $($form.Why)" }
# The parser's words as well: the regex above stops at a heredoc operator, and the rest of that line is still arguments.
$why = Find-PushRadius3 $form.Globals $form.Rest
if ($why) { Block "Push blocked: $why ($radius). The main GD runs it: put the exact command under ``Needs main GD``." }

$root = Resolve-GitRoot @($form.Dir) 'push' -AllowBare
if (-not $root) { exit 0 }  # an existing folder outside any repository: the push itself cannot run

# `git push` is auto-allowed for the configured remotes; a URL or path sends the code somewhere no one set up.
$remotes = @(git -C $root remote 2>$null)
$repo = $null; $skip = $false; $isRepo = $false
foreach ($t in @(Get-GitWords $form.Rest)) {
    if ($isRepo) { $repo = $t; break }
    if ($skip) { $skip = $false; continue }
    if ($t -match '^--repo=(.+)$') { $repo = $Matches[1]; break }
    if ($t -eq '--repo') { $isRepo = $true; continue }
    if ($t -in '-o', '--push-option', '--recurse-submodules') { $skip = $true; continue }
    if ($t -like '-*') { continue }
    $repo = $t; break
}
if ($repo -and $remotes -notcontains $repo -and $repo -match '[:/\\@.]') {
    Block "Push blocked: $repo is not a configured remote ($($remotes -join ', ')). Push to a remote by name; adding one is the main GD's call."
}

# A clone made with --mirror, or a forced push refspec in config, turns a plain `git push` into radius 3.
foreach ($row in (git -C $root config --get-regexp '^remote\..+\.(mirror|push)$' 2>$null)) {
    if ($row -match '\.mirror\s+true$' -or $row -match '\.push\s+\+') {
        Block "Push blocked: this repository's config makes every push forced or mirrored ($row). The main GD runs it: put the exact command under ``Needs main GD``."
    }
}

# Every commit on HEAD, a local branch or a tag and on no remote-tracking ref: whatever this push names is among
# them. backup/* anchors are left out: pushing one is refused above, and they may hold pre-rewrite history.
# --diff-merges=first-parent: a merge commit's own changes (a hand-resolved conflict) are scanned too.
$range = @('log', 'HEAD', '--branches', '--exclude=backup/*', '--tags', '--not', '--remotes', '--diff-merges=first-parent', '--format=')
}
$problems = @(Find-AddedSecrets (Get-GitDiffText $root ($range + @('-p', '--unified=0', '--no-color', '--text'))))
# The same file rules as pre-commit (keystore, .env, service-account JSON, raw evidence) on every file those commits add.
$problems += @(Find-ForbiddenFiles $root @(Get-GitRawChanges $root $range))

if ($problems.Count -gt 0) {
    Block ("Push blocked: unpushed commits add secrets or secret-bearing files:`n  " + (($problems | Select-Object -Unique) -join "`n  ") + "`nA secret already committed is in git history: stop and route to cto (rule core.md -> Security).")
}
exit 0
