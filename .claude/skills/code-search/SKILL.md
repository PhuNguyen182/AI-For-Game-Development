---
name: code-search
description: "`graphify query`, `xerj search` instead of repo-wide Grep or file scans. Use before any search across the project."
user-invocable: false
---

# code-search

- **Session start line:** one line is printed: `Search: XERJ up, prefix <p>` · `XERJ installed, node down` · `Grep`.
- **Loopback only:** a `XERJ_URL` on another machine counts as no XERJ; queries and file contents never leave this one.

## Graph first (`graphify-out/graph.json` exists)
| Need | Command |
|---|---|
| How something works, what relates to it | `graphify query "<words>" --budget 1500` |
| One symbol or concept and its neighbours | `graphify explain "<name>"` |
| Link between two things | `graphify path "<A>" "<B>"` |
| What a change breaks | `graphify affected "<name>"` |

- **Words:** matching is by node name; use identifiers. Exit 3 ambiguous (pick a listed name), 4 no match.
- **Lead, not proof:** edges can be missing or inferred; `Read` the cited lines before editing or claiming.
- **Code freshness:** hook `graph-update` runs `graphify update .` (no LLM) after a turn or at session start; log `graphify-out/.hook.log`.
- **Mid-turn:** run `graphify update .` yourself before querying code changed in this turn (`--force` after deletions).
- **Docs:** the hook adds no meaning from docs; after a large docs change offer `/graphify . --update` (costs tokens).
- **No graph:** never build one unasked. Many searches ahead → offer `graphify extract . --code-only` (no LLM) or `/graphify` (docs, costs tokens).
- **No shell:** the main session runs the query and puts the hits in the brief.
- **Fall through:** to XERJ / Grep on an exact literal or one known file, no match, or a graph miss.

## XERJ up
| Need | Command |
|---|---|
| Passages for plain words | `xerj search "<words>" --prefix <p> -k 5` (`--full 1200` for longer passages) |
| Where a symbol is defined | `xerj def <Symbol> --prefix <p>` (`--kind class`, `--lang csharp`) |
| Then | `Read` the file:line it returns — only that range |

- **Ranking:** lexical; use the words the code uses (identifiers, log text), not a description.
- **Freshness:** the index is refreshed incrementally at session start; recent edits may lag, so read the file before relying on a hit.
- **Hidden folders:** `.claude/`, `.workflow/`, `.memory/` are never indexed; Grep them, or use skill `mem` for memory and docs.
- **Guard:** the `search-guard` hook denies a repo-wide content Grep while XERJ is up; Grep on a file, a folder two levels deep, or for file lists stays allowed.
- **Never:** `xerj feedback`, `xerj share` or `xerj init`; they publish data or rewrite agent files.
- **Approval:** before any of the three, `AskUserQuestion` in the main session, `Needs-decision` when dispatched.

## XERJ down or absent
- **Fallback:** Grep / Glob, narrowest path first.
- **Starting a node:** the main GD's call: `xerj --data-dir ~/xerj-data` (data dir outside the repo).
