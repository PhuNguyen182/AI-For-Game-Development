"""Crashlytics triage: pull top issues, keep a prioritised local dataset, fetch sample events. Stdlib only, read-only on Crashlytics.

  python3 -I crash_triage.py --game <root> pull [--app <app id>] [--days 28]
  python3 -I crash_triage.py --game <root> report
  python3 -I crash_triage.py --game <root> samples CR-003 [--count 5]

Network access lives in pull.mjs, which prints JSON and writes nothing. Everything written here goes under
<game>/.workflow/crashlytics/, which ignores itself. Exit codes: 0 ok, 1 failed (nothing overwritten), 2 usage,
3 several app ids found (the list is on stderr).
"""
from __future__ import annotations

import argparse
import contextlib
import csv
import datetime as dt
import io
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from fractions import Fraction
from pathlib import Path
from urllib.parse import quote

# ---------------------------------------------------------------- constants

TYPES = ("FATAL", "ANR", "NON_FATAL")
SEVERE = ("FATAL", "ANR")  # the types that can be P0, and that a regression lifts to P1
TYPE_WEIGHT = {"FATAL": Fraction(3), "ANR": Fraction(2), "NON_FATAL": Fraction(1, 2)}
LATEST_FACTOR = Fraction(3, 2)
SIGNAL_FACTOR = {"REGRESSED": Fraction(3, 2), "FRESH": Fraction(13, 10)}
TIER_PERCENT = {"P0": 25, "P1": 10, "P2": 2}  # score as a percentage of the app's top FATAL/ANR score, inclusive
TREND_BAND_PERCENT = 20  # users within +/- this much of the baseline is flat
PAGE_SIZE = 100  # rows per topIssues call; the tool has no page token, so a full page is reported as capped
DEFAULT_DAYS = 28
MAX_DAYS = 90
MARGIN = dt.timedelta(hours=1)  # the API refuses a start time 90 days ago or older
DEFAULT_SAMPLES = 5
MAX_SAMPLES = 20
FETCH_TIMEOUT_SECONDS = 600
BUGS_TIMEOUT_SECONDS = 60
CONSOLE_PREFIX = "https://console.firebase.google.com/"
SKIP_DIRS = {"Library", "Temp", "Logs", "UserSettings"}

# Sample events: a key absent from these tables never reaches disk. None = text leaf; a set = mapping with those text leaves.
EVENT_ALLOW = {
    "platform": None, "eventTime": None, "processState": None, "appOrientation": None, "crashlyticsSdkVersion": None,
    "threads": None, "exceptions": None, "errors": None,
    "issue": {"id", "title", "subtitle", "errorType"},
    "device": {"displayName", "marketingName", "architecture", "formFactor"},
    "operatingSystem": {"displayName", "displayVersion", "os", "type", "deviceType", "modificationState"},
    "version": {"displayName", "displayVersion", "buildVersion"},
    "memory": {"used", "free"},
    "storage": {"used", "free"},
    "blameFrame": {"line", "file", "symbol", "offset", "address", "library", "owner", "blamed"},
}

RX_APP_ID = re.compile(r"\d+:\d+:(?:android|ios|web):[0-9A-Za-z]+")
RX_ISSUE_ID = re.compile(r"[0-9A-Za-z_-]{1,128}")
RX_CR = re.compile(r"CR-\d{3,}")
RX_EMAIL = re.compile(r"[\w.!#$%&'*+/=?^`{|}~-]+@((?:[\w-]+\.)+([^\W\d_]{2,}))")
NOT_A_TLD = {"so", "dylib"}  # HIDL and versioned library names: mapper@4.0-impl.so
RX_AUTH = re.compile(r"login|logged in|authenticat|unauthori[sz]ed|credential|permission|\b40[13]\b|reauth", re.I)
RX_BUG_REF = re.compile(r"crashlytics:([0-9A-Za-z_-]+)")

DATASET = "issues.json"
BUGS_PY = Path(__file__).resolve().parents[2] / "bugs" / "scripts" / "bugs.py"
PULL_MJS = Path(__file__).resolve().parent / "pull.mjs"


class Failure(Exception):
    """Stops the command with exit 1 and this message. Raised before any dataset write."""


class FetchError(Failure):
    """Crashlytics could not be read."""


class Ambiguous(Exception):
    """Several Firebase app ids: the caller has to pick one."""


# ---------------------------------------------------------------- scoring


def score(users: int, error_type: str, in_latest: bool, signals) -> Fraction:
    value = users * TYPE_WEIGHT[error_type]
    if in_latest:
        value *= LATEST_FACTOR
    for name, factor in SIGNAL_FACTOR.items():
        if name in signals:
            value *= factor
    return value


def tier(value: Fraction, top: Fraction, error_type: str, in_latest: bool, signals) -> str:
    def reaches(name):
        return top > 0 and value * 100 >= top * TIER_PERCENT[name]

    if error_type in SEVERE and in_latest and reaches("P0"):
        return "P0"
    if reaches("P1") or (error_type in SEVERE and "REGRESSED" in signals):
        return "P1"
    if reaches("P2"):
        return "P2"
    return "P3"


def trend(users: int, error_type: str, issue_id: str, baseline) -> str:
    if baseline is None:
        return "n/a"
    before = baseline["issues"].get(issue_id)
    if before is None:
        return "n/a" if error_type in baseline["capped"] else "new"
    old = before["users"]
    if users * 100 > old * (100 + TREND_BAND_PERCENT):
        return "rising"
    if users * 100 < old * (100 - TREND_BAND_PERCENT):
        return "falling"
    return "flat"


# ---------------------------------------------------------------- versions


def display_version(display_name: str) -> str:
    return re.sub(r"\s*\([^()]*\)\s*$", "", display_name).strip()


def _numbers(text: str) -> tuple:
    nums = [int(n) for n in re.findall(r"\d+", text)]
    while nums and nums[-1] == 0:  # 1.2 and 1.2.0 are one version; the build decides between them
        nums.pop()
    return tuple(nums)


def latest_version(display_names):
    """Highest version, then highest build: reports list versions by event count, which says nothing about recency."""
    def key(name):
        build = re.search(r"\(([^()]*)\)\s*$", name)
        return _numbers(display_version(name)), _numbers(build.group(1)) if build else ()

    return max(display_names, key=key, default=None)


# ---------------------------------------------------------------- redaction and the event allowlist


def redact(text: str) -> str:
    return RX_EMAIL.sub(lambda m: m.group(0) if m.group(2).lower() in NOT_A_TLD else "[email]", text)


def _leaf(value):
    if isinstance(value, str):
        return redact(value)
    if isinstance(value, (int, float, bool)):
        return value
    return None


def sanitize_event(raw):
    """A new dict built only from EVENT_ALLOW, or None. Fails closed: a value of the wrong shape is dropped, not copied."""
    if not isinstance(raw, dict):
        return None
    clean = {}
    for key, sub in EVENT_ALLOW.items():
        value = raw.get(key)
        if sub is None:
            kept = _leaf(value)
        elif isinstance(value, dict):
            kept = {k: _leaf(value[k]) for k in sorted(sub) if k in value and _leaf(value[k]) is not None} or None
        else:
            kept = None
        if kept is not None:
            clean[key] = kept
    return clean or None


# ---------------------------------------------------------------- files


def out_dir(game: Path) -> Path:
    return game / ".workflow" / "crashlytics"


def atomic_write(path: Path, text: str):
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=path.name + ".", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as fh:
            fh.write(text)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise


def dump_json(value) -> str:
    return json.dumps(value, ensure_ascii=False, indent=1) + "\n"


def ensure_dir(game: Path) -> Path:
    """The output folder with its `*` .gitignore in place, before any other file is written into it."""
    folder = out_dir(game)
    folder.mkdir(parents=True, exist_ok=True)
    ignore = folder / ".gitignore"
    try:
        lines = ignore.read_text(encoding="utf-8").splitlines()
    except (FileNotFoundError, UnicodeDecodeError):
        lines = []
    if lines != ["*"]:
        atomic_write(ignore, "*\n")
    return folder


def load_dataset(game: Path) -> dict:
    path = out_dir(game) / DATASET
    if not path.exists():
        if any((out_dir(game) / "history").glob("*.json")):
            raise Failure("%s is missing but history/ is not empty: restore it, or aliases would be reused" % path)
        return {"version": 1, "next": 1, "aliases": {}, "apps": {}}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        ok = data["version"] == 1 and isinstance(data["next"], int) and isinstance(data["aliases"], dict) and isinstance(data["apps"], dict)
    except (ValueError, KeyError, TypeError):
        ok = False
    if not ok:
        raise Failure("%s cannot be read: restore or repair it by hand; it is not overwritten" % path)
    return data


def alias_of(data: dict, app_id: str, issue_id: str) -> str:
    known = data["aliases"].setdefault(app_id, {})
    if issue_id not in known:
        known[issue_id] = "CR-%03d" % data["next"]
        data["next"] += 1
    return known[issue_id]


def stamp(moment: dt.datetime) -> str:
    return moment.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def find_baseline(game: Path, app_id: str, days: int):
    """The newest snapshot of this app taken with the same --days, or None."""
    best = None
    for path in sorted((out_dir(game) / "history").glob("*.json")):
        try:
            snap = json.loads(path.read_text(encoding="utf-8"))
            usable = snap["appId"] == app_id and snap["days"] == days and isinstance(snap["issues"], dict) and isinstance(snap["capped"], list)
            when = snap["pulledAt"]
        except (ValueError, KeyError, TypeError):
            print("warning: unreadable snapshot skipped: %s" % path.name, file=sys.stderr)
            continue
        if usable and (best is None or when >= best["pulledAt"]):
            best = snap
    return best


def snapshot_path(folder: Path, app_id: str, days: int, moment: dt.datetime) -> Path:
    base = "%s-%s-d%d" % (moment.astimezone(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ"), app_id.replace(":", "_"), days)
    path, n = folder / (base + ".json"), 1
    while path.exists():
        n += 1
        path = folder / ("%s-%02d.json" % (base, n))
    return path


# ---------------------------------------------------------------- app id discovery


def discover_app_ids(game: Path) -> dict:
    """{app id: [files naming it]} from google-services.json and GoogleService-Info.plist under <game>/Assets."""
    found = {}

    def add(app_id, path):
        if isinstance(app_id, str) and RX_APP_ID.fullmatch(app_id):
            files = found.setdefault(app_id, [])
            rel = path.relative_to(game).as_posix()
            if rel not in files:
                files.append(rel)

    for folder, dirs, files in os.walk(game / "Assets"):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        for name in sorted(files):
            path = Path(folder) / name
            try:
                if name == "google-services.json":
                    for client in json.loads(path.read_text(encoding="utf-8-sig"))["client"]:
                        add(client["client_info"]["mobilesdk_app_id"], path)
                elif name == "GoogleService-Info.plist":
                    with open(path, "rb") as fh:
                        add(plistlib.load(fh)["GOOGLE_APP_ID"], path)
            except Exception:  # any parse failure: the file's text (it holds an API key) stays out of the message
                print("warning: could not read an app id from %s" % path.relative_to(game).as_posix(), file=sys.stderr)
    return found


def resolve_app(game: Path, given) -> str:
    if given:
        return given
    found = discover_app_ids(game)
    if len(found) == 1:
        return next(iter(found))
    if not found:
        raise Failure("no Firebase app id under %s: pass --app <mobilesdk_app_id or GOOGLE_APP_ID>" % (game / "Assets"))
    lines = ["several Firebase app ids: rerun with --app <id>"]
    lines += ["  %s  (%s)" % (app_id, ", ".join(files)) for app_id, files in sorted(found.items())]
    raise Ambiguous("\n".join(lines))


# ---------------------------------------------------------------- Crashlytics access


def run_pull_mjs(calls: list) -> list:
    node = shutil.which("node")
    if not node:
        raise FetchError("node is not on PATH: Node.js 20+ is required")
    try:
        res = subprocess.run([node, str(PULL_MJS)], input=json.dumps({"calls": calls}).encode("utf-8"), capture_output=True, timeout=FETCH_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        raise FetchError("pull.mjs did not answer in %d s" % FETCH_TIMEOUT_SECONDS) from None
    try:
        answer = json.loads(res.stdout.decode("utf-8"))
        ok = answer["ok"]
    except (ValueError, KeyError, TypeError):
        raise FetchError("pull.mjs exited %d without a readable answer" % res.returncode) from None
    if ok is not True:
        raise FetchError(str(answer.get("error", "unknown error")))
    return answer["results"]


def report_call(app_id: str, report: str, interval: dict, **filters) -> dict:
    return {"tool": "crashlytics_get_report", "arguments": {"appId": app_id, "report": report, "pageSize": PAGE_SIZE, "filter": {**interval, **filters}}}


def interval_of(now: dt.datetime, days: int) -> dict:
    span = min(dt.timedelta(days=days), dt.timedelta(days=MAX_DAYS) - MARGIN)
    return {"intervalStartTime": stamp(now - span), "intervalEndTime": stamp(now)}


def groups_of(answer) -> list:
    if isinstance(answer, dict):
        groups = answer.get("groups")
        if isinstance(groups, list):
            return groups
        if groups is None and "no results" in str(answer.get("usage", "")).lower():
            return []
    raise Failure("unexpected report shape from Crashlytics: nothing was written")


def count_of(value) -> int:
    text = str(value)
    if isinstance(value, bool) or not re.fullmatch(r"\d+", text):
        raise Failure("unexpected count in a Crashlytics report: nothing was written")
    return int(text)


def text_of(value) -> str:
    return redact(value) if isinstance(value, str) else ""


def issue_of(group, error_type: str) -> dict:
    issue = group.get("issue") if isinstance(group, dict) else None
    issue_id = issue.get("id") if isinstance(issue, dict) else None
    metrics = group.get("metrics") if isinstance(group, dict) else None
    if not isinstance(issue_id, str) or not RX_ISSUE_ID.fullmatch(issue_id) or not isinstance(metrics, list) or not metrics or not all(isinstance(m, dict) for m in metrics):
        raise Failure("unexpected issue row from Crashlytics: nothing was written")
    uri = issue.get("uri")
    sample = issue.get("sampleEvent")
    return {
        "issueId": issue_id, "errorType": error_type,
        "title": text_of(issue.get("title")), "subtitle": text_of(issue.get("subtitle")),
        # Users do not add up across metric rows; events do.
        "users": max(count_of(m.get("impactedUsersCount", 0)) for m in metrics),
        "events": sum(count_of(m.get("eventsCount", 0)) for m in metrics),
        "firstSeenVersion": text_of(issue.get("firstSeenVersion")), "lastSeenVersion": text_of(issue.get("lastSeenVersion")),
        "uri": uri if isinstance(uri, str) and uri.startswith(CONSOLE_PREFIX) else "",
        "sampleEvent": sample if isinstance(sample, str) else "",
    }


# ---------------------------------------------------------------- pull


def build_app(data: dict, app_id: str, days: int, now: dt.datetime, fetch, baseline) -> dict:
    """One app's new dataset entry, from one complete set of calls. Any failure raises before the caller writes anything."""
    interval = interval_of(now, days)
    calls = [report_call(app_id, "topVersions", interval)]
    keys = [(t, None) for t in TYPES] + [(t, s) for s in SIGNAL_FACTOR for t in TYPES]
    for t, signal in keys:
        extra = {"issueSignals": ["SIGNAL_" + signal]} if signal else {}
        calls.append(report_call(app_id, "topIssues", interval, issueErrorTypes=[t], **extra))
    answers = fetch(calls)
    if not isinstance(answers, list) or len(answers) != len(calls):
        raise Failure("incomplete answer from Crashlytics: nothing was written")

    versions = []
    for group in groups_of(answers[0]):
        name = (group.get("version") or {}).get("displayName") if isinstance(group, dict) else None
        if not isinstance(name, str) or not name:
            raise Failure("unexpected version row from Crashlytics: nothing was written")
        versions.append(name)
    latest = latest_version(versions)

    found, capped, members = {}, [], {s: set() for s in SIGNAL_FACTOR}
    capped_signals = []
    for (t, signal), answer in zip(keys, answers[1:]):
        groups = groups_of(answer)
        rows = [issue_of(g, t) for g in groups]
        if signal:
            members[signal] |= {r["issueId"] for r in rows}
            if len(groups) >= PAGE_SIZE:
                capped_signals.append("%s %s" % (t, signal))
        else:
            for r in rows:
                found.setdefault(r["issueId"], r)
            if len(groups) >= PAGE_SIZE:
                capped.append(t)

    issues = []
    for r in found.values():
        signals = [s for s in SIGNAL_FACTOR if r["issueId"] in members[s]]
        in_latest = latest is not None and display_version(r["lastSeenVersion"]) == display_version(latest)
        value = score(r["users"], r["errorType"], in_latest, signals)
        issues.append(dict(r, signals=signals, inLatest=in_latest, _score=value))
    # Non-fatals reach far more users than crashes do, so they must not set the bar that decides which crash is P0.
    reference = [r for r in issues if r["errorType"] in SEVERE] or issues
    top = max((r["_score"] for r in reference), default=Fraction(0))
    for r in issues:
        r["cr"] = alias_of(data, app_id, r["issueId"])
        r["tier"] = tier(r["_score"], top, r["errorType"], r["inLatest"], r["signals"])
        r["trend"] = trend(r["users"], r["errorType"], r["issueId"], baseline)
    issues.sort(key=lambda r: (r["tier"], r["errorType"] not in SEVERE, -r["_score"], -r["users"], r["cr"]))
    for r in issues:
        r["score"] = round(float(r.pop("_score")), 1)

    gone = []
    for issue_id, before in (baseline["issues"].items() if baseline else ()):
        # A full page proves nothing about what is below it, so a capped type marks nothing gone.
        if issue_id not in found and before["errorType"] not in capped:
            gone.append(dict(before, issueId=issue_id, cr=alias_of(data, app_id, issue_id), trend="gone"))
    gone.sort(key=lambda r: (-r["users"], r["cr"]))

    return {"pulledAt": stamp(now), "days": days, "latest": latest, "baseline": baseline["pulledAt"] if baseline else None,
            "capped": capped, "cappedSignals": capped_signals, "issues": issues, "gone": gone}


def cmd_pull(game: Path, args, fetch, now: dt.datetime) -> int:
    app_id = resolve_app(game, args.app)
    data = load_dataset(game)
    baseline = find_baseline(game, app_id, args.days)
    app = build_app(data, app_id, args.days, now, fetch, baseline)
    data["apps"][app_id] = app

    folder = ensure_dir(game)
    atomic_write(folder / DATASET, dump_json(data))  # first: the aliases are on disk before anything names them
    links = render(game, data)
    history = folder / "history"
    history.mkdir(exist_ok=True)
    snap = {"appId": app_id, "days": args.days, "pulledAt": app["pulledAt"], "capped": app["capped"],
            "issues": {r["issueId"]: {k: r[k] for k in ("errorType", "title", "subtitle", "users", "events", "uri")} for r in app["issues"]}}
    atomic_write(snapshot_path(history, app_id, args.days, now), dump_json(snap))

    print_summary(folder, app_id, app, links)
    return 0


def print_summary(folder: Path, app_id: str, app: dict, links: dict):
    counts = {}
    for r in app["issues"]:
        counts[r["tier"]] = counts.get(r["tier"], 0) + 1
    print("%s, last %d days, latest %s" % (app_id, app["days"], app["latest"] or "unknown"))
    print("%d issues (%s), %d gone" % (len(app["issues"]), ", ".join("%s %d" % kv for kv in sorted(counts.items())) or "none", len(app["gone"])))
    for r in app["issues"][:10]:
        print("  %s %s %s users=%d events=%d %s %s %s" % (r["cr"], r["tier"], r["errorType"], r["users"], r["events"], r["trend"],
                                                          ", ".join(links.get(r["issueId"], [])) or "no bug", " ".join(r["title"].split())))
    for t in app["capped"]:
        print("  note: %s hit the %d-row cap" % (t, PAGE_SIZE))
    print("report: %s" % (folder / "report.md"))
    print("csv: %s" % (folder / "report.csv"))


# ---------------------------------------------------------------- bug links


def bug_links(game: Path):
    """({issue id: ["BUG-0001 (Status)", ...]}, error or None). Read through bugs.py; a game with no journal is never touched."""
    if not (game / ".workflow" / "bugs.jsonl").exists():
        return {}, None
    fields = ("title", "description", "repro", "expected", "actual", "evidence", "root_cause", "regression_test")
    text = " || char(10) || ".join("coalesce(b.%s, '')" % f for f in fields)
    query = ("SELECT id, status, txt FROM (SELECT b.id AS id, b.status AS status, %s || char(10) || "
             "coalesce((SELECT group_concat(e.note, char(10)) FROM bug_event e WHERE e.bug_uid = b.uid AND e.note IS NOT NULL), '') AS txt "
             "FROM bug b) WHERE instr(txt, 'crashlytics:') > 0 ORDER BY id" % text)
    try:
        res = subprocess.run([sys.executable, "-I", str(BUGS_PY), "--root", str(game), "sql", query, "--json"],
                             stdin=subprocess.DEVNULL, capture_output=True, timeout=BUGS_TIMEOUT_SECONDS)
        if res.returncode:
            lines = res.stderr.decode("utf-8", "replace").strip().splitlines()
            return {}, (lines[0][:200] if lines else "bugs.py exited %d" % res.returncode)
        rows = json.loads(res.stdout.decode("utf-8"))
    except (OSError, ValueError, subprocess.SubprocessError) as ex:
        return {}, "bugs.py: %s" % type(ex).__name__
    links = {}
    for r in rows:
        for issue_id in dict.fromkeys(RX_BUG_REF.findall(r["txt"])):
            links.setdefault(issue_id, []).append("%s (%s)" % (r["id"], r["status"]))
    return links, None


# ---------------------------------------------------------------- rendering


def csv_cell(value):
    if isinstance(value, str) and value[:1] in ("=", "+", "-", "@", "\t", "\r"):
        return "'" + value
    return value


def md_cell(value) -> str:
    text = re.sub(r"\r\n|[\r\n\x0b\x0c\x85\u2028\u2029]", " ", str(value))
    return text.replace("\\", "\\\\").replace("|", "\\|")


def report_rows(app_id: str, app: dict, links: dict):
    for r in app["issues"] + app["gone"]:
        gone = r["trend"] == "gone"
        yield {"appId": app_id, "cr": r["cr"], "issueId": r["issueId"], "tier": "" if gone else r["tier"], "type": r["errorType"], "score": "" if gone else r["score"],
               "title": r["title"], "subtitle": r["subtitle"], "users": r["users"], "events": r["events"],
               "latest": "" if gone else ("yes" if r["inLatest"] else "no"), "signals": "" if gone else " ".join(r["signals"]),
               "trend": r["trend"], "bug": ", ".join(links.get(r["issueId"], [])), "console": r.get("uri", "")}


CSV_COLUMNS = ("appId", "cr", "issueId", "tier", "type", "score", "title", "subtitle", "users", "events", "latest", "signals", "trend", "bug", "console")


def render_csv(data: dict, links: dict) -> str:
    out = io.StringIO(newline="")
    writer = csv.writer(out, lineterminator="\n")
    writer.writerow(CSV_COLUMNS)
    for app_id, app in sorted(data["apps"].items()):
        for r in report_rows(app_id, app, links):
            writer.writerow([csv_cell(r[c]) for c in CSV_COLUMNS])
    return out.getvalue()


def render_md(data: dict, links: dict, bug_error) -> str:
    lines = ["# Crashlytics triage", ""]
    if bug_error:
        lines += ["Bug links unavailable: %s" % md_cell(bug_error), ""]
    for app_id, app in sorted(data["apps"].items()):
        lines += ["## %s" % app_id, "",
                  "- Pulled: %s, last %d days" % (app["pulledAt"], app["days"]),
                  "- Latest version: %s" % md_cell(app["latest"] or "unknown"),
                  "- Trend baseline: %s" % (app["baseline"] or "none (no earlier pull with --days %d)" % app["days"])]
        for t in app["capped"]:
            lines.append("- %s hit the %d-row cap: issues with fewer events are missing, and none of this type is marked gone." % (t, PAGE_SIZE))
        for label in app["cappedSignals"]:
            lines.append("- The %s list hit the %d-row cap: that signal may be missing on some rows." % (label, PAGE_SIZE))
        lines.append("")
        if not app["issues"]:
            lines += ["No Crashlytics issues in the last %d days for this app." % app["days"], ""]
        rows = list(report_rows(app_id, app, links))
        if rows:
            lines += ["| CR | Tier | Type | Score | Title | Users | Events | Latest | Signals | Trend | Bug | Console |",
                      "|---|---|---|---:|---|---:|---:|---|---|---|---|---|"]
            for r in rows:
                title = " - ".join(x for x in (r["title"], r["subtitle"]) if x)
                link = "[open](%s)" % quote(r["console"], safe=":/?&=%#.-_~+") if r["console"] else ""
                cells = [r["cr"], r["tier"] or "-", r["type"], r["score"], title, r["users"], r["events"], r["latest"], r["signals"], r["trend"], r["bug"]]
                lines.append("| %s | %s |" % (" | ".join(md_cell(c) for c in cells), link))
            lines.append("")
    return "\n".join(lines)


def render(game: Path, data: dict) -> dict:
    """Writes report.md and report.csv from the dataset and the bugs as they are now. Returns the bug links."""
    links, error = bug_links(game)
    folder = ensure_dir(game)
    atomic_write(folder / "report.md", render_md(data, links, error))
    atomic_write(folder / "report.csv", render_csv(data, links))
    return links


def cmd_report(game: Path, args, fetch, now) -> int:
    if not (out_dir(game) / DATASET).exists():
        raise Failure("no dataset in %s: run pull first" % out_dir(game))
    render(game, load_dataset(game))
    print("report: %s" % (out_dir(game) / "report.md"))
    print("csv: %s" % (out_dir(game) / "report.csv"))
    return 0


# ---------------------------------------------------------------- samples


def find_issue(data: dict, cr: str):
    for app_id, known in data["aliases"].items():
        for issue_id, alias in known.items():
            if alias == cr:
                app = data["apps"].get(app_id, {})
                row = next((r for r in app.get("issues", []) if r["issueId"] == issue_id), {})
                return app_id, issue_id, row.get("sampleEvent", "")
    raise Failure("%s is not in the dataset: run pull, then use a CR id from report.md" % cr)


def events_of(answers) -> list:
    if not isinstance(answers, list) or len(answers) != 1 or not isinstance(answers[0], list):
        raise Failure("unexpected events shape from Crashlytics: nothing was written")
    return answers[0]


def cmd_samples(game: Path, args, fetch, now: dt.datetime) -> int:
    app_id, issue_id, sample = find_issue(load_dataset(game), args.cr)
    call = {"tool": "crashlytics_list_events", "arguments": {"appId": app_id, "pageSize": args.count, "filter": {**interval_of(now, MAX_DAYS), "issueId": issue_id}}}
    raw = events_of(fetch([call]))
    if not raw and sample:
        raw = events_of(fetch([{"tool": "crashlytics_batch_get_events", "arguments": {"appId": app_id, "names": [sample]}}]))
    events = [e for e in map(sanitize_event, raw[:args.count]) if e]
    if not events:
        raise Failure("%s: Crashlytics returned %s: nothing was written" % (args.cr, "no readable events" if raw else "no events"))
    folder = ensure_dir(game) / "samples"
    folder.mkdir(exist_ok=True)
    path = folder / (args.cr + ".json")
    atomic_write(path, dump_json({"cr": args.cr, "appId": app_id, "issueId": issue_id, "fetchedAt": stamp(now), "events": events}))
    print("%s: %d event(s) -> %s" % (args.cr, len(events), path))
    return 0


# ---------------------------------------------------------------- main


def bounded(low: int, high: int):
    def parse(text: str) -> int:
        value = int(text)
        if not low <= value <= high:
            raise argparse.ArgumentTypeError("must be from %d to %d" % (low, high))
        return value

    parse.__name__ = "integer"
    return parse


def matching(pattern, what: str):
    def parse(text: str) -> str:
        if not pattern.fullmatch(text):
            raise argparse.ArgumentTypeError("not %s" % what)
        return text

    parse.__name__ = what
    return parse


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="crash_triage.py", description="Pull and prioritise Crashlytics issues. Read-only on Crashlytics.")
    p.add_argument("--game", required=True, help="the game project's root")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("pull", help="pull top issues, update the dataset and the report")
    s.add_argument("--app", type=matching(RX_APP_ID, "a Firebase app id"), help="Firebase app id (default: the only one under Assets/)")
    s.add_argument("--days", type=bounded(1, MAX_DAYS), default=DEFAULT_DAYS)
    sub.add_parser("report", help="re-render the report from the dataset and the current bug statuses; no network")
    s = sub.add_parser("samples", help="fetch sample events for one issue, stripped to the allowlist")
    s.add_argument("cr", type=matching(RX_CR, "a CR id like CR-003"))
    s.add_argument("--count", type=bounded(1, MAX_SAMPLES), default=DEFAULT_SAMPLES)
    return p


COMMANDS = {"pull": cmd_pull, "report": cmd_report, "samples": cmd_samples}


def main(argv=None, fetch=None, now=None) -> int:
    for stream in (sys.stdout, sys.stderr):
        with contextlib.suppress(OSError):
            if hasattr(stream, "reconfigure"):
                stream.reconfigure(encoding="utf-8", errors="replace")
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as ex:
        return int(ex.code or 0)
    game = Path(args.game).resolve()
    if not game.is_dir():
        print("crash-triage: --game is not a directory: %s" % game, file=sys.stderr)
        return 2
    try:
        return COMMANDS[args.cmd](game, args, fetch or run_pull_mjs, now or dt.datetime.now(dt.timezone.utc))
    except Ambiguous as ex:
        print("crash-triage: %s" % ex, file=sys.stderr)
        return 3
    except FetchError as ex:
        message = redact(str(ex))
        print("crash-triage: %s" % message, file=sys.stderr)
        if RX_AUTH.search(message):
            print("crash-triage: if this is an expired or missing login, run `firebase login --reauth`", file=sys.stderr)
        return 1
    except (Failure, OSError) as ex:
        print("crash-triage: %s" % ex, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
