# Multi-vendor workers

- State: records.py feature show multi-vendor-workers
- Bugs: bugs.py list --feature multi-vendor-workers

<!-- State, rounds and stop rules live in the feature registry; each table below is a CSV the records CLI writes (skill records). -->

## Request (verbatim)
> @docs/multi-agent-setup.md từ file này bạn hãy thảo luận cùng tôi về quy trình làm việc mới, kết hợp linh hoạt 3 hãng model AI để làm việc hiệu quả và tiết kiệm. Có thể phân chia linh hoạt giữa các hãng model tùy theo trạng thái subscription mà giao việc. Dựa trên bộ agent, rule, skill, hook, settings, workflow, style, ... hiện tại - vốn chỉ dành cho Claude, hãy thảo luận về việc chuyển đổi làm sao để cả 3 đều có thể đọc được hoặc làm theo được. Những gì có thể giữ nguyên, dùng chung, những gì phải chỉnh sửa hoặc clone ra bản khác để tương thích với model hãng khác (OpenAI, Gemini) thì phải nêu rõ ràng

Follow-up questions answered in the plan discussion (main GD, 2026-11-30): model equivalence with exact names for ported sub-agent files; the assign → receive → execute → report exchange; automatic vendor/model switch and fallback to Claude on quota exhaustion; whether CSV/db record keeping stays as before.

Direction source: approved plan, copied to `.workflow/features/multi-vendor-workers.plan.md`.

## Main GD decisions

- Rows: records.py csv render decisions --feature multi-vendor-workers

## Spec
Tech Spec (L): [multi-vendor-workers.spec.md](multi-vendor-workers.spec.md) — 38 acceptance criteria, rev 2.1 build waves (D-012, D-014); AC36/A23 reworded by D-023.

## Log

- Rows: records.py csv render log --feature multi-vendor-workers

## Tests

- Rows: records.py csv render tests --feature multi-vendor-workers

## Known limitations

- Rows: records.py csv render limitations --feature multi-vendor-workers
