<#
.SYNOPSIS
Checks the .claude/ layer: paths resolve, agent and skill frontmatter, skill references, workflows are JS, skill format, reference fences, checklist files, hook contract strings, no retired IDs, agents, skills, paths or namespaces, table widths.
With .claude/vendors/vendors.json: V1 vendor-sync -Check, V2 AGENTS.md size, V3 forbidden primitives and export frontmatter, V4 vendor eligibility, V5 envelope status enum, V6 core.hooksPath (soft), V7 roles without an agent file.
Warn only: size targets (skill description past 120 chars, list item past 200, body past 8,000, agent, rule and CLAUDE.md lengths), an unknown name in an agent, a unity:* plugin skill not installed, V6, and V1 under -File. All else fails, including a description past 250 chars. Exit 0 = pass (warnings allowed), 1 = failure.
.PARAMETER File
Check only this file (used by the PostToolUse hook), plus the owning skill's script-named check for a file under references/. Omit for the whole layer.
#>
param([string]$File)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '../../../..')).Path
$claude = Join-Path $root '.claude'
$fails = [System.Collections.Generic.List[string]]::new()
$warns = [System.Collections.Generic.List[string]]::new()
$soft = [ordered]@{}
function Fail($m) { $fails.Add($m) }
function Warn($m) { $warns.Add($m) }
# Size targets a skill may pass: per file from the edit hook, one count per check on a whole-layer run.
function Soft([string]$rel, [string]$check) {
    if ($File) { Warn "${rel}: $check" } else { $soft[$check] = 1 + [int]$soft[$check] }
}
# Case- and slash-insensitive: the edit hook passes the raw path Claude Code sends (c:\..., C:/...), and an unshortened
# path would skip every agent, skill and rule check.
function Rel($p) {
    $n = ([string]$p) -replace '\\', '/'; $r = ([string]$root) -replace '\\', '/'
    $(if ($n.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)) { $n.Substring($r.Length).TrimStart('/') } else { $n })
}

$Budget = @{ ClaudeMd = 30; AlwaysRules = 100; PathRule = 40; Desc = 250; DescTarget = 120; AgentFile = 50; SkillChars = 8000; BulletChars = 200; RefFence = 15 }
$RetiredAgents = 'unity-engineer', 'assurance-evaluator', 'build-run-engineer', 'build-verification-tester'
# Vendor-doc skills removed by feature skill-pruning: package API comes from the installed version and its docs
# (csharp-standards -> library-conventions.md). Matched case-sensitively as a whole skill token, so unity:ui-ugui,
# com.unity.ugui, uGUI and UI Toolkit do not match. Read in every text file of the layer, scripts/ included; this
# script and the hook suite, which plants the names, are exempt.
$RetiredSkills = @(
    'csvhelper-csv-data', 'dotnet-concurrency-and-async', 'dotnet-memory-and-collections', 'dotween-tweening', 'litmotion-tweening',
    'flexalon-layouts', 'magiconion-rpc-networking', 'memorypack-serialization', 'messagepipe-event-messaging', 'nrandom-random-generation',
    'odin-inspector', 'osa-optimized-scrollview-adapter', 'r3-reactive-extensions', 'stateless-state-machines', 'unitask-async-programming',
    'vcontainer-dependency-injection', 'zlinq-zero-allocation-linq', 'zstring-zero-allocation-strings', 'spine-animation',
    'source-generator-authoring', 'roslyn-analyzer-codefix',
    'unity-2d-physics', 'unity-2d-sprite', 'unity-2d-spriteshape', 'unity-3d-mesh', 'unity-3d-physics', 'unity-addressables',
    'unity-animation', 'unity-audio-mixer', 'unity-burst-compiler', 'unity-camera-fundamentals', 'unity-cinemachine-authoring',
    'unity-collections', 'unity-ecs-architecture', 'unity-entities-graphics', 'unity-hdrp-rendering', 'unity-input-system',
    'unity-job-system-and-burst', 'unity-lighting', 'unity-localization-text', 'unity-mathematics', 'unity-navmesh-navigation',
    'unity-physics', 'unity-post-processing', 'unity-scriptableobject-architecture', 'unity-tilemap', 'unity-transport',
    'unity-urp-rendering',
    'render-pipeline-urp-hdrp', 'shader-authoring', 'compute-shader-vfx', 'vfx-particle-authoring', 'ugui', 'ui-toolkit', 'mobile-safe-area',
    'netcode-for-entities', 'netcode-for-gameobjects',
    'firebase-unity-sdk', 'firebase-app-distribution', 'fastlane-mobile-delivery', 'jenkins-pipeline-authoring')
$RetiredSkillPattern = '(?<![\w:.-])(?:' + (($RetiredSkills | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?![\w-])'
$RetiredSkillExempt = '.claude/skills/verify-layer/scripts/verify.ps1', '.claude/hooks/tests/run.ps1'
$RetiredPaths = '\.claude/(standards|workflows/[a-z-]+\.md|workflows/(references|state|tools)/|rules/(orchestration|task-classification|effort-allocation|execution-loop|security|feature-context-reading|implementation-note|commit-message|language-and-comments|shell-preference|unity-tooling-preference|standards-index)\.md)'
$IdPattern = '\b(?:G[0-9]{1,2}|B[0-9]{1,2}|I[0-9]{1,2}|A[1-5]|V[1-5]|EV[0-4])\b'
# Retired namespace scheme: features use path-derived namespaces (naming-convention.md).
$RetiredNamespace = '\bGame\.(?:Core|Client|Server)\b'
# '**Title:**' in a skill or checklist line. The first branch takes a title with no '*', whatever its backticks: the second
# would swallow ':**' into a pair opened by an odd backtick. The second lets '*' sit in backticks. Its group is atomic: with
# both alternatives open to backtracking, 20 backticked pairs on a line with no title end take 45 s.
$TitlePattern = '\*\*(?:[^*]+|(?>`[^`]*`|[^*])+):\*\*'
# Return strings hooks/round-cap.ps1 counts on: renaming one silently stops the count.
$HookContracts = @{
    '.claude/agents/code-reviewer.md'          = @('Verdict: Approve | Request changes | Needs-decision', '`Severity:`')
    '.claude/agents/security-reviewer.md'      = @('Verdict: Clear | Blocked')
    '.claude/agents/qa-lead.md'                = @('Verdict: Signed off | Not signed off')
    '.claude/agents/playtest-tester.md'        = @('Repro: BUG-#### reproduces | gone')
    '.claude/agents/qa-automation-engineer.md' = @('Repro: BUG-#### reproduces | gone')
    # The withheld forms hooks/log-triage-scan.ps1 lets pass.
    '.claude/agents/log-triage.md' = @('Summary: digest withheld - redaction failed', 'Summary: digest withheld - secret scan unavailable')
    '.claude/skills/agent-protocol/SKILL.md'   = @('Status: Done | Partial | Blocked | Needs-decision | Failed', 'Repro: BUG-#### reproduces | gone', '`Verify: BUG-####`')
    '.claude/skills/code-review-method/SKILL.md' = @('`Request changes`')
    # Brief marker lines and state lines the hook parses.
    '.claude/skills/review/SKILL.md'                        = @('`Round: <n>`', '`Mode: audit`', '`Mode: workflow`', '`Tree: <sha>`', '`Previous tree: <sha>`', '`Target: <path or base>`', '`Bug: BUG-####`',
        '`Feature: .workflow/features/<slug>.md`', '`Verdict:`', '`Request changes`', '`Blocked`', '`records.py ledger get --json`', '`feature:<slug>`', '`bug:<id>`', '`target:<path>`', '`records.py feature counters <slug> --json`', '`records.py feature round <slug> review +1 --note <why>`', '`bugs.py counters <id>`', '`bugs.py round <id> review +1 --note <why>`', 'round-<n>-', '`target:<first 200 chars>#<16 hex>`')
    '.claude/skills/qa/SKILL.md'                            = @('`Mode: test-code`', '`Verify: BUG-####`', '`Feature: .workflow/features/<slug>.md`', '`Not signed off`')
    '.claude/skills/fix/SKILL.md'                           = @('`Bug: BUG-####`', '`Verify: BUG-####`', '`Feature: .workflow/features/<slug>.md`', '`round <id> review +1 --note <why>`', '`round <id> fix +1 --note <why>`', '**Still broken while `Resolved`:**', '**Checks passed:**', '`extra-round <id> fix|review +n --note <the order>`', '`stop-rule <id> fix|review --extra-dispatch unused`', '`Repro:`', '`reproduces`', '**External worker:**')
    # The proxy's commands round-cap.ps1 and editor-lock.ps1 see in its Bash calls (checked once the file exists).
    '.claude/agents/external-worker.md'                     = @('dispatch-external.ps1 -BriefFile', '-Attach')
    '.claude/skills/feature/SKILL.md'                       = @('`Feature: .workflow/features/<slug>.md`')
    '.claude/skills/release/SKILL.md'                       = @('`Target: ', '`Verify: BUG-####`')
    # The State line: records.py migrate skips a file holding it, and session-start counts a '- Status:' file as un-migrated.
    '.claude/skills/feature/references/feature-template.md' = @('- State: records.py feature show <slug>', '- Rows: records.py csv render decisions --feature <slug>')
    '.claude/skills/bugs/SKILL.md'                          = @('`Bug: BUG-####`', '`Verify: BUG-####`', '`counters <id> --json`', '`round <id> fix\|review +1 --note N`', '`extra-round <id> fix\|review +n --note N`', '`stop-rule <id> fix\|review --extra-dispatch unused\|used`')
    '.claude/skills/qa-standards/references/bug-lifecycle.md' = @('Settled: Complete, Won''t fix, Accepted, As designed, Duplicate')
    '.claude/skills/qa-standards/SKILL.md'                  = @('**Critical**', '**High**', '**Medium**')
    '.claude/rules/routing.md'                              = @('`records.py feature extra-round <slug> <counter> +n --note <the order> --by "main GD"`', '`records.py feature stop-rule <slug> <counter> --extra-dispatch unused`')
    # records.py commands and output shapes round-cap.ps1 and session-start.ps1 read, and the commands their messages name.
    '.claude/skills/records/SKILL.md'                       = @('`feature counters <slug> --json`', '`feature counters <slug> --json --with-ledger`', '`ledger get --json`', '`ledger add --json`', '`stats --json`', '`feature extra-round <slug> <counter> +n --note N --by "main GD"`', '`feature stop-rule <slug> <counter> --extra-dispatch unused\|used`', '`migrate --from-md --dry-run`')
    '.claude/skills/records/references/schema.md'           = @('`- Stop rule: <counter> root-caused <date>', '`extra round: <counter> +<n>`', '`{"<key>": {"<counter>": ["<id>", ...]}}`', '`[{"key","counter","id"}]`', '`{"line": "<that line>", "open_features": [{"slug", "cp", "next_step"}]}`', '| 3 | `ledger get`', '| 75 | `ledger add` or `migrate`', '| 4 | `ledger add`', '`rounds.pending-*.json`', '`rounds.rejected-<utc>-<8 hex>.json`', '`ledger.corrupt-<utc>.db`', '`--with-ledger`', '`target:<its first 200 chars>#<first 16 hex of the SHA-256 of the whole lower-cased line, UTF-8>`',
        # The un-migrated feature md round-cap.ps1 still reads.
        '`- Status: Open`', '`- Size:`', '`- Rounds: review n/cap, QA n/cap, rework n/cap`', '`## Main GD decisions`', '`- Stop rule:` lines')
    # Strings adv.py, advisory-capture.ps1, mem.py and pre-commit.ps1 read.
    '.claude/skills/mem/scripts/mem.py'                     = @('ADVISERS = ("product-owner", "game-designer", "monetization-designer")')
    '.claude/hooks/common.ps1'                              = @("`$AdvisoryAgents = 'product-owner', 'game-designer', 'monetization-designer'")
    '.claude/skills/advisory-protocol/SKILL.md'             = @('Advisory-Return: v1', '### F<n>', '`Advisory-Thread:`', '`Data-Period:`', '<!-- advisory:begin -->', '<!-- advisory:end -->', '[measured:')
    # Marker literals the workflows emit and round-cap.ps1 reads.
    '.claude/workflows/review-gate.js'                      = @("lines.push('Mode: workflow')", 'lines.push(`Round: ${round}`)', 'lines.push(`Tree: ${scope.tree}`)')
    '.claude/workflows/project-audit.js'                    = @('const AUDIT = ''Mode: audit\n''', '`${AUDIT}Audit ${at(m.path)}', '`${AUDIT}Scan the repository')
}
# The result field /review records from workflow review-gate, and the ledger command it records a Target round with.
# No hook reads the field: only these two files depend on it.
$WorkflowContracts = @{
    '.claude/skills/review/SKILL.md'   = @('`roundId`', '`records.py ledger add --json`')
    '.claude/workflows/review-gate.js' = @('roundId: round')
}

$agents = @(Get-ChildItem (Join-Path $claude 'agents') -Filter *.md | ForEach-Object BaseName)
$skills = @(Get-ChildItem (Join-Path $claude 'skills') -Directory | ForEach-Object Name)
$pluginSkills = @(Get-ChildItem (Join-Path $HOME '.claude/plugins/cache') -Recurse -Filter SKILL.md -ErrorAction SilentlyContinue |
    ForEach-Object { $_.Directory.Name })

function Get-Frontmatter([string]$text) {
    $m = [regex]::Match($text, '^---\r?\n(.*?)\r?\n---\r?\n', 'Singleline')
    if (-not $m.Success) { return $null }
    $fm = @{ _end = $m.Length; _raw = $m.Groups[1].Value }
    $lines = $m.Groups[1].Value -split '\r?\n'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^([a-z_-]+):\s*(.*)$') {
            $k, $v = $Matches[1], $Matches[2].Trim()
            if ($v -eq '' -or $v -in '>', '>-', '|', '|-') {
                $items = @()
                while ($i + 1 -lt $lines.Count -and $lines[$i + 1] -match '^\s+(.*)$') { $items += $Matches[1].Trim(); $i++ }
                $fm[$k] = if ($v -eq '') { @($items | ForEach-Object { $_ -replace '^-\s*', '' }) } else { $items -join ' ' }
            } else { $fm[$k] = $v.Trim('"') }
        }
    }
    return $fm
}

# A preloaded skill is never picked from the listing, so it needs no trigger.
$preloaded = @(Get-ChildItem (Join-Path $claude 'agents') -Filter *.md | ForEach-Object {
    $fm = Get-Frontmatter (Get-Content $_.FullName -Raw -Encoding UTF8)
    if ($fm) { @($fm.skills) }
})

function Test-ChecklistLink([string]$skillDir) {
    $skillMd = Join-Path $skillDir 'SKILL.md'
    if (-not (Test-Path (Join-Path $skillDir 'checklist.md')) -or -not (Test-Path $skillMd)) { return }
    if (-not (Get-Content $skillMd -Raw -Encoding UTF8).Contains('(checklist.md)')) { Fail "$(Rel $skillMd): does not link its checklist.md" }
}

# The one fence walker. A fence opens on 3+ backticks or tildes; only the same character, at least as long, with nothing
# after it closes one, so a fence can hold a shorter or other fence; an unclosed one runs to the end. One entry per line:
# 0 outside a fence, n on a content line of fenced block n, -n on its fence lines.
function Get-FenceMap([string[]]$lines) {
    $map = [int[]]::new($lines.Count); $fence = ''; $block = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $isMark = $lines[$i] -match '^\s*(`{3,}|~{3,})(.*)$'
        if (-not $fence) {
            if ($isMark) { $fence = $Matches[1]; $block++; $map[$i] = -$block }
        }
        elseif ($isMark -and $Matches[1][0] -eq $fence[0] -and $Matches[1].Length -ge $fence.Length -and -not $Matches[2].Trim()) {
            $map[$i] = -$block; $fence = ''
        }
        else { $map[$i] = $block }
    }
    , $map
}

# Outside fences each line is blank, a column-0 heading, a table row or a titled list item ('- **Title:** text', '1. **Title:** text').
# Prose by that rule: wrapped or indented continuation lines, blockquotes, text right after a fence, HTML comments, rules, '*' bullets.
# Nested items are titled too. Fence content is never read. Returns the file line numbers that fail.
function Get-UntitledLines([string]$body, [int]$lineOffset) {
    $lines = @($body -split '\r?\n'); $map = Get-FenceMap $lines
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if ($map[$i] -or $l -match '^\s*$|^#{1,6}\s|^\s*\|') { continue }
        if ($l -notmatch ('^\s*(?:-|\d+\.)\s+' + $TitlePattern)) { $lineOffset + $i + 1 }
    }
}

function Test-SkillFormat([string]$path, [string]$rel, [string]$name, [string]$text, $fm) {
    $trigger = "$($fm.description)$($fm.when_to_use)"
    if ($trigger.Length -gt $Budget.Desc) { Fail "${rel}: description + when_to_use $($trigger.Length) > $($Budget.Desc) chars" }
    elseif ($trigger.Length -gt $Budget.DescTarget) { Soft $rel "description + when_to_use > $($Budget.DescTarget) chars" }
    if ($fm.description -match 'This skill|comprehensive|Preloaded by') { Fail "${rel}: description uses a banned phrase" }
    if ($fm.description -cnotmatch '\bUse ' -and -not $fm.when_to_use -and $preloaded -notcontains $name) { Fail "${rel}: description has no Use trigger" }

    $body = $text.Substring($fm._end)
    # Counted without CR: a CRLF checkout must not change the result.
    if (($body -replace '\r', '').Length -gt $Budget.SkillChars) { Soft $rel "body > $($Budget.SkillChars) chars" }
    foreach ($m in [regex]::Matches($body, '(?m)^(?:- \*\*)?Not for:.*$')) {
        foreach ($n in [regex]::Matches($m.Value, '`([a-z0-9]+(?:-[a-z0-9]+)+)`')) {
            $v = $n.Groups[1].Value
            if ($skills -notcontains $v -and $agents -notcontains $v) { Fail "${rel}: Not for names '$v', neither a skill nor an agent" }
        }
    }
    $bodyLines = @($body -split '\r?\n'); $map = Get-FenceMap $bodyLines; $long = $false
    for ($i = 0; $i -lt $bodyLines.Count; $i++) {
        $l = $bodyLines[$i]
        if (-not $map[$i] -and $l -match '^\s*(?:[-*]|\d+\.)\s' -and ($l -replace '\]\([^)]*\)', ']').Length -gt $Budget.BulletChars) { $long = $true }
    }
    if ($long) { Soft $rel "list item > $($Budget.BulletChars) chars" }
    if ($body.Contains('Latent concerns')) { Fail "${rel}: Latent concerns line" }
    if ($body -match '(?m)^\s*- (?:\*\*)?(?:Verified|Known limitations):') { Fail "${rel}: Verified or Known limitations bullet (agent-protocol envelope owns them)" }
    # The old table's header only: a data table may hold a row whose first cell is Reference or Script.
    if ($body -match '(?m)^\|[ \t]*(?:Reference[ \t]*\|[ \t]*Read when|Script[ \t]*\|[ \t]*Run)[ \t]*\|[ \t]*\r?$') { Fail "${rel}: reference or script table" }
    if ($body.Contains(".claude/skills/$name/scripts/")) { Fail "${rel}: hardcoded script path" }
    $untitled = @(Get-UntitledLines $body (($text.Substring(0, $fm._end) -split '\n').Count - 1))
    if ($untitled) {
        $at = " (lines $(@($untitled | Select-Object -First 10) -join ', ')$(if ($untitled.Count -gt 10) { ", ... $($untitled.Count) in all" }))"
        Fail "${rel}: untitled list item or prose line$at"
    }

    $dir = Split-Path $path
    Test-ScriptsNamed $dir
    Test-ChecklistLink $dir
}

# Every file under the skill's scripts/ is named in SKILL.md or a reference. Also run for -File on a reference: an edit there
# can drop a script's last mention, and SKILL.md's own check does not run on it. A new unnamed script waits for a SKILL.md
# edit or a whole-layer run.
function Test-ScriptsNamed([string]$dir) {
    $skillMd = Join-Path $dir 'SKILL.md'
    $scripts = Join-Path $dir 'scripts'
    if (-not (Test-Path $skillMd) -or -not (Test-Path $scripts)) { return }
    $named = [string](Get-Content $skillMd -Raw -Encoding UTF8)
    $refs = Join-Path $dir 'references'
    if (Test-Path $refs) { Get-ChildItem $refs -Recurse -Filter *.md | ForEach-Object { $named += Get-Content $_.FullName -Raw -Encoding UTF8 } }
    $scriptsRoot = (Resolve-Path $scripts).Path
    foreach ($s in Get-ChildItem $scripts -Recurse -File) {
        # Relative to scripts/: a dot-folder above it (.claude itself) must not skip the file.
        if ($s.FullName.Substring($scriptsRoot.Length) -match '[\\/](?:__pycache__|\.[^\\/]+)[\\/]' -or $s.Name -like 'test_*') { continue }
        if (-not $named.Contains($s.Name)) { Fail "$(Rel $skillMd): script '$($s.Name)' not named in SKILL.md or a reference" }
    }
}

function Test-Checklist([string]$path, [string]$rel, [string[]]$lines) {
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch ('^(?:\s*|#{1,6} .+|- \[ \] ' + $TitlePattern + ' \S.*)$')) { Fail "${rel}:$($i + 1): not a heading or '- [ ] **<title>:** <text>' line" }
    }
    # The whole-layer run reaches this through the skill's SKILL.md.
    if ($File) { Test-ChecklistLink (Split-Path $path) }
}

function Test-RefFences([string]$rel, [string[]]$lines) {
    # A final newline splits off one empty element. It is no line of the file, so an unclosed fence must not count it.
    if ($lines.Count -gt 1 -and $lines[-1] -eq '') { $lines = $lines[0..($lines.Count - 2)] }
    $size = @{}
    foreach ($b in (Get-FenceMap $lines)) { if ($b -gt 0) { $size[$b] = 1 + [int]$size[$b] } }
    if (@($size.Values | Where-Object { $_ -ge $Budget.RefFence }).Count) { Fail "${rel}: reference has a fenced block of $($Budget.RefFence)+ lines (move it to scripts/)" }
}

function Test-SkillRef([string]$name, [string]$where) {
    if ($name -like 'unity:*') {
        if ($pluginSkills -notcontains $name.Substring(6)) { Warn "${where}: plugin skill '$name' not found locally" }
    } elseif ($name -match ':') {
        # Other plugins (superpowers:..., anthropic-skills:...) are optional.
    } elseif ($skills -notcontains $name) { Fail "${where}: skill '$name' does not exist" }
}

function Test-Tables([string]$path, [string[]]$lines) {
    $width = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if ($l -notmatch '^\s*\|') { $width = 0; continue }
        $cells = (($l -replace '`[^`]*`', 'x') -replace '\\\|', 'x').Trim().Trim('|') -split '\|'
        if ($width -eq 0) { $width = $cells.Count; continue }
        if ($cells.Count -ne $width) { Fail "$(Rel $path):$($i + 1): table row has $($cells.Count) cells, header has $width" }
    }
}

function Test-Paths([string]$path, [string]$text) {
    $dir = Split-Path $path
    foreach ($m in [regex]::Matches($text, '`(\.claude/[^`\s*<>{}]+)`')) {
        $p = $m.Groups[1].Value.TrimEnd('/', '.', ',')
        if ($p.Contains([string][char]0x2026)) { continue }
        if (-not (Test-Path (Join-Path $root $p))) { Fail "$(Rel $path): path '$p' does not exist" }
    }
    foreach ($m in [regex]::Matches($text, '\]\(([^)\s#]+)(?:#[^)]*)?\)')) {
        $p = $m.Groups[1].Value
        if ($p -match '^(https?|mailto):' -or $p -match '[<>*]') { continue }
        if (-not (Test-Path (Join-Path $dir $p))) { Fail "$(Rel $path): link '$p' does not exist" }
    }
    if ($text -match $RetiredPaths) { Fail "$(Rel $path): references retired path '$($Matches[0])'" }
    foreach ($a in $RetiredAgents) { if ($text -match "\b$a\b") { Fail "$(Rel $path): references retired agent '$a'" } }
    # The human role is main GD (route token main-gd); a bare gd route names nobody. %gd is a git format code (BUG-0011).
    if ($text -cmatch '(?m)^.*(?:Next|Routed to)[*_`]*:.*(?<![%\w-])gd\b.*$' -or $text -cmatch '`gd`') { Fail "$(Rel $path): retired route 'gd' (use main-gd): '$($Matches[0].Trim())'" }
    foreach ($m in [regex]::Matches($text, '`([a-z]+(?:-[a-z]+)*-(?:engineer|tester|reviewer|lead|investigator|architect|artist|expert))`')) {
        if ($agents -notcontains $m.Groups[1].Value) { Fail "$(Rel $path): agent '$($m.Groups[1].Value)' does not exist" }
    }
}

# Any extension: a file holding a NUL byte is binary (.pyc) and skipped.
function Test-RetiredSkills([string]$path) {
    $rel = Rel $path
    if ($RetiredSkillExempt -contains $rel) { return }
    $bytes = [IO.File]::ReadAllBytes($path)
    if ([Array]::IndexOf($bytes, [byte]0) -ge 0) { return }
    $text = [Text.Encoding]::UTF8.GetString($bytes)
    foreach ($m in @([regex]::Matches($text, $RetiredSkillPattern) | ForEach-Object Value | Select-Object -Unique)) { Fail "${rel}: references retired skill '$m'" }
}

function Test-Contracts([string]$rel, [string]$text) {
    foreach ($s in @($HookContracts[$rel])) {
        if ($s -and -not $text.Contains($s)) { Fail "${rel}: lost '$s', which hooks/round-cap.ps1 counts on - update both together" }
    }
    foreach ($s in @($WorkflowContracts[$rel])) {
        if ($s -and -not $text.Contains($s)) { Fail "${rel}: lost '$s', which /review and workflow review-gate share - update both together" }
    }
}

function Test-File([string]$path) {
    if (-not (Test-Path $path -PathType Leaf)) { return }
    $rel = Rel $path
    Test-RetiredSkills $path
    if ([IO.File]::ReadAllText($path) -cmatch $RetiredNamespace) { Fail "${rel}: references retired namespace '$($Matches[0])'" }
    if ($rel -match '^\.claude/workflows/') {
        if ($path -notlike '*.js') { Fail "${rel}: .claude/workflows/ holds only .js workflow scripts" }
        elseif ((Get-Content $path -Raw -Encoding UTF8) -notmatch '^\s*export const meta\s*=') { Fail "${rel}: must start with 'export const meta = {...}'" }
        Test-Contracts $rel (Get-Content $path -Raw -Encoding UTF8)
        return
    }
    if ($rel -match '^\.claude/.*\.workflow') { Fail "${rel}: state belongs in <project>/.workflow/, never under .claude/" }
    if ($path -like '*.ps1') {
        # Windows PowerShell 5.1 reads a BOM-less script as ANSI; a UTF-8 dash can become a closing quote.
        foreach ($c in [IO.File]::ReadAllText($path).ToCharArray()) {
            if ([int]$c -gt 127) { Fail "${rel}: non-ASCII character in a PowerShell script"; break }
        }
        return
    }
    if ($path -like '*.sh') {
        if ([IO.File]::ReadAllText($path).Contains("`r")) { Fail "${rel}: CRLF in a shell script" }
        return
    }
    if ($path -notlike '*.md') { return }
    $text = Get-Content $path -Raw -Encoding UTF8
    $lines = $text -split '\r?\n'
    Test-Tables $path $lines
    Test-Paths $path $text
    Test-Contracts $rel $text

    if ($rel -match '^\.claude/agents/([^/]+)\.md$') {
        $name = $Matches[1]
        $fm = Get-Frontmatter $text
        if (-not $fm) { Fail "${rel}: no frontmatter"; return }
        if ($fm.name -ne $name) { Fail "${rel}: name '$($fm.name)' != filename" }
        if (-not $fm.description) { Fail "${rel}: no description" }
        elseif ($fm.description.Length -gt $Budget.Desc) { Fail "${rel}: description $($fm.description.Length) > $($Budget.Desc) chars" }
        if (-not $fm.tools) { Fail "${rel}: no tools" }
        foreach ($s in @($fm.skills)) { if ($s) { Test-SkillRef $s $rel } }
        $fileLines = ($text.Trim() -split '\r?\n').Count
        if ($fileLines -gt $Budget.AgentFile) { Warn "${rel}: $fileLines lines > $($Budget.AgentFile) recommended (soft)" }
        foreach ($m in [regex]::Matches($text.Substring($fm._end), '`((?:unity:)?[a-z0-9]+(?:-[a-z0-9]+)+)`')) {
            $n = $m.Groups[1].Value
            if ($n -match ':' -or $skills -contains $n -or $agents -contains $n) { if ($n -match ':') { Test-SkillRef $n $rel }; continue }
            if ($n -match '-(engineer|tester|reviewer|lead|investigator|architect|artist|expert)$' -or $n -in 'csharp-standards', 'agent-protocol') { continue }
            Warn "${rel}: '$n' is neither a skill nor an agent"
        }
        if ($text -cmatch $IdPattern) { Fail "${rel}: retired ID '$($Matches[0])'" }
    }
    elseif ($rel -match '^\.claude/skills/([^/]+)/SKILL\.md$') {
        $name = $Matches[1]
        $fm = Get-Frontmatter $text
        if (-not $fm) { Fail "${rel}: no frontmatter"; return }
        if ($fm.name -and $fm.name -ne $name) { Fail "${rel}: name '$($fm.name)' != folder" }
        if (-not $fm.description) { Fail "${rel}: no description" }
        else { Test-SkillFormat $path $rel $name $text $fm }
        if ($fm.'user-invocable' -ne 'false' -and $text -cmatch $IdPattern) { Fail "${rel}: retired ID '$($Matches[0])'" }
    }
    elseif ($rel -match '^\.claude/skills/[^/]+/checklist\.md$') { Test-Checklist $path $rel $lines }
    elseif ($rel -match '^\.claude/skills/[^/]+/references/') { Test-RefFences $rel $lines }
    elseif ($rel -match '^\.claude/rules/') {
        $fm = Get-Frontmatter $text
        if ($fm -and $fm.paths) {
            if ($lines.Count -gt $Budget.PathRule) { Warn "${rel}: path-scoped rule $($lines.Count) lines > $($Budget.PathRule) recommended" }
        }
        if ($text -cmatch $IdPattern) { Fail "${rel}: retired ID '$($Matches[0])'" }
    }
    elseif ($rel -eq 'CLAUDE.md' -and $lines.Count -gt $Budget.ClaudeMd) { Warn "${rel}: $($lines.Count) lines > $($Budget.ClaudeMd) recommended" }
}

# ---- Vendor layer (vendors.json, multi-vendor workers): V1-V7 -------------------------------------------------------
# Skipped when the layer has no .claude/vendors/vendors.json. A whole-layer run runs all; -File on a vendor input or a
# generated output runs them with V1 as a warning, and V6 never.
$VendorsRel = '.claude/vendors/vendors.json'
$SchemaRel = '.claude/vendors/envelope.schema.json'
$AgentsMdMax = 24000
$ExportDescMax = 1024
$GateAgents = 'code-reviewer', 'security-reviewer', 'qa-lead'
# Roles whose steps need the Editor or a device (spec AC6). csharp, netcode, backend, sdk and ci-cd also hold the Editor
# for a compile check, which the main session runs after lane-worktree.ps1 -Apply, so they may go to another vendor.
$EditorOnlyRoles = 'playtest-tester', 'performance-qa-engineer', 'build-release-engineer', 'technical-artist', 'gameplay-engineer',
    'ui-engineer', 'unity-performance-engineer', 'qa-automation-engineer', 'rd-engineer'
$AdviserRoles = 'product-owner', 'game-designer', 'monetization-designer'
$LeadOnlyRoles = 'cto', 'technical-architect'
# Claude Code primitives another vendor cannot honour. ${CLAUDE_SKILL_DIR} is allowed in an exported skill's source only:
# vendor-sync rewrites it.
$Primitives = 'AskUserQuestion', 'SubagentStop', 'SubagentHandback', 'Workflow(', 'mcp__', 'CLAUDE_PROJECT_DIR', '${CLAUDE_SKILL_DIR}'
$VendorPathHint = '^(?:CLAUDE\.md|AGENTS\.md|\.agents/|\.codex/|\.githooks/|\.claude/(?:vendors/|rules/(?:shared|csharp)\.md$|tools/vendor-sync\.ps1$|skills/|agents/))'

function Get-Props($o) { if ($null -eq $o) { return @() }; return @($o.PSObject.Properties) }

function Read-Vendors {
    $p = Join-Path $root $VendorsRel
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { Fail "${VendorsRel}: not valid JSON ($($_.Exception.Message))"; return $null }
}

function Get-TextOrNull([string]$path) {
    $bytes = [IO.File]::ReadAllBytes($path)
    if ([Array]::IndexOf($bytes, [byte]0) -ge 0) { return $null }
    return [Text.Encoding]::UTF8.GetString($bytes)
}

function Find-Primitives([string]$text, [string[]]$except) {
    foreach ($p in $Primitives) { if ($except -notcontains $p -and $text.Contains($p)) { $p } }
}

# Skills named under a role body file's '## Skills' heading.
function Get-BodySkills([string]$text) {
    $m = [regex]::Match(($text -replace "`r`n", "`n"), '(?ms)^## Skills[ \t]*\n(.*?)(?=^## |\z)')
    if (-not $m.Success) { return @() }
    return @([regex]::Matches($m.Groups[1].Value, '`([a-z0-9]+(?:-[a-z0-9]+)*)`') | ForEach-Object { $_.Groups[1].Value })
}

function Test-VendorInput([string]$rel, $v) {
    if ($rel -in 'CLAUDE.md', 'AGENTS.md', '.claude/rules/shared.md', '.claude/rules/csharp.md', '.claude/tools/vendor-sync.ps1') { return $true }
    if ($rel -match '^(?:\.agents/|\.codex/|\.githooks/|\.claude/vendors/)') { return $true }
    foreach ($s in @($v.export_skills)) { if ($s -and $rel.StartsWith(".claude/skills/$s/")) { return $true } }
    foreach ($rp in Get-Props $v.roles) {
        if ($rp.Value.codex -eq $true -and ($rel -eq ".claude/agents/$($rp.Name).md" -or $rel -eq [string]$rp.Value.body)) { return $true }
    }
    return $false
}

# V1: vendor-sync.ps1 -Check in a pwsh 7 child. $Soft (-File): one warning instead of a FAIL per stale file.
function Test-VendorSync([bool]$Soft) {
    $tool = Join-Path $claude 'tools/vendor-sync.ps1'
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { Fail ".claude/tools/vendor-sync.ps1: missing, but $VendorsRel exists (V1)"; return }
    $exe = $null
    if ($PSVersionTable.PSVersion.Major -ge 7) { $exe = (Get-Process -Id $PID).Path }
    else { $c = @(Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue); if ($c.Count) { $exe = $c[0].Source } }
    if (-not $exe) { Warn "V1 vendor-sync -Check skipped: PowerShell 7 (pwsh) not found"; return }
    $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = @(& $exe -NoProfile -NonInteractive -File $tool -Root $root -Check 2>&1 | ForEach-Object { [string]$_ }); $code = $LASTEXITCODE }
    finally { $ErrorActionPreference = $eap }
    if ($code -eq 0) { return }
    $lines = @($out | Where-Object { $_ -match '^(?:STALE|SECRET) ' })
    if ($Soft) { Warn "generated files stale: run vendor-sync ($(if ($lines.Count) { "$($lines.Count) line(s), first: $($lines[0])" } else { "exit $code" }))"; return }
    if ($code -eq 1 -and $lines.Count) { foreach ($l in $lines) { Fail "V1 vendor-sync -Check: $l" } }
    else { Fail "V1 vendor-sync -Check failed (exit $code): $(@($out | Select-Object -First 1))" }
}

# V3: forbidden primitives in what another vendor reads, and the exported-skill frontmatter rules.
function Test-Primitives($v) {
    $md = Join-Path $root 'AGENTS.md'
    if (Test-Path -LiteralPath $md -PathType Leaf) {
        $t = [IO.File]::ReadAllText($md) -replace "`r`n", "`n"
        # The Project section is CLAUDE.md, written for Claude Code: exempt (spec A15).
        $s = $t.IndexOf("`n## Project`n")
        if ($s -ge 0) {
            $e = $t.IndexOf("`n## Shared rules`n", $s + 1)
            if ($e -lt 0) { $e = $t.Length }
            $t = $t.Substring(0, $s) + $t.Substring($e)
        }
        foreach ($p in @(Find-Primitives $t @())) { Fail "AGENTS.md: forbidden primitive '$p' in a generated section (V3)" }
    }
    $out = Join-Path $root '.agents/skills'
    if (Test-Path -LiteralPath $out -PathType Container) {
        foreach ($f in Get-ChildItem -LiteralPath $out -Recurse -File -Force) {
            $t = Get-TextOrNull $f.FullName
            if ($null -ne $t) { foreach ($p in @(Find-Primitives $t @())) { Fail "$(Rel $f.FullName): forbidden primitive '$p' (V3)" } }
        }
        foreach ($d in Get-ChildItem -LiteralPath $out -Directory -Force) {
            $sm = Join-Path $d.FullName 'SKILL.md'; $rel = Rel $sm
            if (-not (Test-Path -LiteralPath $sm -PathType Leaf)) { Fail "${rel}: missing (V3)"; continue }
            $fm = Get-Frontmatter (Get-Content -LiteralPath $sm -Raw -Encoding UTF8)
            if (-not $fm) { Fail "${rel}: no frontmatter (V3)"; continue }
            $extra = @($fm.Keys | Where-Object { $_ -notlike '_*' -and $_ -notin 'name', 'description' })
            if ($extra.Count) { Fail "${rel}: frontmatter key(s) $($extra -join ', ') - an exported skill holds only name and description (V3)" }
            if ($fm.name -ne $d.Name) { Fail "${rel}: name '$($fm.name)' != folder (V3)" }
            if (-not $fm.description) { Fail "${rel}: no description (V3)" }
            elseif ($fm.description.Length -gt $ExportDescMax) { Fail "${rel}: description $($fm.description.Length) > $ExportDescMax chars (V3)" }
        }
    }
    $agentsOut = Join-Path $root '.codex/agents'
    if (Test-Path -LiteralPath $agentsOut -PathType Container) {
        foreach ($f in Get-ChildItem -LiteralPath $agentsOut -Filter *.toml -File) {
            foreach ($p in @(Find-Primitives ([IO.File]::ReadAllText($f.FullName)) @())) { Fail "$(Rel $f.FullName): forbidden primitive '$p' (V3)" }
        }
    }
    # The sources, so a planted primitive fails before it is generated.
    foreach ($r in '.claude/rules/shared.md', '.claude/rules/csharp.md', '.claude/vendors/worker-rules.md') {
        $p = Join-Path $root $r
        if (Test-Path -LiteralPath $p -PathType Leaf) { foreach ($x in @(Find-Primitives ([IO.File]::ReadAllText($p)) @())) { Fail "${r}: forbidden primitive '$x' - it is copied into AGENTS.md (V3)" } }
    }
    foreach ($s in @($v.export_skills)) {
        $dir = Join-Path $claude "skills/$s"
        if (-not $s -or -not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Force) {
            $rel = Rel $f.FullName
            if ($rel -match "^\.claude/skills/[^/]+/scripts/" -or $rel -match '/(?:__pycache__|\.[^/]+)/') { continue }
            $t = Get-TextOrNull $f.FullName
            if ($null -ne $t) { foreach ($x in @(Find-Primitives $t @('${CLAUDE_SKILL_DIR}'))) { Fail "${rel}: forbidden primitive '$x' in an exported skill (V3)" } }
        }
    }
    foreach ($rp in Get-Props $v.roles) {
        if ($rp.Value.codex -ne $true) { continue }
        $a = Join-Path $claude "agents/$($rp.Name).md"
        if (Test-Path -LiteralPath $a -PathType Leaf) {
            $text = Get-Content -LiteralPath $a -Raw -Encoding UTF8; $fm = Get-Frontmatter $text
            $body = if ($fm) { $text.Substring($fm._end) } else { $text }; $rel = Rel $a
        }
        elseif ($rp.Value.body -and (Test-Path -LiteralPath (Join-Path $root ([string]$rp.Value.body)) -PathType Leaf)) {
            $body = Get-Content -LiteralPath (Join-Path $root ([string]$rp.Value.body)) -Raw -Encoding UTF8; $rel = [string]$rp.Value.body
        }
        else { continue }
        foreach ($x in @(Find-Primitives $body @())) { Fail "${rel}: forbidden primitive '$x' in a role sent to another vendor (V3)" }
    }
}

# V4 eligibility and V7 roles without an agent file.
function Test-Eligibility($v) {
    $tiers = @(Get-Props $v.tiers | ForEach-Object Name)
    $vendorNames = @(Get-Props $v.vendors | ForEach-Object Name)
    $chains = @(Get-Props $v.chains | ForEach-Object Name)
    $exports = @($v.export_skills | Where-Object { $_ })
    foreach ($s in $exports) { if ($skills -notcontains $s) { Fail "${VendorsRel}: export_skills names unknown skill '$s' (V4)" } }
    foreach ($cp in Get-Props $v.chains) {
        foreach ($entry in @($cp.Value)) {
            if ($vendorNames -notcontains [string]$entry.vendor) { Fail "${VendorsRel}: chain '$($cp.Name)' names unknown vendor '$($entry.vendor)' (V4)" }
        }
    }
    foreach ($rp in Get-Props $v.roles) {
        $role = $rp.Name; $r = $rp.Value
        $agentPath = Join-Path $claude "agents/$role.md"
        $tier = [string]$r.tier; $roleSkills = @()
        if (Test-Path -LiteralPath $agentPath -PathType Leaf) {
            $fm = Get-Frontmatter (Get-Content -LiteralPath $agentPath -Raw -Encoding UTF8)
            if (-not $tier -and $fm) { $tier = [string]$fm.model }
            if ($fm) { $roleSkills = @($fm.skills | Where-Object { $_ }) }
        }
        else {
            if (-not $r.tier -or -not $r.body) { Fail "${VendorsRel}: role '$role' has no agent file, so it needs tier and body - unknown role? (V7)"; continue }
            $bp = Join-Path $root ([string]$r.body)
            if (-not (Test-Path -LiteralPath $bp -PathType Leaf)) { Fail "${VendorsRel}: role '$role' body '$($r.body)' does not exist (V7)"; continue }
            $roleSkills = @(Get-BodySkills (Get-Content -LiteralPath $bp -Raw -Encoding UTF8))
        }
        if ($tier -and $tiers -notcontains $tier) { Fail "${VendorsRel}: role '$role' tier '$tier' is not in tiers (V4)" }
        if ($r.class -and $chains -notcontains [string]$r.class) { Fail "${VendorsRel}: role '$role' class '$($r.class)' has no chain (V4)" }
        $enabled = @(Get-Props $r | Where-Object { $_.Name -ne 'claude' -and $vendorNames -contains $_.Name -and $_.Value -eq $true } | ForEach-Object Name)
        if (-not $enabled.Count) { continue }
        $why = if ($GateAgents -contains $role) { 'a gate agent' } elseif ($EditorOnlyRoles -contains $role) { 'an Editor role' }
        elseif ($AdviserRoles -contains $role) { 'an adviser' } elseif ($LeadOnlyRoles -contains $role) { 'a lead-only role' } else { '' }
        if ($why) { Fail "${VendorsRel}: role '$role' is $why and stays on claude, but $($enabled -join ', ') is enabled (V4)" }
        if (-not $tier) { Fail "${VendorsRel}: role '$role' has no tier (agent model: or tier) (V4)" }
        foreach ($s in $roleSkills) {
            if ($skills -notcontains $s) { Fail "${VendorsRel}: role '$role' names unknown skill '$s' (V4)" }
            elseif ($exports -notcontains $s) { Fail "${VendorsRel}: role '$role' skill '$s' is not in export_skills (V4)" }
        }
    }
}

# V5: the schema's status enum is the agent-protocol Status: line, in order.
function Test-SchemaEnum {
    $sp = Join-Path $root $SchemaRel; $ap = Join-Path $claude 'skills/agent-protocol/SKILL.md'
    if (-not (Test-Path -LiteralPath $sp -PathType Leaf)) { Fail "${SchemaRel}: missing, but $VendorsRel exists (V5)"; return }
    if (-not (Test-Path -LiteralPath $ap -PathType Leaf)) { return }
    try { $enum = @((Get-Content -LiteralPath $sp -Raw -Encoding UTF8 | ConvertFrom-Json).properties.status.enum) }
    catch { Fail "${SchemaRel}: not valid JSON (V5)"; return }
    $m = [regex]::Match((Get-Content -LiteralPath $ap -Raw -Encoding UTF8), '(?m)^Status: (.+?)\s*$')
    if (-not $m.Success) { Fail ".claude/skills/agent-protocol/SKILL.md: no 'Status:' envelope line (V5)"; return }
    $line = @($m.Groups[1].Value -split '\s*\|\s*')
    if (($enum -join '|') -cne ($line -join '|')) { Fail "${SchemaRel}: status enum '$($enum -join ' | ')' differs from the agent-protocol Status: line '$($line -join ' | ')' (V5)" }
}

# V6 (soft, whole layer): git runs the generated hooks only with core.hooksPath .githooks.
function Test-HooksPath {
    if (-not (Test-Path -LiteralPath (Join-Path $root '.githooks') -PathType Container)) { return }
    $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $hp = [string](@(git -C $root config --get core.hooksPath 2>$null) -join '') } catch { $hp = '' }
    finally { $ErrorActionPreference = $eap }
    if ($hp.Trim() -ne '.githooks') { Warn "core.hooksPath is '$($hp.Trim())', not .githooks: git's own hooks do not run here (framework-sync sets it) (soft, V6)" }
}

function Test-VendorLayer($v, [bool]$Soft) {
    Test-VendorSync $Soft
    $md = Join-Path $root 'AGENTS.md'
    if (Test-Path -LiteralPath $md -PathType Leaf) {
        $len = (Get-Item -LiteralPath $md).Length
        if ($len -gt $AgentsMdMax) { Fail "AGENTS.md: $len B > $AgentsMdMax B (V2)" }
    }
    Test-Primitives $v
    Test-Eligibility $v
    Test-SchemaEnum
}

# Not part of the layer. Agent worktrees (/feature lane A, isolation: "worktree") are checkouts of it; the backup
# framework-sync.ps1 keeps of replaced and retired files holds old copies that name retired skills by design.
$NotLayer = '^\.claude/(worktrees|\.framework-backup)/'
if ($File) {
    $p = if ([IO.Path]::IsPathRooted($File)) { $File } else { Join-Path $root $File }
    # Resolved before any Rel-based decision: '.claude/.framework-backup/../agents/x.md' is the agent file, not the backup.
    $p = [IO.Path]::GetFullPath($p)
    if ((Rel $p) -match '^\.claude/\.framework-backup/') { Write-Output 'verify-layer: OK (0 warning(s))'; exit 0 }
    Test-File $p
    if ((Rel $p) -match '^\.claude/skills/([^/]+)/references/') { Test-ScriptsNamed (Join-Path $claude "skills/$($Matches[1])") }
    if ((Rel $p) -match $VendorPathHint) {
        $vendors = Read-Vendors
        if ($vendors -and (Test-VendorInput (Rel $p) $vendors)) { Test-VendorLayer $vendors $true }
    }
} else {
    # Relative to this layer's root: a parent folder named scripts or assets must not hide every .md.
    # Relative to this layer's root: a layer that itself sits in a worktree is still verified.
    $all = @(Get-ChildItem $claude -Recurse -File | Where-Object { (Rel $_.FullName) -notmatch $NotLayer })
    $files = @($all | Where-Object { $r = Rel $_.FullName; $r -notmatch '/(scripts|assets)/' -and $_.Extension -in '.md', '.js' -or $r -match '/workflows/' -or $_.Extension -in '.ps1', '.py', '.sh' })
    $files += Get-Item (Join-Path $root 'CLAUDE.md'), (Join-Path $root 'README.md') -ErrorAction SilentlyContinue
    foreach ($f in $files) { Test-File $f.FullName }
    # Test-File skips the rest (scripts/*.cs, assets/, data files); the retired-skill check still reads them.
    $checked = @{}; foreach ($f in $files) { $checked[$f.FullName] = $true }
    foreach ($f in $all) { if (-not $checked[$f.FullName]) { Test-RetiredSkills $f.FullName } }

    $always = 0
    foreach ($r in Get-ChildItem (Join-Path $claude 'rules') -Filter *.md) {
        $fm = Get-Frontmatter (Get-Content $r.FullName -Raw -Encoding UTF8)
        if (-not ($fm -and $fm.paths)) { $always += (Get-Content $r.FullName -Encoding UTF8).Count }
    }
    if ($always -gt $Budget.AlwaysRules) { Warn ".claude/rules: always-loaded rules $always lines > $($Budget.AlwaysRules) recommended" }
    if (Test-Path (Join-Path $claude 'commands')) { Fail ".claude/commands: convert commands to skills" }
    $vendors = Read-Vendors
    if ($vendors) { Test-VendorLayer $vendors $false; Test-HooksPath }
}

$soft.GetEnumerator() | ForEach-Object { Write-Output "WARN  $($_.Value) file(s): $($_.Key)" }
$warns | ForEach-Object { Write-Output "WARN  $_" }
$fails | ForEach-Object { Write-Output "FAIL  $_" }
if ($fails.Count) { Write-Output "$($fails.Count) failure(s)"; exit 1 }
Write-Output "verify-layer: OK ($($warns.Count) warning(s))"
exit 0
