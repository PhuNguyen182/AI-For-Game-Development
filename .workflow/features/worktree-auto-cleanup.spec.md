# worktree-auto-cleanup — spec

Size M · risk flag yes · profile n/a (framework repo) · feature root `.claude/` · serial, one implementer.

## `-Clean` contract

`lane-worktree.ps1 -Clean -Slug <s> (-Into <ref> | -IntoWorkingTree) [-Worktree "<p1>;<p2>"] [-FeatureBranch] [-DryRun] [-Repo <dir>]`

Scope (read-only inventory):
- Worktrees whose branch is under `refs/heads/lane/<s>/`.
- Paths given in `-Worktree` (`;`-separated: `pwsh -File` cannot bind arrays).
- Lane branches with no worktree.
- Tags under `refs/tags/backup/<s>/`.
- `refs/heads/feature/<s>`, only with `-FeatureBranch`.

The trailing `/` in each ref prefix keeps slug `a` from matching `a-b`. Worktrees are picked by branch, never by path name.

Proofs. T = the commit `-Into` resolves to; with `-IntoWorkingTree`, T = the main checkout's HEAD.
- **P-merged:** the worktree has no tracked, staged or untracked change, and its HEAD is an ancestor of T.
- **P-applied:** the worktree's current tree (computed in a temporary index; its own index untouched) equals the tree recorded by `-Apply`. Then, for every path in `diff --no-renames <recorded base> <recorded tree>`:
  - normal mode: some commit in `<base>..T` (T included) has the recorded entry at every one of those paths. Literal pathspecs. Cap 2000 commits; past that the item is kept.
  - `-IntoWorkingTree`: the main checkout's file hashes (`hash-object --path`) to the recorded blob, or is absent for a deletion. Fallback: the normal-mode check against HEAD.

Algorithm order:
1. Check arguments, resolve the main checkout.
2. Worktrees.
   - Kept without a proof attempt: the main checkout, a locked worktree, one containing the cwd or the running script, one with a merge, rebase or cherry-pick in progress.
   - Prunable (directory gone): only the ancestry check applies.
   - P-merged → `git worktree remove`. Else P-applied → `git worktree remove --force` (one `--force`, so a locked worktree can never go). Else kept.
   - Ignored files go with a removed worktree.
3. Branches. Kept while any remaining worktree has it checked out. Deleted when its tip is an ancestor of T, or its worktree passed P-applied in this run. Delete with `update-ref -d <ref> <old-oid>`. A branch held by an explicitly passed `-Worktree` is never the `-Into` branch or any `feature/*` branch.
4. Tags under `backup/<s>/`: deleted when their commit is an ancestor of T, or their tree equals the tree of a commit in T's history. Else kept.
5. `-FeatureBranch`: delete `feature/<s>` only when it is an ancestor of T, is not T's branch and is not checked out anywhere.
6. Print the summary, exit.

Output, one line per item:
- `Removed worktree: <path> (<branch>, proof: merged|applied <sha>)`
- `Deleted branch: <ref> (<sha>)`
- `Deleted tag: <ref> (<sha>)`
- `Kept worktree|branch|tag: <name> (<reason>)`
- `Unscoped tag: backup/<name> (not deleted: no slug)`
- `-DryRun` prints `Would remove …` / `Would delete …`.
- Last line: `Clean: <r> removed, <k> kept`.

Exit codes: 0 nothing kept · 1 one or more kept, including a failed removal · 64 usage error · 70 git or internal failure.

`-Apply` change: after a successful apply it writes `{version, base, tree, utc}` as `lane-apply.json` in the worktree's own git dir (`git rev-parse --git-dir`). The latest `-Apply` overwrites it.

## Change after CP2 (main GD, overrides anything below or above that conflicts)

- `-IntoWorkingTree` is cut: no switch, no working-tree proof. `-Into <ref>` is required. Passing `-IntoWorkingTree` is a usage error (64).
- AC11 becomes: an applied change that is present only uncommitted in the main checkout's working tree is kept by `-Clean -Into HEAD` (exit 1); after it is committed, the same command removes the worktree and branch.
- `/fix`: `-New -Slug bug-<nnnn> -Task fix`; no cleanup after the regression test. `-Clean -Slug bug-<nnnn> -Into HEAD` runs right after the commit that holds the fix lands (the main GD's commit order).

## Acceptance criteria

1. A clean worktree whose tip is an ancestor of `-Into` is removed without `--force`; its branch is deleted; exit 0.
2. A worktree after `-Apply` plus a target commit holding the change is removed with `--force`; its branch is deleted even though its tip is not an ancestor of the target.
3. `-Apply` ran but the change is not committed, or a touched path differs in every candidate commit: worktree and branch kept with the reason; exit 1.
4. A worktree edited after `-Apply` is kept, reason "changed since -Apply".
5. A dirty or untracked-only worktree with no `-Apply` record is kept.
6. A clean worktree with a commit not in the target is kept.
7. Never touched: main checkout, locked worktree, worktree holding cwd or the running script, other slugs (`-Slug a` leaves `lane/a-b/*`, `backup/a-b/*`), unscoped `backup/*` tags (listed, no effect on exit code).
8. `backup/<s>/*` tags deleted only under the tag proof; the rest kept with a reason.
9. An orphan lane branch is deleted if it is an ancestor of the target, else kept.
10. `-FeatureBranch` follows rule 5. Without the switch `feature/<s>` is untouched.
11. `-IntoWorkingTree`: an applied change present in the main working tree → removed; a differing main-tree file → kept.
12. An explicit `-Worktree` path is cleaned under the same proofs. Not a linked worktree, or the main checkout → exit 64.
13. `-DryRun` changes nothing (worktree list, refs, directories); same exit code.
14. A second run prints `Clean: 0 removed, 0 kept`, exit 0.
15. Exit 64: missing `-Slug`; both or neither of `-Into` / `-IntoWorkingTree`; unresolvable `-Into`; `-Into` under `lane/<s>/`; `-Clean` with another mode. All existing VS-LANE cases still pass.
16. The `-Apply` record appears in neither the worktree's nor the main checkout's status.
17. `settings.json` allows `pwsh -NoProfile -File .claude/tools/lane-worktree.ps1 -Clean *` for Bash and PowerShell. Ask rules for `git worktree remove*` and `git update-ref -d*` unchanged.
18. git-guard allows bare `git tag backup/<s>/<op>-<utc>` and `git tag -d backup/<s>/x`; tag forms with options stay blocked.
19. Workflow text runs `-Clean` at the points listed under Files. Kept items → CP4 `limitations` row; registry `worktrees` lists only kept entries. vendor-sync runs, `/verify-layer` passes.
20. The live trial passes.

## Files

- `.claude/tools/lane-worktree.ps1`: `-Clean` mode, `-Apply` record, help, usage, exit codes.
- `.claude/tools/tests/vendor.lane.tests.ps1`: tests below.
- `.claude/hooks/git-guard.ps1`: line 62 message only (`backup/<slug>/<op>-<utc>`). Hook test cases in `.claude/hooks/tests/`.
- `.claude/settings.json`: two allow rules.
- `.claude/skills/feature/SKILL.md`: serial worktree step, after the commit: `-Clean -Into feature/<slug>`. Lanes step 4, after the merge: same. CP4 Close: after a successful merge, mandatory `-Clean -Into <base> -FeatureBranch`; branch kept by the main GD → `-Into feature/<slug>` without `-FeatureBranch`. Kept items → `limitations`; `worktrees` → kept entries or `none`. Abandon unchanged.
- `.claude/skills/fix/SKILL.md`: `-New -Slug bug-<nnnn> -Task fix`; after the regression test passes, `-Clean -Slug bug-<nnnn> -IntoWorkingTree`.
- `.claude/rules/routing.md` (Dispatch → Worktree steps): append "then `-Clean`".
- `.claude/skills/git-safety-anchor/SKILL.md` + `references/anchor-and-undo-recipes.md`: anchors named `backup/<slug>/<op>-<utc>` when the brief has `Feature:` or `Bug:`; Cleanup bullet names `-Clean`; one radius-3 exception for `-Clean`'s proof-gated `worktree remove --force`.
- `.claude/agents/git-expert.md`: same exception and naming.
- `docs/multi-agent-setup.md`: flow step 5, tool table, exit codes, fixture list.

## Tests (throwaway repos, owner general-purpose)

`VS-LANE-CLEAN-` merged (AC1), applied (2), trap (3), edited (4), dirty (5), unmerged (6), guard (7), tags (8), orphan (9), feature (10), worktree-mode (11), explicit (12), dryrun (13), idempotent (14), usage (15), settings (17); `VS-LANE-APPLY-record` (16); HK git-guard cases (18); `/verify-layer` (19); manual live trial (20).

## Live trial (AC20)

W = `.claude/worktrees/worktree-auto-cleanup-build-a1`, L = `lane/worktree-auto-cleanup/build-a1`.

1. In W: run tests, vendor-sync, `/verify-layer`.
2. Commit on L (check `git -C W branch --show-current` is L). Only `.claude/`, `docs/`, vendor-sync outputs; never `.workflow/`. Record the tip sha.
3. Before the merge, write `.workflow/evidence/worktree-auto-cleanup/live-trial.md`: `git worktree list --porcelain`, `for-each-ref refs/heads/lane refs/tags/backup`, main checkout `git status --porcelain`.
4. Target is `develop` (D-005): git-expert anchors `backup/worktree-auto-cleanup/merge-<utc>`, merges `develop` into L in W, then fast-forwards `develop` to L without checking it out. No push.
5. In W on the merged tree: rerun tests, `vendor-sync -Check`, `/verify-layer` (before the fast-forward).
6. From the project root, run the script from a `git archive develop .claude/tools .claude/hooks` copy in the scratchpad (the main checkout stays on its branch): `-Clean -Slug worktree-auto-cleanup -Into develop -DryRun`, then without `-DryRun`. Expect exit 0: W removed, L and both anchor tags deleted.
7. Verify: the L tip is an ancestor of `develop`; W gone; L and the anchor tags do not resolve; other worktrees, lane branches, tags and main status match step 3. A leftover empty folder from BUG-0014 is recorded, not a failure.
8. Rerun `-Clean`: `0 removed, 0 kept`, exit 0. `worktrees` → `none`. Append outputs to the evidence file.

## Assumptions

- Ignored files are discarded with a worktree that passed its proof.
- Kept items do not block CP4 close.
- Submodules not handled: such a worktree is kept.
- `/fix` uses slug `bug-<nnnn>`.
- Live leftovers of `multi-vendor-workers` are not touched by this feature.
