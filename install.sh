#!/usr/bin/env bash
# install.sh — install ez-gh-actions (ezgha) and, optionally, its user service.
# Idempotent, no sudo. Re-run any time to upgrade the binary.
#   ./install.sh                  install / upgrade ezgha
#   ./install.sh --uninstall      remove ezgha + its user service (config left in place)
#   ./install.sh --dev            bypass production git-state checks (local development)
# Flags compose, e.g.: ./install.sh --dev
set -euo pipefail

REPO_URL="https://github.com/jleechanorg/ez-gh-actions"
CRATE="ez-gh-actions"
BIN="ezgha"

ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1" >&2; }
warn() { printf '  \033[33m⚠\033[0m %s\n' "$1" >&2; }
info() { printf '\033[1m%s\033[0m\n' "$1"; }

# Retired units may remain loaded after their files disappear. Attempt both
# shutdown operations independently, then require known-safe runtime states
# for both units before their artifacts are removed.
retire_user_units() {
  local label="$1" timer="$2" service="$3" unit state state_rc enabled_state enabled_rc unsafe=0
  systemctl --user disable --now "${timer}" 2>/dev/null || true
  systemctl --user stop "${service}" 2>/dev/null || true
  enabled_rc=0
  enabled_state=$(systemctl --user is-enabled "${timer}" 2>&1) || enabled_rc=$?
  case "${enabled_state}" in
    enabled|enabled-runtime)
      bad "refusing to remove ${label} files: ${timer} is-enabled rc=${enabled_rc}, output=${enabled_state}"
      unsafe=1
      ;;
    not-found|"Failed to get unit file state for "*": No such file or directory") ;;
    disabled|masked|masked-runtime|linked|linked-runtime|static|indirect|generated|alias|transient) ;;
    *)
      bad "refusing to remove ${label} files: could not determine ${timer} enabled state rc=${enabled_rc}, output=${enabled_state:-<unavailable>}"
      unsafe=1
      ;;
  esac
  for unit in "${timer}" "${service}"; do
    state_rc=0
    state=$(systemctl --user is-active "${unit}" 2>&1) || state_rc=$?
    case "${state}" in
      inactive|failed|not-found) ;;
      *)
        bad "refusing to remove ${label} files: ${unit} is-active rc=${state_rc}, output=${state:-<unavailable>}"
        unsafe=1
        ;;
    esac
  done
  [ "${unsafe}" -eq 0 ]
}

SCRIPT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

uninstall() {
  info "Uninstalling ${BIN}"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user disable --now ezgha.service 2>/dev/null || true
    # This oneshot is enabled under lima-vm@colima.service and reapplies
    # runtime QEMU limits whenever Colima starts. Remove its enablement and
    # unit on uninstall so ezgha leaves no host-control policy behind.
    systemctl --user disable --now lima-vm-cpu-ceiling.service 2>/dev/null || true
    rm -f "${HOME}/.config/systemd/user/ezgha.service" \
          "${HOME}/.config/systemd/user/lima-vm-cpu-ceiling.service"
    systemctl --user daemon-reload 2>/dev/null || true
    ok "systemd --user service removed"
  fi
  if [ "$(uname -s)" = "Darwin" ]; then
    plist="${HOME}/Library/LaunchAgents/org.jleechanorg.ezgha.plist"
    launchctl unload "${plist}" 2>/dev/null || true
    rm -f "${plist}"
    ok "launchd agent removed"
  fi

  # Auxiliary units (token-refresh / queue-reaper / watchdog / dashboard /
  # colima-trim) — installed
  # further below in the main flow as ezgha-<name>.timer+.service on Linux
  # and org.jleechanorg.ezgha-<name>.plist on macOS, all pointed at scripts
  # in ~/.local/libexec/ezgha. Uninstall previously disabled only the main
  # service + plist, then rm -rf'd libexec — leaving these jobs still
  # scheduled against a now-deleted script. That is exactly the dead-path-
  # scheduled-job incident class from 2026-07-09 (codex adversarial review
  # 2026-07-10, P1: recreated by an uninstall that doesn't tear these down
  # FIRST). Every removal below is best-effort (|| true) so a missing
  # unit/plist never aborts the uninstall.
  # Every launchd agent this installer can create must be listed here: uninstall
  # unloads each before removing ~/.local/libexec/ezgha, so an omitted name leaves
  # a loaded hourly job pointing at a deleted script (the dead-path class this
  # file already documents above).
  AUX_NAMES="token-refresh queue-reaper queue-trimmer watchdog runner-dashboard colima-trim mission-output-cleanup ios-release-cleanup cache-warm"
  if command -v systemctl >/dev/null 2>&1; then
    for aux in ${AUX_NAMES}; do
      systemctl --user disable --now "ezgha-${aux}.timer" 2>/dev/null || true
      rm -f "${HOME}/.config/systemd/user/ezgha-${aux}.timer" \
            "${HOME}/.config/systemd/user/ezgha-${aux}.service"
      ok "systemd --user aux unit removed: ezgha-${aux}"
    done
    systemctl --user daemon-reload 2>/dev/null || true
  fi

  # Restore agent CLI entry points that were replaced by scoped wrappers.
  # Backups live under libexec so uninstall must restore them before removing
  # that directory.
  for agent in codex claude gemini cursor aider cody; do
    wrapper="${HOME}/.local/bin/${agent}"
    backup="${HOME}/.local/libexec/ezgha/wrapper-backups/${agent}"
    if [ -f "${wrapper}" ] && grep -q '^# ezgha-agent-wrapper$' "${wrapper}"; then
      rm -f "${wrapper}"
      if [ -e "${backup}" ] || [ -L "${backup}" ]; then
        mv "${backup}" "${wrapper}"
      fi
    fi
  done
  for unit in agent-scope-reaper.timer psi-oom-watcher.timer; do
    systemctl --user disable --now "${unit}" 2>/dev/null || true
  done
  rm -f "${HOME}/.config/systemd/user/agent-scope-reaper.service" \
        "${HOME}/.config/systemd/user/agent-scope-reaper.timer" \
        "${HOME}/.config/systemd/user/psi-oom-watcher.service" \
        "${HOME}/.config/systemd/user/psi-oom-watcher.timer" \
        "${HOME}/.config/systemd/user/app-lima-vm.slice" \
        "${HOME}/.config/systemd/user/agents.slice" \
        "${HOME}/.config/systemd/user/automation.slice"
  rm -f "${HOME}/.config/systemd/user/ao-daemon.service.d/20-automation-slice.conf" \
        "${HOME}/.config/systemd/user/ao-orchestrator.service.d/20-automation-slice.conf" \
        "${HOME}/.config/systemd/user/ai.dark-factory.daemon.service.d/20-automation-slice.conf" \
        "${HOME}/.config/systemd/user/lima-vm@colima.service.d/99-memory-ceiling.conf" \
        "${HOME}/.config/systemd/user/lima-vm@colima.service.d/10-guest-memory-admission.conf" \
        "${HOME}/.config/systemd/user/lima-vm-cpu-ceiling.service.d/10-guest-memory-admission.conf"
  rm -f "${HOME}/.local/bin/watchdog-load-repair.sh"
  # Remove only the persistent guest unit. Do not stop the active slice here:
  # existing runner containers may still be attached while uninstall drains.
  if command -v limactl >/dev/null 2>&1; then
    if limactl shell colima -- sudo -n rm -f /etc/systemd/system/actions.slice >/dev/null 2>&1; then
      limactl shell colima -- sudo -n systemctl daemon-reload >/dev/null 2>&1 || true
    else
      warn "could not remove persistent Colima guest actions.slice"
    fi
  fi
  systemctl --user daemon-reload 2>/dev/null || true
  if [ "$(uname -s)" = "Darwin" ]; then
    for aux in ${AUX_NAMES}; do
      aux_plist="${HOME}/Library/LaunchAgents/org.jleechanorg.ezgha-${aux}.plist"
      launchctl unload "${aux_plist}" 2>/dev/null || true
      rm -f "${aux_plist}"
      ok "launchd aux agent removed: org.jleechanorg.ezgha-${aux}"
    done
    # Legacy interim reaper (superseded by the repo-declared queue-reaper
    # unit above, see the install-time legacy-agent cleanup loop further
    # down) — clear it too so a full uninstall leaves nothing scheduled.
    stopgap_plist="${HOME}/Library/LaunchAgents/org.jleechanorg.ezgha-queue-reaper-stopgap.plist"
    launchctl unload "${stopgap_plist}" 2>/dev/null || true
    rm -f "${stopgap_plist}"
  fi

  if command -v cargo >/dev/null 2>&1 && cargo uninstall "${CRATE}" 2>/dev/null; then
    ok "cargo uninstall ${CRATE}"
  else
    ok "${CRATE} not installed via cargo (nothing to remove)"
  fi
  rm -rf "${HOME}/.local/libexec/ezgha"
  ok "stable script install dir removed: ${HOME}/.local/libexec/ezgha"
  info "Config left in place: ${XDG_CONFIG_HOME:-${HOME}/.config}/ezgha/"
  exit 0
}

DEV_MODE=0
for arg in "$@"; do
  case "${arg}" in
    --uninstall|-u)
      uninstall
      ;;
    --dev|-d)
      DEV_MODE=1
      ;;
    --with-watchdog|--without-watchdog)
      : # deprecated / removed flags
      ;;
    *)
      : # ignore unrecognized args (back-compat with prior permissive parsing)
      ;;
  esac
done

# ── Self-outage guard (AGENTS.md: Self-Outage Prevention Principle) ───────────
# This script stops and reinstalls ezgha.service partway through. Under `set -e`
# any later failure used to exit with the fleet still stopped. Observed
# 2026-10-29: an install run started from another host stopped ezgha.service at
# 20:20:39 and the daemon stayed inactive for ~3 hours, draining all 20
# ephemeral runners to zero — each runner exits after one job and only the
# daemon respawns them, so a stopped daemon reads as a silently empty fleet.
# Restore the pre-deploy runtime state whenever a non-uninstall run exits
# non-zero. `--uninstall` exits from inside the loop above, before this point.
EZGHA_SERVICE_WAS_ACTIVE=0
if command -v systemctl >/dev/null 2>&1 \
   && systemctl --user is-active ezgha.service >/dev/null 2>&1; then
  EZGHA_SERVICE_WAS_ACTIVE=1
fi
restore_service_after_failed_deploy() {
  local rc=$?
  if [ "${rc}" -ne 0 ] && [ "${EZGHA_SERVICE_WAS_ACTIVE:-0}" -eq 1 ] \
     && ! systemctl --user is-active ezgha.service >/dev/null 2>&1; then
    printf '  \033[33m⚠\033[0m deploy exited rc=%s with ezgha.service stopped; restoring pre-deploy runtime state\n' "${rc}" >&2
    systemctl --user start ezgha.service 2>/dev/null || true
  fi
}
trap restore_service_after_failed_deploy EXIT

# ── Acquire deploy lock ───────────────────────────────────────────────────────
CONFIG_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/ezgha"
mkdir -p "${CONFIG_DIR}"
CONFIG_PATH="${CONFIG_DIR}/config.toml"

# Host containment has a bounded profile selector. The selected Linux profile is
# read only after Docker is classified as native host Docker, so VM-contained
# daemons do not need a host containment profile. A missing config is the
# first-install case and uses the current default of 14; a present config must
# explicitly contain a valid bounded runner.count so rollback cannot be hidden.
read_config_runner_count() {
  local config_path="$1"
  if [ ! -f "${config_path}" ]; then
    printf '14\n'
    return 0
  fi
  python3 - "${config_path}" <<'PYCFG'
import sys

path = sys.argv[1]
try:
    try:
        import tomllib
        with open(path, "rb") as handle:
            data = tomllib.load(handle)
    except ModuleNotFoundError:
        import toml
        data = toml.load(path)
except (ImportError, ModuleNotFoundError, OSError, TypeError, ValueError):
    print("invalid")
    raise SystemExit(0)
runner = data.get("runner")
if not isinstance(runner, dict) or "count" not in runner:
    print("invalid")
else:
    value = runner["count"]
    if isinstance(value, bool) or not isinstance(value, int):
        print("invalid")
    else:
        print(value)
PYCFG
}

RUNNER_COUNT=20

LOCK_FILE="${CONFIG_DIR}/deploy.lock"

exec 9>"${LOCK_FILE}"
info "Acquiring single-owner deploy lock..."
if ! flock -n 9; then
  # Fingerprint 3: a dead PID is holding flock on the lockfile. Visible
  # as colima NOT running but lsof still reporting a `${LOCK_FILE}`
  # holder whose PID is not our own. Live repro 2026-07-26: a dead
  # `colima 97852` process held FD 9w on the lockfile, blocking every
  # install.sh invocation. Main session cleared the lock; the dead
  # colima left it behind. Recovery: kill the lockholder (TERM, then
  # KILL), drop the lockfile, then re-acquire — if any other deploy is
  # genuinely running, the second flock will still fail and we exit.
  local_lockholder_pids="$(lsof -t "${LOCK_FILE}" 2>/dev/null | grep -v "^${$}$" || true)"
  if [ -n "${local_lockholder_pids}" ]; then
    warn "Deploy lock held by dead PID(s) ${local_lockholder_pids}; clearing"
    # Use shell-agnostic kill (no `kill` builtin assumptions) — `lsof -ti`
    # leaves only PIDs, xargs -r handles the empty case. pidonly-via-lsof
    # means we don't need to parse lsof's human output.
    echo "${local_lockholder_pids}" | xargs -r kill -TERM 2>/dev/null || true
    sleep 2
    echo "${local_lockholder_pids}" | xargs -r kill -KILL 2>/dev/null || true
    rm -f "${LOCK_FILE}"
    # Re-open and retry exactly once; if a live deploy is genuinely
    # running, the second flock -n will fail and we exit cleanly.
    exec 9>"${LOCK_FILE}"
    if flock -n 9; then
      ok "Deploy lock acquired after clearing dead holder"
    else
      bad "Another deploy or installation is currently in progress (unable to acquire lock on ${LOCK_FILE} after clearing dead holder)."
      exit 1
    fi
  else
    bad "Another deploy or installation is currently in progress (unable to acquire lock on ${LOCK_FILE})."
    exit 1
  fi
else
  ok "Deploy lock acquired"
fi

# ── Validate Git state for production ─────────────────────────────────────────
if [ "${DEV_MODE}" -eq 0 ]; then
  info "Validating repository state for production deployment"
  
  # 1. Must be on main branch
  current_branch=$(git branch --show-current 2>/dev/null || echo "detached")
  if [ "${current_branch}" != "main" ]; then
    bad "Cannot deploy from branch '${current_branch}'. Production deploys must be from 'main'."
    bad "Use './install.sh --dev' to bypass this check for local development."
    exit 1
  fi
  ok "On branch main"

  # 2. Must not have uncommitted changes
  uncommitted=$(git status --porcelain 2>/dev/null | grep -vE 'docs/observe|docs/goals|goals/|.beads/' || true)
  if [ -n "${uncommitted}" ]; then
    bad "Cannot deploy with local uncommitted changes outside allowed directories:\n${uncommitted}"
    bad "Use './install.sh --dev' to bypass this check for local development."
    exit 1
  fi
  ok "Working directory clean"

  # 3. Must be up to date with origin/main
  info "Fetching origin main..."
  git fetch origin main >/dev/null 2>&1 || true
  local_sha=$(git rev-parse HEAD)
  remote_sha=$(git rev-parse origin/main 2>/dev/null || echo "")
  if [ -n "${remote_sha}" ] && [ "${local_sha}" != "${remote_sha}" ]; then
    bad "Local main branch is out of sync with origin/main (local: ${local_sha}, remote: ${remote_sha})."
    bad "Please pull the latest changes first."
    exit 1
  fi
  ok "Up to date with origin/main"
fi

info "Checking prerequisites"
missing=0

if command -v git >/dev/null 2>&1; then
  ok "git"
else
  bad "git not found — install it (https://git-scm.com/downloads)"
  missing=1
fi

if command -v cargo >/dev/null 2>&1 && command -v rustc >/dev/null 2>&1; then
  ok "cargo / rustc ($(rustc --version 2>/dev/null | awk '{print $2}'))"
else
  bad "cargo/rustc not found — install Rust from https://rustup.rs then re-open your shell"
  missing=1
fi

if command -v docker >/dev/null 2>&1; then
  ok "docker CLI"
else
  bad "docker not found — install Docker, or Colima/Lima for a VM-backed daemon (https://docs.docker.com/get-docker)"
  missing=1
fi

# ── Self-contained docker socket detection ──────────────────────────────────
# /var/run/docker.sock may be a stale symlink to a non-existent path
# (typical after switching from Docker Desktop to Colima on macOS, or
# when a fresh machine has only Colima installed and never had Docker
# Desktop). ezgha queries the docker daemon via DOCKER_HOST; if the
# socket is not at /var/run/docker.sock, the launchd service / systemd
# unit must include the real socket path as DOCKER_HOST.
# See session 2026-07-13 investigation: c-runner registration was
# briefly thought broken when the symlink target didn't exist; the
# actual cause was that the colima socket had been substituted but the
# plist/unit still pointed at /var/run/docker.sock.
#
# Idempotent Colima start + stale-VZ recovery (added 2026-07-26, root
# cause: when a prior `colima stop --force` aborts or the host reboots
# while the VZ disk was attached, subsequent `colima start` fails with
# "failed to run attach disk colima, in use by instance colima" because
# the basedisk/diffdisk files are still on disk under
# ~/.colima/_lima/colima/ but no live limactl instance record exists.
# The clean fix is to remove the stale _lima/ directory, recreate via
# `colima start`, and re-install the fstrim override below. A plain
# `colima restart` does NOT clear this state. Idempotent: a healthy VM
# is left untouched, only the stale-disk error path triggers cleanup.
#
# The fingerprint check covers two failure shapes observed in the wild:
#   1. ha.stderr.log literally contains "in use by instance" (the
#      post-aborted-boot case)
#   2. colima list says Stopped AND ~/.colima/_lima/colima/ is missing
#      or has no ha.sock — same root cause, the _lima dir was wiped
#      by hand or by another tool, but a stale 'colima' instance record
#      is still registered with limactl.
is_socket_alive() {
  # Returns 0 if $1 is a unix socket that responds to docker ping; non-zero otherwise.
  local sock="$1"
  [ -S "$sock" ] || return 1
  env -u DOCKER_CONTEXT DOCKER_HOST="unix://$sock" docker version >/dev/null 2>&1
}

ensure_colima_docker_daemon() {
  # Only relevant on macOS where Colima is the docker host.
  [ "$(uname -s)" = "Darwin" ] || return 0
  command -v colima >/dev/null 2>&1 || return 0
  command -v limactl >/dev/null 2>&1 || return 0

  # If the docker socket is already healthy, do nothing.
  local colima_sock="${HOME}/.colima/default/docker.sock"
  if is_socket_alive "$colima_sock" 2>/dev/null; then
    return 0
  fi

  # Cheap path: try a plain colima start first.
  if colima start 2>/dev/null && is_socket_alive "$colima_sock"; then
    return 0
  fi

  # Stale-VZ recovery — fingerprint 1: literal "in use by instance" in
  # the prior boot log.
  local lima_dir="${HOME}/.colima/_lima/colima"
  local ha_log="${lima_dir}/ha.stderr.log"
  local stale_vz=0
  if [ -f "$ha_log" ] && grep -q "in use by instance" "$ha_log" 2>/dev/null; then
    stale_vz=1
  fi
  # Fingerprint 2: colima list says Stopped AND the _lima/ dir is gone
  # or the hostagent socket is missing (same root cause: the
  # limactl-side state is desynced from the on-disk profile).
  if [ "$stale_vz" -eq 0 ]; then
    if colima list 2>/dev/null | grep -q "Stopped" && [ ! -S "${lima_dir}/ha.sock" ]; then
      stale_vz=1
    fi
  fi

  if [ "$stale_vz" -eq 1 ]; then
    warn "Colima VM in stale VZ state; clearing ${lima_dir} and recreating"
    # Use limactl first (safer — only removes the instance record if it
    # somehow exists), then rm the _lima/ profile dir for the clean fix.
    limactl delete --force colima >/dev/null 2>&1 || true
    rm -rf "${lima_dir}"
    if colima start && is_socket_alive "$colima_sock"; then
      ok "Colima VM recreated after stale-VZ recovery"
      return 0
    fi
    # If we hit the stale-VZ branch but the recreate still failed, fall
    # through to the generic error path below (no nested bad-message).
  fi

  return 1
}
ensure_colima_docker_daemon || true
DOCKER_HOST_OVERRIDE=""
# Resolve the Docker endpoint selected by the current shell into the explicit
# value persisted for the service and reused by every build and runner mutation.
# The host-mode helper owns endpoint precedence and validates the selected owner.
DOCKER_CTX_HOST="$("${SCRIPT_DIR}/scripts/host/docker-host-mode.sh" --print-endpoint)" \
  || { bad "cannot resolve selected Docker endpoint"; exit 1; }
# Strategy 2: probe colima's default location
DOCKER_COLIMA_SOCK="${HOME}/.colima/default/docker.sock"
# Strategy 3: probe docker desktop's socket
DOCKER_DESKTOP_SOCK="${HOME}/.docker/run/docker.sock"
DOCKER_DEFAULT_SOCK="/var/run/docker.sock"

if [ -n "$DOCKER_CTX_HOST" ] && [ "$DOCKER_CTX_HOST" != "unix://$DOCKER_DEFAULT_SOCK" ]; then
  # Active docker context already points at a non-default socket — export it
  # so launchd plist / systemd unit can persist it.
  DOCKER_HOST_OVERRIDE="$DOCKER_CTX_HOST"
  info "docker context already overrides default socket: ${DOCKER_CTX_HOST}"
elif is_socket_alive "$DOCKER_COLIMA_SOCK" && [ ! -e "$DOCKER_DEFAULT_SOCK" ]; then
  # Colima is reachable, default symlink is broken/missing — surface the colima
  # socket to ezgha so the service can find docker.
  DOCKER_HOST_OVERRIDE="unix://$DOCKER_COLIMA_SOCK"
  info "colima socket detected at ${DOCKER_COLIMA_SOCK}; setting DOCKER_HOST so launchd/systemd can find the daemon"
elif is_socket_alive "$DOCKER_DESKTOP_SOCK" && [ ! -e "$DOCKER_DEFAULT_SOCK" ]; then
  DOCKER_HOST_OVERRIDE="unix://$DOCKER_DESKTOP_SOCK"
  info "docker-desktop socket detected at ${DOCKER_DESKTOP_SOCK}; setting DOCKER_HOST"
fi
export DOCKER_HOST_OVERRIDE

if command -v docker >/dev/null 2>&1; then
  if [ -n "${DOCKER_HOST_OVERRIDE}" ] && env -u DOCKER_CONTEXT DOCKER_HOST="${DOCKER_HOST_OVERRIDE}" docker version >/dev/null 2>&1; then
    ok "docker daemon reachable via ${DOCKER_HOST_OVERRIDE}"
  elif [ -z "${DOCKER_HOST_OVERRIDE}" ] && docker version >/dev/null 2>&1; then
    ok "docker daemon reachable"
  else
    bad "docker CLI found but daemon unreachable — start it (Colima/Lima/Docker Desktop) and check 'docker context ls'"
    missing=1
  fi
fi

if command -v gh >/dev/null 2>&1; then
  if gh auth status >/dev/null 2>&1; then
    ok "gh CLI authenticated"
  else
    bad "gh CLI found but not authenticated — run 'gh auth login'"
    missing=1
  fi
else
  bad "gh CLI not found — install from https://cli.github.com then run 'gh auth login'"
  missing=1
fi

if [ "${missing}" -ne 0 ]; then
  bad "Fix the items above, then re-run ./install.sh"
  exit 1
fi

# ── Run pre-deployment tests ───────────────────────────────────────────────
info "Running unit tests"
if ! cargo test >/dev/null 2>&1; then
  bad "Cargo tests failed. Deploy aborted."
  exit 1
fi
ok "All tests passed"

# A Linux daemon that shares this kernel needs the host aggregate boundary
# before replacing the binary, building an image, or starting the service.
HOST_DOCKER_MODE=0
if [ "$(uname -s)" = "Linux" ]; then
  docker_endpoint="${DOCKER_HOST_OVERRIDE:-unix://${DOCKER_DEFAULT_SOCK}}"
  docker_mode="$("${SCRIPT_DIR}/scripts/host/docker-host-mode.sh" "${docker_endpoint}")"     || { bad "cannot classify selected Docker endpoint"; exit 1; }
  if [ "${docker_mode}" = host-docker ]; then
    HOST_DOCKER_MODE=1
    # The guest-admission drop-ins run under systemd's minimal PATH, so bind
    # them to the same absolute limactl this installer uses for admission.
    LIMACTL_BIN="$(command -v limactl || true)"
    case "${LIMACTL_BIN}" in
      /*) ;;
      *) bad "host-docker guest admission requires limactl on PATH"; exit 1 ;;
    esac
    case "${LIMACTL_BIN}" in
      *[[:space:]%\\\"\|]*) bad "limactl path is not safe for a systemd drop-in: ${LIMACTL_BIN}"; exit 1 ;;
    esac
    export LIMACTL="${LIMACTL_BIN}"
    RUNNER_COUNT="$(read_config_runner_count "${CONFIG_PATH}")" || {
      bad "could not read runner.count from ${CONFIG_PATH}"
      exit 1
    }
    case "${RUNNER_COUNT}" in
      10|14|20) ;;
      *)
        bad "runner.count must be 10, 14, or 20 on Linux (got ${RUNNER_COUNT})"
        exit 1
        ;;
    esac
    # Host Docker keeps runners under actions.slice and sets the Colima guest
    # to an 8GiB allocation. lima-vm@colima starts from this lima.yaml; the
    # 10G QEMU ceiling remains refused until the running guest matches.
    lima_yaml="${LIMA_YAML:-$("${SCRIPT_DIR}/scripts/host/lima-guest-memory-check.sh" --print-yaml)}" || {
      bad "cannot resolve the active Lima instance configuration"; exit 1;
    }
    if [ -n "${lima_yaml}" ] && [ ! -f "${lima_yaml}" ]; then
      bad "active Lima configuration is missing: ${lima_yaml}"; exit 1
    fi
    if [ -n "${lima_yaml}" ] && ! grep -qx 'memory: "8GiB"' "${lima_yaml}"; then
      if grep -q '^memory:' "${lima_yaml}"; then
        sed -i 's/^memory: .*/memory: "8GiB"/' "${lima_yaml}"
      else
        printf 'memory: "8GiB"\n' >> "${lima_yaml}"
      fi
      warn "colima guest memory set to 8GiB in ${lima_yaml}; it takes effect after one VM restart"
    fi
    HOST_CONTROL_DIR="${HOME}/.local/libexec/ezgha"
    HOST_POLICY_DIR="${HOST_CONTROL_DIR}/host-containment-policy"
    mkdir -p "${HOST_CONTROL_DIR}" \
      "${HOST_POLICY_DIR}/systemd/host/-.slice.d" \
      "${HOST_POLICY_DIR}/systemd/host/user.slice.d" \
      "${HOST_POLICY_DIR}/systemd/host/user-.slice.d" \
      "${HOST_POLICY_DIR}/systemd/host/user@.service.d" \
      "${HOST_POLICY_DIR}/systemd/user/app.slice.d" \
      "${HOST_POLICY_DIR}/systemd/user/session.slice.d" \
      "${HOST_POLICY_DIR}/systemd/lima-vm@colima.service.d"
    install -m 0755 "${SCRIPT_DIR}/scripts/host/apply-host-containment-release1.sh" "${HOST_CONTROL_DIR}/apply-host-containment-release1.sh"
    install -m 0755 "${SCRIPT_DIR}/scripts/host/agents-slice-budget.sh" "${HOST_CONTROL_DIR}/agents-slice-budget.sh"
    install -m 0755 "${SCRIPT_DIR}/scripts/host/assert-host-containment-release1.sh" "${HOST_CONTROL_DIR}/assert-host-containment-release1.sh"
    install -m 0755 "${SCRIPT_DIR}/scripts/host/qemu-ceiling-guard.sh" "${HOST_CONTROL_DIR}/qemu-ceiling-guard.sh"
    install -m 0755 "${SCRIPT_DIR}/scripts/host/lima-guest-memory-check.sh" "${HOST_CONTROL_DIR}/lima-guest-memory-check.sh"
    mkdir -p "${HOME}/.config/systemd/user/lima-vm@colima.service.d" \
      "${HOME}/.config/systemd/user/lima-vm-cpu-ceiling.service.d"
    for guard_dir in lima-vm@colima.service.d lima-vm-cpu-ceiling.service.d; do
      guard="${HOME}/.config/systemd/user/${guard_dir}/10-guest-memory-admission.conf"
      sed -e "s|@LIMACTL@|${LIMACTL_BIN}|g" \
        "${SCRIPT_DIR}/systemd/host-docker/lima-vm@colima.service.d/10-guest-memory-admission.conf" > "${guard}"
      grep -qx "Environment=LIMACTL=${LIMACTL_BIN}" "${guard}" && ! grep -q '@[A-Z_]*@' "${guard}" \
        || { bad "could not render guest admission guard ${guard}"; exit 1; }
    done
    systemctl --user daemon-reload || { bad "could not load guest admission guards"; exit 1; }
    "${HOST_CONTROL_DIR}/lima-guest-memory-check.sh" || {
      bad "host-docker guest admission failed before host containment activation"; exit 1;
    }
    for policy in host/actions.slice host/-.slice.d/99-ezgha-containment.conf host/user.slice.d/99-ezgha-containment.conf host/user-.slice.d/99-ezgha-containment.conf host/user@.service.d/99-ezgha-containment.conf user/app.slice.d/99-ezgha-containment.conf user/session.slice.d/99-ezgha-containment.conf agents.slice automation.slice app-lima-vm.slice lima-vm@colima.service.d/99-memory-ceiling.conf lima-vm-cpu-ceiling.service; do
      install -m 0644 "${SCRIPT_DIR}/systemd/${policy}" "${HOST_POLICY_DIR}/systemd/${policy}"
    done
    if sudo -n true >/dev/null 2>&1; then
      sudo -n env "AGENTS_SLICE_MEMORY_HIGH_GIB=${AGENTS_SLICE_MEMORY_HIGH_GIB:-}" \
        "AGENTS_SLICE_MEMORY_MAX_GIB=${AGENTS_SLICE_MEMORY_MAX_GIB:-}" \
        "${HOST_CONTROL_DIR}/apply-host-containment-release1.sh" --system-phase --runner-count "${RUNNER_COUNT}"
    elif command -v pkexec >/dev/null 2>&1; then
      pkexec env "AGENTS_SLICE_MEMORY_HIGH_GIB=${AGENTS_SLICE_MEMORY_HIGH_GIB:-}" \
        "AGENTS_SLICE_MEMORY_MAX_GIB=${AGENTS_SLICE_MEMORY_MAX_GIB:-}" \
        "${HOST_CONTROL_DIR}/apply-host-containment-release1.sh" --system-phase --runner-count "${RUNNER_COUNT}"
    else
      bad "host containment root phase requires sudo or pkexec"
      exit 1
    fi
    "${HOST_CONTROL_DIR}/apply-host-containment-release1.sh" --runner-count "${RUNNER_COUNT}" || { bad "host containment user phase failed after root policy activation"; exit 1; }
    ok "host containment activated before binary replacement"
  else
    # A previous host-docker installation adds admission guards that enforce
    # its 8GiB guest contract. VM-backed mode does not use that guest
    # contract, so remove only those exact guards before installation.
    rm -f "${HOME}/.config/systemd/user/lima-vm@colima.service.d/10-guest-memory-admission.conf" \
          "${HOME}/.config/systemd/user/lima-vm-cpu-ceiling.service.d/10-guest-memory-admission.conf"
    systemctl --user daemon-reload || { bad "could not unload host-docker guest admission guards"; exit 1; }
  fi
fi

info "Installing ${BIN}"
if [ -n "${SCRIPT_DIR}" ] && [ -f "${SCRIPT_DIR}/Cargo.toml" ]; then
  cargo install --path "${SCRIPT_DIR}"
  ok "installed from local clone: ${SCRIPT_DIR}"
else
  cargo install --git "${REPO_URL}"
  ok "installed from ${REPO_URL}"
fi

# ── Build the custom runner image ──────────────────────────────────────────
# Every example config ships `image = "ezgha-runner:latest"` (bare
# ghcr.io/actions/actions-runner:latest lacks gh/jq -> exit 127 in workflows).
# The image lives only in the Docker/Colima VM's local store, never in git,
# so a fresh VM (new machine, `colima delete && colima start`, disk-pressure
# recreation) has no way to get it back except this step. Idempotent: a
# no-op rebuild of an unchanged Dockerfile.runner is a fast cache hit.
if [ -f "${SCRIPT_DIR}/Dockerfile.runner" ] && env -u DOCKER_CONTEXT DOCKER_HOST="${DOCKER_HOST_OVERRIDE:-unix://${DOCKER_DEFAULT_SOCK}}" docker version >/dev/null 2>&1; then
  info "Building ezgha-runner:latest from Dockerfile.runner"
  # DOCKER_BUILDKIT=0 (legacy builder): BuildKit's build-context network path
  # hit a reproducible "python3-venv has no installation candidate" apt
  # failure on this colima/vz setup even with --no-cache, while the legacy
  # builder and a plain `docker run ... apt-get install` both succeeded
  # immediately (bead jleechan-bl0n, 2026-07-16). Root cause not fully
  # isolated; defaulting to the legacy builder here is the proven-reliable path.
  if env -u DOCKER_CONTEXT DOCKER_HOST="${DOCKER_HOST_OVERRIDE:-unix://${DOCKER_DEFAULT_SOCK}}" DOCKER_BUILDKIT=0 \
      docker build -f "${SCRIPT_DIR}/Dockerfile.runner" -t ezgha-runner:latest "${SCRIPT_DIR}" \
      >/tmp/ezgha-runner-build.log 2>&1; then
    ok "ezgha-runner:latest built"
  else
    bad "ezgha-runner:latest build failed — see /tmp/ezgha-runner-build.log (daemon will refuse to spawn runners without this image)"
    missing=1
  fi
else
  info "Docker daemon unreachable or Dockerfile.runner missing — skipping runner image build (fix docker reachability above, then re-run ./install.sh)"
fi

if [ "${missing}" -ne 0 ]; then
  bad "Fix the items above, then re-run ./install.sh"
  exit 1
fi

CARGO_BIN="${CARGO_HOME:-${HOME}/.cargo}/bin"
case ":${PATH}:" in
  *":${CARGO_BIN}:"*) : ;;
  *)
    info "Add cargo's bin dir to your PATH:"
    printf '  export PATH="%s:$PATH"   # add to ~/.bashrc or ~/.zshrc\n' "${CARGO_BIN}"
    ;;
esac

# ── Clean up legacy com.worldarchitect.* launchd agents ───────────────────────
if [ "$(uname -s)" = "Darwin" ]; then
  info "Cleaning up legacy worldarchitect.ai launchd agents..."
  # org.jleechanorg.ezgha-queue-reaper-stopgap: 15-min interim reaper from the
  # 2026-07-07 queue-zombie incident, superseded by the repo-declared 6h
  # ezgha-queue-reaper unit installed below (bead jleechan-1aq — the drift
  # between the live 900s stopgap and the declared 21600s job).
  for label in \
    com.worldarchitect.org-runners \
    com.worldarchitect.mac-runner-disk-cleanup \
    com.worldarchitect.mac-runner-health \
    com.worldarchitect.ubuntu-runner-health \
    com.worldarchitect.runner-capacity-failover \
    com.worldarchitect.cache-integrity \
    org.jleechanorg.ezgha-queue-reaper-stopgap; do
    plist="${HOME}/Library/LaunchAgents/${label}.plist"
    if launchctl list 2>/dev/null | grep -q "${label}"; then
      launchctl unload "${plist}" 2>/dev/null || true
    fi
    if [ -f "${plist}" ]; then
      rm -f "${plist}"
      ok "Removed legacy agent plist: ${label}"
    fi
  done
fi

# ── Auto-install or restart ezgha service if config exists ────────────────────
if [ -f "${CONFIG_PATH}" ]; then
  if [ "$(uname -s)" = "Darwin" ]; then
    plist="${HOME}/Library/LaunchAgents/org.jleechanorg.ezgha.plist"
    if [ -f "${plist}" ] && launchctl list 2>/dev/null | grep -q "org.jleechanorg.ezgha"; then
      info "Regenerating launchd agent..."
    else
      info "Installing ezgha service..."
    fi
    DOCKER_HOST_OVERRIDE="${DOCKER_HOST_OVERRIDE}" "${CARGO_BIN}/${BIN}" install-service
    ok "ezgha service installed and started via launchd"
  elif command -v systemctl >/dev/null 2>&1; then
    # Linux containment is activated below before image build or service
    # lifecycle mutation. This branch deliberately records intent only.
    LINUX_SERVICE_PENDING=1
  fi
fi

if [ "${LINUX_SERVICE_PENDING:-0}" -eq 1 ]; then
  if systemctl --user is-active ezgha.service >/dev/null 2>&1; then
    info "Refreshing systemd service endpoint after containment activation..."
    DOCKER_HOST_OVERRIDE="${DOCKER_HOST_OVERRIDE}" "${CARGO_BIN}/${BIN}" install-service
    info "Restarting systemd service after containment activation..."
    systemctl --user restart ezgha.service
    ok "ezgha service restarted via systemd"
  else
    info "Installing ezgha service after containment activation..."
    "${CARGO_BIN}/${BIN}" install-service
    ok "ezgha service installed and started via systemd"
  fi
fi

# ── Install auxiliary systemd / launchd units (token-refresh, queue-reaper, dashboard, colima-trim) ─
# These auxiliary units keep the ezgha fleet observable and healthy between deploys:
#   - ezgha-token-refresh:   rotates the GitHub App installation token on a 45min timer
#                            (prevents the jleechan-wzk 401-on-key-rotation failure)
#   - ezgha-queue-reaper:    cancels stuck CI runs that exceed the 20min tail threshold
#   - runner-dashboard:      publishes aggregate fleet health from the Mac host
#   - colima-trim:           guards Colima VM disk trim to prevent runaway growth
#
# Scripts are NEVER exec'd from this repo/worktree checkout: they are copied
# (install -m 0755) to the stable user-scope location ~/.local/libexec/ezgha/
# first, and every unit/plist references ONLY that stable path via
# @SCRIPTS_DIR@ — the uv-tool-install pattern (repo is source, libexec dir is
# what runs). See bead ez-gh-actions-sa1t: a plist that pointed at a deleted
# worktree ran silently dead (207 consecutive exit-78 failures, ~41h) with no
# visible symptom because the fleet happened to stay healthy anyway.
UNIT_DIR="${SCRIPT_DIR}/systemd"
if [ -d "${UNIT_DIR}" ]; then
  HOME_DIR="${HOME}"
  SCRIPTS_DIR="${HOME_DIR}/.local/libexec/ezgha"
  mkdir -p "${SCRIPTS_DIR}" "${HOME_DIR}/.local/state/ezgha"
  chmod 0700 "${HOME_DIR}/.local/state/ezgha"
  # *.sh entry points plus *.py helpers they shell out to as siblings (e.g.
  # refresh_gh_app_token.sh -> mint_gh_app_token.py) — both must land in the
  # same flat directory so sibling-relative lookups keep working post-install.
  for script in "${SCRIPT_DIR}"/scripts/*.sh "${SCRIPT_DIR}"/scripts/*.py; do
    [ -f "${script}" ] || continue
    if [ "$(uname -s)" = "Darwin" ]; then
      case "$(basename "${script}")" in
        publish_runner_dashboard.sh|runner_dashboard_host_probe.sh|build_runner_dashboard_snapshot.py)
          continue
          ;;
      esac
    fi
    install -m 0755 "${script}" "${SCRIPTS_DIR}/$(basename "${script}")"
  done
  if [ -f "${SCRIPT_DIR}/scripts/fleet_live_dashboard_template.html" ]; then
    install -m 0644 "${SCRIPT_DIR}/scripts/fleet_live_dashboard_template.html" \
      "${SCRIPTS_DIR}/fleet_live_dashboard_template.html"
  fi
  ok "scripts installed to stable path: ${SCRIPTS_DIR}"

  if [ "$(uname -s)" = "Darwin" ]; then
    # macOS: wrap each systemd-style unit into a launchd plist
    # XML-escape a value before interpolating it into a plist <string>.
    # Without this a record containing & or < produces an INVALID plist, and the
    # installer unloads the prior agent before writing, so a bad value can leave
    # a cleaner UNLOADED (review P0).
    #
    # NOTE: bash's ${var//pat/rep} expands & in the REPLACEMENT to the matched
    # text, so "${s//</&lt;}" yields "<lt;" (verified on bash 5.3). Use sed with
    # escaped ampersands instead — the same construction the launchd template
    # installer already relies on. Escape & FIRST.
    xml_esc() {
      printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
    }

    # Read EZGHA_SUSPENSION_RECORD from an ALREADY INSTALLED plist so a
    # reinstall without the env var preserves the declaration. Empty when the
    # file or key is absent (=> fail-closed, which is the safe default).
    plist_record_of() {
      local f="$1"
      [ -f "${f}" ] || { printf ''; return 0; }
      # Prefer python3 plistlib (portable); PlistBuddy is the macOS fallback.
      # NOTE: the python body must run BEFORE any `return`, otherwise the
      # heredoc-produced value is discarded and preservation silently no-ops.
      if command -v python3 >/dev/null 2>&1; then
        python3 - "${f}" <<'PYPLIST' 2>/dev/null
import plistlib, sys
try:
    d = plistlib.load(open(sys.argv[1], "rb"))
except Exception:
    raise SystemExit
env = d.get("EnvironmentVariables") or {}
sys.stdout.write(env.get("EZGHA_SUSPENSION_RECORD", ""))
PYPLIST
        return 0
      fi
      /usr/libexec/PlistBuddy -c "Print :EnvironmentVariables:EZGHA_SUSPENSION_RECORD" "${f}" 2>/dev/null || printf ''
    }

    install_macos_plist() {
      local name="$1" interval_sec="$2" exec_path="$3" exec_args="$4"
      local plist="${HOME}/Library/LaunchAgents/org.jleechanorg.ezgha-${name}.plist"
      # Capture the EXISTING declaration BEFORE we truncate the file below.
      # install.sh overwrites ${plist} with `cat >`, so a read taken after that
      # point cannot preserve anything (this was a P0: a reinstall without the
      # env var silently cleared an acknowledged ghost set).
      local prior_record=""
      if [ -f "${plist}" ]; then
        prior_record="$(plist_record_of "${plist}")"
        launchctl unload "${plist}" 2>/dev/null || true
      fi
      mkdir -p "${HOME_DIR}/.local/state/ezgha"
      cat > "${plist}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>org.jleechanorg.ezgha-${name}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${exec_path}</string>
PLIST
      for a in ${exec_args}; do
        printf '    <string>%s</string>\n' "${a}" >> "${plist}"
      done
      cat >> "${plist}" <<PLIST
  </array>
PLIST
      # EnvironmentVariables: DOCKER_HOST when detected, and the ghost-run
      # suspension declaration for the queue agents. Both the template path
      # (launchd/install-launchagents.sh) and this path MUST emit the declaration,
      # or a routine reinstall silently reverts an acknowledged ghost set to
      # fail-closed and the cleaners go red again (code-standards review P0).
      local env_xml=""
      if [ -n "${DOCKER_HOST_OVERRIDE}" ]; then
        env_xml="    <key>DOCKER_HOST</key><string>${DOCKER_HOST_OVERRIDE}</string>"
      fi
      case "${name}" in
        queue-trimmer|queue-reaper)
          # Preserve an EXISTING declaration across reinstalls. A routine
          # ./install.sh (or a fresh-checkout reinstall) runs WITHOUT the
          # variable exported; if we simply emitted empty we would silently
          # revert an acknowledged ghost set to fail-closed and the cleaners
          # would go permanently red again. Precedence:
          #   1. EZGHA_SUSPENSION_RECORD explicitly set (incl. empty) -> declare it
          #   2. otherwise, carry over the value already in the installed plist
          #   3. otherwise, emit an explicit empty declaration
          local rec="${EZGHA_SUSPENSION_RECORD-__UNSET__}"
          if [ "${rec}" = "__UNSET__" ]; then
            # prior_record was decoded by plistlib (entities resolved), so it is
            # re-escaped on write below. That round-trip is intentional.
            rec="${prior_record}"      # captured before truncation
          fi
          env_xml="${env_xml}    <key>EZGHA_SUSPENSION_RECORD</key><string>$(xml_esc "${rec}")</string>"
          ;;
      esac
      if [ -n "${env_xml}" ]; then
        cat >> "${plist}" <<PLIST
  <key>EnvironmentVariables</key>
  <dict>
${env_xml}
  </dict>
PLIST
      fi
      cat >> "${plist}" <<PLIST
  <key>StartInterval</key><integer>${interval_sec}</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>${HOME_DIR}/.local/state/ezgha/${name}.log</string>
  <key>StandardErrorPath</key><string>${HOME_DIR}/.local/state/ezgha/${name}.log</string>
</dict></plist>
PLIST
      # Strip XML comment blocks before scanning so a template's own
      # explanatory prose (which may legitimately say "worktree") can't
      # trip this guard on itself — only <string> values are checked. See
      # the equivalent fix in launchd/install-launchagents.sh.
      local plist_scanned
      plist_scanned="$(sed '/<!--/,/-->/d' "${plist}")"
      if grep -qF "${SCRIPT_DIR}" <<<"${plist_scanned}" || grep -qi 'worktree' <<<"${plist_scanned}"; then
        bad "refusing to load ${plist}: still references the repo/worktree checkout path"
        rm -f "${plist}"
        return 1
      fi
      if ! launchctl load -w "${plist}"; then
        bad "launchctl failed to load ${plist}"
        rm -f "${plist}"
        return 1
      fi
      if ! launchctl print "gui/$(id -u)/org.jleechanorg.ezgha-${name}" >/dev/null; then
        bad "launchctl did not register org.jleechanorg.ezgha-${name}"
        launchctl unload "${plist}" 2>/dev/null || true
        rm -f "${plist}"
        return 1
      fi
      ok "macOS plist installed: ${name} (every ${interval_sec}s)"
    }
    install_macos_plist "token-refresh" "2700"  "${SCRIPTS_DIR}/refresh_gh_app_token.sh" ""
    install_macos_plist "queue-reaper"  "21600" "${SCRIPTS_DIR}/cleanup-stuck-runs.sh" "--apply"
    # 1.5h matches the launchd template and the deployed job. A reinstall must
    # NOT silently change which runs are eligible for cancellation.
    install_macos_plist "queue-trimmer" "900"   "${SCRIPTS_DIR}/trim-queued-runs.sh" "--apply --min-pr-age-hours 1.5"
    install_macos_plist "mission-output-cleanup" "3600" "${SCRIPTS_DIR}/cleanup-mission-output.sh" "--apply"
    info "runner dashboard activation deferred — install explicitly after enabling Pages (issue #82)"
    install_macos_plist "colima-trim"   "60"    "${SCRIPTS_DIR}/colima-trim-guard.sh" ""
    install_macos_plist "cache-warm"    "1800"  "${SCRIPTS_DIR}/refresh_runner_caches.sh" ""

    # Reclaims stale per-run iOS TestFlight release scratch
    # (`<scratch>/worldai-ios-release-<run>-<attempt>`) for another repository's
    # workflow, which cleans only its signing key - measured 2026-10-30 at 24 dirs
    # / 49 GB, leaving the Scratch volume (shared with runner.workspace_host_path)
    # at 2.0 GiB free mid-build.
    #
    # Installed through launchd/install-launchagents.sh because the unit needs the
    # host's Scratch root resolved at INSTALL time (see the SCRATCH_ROOT note there).
    # Deliberately non-fatal and placed after the safety units above: this is a
    # cross-repo cleanup job, and it must never abort a fresh-machine install or
    # stop the Colima disk guard from being installed.
    if ! bash "${SCRIPT_DIR}/launchd/install-launchagents.sh" install org.jleechanorg.ezgha-ios-release-cleanup; then
      warn "iOS release-scratch reaper not installed (Scratch root unresolved?) — stale worldai-ios-release-* dirs on the Scratch volume will accumulate. OPERATOR-ONLY remediation: install that single launchd label through the repo's launchd template installer."
    fi
    # ── Guest-native fstrim cadence — the actual root cause fix, not just the guard ──
    # colima-trim-guard.sh is a host-side EMERGENCY safety net (fires only when
    # host free space drops below 40GiB) and has twice proven unreliable (stale
    # shlock lock, then an outer-timeout hang — bead jleechan-wy3s/jleechan-zxhf).
    # The actual driver of Colima disk growth is ephemeral JIT runner churn
    # (create -> run one job -> destroy, by GitHub Actions ephemeral-runner
    # design) on an ext4 filesystem with no online discard: every churned
    # container leaves permanently-allocated sparse blocks until something
    # trims them. The guest ships its own fstrim.timer, but Ubuntu's stock
    # default is OnCalendar=weekly — useless against a churn rate of ~8 full
    # container lifecycles per 20 seconds observed live (2026-07-17). This
    # overrides the guest's own timer to run every 5 minutes, independent of
    # macOS launchd/shlock entirely — no colima-ssh subprocess from the host
    # needed for routine trimming; colima-trim-guard.sh remains only as a
    # backup for genuine host-wide emergencies.
    # Second, deeper bug found in the same investigation: stock fstrim.service
    # runs `fstrim --listed-in /etc/fstab:/proc/self/mountinfo`, which SILENTLY
    # skips /mnt/lima-colima (the actual docker data-root, on /dev/vdb1) even
    # though it fully supports discard (DISC-MAX 60G) and is live-mounted —
    # it is simply absent from /etc/fstab (mounted separately by lima at boot)
    # and --listed-in evidently does not pick it up from mountinfo either in
    # practice. Confirmed live 2026-07-17: the frequent-timer fix alone ran
    # every 5 min for 10+ minutes trimming only /, /boot, /boot/efi (a few
    # hundred MiB each) while the 50+ GiB datadisk never moved; a manual
    # `fstrim /mnt/lima-colima` then reclaimed 46.7 GiB in one shot. Overriding
    # ExecStart to `fstrim --all` (trims every currently-mounted filesystem
    # that supports discard, not just fstab-listed ones) fixes this at the
    # command level, independent of the timer-frequency fix above.
    if command -v colima >/dev/null 2>&1 && colima status --profile default >/dev/null 2>&1; then
      if colima ssh --profile default -- sudo mkdir -p /etc/systemd/system/fstrim.service.d /etc/systemd/system/fstrim.timer.d 2>/dev/null; then
        colima ssh --profile default -- sudo tee /etc/systemd/system/fstrim.service.d/override.conf >/dev/null <<'FSTRIM_SVC_EOF'
[Service]
ExecStart=
ExecStart=/sbin/fstrim --all --verbose --quiet-unsupported
FSTRIM_SVC_EOF
        colima ssh --profile default -- sudo tee /etc/systemd/system/fstrim.timer.d/override.conf >/dev/null <<'FSTRIM_EOF'
[Timer]
OnCalendar=
OnCalendar=*:0/5
AccuracySec=30s
RandomizedDelaySec=30s
FSTRIM_EOF
        colima ssh --profile default -- sudo systemctl daemon-reload 2>/dev/null
        colima ssh --profile default -- sudo systemctl restart fstrim.timer 2>/dev/null
        ok "guest fstrim.timer overridden to every 5 minutes with --all scope (was weekly + fstab-only, silently missing the docker data-root) — root-cause fix for Colima sparse-disk growth"
      else
        info "guest fstrim.timer override skipped — could not reach Colima guest via sudo (VM not running or no sudo)"
      fi
    else
      info "guest fstrim.timer override skipped — colima not installed or default profile not running"
    fi
    # Remove the deleted fleet watchdog (it ran every 120 s with
    # EZGHA_WATCHDOG_ALLOW_RESTART=1): unload it even if the plist is already
    # gone, then delete the plist and the stale libexec script.
    watchdog_plist="${HOME}/Library/LaunchAgents/org.jleechanorg.ezgha-watchdog.plist"
    launchctl bootout "gui/$(id -u)/org.jleechanorg.ezgha-watchdog" 2>/dev/null || true
    rm -f "${watchdog_plist}" "${HOME}/.local/libexec/ezgha/ezgha-fleet-watchdog.sh"
  elif command -v systemctl >/dev/null 2>&1; then
    # Linux: copy the systemd units with @SCRIPTS_DIR@ / @HOME@ placeholders substituted
    USER_UNIT_DIR="${HOME}/.config/systemd/user"
    mkdir -p "${USER_UNIT_DIR}"
    for unit in "${UNIT_DIR}"/ezgha-*.service "${UNIT_DIR}"/ezgha-*.timer; do
      [ -f "${unit}" ] || continue
      base="$(basename "${unit}")"
      dest="${USER_UNIT_DIR}/${base}"
      sed -e "s|@SCRIPTS_DIR@|${SCRIPTS_DIR}|g" \
          -e "s|@HOME@|${HOME_DIR}|g" \
          "${unit}" > "${dest}"
      # Strip '#'-prefixed comment lines before scanning so an explanatory
      # comment in the unit file (which may legitimately say "worktree")
      # can't trip this guard on itself — only directive values are
      # checked. See the equivalent fix in launchd/install-launchagents.sh.
      unit_scanned="$(grep -v '^[[:space:]]*#' "${dest}")"
      if grep -q '@[A-Z_]*@' <<<"${unit_scanned}" || grep -qF "${SCRIPT_DIR}" <<<"${unit_scanned}" || grep -qi 'worktree' <<<"${unit_scanned}"; then
        bad "refusing to load ${dest}: unsubstituted placeholder or repo/worktree path reference"
        rm -f "${dest}"
        continue
      fi
    done


    # Host-wide reliability controls. Keep executable paths stable and render
    # all templates from tracked source; no live service or VM is restarted.
    for script in agent-scoped-launch.sh agents-slice-budget.sh assert-host-containment-release1.sh apply-host-containment-release1.sh qemu-ceiling-guard.sh lima-guest-memory-check.sh; do
      source_script="${SCRIPT_DIR}/scripts/host/${script}"
      [ -f "${source_script}" ] || { bad "missing host control script: ${source_script}"; exit 1; }
      install -m 0755 "${source_script}" "${SCRIPTS_DIR}/${script}"
    done

    "${SCRIPTS_DIR}/qemu-ceiling-guard.sh" || {
      bad "refusing to install QEMU ceiling: live usage exceeds threshold or cgroup is unreadable"
      exit 1
    }
    source "${SCRIPT_DIR}/scripts/host/agents-slice-budget.sh"
    install_mem_total_kib="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || true)"
    agents_slice_budget_init "$install_mem_total_kib" || { bad "invalid or host-incompatible agents.slice budget"; exit 1; }
    "${SCRIPTS_DIR}/qemu-ceiling-guard.sh" --unit agents.slice --threshold "$AGENTS_MEMORY_MAX_BYTES" || {
      bad "refusing to lower agents.slice MemoryMax: live usage exceeds ${AGENTS_MEMORY_MAX_SYSTEMD} or cgroup is unreadable"
      exit 1
    }
    for unit in app-lima-vm.slice agents.slice automation.slice; do
      install -m 0644 "${UNIT_DIR}/${unit}" "${USER_UNIT_DIR}/${unit}"
    done
    render_agents_slice "${USER_UNIT_DIR}/agents.slice"
    # Host-docker mode also requires the 8GiB guest contract before the 10G
    # QEMU ceiling is installed; the early containment phase enforced it too.
    if [ "${HOST_DOCKER_MODE}" -eq 1 ]; then
      "${SCRIPTS_DIR}/lima-guest-memory-check.sh" || {
        bad "refusing to install QEMU ceiling: host-docker guest admission failed"
        exit 1
      }
    fi
    # agent-scope-reaper was deleted (it killed live cursor-agent, bead
    # ez-gh-actions-8o81): heal any previously installed copy.
    if ! retire_user_units agent-scope-reaper agent-scope-reaper.timer agent-scope-reaper.service; then
      exit 1
    fi
    rm -f "${USER_UNIT_DIR}/agent-scope-reaper.service" \
          "${USER_UNIT_DIR}/agent-scope-reaper.timer" \
          "${SCRIPTS_DIR}/agent-scope-reaper.sh"
    if ! retire_user_units psi-oom-watcher psi-oom-watcher.timer psi-oom-watcher.service; then
      exit 1
    fi
    rm -f "${USER_UNIT_DIR}/psi-oom-watcher.service" \
          "${USER_UNIT_DIR}/psi-oom-watcher.timer" \
          "${USER_UNIT_DIR}/ezgha.service.d/10-oomd-omit.conf"

    for service in ao-daemon ao-orchestrator ai.dark-factory.daemon; do
      dropin_dir="${USER_UNIT_DIR}/${service}.service.d"
      mkdir -p "${dropin_dir}"
      install -m 0644 \
        "${UNIT_DIR}/${service}.service.d/20-automation-slice.conf" \
        "${dropin_dir}/20-automation-slice.conf"
    done
    mkdir -p "${USER_UNIT_DIR}/lima-vm@colima.service.d"
    install -m 0644 \
      "${UNIT_DIR}/lima-vm@colima.service.d/99-memory-ceiling.conf" \
      "${USER_UNIT_DIR}/lima-vm@colima.service.d/99-memory-ceiling.conf"
    sed -e "s|@SCRIPTS_DIR@|${SCRIPTS_DIR}|g" \
        "${UNIT_DIR}/lima-vm-cpu-ceiling.service" > "${USER_UNIT_DIR}/lima-vm-cpu-ceiling.service"

    # Docker's --cgroup-parent=actions.slice places every runner beneath one
    # guest aggregate. Install the tracked slice inside Colima so ten
    # individually bounded containers cannot consume the guest's 4G reserve.
    guest_actions_slice="${UNIT_DIR}/guest/actions.slice"
    if command -v limactl >/dev/null 2>&1 && [ -f "${guest_actions_slice}" ]; then
      if limactl shell colima -- sudo -n tee /etc/systemd/system/actions.slice \
          < "${guest_actions_slice}" >/dev/null 2>&1; then
        if limactl shell colima -- sudo -n systemctl daemon-reload >/dev/null 2>&1 &&
           limactl shell colima -- sudo -n systemctl start actions.slice >/dev/null 2>&1 &&
           limactl shell colima -- sudo -n systemctl set-property --runtime actions.slice \
             MemoryHigh=28G MemoryMax=32G MemorySwapMax=0 TasksMax=6000 >/dev/null 2>&1; then
          ok "Colima guest actions.slice installed and bounded"
        else
          warn "guest actions.slice installed but live limits could not be applied"
        fi
      else
        warn "guest actions.slice skipped — colima is unavailable or guest sudo is not passwordless"
      fi
    else
      info "guest actions.slice skipped — limactl or tracked unit unavailable"
    fi
    # Remove the superseded 20G agents.slice AO drop-in from earlier releases.
    rm -f "${USER_UNIT_DIR}/ao-daemon.service.d/memory.conf"

    install_agent_wrapper() {
      local agent="$1" dest real backup tmp real_q
      dest="${HOME_DIR}/.local/bin/${agent}"
      backup="${SCRIPTS_DIR}/wrapper-backups/${agent}"
      # `type -P` ignores shell functions named codex/claude and returns only
      # an executable path. `command -v` can return the bare function name,
      # which readlink then mis-resolves relative to the repo checkout.
      real="$(type -P "${agent}" 2>/dev/null || true)"
      [ -n "${real}" ] || return 0
      mkdir -p "${HOME_DIR}/.local/bin" "${SCRIPTS_DIR}/wrapper-backups"
      if [ -f "${dest}" ] && grep -q '^# ezgha-agent-wrapper$' "${dest}"; then
        if [ -e "${backup}" ] || [ -L "${backup}" ]; then
          real="$(readlink -f "${backup}" 2>/dev/null || true)"
        else
          real="$(sed -n 's/^# real-bin: //p' "${dest}" | head -1)"
        fi
      else
        real="$(readlink -f "${real}" 2>/dev/null || printf '%s' "${real}")"
        if [ -e "${dest}" ] || [ -L "${dest}" ]; then
          cp -a "${dest}" "${backup}"
        fi
      fi
      [ -n "${real}" ] || { bad "could not resolve real ${agent} binary"; return 1; }
      printf -v real_q '%q' "${real}"
      tmp="$(mktemp "${HOME_DIR}/.local/bin/.${agent}.ezgha.XXXXXX")"
      cat > "${tmp}" <<EOF
#!/usr/bin/env bash
# ezgha-agent-wrapper
# real-bin: ${real}
REAL_BIN=${real_q}
exec "\${HOME}/.local/libexec/ezgha/agent-scoped-launch.sh" "${agent}" "\${REAL_BIN}" "\$@"
EOF
      chmod 0755 "${tmp}"
      mv -f "${tmp}" "${dest}"
    }
    for agent in codex claude gemini cursor aider cody; do
      install_agent_wrapper "${agent}"
    done

    # Remove any historical repair script
    rm -f "${HOME_DIR}/.local/bin/watchdog-load-repair.sh"

    systemctl --user daemon-reload 2>/dev/null || { bad "could not reload installed user units"; exit 1; }
    # Reapply the tracked budgets after copying the unit files. A prior
    # systemctl --user set-property writes user.control drop-ins that survive
    # unit replacement, so the tracked values must win during every install.
    AGENTS_SLICE_PROPS=("MemoryHigh=${AGENTS_MEMORY_HIGH_SYSTEMD}" "MemoryMax=${AGENTS_MEMORY_MAX_SYSTEMD}" MemorySwapMax=2G TasksMax=8192)
    AUTOMATION_SLICE_PROPS=(MemoryHigh=4608M MemoryMax=5G MemorySwapMax=1G TasksMax=4096)
    if ! systemctl --user set-property agents.slice "${AGENTS_SLICE_PROPS[@]}"; then
      bad "could not apply selected agents.slice budget"
      exit 1
    fi
    if ! systemctl --user set-property automation.slice "${AUTOMATION_SLICE_PROPS[@]}"; then
      bad "could not apply selected automation.slice budget"
      exit 1
    fi
    # Apply the direct QEMU ceiling to an already-running Colima service.
    # The tracked drop-in supplies the same values after the next boot; the
    # runtime property closes the upgrade window without restarting the VM.
    "${SCRIPTS_DIR}/qemu-ceiling-guard.sh" --apply || {
      bad "failed to apply and verify live QEMU service memory+CPU ceiling"
      exit 1
    }
    if systemctl --user enable --now lima-vm-cpu-ceiling.service 2>/dev/null; then
      ok "lima-vm-cpu-ceiling.service enabled (reapplies CPUQuota on Colima start)"
    else
      bad "lima-vm-cpu-ceiling.service not enabled"
      exit 1
    fi
    for timer in ezgha-token-refresh.timer ezgha-mission-output-cleanup.timer ezgha-cache-warm.timer; do
      if systemctl --user enable --now "${timer}" 2>/dev/null; then
        ok "systemd --user timer enabled: ${timer}"
      else
        bad "failed to enable ${timer} (run: systemctl --user status ${timer})"
      fi
    done
    # Auxiliary mutation loops are opt-out by policy. Keep their tracked units
    # installed for manual diagnostics, but heal prior enabled state.
    for pair in \
      "ezgha-queue-reaper.timer ezgha-queue-reaper.service" \
      "ezgha-queue-trimmer.timer ezgha-queue-trimmer.service"; do
      timer="${pair%% *}"
      service="${pair#* }"
      if systemctl --user disable --now "${timer}" 2>/dev/null \
         && systemctl --user stop "${service}" 2>/dev/null; then
        ok "systemd --user auxiliary loop disabled: ${timer}"
      else
        bad "failed to disable auxiliary loop: ${timer} / ${service}"
      fi
    done
    # Clean up any drifted or legacy watchdog units
    if systemctl --user is-enabled ezgha-watchdog.timer >/dev/null 2>&1; then
      systemctl --user disable --now ezgha-watchdog.timer 2>/dev/null || true
    fi
    systemctl --user stop ezgha-watchdog.service 2>/dev/null || true
    rm -f "${USER_UNIT_DIR}/ezgha-watchdog.timer" "${USER_UNIT_DIR}/ezgha-watchdog.service"
  fi
fi

# ── Run post-deployment exit criteria checks ─────────────────────────────────
if [ -n "${SCRIPT_DIR}" ] && [ -f "${SCRIPT_DIR}/docs/verify-exit-criteria.sh" ]; then
  info "Running post-deployment exit criteria checks"
  if ! "${SCRIPT_DIR}/docs/verify-exit-criteria.sh"; then
    bad "Post-deployment exit criteria checks failed! Please review doctor-runner and logs."
    exit 1
  fi
  ok "Post-deployment checks passed"
fi

info "Next steps"
cat <<'EOF'
  cp config/config.toml.{mac,linux}.example ~/.config/ezgha/config.toml  # fleet templates (see config/README.md)
  ezgha init --target <owner/repo>   # or auto-detect host and write starter config
  ezgha doctor                       # verify backends, limits, gh auth
  ezgha start                        # launch one ephemeral runner now
  ezgha install-service              # keep runners supervised at login (if not auto-installed)
EOF
