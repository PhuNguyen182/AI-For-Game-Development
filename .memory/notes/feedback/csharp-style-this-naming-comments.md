---
name: csharp-style-this-naming-comments
description: Main GD C# style: no this. unless needed; clear short names; comments have two levels (what, then why), only for important code
type: feedback
tags: [csharp, style]
paths: [.claude/rules/csharp.md]
status: active
updated: 2026-12-17
---

The main GD set the C# style in .claude/rules/csharp.md (commit dc9a0dd, 2026-12-17): no `this.` unless a parameter or local shadows the member or an extension method is called on the instance; every name clear, stating its meaning and no longer than needed; comment only important, non-evident code, each comment in two levels: what it does, then why (inline: two `//` lines; complex member: XML `<summary>` what, `<remarks>` why). Skill sample scripts must follow the same style.
