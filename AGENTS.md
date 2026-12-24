# ez-gh-actions — Agent Instructions

- **Startup file cap:** Keep `AGENTS.md` **<=200 lines and <24,000 bytes** (extract detailed specs, procedures, and runbooks into repo-local `.claude/skills/<name>/SKILL.md`).
- **Single source of truth:** `CLAUDE.md` and `GEMINI.md` are direct symlinks to `AGENTS.md`. Edit `AGENTS.md` only; never replace either symlink with a copy.

## Project overview
`ezgha` is a Rust CLI that manages ephemeral self-hosted GitHub Actions runners using Docker JIT registration. One binary; installs as a user systemd service.

## Fleet capacity standard — no excuses, prove per-slot execution
The fleet MUST run its full configured capacity: **20 Linux** (ez-runner-c-1..20 on jeff-ubuntu) + **4 Mac** (ez-mac-runner-h-1..4) = **24 runners**, and **EVERY one must be proven EXECUTING a real GitHub Actions job** — a `Runner.Worker` process, verified via `docker top <container>`. Anything less than 24/24 executing is **BROKEN**: root-cause and fix it. Do NOT explain a shortfall away as "churn", "normal ephemeral cycling", "counting artifacts", or "the API is just lying". Assume the capacity SHOULD be full and PROVE it per-slot.

> **Mac docker fleet is DISABLED as of 2026-11-18** — `count = 0` in the live `~/.config`-side config and in `config/config.toml.mac.example`. The contract above therefore reads **20 Linux / 20 total** until it is restored; a 20/20 Linux fleet is the correct full state, not a Mac shortfall. Reason: the four containers held ~200% CPU on the host (Colima VM at 233%, load avg 546, 20k threads) and starved the active cmux agent lanes. Declare it with `MAC_RUNNER_DISABLED=1 ./doctor-runner` and `EZGHA_SUSPENSION_RECORD=jleechan-hxz0` so the parked leg prints as intentionally DISABLED rather than a host outage. To restore: set `count = 4` in both files, re-enable the `org.jleechanorg.ezgha` launchd job, and start Colima. Also rerun `QUEUE_WAIT_ALERT_MAC_DISABLED=0 ./scripts/install-queue-wait-alert-cron.sh` so the queue-wait alert stops excluding Mac-labelled jobs. Never infer this opt-out from live docker state.
- **The GitHub API CANNOT be trusted for fleet state.** Under the secondary rate limit it returned TRUNCATED/partial data — during the prior 22-runner contract, the same fleet was reported as 7 / 11 / 16 / 19 / 22 across calls minutes apart. Use LOCAL `docker top` / `docker ps` for `Runner.Worker`-per-slot as the source of truth, never API counts.
- **`./doctor-runner` is authoritative** (`./doctor.sh` is LEGACY/BROKEN on docker 27+ — see bead ez-gh-actions-91r — kept only as a back-reference). It enforces per-slot activity truth with a 4-state model: EXECUTING (job+repo+run URL+elapsed evidence) / IDLE-OK (nothing queued, or queued for less than `IDLE_STARVED_THRESHOLD_MIN`=5min — healthy) / IDLE-STARVED (queued >=5min — defect) / DOWN (no container — defect). A busy fleet must never measure as dead — the motivating defect this replaced was a tail-grep on "Listening for Jobs" that read a fully-busy fleet as 0/16 healthy. Run it; fix any DOWN or IDLE-STARVED slot before declaring the fleet healthy.
- **A deliberately parked platform is DISABLED, not DOWN** (bead jleechan-hxz0). One leg can be intentionally suspended (e.g. the Mac fleet is off while work runs on Linux + cmux Cloud). That is a decision, not an outage, and the two must never render the same way — otherwise a healthy 20/20 Linux fleet reads RED forever and nothing can tell a deliberate suspension from a crashed host. Declare it explicitly: `MAC_RUNNER_DISABLED=1 ./doctor-runner` (from a Linux/macOS doctor) or `REMOTE_LINUX_DISABLED=1` (from a macOS doctor). The opted-out leg prints `intentionally DISABLED (operator opt-out)`, contributes 0 slots to the contract, and adds 0 criticals. It is **never** inferred from live launchd/docker state — a daemon that died on its own also reads as "not running" — so an unset opt-out keeps today's fail-closed behavior. Record each suspension with its start date and restore condition in the bead or roadmap note that owns it, so the opt-out cannot quietly become a permanent capacity reduction. Name that record when you declare the opt-out (`EZGHA_SUSPENSION_RECORD=<bead-id>`); `./doctor-runner` prints the pointer on every parked run and **warns when it is missing** (`EZGHA_SUSPENSION_RECORD=none`), because the Mac leg sat parked from 2026-10-29 with no written record anywhere until a 2026-11-07 audit found it.
- Known failure mode: a rate-limited monitor in the single-threaded serve loop can starve `ensure_count` so runners aren't respawned (fleet silently drops below 20). See beads ez-gh-actions-yrt (backoff/circuit-breaker), zai (dedup), nuk (GitHub App).

## Key files
- `src/docker_backend.rs` — core runner lifecycle (slot allocation, container management)
- `src/github.rs` — GitHub API calls (JIT config, runner registration, conflict resolution)
- `src/main.rs` — CLI entry point
- `~/.config/ezgha/config.toml` — runtime config (do NOT commit this)
- `doctor-runner` — authoritative fleet health check script (`doctor.sh` is a deprecated back-reference, broken on docker 27+)
- `scripts/ci_triage.py` — read-only evidence packet for a failed or stuck CI run, for cloud agents with no host access (`--pr N` or `--run ID`); design in `docs/design/cloud-ci-triage.md`
- `docs/verify-exit-criteria.sh` — ironclad exit criteria checker (Gates 0–10)
- `Dockerfile.runner` — custom runner image with `gh` + `jq` pre-installed
- `.claude/skills/ezgha-doctor/SKILL.md` — diagnostic + self-healing recipes
- `.claude/commands/doctor-ezactions.md` — `/doctor-ezactions` slash command (`.claude/commands/doctor.md` is a deprecation stub pointing here)

## Repo-local skills (read before touching these areas)

| Area | Skill |
| --- | --- |
| Fleet diagnosis & repair (`doctor-runner`) | [ezgha-doctor](.claude/skills/ezgha-doctor/SKILL.md) |
| Ghost queued workflow runs | [ezgha-ghost-reap](.claude/skills/ezgha-ghost-reap/SKILL.md) |
| Installing & debugging `ezgha` | [ezgha-install](.claude/skills/ezgha-install/SKILL.md) |
| Real CI queue depth & pickup wait | [ezgha-queued-status](.claude/skills/ezgha-queued-status/SKILL.md) |
| Behavioral install-time gate checks | [install-gate-checks](.claude/skills/install-gate-checks/SKILL.md) |
| Workspace mount & virtiofs tar wrapper (bead `jleechan-93cf`) | [ezgha-virtiofs-workspace](.claude/skills/ezgha-virtiofs-workspace/SKILL.md) |
| Common self-healing recipes (Gate 3, ghosts, Colima, dashboard, cache) | [ezgha-self-healing](.claude/skills/ezgha-self-healing/SKILL.md) |
| Scratch vs `/tmp` for agent workspaces (bead `jleechan-0yic`) | [ezgha-scratch-workspaces](.claude/skills/ezgha-scratch-workspaces/SKILL.md) |
| Host-health, queue-wait & Actions cost alerts (Slack/SMS scope) | [ezgha-alerts](.claude/skills/ezgha-alerts/SKILL.md) |
| Native macOS CI runner (`mac-native-ci-1`) | [ezgha-native-macos-runner](.claude/skills/ezgha-native-macos-runner/SKILL.md) |

## Custom runner image (IMPORTANT)
The config must use `ezgha-runner:latest` (built from `Dockerfile.runner`), NOT the bare `ghcr.io/actions/actions-runner:latest` image.
The bare upstream image lacks `gh` and `jq`, causing workflows to fail with exit code 127.

**`./install.sh` now builds this image automatically** (added 2026-07-16) whenever `Dockerfile.runner` is present and the docker daemon is reachable — this is the fix for a recurring outage class where VM recreation (disk pressure, `colima delete`, a fresh machine) silently drops the image and the daemon refuses to spawn runners with "could not measure daemon free disk … image missing?".

To rebuild manually after changes to `Dockerfile.runner`:
```bash
DOCKER_BUILDKIT=0 docker build -f Dockerfile.runner -t ezgha-runner:latest .
```
Use `DOCKER_BUILDKIT=0` (legacy builder), not the BuildKit default — BuildKit's build-context network path hit a reproducible `python3-venv has no installation candidate` apt failure on this colima/vz setup even with `--no-cache`, while the legacy builder and a plain `docker run ... apt-get install` both succeeded immediately (bead jleechan-bl0n, 2026-07-16). Root cause not fully isolated; `DOCKER_BUILDKIT=0` is the proven-reliable path and is what `install.sh` uses.

Then update `~/.config/ezgha/config.toml`:
```toml
[runner]
image = "ezgha-runner:latest"
```

## Reproducibility discipline — no orphaned one-off fixes
Every fix applied during an incident must land in a **git-tracked** file (`install.sh`, `Dockerfile.runner`, `config/*.toml.example`, this file, README, a `.claude/skills/*` doc, or at minimum a `br` bead with the exact remediation) before the session ends. A fix that exists only as local host state (a manually rebuilt Docker image, a hand-edited `~/Library/LaunchAgents/*.plist`, a one-off `docker build`/`sysctl`/`launchctl` invocation) is **not done** — if this machine were wiped and `./install.sh` re-run on a fresh Mac, every fix from every past incident must reappear automatically. When you fix something live on the host, ask "does `install.sh` (or the daemon/config) reproduce this on a fresh machine?" — if not, encode it there before moving on, not just in a memory file or a bead comment.

## After any commit (IMPORTANT — Gate 0)
Gate 0 checks that the installed binary's embedded SHA matches the current `HEAD` commit.
**Every commit — even docs-only — advances HEAD**, so you must always rebuild after committing:

> **WHO RUNS THE DEPLOY STEPS (2–5) — single-writer rule (MANDATORY).** Steps 2–5 (`cargo install`, `systemctl restart`, `verify-exit-criteria.sh`) mutate the LIVE production fleet and are the responsibility of the **single deploy-owner** for the current session ONLY. If you are a dispatched sub-agent, a `codex exec` job, a `/sidekick` worker, or any session that is NOT the designated deploy-owner: **`cargo test` + commit + push ONLY. Do NOT run `cargo install --path .`, do NOT run `systemctl --user restart ezgha.service`, do NOT run `./docs/verify-exit-criteria.sh` (it dispatches a live canary and can auto-start units).** Hand the deploy to the deploy-owner and stop. Rationale: uncoordinated service restarts stack respawn waves and can interrupt in-flight runner registrations and operator sessions. When you dispatch a `codex`/sub-agent that commits in this repo, its prompt MUST include "commit + push only; do NOT cargo install / restart / run verify-exit-criteria.sh."

1. `cargo test` — verify all tests pass
2. `cargo install --path .` — install updated binary (embeds new HEAD SHA)
3. **Before `systemctl --user restart ezgha.service`, check `uptime` (1-min load average) and `docker ps --filter label=ezgha=managed | wc -l` (running container count). If load_1min > 12 or live containers are below 75% of configured capacity (fewer than 15 on the default 20-runner Linux host; use fewer than 11 when explicitly running rollback-14, or fewer than 8 on rollback-10), DO NOT restart — wait for reconciliation and recheck.** Mass cold respawns increase host pressure and interrupt in-flight runner registrations. This check protects the fleet regardless of which agent/session is running Gate 0 — see bead `ez-gh-actions-po2` for the durable load-aware respawn pacing fix.
   **EXCEPTION**: if containers are actively draining (dropping over consecutive checks) due to a stuck/slow serve loop — confirmed by low load plus a shrinking container count with a live in-flight `gh api` process as the daemon's child — restart IS the remediation, not the risk. Low load + a draining fleet means the loop is stuck, not busy; waiting only makes it worse. This exact scenario happened 2026-07-07 (an expensive per-tick GitHub API fetch starved `ensure_count`, draining the fleet to 0 containers) — see `queue_monitor::SERVE_LOOP_TIME_BUDGET` for the structural fix that should prevent recurrence.
4. `systemctl --user restart ezgha.service` — restart daemon
5. `./docs/verify-exit-criteria.sh` — verify all gates pass

If daemon logs show `could not measure daemon free disk … image missing?` after the restart, the VM lost `ezgha-runner:latest` (common after disk-pressure recreation) — run `./install.sh` (which rebuilds it automatically) or the manual command in "Custom runner image" above, rather than restart-looping.

## Commit conventions
Every commit subject must be prefixed with the runtime that produced it:
- `gemini/<model-id>: <subject>`
- `claude/<model-id>: <subject>`
- `human: <subject>`

**Enforced server-side for same-repository squash candidates** by the
self-hosted CI workflow, which validates each PR title (GitHub's default squash
subject) with `.githooks/commit-msg` from the trusted base SHA and reruns when
the title is edited. Fork heads are skipped before a self-hosted runner is
allocated. A merge-dialog title override remains outside this repository
workflow; preventing that requires a GitHub repository ruleset. **Enforced
locally for ordinary commits** by the same hook (bead `ez-gh-actions-jcie`).
Recognized prefixes: `claude/`, `claudem/`, `claudew/`, `gemini/`, `codex/`,
`cursor/`, `ao/`, `human` (each terminated by `:`). Opt in per-developer
with `git config core.hooksPath .githooks` — see `.githooks/README.md`.
Merge commits and `git commit --no-verify` bypass the gate.

## /doctor-ezactions command
Running `/doctor-ezactions` in this repo executes (bare `/doctor` is a deprecated alias):
1. `./doctor-runner` — fleet health check (4-state per-slot activity truth)
2. `./docs/verify-exit-criteria.sh` — ironclad exit criteria (Gates 0–10)

Self-heal any failures found before reporting.

## /harness command
Running `/harness` executes `./docs/verify-exit-criteria.sh` and audits all gates. Report PASS/FAIL per gate.

## Extracted operational runbooks (read the linked skill — all rules remain in force)

- **Workspace mount + virtiofs symlink extraction bug (Mac, bead `jleechan-93cf`):** tmpfs shadows `_actions`/`_temp`/`_tool`; `docker/tar-workspace-wrapper.sh` guards `_work` extracts via mirror-then-sync when `EZGHA_VIRTIOFS_WORKSPACE=1`. Validate mount changes with a real job or `tests/workspace_mount_symlink_extraction_test.sh`. Full spec: [ezgha-virtiofs-workspace](.claude/skills/ezgha-virtiofs-workspace/SKILL.md).
- **Common self-healing recipes:** Gate 3 low container count, queued ghost workflow runs, service/Colima VM down, `colima start` attach-disk lock (`jleechan-9p0g`), runner dashboard publisher recovery, and cache warmer/read-only mirror/wheelhouse/npm cache recovery. Full recipes: [ezgha-self-healing](.claude/skills/ezgha-self-healing/SKILL.md).
- **Scratch, not `/tmp`, for agent workspaces (bead `jleechan-0yic`):** resolve workspace/capture roots via `scratch-dir.sh` (`scripts/install_scratch_migration.py`). Note Linux `fuse2fs` caveat (`jleechan-tshq`) for git-based producers. Full policy: [ezgha-scratch-workspaces](.claude/skills/ezgha-scratch-workspaces/SKILL.md).
- **Host-health, queue-wait & Actions cost alerts (bead `jleechan-v8ms`):** `cause=fleet`/`cause=disk`/cost alerts are Slack-only; SMS is restricted to the governed P0 route, TestFlight monitor exception, and `scripts/queue-wait-alert.sh` (operator 2026-11-24). Full policies, fallbacks, and `OPERATOR-ONLY:` setup: [ezgha-alerts](.claude/skills/ezgha-alerts/SKILL.md).
- **Native macOS CI runner (`mac-native-ci-1`, label `self-hosted-native-macos`):** `scripts/setup-native-macos-runner.sh` provisions an isolated Scratch-backed runner with fail-closed fork-PR exposure checks, verified numeric-ID collision handling (never `--replace`), and `SessionCreate=true`. Full spec and `OPERATOR-ONLY:` commands: [ezgha-native-macos-runner](.claude/skills/ezgha-native-macos-runner/SKILL.md).

## Safety & Monitoring Principles
- **Canonical Prohibition on Physical-Host Reboot Primitives & Watchdog-Driven Restarts**:
  - No script, daemon, test, or automation in this repo may invoke or instruct physical-host reboot, shutdown, or forced panic primitives (`reboot`, `shutdown`, `poweroff`, `halt`, `init 0/6`, `/proc/sysrq-trigger`, `kernel.panic=10`, etc.).
  - No external watchdog timer or external watchdog daemon may be configured or deployed to force host reboots or service restart loops.
  - Recovery authority belongs strictly to the child layer (ordinary container replenishment, process `Restart=on-failure`, graceful shutdown handling, and manual operator recovery), never host reboot authority.
- **Self-Outage Prevention Principle**: A safety, health, or monitoring mechanism must not be able to cause the outage or failure it is designed to guard against.
- **Blast-Radius & Interaction Review**: Any change to a threshold, health-check, watchdog configuration, restart policy, resource limit, or monitor cadence must be accompanied by an evaluation of its blast radius and interaction with other components. The change description must state the normal peak of the bounded metric and verify a safe remaining margin.
- **VM/backend lifecycle is deploy-owner-only**: `colima stop/delete`, `limactl stop/delete/factory-reset`, `docker system/image prune`, and `docker context rm/use` are covered by the same single-writer rule as deploy steps 2–5. Two 2026-07-14 incidents: a read-only verifier subagent ran `colima stop --force` and killed the prod VM mid-recovery (bead jleechan-rvv1); a prune-class action deleted `ezgha-runner:latest` while the fleet was down (in-use images survive a prune, the idle runner image does not — bead jleechan-kobt). A short-timeout `colima start` killed mid-flight also CREATES the "vz driver is running but host agent is not" stale state.
- **Never quote executable remediation commands in agent-consumed text**: Log messages, error strings, subagent prompts, and verifier claims must describe remediation ("force-stop then restart the VM"), not embed the runnable command — agents execute quoted commands with collateral damage. When a runnable command is genuinely needed in docs, prefix it `OPERATOR-ONLY:`. Applies to daemon log strings too (a `docker system prune` suggestion in an ensure_count error is an image-deletion instruction to any agent chasing disk pressure).

## Safety rails
- Never run `git add -A` — stage only files you changed
- Always push after finishing any unit of work
- Never modify `~/.config/ezgha/config.toml` without also restarting the service

## Standards & reviews
- **Repo-local `/code-standards`** lives at `.claude/commands/code-standards.md` and layers ten repo-specific gates (fleet capacity 24/24, single-writer, layered-design, self-outage prevention, blast-radius, self-healing recipes, honest gates, automation-callers, no-silent-underprovisioning, test isolation) on top of the user-scope `~/.claude/commands/code-standards.md` (ZFC + ponytail). New code must pass repo-local /code-standards before merge.
- **Blast radius required** for any change to a threshold, health-check, watchdog configuration, restart policy, resource limit, or monitor cadence: PR description must state the normal peak of the bounded metric and verify a safe remaining margin (per "Safety & Monitoring Principles" above). Cold reviewers REJECT otherwise — proven pattern (PR #53 drain deadline was checked between slots but not inside in-flight gh DELETE; caught 2026-07-10).
