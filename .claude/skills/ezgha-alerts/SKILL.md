---
name: ezgha-alerts
description: Reference for ez-gh-actions host-health Slack/SMS alerting (bead jleechan-v8ms), CI queue-wait Slack+SMS alert, and GitHub Actions cost & hosted-macOS billing alert, including policies, fallback behavior, and recovery commands.
---

## Host-health Slack notifications and SMS scope (bead jleechan-v8ms)
`scripts/ezgha-host-health-alert.sh` runs every 2 minutes on jeff-ubuntu (crontab, installed by
`scripts/install-host-health-alert-cron.sh`) and via the launchd agent
`org.jleechanorg.ezgha-host-health-alert` on the Mac. It writes to the Cloud Logging log
`ezgha-runner-alerts`, which feeds two cause-scoped Cloud Monitoring policies routed to Slack only:

- `cause=fleet` → `[CRITICAL] ezgha: GitHub Actions Runners Down Alert` to Slack (service down, Docker
  unreachable, or 0 local runner containers). This is a per-host capacity signal, not proof of a
  global product P0; peer-only problems are separate warnings.
- `cause=disk` → logged at WARNING while the breach is inside the self-heal window
  (`HEALTH_ALERT_DISK_PAGE_AFTER_MIN`, 15 min) because ezgha's disk admission pause plus the
  scratch reclaimer normally clear it; escalates to ERROR and pages
  `[CRITICAL] ezgha: host disk below safety floor` to Slack only when the breach persists past that
  window or free space drops under `HEALTH_ALERT_DISK_EMERGENCY_GB` (15 GB).

Consequence of the 2026-10-28 incident this classifies: a disk verdict used to be written as
`status=DOWN`/`severity=ERROR`, so the single "Runners Down" policy matched it and paged the
operator every ~10 minutes for three hours while 16-19/20 runners were online and executing jobs.
The 30-minute throttle never engaged because the state file lived in `/tmp` and the scratch
reclaimer archived it; state now lives under `$HOME/.local/state/ezgha/`.

The offline-runner-with-queued-work policy is also Slack-only; its legacy JSON filename is retained
for installer compatibility. SMS remains restricted to the separately governed stable P0 route, the TestFlight monitor's
three-consecutive-automatic-push-failure exception, and the queue-wait alert below (operator
instruction 2026-11-24, overriding the earlier no-SMS-for-queue rule). Do not add an SMS channel to
fleet, disk, other queue, or API-blind operational diagnostics (the queue-wait alert's own `--test-alert` is the one TEST entry that texts, by design, to prove the path).

### CI queue-wait alert (`scripts/queue-wait-alert.sh`, Slack + SMS)
Runs every 5 min on jeff-ubuntu (cron, `scripts/install-queue-wait-alert-cron.sh`). When the oldest
queued **job** (not run: run-level age includes concurrency waits) has waited >20 min
(`QUEUE_WAIT_MIN`) for 2 consecutive checks, it writes an ERROR `source=queue-wait-alert` entry to
`ezgha-runner-alerts`; metric `queue_wait_alert_count` drives policy
`[CRITICAL] ezgha: CI queue backed up` to the Slack channel and the "WorldAI operator critical SMS"
channel (`launchd/queue-wait-alert-policy.json`). One alert per 30 min. Jobs aimed at a parked leg
(`MAC_RUNNER_DISABLED=1`, set by the cron installer while the Mac fleet is parked, bead jleechan-hxz0)
are excluded like `doctor-runner` does, so unservable work never texts; queued and in-progress runs are
checked, at most 60 per run (`WARNING TRUNCATED` beyond that). GitHub API failure logs WARNING BLIND,
which never texts. Normal pickup is seconds, so 20 min is a real backlog. Apply with
`OPERATOR-ONLY: ./scripts/queue-wait-alert.sh --ensure-gcp-policy`; `OPERATOR-ONLY: ./scripts/queue-wait-alert.sh --test-alert`
sends one real text.

Apply the policies (idempotent) with `OPERATOR-ONLY: ./scripts/ezgha-host-health-alert.sh --ensure-policies`.
Audit a verdict without touching GCP using `--dry-run` plus the `HEALTH_ALERT_*` env overrides
documented in the script header.

### GitHub Actions cost & hosted-macOS alert (`org.jleechanorg.ezgha-gh-actions-cost-alert`)
`scripts/gh-actions-cost-alert.sh` runs hourly (`StartInterval=3600`) via
`launchd/org.jleechanorg.ezgha-gh-actions-cost-alert.plist.template`, querying
`/organizations/${ALERT_ORG}/settings/billing/usage?year=YYYY&month=MM` (plus `year=YEST_YEAR&month=YEST_MONTH&day=YEST_DAY` on day-1 month rollover so `YESTERDAY_UTC` is never dropped; if the rollover lookup fails, today/MTD current-month data is still evaluated in `billing_api_partial` mode with `api_failures` incremented) across both yesterday UTC and
today UTC for `product=="actions"`. It evaluates gross spend (`DAILY_GROSS_WARN_USD=25`,
`MTD_GROSS_WARN_USD=250`), hosted macOS minutes (`DAILY_MACOS_MIN_WARN=60`), and net billed spend
(`DAILY_NET_WARN_USD=10`, `MTD_NET_WARN_USD=40`), routing `jsonPayload.source="gh-actions-cost-alert"`
to the dedicated Slack-only policy `[CRITICAL] GitHub Actions cost or hosted macOS spike` (never
`cause=fleet`). Primary billing calls use `GH_BILLING_TOKEN` or user `gh` keyring auth (never passing
`~/.config/ezgha/gh_token` to `/settings/billing/usage`, because GitHub App `4245332` lacks
`organization_administration=read`). All `gh`/`gcloud` calls are bounded by wall-clock timeouts (`GH_CALL_TIMEOUT_SEC=30`, `GCLOUD_CALL_TIMEOUT_SEC=30`), and `STATE_FILE` updates are serialized via kernel `fcntl.flock` on `${STATE_FILE}.flock` (auto-released on crash/`SIGKILL`, emitting `WARNING BLIND` on `LOCK_TIMEOUT` before exiting `4`). If `STATE_FILE` is empty (`0`-byte), multi-object, corrupt JSON, non-object JSON, or contains non-integer/fractional/negative/boolean `.sent` or counter values, the script resets it to `{"sent":{},"last_sent":0,"api_failures":0,"last_blind":0}`, schedules `BLIND` (`corrupt_state_file_reset`), and continues monitoring—reporting `STATE_FILE was corrupt and reset` separately from consecutive billing failures (`; ALSO STATE_FILE was corrupt and reset` when combined with a simultaneous `ERROR` breach notification, or a single `WARNING BLIND` if no breach fires). When personal `core.remaining < 50` or `/settings/billing/usage`
fails/403, a bounded gross-only App-token fallback (`APP_TOKEN_FILE=~/.config/ezgha/gh_token`,
`MAX_APP_API_CALLS=60`) prioritizes org repos by `pushed` without excluding stale-push repos, includes `in_progress` and recently updated runs (`>= YESTERDAY_UTC`), paginates `/jobs?filter=all&per_page=100` within budget, splits/clips each job's `[started_at, completed_at]` interval across `[YESTERDAY_UTC, TODAY_UTC]` UTC midnight boundaries (capping apportioned day minutes per job at `ceil(total_job_sec / 60)`), and prices standard `macos-latest`/`macos-13..15*`/`macos-26*` (`$0.062/min`), `ubuntu-latest`/`ubuntu-20.04..24.04` (`$0.006/min`), and `windows-latest`/`windows-2019..2025` (`$0.010/min`) runners at baseline rates while larger/custom hosted labels (including `xcode-*`) are marked unpriced (`partial`) and any non-self-hosted `macos-*`/`xcode-*` label still counts toward `DAILY_MACOS_MIN_WARN`. Daily `NET_SPEND_BREACH` ranks `top_net_repo` by `.netAmount` separately from gross `top_repo`. It collects all due breaches per run into one combined `ERROR` notification (`breach_keys`, using `MULTI_BREACH` when queued breach status names differ—whereas two breaches with the same status name, e.g. yesterday+today `COST_SPIKE`, retain `COST_SPIKE`—and folding any simultaneous `BLIND` condition into that single alert so the 300s policy rate limit cannot drop simultaneous breaches or `BLIND`, with Cloud Monitoring `labelExtractors` exposing `${log.extracted_label.status}` and `${log.extracted_label.detail}` in Slack documentation) and marks `.sent` keys atomically only after `gcloud logging write` succeeds. Only a full authoritative `/organizations/.../settings/billing/usage`
read + parse resets `api_failures=0`; any skip, partial rollover, or failure persists `api_failures` before alert writes and emits `WARNING BLIND`
at `MAX_API_FAILURES=3` even if partial App fallback ran.
- **Recovery / setup (OPERATOR-ONLY):**
  - Provision `~/.config/ezgha/gh_token` beforehand via the GitHub App token refresher (see `docs/gh-app-token.md`) so the App-token fallback is available if primary billing auth returns 403; the targeted `install org.jleechanorg.ezgha-gh-actions-cost-alert` step does not create `~/.config/ezgha/gh_token`.
  - Bulk `launchd/install-launchagents.sh install` skips `org.jleechanorg.ezgha-gh-actions-cost-alert` on hosts where its plist is not yet installed (it is an org-singleton monitor, not a per-Mac daemon; pass `install org.jleechanorg.ezgha-gh-actions-cost-alert` explicitly or `EZGHA_INSTALL_COST_ALERT_BULK=1`, while existing plists upgrade in place); `install` and `remove` serialize via kernel `fcntl.flock` on `~/.local/state/ezgha/install-launchagents.flock` (`INSTALL_LOCK_TIMEOUT_SEC=30`), closing FD 9 inside `launchctl`.
  - `OPERATOR-ONLY: ./scripts/gh-actions-cost-alert.sh --ensure-gcp-policy` (creates/updates the dedicated Slack policy)
  - `OPERATOR-ONLY: ./launchd/install-launchagents.sh install org.jleechanorg.ezgha-gh-actions-cost-alert`
  - Inspect `/tmp/ezgha-gh-actions-cost-alert.log` and `~/.local/state/ezgha/gh-actions-cost-alert.json` if `BLIND` fires (check `gh auth status` and `gh api rate_limit`).
