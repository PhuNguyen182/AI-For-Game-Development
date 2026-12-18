# Crash triage (Crashlytics pull and prioritised dataset)

- State: records.py feature show crash-triage
- Bugs: bugs.py list --feature crash-triage

<!-- State, rounds and stop rules live in the feature registry; each table below is a CSV the records CLI writes (skill records). -->

## Request (verbatim)
> bây giờ, có agent hay skill nào phụ trách việc điều tra và sửa crash và ANR. Plugin và MCP cho phép thao tác với firebase. Khi đấy sẽ kéo các báo cáo từ crashlytics về, sắp xếp lại thành báo cáo, sắp xếp độ ưu tiên thành 1 tập dữ liệu. Rồi sau đấy tôi sẽ yêu cầu điều tra, sửa lỗi tùy theo mục đích.

Change 1 (2026-12-17)
> bổ sung luôn cho tôi slash command đẩy file symbol và file mapping lên firebase crashlytics. input là đường dẫn folder chứa một trong các file sau: file build, file mapping, file symbol hoặc đường dẫn cụ thể đến các file trên, tự suy ra folder chứa nó để tìm file symbol và mapping nếu tìm thấy. Nếu không thấy thì chỉ thông báo lỗi là chưa có và dừng lại. Thông tin về app luôn được lưu trong file .plist hoặc .json tùy platform. Lệnh này không chạy tự động, tôi ra lệnh thì mới chạy

Change 2 (2026-12-17)
> có thể viết luôn đoạn script Unity post-build, tự động đẩy khi phát hiện build AAB vào skill, để tôi có thể copy vào project sau này

## Main GD decisions

- Rows: records.py csv render decisions --feature crash-triage

## Spec
Acceptance criteria:
1. `/crash-triage` pulls FATAL, ANR and NON_FATAL top issues for an app over `--days` (default 28, max 90) through `firebase-tools@15.32.1 mcp` with a read-only `--tools` allowlist.
2. Output lives in `<game>/.workflow/crashlytics/` with a self-written `.gitignore` of `*`; `git status` in the game repo shows none of it.
3. `issues.json` keeps a stable `CR-###` per (appId, issue id) across runs.
4. Score and tier: users x type weight (FATAL 3, ANR 2, NON_FATAL 0.5) x 1.5 latest version x 1.5 REGRESSED x 1.3 FRESH; P0 FATAL/ANR in latest version and score >= 25% of top; P1 score >= 10% of top or regressed FATAL/ANR; P2 score >= 2% of top; P3 rest.
5. `report.md` and `report.csv` show CR, tier, type, title, users, events, latest, signals, trend (new/rising/falling/flat/gone) and the linked BUG id + status.
6. A bug links to an issue by `crashlytics:<full issue id>` in the ledger; the dataset holds no fix state.
7. Sample events for one CR are fetched on demand and written through a field allowlist: no installation id, session id, user, breadcrumbs, logs or custom keys.
8. Nothing writes to Crashlytics and nothing edits game code.
9. Unit tests, `/verify-layer` and the hook suite pass; live run works on aga-001-night99 and aga002---runaway.
10. `/crashlytics-upload <path>` (user-invoked only): from a folder or a build/mapping/symbol file path it finds the symbol and mapping files and uploads them for the app id in google-services.json or GoogleService-Info.plist; neither found -> error and stop.
11. A mapping is uploaded only with the Crashlytics build id of the build it belongs to; ambiguous or unmatched -> stop and say why.
12. The skill ships one self-contained Unity Editor script, copied into a project by hand, that uploads after a successful AAB build. Nothing is installed into any game project by this feature.

## Log

- Rows: records.py csv render log --feature crash-triage

## Tests

- Rows: records.py csv render tests --feature crash-triage

## Known limitations

- Rows: records.py csv render limitations --feature crash-triage
