---
paths:
  - "**/*.cs"
---

# C#

Full detail: skill `csharp-standards`. Feature docs: skill `feature-docs`.

## Boundaries
- Game rules (damage, cooldowns, economy, state machines) live only in a Core assembly (`<Feature>/Core`, `noEngineReferences`). Client code calls them, never reimplements them.
- Core assemblies (`Core/`, `DataModels/`): no `UnityEngine`, deterministic — no `UnityEngine.Random` (inject a seeded RNG), no wall-clock time. Client resolves Unity data (raycasts) and passes it in.
- New feature → `<feature root>/<Feature>/` layout (`CLAUDE.md`, default `Assets/_Project/Scripts/`); folder names PascalCase, no `.`. Namespace = asmdef `rootNamespace` + path relative to its folder; asmdef `name` = `rootNamespace` = folder path. Moving a file updates its namespace in the same change.
- Validate only at real boundaries: user input, save data, network messages, SDK callbacks, Inspector slots, Unity API returns.
- Token, nonce or any security value → `RandomNumberGenerator`, never `System.Random`, `UnityEngine.Random` or a game RNG; token design → `security-reviewer`.

## Style
- Explicit access modifier on every type and member. `using` outside the namespace. File-scoped namespaces need C# 10 — Unity 6.0 is C# 9, so block-scoped unless the project's compiler is newer.
- Allman braces, 4 spaces. Never a body on its header's line; a one-statement body may skip braces.
- No `this.` unless it is needed: a parameter or local shadows the member, or an extension method is called on the instance.
- `var` only when the type is obvious; explicit type in `foreach`. Keywords over `System.Int32`.
- Null: `is null` / `is not null` for plain C#; implicit bool (`if (target)`) for `UnityEngine.Object`.
- Modern operators (`?.`, `??=`, pattern matching, `switch` expressions). Check the project's C# version before newer syntax.
- No magic numbers or strings. No `[Obsolete]` APIs in new code.
- Catch specific exceptions only; `using` for `IDisposable`.

## Naming
- Every name (type, method, variable, parameter, file, asset) is clear, states its meaning and is no longer than that needs: `spawnDelay`, not `d` or `delayTimeBeforeEnemySpawns`.
- Types and properties are nouns, methods are verbs. No context repetition (`Player.health`), no invented abbreviations.
- Casing per .NET and Unity conventions: private fields `_camelCase`, static `s_camelCase`, serialized fields `camelCase`, constants PascalCase, booleans `Is/Has/Can`, handlers `On<Event>`, async `…Async`.

## Comments
- English. Comment only what is important and not evident from the code; otherwise no comment.
- Every comment has two levels, in order: 1. what it does, 2. why it does it that way.
- Inline: two `//` lines, what then why. Complex member: XML doc — `<summary>` what, `<remarks>` why.

## Hot paths (`Update`, `FixedUpdate`, per-tick)
- No allocation: no `new`, LINQ, string building or boxing.
- Cache `GetComponent`, `Camera.main`, Animator hashes, `WaitForSeconds`. Never `Find*`, `SendMessage`, string `Invoke`.
- Pool high-frequency instantiate/destroy. No empty Unity magic methods.
- Every subscription, coroutine and pooled rent has a matching release in `OnDisable`/`OnDestroy`. Named handlers, not lambdas, for lifetime-bound events.

## Scope
- SOLID, KISS, YAGNI. Build only what the spec asks; touch only what the change needs; flag the rest.
