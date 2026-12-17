# CLAUDE.md — `<Project Name>`

<!-- Seeded by framework-sync from .claude/skills/new-project/references/claude-md-template.md. Fill the Value cells; keep empty rows. -->

## Summary
- Game: <one line — genre, fantasy, what the player does>
- Core loop: <action → reward → progression>
- Audience: <who plays it>

An empty Value is unset: never infer it. Where Options names a default, the default applies. Otherwise an agent that needs the value asks the main GD once and writes the answer here. Full tech stack: `docs/tech-stack.md` — read it before adding or choosing a package, SDK or service.

| Field | Value | Options |
|---|---|---|
| Profile | | hyper-casual · mid-core · hard-core |
| Genre / reference games | | e.g. match-3 — Royal Match |
| Dimension | | 2D · 3D |
| Input | | touch · gamepad · keyboard+mouse |
| Platforms | | e.g. Android, iOS, Steam |
| Unity version / render pipeline | | e.g. 6000.0.40f1 / URP |
| Multiplayer | | no · yes (`/feature` sets yes when a multiplayer feature is approved) |
| Stack headline | | networking · backend · ads · IAP · analytics, or none |
| Min OS / device | | e.g. Android 8 / 3 GB RAM · iOS 15 |
| Compliance | | COPPA · GDPR · none — list every one that applies |
| Art / asset source | | placeholder · store pack · custom |
| Save / offline | | local · cloud; offline-capable yes · no |
| Localization | | EN only · list of languages |
| GDD path | | default `docs/gdd.md` |
| KPI targets (D1/D7/D30, ARPDAU, crash-free) | | per milestone, or unset |
| Data pack | | `.memory/advisory/data/<period>/`, or none |
| App ids | | bundle id, store app ids — client-safe public ids only |
| Secrets / signing | | secret store name and credential ids (keystore alias, CI credential ids) — never a value |
| Feature root | | default `Assets/_Project/Scripts/` |
| Namespaces | | default asmdef `rootNamespace` + path relative to its folder |
| Unity CLI editor alias | | |
| Build targets | | |
| Test command | | |
| MCP servers configured | | |
| Code search | | xerj prefix `<kebab project name>` · Grep |

## Perf budget
One row per device tier. An empty cell gets no verdict from `performance-qa-engineer`.

| Tier / device | Frame ms | GC B/frame | RAM MB | Draw calls | Install MB |
|---|---|---|---|---|---|
| | | | | | |
