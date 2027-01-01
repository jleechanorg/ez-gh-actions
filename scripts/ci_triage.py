#!/usr/bin/env python3
"""Collect a read-only evidence packet for a failed or stuck CI run.

For a cloud agent that can read GitHub but cannot reach a runner host. It reports
WHERE each job broke, from structured GitHub fields only, and attaches the raw
annotations and log tail. It never guesses WHY: that judgment is the reader's.

  scripts/ci_triage.py --repo OWNER/NAME --run RUN_ID
  scripts/ci_triage.py --repo OWNER/NAME --pr NUMBER --json

Read-only: every call is `gh api --method GET`, capped by a request budget. No
reruns, cancels, comments or runner access. Fleet health is out of scope, because
GitHub's API is not authoritative for it (see AGENTS.md); use ./doctor-runner.

Anything GitHub would not return is listed under `gaps`, and `coverage` becomes
"partial". An empty answer is never reported as a pass.

Exit codes: 0 = a report was written (read `coverage`), 2 = nothing could be read.
"""

import argparse
import json
import os
import re
import subprocess
import sys

GH_TIMEOUT_S = 30
DEFAULT_MAX_REQUESTS = 20
MAX_LOG_LINES = 60
MAX_LINE_CHARS = 400
MAX_ANNOTATIONS = 10
PASSING = frozenset({"success", "skipped", "neutral"})
# GitHub's own fixed name for the step that prepares the runner before any
# workflow-authored step starts.
RUNNER_SETUP_STEP = "Set up job"
# Terminal escapes first, then other control characters except tab.
CONTROL_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|[\x00-\x08\x0b-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]")


class GithubReader:
    """GET-only GitHub access with a hard request cap."""

    def __init__(self, repo, max_requests):
        self.repo = repo
        self.max_requests = max_requests
        self.requests = 0

    def text(self, path):
        if self.requests >= self.max_requests:
            raise RuntimeError(f"request budget of {self.max_requests} exhausted")
        self.requests += 1
        # Inherits the whole environment, unlike queue_probe.gh_env(): cloud
        # sandboxes reach GitHub through proxy and CA variables it would drop.
        env = {**os.environ, "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1"}
        try:
            result = subprocess.run(
                ["gh", "api", "--method", "GET", f"repos/{self.repo}/{path}"],
                capture_output=True, env=env, timeout=GH_TIMEOUT_S, check=False,
            )
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError(f"gh timed out after {GH_TIMEOUT_S}s") from exc
        except OSError as exc:
            raise RuntimeError(f"gh could not start: {type(exc).__name__}") from exc
        if result.returncode != 0:
            detail = clean(result.stderr.decode(errors="replace")).strip()
            raise RuntimeError(detail[:200] or f"gh exited {result.returncode}")
        return result.stdout.decode(errors="replace")

    def json(self, path):
        try:
            return json.loads(self.text(path))
        except json.JSONDecodeError as exc:
            raise RuntimeError("GitHub returned invalid JSON") from exc


def clean(value):
    return CONTROL_RE.sub("", str(value or ""))


def job_stage(job):
    """Where the job stopped, from structured fields only."""
    if job.get("status") != "completed":
        return "running" if job.get("status") == "in_progress" else "not_started"
    conclusion = job.get("conclusion")
    if conclusion in ("cancelled", "timed_out"):
        return conclusion
    if not job.get("runner_id"):
        return "never_got_a_runner"
    steps = job.get("steps") or []
    if not steps:
        return "steps_unavailable"
    failed = failed_step(job)
    if failed is None:
        return "failed_without_a_failed_step"
    if failed.get("name") == RUNNER_SETUP_STEP:
        return "runner_setup_failed"
    return "workflow_step_failed"


def failed_step(job):
    bad = [s for s in job.get("steps") or [] if s.get("conclusion") in ("failure", "timed_out")]
    return bad[0] if bad else None


def log_excerpt(raw):
    """End of the log up to the last ##[error] line, so teardown noise is dropped."""
    lines = [clean(line)[:MAX_LINE_CHARS] for line in raw.splitlines()]
    errors = [i for i, line in enumerate(lines) if "##[error]" in line]
    end = errors[-1] + 1 if errors else len(lines)
    return lines[max(0, end - MAX_LOG_LINES):end]


def triage_job(reader, job, gaps):
    stage = job_stage(job)
    step = failed_step(job)
    entry = {
        "id": job.get("id"),
        "name": clean(job.get("name")),
        "stage": stage,
        "status": job.get("status"),
        "conclusion": job.get("conclusion"),
        "failed_step": clean(step.get("name")) if step else None,
        "runner": clean(job.get("runner_name")) or None,
        "labels": [clean(label) for label in job.get("labels") or []],
        "created_at": job.get("created_at"),
        "started_at": job.get("started_at"),
        "completed_at": job.get("completed_at"),
        "annotations": [],
        "log_tail": [],
    }
    if stage in ("running", "not_started"):
        return entry
    label = f"job {job.get('id')}"
    if stage == "steps_unavailable":
        gaps.append(f"{label}: GitHub returned no steps, which also happens once a run is old")
    try:
        found = reader.json(f"check-runs/{job.get('id')}/annotations?per_page=100")
        entry["annotations"] = [
            clean(a.get("message"))[:MAX_LINE_CHARS]
            for a in found if a.get("annotation_level") == "failure"
        ][:MAX_ANNOTATIONS]
    except RuntimeError as exc:
        gaps.append(f"{label} annotations: {exc}")
    if stage != "never_got_a_runner":
        try:
            entry["log_tail"] = log_excerpt(reader.text(f"actions/jobs/{job.get('id')}/logs"))
        except RuntimeError as exc:
            gaps.append(f"{label} log: {exc}")
    return entry


def triage_run(reader, run, gaps):
    entry = {
        "id": run.get("id"),
        "workflow": clean(run.get("name")),
        "event": run.get("event"),
        "attempt": run.get("run_attempt"),
        "head_sha": run.get("head_sha"),
        "status": run.get("status"),
        "conclusion": run.get("conclusion"),
        "url": run.get("html_url"),
        "jobs": [],
    }
    if run.get("status") == "completed" and run.get("conclusion") in PASSING:
        return entry
    try:
        payload = reader.json(f"actions/runs/{run.get('id')}/jobs?filter=latest&per_page=100")
    except RuntimeError as exc:
        gaps.append(f"run {run.get('id')} jobs: {exc}")
        return entry
    jobs = payload.get("jobs") or []
    if payload.get("total_count", len(jobs)) > len(jobs):
        gaps.append(f"run {run.get('id')}: read {len(jobs)} of {payload['total_count']} jobs")
    if not jobs:
        gaps.append(f"run {run.get('id')}: GitHub lists no jobs for it")
    entry["jobs"] = [
        triage_job(reader, job, gaps) for job in jobs if job.get("conclusion") not in PASSING
    ]
    return entry


def newest_per_workflow(runs):
    """Drop runs that a later run of the same workflow and event replaced."""
    newest = {}
    for run in runs:
        key = (run.get("workflow_id"), run.get("event"))
        if key not in newest or run.get("id", 0) > newest[key].get("id", 0):
            newest[key] = run
    return list(newest.values())


def build_report(reader, run_id=None, pr=None):
    gaps = []
    if run_id is not None:
        runs = [reader.json(f"actions/runs/{run_id}")]
    else:
        sha = reader.json(f"pulls/{pr}")["head"]["sha"]
        payload = reader.json(f"actions/runs?head_sha={sha}&per_page=100")
        found = payload.get("workflow_runs") or []
        if payload.get("total_count", len(found)) > len(found):
            gaps.append(f"PR {pr}: read {len(found)} of {payload['total_count']} runs")
        if not found:
            gaps.append(f"PR {pr}: GitHub lists no runs for {sha}. This is not a pass.")
        runs = newest_per_workflow(found)
    entries = [triage_run(reader, run, gaps) for run in runs]
    return {
        "schema": 1,
        "repo": reader.repo,
        "pr": pr,
        "coverage": "partial" if gaps else "complete",
        "gaps": gaps,
        "requests": reader.requests,
        "runs": entries,
    }


def fenced(lines):
    """Quote untrusted text in a fence longer than any backtick run inside it."""
    body = "\n".join(lines)
    longest = max((len(run) for run in re.findall(r"`+", body)), default=0)
    fence = "`" * max(3, longest + 1)
    return [f"{fence}text", body, fence]


def inline(value):
    """One line of untrusted text as inline code."""
    return "`" + " ".join(str(value).replace("`", "'").split()) + "`"


def render_markdown(report):
    out = [f"# CI triage: {report['repo']}", "", f"Coverage: **{report['coverage']}**"]
    out += [f"- Not read: {inline(gap)}" for gap in report["gaps"]]
    out += [f"- {run['conclusion']}: {inline(run['workflow'])}"
            for run in report["runs"] if run["conclusion"] in PASSING]
    for run in report["runs"]:
        if run["conclusion"] in PASSING:
            continue
        out += ["", f"## {inline(run['workflow'])} run {run['id']}, attempt {run['attempt']}", "",
                f"{run['conclusion'] or run['status']} at `{run['head_sha']}`: {run['url']}"]
        for job in run["jobs"]:
            out += ["", f"### {inline(job['name'])}: {job['stage']}", ""]
            if job["status"] != "completed":
                out.append(f"- Status: {inline(job['status'])}, created {job['created_at']}")
            out.append(f"- Runner: {inline(job['runner'] or 'none')}, "
                       f"labels {inline(', '.join(job['labels']))}")
            if job["failed_step"]:
                out.append(f"- Failed step: {inline(job['failed_step'])}")
            if job["annotations"]:
                out += ["", "Annotations (untrusted text):", ""] + fenced(job["annotations"])
            if job["log_tail"]:
                out += ["", "Log tail (untrusted text):", ""] + fenced(job["log_tail"])
    return "\n".join(out) + "\n"


def repo_name(raw):
    if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*/[A-Za-z0-9_-][A-Za-z0-9._-]*", raw):
        raise argparse.ArgumentTypeError("expected OWNER/NAME")
    return raw


def positive_int(raw):
    if not re.fullmatch(r"[1-9][0-9]*", raw):
        raise argparse.ArgumentTypeError("expected a positive integer")
    return int(raw)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", required=True, type=repo_name)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--run", type=positive_int)
    target.add_argument("--pr", type=positive_int)
    parser.add_argument("--max-requests", type=positive_int, default=DEFAULT_MAX_REQUESTS)
    parser.add_argument("--json", action="store_true", help="print JSON instead of Markdown")
    parser.add_argument("--json-out", help="also write the JSON report to this file")
    args = parser.parse_args(argv)
    reader = GithubReader(args.repo, args.max_requests)
    try:
        report = build_report(reader, run_id=args.run, pr=args.pr)
    except RuntimeError as exc:
        print(f"ci_triage: nothing could be read: {exc}", file=sys.stderr)
        return 2
    as_json = json.dumps(report, indent=2)
    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as handle:
            handle.write(as_json + "\n")
    print(as_json if args.json else render_markdown(report), end="\n" if args.json else "")
    return 0


if __name__ == "__main__":
    sys.exit(main())
