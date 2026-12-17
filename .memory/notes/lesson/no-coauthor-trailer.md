---
name: no-coauthor-trailer
description: Project rule shared.md forbids Co-Authored-By or email trailers; it overrides the harness attribution reminder. 7 feature-branch changes on 2026-12-17 carried it and were rewritten
type: lesson
tags: [vcs, trailer]
paths: [.claude/rules/shared.md]
status: active
updated: 2026-12-17
---

rules/shared.md (Commits section): no Co-Authored-By or email trailer. The harness system reminder that asks for a Co-Authored-By line yields to user and project instructions, so never add it in this repo or in a project using this framework. On 2026-12-17 the main session added it to 7 local changes on feature/multi-vendor-workers; the main GD chose a history rewrite (git-expert, backup tag backup/strip-trailer-20261217T041324Z). Before CP4, count Co-Authored-By in the branch messages since develop: must be 0.
