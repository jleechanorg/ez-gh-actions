---
name: ezgha-self-healing
description: Operator and agent self-healing recipes for ez-gh-actions: low container count (Gate 3), queued ghost workflow runs, service/Colima VM recovery, attach-disk lock, runner dashboard publisher, and cache warmer/mirror recovery.
---

## Common self-healing recipes

### Gate 3 FAIL: container count low
1. Check for stale containers: `docker ps --filter label=ezgha=managed --format '{{.Names}} {{.Image}}'`
2. Check journal: `journalctl --user -n 40 -u ezgha.service`
3. If you see `docker run failed: Conflict. The container name ... is already in use`:
   - Run: `docker rm -f <container-name>` to unblock the slot
   - Daemon has built-in failsafe since commit `c6defc7` that runs `docker rm -f` before each `docker run`
4. If slot file is wedged: `rm ~/.config/ezgha/slot_assignments.toml` then `systemctl --user restart ezgha.service`

### Queued ghost workflow runs
This is a manual operator-recovery recipe; the scheduled queue trimmer and reaper remain the automatic callers. Within each apply pass, classify a ghost only after a fresh cancellation attempt returns HTTP 409 with the expected “has not been queued yet” refusal and a fresh `/jobs` query confirms zero jobs. Other 409s, a run with jobs, or unreadable job state are cleaner failures. After that run is confirmed as a ghost, do not try other mutation endpoints for it during that pass.

The cleaner does not persist a ghost skip across passes. A later scheduled pass reevaluates a still-queued run through the same cancellation-and-job-probe path. For a confirmed zero-job ghost, the available manual choices are a GitHub Support request or retaining the cohort as explicitly acknowledged. Do not recommend deleting its source branch: the linked Bead jleechan-b4pg records that this did not remove the runs.

Track the acknowledged cohort, start date, and restore condition in its owning Bead. Set `EZGHA_SUSPENSION_RECORD` only when that record exists; unset keeps the cleaner fail-closed. Escalation occurs when the oldest ghost reaches 14 days or the distinct per-repository count reaches 200.

Restore after every recorded ghost run ID is no longer queued; a repository-wide queue total of zero is not required. Close the Bead and reinstall both agents with `EZGHA_SUSPENSION_RECORD=""` (keeping the template placeholders intact) so both installers explicitly clear the previously installed record in the generated plists.

### Service down
```bash
systemctl --user restart ezgha.service
systemctl --user status ezgha.service
```

### Colima VM down
```bash
limactl start colima
```

### `colima start` fails: `failed to run attach disk "colima", in use by instance "colima"`

Symptom: the daemon exits with `no usable backend found — docker daemon is not
reachable`, the launchd job disappears from `launchctl list`, and every later
`colima start` fails within a second with the attach-disk fatal above. 0/N mac
runners, indefinitely.

Root cause: a `colima start`/`restart` killed mid-flight leaves the Lima data
disk locked (`~/.colima/_lima/_disks/colima/in_use_by`), so no subsequent start
can attach it. The daemon's own restart path can create this state: its
`BACKEND_RESTART_COMMAND_TIMEOUT` (45s) is shorter than a cold vz boot plus
provisioning, so on a host that has just rebooted the daemon kills its own
recovery attempt and wedges the VM. Observed 2026-10-29: reboot at 16:12, disk
locked at 18:42, fleet at 0/4 mac runners until 18:53.

OPERATOR-ONLY remediation (verify the instance really is stopped first with
`LIMA_HOME=~/.colima/_lima limactl list`):
```bash
LIMA_HOME=~/.colima/_lima limactl disk unlock colima
colima start            # ~30s when the lock is the only problem
ezgha install-service    # relaunch the daemon once docker is reachable
```
Never kill a `colima start` on a short timeout — that is what creates this
lock. Tracked by bead jleechan-9p0g.

### Runner dashboard publisher recovery
- **launchd load failure:** a failed first install removes its candidate; a
  failed upgrade restores and attempts to reload the prior plist. Fix the
  printed cause, confirm the prior job is still loaded, then retry only the
  dashboard agent with
  `bash launchd/install-launchagents.sh install org.jleechanorg.ezgha-runner-dashboard`;
  do not hand-load a candidate or partial plist.
- **Stale dashboard output:** inspect
  `~/.local/state/ezgha/runner-dashboard.stderr.log` and fix the reported probe
  or output-directory error. `--publish` writes atomically to the non-git sink
  `~/.local/state/ezgha/runner-dashboard` (override with
  `EZGHA_DASHBOARD_OUTPUT_DIR`) instead of committing to `gh-pages`. For
  transient failures, launchd retries automatically every 600 seconds; run
  `~/.local/libexec/ezgha/publish_runner_dashboard.sh --publish` only when an
  immediate post-fix check is needed.
- **Ownership-marker refusal:** keep the failure closed. Manually inspect who
  owns the configured output directory and resolve that ownership before
  retrying; never auto-create the marker, delete existing content, or overwrite
  an unowned directory.

### Runner cache warmer & read-only mirror/wheelhouse/npm cache recovery
- **Low-disk `reap_only` pruning:** when free disk drops below
  `limits.min_free_disk_gb + 5` GiB, the scheduled warmer
  (`ezgha-cache-warm.timer` on Linux / `org.jleechanorg.ezgha-cache-warm` on
  macOS) automatically skips new git mirror clones, npm cache refreshes, and
  wheel downloads while still reaping expired retired mirror generations and
  pruning older `.whl` versions (`EZGHA_WHEELHOUSE_KEEP_VERSIONS`, default `2`).
- **Stale or missing warmer unit:** inspect
  `~/.local/state/ezgha/cache-warm-launchd.log` (macOS) or the
  `ezgha-cache-warm.service` user journal (Linux). Reinstall or trigger a warm
  pass via `OPERATOR-ONLY: bash launchd/install-launchagents.sh install org.jleechanorg.ezgha-cache-warm`
  on macOS or `OPERATOR-ONLY: systemctl --user restart ezgha-cache-warm.service`
  on Linux. Containers mount the git mirrors, wheelhouse, and npm cache
  (`npm_cache_host_path`) read-only and fail open when absent; runner images
  also bake `/opt/hostedtoolcache` (`Node 20/22`, `Python 3.11/3.12`, `gcloud`).
