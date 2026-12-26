#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PUBLISHER="$ROOT/scripts/publish_runner_dashboard.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export EZGHA_DASHBOARD_CMUX_PROBE_CMD=""
PROBES="$WORK/probes"
mkdir -p "$PROBES"

# The queue probe shells out to `gh`. Stub it so this test stays hermetic: it must
# exercise the publisher's DEFAULT path (queue probe enabled) without reaching the
# network. An empty queue payload is a valid probe result.
# The queue probe needs gh, and this host ships a gh wrapper that re-execs the real
# binary, so stubbing `gh` on PATH does not take effect. Inject a fixture probe
# instead, which exercises the publisher's DEFAULT (probe-enabled) path hermetically.
QUEUE_FIXTURE="$WORK/queue-fixture.py"
cat > "$QUEUE_FIXTURE" <<'FIXTURE'
#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
out = args[args.index("--output") + 1] if "--output" in args else None
payload = {"schema_version": 1, "ok": True, "fresh": 0, "ghosts": 0,
           "oldest_fresh_wait_minutes": None,
           "repos": [{"repo": "jleechanorg/worldarchitect.ai", "ok": True,
                      "fresh": 0, "ghosts": 0,
                      "oldest_fresh_wait_minutes": None, "error": None}]}
encoded = json.dumps(payload, indent=2, sort_keys=True) + "\n"
if out:
    open(out, "w").write(encoded)
else:
    sys.stdout.write(encoded)
FIXTURE
chmod +x "$QUEUE_FIXTURE"
export EZGHA_DASHBOARD_QUEUE_PROBE_CMD="python3 $QUEUE_FIXTURE"

LATENCY_FIXTURE="$WORK/latency-fixture.py"
cat > "$LATENCY_FIXTURE" <<'FIXTURE'
#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
out = args[args.index("--output") + 1] if "--output" in args else None
payload = {
    "schema_version": 1,
    "ok": True,
    "generated_at": "2026-11-18T09:11:59Z",
    "overall": {
        "queue_wait": {"n": 10, "avg_s": 120.0, "p50_s": 90.0, "p90_s": 240.0, "p99_s": 300.0},
        "execution": {"n": 10, "avg_s": 60.0, "p50_s": 45.0, "p90_s": 120.0, "p99_s": 180.0},
        "e2e": {"n": 10, "avg_s": 180.0, "p50_s": 135.0, "p90_s": 360.0, "p99_s": 480.0},
    },
    "cancellation": {"cancelled_runs": 1, "total_non_skipped_runs": 10, "cancelled_rate_pct": 10.0},
    "workflows": [],
}
encoded = json.dumps(payload, indent=2, sort_keys=True) + "\n"
if out:
    open(out, "w").write(encoded)
else:
    sys.stdout.write(encoded)
FIXTURE
chmod +x "$LATENCY_FIXTURE"
export EZGHA_DASHBOARD_LATENCY_PROBE_CMD="python3 $LATENCY_FIXTURE"

write_probe() {
  local path="$1" host_class="$2" configured="$3" executing="$4" idle="${5:-1}"
  sed -n '1,$p' > "$path" <<EOF
#!/usr/bin/env bash
echo '{"schema_version":1,"host_class":"$host_class","sources":{"config":{"ok":true},"service":{"ok":true},"docker":{"ok":true},"process_probe":{"ok":true},"disk":{"ok":true},"watchdog_state":{"ok":true}},"fleet":{"configured":$configured,"executing":$executing,"idle":$idle,"cycling":0,"down":0,"reserved":$configured},"disk":{"status":"healthy"},"watchdog":{"consecutive_misses":0,"restart_after":3},"raw":"must-not-publish","host":"secret-host"}'
EOF
  chmod +x "$path"
}
# Real fleet shapes (2026-11-17): 4 Mac, 20 Linux. The snapshot fails closed when a
# host's configured count disagrees with EXPECTED_CONFIGURED, so these fixtures must
# track the live fleet or a healthy probe renders as UNKNOWN.
write_probe "$PROBES/mac.sh" mac 4 3   # 3 executing + 1 idle = 4
write_probe "$PROBES/linux.sh" linux 20 19   # 19 executing + 1 idle = 20

SITE="$WORK/site"
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/collect.lock" \
bash "$PUBLISHER" --collect-only "$SITE"
for file in .nojekyll index.html style.css dashboard.js status.json; do
  test -f "$SITE/$file"
done
SITE="$SITE" python3 - <<'PY'
import json
import os
from pathlib import Path

payload = json.loads((Path(os.environ["SITE"]) / "status.json").read_text())
assert payload["sources"] == {
    "mac_host": {"ok": True},
    "linux_host": {"ok": True},
}
serialized = json.dumps(payload)
assert "must-not-publish" not in serialized
assert "secret-host" not in serialized
# The queue block is present in the default publish path and carries its own ok.
assert payload["queue"]["ok"] is True, payload["queue"]
assert payload["queue"]["fresh"] == 0 and payload["queue"]["ghosts"] == 0
assert payload["latency"]["ok"] is True, payload["latency"]
assert payload["latency"]["overall"]["queue_wait"]["p50_s"] == 90.0
assert payload["reconciliation"]["active_job_slots_occupied"] == 22
PY

DEFAULT_HOME="$WORK/default-home"
mkdir -p "$DEFAULT_HOME"
HOME="$DEFAULT_HOME" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
bash "$PUBLISHER" --collect-only "$WORK/default-lock-site"
DEFAULT_STATE_DIR="$DEFAULT_HOME/.local/state/ezgha"
test -d "$DEFAULT_STATE_DIR"
if MODE="$(stat -f %Lp "$DEFAULT_STATE_DIR" 2>/dev/null)"; then
  :
else
  MODE="$(stat -c %a "$DEFAULT_STATE_DIR")"
fi
test "$MODE" = "700"

printf 'keep until replacement succeeds\n' > "$SITE/sentinel.txt"
set +e
OUTPUT="$({
  EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
  EZGHA_DASHBOARD_ASSET_DIR="$WORK/missing-assets" \
  EZGHA_DASHBOARD_LOCK_DIR="$WORK/failing-collect.lock" \
  bash "$PUBLISHER" --collect-only "$SITE"
} 2>&1)"
STATUS=$?
set -e
test "$STATUS" -ne 0
test "$(cat "$SITE/sentinel.txt")" = "keep until replacement succeeds"

EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/recollect.lock" \
bash "$PUBLISHER" --collect-only "$SITE"
test ! -e "$SITE/sentinel.txt"

# Poison git shim proves --publish never shells out to git or creates commits.
POISON_BIN="$WORK/poison-bin"
GIT_LOG="$WORK/git-invocations.log"
mkdir -p "$POISON_BIN"
cat > "$POISON_BIN/git" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$GIT_LOG"
echo "unexpected git invocation during non-git publish: \$*" >&2
exit 99
SH
chmod +x "$POISON_BIN/git"

PUB_HOME="$WORK/publish-home"
mkdir -p "$PUB_HOME"
PUB_OUT="$PUB_HOME/.local/state/ezgha/runner-dashboard"
publish() {
  HOME="$PUB_HOME" \
  XDG_STATE_HOME="$PUB_HOME/.local/state" \
  PATH="$POISON_BIN:$PATH" \
  EZGHA_DASHBOARD_PROBE_DIR="${EZGHA_DASHBOARD_PROBE_DIR:-$PROBES}" \
  EZGHA_DASHBOARD_ASSET_DIR="${EZGHA_DASHBOARD_ASSET_DIR:-$ROOT/dashboard}" \
  EZGHA_DASHBOARD_LOCK_DIR="$WORK/publish.lock" \
  bash "$PUBLISHER" --publish
}
publish

EXPECTED="$(printf '%s\n' \
  .ezgha-runner-dashboard-owned \
  .nojekyll \
  dashboard.js \
  index.html \
  status.json \
  style.css | LC_ALL=C sort)"
ACTUAL="$(find "$PUB_OUT" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort)"
test "$ACTUAL" = "$EXPECTED"
test "$(cat "$PUB_OUT/.ezgha-runner-dashboard-owned")" = "ezgha-runner-dashboard:v1"
if MODE="$(stat -f %Lp "$PUB_HOME/.local/state/ezgha" 2>/dev/null)"; then
  :
else
  MODE="$(stat -c %a "$PUB_HOME/.local/state/ezgha")"
fi
test "$MODE" = "700"
test ! -e "$GIT_LOG"

# Second publish atomically updates status.json in place with zero git calls and no leftovers.
write_probe "$PROBES/linux.sh" linux 20 18 2
publish
test "$(find "$PUB_OUT" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort)" = "$EXPECTED"
python3 - "$PUB_OUT/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["reconciliation"]["active_job_slots_occupied"] == 21, doc["reconciliation"]
PY
LEFTOVERS="$(find "$PUB_HOME/.local/state/ezgha" -mindepth 1 -maxdepth 1 -name '.runner-dashboard.*')"
test -z "$LEFTOVERS"
test ! -e "$GIT_LOG"

# Failed publish preserves prior published site intact.
PREV_STATUS="$(cat "$PUB_OUT/status.json")"
set +e
EZGHA_DASHBOARD_ASSET_DIR="$WORK/missing-assets" publish >/dev/null 2>&1
FAIL_RC=$?
set -e
test "$FAIL_RC" -ne 0
test "$(cat "$PUB_OUT/status.json")" = "$PREV_STATUS"
test "$(cat "$PUB_OUT/.ezgha-runner-dashboard-owned")" = "ezgha-runner-dashboard:v1"

# Restore probe fixture for remaining tests.
write_probe "$PROBES/linux.sh" linux 20 19

# Custom output directory with spaces works cleanly.
SPACE_OUT="$WORK/dir with spaces/dashboard site"
EZGHA_DASHBOARD_OUTPUT_DIR="$SPACE_OUT" publish
test "$(cat "$SPACE_OUT/.ezgha-runner-dashboard-owned")" = "ezgha-runner-dashboard:v1"
test -f "$SPACE_OUT/status.json"

# Unowned directory (with content, empty, wrong marker, or symlinked marker) fails closed.
UNOWNED_OUT="$WORK/unowned-site"
mkdir -p "$UNOWNED_OUT"
printf 'existing public content\n' > "$UNOWNED_OUT/existing.html"
set +e
OUTPUT="$(EZGHA_DASHBOARD_OUTPUT_DIR="$UNOWNED_OUT" publish 2>&1)"
STATUS=$?
set -e
test "$STATUS" -ne 0
[[ "$OUTPUT" == *"ownership marker"* ]]
test "$(cat "$UNOWNED_OUT/existing.html")" = "existing public content"

EMPTY_UNOWNED="$WORK/empty-unowned-site"
mkdir -p "$EMPTY_UNOWNED"
set +e
OUTPUT="$(EZGHA_DASHBOARD_OUTPUT_DIR="$EMPTY_UNOWNED" publish 2>&1)"
STATUS=$?
set -e
test "$STATUS" -ne 0
[[ "$OUTPUT" == *"ownership marker"* ]]

WRONG_MARKER="$WORK/wrong-marker-site"
mkdir -p "$WRONG_MARKER"
printf 'other-owner:v1\n' > "$WRONG_MARKER/.ezgha-runner-dashboard-owned"
set +e
OUTPUT="$(EZGHA_DASHBOARD_OUTPUT_DIR="$WRONG_MARKER" publish 2>&1)"
STATUS=$?
set -e
test "$STATUS" -ne 0
[[ "$OUTPUT" == *"ownership marker"* ]]

SYMLINK_MARKER_DIR="$WORK/symlink-marker-site"
mkdir -p "$SYMLINK_MARKER_DIR"
printf 'ezgha-runner-dashboard:v1\n' > "$WORK/real-marker"
ln -s "$WORK/real-marker" "$SYMLINK_MARKER_DIR/.ezgha-runner-dashboard-owned"
set +e
OUTPUT="$(EZGHA_DASHBOARD_OUTPUT_DIR="$SYMLINK_MARKER_DIR" publish 2>&1)"
STATUS=$?
set -e
test "$STATUS" -ne 0
[[ "$OUTPUT" == *"ownership marker"* ]]

# Stale backup path collision exits without deleting the stale backup or existing site.
STALE_TARGET="$WORK/stale-target"
EZGHA_DASHBOARD_OUTPUT_DIR="$STALE_TARGET" publish
STALE_PREV_STATUS="$(cat "$STALE_TARGET/status.json")"
STALE_PROBES="$WORK/stale-probes"
mkdir -p "$STALE_PROBES"
cp "$PROBES/linux.sh" "$STALE_PROBES/linux.sh"
cat > "$STALE_PROBES/mac.sh" <<SH
#!/usr/bin/env bash
pub_pid="\$(ps -o ppid= -p "\$PPID" | tr -d '[:space:]')"
backup="$WORK/.stale-target.backup.\$pub_pid"
mkdir -p "\$backup"
printf 'preserve-stale-backup\n' > "\$backup/keep.txt"
printf '%s\n' "\$backup" > "$WORK/stale-backup-path"
"$PROBES/mac.sh"
SH
chmod +x "$STALE_PROBES/mac.sh"
set +e
OUTPUT="$(EZGHA_DASHBOARD_PROBE_DIR="$STALE_PROBES" \
  EZGHA_DASHBOARD_OUTPUT_DIR="$STALE_TARGET" publish 2>&1)"
STALE_RC=$?
set -e
test "$STALE_RC" -ne 0
[[ "$OUTPUT" == *"stale output backup path exists"* ]]
STALE_BACKUP_PATH="$(cat "$WORK/stale-backup-path")"
test "$(cat "$STALE_BACKUP_PATH/keep.txt")" = "preserve-stale-backup"
test "$(cat "$STALE_TARGET/status.json")" = "$STALE_PREV_STATUS"
test -z "$(find "$WORK" -mindepth 1 -maxdepth 1 -name '.stale-target.tmp.*')"

# Output dir appearing unowned during build_site fails closed without overwriting or deleting it.
RACE_TARGET="$WORK/race-target"
RACE_PROBES="$WORK/race-probes"
mkdir -p "$RACE_PROBES"
cp "$PROBES/linux.sh" "$RACE_PROBES/linux.sh"
cat > "$RACE_PROBES/mac.sh" <<SH
#!/usr/bin/env bash
mkdir -p "$RACE_TARGET"
printf 'created-during-build\n' > "$RACE_TARGET/existing.html"
"$PROBES/mac.sh"
SH
chmod +x "$RACE_PROBES/mac.sh"
set +e
OUTPUT="$(EZGHA_DASHBOARD_PROBE_DIR="$RACE_PROBES" \
  EZGHA_DASHBOARD_OUTPUT_DIR="$RACE_TARGET" publish 2>&1)"
RACE_RC=$?
set -e
test "$RACE_RC" -ne 0
[[ "$OUTPUT" == *"ownership marker"* ]]
test "$(cat "$RACE_TARGET/existing.html")" = "created-during-build"
test -z "$(find "$WORK" -mindepth 1 -maxdepth 1 -name '.race-target.*')"

# Trailing slash on XDG_STATE_HOME still enforces 0700 on default state dir.
SLASH_HOME="$WORK/slash-home"
mkdir -p "$SLASH_HOME"
HOME="$SLASH_HOME" \
XDG_STATE_HOME="$SLASH_HOME/.local/state/" \
PATH="$POISON_BIN:$PATH" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/slash.lock" \
EZGHA_DASHBOARD_OUTPUT_DIR="$SLASH_HOME/.local/state/ezgha/runner-dashboard" \
bash "$PUBLISHER" --publish
if MODE="$(stat -f %Lp "$SLASH_HOME/.local/state/ezgha" 2>/dev/null)"; then
  :
else
  MODE="$(stat -c %a "$SLASH_HOME/.local/state/ezgha")"
fi
test "$MODE" = "700"

# Symlinks (with or without trailing slash), broken symlinks, whitespace, files, root, and dot paths fail closed.
LINK_OUT="$WORK/link-site"
ln -s "$SPACE_OUT" "$LINK_OUT"
for bad_out in "$LINK_OUT" "$LINK_OUT/" "$WORK/broken-link" / . .. "   "; do
  if [[ "$bad_out" == "$WORK/broken-link" ]]; then
    ln -s "$WORK/nonexistent-target" "$bad_out"
  fi
  set +e
  EZGHA_DASHBOARD_OUTPUT_DIR="$bad_out" publish >/dev/null 2>&1
  BAD_RC=$?
  set -e
  test "$BAD_RC" -ne 0
done
FILE_OUT="$WORK/file-site"
printf 'not a dir\n' > "$FILE_OUT"
set +e
EZGHA_DASHBOARD_OUTPUT_DIR="$FILE_OUT" publish >/dev/null 2>&1
FILE_RC=$?
set -e
test "$FILE_RC" -ne 0
test "$(cat "$FILE_OUT")" = "not a dir"

# Deprecated git-publishing env vars fail closed without invoking git.
for env_key in EZGHA_DASHBOARD_PUBLISH_REMOTE EZGHA_DASHBOARD_PUBLISH_BRANCH; do
  set +e
  # shellcheck disable=SC2016
  OUTPUT="$(env "$env_key=legacy" bash -c '
    HOME="$1" XDG_STATE_HOME="$1/.local/state" PATH="$2:$PATH" \
    EZGHA_DASHBOARD_PROBE_DIR="$3" EZGHA_DASHBOARD_ASSET_DIR="$4" \
    EZGHA_DASHBOARD_LOCK_DIR="$5" bash "$6" --publish
  ' _ "$PUB_HOME" "$POISON_BIN" "$PROBES" "$ROOT/dashboard" "$WORK/legacy-env.lock" "$PUBLISHER" 2>&1)"
  LEGACY_RC=$?
  set -e
  test "$LEGACY_RC" -eq 64
  [[ "$OUTPUT" == *"EZGHA_DASHBOARD_OUTPUT_DIR"* ]]
done
test ! -e "$GIT_LOG"

TREE_PROBES="$WORK/tree-probes"
mkdir -p "$TREE_PROBES"
cat > "$TREE_PROBES/mac.sh" <<'SH'
#!/usr/bin/env bash
bash -c 'trap "" TERM; sleep 60' &
child=$!
printf '%s\n' "$child" > "${TREE_CHILD_PID:?}"
wait "$child"
SH
chmod +x "$TREE_PROBES/mac.sh"
cp "$PROBES/linux.sh" "$TREE_PROBES/linux.sh"
TREE_CHILD_PID="$WORK/tree-child.pid" \
EZGHA_DASHBOARD_PROBE_TIMEOUT_SECONDS=1 \
EZGHA_DASHBOARD_PROBE_DIR="$TREE_PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/tree-timeout.lock" \
bash "$PUBLISHER" --collect-only "$WORK/tree-timeout-site"
CHILD_PID="$(cat "$WORK/tree-child.pid")"
if kill -0 "$CHILD_PID" 2>/dev/null; then
  echo "timed-out probe descendant survived: $CHILD_PID" >&2
  kill "$CHILD_PID" 2>/dev/null || true
  exit 1
fi

FAILING_LATENCY_PROBE="$WORK/failing_latency_probe.sh"
cat > "$FAILING_LATENCY_PROBE" <<'SH'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then
    out="$2"
    shift 2
  else
    shift
  fi
done
[[ -n "$out" ]] && printf '{partial' > "$out"
exit 1
SH
chmod +x "$FAILING_LATENCY_PROBE"

/bin/bash -c '
  EZGHA_DASHBOARD_QUEUE_PROBE=0 \
  EZGHA_DASHBOARD_LATENCY_PROBE=1 \
  EZGHA_DASHBOARD_LATENCY_PROBE_CMD="$1" \
  EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
  EZGHA_DASHBOARD_PROBE_DIR="$2" \
  EZGHA_DASHBOARD_ASSET_DIR="$3" \
  EZGHA_DASHBOARD_LOCK_DIR="$4" \
  /bin/bash "$5" --collect-only "$6"
' _ "$FAILING_LATENCY_PROBE" "$PROBES" "$ROOT/dashboard" "$WORK/bash32.lock" "$PUBLISHER" "$WORK/bash32-site"
test -s "$WORK/bash32-site/status.json"
python3 - "$WORK/bash32-site/status.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    doc = json.load(fh)
assert doc["latency"]["ok"] is False, doc["latency"]
assert doc["queue"]["ok"] is False, doc["queue"]
assert doc["cmux"]["ok"] is False, doc["cmux"]
PY

ARGS_QUEUE_PROBE="$WORK/args_queue_probe.sh"
ARGS_LATENCY_PROBE="$WORK/args_latency_probe.sh"
QUEUE_ARGS_LOG="$WORK/queue_args.log"
LATENCY_ARGS_LOG="$WORK/latency_args.log"
cat > "$ARGS_QUEUE_PROBE" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${QUEUE_ARGS_LOG:?}"
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
done
[[ -n "$out" ]] && printf '{"ok":true,"repos":[]}\n' > "$out"
SH
cat > "$ARGS_LATENCY_PROBE" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${LATENCY_ARGS_LOG:?}"
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
done
[[ -n "$out" ]] && printf '{"ok":true,"overall":{},"workflows":[]}\n' > "$out"
SH
chmod +x "$ARGS_QUEUE_PROBE" "$ARGS_LATENCY_PROBE"

for qmax in 0100 0999 08 0 abc -5; do
  QUEUE_ARGS_LOG="$QUEUE_ARGS_LOG" LATENCY_ARGS_LOG="$LATENCY_ARGS_LOG" \
  EZGHA_DASHBOARD_QUEUE_PROBE=1 \
  EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$ARGS_QUEUE_PROBE" \
  EZGHA_DASHBOARD_QUEUE_MAX_REQUESTS="$qmax" \
  EZGHA_DASHBOARD_LATENCY_PROBE=1 \
  EZGHA_DASHBOARD_LATENCY_PROBE_CMD="$ARGS_LATENCY_PROBE" \
  EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
  EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
  EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
  EZGHA_DASHBOARD_LOCK_DIR="$WORK/clamp-${qmax}.lock" \
  /bin/bash "$PUBLISHER" --collect-only "$WORK/clamp-${qmax}-site"
done
python3 - "$QUEUE_ARGS_LOG" "$LATENCY_ARGS_LOG" <<'PY'
import re, sys
from pathlib import Path
q_lines = Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
expected = ["80", "80", "8", "1", "80", "80"]
assert len(q_lines) == len(expected), q_lines
for line, want in zip(q_lines, expected):
    m = re.search(r"--max-requests\s+(\S+)", line)
    assert m and m.group(1) == want, f"expected --max-requests {want}, got {line}"
l_lines = Path(sys.argv[2]).read_text(encoding="utf-8").splitlines()
assert len(l_lines) == len(expected)
for line in l_lines:
    assert "--limit 30 --job-run-limit 20" in line, line
PY

PARTIAL_QUEUE_PROBE="$WORK/partial_queue_probe.sh"
cat > "$PARTIAL_QUEUE_PROBE" <<'SH'
#!/usr/bin/env bash
out=""
max_req=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) out="$2"; shift 2 ;;
    --max-requests) max_req="$2"; shift 2 ;;
    *) shift ;;
  esac
done
cat > "$out" <<JSON
{"schema_version":1,"ok":false,"partial":true,"unverified_runs":5,"fresh":null,"ghosts":null,"oldest_fresh_wait_minutes":null,"in_progress_runs":null,"errors":["budget exhausted at ${max_req}"],"repos":[{"repo":"org/r1","ok":true,"fresh":2,"ghosts":1,"partial":false},{"repo":"org/r2","ok":false,"fresh":null,"ghosts":null,"partial":true,"unverified_runs":5}]}
JSON
exit 1
SH
chmod +x "$PARTIAL_QUEUE_PROBE"
EZGHA_DASHBOARD_QUEUE_PROBE=1 \
EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$PARTIAL_QUEUE_PROBE" \
EZGHA_DASHBOARD_QUEUE_MAX_REQUESTS=1 \
EZGHA_DASHBOARD_LATENCY_PROBE=0 \
EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/partial-exhaust.lock" \
  /bin/bash "$PUBLISHER" --collect-only "$WORK/partial-exhaust-site"
python3 - "$WORK/partial-exhaust-site/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["queue"]["ok"] is False, doc["queue"]
assert doc["queue"]["partial"] is True, doc["queue"]
assert doc["queue"]["unverified_runs"] == 5, doc["queue"]
assert len(doc["queue"]["repos"]) == 2, doc["queue"]
PY

BAD_NESTED_QUEUE="$WORK/bad_nested_queue_probe.sh"
cat > "$BAD_NESTED_QUEUE" <<'SH'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
done
printf '{"schema_version":1,"repos":[],"queue":{"repos":"invalid"}}\n' > "$out"
exit 1
SH
chmod +x "$BAD_NESTED_QUEUE"
EZGHA_DASHBOARD_QUEUE_PROBE=1 \
EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$BAD_NESTED_QUEUE" \
EZGHA_DASHBOARD_LATENCY_PROBE=0 \
EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/bad-nested-q.lock" \
  /bin/bash "$PUBLISHER" --collect-only "$WORK/bad-nested-q-site"
python3 - "$WORK/bad-nested-q-site/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["sources"]["mac_host"]["ok"] is True
assert doc["queue"]["ok"] is False, doc["queue"]
PY

EXIT0_NONLIST_QUEUE="$WORK/exit0_nonlist_queue_probe.sh"
cat > "$EXIT0_NONLIST_QUEUE" <<'SH'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
done
printf '{"schema_version":1,"ok":true,"repos":"invalid"}\n' > "$out"
exit 0
SH
chmod +x "$EXIT0_NONLIST_QUEUE"
EZGHA_DASHBOARD_QUEUE_PROBE=1 \
EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$EXIT0_NONLIST_QUEUE" \
EZGHA_DASHBOARD_LATENCY_PROBE=0 \
EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/exit0-nonlist-q.lock" \
  /bin/bash "$PUBLISHER" --collect-only "$WORK/exit0-nonlist-q-site"
python3 - "$WORK/exit0-nonlist-q-site/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["sources"]["mac_host"]["ok"] is True
assert doc["queue"]["ok"] is False, doc["queue"]
PY

EXIT0_MIXED_QUEUE="$WORK/exit0_mixed_queue_probe.sh"
cat > "$EXIT0_MIXED_QUEUE" <<'SH'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
done
printf '{"schema_version":1,"ok":true,"repos":[{"repo":"org/a","ok":true,"fresh":1,"ghosts":0},"bad"]}\n' > "$out"
exit 0
SH
chmod +x "$EXIT0_MIXED_QUEUE"
EZGHA_DASHBOARD_QUEUE_PROBE=1 \
EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$EXIT0_MIXED_QUEUE" \
EZGHA_DASHBOARD_LATENCY_PROBE=0 \
EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/exit0-mixed-q.lock" \
  /bin/bash "$PUBLISHER" --collect-only "$WORK/exit0-mixed-q-site"
python3 - "$WORK/exit0-mixed-q-site/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["sources"]["mac_host"]["ok"] is True
assert doc["queue"]["ok"] is False, doc["queue"]
assert doc["queue"]["partial"] is True, doc["queue"]
PY

EXIT0_NULL_QUEUE="$WORK/exit0_null_queue_probe.sh"
cat > "$EXIT0_NULL_QUEUE" <<'SH'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
done
printf '{"schema_version":1,"ok":true,"repos":null}\n' > "$out"
exit 0
SH
chmod +x "$EXIT0_NULL_QUEUE"
EZGHA_DASHBOARD_QUEUE_PROBE=1 \
EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$EXIT0_NULL_QUEUE" \
EZGHA_DASHBOARD_LATENCY_PROBE=0 \
EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/exit0-null-q.lock" \
  /bin/bash "$PUBLISHER" --collect-only "$WORK/exit0-null-q-site"
python3 - "$WORK/exit0-null-q-site/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["sources"]["mac_host"]["ok"] is True
assert doc["queue"]["ok"] is False, doc["queue"]
assert doc["queue"]["partial"] is True, doc["queue"]
PY

# schema_version:true must be rejected even when Python strips asserts (-O), keeping partial uncertainty.
BOOL_SCHEMA_QUEUE="$WORK/bool_schema_queue_probe.sh"
cat > "$BOOL_SCHEMA_QUEUE" <<'SH'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
done
printf '{"schema_version":true,"ok":true,"fresh":3,"ghosts":0,"repos":[{"repo":"org/a","ok":true,"fresh":3,"ghosts":0}]}\n' > "$out"
exit 0
SH
chmod +x "$BOOL_SCHEMA_QUEUE"
PYTHONOPTIMIZE=1 \
EZGHA_DASHBOARD_QUEUE_PROBE=1 \
EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$BOOL_SCHEMA_QUEUE" \
EZGHA_DASHBOARD_LATENCY_PROBE=0 \
EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/bool-schema-q.lock" \
  /bin/bash "$PUBLISHER" --collect-only "$WORK/bool-schema-q-site"
python3 - "$WORK/bool-schema-q-site/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["sources"]["mac_host"]["ok"] is True
assert doc["queue"]["ok"] is False, doc["queue"]
assert doc["queue"]["partial"] is True, doc["queue"]
assert doc["queue"]["fresh"] is None, doc["queue"]
PY

# A failed probe with no output still publishes capacity with an unavailable, partial queue.
NO_OUTPUT_QUEUE="$WORK/no_output_queue_probe.sh"
printf '#!/usr/bin/env bash\nexit 3\n' > "$NO_OUTPUT_QUEUE"
chmod +x "$NO_OUTPUT_QUEUE"
EZGHA_DASHBOARD_QUEUE_PROBE=1 \
EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$NO_OUTPUT_QUEUE" \
EZGHA_DASHBOARD_LATENCY_PROBE=0 \
EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/no-output-q.lock" \
  /bin/bash "$PUBLISHER" --collect-only "$WORK/no-output-q-site"
python3 - "$WORK/no-output-q-site/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["sources"]["mac_host"]["ok"] is True
assert doc["queue"]["ok"] is False, doc["queue"]
assert doc["queue"]["partial"] is True, doc["queue"]
PY

# Non-finite JSON tokens (NaN, 1e999) must be rejected cleanly so queue stays partial:true.
for bad_tok in NaN 1e999; do
  NONFINITE_QUEUE="$WORK/nonfinite_${bad_tok}_queue_probe.sh"
  cat > "$NONFINITE_QUEUE" <<SH
#!/usr/bin/env bash
out=""
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == "--output" ]]; then out="\$2"; shift 2; else shift; fi
done
printf '{"schema_version":1,"ok":true,"fresh":1,"ghosts":0,"repos":[{"repo":"org/a","ok":true,"fresh":${bad_tok},"ghosts":0}]}\n' > "\$out"
exit 0
SH
  chmod +x "$NONFINITE_QUEUE"
  EZGHA_DASHBOARD_QUEUE_PROBE=1 \
  EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$NONFINITE_QUEUE" \
  EZGHA_DASHBOARD_LATENCY_PROBE=0 \
  EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
  EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
  EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
  EZGHA_DASHBOARD_LOCK_DIR="$WORK/nonfinite-${bad_tok}.lock" \
    /bin/bash "$PUBLISHER" --collect-only "$WORK/nonfinite-${bad_tok}-site"
  python3 - "$WORK/nonfinite-${bad_tok}-site/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["sources"]["mac_host"]["ok"] is True
assert doc["queue"]["ok"] is False, doc["queue"]
assert doc["queue"]["partial"] is True, doc["queue"]
PY
done

# A queue probe that exits non-zero even with schema-valid partial:false JSON must force ok=false, partial=true.
EXIT1_CLAIMED_OK_QUEUE="$WORK/exit1_claimed_ok_queue_probe.sh"
cat > "$EXIT1_CLAIMED_OK_QUEUE" <<'SH'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
done
printf '{"schema_version":1,"ok":true,"partial":false,"repos":[{"repo":"org/a","ok":true,"fresh":1,"ghosts":0}]}\n' > "$out"
exit 1
SH
chmod +x "$EXIT1_CLAIMED_OK_QUEUE"
EZGHA_DASHBOARD_QUEUE_PROBE=1 \
EZGHA_DASHBOARD_QUEUE_PROBE_CMD="$EXIT1_CLAIMED_OK_QUEUE" \
EZGHA_DASHBOARD_LATENCY_PROBE=0 \
EZGHA_DASHBOARD_CMUX_PROBE_CMD="" \
EZGHA_DASHBOARD_PROBE_DIR="$PROBES" \
EZGHA_DASHBOARD_ASSET_DIR="$ROOT/dashboard" \
EZGHA_DASHBOARD_LOCK_DIR="$WORK/exit1-claimed-ok.lock" \
  /bin/bash "$PUBLISHER" --collect-only "$WORK/exit1-claimed-ok-site"
python3 - "$WORK/exit1-claimed-ok-site/status.json" <<'PY'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["sources"]["mac_host"]["ok"] is True
assert doc["queue"]["ok"] is False, doc["queue"]
assert doc["queue"]["partial"] is True, doc["queue"]
PY

echo "runner dashboard publisher tests passed"
