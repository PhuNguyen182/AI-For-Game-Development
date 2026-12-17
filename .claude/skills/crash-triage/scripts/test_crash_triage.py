"""Tests for crash_triage.py: synthetic data only, no network. Run: python3 -I .claude/skills/crash-triage/scripts/test_crash_triage.py"""
import contextlib
import csv
import datetime as dt
import io
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from fractions import Fraction
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.dont_write_bytecode = True
import crash_triage as ct  # noqa: E402

APP = "1:123456789012:android:0123456789abcdef"
APP2 = "1:123456789012:ios:fedcba9876543210"
T0 = dt.datetime(2026, 6, 1, 8, 0, 0, tzinfo=dt.timezone.utc)
ID_A = "a" * 32
ID_B = "b" * 32
ID_C = "c" * 32
ID_D = "d" * 32
TYPES = ("FATAL", "ANR", "NON_FATAL")


def row(issue_id, users, events=None, error_type="FATAL", last="1.0.8", title=None, subtitle="sub"):
    return {
        "metrics": [{"eventsCount": str(users * 2 if events is None else events), "impactedUsersCount": str(users)}],
        "issue": {"id": issue_id, "title": title or "Title " + issue_id[:4], "subtitle": subtitle, "errorType": error_type,
                  "sampleEvent": "projects/1/apps/x/events/" + issue_id, "firstSeenVersion": "1.0.1", "lastSeenVersion": last,
                  "uri": "https://console.firebase.google.com/project/p/crashlytics/app/a/issues/" + issue_id, "state": "OPEN"},
    }


def report(rows):
    return {"groups": rows} if rows else {"usage": "This report response contains no results."}


class FakeFetch:
    """Answers the calls of one pull the way pull.mjs would, from a table of synthetic rows."""

    def __init__(self, rows=(), versions=("1.0.8 (9)", "1.0.7 (8)"), regressed=(), fresh=(), fail_at=None):
        self.rows, self.versions, self.regressed, self.fresh, self.fail_at = list(rows), versions, set(regressed), set(fresh), fail_at
        self.calls = []

    def __call__(self, calls):
        out = []
        for call in calls:
            if self.fail_at is not None and len(self.calls) == self.fail_at:
                raise ct.FetchError("Error: backend unavailable")
            self.calls.append(call)
            assert call["tool"] == "crashlytics_get_report"
            args = call["arguments"]
            if args["report"] == "topVersions":
                out.append(report([{"version": {"displayName": v}, "metrics": []} for v in self.versions]))
                continue
            flt = args["filter"]
            rows = [r for r in self.rows if r["issue"]["errorType"] in flt["issueErrorTypes"]]
            signals = flt.get("issueSignals")
            if signals == ["SIGNAL_REGRESSED"]:
                rows = [r for r in rows if r["issue"].get("id") in self.regressed]
            elif signals == ["SIGNAL_FRESH"]:
                rows = [r for r in rows if r["issue"].get("id") in self.fresh]
            out.append(report(rows[:args["pageSize"]]))
        return out


class Base(unittest.TestCase):
    def setUp(self):
        self.game = Path(tempfile.mkdtemp(prefix="crash-triage-test-"))
        self.addCleanup(shutil.rmtree, self.game, ignore_errors=True)
        self.out = self.game / ".workflow" / "crashlytics"

    def run_cli(self, *args, fetch=None, now=T0):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = ct.main(["--game", str(self.game), *args], fetch=fetch, now=now)
        return code, out.getvalue(), err.getvalue()

    def pull(self, rows, now=T0, days=28, app=APP, **kw):
        code, out, err = self.run_cli("pull", "--app", app, "--days", str(days), fetch=FakeFetch(rows, **kw), now=now)
        self.assertEqual(code, 0, err)
        return json.loads((self.out / "issues.json").read_text(encoding="utf-8"))

    def app_rows(self, data, app=APP):
        return {r["issueId"]: r for r in data["apps"][app]["issues"]}

    def files(self):
        if not self.out.exists():
            return {}
        return {p.relative_to(self.out).as_posix(): p.read_bytes() for p in self.out.rglob("*") if p.is_file()}


class ScoreTests(unittest.TestCase):
    def test_type_weights(self):
        self.assertEqual(ct.score(100, "FATAL", False, ()), 300)
        self.assertEqual(ct.score(100, "ANR", False, ()), 200)
        self.assertEqual(ct.score(100, "NON_FATAL", False, ()), 50)

    def test_latest_multiplier(self):
        self.assertEqual(ct.score(100, "FATAL", True, ()), 450)

    def test_regressed_multiplier(self):
        self.assertEqual(ct.score(100, "FATAL", False, ("REGRESSED",)), 450)

    def test_fresh_multiplier(self):
        self.assertEqual(ct.score(100, "FATAL", False, ("FRESH",)), 390)

    def test_all_multipliers(self):
        self.assertEqual(ct.score(100, "FATAL", True, ("REGRESSED", "FRESH")), Fraction(3 * 100 * 9 * 13, 40))

    def test_exact_arithmetic(self):
        self.assertIsInstance(ct.score(7, "NON_FATAL", True, ("FRESH",)), Fraction)


class TierTests(unittest.TestCase):
    def tier(self, score, error_type="FATAL", in_latest=True, signals=(), top=1000):
        return ct.tier(Fraction(score), Fraction(top), error_type, in_latest, signals)

    def test_p0_at_exactly_25_percent(self):
        self.assertEqual(self.tier(250), "P0")

    def test_p1_just_under_25_percent(self):
        self.assertEqual(self.tier(Fraction(24999, 100)), "P1")

    def test_p0_needs_latest(self):
        self.assertEqual(self.tier(1000, in_latest=False), "P1")

    def test_p0_needs_fatal_or_anr(self):
        self.assertEqual(self.tier(1000, error_type="NON_FATAL"), "P1")
        self.assertEqual(self.tier(1000, error_type="ANR"), "P0")

    def test_p1_at_exactly_10_percent(self):
        self.assertEqual(self.tier(100), "P1")

    def test_p2_just_under_10_percent(self):
        self.assertEqual(self.tier(Fraction(9999, 100)), "P2")

    def test_p2_at_exactly_2_percent(self):
        self.assertEqual(self.tier(20), "P2")

    def test_p3_just_under_2_percent(self):
        self.assertEqual(self.tier(Fraction(1999, 100)), "P3")

    def test_regressed_fatal_is_p1_however_small(self):
        self.assertEqual(self.tier(1, signals=("REGRESSED",), in_latest=False), "P1")

    def test_regressed_anr_is_p1(self):
        self.assertEqual(self.tier(1, error_type="ANR", signals=("REGRESSED",)), "P1")

    def test_regressed_non_fatal_is_not_lifted(self):
        self.assertEqual(self.tier(1, error_type="NON_FATAL", signals=("REGRESSED",)), "P3")

    def test_fresh_alone_is_not_lifted(self):
        self.assertEqual(self.tier(1, signals=("FRESH",)), "P3")

    def test_zero_top_score(self):
        self.assertEqual(self.tier(0, top=0), "P3")
        self.assertEqual(self.tier(0, top=0, signals=("REGRESSED",)), "P1")


class VersionTests(unittest.TestCase):
    def test_build_is_not_event_order(self):
        self.assertEqual(ct.latest_version(["1.0.7 (8)", "1.0.8 (9)", "1.0.1 (2)"]), "1.0.8 (9)")

    def test_numeric_not_lexical(self):
        self.assertEqual(ct.latest_version(["1.0.9 (10)", "1.0.10 (11)"]), "1.0.10 (11)")

    def test_same_version_higher_build(self):
        self.assertEqual(ct.latest_version(["2.1.0 (99)", "2.1.0 (100)", "2.1.0 (7)"]), "2.1.0 (100)")

    def test_ios_build_resets_per_version(self):
        self.assertEqual(ct.latest_version(["1.2 (40)", "1.3 (1)"]), "1.3 (1)")

    def test_trailing_zero_components(self):
        self.assertEqual(ct.latest_version(["1.2 (4)", "1.2.0 (5)"]), "1.2.0 (5)")

    def test_no_versions(self):
        self.assertIsNone(ct.latest_version([]))

    def test_display_version(self):
        self.assertEqual(ct.display_version("1.0.8 (9)"), "1.0.8")
        self.assertEqual(ct.display_version("1.0.8"), "1.0.8")


class PullTests(Base):
    def test_calls_cover_types_and_signals(self):
        fake = FakeFetch([row(ID_A, 10)])
        code, _, err = self.run_cli("pull", "--app", APP, fetch=fake)
        self.assertEqual(code, 0, err)
        seen = set()
        for call in fake.calls:
            a = call["arguments"]
            self.assertEqual(a["appId"], APP)
            if a["report"] == "topVersions":
                seen.add("versions")
            else:
                self.assertEqual(a["report"], "topIssues")
                self.assertEqual(a["pageSize"], 100)
                seen.add((tuple(a["filter"]["issueErrorTypes"]), tuple(a["filter"].get("issueSignals", ()))))
        want = {"versions"}
        for t in TYPES:
            want |= {((t,), ()), ((t,), ("SIGNAL_REGRESSED",)), ((t,), ("SIGNAL_FRESH",))}
        self.assertEqual(seen, want)

    def test_interval_default_28_days(self):
        fake = FakeFetch()
        self.run_cli("pull", "--app", APP, fetch=fake)
        flt = fake.calls[0]["arguments"]["filter"]
        self.assertEqual(flt["intervalStartTime"], "2026-05-04T08:00:00Z")
        self.assertEqual(flt["intervalEndTime"], "2026-06-01T08:00:00Z")

    def test_interval_90_days_keeps_a_margin(self):
        fake = FakeFetch()
        self.run_cli("pull", "--app", APP, "--days", "90", fetch=fake)
        start = dt.datetime.strptime(fake.calls[0]["arguments"]["filter"]["intervalStartTime"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
        self.assertGreater(start, T0 - dt.timedelta(days=90))
        self.assertLess(start, T0 - dt.timedelta(days=89))

    def test_days_out_of_range(self):
        for bad in ("0", "91", "-3", "x"):
            code, _, _ = self.run_cli("pull", "--app", APP, "--days", bad, fetch=FakeFetch())
            self.assertEqual(code, 2, bad)
        self.assertFalse(self.out.exists())

    def test_bad_app_id_is_refused_before_any_call(self):
        fake = FakeFetch()
        code, _, _ = self.run_cli("pull", "--app", "not an app; rm -rf", fetch=fake)
        self.assertEqual(code, 2)
        self.assertEqual(fake.calls, [])

    def test_fields(self):
        data = self.pull([row(ID_A, 474, events=559, title="NullRef", subtitle="Foo.Bar")], regressed=[ID_A], fresh=[ID_A])
        r = self.app_rows(data)[ID_A]
        self.assertEqual((r["cr"], r["users"], r["events"], r["errorType"], r["title"], r["subtitle"]), ("CR-001", 474, 559, "FATAL", "NullRef", "Foo.Bar"))
        self.assertTrue(r["inLatest"])
        self.assertEqual(r["signals"], ["REGRESSED", "FRESH"])
        self.assertEqual(r["tier"], "P0")
        self.assertEqual(data["apps"][APP]["latest"], "1.0.8 (9)")

    def test_no_fix_state_in_dataset(self):
        data = self.pull([row(ID_A, 5)])
        self.assertNotIn("state", self.app_rows(data)[ID_A])
        self.assertNotIn("OPEN", (self.out / "issues.json").read_text(encoding="utf-8"))

    def test_in_latest_compares_display_version(self):
        data = self.pull([row(ID_A, 5, last="1.0.8"), row(ID_B, 5, last="1.0.7")])
        rows = self.app_rows(data)
        self.assertTrue(rows[ID_A]["inLatest"])
        self.assertFalse(rows[ID_B]["inLatest"])

    def test_ranked_by_tier_then_score(self):
        data = self.pull([row(ID_A, 3, last="1.0.1"), row(ID_B, 1000), row(ID_C, 1, last="1.0.1"), row(ID_D, 100, error_type="ANR", last="1.0.1")], regressed=[ID_C])
        self.assertEqual([r["issueId"] for r in data["apps"][APP]["issues"]], [ID_B, ID_C, ID_D, ID_A])
        self.assertEqual([r["tier"] for r in data["apps"][APP]["issues"]], ["P0", "P1", "P2", "P3"])

    def test_tiers_are_measured_against_the_top_fatal_or_anr(self):
        data = self.pull([row(ID_A, 17844, error_type="NON_FATAL"), row(ID_B, 474)])
        self.assertEqual(self.app_rows(data)[ID_B]["tier"], "P0")

    def test_fatal_and_anr_rank_above_non_fatal_in_the_same_tier(self):
        data = self.pull([row(ID_A, 17844, error_type="NON_FATAL"), row(ID_B, 474), row(ID_C, 100, last="1.0.1")])
        issues = data["apps"][APP]["issues"]
        self.assertEqual([(r["issueId"], r["tier"]) for r in issues], [(ID_B, "P0"), (ID_C, "P1"), (ID_A, "P1")])

    def test_without_fatal_or_anr_the_top_issue_is_the_reference(self):
        data = self.pull([row(ID_A, 1000, error_type="NON_FATAL"), row(ID_B, 1, error_type="NON_FATAL")])
        rows = self.app_rows(data)
        self.assertEqual((rows[ID_A]["tier"], rows[ID_B]["tier"]), ("P1", "P3"))

    def test_title_email_is_redacted(self):
        self.pull([row(ID_A, 5, subtitle="login failed for someone@example.com")])
        for name in ("issues.json", "report.md", "report.csv"):
            self.assertNotIn("someone@example.com", (self.out / name).read_text(encoding="utf-8"), name)

    def test_foreign_console_link_is_dropped(self):
        bad = row(ID_A, 5)
        bad["issue"]["uri"] = "https://evil.example/steal"
        data = self.pull([bad])
        self.assertEqual(self.app_rows(data)[ID_A]["uri"], "")

    def test_cap_is_stated(self):
        rows = [row("%032x" % i, 500 - i) for i in range(ct.PAGE_SIZE)]
        data = self.pull(rows)
        self.assertEqual(data["apps"][APP]["capped"], ["FATAL"])
        self.assertIn("100-row cap", (self.out / "report.md").read_text(encoding="utf-8"))

    def test_no_data_report_says_so(self):
        data = self.pull([], versions=())
        self.assertEqual(data["apps"][APP]["issues"], [])
        text = (self.out / "report.md").read_text(encoding="utf-8")
        self.assertIn(APP, text)
        self.assertIn("No Crashlytics issues in the last 28 days", text)


class GitignoreTests(Base):
    def test_self_gitignore(self):
        self.pull([row(ID_A, 5)])
        self.assertEqual((self.out / ".gitignore").read_text(encoding="utf-8"), "*\n")

    def test_gitignore_is_the_first_file_written(self):
        order = []
        real = ct.atomic_write

        def spy(path, text):
            order.append(Path(path).relative_to(self.out).as_posix())
            real(path, text)

        with mock.patch.object(ct, "atomic_write", spy):
            self.pull([row(ID_A, 5)])
        self.assertEqual(order[0], ".gitignore")
        self.assertIn("issues.json", order)

    def test_wrong_gitignore_is_repaired(self):
        self.out.mkdir(parents=True)
        (self.out / ".gitignore").write_text("*.tmp\n", encoding="utf-8")
        self.pull([row(ID_A, 5)])
        self.assertIn("*", (self.out / ".gitignore").read_text(encoding="utf-8").splitlines())

    @unittest.skipUnless(shutil.which("git"), "git not available")
    def test_git_status_shows_nothing(self):
        subprocess.run(["git", "init", "-q", str(self.game)], check=True)
        self.pull([row(ID_A, 5)])
        out = subprocess.run(["git", "-C", str(self.game), "status", "--porcelain", "--untracked-files=all"], check=True, capture_output=True, text=True)
        self.assertEqual(out.stdout, "")


class AliasTests(Base):
    def test_stable_across_runs_and_reordering(self):
        first = self.app_rows(self.pull([row(ID_A, 100), row(ID_B, 50)]))
        second = self.app_rows(self.pull([row(ID_B, 900), row(ID_A, 10)], now=T0 + dt.timedelta(days=1)))
        self.assertEqual({k: v["cr"] for k, v in first.items()}, {k: v["cr"] for k, v in second.items()})

    def test_alias_is_never_reused(self):
        self.pull([row(ID_A, 100), row(ID_B, 50)])
        self.pull([row(ID_A, 100)], now=T0 + dt.timedelta(days=1))
        data = self.pull([row(ID_A, 100), row(ID_C, 5)], now=T0 + dt.timedelta(days=2))
        self.assertEqual(self.app_rows(data)[ID_C]["cr"], "CR-003")

    def test_returning_issue_gets_its_old_alias(self):
        before = self.app_rows(self.pull([row(ID_A, 100), row(ID_B, 50)]))[ID_B]["cr"]
        self.pull([row(ID_A, 100)], now=T0 + dt.timedelta(days=1))
        data = self.pull([row(ID_B, 7)], now=T0 + dt.timedelta(days=2))
        self.assertEqual(self.app_rows(data)[ID_B]["cr"], before)

    def test_alias_is_per_app_and_issue(self):
        self.pull([row(ID_A, 100)])
        data = self.pull([row(ID_A, 100)], app=APP2)
        self.assertEqual(self.app_rows(data, APP)[ID_A]["cr"], "CR-001")
        self.assertEqual(self.app_rows(data, APP2)[ID_A]["cr"], "CR-002")

    def test_corrupt_dataset_is_not_overwritten(self):
        self.pull([row(ID_A, 100)])
        (self.out / "issues.json").write_text("{ torn", encoding="utf-8")
        code, _, err = self.run_cli("pull", "--app", APP, fetch=FakeFetch([row(ID_B, 1)]))
        self.assertEqual(code, 1)
        self.assertIn("issues.json", err)
        self.assertEqual((self.out / "issues.json").read_text(encoding="utf-8"), "{ torn")

    def test_missing_dataset_with_history_is_refused(self):
        self.pull([row(ID_A, 100)])
        (self.out / "issues.json").unlink()
        code, _, err = self.run_cli("pull", "--app", APP, fetch=FakeFetch([row(ID_B, 1)]))
        self.assertEqual(code, 1)
        self.assertIn("history", err)


class TrendTests(Base):
    def next_pull(self, rows, days_later=1, **kw):
        return self.pull(rows, now=T0 + dt.timedelta(days=days_later), **kw)

    def test_first_run_has_no_trend(self):
        data = self.pull([row(ID_A, 100)])
        self.assertEqual(self.app_rows(data)[ID_A]["trend"], "n/a")

    def test_new(self):
        self.pull([row(ID_A, 100)])
        data = self.next_pull([row(ID_A, 100), row(ID_B, 5)])
        self.assertEqual(self.app_rows(data)[ID_B]["trend"], "new")

    def test_rising_falling_flat(self):
        self.pull([row(ID_A, 100), row(ID_B, 100), row(ID_C, 100)])
        rows = self.app_rows(self.next_pull([row(ID_A, 121), row(ID_B, 79), row(ID_C, 120)]))
        self.assertEqual(rows[ID_A]["trend"], "rising")
        self.assertEqual(rows[ID_B]["trend"], "falling")
        self.assertEqual(rows[ID_C]["trend"], "flat")

    def test_band_edge_low_is_flat(self):
        self.pull([row(ID_A, 100)])
        self.assertEqual(self.app_rows(self.next_pull([row(ID_A, 80)]))[ID_A]["trend"], "flat")

    def test_gone(self):
        self.pull([row(ID_A, 100), row(ID_B, 50)])
        data = self.next_pull([row(ID_A, 100)])
        self.assertEqual([(g["issueId"], g["cr"], g["trend"]) for g in data["apps"][APP]["gone"]], [(ID_B, "CR-002", "gone")])
        self.assertIn("gone", (self.out / "report.md").read_text(encoding="utf-8"))

    def test_all_gone(self):
        self.pull([row(ID_A, 100)])
        data = self.next_pull([], versions=())
        self.assertEqual([g["issueId"] for g in data["apps"][APP]["gone"]], [ID_A])

    def test_capped_type_marks_nothing_gone(self):
        self.pull([row(ID_A, 1), row(ID_B, 50, error_type="ANR")])
        full = [row("%032x" % i, 500 - i) for i in range(ct.PAGE_SIZE)]
        data = self.next_pull(full)
        self.assertEqual([g["issueId"] for g in data["apps"][APP]["gone"]], [ID_B])

    def test_absent_from_a_capped_baseline_is_not_new(self):
        full = [row("%032x" % i, 500 - i) for i in range(ct.PAGE_SIZE)]
        self.pull(full)
        data = self.next_pull([row(ID_A, 9)])
        self.assertEqual(self.app_rows(data)[ID_A]["trend"], "n/a")

    def test_other_days_is_not_a_baseline(self):
        self.pull([row(ID_A, 100)], days=7)
        data = self.next_pull([row(ID_A, 500)], days=28)
        self.assertEqual(self.app_rows(data)[ID_A]["trend"], "n/a")

    def test_other_app_is_not_a_baseline(self):
        self.pull([row(ID_A, 100)], app=APP2)
        data = self.next_pull([row(ID_A, 500)])
        self.assertEqual(self.app_rows(data)[ID_A]["trend"], "n/a")

    def test_baseline_is_the_newest_comparable_run(self):
        self.pull([row(ID_A, 100)])
        self.next_pull([row(ID_A, 500)], days_later=1)
        self.next_pull([row(ID_A, 3)], days_later=2, days=7)
        data = self.next_pull([row(ID_A, 500)], days_later=3)
        self.assertEqual(self.app_rows(data)[ID_A]["trend"], "flat")

    def test_two_pulls_in_the_same_second_keep_both_snapshots(self):
        self.pull([row(ID_A, 100)])
        self.pull([row(ID_A, 100)])
        self.assertEqual(len(list((self.out / "history").glob("*.json"))), 2)


class FailedPullTests(Base):
    def assert_untouched(self, fetch, days_later=1):
        before = self.files()
        code, _, err = self.run_cli("pull", "--app", APP, fetch=fetch, now=T0 + dt.timedelta(days=days_later))
        self.assertEqual(code, 1)
        self.assertEqual(self.files(), before)
        return err

    def test_failure_on_the_first_call(self):
        self.pull([row(ID_A, 100)])
        self.assert_untouched(FakeFetch([row(ID_B, 1)], fail_at=0))

    def test_partial_failure_on_the_last_call(self):
        self.pull([row(ID_A, 100), row(ID_B, 100)])
        self.assert_untouched(FakeFetch([row(ID_A, 1)], fail_at=9))

    def test_first_ever_pull_failing_creates_nothing(self):
        self.assert_untouched(FakeFetch(fail_at=3))
        self.assertFalse((self.game / ".workflow").exists())

    def test_short_answer(self):
        self.pull([row(ID_A, 100)])
        self.assert_untouched(lambda calls: [report([])] * (len(calls) - 1))

    def test_answer_without_groups_or_no_results_marker(self):
        self.pull([row(ID_A, 100)])
        self.assert_untouched(lambda calls: [{}] * len(calls))

    def test_groups_that_are_text(self):
        self.pull([row(ID_A, 100)])
        self.assert_untouched(lambda calls: [{"groups": "garbage"}] * len(calls))

    def test_unreadable_count(self):
        self.pull([row(ID_A, 100)])
        bad = row(ID_A, 5)
        bad["metrics"][0]["impactedUsersCount"] = "many"
        self.assert_untouched(FakeFetch([bad]))

    def test_issue_without_id(self):
        self.pull([row(ID_A, 100)])
        bad = row(ID_A, 5)
        del bad["issue"]["id"]
        self.assert_untouched(FakeFetch([bad]))

    def test_auth_failure_names_the_login_command(self):
        def fetch(calls):
            raise ct.FetchError("Error: Failed to authenticate, have you run firebase login?")
        err = self.assert_untouched(fetch)
        self.assertIn("firebase login --reauth", err)


class BugLinkTests(Base):
    BUGS = HERE.parents[1] / "bugs" / "scripts" / "bugs.py"

    def bugs(self, *args, stdin=None):
        res = subprocess.run([sys.executable, "-I", str(self.BUGS), "--root", str(self.game), *args],
                             input=json.dumps(stdin).encode() if stdin is not None else b"", capture_output=True)
        self.assertEqual(res.returncode, 0, res.stderr.decode("utf-8", "replace"))
        return res.stdout.decode("utf-8").strip()

    def file_bug(self, evidence):
        return self.bugs("add", stdin=dict(title="Crash on shop open", description="Shop crashes on open.", priority="High",
                                           repro="not yet", expected="No crash (spec)", actual="Crash", evidence=evidence))

    def test_join_on_evidence(self):
        bug = self.file_bug("crashlytics:" + ID_A)
        self.pull([row(ID_A, 5), row(ID_B, 4)])
        rows = {r["cr"]: r for r in csv.DictReader(io.StringIO((self.out / "report.csv").read_text(encoding="utf-8")))}
        self.assertEqual(rows["CR-001"]["bug"], bug + " (Request)")
        self.assertEqual(rows["CR-002"]["bug"], "")
        self.assertIn(bug + " (Request)", (self.out / "report.md").read_text(encoding="utf-8"))

    def test_join_on_a_note(self):
        bug = self.file_bug(".workflow/evidence/shop.md")
        self.bugs("update", bug, stdin={"note": "same trace as crashlytics:%s." % ID_B})
        self.assertEqual(ct.bug_links(self.game)[0], {ID_B: ["%s (Request)" % bug]})

    def test_status_is_read_at_render_time(self):
        bug = self.file_bug("crashlytics:" + ID_A)
        self.pull([row(ID_A, 5)])
        self.bugs("set-status", bug, "Processing", "--note", "owner dispatched")
        code, _, err = self.run_cli("report")
        self.assertEqual(code, 0, err)
        self.assertIn(bug + " (Processing)", (self.out / "report.md").read_text(encoding="utf-8"))
        self.assertNotIn("Processing", (self.out / "issues.json").read_text(encoding="utf-8"))

    def test_a_longer_id_does_not_match(self):
        self.file_bug("crashlytics:" + ID_A + "ff")
        self.assertNotIn(ID_A, ct.bug_links(self.game)[0])

    def test_no_bugs_jsonl(self):
        self.pull([row(ID_A, 5)])
        self.assertFalse((self.game / ".workflow" / "bugs.jsonl").exists())
        self.assertFalse((self.game / ".workflow" / "bugs.db").exists())
        self.assertEqual(sorted(p.name for p in (self.game / ".workflow").iterdir()), ["crashlytics"])

    def test_unreadable_journal_does_not_fail_the_pull(self):
        (self.game / ".workflow").mkdir()
        (self.game / ".workflow" / "bugs.jsonl").write_text("not json\nnot json either\n", encoding="utf-8")
        self.pull([row(ID_A, 5)])
        self.assertIn("Bug links unavailable", (self.out / "report.md").read_text(encoding="utf-8"))


class EscapingTests(Base):
    def test_csv_cells_are_neutralised(self):
        for lead in ("=", "+", "-", "@", "\t", "\r"):
            self.assertEqual(ct.csv_cell(lead + "cmd"), "'" + lead + "cmd", repr(lead))
        self.assertEqual(ct.csv_cell("plain = text"), "plain = text")
        self.assertEqual(ct.csv_cell(12), 12)

    def test_formula_title_in_the_written_csv(self):
        self.pull([row(ID_A, 5, title='=HYPERLINK("http://x","y")', subtitle="+1,2")])
        rows = list(csv.DictReader(io.StringIO((self.out / "report.csv").read_text(encoding="utf-8"), newline="")))
        self.assertEqual(rows[0]["title"], '\'=HYPERLINK("http://x","y")')
        self.assertEqual(rows[0]["subtitle"], "'+1,2")

    def test_md_cell(self):
        self.assertEqual(ct.md_cell("a|b"), r"a\|b")
        self.assertEqual(ct.md_cell("a\nb\r\nc\rd"), "a b c d")
        self.assertEqual(ct.md_cell("a\\|b"), r"a\\\|b")

    def test_hostile_title_stays_in_its_cell(self):
        self.pull([row(ID_A, 5, title="x | y\n## Injected", subtitle="z")])
        lines = (self.out / "report.md").read_text(encoding="utf-8").splitlines()
        self.assertFalse(any(line.startswith("## Injected") for line in lines))
        line = next(line for line in lines if "CR-001" in line)
        self.assertIn(r"x \| y ## Injected", line)

    def test_report_columns(self):
        self.pull([row(ID_A, 5)])
        header = next(csv.reader(io.StringIO((self.out / "report.csv").read_text(encoding="utf-8"))))
        for col in ("cr", "issueId", "tier", "type", "title", "subtitle", "users", "events", "latest", "signals", "trend", "bug", "console"):
            self.assertIn(col, header)


class DiscoveryTests(Base):
    def google_services(self, rel, *ids):
        p = self.game / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps({"client": [{"client_info": {"mobilesdk_app_id": i}} for i in ids]}), encoding="utf-8")

    def plist(self, rel, app_id):
        p = self.game / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(plistlib.dumps({"GOOGLE_APP_ID": app_id}))

    def test_android(self):
        self.google_services("Assets/google-services.json", APP)
        self.assertEqual(list(ct.discover_app_ids(self.game)), [APP])

    def test_ios(self):
        self.plist("Assets/Firebase/GoogleService-Info.plist", APP2)
        self.assertEqual(list(ct.discover_app_ids(self.game)), [APP2])

    def test_same_id_in_two_files_is_one(self):
        self.google_services("Assets/google-services.json", APP)
        self.google_services("Assets/Plugins/Android/google-services.json", APP)
        self.assertEqual(list(ct.discover_app_ids(self.game)), [APP])

    def test_skipped_folders(self):
        self.google_services("Assets/google-services.json", APP)
        for d in ("Library", "Temp", "Logs", "UserSettings"):
            self.plist("Assets/%s/GoogleService-Info.plist" % d, APP2)
            self.plist("%s/GoogleService-Info.plist" % d, APP2)
        self.assertEqual(list(ct.discover_app_ids(self.game)), [APP])

    def test_outside_assets_is_ignored(self):
        self.google_services("Backup/google-services.json", APP)
        self.assertEqual(ct.discover_app_ids(self.game), {})

    def test_unreadable_file_is_skipped(self):
        self.google_services("Assets/google-services.json", APP)
        (self.game / "Assets" / "GoogleService-Info.plist").write_text("nope", encoding="utf-8")
        self.assertEqual(list(ct.discover_app_ids(self.game)), [APP])

    def test_pull_uses_the_only_id(self):
        self.google_services("Assets/google-services.json", APP)
        fake = FakeFetch([row(ID_A, 5)])
        code, _, err = self.run_cli("pull", fetch=fake)
        self.assertEqual(code, 0, err)
        self.assertEqual(fake.calls[0]["arguments"]["appId"], APP)

    def test_several_ids_exit_with_the_list(self):
        self.google_services("Assets/google-services.json", APP)
        self.plist("Assets/GoogleService-Info.plist", APP2)
        fake = FakeFetch()
        code, _, err = self.run_cli("pull", fetch=fake)
        self.assertEqual(code, 3)
        self.assertIn(APP, err)
        self.assertIn(APP2, err)
        self.assertEqual(fake.calls, [])
        self.assertFalse(self.out.exists())

    def test_no_id(self):
        code, _, err = self.run_cli("pull", fetch=FakeFetch())
        self.assertEqual(code, 1)
        self.assertIn("--app", err)


SECRETS = ("install-uuid-123", "session-id-456", "player-789", "crumb-title", "log-line-secret", "custom-value",
           "future-value", "nested-future", "device-serial", "bundle.secret", "person@example.com", "second.person+tag@mail.example.co")


def raw_event():
    return {
        "name": "projects/1/apps/x/events/e1", "eventId": "e1", "bundleOrPackage": "bundle.secret", "receivedTime": "2026-06-01T00:00:00Z",
        "platform": "ANDROID", "eventTime": "2026-06-01T00:00:00Z", "crashlyticsSdkVersion": "19.0.0", "appOrientation": "PORTRAIT",
        "deviceOrientation": "PORTRAIT", "processState": "FOREGROUND",
        "issue": {"id": ID_A, "title": "Foo.Bar", "subtitle": "mail person@example.com failed", "errorType": "FATAL", "futureField": "nested-future"},
        "device": {"displayName": "Acme One", "marketingName": "One", "architecture": "arm64", "formFactor": "PHONE", "serial": "device-serial"},
        "operatingSystem": {"displayName": "Android (14)", "displayVersion": "14", "os": "Android", "futureField": "nested-future"},
        "version": {"displayName": "1.0.8 (9)", "displayVersion": "1.0.8", "buildVersion": "9", "futureField": "nested-future"},
        "memory": {"free": "1234", "used": "99", "futureField": "nested-future"},
        "storage": {"free": "5678", "futureField": "nested-future"},
        "blameFrame": {"symbol": "Foo.Bar", "file": "Foo.cs", "line": "42", "futureField": {"deep": "nested-future"}},
        "threads": "Thread: main (crashed)\nat Foo.Bar (Foo.cs:42)",
        "exceptions": "java.lang.IllegalStateException: no account for second.person+tag@mail.example.co\nat Foo.Bar (Foo.cs:42)",
        "errors": "Error: boom\nat Foo.Baz",
        "installationUuid": "install-uuid-123", "crashlyticsSessionId": "session-id-456", "user": {"id": "player-789"},
        "breadcrumbs": "[t] crumb-title", "logs": "[t] log-line-secret", "customKeys": {"k": "custom-value"},
        "issueVariant": {"id": "v1"}, "someFutureField": "future-value",
    }


class SanitizeTests(unittest.TestCase):
    def test_exact_top_level_keys(self):
        self.assertEqual(set(ct.sanitize_event(raw_event())),
                         {"platform", "eventTime", "issue", "device", "operatingSystem", "version", "memory", "storage", "processState",
                          "appOrientation", "blameFrame", "threads", "exceptions", "errors", "crashlyticsSdkVersion"})

    def test_issue_and_device_subkeys(self):
        clean = ct.sanitize_event(raw_event())
        self.assertEqual(set(clean["issue"]), {"id", "title", "subtitle", "errorType"})
        self.assertEqual(set(clean["device"]), {"displayName", "marketingName", "architecture", "formFactor"})

    def test_nested_unknown_fields_are_dropped(self):
        clean = ct.sanitize_event(raw_event())
        for key in ("operatingSystem", "version", "memory", "storage", "blameFrame"):
            self.assertNotIn("futureField", clean[key], key)
        self.assertEqual(clean["blameFrame"], {"symbol": "Foo.Bar", "file": "Foo.cs", "line": "42"})

    def test_nothing_private_survives(self):
        text = json.dumps(ct.sanitize_event(raw_event()))
        for s in SECRETS:
            self.assertNotIn(s, text, s)

    def test_email_is_redacted_in_place(self):
        clean = ct.sanitize_event(raw_event())
        self.assertIn("no account for [email]", clean["exceptions"])
        self.assertEqual(clean["issue"]["subtitle"], "mail [email] failed")

    def test_native_library_names_are_not_emails(self):
        text = "at android.hardware.graphics.mapper@4.0-impl.so"
        self.assertEqual(ct.redact(text), text)

    def test_text_field_holding_a_mapping_is_dropped(self):
        ev = raw_event()
        ev["threads"] = {"installationUuid": "install-uuid-123"}
        ev["exceptions"] = [{"user": "player-789"}]
        ev["platform"] = {"user": "player-789"}
        clean = ct.sanitize_event(ev)
        for key in ("threads", "exceptions", "platform"):
            self.assertNotIn(key, clean)

    def test_mapping_field_holding_text_is_dropped(self):
        ev = raw_event()
        ev["device"] = "device: unparsable person@example.com device-serial"
        ev["issue"] = ["player-789"]
        clean = ct.sanitize_event(ev)
        self.assertNotIn("device", clean)
        self.assertNotIn("issue", clean)

    def test_object_under_an_allowed_leaf_is_dropped(self):
        ev = raw_event()
        ev["device"]["displayName"] = {"user": "player-789"}
        self.assertNotIn("displayName", ct.sanitize_event(ev)["device"])

    def test_unparsable_whole_event(self):
        self.assertIsNone(ct.sanitize_event("installationUuid: install-uuid-123\n\tbroken"))
        self.assertIsNone(ct.sanitize_event(["install-uuid-123"]))
        self.assertIsNone(ct.sanitize_event(None))

    def test_event_with_nothing_allowed(self):
        self.assertIsNone(ct.sanitize_event({"installationUuid": "install-uuid-123"}))


class SamplesTests(Base):
    def setUp(self):
        super().setUp()
        self.pull([row(ID_A, 5)])
        self.calls = []

    def fetch(self, *answers):
        queue = list(answers)

        def run(calls):
            self.calls += calls
            return [queue.pop(0)]
        return run

    def test_writes_clean_events(self):
        code, out, err = self.run_cli("samples", "CR-001", fetch=self.fetch([raw_event(), raw_event()]))
        self.assertEqual(code, 0, err)
        saved = json.loads((self.out / "samples" / "CR-001.json").read_text(encoding="utf-8"))
        self.assertEqual((saved["cr"], saved["issueId"], saved["appId"], len(saved["events"])), ("CR-001", ID_A, APP, 2))
        self.assertIn("CR-001.json", out)
        for data in self.files().values():
            for s in SECRETS:
                self.assertNotIn(s.encode(), data, s)
        for s in SECRETS:
            self.assertNotIn(s, out + err, s)

    def test_call_shape(self):
        self.run_cli("samples", "CR-001", fetch=self.fetch([raw_event()]))
        call = self.calls[0]
        self.assertEqual(call["tool"], "crashlytics_list_events")
        self.assertEqual(call["arguments"]["appId"], APP)
        self.assertEqual(call["arguments"]["pageSize"], 5)
        self.assertEqual(call["arguments"]["filter"]["issueId"], ID_A)
        self.assertIn("intervalStartTime", call["arguments"]["filter"])

    def test_falls_back_to_the_sample_event(self):
        code, _, err = self.run_cli("samples", "CR-001", fetch=self.fetch([], [raw_event()]))
        self.assertEqual(code, 0, err)
        self.assertEqual(self.calls[1], {"tool": "crashlytics_batch_get_events", "arguments": {"appId": APP, "names": ["projects/1/apps/x/events/" + ID_A]}})

    def test_no_events_writes_nothing(self):
        code, _, _ = self.run_cli("samples", "CR-001", fetch=self.fetch([], []))
        self.assertEqual(code, 1)
        self.assertFalse((self.out / "samples").exists())

    def test_only_unparsable_events_writes_nothing(self):
        code, _, err = self.run_cli("samples", "CR-001", fetch=self.fetch(["installationUuid: install-uuid-123"]))
        self.assertEqual(code, 1)
        self.assertFalse((self.out / "samples").exists())
        self.assertNotIn("install-uuid-123", err)

    def test_answer_that_is_not_a_list(self):
        code, _, _ = self.run_cli("samples", "CR-001", fetch=self.fetch({"installationUuid": "install-uuid-123"}))
        self.assertEqual(code, 1)
        self.assertFalse((self.out / "samples").exists())

    def test_unknown_alias(self):
        code, _, err = self.run_cli("samples", "CR-999", fetch=self.fetch())
        self.assertEqual(code, 1)
        self.assertIn("CR-999", err)

    def test_malformed_alias_cannot_name_a_path(self):
        code, _, _ = self.run_cli("samples", "../../evil", fetch=self.fetch())
        self.assertEqual(code, 2)

    def test_gone_issue_can_still_be_sampled(self):
        self.pull([], versions=(), now=T0 + dt.timedelta(days=1))
        code, _, err = self.run_cli("samples", "CR-001", fetch=self.fetch([raw_event()]))
        self.assertEqual(code, 0, err)


class PullScriptContractTests(unittest.TestCase):
    """Static guards on pull.mjs: the pin, the allowlist and the disabled debug log are security properties."""

    def setUp(self):
        self.text = (HERE / "pull.mjs").read_text(encoding="utf-8")

    def test_pinned_version(self):
        self.assertIn('"15.32.1"', self.text)
        self.assertNotIn("@latest", self.text)

    def test_exact_read_only_allowlist(self):
        self.assertIn('["crashlytics_get_report", "crashlytics_batch_get_events", "crashlytics_list_events"]', self.text)
        for tool in ("crashlytics_update_issue", "crashlytics_create_note", "crashlytics_delete_note"):
            self.assertNotIn(tool, self.text)

    def test_firebase_debug_log_is_disabled(self):
        self.assertIn("useFileLogger", self.text)

    def test_nothing_is_written(self):
        for call in ("writeFile", "appendFile", "createWriteStream"):
            self.assertNotIn(call, self.text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
