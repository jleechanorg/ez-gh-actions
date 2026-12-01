#!/usr/bin/env bash
# Regression: remote probes must use the endpoint selected by ezgha.service,
# matching src/platform.rs; a failed endpoint lookup must never probe Docker.
# Bead: jleechan-wo2c.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Preflight: doctor-runner runs the remote probe under `timeout` (GNU coreutils).
# Stock macOS ships neither `timeout` nor `gtimeout`, so without this check the
# failure surfaces as an unrelated endpoint/DOWN assertion. Name the real cause
# instead (bead jleechan-hz5u).
command -v timeout >/dev/null 2>&1 || {
  echo 'FAIL: GNU `timeout` not found on PATH — doctor-runner requires it.' >&2
  echo '      This is a missing test dependency, NOT a production defect.' >&2
  echo '      macOS: brew install coreutils   (provides timeout/gtimeout)' >&2
  echo '      Debian/Ubuntu: apt-get install coreutils' >&2
  exit 1
}
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/remote-home"

cat > "$TMP/bin/systemctl" <<'SH'
#!/usr/bin/env bash
case "$*" in
  '--user show ezgha.service -p LoadState --value')
    [ "${XDG_RUNTIME_DIR:-}" = /run/user/1000 ] && [ "${DBUS_SESSION_BUS_ADDRESS:-}" = unix:path=/run/user/1000/bus ] || {
      echo 'Failed to connect to bus: No medium found' >&2
      exit 1
    }
    [ "${SYSTEMCTL_FAIL:-0}" = 1 ] && exit 1
    printf '%s\n' "${UNIT_LOAD_STATE:-loaded}"
    ;;
  '--user show ezgha.service -p Environment --value')
    [ "${XDG_RUNTIME_DIR:-}" = /run/user/1000 ] && [ "${DBUS_SESSION_BUS_ADDRESS:-}" = unix:path=/run/user/1000/bus ] || {
      echo 'Failed to connect to bus: No medium found' >&2
      exit 1
    }
    [ "${SYSTEMCTL_FAIL:-0}" = 1 ] && exit 1
    printf '%s\n' "${UNIT_ENV:-}"
    ;;
  *) exit 1 ;;
esac
SH

cat > "$TMP/bin/docker" <<'SH'
#!/usr/bin/env bash
printf '%s|%s\n' "${DOCKER_HOST-<unset>}" "$*" >> "$DOCKER_CALLS"
case "$1" in
  inspect) printf '%s\n' "${DOCKER_INSPECT_RUNNING:-true}" ;;
  top) printf 'PID COMMAND\n1 Runner.Worker\n' ;;
  *) exit 2 ;;
esac
SH

cat > "$TMP/bin/id" <<'SH'
#!/usr/bin/env bash
[ "$1" = -u ] && printf '1000\n'
SH

cat > "$TMP/bin/ssh" <<'SH'
#!/usr/bin/env bash
host="${*: -2:1}"
cmd="${*: -1}"
case "$host" in
  linux-host)
    env -u XDG_RUNTIME_DIR -u DBUS_SESSION_BUS_ADDRESS \
      HOME="$REMOTE_TEST_HOME" PATH="$TMP_BIN:$PATH" bash -c "$cmd"
    ;;
  mac-host)
    case "$cmd" in
      *"plutil -extract EnvironmentVariables.DOCKER_HOST"*) printf '%s\n' 'unix:///Users/test/.colima/default/docker.sock' ;;
      *) PATH="$TMP_BIN:$PATH" bash -c "$cmd" ;;
    esac
    ;;
  *) exit 255 ;;
esac
SH
chmod +x "$TMP/bin/"*
export TMP_BIN="$TMP/bin" REMOTE_TEST_HOME="$TMP/remote-home" DOCKER_CALLS="$TMP/docker-calls"

# Exercise the actual function and caller from doctor-runner. The SSH shim
# runs each remote command with mocked systemctl/docker on its PATH.
FUNCTIONS="$(sed -n '/^REMOTE_DOCKER_HOST_CACHE=/,/^# Local fleet —/p' "$ROOT/doctor-runner" | sed '$d')"
[ -n "$FUNCTIONS" ] || { echo 'FAIL: remote endpoint/probe functions not found'; exit 1; }

run_case() (
  local unit_env="$1" systemctl_fail="$2" host="$3" unit_load_state="${4:-loaded}"
  : > "$DOCKER_CALLS"
  PATH="$TMP/bin:$PATH"
  export UNIT_ENV="$unit_env" SYSTEMCTL_FAIL="$systemctl_fail" UNIT_LOAD_STATE="$unit_load_state"
  REMOTE_DOCKER_HOST_CACHE="" REMOTE_DOCKER_HOST_CACHED_FOR=""
  bad() { printf '  [BAD] %s\n' "$*"; }
  warn() { printf '  [WARN] %s\n' "$*"; }
  eval "$FUNCTIONS"
  probe_slot_state "$host" case-slot || [ "$?" -eq 2 ]
)

assert_endpoint() {
  local name="$1" unit_env="$2" expected="$3"
  local state
  state="$(run_case "$unit_env" 0 linux-host 2>"$TMP/$name.err")"
  [ "$state" = EXECUTING ] || { echo "FAIL: $name state was $state"; return 1; }
  grep -Fq "$expected|inspect -f {{.State.Running}} case-slot" "$DOCKER_CALLS" || {
    echo "FAIL: $name inspect did not use endpoint $expected"; cat "$DOCKER_CALLS"; return 1;
  }
  grep -Fq "$expected|top case-slot -eo pid,comm" "$DOCKER_CALLS" || {
    echo "FAIL: $name top did not use endpoint $expected"; cat "$DOCKER_CALLS"; return 1;
  }
  echo "PASS: $name selected $expected for executed docker probes"
}

assert_endpoint conflicting-host 'DOCKER_HOST=tcp://stale-colima:2375 DOCKER_HOST_OVERRIDE=unix:///run/ezgha/docker.sock DOCKER_CONTEXT=stale' 'unix:///run/ezgha/docker.sock'
assert_endpoint quoted-override "DOCKER_HOST_OVERRIDE=\"unix:///run/socket path/daemon.sock;\$(touch $TMP/injected)\" DOCKER_CONTEXT=stale" "unix:///run/socket path/daemon.sock;\$(touch $TMP/injected)"
assert_endpoint apostrophe-override "DOCKER_HOST_OVERRIDE=\"unix:///run/owner's socket.sock\"" "unix:///run/owner's socket.sock"
assert_endpoint quoted-assignment '"DOCKER_HOST_OVERRIDE=unix:///run/whole assignment/daemon.sock" DOCKER_CONTEXT=stale' 'unix:///run/whole assignment/daemon.sock'
[ ! -e "$TMP/injected" ] || { echo 'FAIL: endpoint command substitution executed'; exit 1; }
assert_endpoint stale-host-only 'DOCKER_HOST=tcp://stale-colima:2375 DOCKER_CONTEXT=stale' 'unix:///var/run/docker.sock'
assert_endpoint empty-unit-env '' 'unix:///var/run/docker.sock'

# If the owning user bus cannot be read, endpoint status is UNVERIFIED rather
# than observed DOWN, and no remote Docker probe is issued.
set +e
failed_state="$(run_case '' 1 linux-host 2>"$TMP/systemctl-failed.err")"
failed_rc=$?
set -e
[ "$failed_rc" -eq 0 ] || { echo "FAIL: failed endpoint lookup aborted probe (rc=$failed_rc)"; exit 1; }
[ "$failed_state" = UNVERIFIED ] || { echo "FAIL: failed endpoint lookup should be UNVERIFIED, got $failed_state"; exit 1; }
[ ! -s "$DOCKER_CALLS" ] || { echo 'FAIL: Docker was probed after endpoint lookup failed'; cat "$DOCKER_CALLS"; exit 1; }
grep -qi 'endpoint.*unresolved\|unresolved.*endpoint' "$TMP/systemctl-failed.err" || {
  echo 'FAIL: missing explicit unresolved-endpoint diagnostic'; cat "$TMP/systemctl-failed.err"; exit 1;
}
echo 'PASS: failed systemctl lookup is UNVERIFIED and issues no docker probe'

# systemctl may prove the service unit is missing. Keep container state unknown
# and skip Docker, while retaining a distinct internal state for the verdict.
set +e
missing_unit_state="$(run_case '' 0 linux-host not-found 2>"$TMP/systemd-unit-missing.err")"
missing_unit_rc=$?
set -e
[ "$missing_unit_rc" -eq 0 ] || { echo "FAIL: missing unit lookup aborted probe (rc=$missing_unit_rc)"; exit 1; }
[ "$missing_unit_state" = SERVICE_MISSING ] || { echo "FAIL: missing systemd unit was not distinguished from an unknown endpoint, got $missing_unit_state"; exit 1; }
[ ! -s "$DOCKER_CALLS" ] || { echo 'FAIL: Docker was probed when systemd unit was not loaded'; cat "$DOCKER_CALLS"; exit 1; }
echo 'PASS: systemd LoadState=not-found preserves unknown container state without a Docker probe'

: > "$DOCKER_CALLS"
malformed_state="$(run_case 'DOCKER_HOST_OVERRIDE="unterminated' 0 linux-host 2>"$TMP/malformed.err")"
[ "$malformed_state" = UNVERIFIED ] || { echo "FAIL: malformed unit Environment should be UNVERIFIED, got $malformed_state"; exit 1; }
[ ! -s "$DOCKER_CALLS" ] || { echo 'FAIL: malformed unit Environment issued Docker probe'; cat "$DOCKER_CALLS"; exit 1; }
grep -qi 'endpoint.*unresolved\|unresolved.*endpoint' "$TMP/malformed.err" || { echo 'FAIL: malformed unit Environment lacked unresolved diagnostic'; exit 1; }
echo 'PASS: malformed quoted Environment is UNVERIFIED without Docker probe'

# Full caller regression: unresolved endpoint and missing service stay UNVERIFIED even when a
# recent journal line would ordinarily mean a resolved, containerless slot is
# cycling. Exercise both systemctl failure and successful LoadState=not-found.
for caller_case in failed not-found; do
  : > "$DOCKER_CALLS"
  caller_out=$( (
    PATH="$TMP/bin:$PATH"; export PATH
    eval "$FUNCTIONS"
    eval "$(sed -n '/^journal_has_respawn_evidence() {/ ,/^}/p' "$ROOT/doctor-runner")"
    bad() { :; }; warn() { :; }; info() { :; }; sleep() { :; }
    fetch_respawn_log_window() { printf '%s\n' 'respawned ephemeral runner case-1'; }
    RESPAWN_EVIDENCE_WINDOW_MIN=5 SECTION10_DOWN_RESAMPLE_SECONDS=0
    RUNNER_JOB_INDEX_FILE=/dev/null STARVED_PRESENT=0 STARVE_QUEUED_COUNT=0
    if [ "$caller_case" = failed ]; then SYSTEMCTL_FAIL=1 UNIT_LOAD_STATE=loaded; else SYSTEMCTL_FAIL=0 UNIT_LOAD_STATE=not-found; fi
    export SYSTEMCTL_FAIL UNIT_LOAD_STATE
    list_slot_work case 1 linux-host linux > "$TMP/caller.out"
    declare -p LAST_UNVERIFIED_SLOTS
    declare -p LAST_SERVICE_MISSING_SLOTS
    cat "$TMP/caller.out"
  ) 2>"$TMP/caller-$caller_case.err")
  grep -Fq 'LAST_UNVERIFIED_SLOTS=([0]="case-1")' <<<"$caller_out" || { echo "FAIL: caller $caller_case did not preserve UNVERIFIED"; echo "$caller_out"; exit 1; }
  grep -Eq 'case-1 +UNVERIFIED' <<<"$caller_out" || { echo "FAIL: caller $caller_case did not print UNVERIFIED state"; echo "$caller_out"; exit 1; }
  if [ "$caller_case" = not-found ]; then
    grep -Fq 'LAST_SERVICE_MISSING_SLOTS=([0]="case-1")' <<<"$caller_out" || { echo 'FAIL: missing service did not reach the critical verdict input'; echo "$caller_out"; exit 1; }
  fi
  ! grep -Eq 'case-1 +DOWN' <<<"$caller_out" || { echo "FAIL: caller $caller_case described unknown endpoint as DOWN"; echo "$caller_out"; exit 1; }
  [ ! -s "$DOCKER_CALLS" ] || { echo "FAIL: caller $caller_case issued Docker probe"; cat "$DOCKER_CALLS"; exit 1; }
  echo "PASS: full caller preserves $caller_case unresolved slot as UNVERIFIED despite journal evidence"
done

grep -Fq 'REMOTE_ENDPOINT_UNVERIFIED=1' "$ROOT/doctor-runner" || {
  echo 'FAIL: remote UNVERIFIED slots do not mark endpoint proof unavailable'; exit 1;
}
grep -Fq '|| [ "${REMOTE_ENDPOINT_UNVERIFIED:-0}" -eq 1 ]; then' "$ROOT/doctor-runner" || {
  echo 'FAIL: unresolved remote endpoint does not force the fleet verdict inconclusive'; exit 1;
}
grep -Fq 'fleet INCONCLUSIVE:' "$ROOT/doctor-runner" || {
  echo 'FAIL: unresolved remote endpoint lacks an explicit inconclusive verdict'; exit 1;
}
if ! grep -Fq 'if [ "${REMOTE_ENDPOINT_UNVERIFIED:-0}" -eq 1 ]; then' "$ROOT/doctor-runner"; then
  echo 'FAIL: unresolved remote endpoint still reaches the live-slot count defect gate'; exit 1;
fi
grep -Fq 'live-slot count gate UNVERIFIED because remote Docker endpoint proof is unavailable' "$ROOT/doctor-runner" || {
  echo 'FAIL: the skipped live-slot count gate does not identify its missing proof'; exit 1;
}
grep -Fq '${#REMOTE_UNVERIFIED_SLOTS[@]} remote slot(s) UNVERIFIED of $FLEET_CONFIGURED_COUNT configured' "$ROOT/doctor-runner" || {
  echo 'FAIL: inconclusive fleet summary omits remote unknown slots from its configured total'; exit 1;
}
critical_exit_line=$(grep -nF 'if [ "$CRITICAL" -gt 0 ] || [ "${HOST_LIFECYCLE_CRITICAL:-0}" -gt 0 ]; then' "$ROOT/doctor-runner" | cut -d: -f1)
inconclusive_line=$(grep -nF 'if [ "${QUEUE_TAIL_UNPROVEN:-0}" -eq 1 ] || [ "${API_UNVERIFIED:-0}" -gt 0 ] || [ "${REMOTE_ENDPOINT_UNVERIFIED:-0}" -eq 1 ]; then' "$ROOT/doctor-runner" | cut -d: -f1)
[ -n "$critical_exit_line" ] && [ -n "$inconclusive_line" ] && [ "$critical_exit_line" -lt "$inconclusive_line" ] || {
  echo 'FAIL: independent critical runner failures no longer take precedence over inconclusive exit 3'; exit 1;
}

extract_verdict_block() {
  local marker="$1"
  awk -v marker="$marker" '
    index($0, marker) { copying = 1 }
    copying { print }
    copying && /^[[:space:]]*fi$/ { exit }
  ' "$ROOT/doctor-runner"
}

SERVICE_MISSING_GATE="$(extract_verdict_block 'REMOTE_SERVICE_MISSING_CRITICAL:-0')"
SERVICE_MISSING_COLLECTION_GATE="$(extract_verdict_block 'REMOTE_SERVICE_MISSING_SLOTS[@]}" -gt 0')"
SLOT_PROOF_GATE="$(extract_verdict_block 'SLOT_PROOF_CRITICAL:-0')"
CRITICAL_EXIT_GATE="$(extract_verdict_block 'HOST_LIFECYCLE_CRITICAL:-0')"
INCONCLUSIVE_EXIT_GATE="$(extract_verdict_block 'QUEUE_TAIL_UNPROVEN:-0}" -eq 1 ] || [ "${API_UNVERIFIED:-0}" -gt 0 ] || [ "${REMOTE_ENDPOINT_UNVERIFIED:-0}" -eq 1 ]; then')"
[ -n "$SERVICE_MISSING_GATE" ] && [ -n "$SERVICE_MISSING_COLLECTION_GATE" ] && [ -n "$SLOT_PROOF_GATE" ] \
  && [ -n "$CRITICAL_EXIT_GATE" ] && [ -n "$INCONCLUSIVE_EXIT_GATE" ] || {
  echo 'FAIL: could not extract the live service-missing and verdict gates'; exit 1;
}
SLOT_CLASSIFICATION_GATE="$(awk '
  /SLOT_PROOF_CRITICAL=0/ { copying = 1 }
  copying && /# --- F4\. EXPLICIT-WORK INVENTORY/ { exit }
  copying { print }
' "$ROOT/doctor-runner")"
[ -n "$SLOT_CLASSIFICATION_GATE" ] || { echo 'FAIL: could not extract the live per-slot DOWN/starvation classification'; exit 1; }

run_verdict_case() (
  local name="$1" missing_service="$2" slot_condition="$3"
  CRITICAL=0 HOST_LIFECYCLE_CRITICAL=0
  REMOTE_SERVICE_MISSING_CRITICAL=0 SLOT_PROOF_CRITICAL=0
  DOWN_SLOTS=() IDLE_SLOTS=() EXECUTING_SLOTS=() CYCLING_SLOTS=()
  STARVED_PRESENT=0 STARVE_QUEUED_COUNT=0 STARVE_OLDEST_MIN=0 IDLE_STARVED_THRESHOLD_MIN=5
  if [ "$slot_condition" = down ]; then
    DOWN_SLOTS=(ez-runner-c-3)
  elif [ "$slot_condition" = starved ]; then
    IDLE_SLOTS=(ez-runner-c-4)
    STARVED_PRESENT=1 STARVE_QUEUED_COUNT=2 STARVE_OLDEST_MIN=8
  fi
  REMOTE_HOST=linux-host REMOTE_LABEL='linux (linux-host)' PLATFORM=linux
  REMOTE_ENDPOINT_UNVERIFIED=1 QUEUE_TAIL_UNPROVEN=0 API_UNVERIFIED=0
  REMOTE_EXECUTING_SLOTS=() REMOTE_IDLE_SLOTS=() REMOTE_CYCLING_SLOTS=() REMOTE_DOWN_SLOTS=()
  REMOTE_UNVERIFIED_SLOTS=(ez-runner-c-1 ez-runner-c-2)
  REMOTE_SERVICE_MISSING_SLOTS=()
  LAST_SERVICE_MISSING_SLOTS=()
  if [ "$missing_service" -eq 1 ]; then
    LAST_SERVICE_MISSING_SLOTS=(ez-runner-c-1)
  fi
  FLEET_CONFIGURED_COUNT=24
  VERDICT_EXECUTING=20 VERDICT_IDLE_OK=0 VERDICT_DOWN=0 VERDICT_CONFIGURED=20
  ONLINE=20 TOTAL=24 BUSY=20 CONTAINER_COUNT=20 LOOP_FAILS=0
  bad() { printf '[BAD] %s\n' "$*"; }
  warn() { printf '[WARN] %s\n' "$*"; }
  info() { :; }
  ok() { :; }
  emit_failure_remediation() { :; }
  eval "$SLOT_CLASSIFICATION_GATE"
  REMOTE_SERVICE_MISSING_SLOTS=("${LAST_SERVICE_MISSING_SLOTS[@]}")
  eval "$SERVICE_MISSING_COLLECTION_GATE"
  eval "$SERVICE_MISSING_GATE"
  eval "$SLOT_PROOF_GATE"
  eval "$CRITICAL_EXIT_GATE"
  eval "$INCONCLUSIVE_EXIT_GATE"
)

assert_verdict_exit() {
  local name="$1" missing_service="$2" slot_condition="$3" expected_rc="$4"
  local output rc
  set +e
  output="$(run_verdict_case "$name" "$missing_service" "$slot_condition")"
  rc=$?
  set -e
  [ "$rc" -eq "$expected_rc" ] || {
    echo "FAIL: $name verdict exit was $rc, expected $expected_rc"; echo "$output"; exit 1;
  }
  echo "PASS: $name verdict exits $rc"
  printf '%s\n' "$output"
}

missing_service_verdict="$(assert_verdict_exit missing-service 1 none 1)"
grep -Fq 'remote ezgha.service is definitively missing' <<<"$missing_service_verdict" || {
  echo 'FAIL: missing service did not emit its definitive critical'; exit 1;
}
unknown_endpoint_verdict="$(assert_verdict_exit endpoint-unknown 0 none 3)"
grep -Fq '2 remote slot(s) UNVERIFIED of 24 configured' <<<"$unknown_endpoint_verdict" || {
  echo 'FAIL: endpoint-only proof gap omitted unknown slots from the full fleet total'; exit 1;
}
down_verdict="$(assert_verdict_exit proven-down 0 down 1)"
grep -Fq 'per-slot execution-proof gate FAILED' <<<"$down_verdict" || {
  echo 'FAIL: a proven DOWN critical did not remain higher priority than endpoint uncertainty'; exit 1;
}
starved_verdict="$(assert_verdict_exit proven-starvation 0 starved 1)"
grep -Fq 'per-slot execution-proof gate FAILED' <<<"$starved_verdict" || {
  echo 'FAIL: a proven IDLE-STARVED critical did not remain higher priority than endpoint uncertainty'; exit 1;
}
echo 'PASS: definitive missing service exits 1, endpoint-only uncertainty exits 3, proven slot defects exit 1'
echo 'PASS: unresolved remote endpoint forces an explicit inconclusive fleet verdict'

# A loaded unit with a known endpoint and no container can still be cycling
# when the daemon has recent evidence for this exact slot.
: > "$DOCKER_CALLS"
resolved_out=$( (
  PATH="$TMP/bin:$PATH"; export PATH
  eval "$FUNCTIONS"
  eval "$(sed -n '/^journal_has_respawn_evidence() {/ ,/^}/p' "$ROOT/doctor-runner")"
  bad() { :; }; info() { :; }; sleep() { :; }
  fetch_respawn_log_window() { printf '%s\n' 'respawned ephemeral runner case-1'; }
  RESPAWN_EVIDENCE_WINDOW_MIN=5 SECTION10_DOWN_RESAMPLE_SECONDS=0
  RUNNER_JOB_INDEX_FILE=/dev/null STARVED_PRESENT=0 STARVE_QUEUED_COUNT=0
  export SYSTEMCTL_FAIL=0 UNIT_LOAD_STATE=loaded UNIT_ENV='' DOCKER_INSPECT_RUNNING=false
  list_slot_work case 1 linux-host linux
  declare -p LAST_CYCLING_SLOTS
))
grep -Fq 'LAST_CYCLING_SLOTS=([0]="case-1")' <<<"$resolved_out" || { echo 'FAIL: resolved containerless slot lost CYCLING evidence'; echo "$resolved_out"; exit 1; }
[ -s "$DOCKER_CALLS" ] || { echo 'FAIL: resolved containerless slot was not probed'; exit 1; }
echo 'PASS: resolved containerless slot remains CYCLING with recent journal evidence'

# Keep the established macOS launchd endpoint behavior.
mac_result="$(run_case '' 0 mac-host 2>"$TMP/mac.err")"
[ "$mac_result" = EXECUTING ] || { echo "FAIL: macOS probe state was $mac_result"; exit 1; }
grep -Fq 'unix:///Users/test/.colima/default/docker.sock|inspect -f {{.State.Running}} case-slot' "$DOCKER_CALLS" || {
  echo 'FAIL: macOS launchd endpoint changed'; cat "$DOCKER_CALLS"; exit 1;
}
echo 'PASS: macOS launchd endpoint preserved'
