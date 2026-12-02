#!/usr/bin/env bash
# install-launchagents.sh — install/reinstall/remove ez-gh-actions launchd
# plist templates from this directory into ~/Library/LaunchAgents.
#
# Scripts referenced by these plists are NEVER exec'd from this repo/worktree
# checkout — they are copied (install -m 0755) to the stable user-scope
# location ~/.local/libexec/ezgha/ before the plist is rendered, and the
# rendered plist references ONLY that stable path via @SCRIPTS_DIR@. This is
# the uv-tool-install pattern: the repo is source, the libexec dir is what
# actually runs. See bead ez-gh-actions-sa1t (a worktree deletion silently
# killed the watchdog job for ~41h because its plist pointed at a disposable
# worktree path).
#
# Usage:
#   ./launchd/install-launchagents.sh install    # copy scripts + substitute + load all templates
#   ./launchd/install-launchagents.sh remove     # unload + delete all installed plists + libexec dir
#   ./launchd/install-launchagents.sh status     # launchctl list | grep org.jleechanorg.ezgha
set -euo pipefail

REPO_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCHD_DIR="${REPO_PATH}/launchd"
TARGET_DIR="${HOME}/Library/LaunchAgents"
SCRIPTS_DIR="${HOME}/.local/libexec/ezgha"
DASHBOARD_DIR="${SCRIPTS_DIR}/dashboard"
STATE_DIR="${HOME}/.local/state/ezgha"
DASHBOARD_LABEL="org.jleechanorg.ezgha-runner-dashboard"
DASHBOARD_SCRIPTS=(
  publish_runner_dashboard.sh
  runner_dashboard_host_probe.sh
  build_runner_dashboard_snapshot.py
  queue_probe.py
  ci_latency_probe.py
)
DASHBOARD_ASSETS=(index.html style.css dashboard.js)
DASHBOARD_TRANSACTION_ACTIVE=false
DASHBOARD_PAYLOAD_BACKUP=""
DASHBOARD_PLIST_DEST=""
DASHBOARD_PLIST_CANDIDATE=""
DASHBOARD_PLIST_BACKUP=""
DASHBOARD_HAD_PRIOR=0
DASHBOARD_PRIOR_UNLOADED=false
DASHBOARD_REPLACEMENT_INSTALLED=false
COST_ALERT_LABEL="org.jleechanorg.ezgha-gh-actions-cost-alert"
INSTALLING_COST_ALERT=false
COST_ALERT_STAGED_SCRIPT=""
COST_ALERT_TRANSACTION_ACTIVE=false
COST_ALERT_SCRIPT_BACKUP=""
COST_ALERT_HAD_PRIOR_SCRIPT=0
COST_ALERT_HAD_PRIOR_PLIST=0
COST_ALERT_PRIOR_LOADED=0
INSTALL_LOCK_TIMEOUT_SEC="${INSTALL_LOCK_TIMEOUT_SEC:-30}"
INSTALL_LOCK_FILE="${STATE_DIR}/install-launchagents.flock"
INSTALL_LOCK_HELD=0

case "${INSTALL_LOCK_TIMEOUT_SEC}" in
  ''|*[!0-9]*)
    echo "ERROR: invalid INSTALL_LOCK_TIMEOUT_SEC='${INSTALL_LOCK_TIMEOUT_SEC}' (expected non-negative integer)" >&2
    exit 2
    ;;
esac

# Authority: serialize launchd install/remove operations with kernel flock and prevent launchd/child processes from inheriting FD 9.
launchctl() {
  ( exec 9>&-; command launchctl "$@" )
}

resolve_python3() {
  local cand=""
  if [[ -n "${PYTHON3_BIN:-}" && -x "${PYTHON3_BIN}" ]]; then
    printf '%s' "$PYTHON3_BIN"
    return 0
  fi
  cand="$(command -v python3 2>/dev/null || true)"
  if [[ -n "$cand" && -x "$cand" ]]; then
    printf '%s' "$cand"
    return 0
  fi
  for cand in /usr/bin/python3 /opt/homebrew/bin/python3; do
    if [[ -x "$cand" ]]; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

acquire_install_lock() {
  local py_bin="" rc=0
  if ! py_bin="$(resolve_python3)"; then
    echo "ERROR: python3 not found; cannot acquire install lock ${INSTALL_LOCK_FILE}" >&2
    return 1
  fi
  mkdir -p "${STATE_DIR}" || return 1
  chmod 0700 "${STATE_DIR}" || return 1
  if ! exec 9>>"${INSTALL_LOCK_FILE}"; then
    echo "ERROR: failed to open install lock ${INSTALL_LOCK_FILE}" >&2
    return 1
  fi
  chmod 0600 "${INSTALL_LOCK_FILE}" 2>/dev/null || true
  "$py_bin" - "${INSTALL_LOCK_TIMEOUT_SEC}" <<'PY' || rc=$?
import errno
import fcntl
import sys
import time

timeout = max(0.0, float(sys.argv[1]))
deadline = time.monotonic() + timeout
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
        sys.exit(0)
    except OSError as exc:
        if exc.errno not in (errno.EACCES, errno.EAGAIN):
            print(f"ERROR: flock failed: {exc}", file=sys.stderr)
            sys.exit(2)
    if time.monotonic() >= deadline:
        sys.exit(1)
    time.sleep(0.1)
PY
  if [[ "$rc" -ne 0 ]]; then
    exec 9>&-
    if [[ "$rc" -eq 1 ]]; then
      echo "ERROR: timed out waiting for install lock ${INSTALL_LOCK_FILE}" >&2
    fi
    return 1
  fi
  INSTALL_LOCK_HELD=1
  return 0
}

release_install_lock() {
  if [[ "${INSTALL_LOCK_HELD:-0}" -eq 1 ]]; then
    exec 9>&-
    INSTALL_LOCK_HELD=0
  fi
}

should_install_cost_alert() {
  [[ -n "$label_filter" ]] || [[ "${EZGHA_INSTALL_COST_ALERT_BULK:-0}" == "1" ]] || [[ -f "${TARGET_DIR}/${COST_ALERT_LABEL}.plist" ]]
}

action="${1:-status}"
label_filter="${2:-}"

templates=("${LAUNCHD_DIR}"/*.plist.template)
if [[ "$action" == "install" && -n "$label_filter" ]]; then
  templates=("${LAUNCHD_DIR}/${label_filter}.plist.template")
  if [[ ! -f "${templates[0]}" ]]; then
    echo "ERROR: unknown launchd template label: ${label_filter}" >&2
    exit 2
  fi
fi

# Templates that need this host's Scratch root (currently only the iOS
# release-scratch reaper) must NOT call `diskm scratch-dir` from launchd:
# measured 2026-10-30, that python uv-tool call spins indefinitely in a launchd
# session (it answers in ~4s interactively), which wedged the first installed
# copy of the job. Resolve it here, once, at install time, and substitute it.
#
# If it cannot be resolved (no diskm, e.g. CI), the affected template is SKIPPED
# rather than loaded with an unsubstituted placeholder: a reaper with no target
# would either do nothing or hang. A targeted install of that label still fails
# loudly; a bulk install carries on and reports it.
SCRATCH_ROOT_RESOLVED=""
if grep -lq '@SCRATCH_ROOT@' "${templates[@]}" 2>/dev/null; then
  if command -v diskm >/dev/null 2>&1; then
    SCRATCH_ROOT_RESOLVED="$(diskm scratch-dir 2>/dev/null || true)"
    SCRATCH_ROOT_RESOLVED="${SCRATCH_ROOT_RESOLVED%/}"
  fi
  case "${SCRATCH_ROOT_RESOLVED}" in
    /*) ;;
    *)
      SCRATCH_ROOT_RESOLVED=""
      echo "WARNING: could not resolve this host's Scratch root (diskm scratch-dir returned empty or diskm is absent) — any template requiring @SCRATCH_ROOT@ will be skipped" >&2
      ;;
  esac
fi

# sed replacement text treats & (whole match) and the | delimiter specially, and
# a literal backslash needs doubling. Escape all three so a legal Scratch root or
# HOME containing them renders verbatim instead of corrupting the plist.
xml_escape() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
sed_escape() { xml_escape "$1" | sed -e 's/[\\&|]/\\&/g'; }
HOME_SED="$(sed_escape "${HOME}")"
SCRIPTS_DIR_SED="$(sed_escape "${SCRIPTS_DIR}")"
SCRATCH_ROOT_SED="$(sed_escape "${SCRATCH_ROOT_RESOLVED}")"

# Guard: fail loudly if a rendered plist still references a repo/worktree
# checkout path or has an unsubstituted @...@ placeholder left in it. A
# passing guard here is what would have caught the ez-gh-actions-sa1t
# incident (dead watchdog plist pointing at a deleted worktree) at install
# time instead of silently 41h later.
#
# The path/worktree checks scan the rendered file with XML comment blocks
# stripped first, so a template's own explanatory <!-- ... --> prose (e.g.
# this very script's templates document why they use @SCRIPTS_DIR@ "NOT a
# repo/worktree checkout path") can't trip the guard on itself. Only actual
# <string> values are checked.
verify_rendered_plist() {
  local dest="$1"
  local scanned
  scanned="$(sed '/<!--/,/-->/d' "$dest")"
  if grep -q '@[A-Z_]*@' <<<"$scanned"; then
    echo "ERROR: ${dest} still contains an unsubstituted @PLACEHOLDER@ — refusing to load it" >&2
    grep -n '@[A-Z_]*@' "$dest" >&2
    return 1
  fi
  if grep -qF "${REPO_PATH}" <<<"$scanned"; then
    echo "ERROR: ${dest} references the repo checkout path (${REPO_PATH}) — refusing to load it" >&2
    return 1
  fi
  if grep -qi 'worktree' <<<"$scanned"; then
    echo "ERROR: ${dest} references a 'worktree' path — refusing to load it" >&2
    return 1
  fi
  return 0
}

# Guard: every script path a rendered plist points at must exist and be
# executable at the stable install location.
verify_scripts_exist() {
  local dest="$1"
  local script
  while IFS= read -r script; do
    [[ -n "$script" ]] || continue
    if [[ ! -x "$script" ]]; then
      echo "ERROR: ${dest} references ${script}, which does not exist or is not executable" >&2
      return 1
    fi
  done < <(grep -oE "${SCRIPTS_DIR}/[A-Za-z0-9_.-]+\.sh" "$dest" || true)
  return 0
}

is_launchd_service_absent_msg() {
  printf '%s' "$1" | grep -qiE 'could not find service|service .* not found|no such process|unknown service'
}

install_scripts() {
  mkdir -p "${SCRIPTS_DIR}" "${DASHBOARD_DIR}" "${STATE_DIR}"
  chmod 0700 "${STATE_DIR}"
  if [[ "$label_filter" == "$DASHBOARD_LABEL" ]]; then
    for name in "${DASHBOARD_SCRIPTS[@]}"; do
      install -m 0755 "${REPO_PATH}/scripts/${name}" "${SCRIPTS_DIR}/${name}"
    done
    for name in "${DASHBOARD_ASSETS[@]}"; do
      install -m 0644 "${REPO_PATH}/dashboard/${name}" "${DASHBOARD_DIR}/${name}"
    done
    echo "dashboard payload installed: ${SCRIPTS_DIR}"
    return
  fi
  if [[ "$label_filter" == "org.jleechanorg.ezgha-testflight-workflow-alert" ]]; then
    # A label-scoped update must not overwrite other running monitors with
    # copies from this checkout. In particular, the incumbent queue monitor may
    # have a newer independently deployed revision.
    install -m 0755 "${REPO_PATH}/scripts/testflight-workflow-alert.sh" \
      "${SCRIPTS_DIR}/testflight-workflow-alert.sh"
    echo "TestFlight alert payload installed: ${SCRIPTS_DIR}/testflight-workflow-alert.sh"
    return
  fi
  if [[ "$label_filter" == "org.jleechanorg.ezgha-gh-actions-cost-alert" ]]; then
    # Stage off the live path; never overwrite live gh-actions-cost-alert.sh before confirming incumbent is unloaded/absent.
    COST_ALERT_STAGED_SCRIPT="${SCRIPTS_DIR}/.gh-actions-cost-alert.sh.staged.$$"
    install -m 0755 "${REPO_PATH}/scripts/gh-actions-cost-alert.sh" "${COST_ALERT_STAGED_SCRIPT}"
    echo "GH Actions cost alert payload staged: ${COST_ALERT_STAGED_SCRIPT}"
    return
  fi
  if [[ "$label_filter" == "org.jleechanorg.ezgha-cache-warm" ]]; then
    for name in refresh_runner_caches.sh refresh_runner_caches.py ezgha_cache_common.py ezgha_git_mirrors.py ezgha_npm_cache.py ezgha_wheelhouse.py; do
      install -m 0755 "${REPO_PATH}/scripts/${name}" "${SCRIPTS_DIR}/${name}"
    done
    echo "cache-warm payload installed: ${SCRIPTS_DIR}"
    return
  fi
  if [[ "$label_filter" == "org.jleechanorg.ezgha-queue-trimmer" ]]; then
    install -m 0755 "${REPO_PATH}/scripts/trim-queued-runs.sh" "${SCRIPTS_DIR}/trim-queued-runs.sh"
    install -m 0755 "${REPO_PATH}/scripts/trim_queued_runs.py" "${SCRIPTS_DIR}/trim_queued_runs.py"
    return
  fi
  # *.sh entry points plus *.py helpers they shell out to as siblings (e.g.
  # refresh_gh_app_token.sh -> mint_gh_app_token.py) — both must land in the
  # same flat directory so sibling-relative lookups keep working post-install.
  for script in "${REPO_PATH}"/scripts/*.sh "${REPO_PATH}"/scripts/*.py; do
    [[ -f "$script" ]] || continue
    script_name="$(basename "$script")"
    if [[ "$script_name" == "gh-actions-cost-alert.sh" ]]; then
      if [[ "${INSTALLING_COST_ALERT}" == true ]]; then
        COST_ALERT_STAGED_SCRIPT="${SCRIPTS_DIR}/.gh-actions-cost-alert.sh.staged.$$"
        install -m 0755 "$script" "${COST_ALERT_STAGED_SCRIPT}"
      fi
      continue
    fi
    install -m 0755 "$script" "${SCRIPTS_DIR}/${script_name}"
  done
  if [[ -f "${REPO_PATH}/scripts/fleet_live_dashboard_template.html" ]]; then
    install -m 0644 "${REPO_PATH}/scripts/fleet_live_dashboard_template.html" \
      "${SCRIPTS_DIR}/fleet_live_dashboard_template.html"
  fi
  for asset in index.html style.css dashboard.js; do
    install -m 0644 "${REPO_PATH}/dashboard/${asset}" "${DASHBOARD_DIR}/${asset}"
  done
  install -m 0644 "${REPO_PATH}/launchd/runner-offline-queued-sms-policy.json" "${SCRIPTS_DIR}/runner-offline-queued-sms-policy.json"
  echo "scripts installed: ${SCRIPTS_DIR}"
}

backup_dashboard_payload() {
  mkdir -p "${SCRIPTS_DIR}" "${DASHBOARD_DIR}" "${STATE_DIR}"
  chmod 0700 "${STATE_DIR}"
  DASHBOARD_PAYLOAD_BACKUP="$(
    mktemp -d "${STATE_DIR}/.runner-dashboard-backup.XXXXXX"
  )"
  mkdir -p "${DASHBOARD_PAYLOAD_BACKUP}/dashboard"
  for name in "${DASHBOARD_SCRIPTS[@]}"; do
    [[ ! -f "${SCRIPTS_DIR}/${name}" ]] || \
      cp -p "${SCRIPTS_DIR}/${name}" "${DASHBOARD_PAYLOAD_BACKUP}/${name}"
  done
  for name in "${DASHBOARD_ASSETS[@]}"; do
    [[ ! -f "${DASHBOARD_DIR}/${name}" ]] || \
      cp -p "${DASHBOARD_DIR}/${name}" "${DASHBOARD_PAYLOAD_BACKUP}/dashboard/${name}"
  done
  DASHBOARD_TRANSACTION_ACTIVE=true
}

restore_dashboard_payload() {
  local name
  for name in "${DASHBOARD_SCRIPTS[@]}"; do
    rm -f "${SCRIPTS_DIR}/${name}"
    [[ ! -f "${DASHBOARD_PAYLOAD_BACKUP}/${name}" ]] || \
      cp -p "${DASHBOARD_PAYLOAD_BACKUP}/${name}" "${SCRIPTS_DIR}/${name}"
  done
  for name in "${DASHBOARD_ASSETS[@]}"; do
    rm -f "${DASHBOARD_DIR}/${name}"
    [[ ! -f "${DASHBOARD_PAYLOAD_BACKUP}/dashboard/${name}" ]] || \
      cp -p "${DASHBOARD_PAYLOAD_BACKUP}/dashboard/${name}" "${DASHBOARD_DIR}/${name}"
  done
}

backup_cost_alert_script() {
  COST_ALERT_HAD_PRIOR_SCRIPT=0
  COST_ALERT_SCRIPT_BACKUP=""
  mkdir -p "${SCRIPTS_DIR}" "${STATE_DIR}" || return 1
  chmod 0700 "${STATE_DIR}" || return 1
  if [[ -f "${SCRIPTS_DIR}/gh-actions-cost-alert.sh" ]]; then
    COST_ALERT_SCRIPT_BACKUP="$(
      mktemp "${STATE_DIR}/.gh-actions-cost-alert.sh.backup.XXXXXX"
    )" || return 1
    [[ -n "${COST_ALERT_SCRIPT_BACKUP}" && -f "${COST_ALERT_SCRIPT_BACKUP}" ]] || return 1
    cp -p "${SCRIPTS_DIR}/gh-actions-cost-alert.sh" "${COST_ALERT_SCRIPT_BACKUP}" || {
      rm -f "${COST_ALERT_SCRIPT_BACKUP}"
      COST_ALERT_SCRIPT_BACKUP=""
      return 1
    }
    if [[ -s "${SCRIPTS_DIR}/gh-actions-cost-alert.sh" ]]; then
      [[ -s "${COST_ALERT_SCRIPT_BACKUP}" ]] || {
        rm -f "${COST_ALERT_SCRIPT_BACKUP}"
        COST_ALERT_SCRIPT_BACKUP=""
        return 1
      }
    fi
    COST_ALERT_HAD_PRIOR_SCRIPT=1
  fi
  COST_ALERT_TRANSACTION_ACTIVE=true
  return 0
}

discard_cost_alert_backup() {
  [[ -z "${COST_ALERT_SCRIPT_BACKUP}" ]] || rm -f "${COST_ALERT_SCRIPT_BACKUP}"
  COST_ALERT_SCRIPT_BACKUP=""
  COST_ALERT_HAD_PRIOR_SCRIPT=0
  COST_ALERT_TRANSACTION_ACTIVE=false
}

restore_cost_alert_script() {
  if [[ "${COST_ALERT_HAD_PRIOR_SCRIPT}" -eq 1 && -f "${COST_ALERT_SCRIPT_BACKUP}" ]]; then
    cp -p "${COST_ALERT_SCRIPT_BACKUP}" "${SCRIPTS_DIR}/gh-actions-cost-alert.sh"
  else
    rm -f "${SCRIPTS_DIR}/gh-actions-cost-alert.sh"
  fi
  discard_cost_alert_backup
}

commit_cost_alert_install() {
  discard_cost_alert_backup
}

rollback_on_exit() {
  local rc=$?
  trap - EXIT
  if [[ "${DASHBOARD_TRANSACTION_ACTIVE}" == true ]]; then
    restore_dashboard_payload
    [[ -z "${DASHBOARD_PLIST_CANDIDATE}" ]] || rm -f "${DASHBOARD_PLIST_CANDIDATE}"
    if [[ "${DASHBOARD_REPLACEMENT_INSTALLED}" == true ]]; then
      rm -f "${DASHBOARD_PLIST_DEST}"
    fi
    if [[ "${DASHBOARD_HAD_PRIOR}" -eq 1 && -f "${DASHBOARD_PLIST_BACKUP}" ]]; then
      mv "${DASHBOARD_PLIST_BACKUP}" "${DASHBOARD_PLIST_DEST}"
      if [[ "${DASHBOARD_PRIOR_UNLOADED}" == true ]]; then
        launchctl load "${DASHBOARD_PLIST_DEST}" || \
          echo "ERROR: restored prior plist but could not reload it: ${DASHBOARD_PLIST_DEST}" >&2
      fi
    fi
    [[ -z "${DASHBOARD_PLIST_BACKUP}" ]] || rm -f "${DASHBOARD_PLIST_BACKUP}"
    rm -rf "${DASHBOARD_PAYLOAD_BACKUP:?}"
  fi
  if [[ -n "${COST_ALERT_STAGED_SCRIPT}" ]]; then
    rm -f "${COST_ALERT_STAGED_SCRIPT}"
    COST_ALERT_STAGED_SCRIPT=""
  fi
  if [[ "${COST_ALERT_TRANSACTION_ACTIVE}" == true ]]; then
    restore_cost_alert_script
  fi
  release_install_lock
  exit "${rc}"
}

prepare_cost_alert_upgrade() {
  local label="$1" dest="$2" candidate="$3" backup="$4"
  local print_out="" print_rc=0 after_out="" after_rc=0 gui_target=""
  gui_target="gui/$(id -u)/${label}"

  COST_ALERT_PRIOR_LOADED=0
  COST_ALERT_HAD_PRIOR_PLIST=0

  if [[ -z "${COST_ALERT_STAGED_SCRIPT}" || ! -s "${COST_ALERT_STAGED_SCRIPT}" ]]; then
    echo "ERROR: staged cost-alert script missing or empty: ${COST_ALERT_STAGED_SCRIPT:-<unset>}" >&2
    rm -f "$candidate" "$backup"
    return 1
  fi

  backup_cost_alert_script || {
    echo "ERROR: failed to back up incumbent cost-alert script before upgrade" >&2
    rm -f "$candidate" "$backup"
    return 1
  }

  if [[ -f "$dest" ]]; then
    cp -p "$dest" "$backup" || {
      echo "ERROR: failed to back up incumbent plist ${dest} before upgrade" >&2
      rm -f "$candidate" "$backup"
      discard_cost_alert_backup
      return 1
    }
    if [[ -s "$dest" ]]; then
      [[ -s "$backup" ]] || {
        echo "ERROR: plist backup ${backup} is empty after copy" >&2
        rm -f "$candidate" "$backup"
        discard_cost_alert_backup
        return 1
      }
    fi
    COST_ALERT_HAD_PRIOR_PLIST=1
  fi

  print_out="$(launchctl print "${gui_target}" 2>&1)" || print_rc=$?
  if [[ "$print_rc" -eq 0 ]]; then
    COST_ALERT_PRIOR_LOADED=1
    if [[ -f "$dest" ]]; then
      launchctl unload "$dest" 2>/dev/null || true
    else
      launchctl bootout "${gui_target}" 2>/dev/null || true
    fi
    after_out="$(launchctl print "${gui_target}" 2>&1)" || after_rc=$?
    if [[ "$after_rc" -eq 0 ]]; then
      echo "ERROR: ${label} is still loaded after unload; leaving live script and ${dest} untouched" >&2
      rm -f "$candidate" "$backup"
      discard_cost_alert_backup
      return 1
    fi
    if ! is_launchd_service_absent_msg "$after_out"; then
      echo "ERROR: ${label} post-unload launchctl print returned indeterminate state (rc=${after_rc}): ${after_out}" >&2
      if [[ -f "$dest" ]]; then
        launchctl load "$dest" 2>/dev/null || \
          echo "ERROR: could not reload ${dest} after indeterminate post-unload state" >&2
      fi
      rm -f "$candidate" "$backup"
      discard_cost_alert_backup
      return 1
    fi
  else
    if ! is_launchd_service_absent_msg "$print_out"; then
      echo "ERROR: ${label} launchctl print returned indeterminate state (rc=${print_rc}): ${print_out}" >&2
      rm -f "$candidate" "$backup"
      discard_cost_alert_backup
      return 1
    fi
    COST_ALERT_PRIOR_LOADED=0
  fi

  mv -f "${COST_ALERT_STAGED_SCRIPT}" "${SCRIPTS_DIR}/gh-actions-cost-alert.sh" || {
    echo "ERROR: failed to promote staged cost-alert script to ${SCRIPTS_DIR}/gh-actions-cost-alert.sh" >&2
    rm -f "$candidate" "$backup"
    restore_cost_alert_script
    if [[ "${COST_ALERT_PRIOR_LOADED}" -eq 1 && -f "$dest" ]]; then
      launchctl load "$dest" 2>/dev/null || \
        echo "ERROR: restored prior script but could not reload it: $dest" >&2
    fi
    return 1
  }
  COST_ALERT_STAGED_SCRIPT=""
  [[ -s "${SCRIPTS_DIR}/gh-actions-cost-alert.sh" ]] || {
    echo "ERROR: promoted cost-alert script missing or empty: ${SCRIPTS_DIR}/gh-actions-cost-alert.sh" >&2
    rm -f "$candidate" "$backup"
    restore_cost_alert_script
    if [[ "${COST_ALERT_PRIOR_LOADED}" -eq 1 && -f "$dest" ]]; then
      launchctl load "$dest" 2>/dev/null || \
        echo "ERROR: restored prior script but could not reload it: $dest" >&2
    fi
    return 1
  }
  return 0
}

commit_dashboard_install() {
  rm -f "${DASHBOARD_PLIST_BACKUP}"
  rm -rf "${DASHBOARD_PAYLOAD_BACKUP:?}"
  DASHBOARD_TRANSACTION_ACTIVE=false
}

case "$action" in
  install)
    acquire_install_lock || exit 1
    trap rollback_on_exit EXIT
    for tmpl in "${templates[@]}"; do
      [[ -f "$tmpl" ]] || continue
      tmpl_label="$(basename "$tmpl" .plist.template)"
      if [[ "$tmpl_label" == "${DASHBOARD_LABEL}" ]]; then
        backup_dashboard_payload
      elif [[ "$tmpl_label" == "${COST_ALERT_LABEL}" ]]; then
        if should_install_cost_alert; then
          INSTALLING_COST_ALERT=true
        fi
      fi
    done
    install_scripts
    for tmpl in "${templates[@]}"; do
      [[ -f "$tmpl" ]] || continue
      label="$(basename "$tmpl" .plist.template)"
      dest="${TARGET_DIR}/${label}.plist"
      if [[ "${label}" == "${COST_ALERT_LABEL}" ]] && ! should_install_cost_alert; then
        echo "SKIPPED: ${label} — org-singleton monitor; install explicitly with '$0 install ${label}'" >&2
        continue
      fi
      if grep -q '@SCRATCH_ROOT@' "$tmpl" && [[ -z "${SCRATCH_ROOT_RESOLVED}" ]]; then
        # A previously installed copy must not survive this state: it would keep
        # firing hourly at a target this host can no longer resolve.
        if [[ -f "${dest}" ]]; then
          launchctl unload "${dest}" 2>/dev/null || true
          # Verify the stop instead of assuming it: a still-loaded hourly
          # --apply job with an old root is worse than no unit at all. `bootout`
          # by label is the reliable stop when `unload` is a no-op.
          if launchctl print "gui/$(id -u)/${label}" >/dev/null 2>&1; then
            launchctl bootout "gui/$(id -u)/${label}" 2>/dev/null || true
          fi
          if launchctl print "gui/$(id -u)/${label}" >/dev/null 2>&1; then
            echo "ERROR: ${label} is still loaded and could not be stopped; refusing to continue with an unverifiable unit" >&2
            exit 1
          fi
          rm -f "${dest}"
          echo "UNLOADED and removed stale ${label} — its Scratch root can no longer be resolved" >&2
        fi
        if [[ -n "${label_filter}" ]]; then
          echo "ERROR: ${label} needs this host's Scratch root (diskm scratch-dir) and it could not be resolved; refusing to install a unit with no target" >&2
          exit 2
        fi
        echo "SKIPPED: ${label} — no resolvable Scratch root on this host" >&2
        continue
      fi
      mkdir -p "$(dirname "$dest")"
      candidate="${dest}.candidate.$$"
      backup="${dest}.backup.$$"
      had_prior=0
      if [[ "${label}" == "${DASHBOARD_LABEL}" ]]; then
        DASHBOARD_PLIST_DEST="${dest}"
        DASHBOARD_PLIST_CANDIDATE="${candidate}"
        DASHBOARD_PLIST_BACKUP="${backup}"
      fi
      # @GHOST_SUSPENSION_RECORD@ declares known, unmovable zero-job queued runs
      # (AGENTS.md: a suspended state must be DECLARED, never inferred).
      # PRECEDENCE — a reinstall without the env var must NOT silently clear an
      # existing declaration, or the cleaners go permanently red again:
      #   1. EZGHA_SUSPENSION_RECORD explicitly set (incl. empty) -> use it
      #   2. otherwise carry over the value from the installed plist
      #   3. otherwise empty (fail-closed, the safe default)
      GHOST_REC="${EZGHA_SUSPENSION_RECORD-__UNSET__}"
      if [[ "${GHOST_REC}" == "__UNSET__" ]]; then
        # python3 plistlib is portable; PlistBuddy is the macOS fallback.
        if [[ -f "${dest}" ]] && command -v python3 >/dev/null 2>&1; then
          GHOST_REC="$(python3 - "${dest}" <<'PYPLIST' 2>/dev/null || true
import plistlib, sys
try:
    d = plistlib.load(open(sys.argv[1], "rb"))
except Exception:
    raise SystemExit
env = d.get("EnvironmentVariables") or {}
sys.stdout.write(env.get("EZGHA_SUSPENSION_RECORD", ""))
PYPLIST
)"
        elif [[ -f "${dest}" ]] && /usr/libexec/PlistBuddy -c \
             "Print :EnvironmentVariables:EZGHA_SUSPENSION_RECORD" "${dest}" >/dev/null 2>&1; then
          GHOST_REC="$(/usr/libexec/PlistBuddy -c \
             "Print :EnvironmentVariables:EZGHA_SUSPENSION_RECORD" "${dest}" 2>/dev/null || true)"
        else
          GHOST_REC=""
        fi
      fi
      GHOST_SUSPENSION_RECORD_SED="$(sed_escape "${GHOST_REC}")"
      sed -e "s|@HOME@|${HOME_SED}|g" -e "s|@SCRIPTS_DIR@|${SCRIPTS_DIR_SED}|g" \
          -e "s|@SCRATCH_ROOT@|${SCRATCH_ROOT_SED}|g" \
          -e "s|@GHOST_SUSPENSION_RECORD@|${GHOST_SUSPENSION_RECORD_SED}|g" "$tmpl" > "$candidate"
      if [[ "${label}" == "${DASHBOARD_LABEL}" && -n "${DOCKER_HOST_OVERRIDE:-}" ]]; then
        python3 - "$candidate" "$DOCKER_HOST_OVERRIDE" 9>&- <<'PY'
import plistlib
import sys
from pathlib import Path

path = Path(sys.argv[1])
payload = plistlib.loads(path.read_bytes())
payload["EnvironmentVariables"]["DOCKER_HOST"] = sys.argv[2]
with path.open("wb") as handle:
    plistlib.dump(payload, handle, sort_keys=False)
PY
      fi
      verify_rendered_plist "$candidate" || { rm -f "$candidate"; exit 1; }
      if [[ "${label}" == "${COST_ALERT_LABEL}" ]]; then
        prepare_cost_alert_upgrade "$label" "$dest" "$candidate" "$backup" || exit 1
        had_prior="${COST_ALERT_HAD_PRIOR_PLIST}"
        if ! verify_scripts_exist "$candidate"; then
          rm -f "$candidate" "$backup"
          restore_cost_alert_script
          if [[ "${COST_ALERT_PRIOR_LOADED}" -eq 1 && -f "$dest" ]]; then
            launchctl load "$dest" || echo "ERROR: restored prior script but could not reload it: $dest" >&2
          fi
          exit 1
        fi
      else
        verify_scripts_exist "$candidate" || { rm -f "$candidate"; exit 1; }
        if [[ -f "$dest" ]]; then
          cp -p "$dest" "$backup"
          had_prior=1
          if launchctl unload "$dest" 2>/dev/null; then
            [[ "${label}" != "${DASHBOARD_LABEL}" ]] || DASHBOARD_PRIOR_UNLOADED=true
          fi
        fi
      fi
      if [[ "${label}" == "${DASHBOARD_LABEL}" ]]; then
        DASHBOARD_HAD_PRIOR="${had_prior}"
      fi
      mv "$candidate" "$dest" || {
        rc=$?
        rm -f "$candidate"
        if [[ "${label}" == "${DASHBOARD_LABEL}" ]]; then
          exit "$rc"
        fi
        if [[ "${label}" == "${COST_ALERT_LABEL}" ]]; then
          restore_cost_alert_script
          if [[ "$had_prior" -eq 1 && -f "$backup" ]]; then
            mv "$backup" "$dest" || true
          fi
          if [[ "${COST_ALERT_PRIOR_LOADED}" -eq 1 && -f "$dest" ]]; then
            launchctl load "$dest" || \
              echo "ERROR: restored prior plist but could not reload it: $dest" >&2
          fi
        elif [[ "$had_prior" -eq 1 && -f "$backup" ]]; then
          mv "$backup" "$dest" || true
          launchctl load "$dest" 2>/dev/null || true
        fi
        rm -f "$backup"
        exit "$rc"
      }
      [[ "${label}" != "${DASHBOARD_LABEL}" ]] || DASHBOARD_REPLACEMENT_INSTALLED=true
      echo "installed: $dest"
      launchctl load "$dest" || {
        rc=$?
        if [[ "${label}" == "${DASHBOARD_LABEL}" ]]; then
          exit "$rc"
        fi
        rm -f "$dest"
        if [[ "${label}" == "${COST_ALERT_LABEL}" ]]; then
          restore_cost_alert_script
        fi
        if [[ "$had_prior" -eq 1 ]]; then
          mv "$backup" "$dest"
          if [[ "${label}" != "${COST_ALERT_LABEL}" || "${COST_ALERT_PRIOR_LOADED}" -eq 1 ]]; then
            launchctl load "$dest" || \
              echo "ERROR: restored prior plist but could not reload it: $dest" >&2
          fi
        fi
        exit "$rc"
      }
      if ! launchctl print "gui/$(id -u)/${label}" >/dev/null; then
        echo "ERROR: launchctl did not register ${label}" >&2
        if [[ "${label}" == "${DASHBOARD_LABEL}" ]]; then
          exit 1
        fi
        launchctl unload "$dest" 2>/dev/null || true
        rm -f "$dest"
        if [[ "${label}" == "${COST_ALERT_LABEL}" ]]; then
          restore_cost_alert_script
        fi
        if [[ "$had_prior" -eq 1 ]]; then
          mv "$backup" "$dest"
          if [[ "${label}" != "${COST_ALERT_LABEL}" || "${COST_ALERT_PRIOR_LOADED}" -eq 1 ]]; then
            launchctl load "$dest" || \
              echo "ERROR: restored prior plist but could not reload it: $dest" >&2
          fi
        fi
        exit 1
      fi
      rm -f "$backup"
      if [[ "${label}" == "${DASHBOARD_LABEL}" ]]; then
        commit_dashboard_install
      elif [[ "${label}" == "${COST_ALERT_LABEL}" ]]; then
        commit_cost_alert_install
      fi
      echo "loaded: $label"
    done
    ;;
  remove)
    acquire_install_lock || exit 1
    trap rollback_on_exit EXIT
    for tmpl in "${templates[@]}"; do
      [[ -f "$tmpl" ]] || continue
      label="$(basename "$tmpl" .plist.template)"
      dest="${TARGET_DIR}/${label}.plist"
      if [[ -f "$dest" ]]; then
        launchctl unload "$dest" 2>/dev/null || true
        rm -f "$dest"
        echo "removed: $dest"
      fi
    done
    rm -rf "${SCRIPTS_DIR:?}"
    echo "removed: ${SCRIPTS_DIR}"
    ;;
  status)
    launchctl list | grep -i "org.jleechanorg.ezgha" || echo "no ezgha launchd jobs loaded"
    ;;
  *)
    echo "usage: $0 {install [label]|remove|status}" >&2
    exit 2
    ;;
esac
