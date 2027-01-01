#!/usr/bin/env python3
"""Hermetic tests for scripts/ci_triage.py. A fake `gh` on PATH serves fixtures."""

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "ci_triage.py"
WORKFLOW = ROOT / ".github" / "workflows" / "ci-triage.yml"
SHA = "a" * 40

FAKE_GH = """#!{python}
import json, os, sys
with open(os.environ["FAKE_GH_LOG"], "a") as handle:
    handle.write(json.dumps(sys.argv[1:]) + "\\n")
with open(os.environ["FAKE_GH_ROUTES"]) as handle:
    routes = json.load(handle)
path = sys.argv[-1]
if path not in routes:
    sys.exit("gh: Not Found (HTTP 404)")
reply = routes[path]
if isinstance(reply, dict) and "error" in reply:
    sys.exit(reply["error"])
sys.stdout.write(reply if isinstance(reply, str) else json.dumps(reply))
"""


def step(name, conclusion="success"):
    return {"name": name, "status": "completed", "conclusion": conclusion}


def make_job(job_id=7, **overrides):
    job = {
        "id": job_id, "name": "test", "status": "completed", "conclusion": "failure",
        "runner_id": 42, "runner_name": "ez-runner-c-1", "labels": ["self-hosted", "ezgha"],
        "steps": [step("Set up job"), step("Test", "failure")],
    }
    return {**job, **overrides}


def make_run(run_id=1, **overrides):
    run = {
        "id": run_id, "name": "CI", "event": "pull_request", "workflow_id": 5,
        "run_attempt": 1, "head_sha": SHA, "status": "completed", "conclusion": "failure",
        "html_url": f"https://github.com/o/r/actions/runs/{run_id}",
    }
    return {**run, **overrides}


class CiTriageTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        gh = self.dir / "gh"
        gh.write_text(FAKE_GH.format(python=sys.executable))
        gh.chmod(0o755)

    def cli(self, routes, *args):
        (self.dir / "routes.json").write_text(
            json.dumps({f"repos/o/r/{key}": value for key, value in routes.items()}))
        log = self.dir / "calls.log"
        log.write_text("")
        env = {
            **os.environ, "PATH": f"{self.dir}{os.pathsep}{os.environ['PATH']}",
            "FAKE_GH_LOG": str(log), "FAKE_GH_ROUTES": str(self.dir / "routes.json"),
        }
        result = subprocess.run([sys.executable, str(SCRIPT), "--repo", "o/r", *args],
                                capture_output=True, text=True, env=env, timeout=60)
        self.calls = [json.loads(line) for line in log.read_text().splitlines()]
        for call in self.calls:
            self.assertEqual(call[:3], ["api", "--method", "GET"])
            self.assertEqual(len(call), 4, "no flag that could turn a GET into a write")
        return result

    def report(self, routes, *args):
        result = self.cli(routes, *args, "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def routes(self, job, annotations=(), log="ok\n"):
        return {
            "actions/runs/1": make_run(),
            "actions/runs/1/jobs?filter=latest&per_page=100": {"total_count": 1, "jobs": [job]},
            f"check-runs/{job['id']}/annotations?per_page=100": list(annotations),
            f"actions/jobs/{job['id']}/logs": log,
        }

    def stage(self, **overrides):
        return self.report(self.routes(make_job(**overrides)), "--run", "1")["runs"][0]["jobs"][0]

    def test_stage_comes_from_structured_fields(self):
        cases = [
            ("workflow_step_failed", {}),
            ("runner_setup_failed", {"steps": [step("Set up job", "failure")]}),
            ("failed_without_a_failed_step", {"steps": [step("Set up job"), step("Test", None)]}),
            ("never_got_a_runner", {"runner_id": 0, "runner_name": "", "steps": []}),
            ("never_got_a_runner", {"runner_id": None, "steps": []}),
            ("steps_unavailable", {"steps": []}),
            ("timed_out", {"conclusion": "timed_out"}),
            ("cancelled", {"conclusion": "cancelled", "runner_id": 0, "steps": []}),
            ("running", {"status": "in_progress", "conclusion": None}),
            ("not_started", {"status": "queued", "conclusion": None, "runner_id": 0}),
        ]
        for expected, overrides in cases:
            with self.subTest(expected=expected, **overrides):
                self.assertEqual(self.stage(**overrides)["stage"], expected)

    def test_log_wording_never_changes_the_stage(self):
        log = "Device or resource busy\nThe runner has received a shutdown signal\n"
        job = self.report(self.routes(make_job(), log=log), "--run", "1")["runs"][0]["jobs"][0]
        self.assertEqual(job["stage"], "workflow_step_failed")
        self.assertEqual(job["failed_step"], "Test")

    def test_log_tail_ends_at_the_last_error_and_is_bounded(self):
        log = "\n".join([f"line {n}" for n in range(200)]
                        + ["##[error]" + "x" * 1000, "Post job cleanup."])
        job = self.report(self.routes(make_job(), log=log), "--run", "1")["runs"][0]["jobs"][0]
        self.assertEqual(len(job["log_tail"]), 60)
        self.assertTrue(job["log_tail"][-1].startswith("##[error]"))
        self.assertEqual(len(job["log_tail"][-1]), 400)

    def test_expired_run_keeps_its_annotation_and_reports_the_gaps(self):
        # Shape of the real Gitleaks run 40786560103, whose steps and log are gone.
        routes = self.routes(make_job(steps=[]), [
            {"annotation_level": "failure", "message": "Device or resource busy : '/_actions'"},
            {"annotation_level": "warning", "message": "Node.js 20 is deprecated"},
        ], {"error": "gh: Server Error (HTTP 410)"})
        report = self.report(routes, "--run", "1")
        self.assertEqual(report["coverage"], "partial")
        self.assertEqual(len(report["gaps"]), 2)
        self.assertIn("HTTP 410", report["gaps"][1])
        self.assertEqual(report["runs"][0]["jobs"][0]["annotations"],
                         ["Device or resource busy : '/_actions'"])

    def test_pr_without_runs_is_never_a_pass(self):
        routes = {
            "pulls/9": {"head": {"sha": SHA}},
            f"actions/runs?head_sha={SHA}&per_page=100": {"total_count": 0, "workflow_runs": []},
        }
        report = self.report(routes, "--pr", "9")
        self.assertEqual((report["coverage"], report["runs"]), ("partial", []))
        self.assertIn("not a pass", self.cli(routes, "--pr", "9").stdout)

    def test_pr_uses_only_the_newest_run_of_each_workflow_and_event(self):
        green = {"status": "completed", "conclusion": "success"}
        runs = [make_run(1), make_run(3, **green), make_run(2, workflow_id=6, **green)]
        report = self.report({
            "pulls/9": {"head": {"sha": SHA}},
            f"actions/runs?head_sha={SHA}&per_page=100": {"total_count": 3, "workflow_runs": runs},
        }, "--pr", "9")
        self.assertEqual(sorted(run["id"] for run in report["runs"]), [2, 3])
        self.assertEqual(report["coverage"], "complete")

    def test_markdown_lists_a_skipped_run_as_skipped_not_passed(self):
        result = self.cli({"actions/runs/1": make_run(conclusion="skipped")}, "--run", "1")
        self.assertIn("- skipped: `CI`", result.stdout)
        self.assertNotIn("## ", result.stdout)

    def test_request_budget_is_a_hard_cap_and_a_visible_gap(self):
        jobs = [make_job(n) for n in range(1, 30)]
        routes = self.routes(jobs[0])
        routes["actions/runs/1/jobs?filter=latest&per_page=100"] = {"total_count": 29, "jobs": jobs}
        report = self.report(routes, "--run", "1", "--max-requests", "4")
        self.assertEqual(len(self.calls), 4)
        self.assertEqual(len(report["runs"][0]["jobs"]), 29)
        self.assertEqual(report["coverage"], "partial")
        self.assertIn("budget", " ".join(report["gaps"]))

    def test_unread_jobs_are_a_gap(self):
        routes = self.routes(make_job())
        routes["actions/runs/1/jobs?filter=latest&per_page=100"]["total_count"] = 140
        report = self.report(routes, "--run", "1")
        self.assertIn("run 1: read 1 of 140 jobs", report["gaps"])

    def test_untrusted_text_cannot_leave_its_quotes(self):
        log = "\x1b[31m````\n@someone ![x](https://e.test/x.png)\u202e\n##[error]end"
        job = make_job(name="a`b\n# heading", steps=[step("Set up job"), step("x` <b>", "failure")])
        result = self.cli(self.routes(job, log=log), "--run", "1")
        self.assertIn("`````text\n````\n@someone", result.stdout)
        self.assertIn("##[error]end\n`````", result.stdout)
        self.assertNotIn("\x1b", result.stdout)
        self.assertNotIn("\u202e", result.stdout)
        self.assertIn("### `a'b # heading`: workflow_step_failed", result.stdout)

    def test_nothing_readable_exits_2_without_a_report(self):
        result = self.cli({}, "--run", "1")
        self.assertEqual((result.returncode, result.stdout), (2, ""))
        self.assertIn("nothing could be read", result.stderr)

    def test_bad_arguments_reach_no_api(self):
        for args in (["--run", "1/../../x"], ["--run", "0"], ["--run", "1", "--pr", "2"], []):
            with self.subTest(args=args):
                self.assertEqual(self.cli({}, *args).returncode, 2)
                self.assertEqual(self.calls, [])

    def test_json_out_matches_stdout(self):
        out = self.dir / "report.json"
        report = self.report(self.routes(make_job()), "--run", "1", "--json-out", str(out))
        self.assertEqual(json.loads(out.read_text()), report)

    def test_workflow_is_read_only_and_stays_off_the_fleet(self):
        code = "\n".join(line for line in WORKFLOW.read_text().splitlines()
                         if not line.lstrip().startswith("#"))
        self.assertEqual(re.findall(r"runs-on: (.*)", code), ["ubuntu-latest"])
        for banned in ("write", "secrets.", "pull_request", "head_sha", "head_branch"):
            self.assertNotIn(banned, code)


if __name__ == "__main__":
    unittest.main()
