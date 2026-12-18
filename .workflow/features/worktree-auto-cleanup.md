# Automatic worktree cleanup after merge

- State: records.py feature show worktree-auto-cleanup
- Bugs: bugs.py list --feature worktree-auto-cleanup

<!-- State, rounds and stop rules live in the feature registry; each table below is a CSV the records CLI writes (skill records). -->

## Request (verbatim)
> bạn kiểm tra cho tôi xem trong project này, về quy tắc làm feature mà phải tạo worktree mới, yêu cầu tự động dọn dẹp hết các worktree, tag, nhánh thừa không sử dụng đến sau khi thực hiện xong và merge vào worktree chính. Quá trình dọn dẹp này bắt buộc phải chạy tự động nagy sau khi tính năng đã được hoàn thiện

After the audit reply (no such rule exists; five-step fix proposed), the main GD answered:

> thêm đi

The approved proposal, as presented to the main GD:
1. New mode `-Clean -Slug <s>` in `.claude/tools/lane-worktree.ps1`: removes only the worktrees, `lane/<s>/*` branches and `backup/*` tags created by that feature, and only after proving their content is in the target branch. Unproven → keep and report.
2. `/feature` CP4: successful merge → mandatory `-Clean` → `git branch -d feature/<slug>` → `worktrees: none`.
3. `/fix`: run `-Clean` after `-Apply` and a passing regression test.
4. Allow this script to run without a prompt; keep `ask` on raw `git worktree remove`.
5. Tests in `.claude/tools/tests/vendor.lane.tests.ps1`.

Known trap stated in the proposal: `-Apply` brings changes back as a patch, not a merge, so the worktree stays dirty and the lane branch can look merged while holding none of the worker's work. `git branch --merged` is not a valid deletion condition; compare the worktree's tree with what landed on the feature branch.

## Main GD decisions

- Rows: records.py csv render decisions --feature worktree-auto-cleanup

## Spec
[worktree-auto-cleanup.spec.md](worktree-auto-cleanup.spec.md)

## Log

- Rows: records.py csv render log --feature worktree-auto-cleanup

## Tests

- Rows: records.py csv render tests --feature worktree-auto-cleanup

## Known limitations

- Rows: records.py csv render limitations --feature worktree-auto-cleanup
