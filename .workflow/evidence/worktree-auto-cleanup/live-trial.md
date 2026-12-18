# Live trial (AC20)

## Before
```
2026-12-18T06:46:11Z
--- worktrees
worktree C:/Users/Admin/Projects/AI-For-Game/AI-For-Game-Development
HEAD 6a021587350bd0c03ce4784413923fcef19fbdb9
branch refs/heads/feature/multi-vendor-workers

worktree C:/Users/Admin/Projects/AI-For-Game/AI-For-Game-Development/.claude/worktrees/worktree-auto-cleanup-build-a1
HEAD 19a5bbfe12a6bdb76436c4c0c8d7cdac58ee1541
branch refs/heads/lane/worktree-auto-cleanup/build-a1

--- lane and backup refs
refs/heads/develop 25d8c27d98aa719fe6d0c7e31d26921a52b5a07d
refs/heads/feature/graphify-search 35bb580558d7c9f5afdabcdd0b6e0b283c8e5b58
refs/heads/feature/multi-agent-workflow adfe70bacd95104cfb95b18fb4db19875a206e7b
refs/heads/feature/multi-vendor-workers 6a021587350bd0c03ce4784413923fcef19fbdb9
refs/heads/lane/worktree-auto-cleanup/build-a1 19a5bbfe12a6bdb76436c4c0c8d7cdac58ee1541
refs/tags/backup/worktree-auto-cleanup/merge-20261218T055129Z 25d8c27d98aa719fe6d0c7e31d26921a52b5a07d
refs/tags/backup/worktree-auto-cleanup/merge-lane-20261218T055129Z 6c317256d6da698c765f924c3443c241bdc80493
--- main status
 M .claude/rules/core.md
 M .claude/settings.json
 M .claude/skills/code-search/SKILL.md
 M .gitignore
 M .workflow/bugs.jsonl
 M .workflow/features.jsonl
?? .claude/hooks/graph-update.ps1
?? .claude/hooks/tests/graph.tests.ps1
?? .graphifyignore
?? .workflow/evidence/worktree-auto-cleanup/
?? .workflow/features/crash-triage.md
?? .workflow/features/crash-triage/
?? .workflow/features/worktree-auto-cleanup.md
?? .workflow/features/worktree-auto-cleanup.spec.md
?? .workflow/features/worktree-auto-cleanup/
```

## Dry run
```
Would remove worktree: C:\Users\Admin\Projects\AI-For-Game\AI-For-Game-Development\.claude\worktrees\worktree-auto-cleanup-build-a1 (lane/worktree-auto-cleanup/build-a1, proof: merged 19a5bbfe12a6)
Would delete branch: refs/heads/lane/worktree-auto-cleanup/build-a1 (19a5bbfe12a6)
Would delete tag: refs/tags/backup/worktree-auto-cleanup/merge-20261218T055129Z (25d8c27d98aa)
Would delete tag: refs/tags/backup/worktree-auto-cleanup/merge-lane-20261218T055129Z (6c317256d6da)
Clean: 4 removed, 0 kept
exit 0
```

## Real run
```
Removed worktree: C:\Users\Admin\Projects\AI-For-Game\AI-For-Game-Development\.claude\worktrees\worktree-auto-cleanup-build-a1 (lane/worktree-auto-cleanup/build-a1, proof: merged 19a5bbfe12a6)
Deleted branch: refs/heads/lane/worktree-auto-cleanup/build-a1 (19a5bbfe12a6)
Deleted tag: refs/tags/backup/worktree-auto-cleanup/merge-20261218T055129Z (25d8c27d98aa)
Deleted tag: refs/tags/backup/worktree-auto-cleanup/merge-lane-20261218T055129Z (6c317256d6da)
Clean: 4 removed, 0 kept
exit 0
```

## Rerun
```
Clean: 0 removed, 0 kept
exit 0
```

## After
```
--- worktrees
worktree C:/Users/Admin/Projects/AI-For-Game/AI-For-Game-Development
HEAD 6a021587350bd0c03ce4784413923fcef19fbdb9
branch refs/heads/feature/multi-vendor-workers

--- refs
refs/heads/develop 19a5bbfe12a6bdb76436c4c0c8d7cdac58ee1541
refs/heads/feature/graphify-search 35bb580558d7c9f5afdabcdd0b6e0b283c8e5b58
refs/heads/feature/multi-agent-workflow adfe70bacd95104cfb95b18fb4db19875a206e7b
refs/heads/feature/multi-vendor-workers 6a021587350bd0c03ce4784413923fcef19fbdb9
--- tip is in develop
yes
--- W directory
ls: cannot access '.claude/worktrees/worktree-auto-cleanup-build-a1': No such file or directory
--- main status
 M .claude/rules/core.md
 M .claude/settings.json
 M .claude/skills/code-search/SKILL.md
 M .gitignore
 M .workflow/bugs.jsonl
 M .workflow/features.jsonl
?? .claude/hooks/graph-update.ps1
?? .claude/hooks/tests/graph.tests.ps1
?? .graphifyignore
?? .workflow/evidence/worktree-auto-cleanup/
?? .workflow/features/crash-triage.md
?? .workflow/features/crash-triage/
?? .workflow/features/worktree-auto-cleanup.md
?? .workflow/features/worktree-auto-cleanup.spec.md
?? .workflow/features/worktree-auto-cleanup/
```
