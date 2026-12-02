import datetime
import json
import os
import re
import subprocess
import sys
import time

repo = os.environ["QUEUE_REPO"]
min_pr_age_hours = float(os.environ["MIN_PR_AGE_HOURS"])
trim_drafts = os.environ.get("TRIM_DRAFTS", "1") == "1"
trim_superseded = os.environ.get("TRIM_SUPERSEDED", "1") == "1"
dry = os.environ.get("DRY_RUN") == "1"
verify_wait_s = float(os.environ.get("CANCEL_VERIFY_WAIT_S", "10"))

NEVER_CANCEL_PATHS = {
    ".github/workflows/deploy-production.yml",
    ".github/workflows/auto-deploy-dev.yml",
}

def gh_cmd(args):
    cmd = ["gh"] + args
    return subprocess.check_output(
        cmd, stderr=subprocess.STDOUT,
        timeout=20 if os.environ.get("TRIM_PR_LIFECYCLE") == "1" else None,
    )

def gh_json(args):
    raw = gh_cmd(args)
    return json.loads(raw) if raw.strip() else None

def is_rate_limited(err):
    out = (err.output or b"").lower()
    return b"rate limit" in out or b"secondary rate limit" in out or b"403" in out

# ── Ghost-run classification (cli/cli#15053) ────────────────────────────────
# A "ghost" is a server-held queued run with ZERO jobs that refuses every
# transition (cancel => 409 "has not been queued yet", delete => 403,
# rerun => 403). It cannot be cleared by any API, so it must be a COUNTED,
# non-fatal class instead of a permanent hard failure.
GHOST_CANCEL_MARKERS = ("has not been queued yet",)
GHOST_ID_CAP = 20
# NOTE: escalation is evaluated PER REPOSITORY — each repo pass is a separate
# python process (the shell wrapper loops over QUEUE_REPOS), so GHOST_ESCALATE_*
# bounds apply to one repo's distinct ghost set, not the fleet-wide total.
GHOST_ESCALATE_DAYS = int(os.environ.get("GHOST_ESCALATE_DAYS", "14"))
GHOST_ESCALATE_COUNT = int(os.environ.get("GHOST_ESCALATE_COUNT", "200"))
GHOST_STATUS_RE = re.compile(r"\(HTTP (\d{3})\)\s*$")

def ghost_http_status(err):
    """The ACTUAL status gh reported, or None when we cannot identify it.

    Anchored on gh's trailing "(HTTP NNN)" token. Substring-searching for
    "409" would misread 'request_id=409123 (HTTP 503)' as a ghost."""
    out = (err.output or b"").decode(errors="replace").strip()
    tail = out.splitlines()[-1] if out else ""
    m = GHOST_STATUS_RE.search(tail)
    return int(m.group(1)) if m else None

def is_ghost_rejection(err):
    """True ONLY for HTTP 409 carrying the ghost message. Any other status, or
    a status we cannot positively identify, fails closed (NOT a ghost)."""
    if ghost_http_status(err) != 409:
        return False
    return any(m in (err.output or b"").decode(errors="replace")
               for m in GHOST_CANCEL_MARKERS)

_jobs_cache = {}

def jobs_total(rid):
    """0 => confirmed zero-job ghost. -1 => unknown, treat as NOT a ghost."""
    if rid in _jobs_cache:
        return _jobs_cache[rid]
    try:
        txt = gh_cmd(["api", f"repos/{repo}/actions/runs/{rid}/jobs",
                      "--jq", ".total_count"]).decode().strip()
        n = int(txt) if txt else -1      # empty => unknown, never 0
    except Exception:
        n = -1
    _jobs_cache[rid] = n
    return n

# Restrict this policy to the launchd opt-in so manual and Linux callers keep
# their existing queue-only policy.
pr_lifecycle = os.environ.get("TRIM_PR_LIFECYCLE") == "1"
active_statuses = ("queued", "in_progress", "waiting", "pending", "requested")
PR_CLEANUP_WORKFLOW = ".github/workflows/pr-cleanup.yml"
pr_fields = "number state updatedAt headRefName headRepository{databaseId}"


def pr_graphql(selection):
    owner, name = repo.split("/", 1)
    query = (
        f"query {{repository(owner:{json.dumps(owner)},name:{json.dumps(name)})"
        f"{{databaseId {selection}}}}}"
    )
    # The runner App can read and cancel Actions runs. It cannot read PR
    # metadata through the same credential. Use the installed gh user login.
    env = os.environ.copy()
    env.pop("GH_TOKEN", None)
    env.pop("GITHUB_TOKEN", None)
    raw = subprocess.check_output(
        ["gh", "api", "graphql", "-f", f"query={query}"],
        env=env, stderr=subprocess.STDOUT, timeout=20,
    )
    return json.loads(raw)["data"]["repository"]


def lifecycle_reason(run):
    if (run.get("status") not in active_statuses
            or run.get("event") not in ("pull_request", "pull_request_target")
            or run.get("path", "").split("@", 1)[0] in (NEVER_CANCEL_PATHS | {PR_CLEANUP_WORKFLOW})):
        return None
    repo_id = (run.get("repository") or {}).get("id")
    if not repo_id:
        return None
    pointers = run.get("pull_requests") or []
    if len(pointers) == 1:
        pointer = pointers[0]
        if ((pointer.get("base") or {}).get("repo") or {}).get("id") != repo_id:
            return None
        number = pointer.get("number")
        if type(number) is not int:
            return None
        data = pr_graphql(f"pullRequest(number:{number}){{{pr_fields}}}")
        pr = (data or {}).get("pullRequest")
        if not pr or pr.get("number") != number:
            return None
        head_id = ((pointer.get("head") or {}).get("repo") or {}).get("id")
        if pr.get("state") == "OPEN" and (
                not head_id or (pr.get("headRepository") or {}).get("databaseId") != head_id):
            return None
    elif not pointers and run.get("event") == "pull_request":
        head_id = (run.get("head_repository") or {}).get("id")
        sha = run.get("head_sha")
        branch = run.get("head_branch")
        if not head_id or not branch or not sha or not re.fullmatch(r"[0-9a-f]{40}", sha):
            return None
        data = pr_graphql(
            f"object(expression:{json.dumps(sha)}){{... on Commit{{associatedPullRequests(first:50)"
            f"{{pageInfo{{hasNextPage}} nodes{{{pr_fields} baseRepository{{databaseId}}}}}}}}}}"
        )
        associated = ((data or {}).get("object") or {}).get("associatedPullRequests")
        if not associated or associated["pageInfo"]["hasNextPage"]:
            return None
        matches = [
            pr for pr in associated["nodes"]
            if pr and (pr.get("baseRepository") or {}).get("databaseId") == repo_id
            and (pr.get("headRepository") or {}).get("databaseId") == head_id
            and pr.get("headRefName") == branch
        ]
        if len(matches) != 1:
            return None
        pr = matches[0]
    else:
        return None
    if data["databaseId"] != repo_id:
        return None
    if pr.get("state") in {"CLOSED", "MERGED"}:
        return pr["number"], pr["state"]
    updated = pr.get("updatedAt")
    if pr.get("state") == "OPEN" and updated:
        pr_updated = datetime.datetime.fromisoformat(updated.replace("Z", "+00:00"))
        if (now - pr_updated).total_seconds() > min_pr_age_hours * 3600:
            return pr["number"], "inactive"
    return None


def current_lifecycle_match(run, expected):
    fresh = gh_json(["api", f"repos/{repo}/actions/runs/{run['id']}"])
    return (
        fresh.get("id") == run["id"]
        and (fresh.get("run_attempt"), fresh.get("head_sha")) ==
            (run.get("run_attempt"), run.get("head_sha"))
        and lifecycle_reason(fresh) == expected
    )


def list_runs(status):
    runs = []
    page = 1
    page_limit = 10 if pr_lifecycle else 3
    while page <= page_limit:
        try:
            data = gh_json([
                "api", f"repos/{repo}/actions/runs?status={status}&per_page=100&page={page}"
            ])
        except subprocess.CalledProcessError as e:
            if is_rate_limited(e):
                print("rate-limited listing /actions/runs; backing off 60s and retrying once")
                time.sleep(60)
                try:
                    data = gh_json([
                        "api", f"repos/{repo}/actions/runs?status={status}&per_page=100&page={page}"
                    ])
                except subprocess.CalledProcessError as e2:
                    if is_rate_limited(e2):
                        print("SKIP: /actions/runs rate-limited after backoff — skipping repo tick")
                        if pr_lifecycle:
                            raise
                        return []
                    raise
            else:
                if pr_lifecycle:
                    print(f"FAIL listing {status} runs: {(e.output or b'').decode(errors='replace')[-300:].strip()}")
                raise
        batch = data.get("workflow_runs", []) if data else []
        if not batch:
            break
        runs.extend(batch)
        if len(batch) < 100 or (pr_lifecycle and len(runs) >= data.get("total_count", float("inf"))):
            break
        page += 1
    if pr_lifecycle and page > page_limit:
        raise RuntimeError(f"incomplete {status} run inventory for {repo}")
    return runs

def get_remote_head(branch):
    try:
        out = subprocess.check_output([
            "git", "ls-remote", f"https://github.com/{repo}.git", f"refs/heads/{branch}"
        ], stderr=subprocess.DEVNULL, text=True).strip()
        if out:
            return out.split()[0]
    except Exception:
        pass
    return None

def get_commit_date(sha):
    try:
        out = gh_cmd(["api", f"repos/{repo}/commits/{sha}", "--jq", ".commit.committer.date"]).decode().strip()
        if out:
            return datetime.datetime.fromisoformat(out.replace("Z", "+00:00"))
    except Exception:
        pass
    return None

def run_status(rid):
    out = gh_cmd(["api", f"repos/{repo}/actions/runs/{rid}", "--jq", ".status"]).decode().strip()
    return out

def cancel_run(rid):
    gh_cmd(["api", "-X", "POST", f"repos/{repo}/actions/runs/{rid}/cancel"])

def force_cancel_run(rid):
    gh_cmd(["api", "-X", "POST", f"repos/{repo}/actions/runs/{rid}/force-cancel"])

def verify_and_force_cancel(rid, run, reason):
    if pr_lifecycle:
        if jobs_total(rid) > 0 and current_lifecycle_match(run, reason):
            force_cancel_run(rid)
            return True
        return False
    if verify_wait_s > 0:
        time.sleep(verify_wait_s)
    if run_status(rid) == "queued":
        force_cancel_run(rid)
        return True
    return False

now = datetime.datetime.now(datetime.timezone.utc)
statuses = active_statuses if pr_lifecycle else ("queued",)
all_queued = list({run["id"]: run for status in statuses for run in list_runs(status)}.values())
eligible_runs = [r for r in all_queued if r.get("path") not in NEVER_CANCEL_PATHS]

print(f"scan: repo={repo} {'active_total' if pr_lifecycle else 'queued_total'}={len(all_queued)} eligible={len(eligible_runs)} mode={'dry-run' if dry else 'apply'}")

if not eligible_runs:
    sys.exit(0)

# Pre-fetch PR and remote HEAD info per branch to minimize API calls
legacy_runs = [] if pr_lifecycle else eligible_runs
branches = sorted(list(set(r.get("head_branch") for r in legacy_runs if r.get("head_branch"))))
branch_info = {}
commit_dates = {}

for b in branches:
    remote_head = get_remote_head(b)
    pr_data = None
    if b not in ("main", "master"):
        try:
            prs = gh_json(["pr", "list", "--repo", repo, "--head", b, "--state", "open", "--json", "number,title,isDraft,updatedAt,headRefOid"])
            if prs:
                pr_data = prs[0]
        except Exception:
            pass
    branch_info[b] = {
        "remote_head": remote_head,
        "pr": pr_data,
    }

# Find newest queued ios-testflight run on main/master to avoid cancelling the current candidate
newest_testflight_main_id = {}
for r in legacy_runs:
    if (r.get("path") == ".github/workflows/ios-testflight.yml" and
            r.get("head_branch") in ("main", "master") and
            r.get("event", "push") == "push"):
        hb = r.get("head_branch")
        cur_max = newest_testflight_main_id.get(hb, -1)
        if r.get("id", 0) > cur_max:
            newest_testflight_main_id[hb] = r.get("id", 0)

candidates = []

for r in legacy_runs:
    b = r.get("head_branch")
    if not b:
        continue
    info = branch_info.get(b)
    if not info:
        continue

    run_sha = r.get("head_sha")
    remote_head = info["remote_head"]
    pr = info["pr"]

    # Special case: iOS TestFlight runs on main/master
    if r.get("path") == ".github/workflows/ios-testflight.yml" and b in ("main", "master"):
        if trim_superseded and r.get("event", "push") == "push":
            max_id = newest_testflight_main_id.get(b)
            is_superseded_sha = bool(remote_head and run_sha and run_sha != remote_head)
            is_superseded_queue = bool(max_id and r.get("id", 0) < max_id)
            if is_superseded_sha or is_superseded_queue:
                reasons = []
                if is_superseded_sha:
                    reasons.append(f"run_sha={run_sha[:8]} != remote_head={remote_head[:8]}")
                if is_superseded_queue:
                    reasons.append(f"newer_queued_id={max_id}")
                candidates.append((r, f"superseded_main_build ({', '.join(reasons)})"))
        continue

    if b in ("main", "master"):
        continue

    # Reason 1: Superseded commit on branch
    if trim_superseded and remote_head and run_sha and run_sha != remote_head:
        candidates.append((r, f"superseded_commit (run_sha={run_sha[:8]} != branch_head={remote_head[:8]})"))
        continue

    if not pr:
        continue

    # Reason 2: Draft PR
    if trim_drafts and pr.get("isDraft"):
        candidates.append((r, f"draft_pr (PR #{pr['number']} is draft)"))
        continue

    # Reason 3: PR not modified in last MIN_PR_AGE_HOURS
    pr_updated_str = pr.get("updatedAt", "")
    pr_updated_dt = datetime.datetime.fromisoformat(pr_updated_str.replace("Z", "+00:00")) if pr_updated_str else None

    # Check commit committer date
    if run_sha not in commit_dates:
        commit_dates[run_sha] = get_commit_date(run_sha)
    commit_dt = commit_dates.get(run_sha)

    # Consider unmodified if commit date is >= min_pr_age_hours old
    ref_dt = commit_dt or pr_updated_dt
    if ref_dt:
        age_hours = (now - ref_dt).total_seconds() / 3600.0
        if age_hours >= min_pr_age_hours:
            candidates.append((r, f"unmodified_pr (PR #{pr['number']} last code/update was {age_hours:.1f}h ago >= {min_pr_age_hours:g}h)"))
            continue

lookup_failures = 0
if pr_lifecycle:
    for run in eligible_runs:
        try:
            policy_match = lifecycle_reason(run)
        except (subprocess.SubprocessError, ValueError, KeyError, TypeError) as err:
            lookup_failures += 1
            print(f"FAIL PR lookup {run['id']}: {err}")
            continue
        if policy_match:
            candidates.append((run, policy_match))

print(f"candidates_identified: {len(candidates)}")

cancelled = 0
failed = lookup_failures
skipped_non_queued = 0
ghost = 0
ghost_ids = []          # capped display list
ghost_id_set = set()    # DISTINCT ids drive the escalation bound
ghost_ages = []
pending_verification = []

for r, reason in candidates:
    rid = r["id"]
    name = r.get("name") or f"id={rid}"
    b = r.get("head_branch")
    url = r.get("html_url") or f"https://github.com/{repo}/actions/runs/{rid}"

    if dry:
        print(f"[dry-run] would cancel {rid} ({name}) on branch '{b}': {reason} — {url}")
        continue

    if pr_lifecycle:
        try:
            if not current_lifecycle_match(r, reason):
                skipped_non_queued += 1
                print(f"skipped {rid}: run or PR eligibility changed")
                continue
        except (subprocess.SubprocessError, ValueError, KeyError, TypeError) as err:
            failed += 1
            print(f"FAIL recheck {rid}: {err}")
            continue

    # Recheck status to guard against race with worker pickup
    if not pr_lifecycle:
        try:
            cur_status = run_status(rid)
            if cur_status != "queued":
                skipped_non_queued += 1
                print(f"skipped {rid}: no longer queued (now {cur_status})")
                continue
        except subprocess.CalledProcessError:
            pass

    try:
        cancel_run(rid)
        cancelled += 1
        print(f"cancelled {rid} ({name}) on branch '{b}': {reason} — {url}")
        try:
            if pr_lifecycle:
                pending_verification.append((r, reason))
            elif verify_and_force_cancel(rid, r, reason):
                print(f"force-cancelled {rid}: survived plain cancel")
        except subprocess.CalledProcessError as e:
            failed += 1
            print(f"FAIL verify/force-cancel {rid}: {(e.output or b'').decode()[:120]}")
        except Exception as e:
            failed += 1
            print(f"FAIL verify/force-cancel {rid}: {e}")
    except subprocess.CalledProcessError as e:
        failed_status = None
        if pr_lifecycle:
            try:
                failed_status = run_status(rid)
                if failed_status == "completed":
                    print(f"skipped {rid}: completed before cancellation")
                    continue
            except subprocess.SubprocessError:
                pass
        if is_ghost_rejection(e) and (not pr_lifecycle or failed_status == "queued") and jobs_total(rid) == 0:
            ghost += 1
            ghost_id_set.add(rid)
            if len(ghost_ids) < GHOST_ID_CAP:
                ghost_ids.append(rid)
            c = datetime.datetime.fromisoformat(r["created_at"].replace("Z", "+00:00"))
            ghost_ages.append((datetime.datetime.now(datetime.timezone.utc) - c).total_seconds() / 60)
            print(f"ghost {rid}: server-held zero-job queued run; every cancel/delete "
                  f"path refuses it (cli/cli#15053)")
        elif is_ghost_rejection(e):
            failed += 1
            print(f"WARN 409-with-jobs for {rid}: jobs exist, so this is a real "
                  f"failure masquerading as a ghost")
        else:
            failed += 1
            print(f"FAIL cancel {rid}: {(e.output or b'').decode()[:120]}")
    time.sleep(0.35)

# Give the last soft cancellation its full grace period once per repo.
if pending_verification and verify_wait_s > 0:
    time.sleep(verify_wait_s)
for run, reason in pending_verification:
    try:
        if verify_and_force_cancel(run["id"], run, reason):
            print(f"force-cancelled {run['id']}: survived plain cancel")
    except (subprocess.SubprocessError, ValueError, KeyError, TypeError) as err:
        failed += 1
        print(f"FAIL verify/force-cancel {run['id']}: {err}")

print(f"summary: candidates={len(candidates)} cancelled={cancelled} failed={failed} ghost={ghost} skipped_non_queued={skipped_non_queued} dry_run={dry}")
if ghost:
    rec = os.environ.get("EZGHA_SUSPENSION_RECORD", "")
    print(f"note: {ghost} ghost run(s) cannot be cleared by API "
          f"(ids: {', '.join(map(str, ghost_ids))}); manual options: GitHub Support "
          f"or retain the explicitly acknowledged cohort")
    print(f"suspension record: {rec or 'UNSET'}")
    if not rec:
        # Fail closed: an UNDECLARED ghost set must never read green.
        print(f"FAIL ghosts are unacknowledged (EZGHA_SUSPENSION_RECORD unset): "
              f"{ghost} run(s) counted as failure so this cannot read green")
        failed += 1
    oldest_days = max(ghost_ages, default=0) / 1440
    if oldest_days >= GHOST_ESCALATE_DAYS or len(ghost_id_set) >= GHOST_ESCALATE_COUNT:
        print(f"ESCALATION: ghost set exceeds bounds (oldest={oldest_days:.1f}d "
              f"limit={GHOST_ESCALATE_DAYS}d, distinct={len(ghost_id_set)} "
              f"limit={GHOST_ESCALATE_COUNT}) — manual options: GitHub Support "
              f"or retain the explicitly acknowledged cohort")
        failed += 1
if failed:
    sys.exit(1)
