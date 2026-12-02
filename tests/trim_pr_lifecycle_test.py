"""Exercise launchd queue policy through the production wrapper with fake GitHub."""

import os
from pathlib import Path
import subprocess
import tempfile

WORKTREE = Path(__file__).resolve().parents[1]
FAKE_GH = r"""
import datetime as dt
import json
import os
from pathlib import Path
import re
import sys

args = sys.argv[1:]
is_post = args[1:3] == ["-X", "POST"]
path = args[3] if is_post else args[1]
log = Path(os.environ["TEST_LOG"])

def run(number):
    workflow = "pr-cleanup.yml" if number == 4 else "ci.yml"
    return {
        "id": number, "status": "queued" if number == 5 else "in_progress",
        "event": "pull_request", "path": ".github/workflows/" + workflow,
        "created_at": "2026-01-01T12:00:00Z", "head_sha": "a" * 40,
        "run_attempt": 1, "repository": {"id": 1},
        "pull_requests": [
            {"number": number, "base": {"repo": {"id": 1}}, "head": {"repo": {"id": 1}}},
        ],
    }

if path == "graphql":
    assert "GH_TOKEN" not in os.environ and "GITHUB_TOKEN" not in os.environ
    number = int(re.search(r"number:(\d+)", args[-1]).group(1))
    states = {1: "MERGED", 4: "MERGED", 5: "CLOSED"}
    refreshed = number == 2 and log.exists() and "2 cancel" in log.read_text()
    now = dt.datetime.now(dt.timezone.utc)
    old = now - dt.timedelta(hours=2)
    updated = now if number in {1, 3, 5} or refreshed else old
    pr = {"number": number, "state": states.get(number, "OPEN"),
          "updatedAt": updated.isoformat(), "headRepository": {"databaseId": 1}}
    print(json.dumps({"data": {"repository": {"databaseId": 1, "pullRequest": pr}}}))
else:
    assert os.environ["GH_TOKEN"] == "fixture-app"
    if "status=" in path:
        records = [run(n) for n in range(1, 6) if "status=" + run(n)["status"] + "&" in path]
        print(json.dumps({"workflow_runs": records, "total_count": len(records)}))
    elif is_post:
        number, method = path.rsplit("/", 2)[1:]
        with log.open("a") as stream:
            print(number, method, file=stream)
    elif path.endswith("/jobs"):
        print(1)
    else:
        print(json.dumps(run(int(path.rsplit("/", 1)[-1]))))
"""


def main():
    with tempfile.TemporaryDirectory(prefix="ezgha-pr-lifecycle-") as folder:
        root = Path(folder)
        fake = root / "gh"
        fake.write_text("#!/usr/bin/env python3\n" + FAKE_GH)
        fake.chmod(0o755)
        log = root / "actions"
        env = dict(
            os.environ, PATH=f"{root}:{os.environ['PATH']}", GH_TOKEN="fixture-app",
            GITHUB_TOKEN="fixture-other", TEST_LOG=str(log), QUEUE_REPOS="org/repo",
            CANCEL_VERIFY_WAIT_S="0",
        )
        command = [
            "bash", str(WORKTREE / "scripts/trim-queued-runs.sh"),
            "--pr-lifecycle", "--min-pr-age-hours", "1",
        ]
        preview = subprocess.run([*command, "--dry-run"], env=env, text=True, capture_output=True)
        assert preview.returncode == 0, preview.stdout + preview.stderr
        assert "candidates_identified: 3" in preview.stdout and not log.exists(), preview.stdout
        applied = subprocess.run([*command, "--apply"], env=env, text=True, capture_output=True)
        assert applied.returncode == 0, applied.stdout + applied.stderr
        assert sorted(log.read_text().splitlines()) == sorted({
            "1 cancel", "2 cancel", "5 cancel", "1 force-cancel", "5 force-cancel",
        }), applied.stdout
        print("PASS closed and merged PRs, stale active runs, dry run, cleanup protection, auth split, and eligibility change before force-cancel")


if __name__ == "__main__":
    main()
