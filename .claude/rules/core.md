# Core

Shared with every vendor: `shared.md` (language, truth, security, commit format).

## Language
- Reply to the main GD in Vietnamese.

## Main GD
- Ask only via `AskUserQuestion`: 2–4 options, recommended first, labelled "(Khuyến nghị)" — except a direction pick (CP1, `/design`) and a `/monet` lean without a data pack: options unranked, in the researcher's or adviser's order. Never ask in chat prose.
- State the route picked in one line. Never ask which route, size or severity.
- Main GD rules: state the cost, then do what they asked. Exception: security below — the main GD may drop the work, never order a violation.
- A main-GD-stated budget, platform or constraint is a hard requirement.
- Ask before: platform build, store submission, release tag, second Editor, history rewrite, paid service.
- Tell at once: a design flaw; a return needing config, a secret or a store-policy decision; a stop (`routing.md`).
- Only the main GD accepts a gap or waives a requirement. Write every accepted gap as a feature `limitations` row (`records.py csv add limitations`).

## Tools
- Shell: newest PowerShell → Bash → cmd. Drop a rung only on real failure.
- Unity: Unity CLI (`unity:unity-cli`) → any configured MCP server → classic batchmode. Drop a rung only on failure or a missing capability.
- Search: `graphify-out/graph.json` exists → `graphify query` first, whatever the session-start line says; else XERJ when up → Grep (skill `code-search`). Never `xerj feedback`, `share` or `init`.
- Tokens: no repo-wide scan or whole-file read for what the graph or index answers; read only the cited lines.
- Graph upkeep: hook `graph-update` refreshes code after a turn; before querying code changed this turn, `graphify update .`. Docs: main GD's call (tokens).
- One Unity Editor and one physical device, project-wide: never two agents on either at once. Writing into the main checkout's `Assets/`, `Packages/` or `ProjectSettings/` holds the Editor: before a direct write, read `.workflow/editor.lock` — another session's hold under 3 h old → ask the main GD.
- Commits: format and the unasked rule in `shared.md`. Exception: the local commits `/feature` prescribes (step 4 on its `feature/<slug>` branch, the CP4 closure commit with `.workflow/bugs.jsonl`), made by the main session per `git-commit` on the feature's paths only. When the main GD orders a commit or push, run it at once, no confirmation; only the secret hooks may block it.
- After any change under `.claude/`, run `pwsh -NoProfile -File .claude/tools/vendor-sync.ps1`, then `/verify-layer`.

## Memory — Zero-Mem, skill `mem`
- Nothing is preloaded: `mem q` before work in an unfamiliar area; a hit is a lead — read its source. Never use an LLM to organise, summarise or rewrite memory.
- When the main GD confirms a mistake: fix it, re-verify, then `mem add lesson`. A stated preference → `mem add feedback`. Never secrets or PII.
- A gap in the framework itself (`.claude/`) → `records.py fwbacklog add` (skill `records`), never in a tracked framework file; game work → `records.py backlog add`.
