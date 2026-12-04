use anyhow::{Context, Result};
use directories::ProjectDirs;
use serde::{Deserialize, Serialize};
use std::num::NonZeroU64;
use std::path::PathBuf;

use crate::platform::Platform;

/// The only config schema version this binary understands. Bump when the
/// on-disk format changes incompatibly; `load()` refuses anything else rather
/// than silently mis-reading fields.
const CURRENT_VERSION: u32 = 1;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Config {
    pub version: u32,
    /// Optional directory for mutable daemon state such as serve.lock and
    /// slot_assignments.toml. Defaults to the standard ezgha config dir.
    #[serde(default)]
    pub state_dir: Option<PathBuf>,
    pub github: GithubConfig,
    pub runner: RunnerConfig,
    pub limits: Limits,
    pub policy: Policy,
    /// Persistent per-slot and fleet-wide admission circuit policy. This is
    /// intentionally separate from alert streaks: it controls whether new
    /// containers may be started, never VM or host lifecycle.
    #[serde(default)]
    pub failure_ladder: FailureLadderConfig,
    #[serde(default)]
    pub alert: AlertConfig,
    #[serde(default)]
    pub queue_monitor: QueueMonitorConfig,
    #[serde(default)]
    pub canary: CanaryConfig,
    #[serde(default)]
    pub invariant_sampler: InvariantSamplerConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct FailureLadderConfig {
    /// Failed local starts for one slot within the rolling window before its
    /// circuit opens.
    #[serde(default = "default_slot_failure_threshold")]
    pub slot_failure_threshold: u32,
    /// Rolling window used to count local start failures.
    #[serde(default = "default_slot_failure_window_secs")]
    pub slot_failure_window_secs: u64,
    /// How long an opened slot is excluded from allocation.
    #[serde(default = "default_slot_cooldown_secs")]
    pub slot_cooldown_secs: u64,
    /// Concurrent distinct open slots that pause all new admissions. At
    /// runtime this is capped to the configured runner count for small legacy
    /// fleets, so the default of three remains reachable for 1-2 slot configs.
    #[serde(default = "default_fleet_open_slot_threshold")]
    pub fleet_open_slot_threshold: u32,
    /// How long a fleet admission pause lasts before a gradual retry.
    #[serde(default = "default_fleet_cooldown_secs")]
    pub fleet_cooldown_secs: u64,
}

impl Default for FailureLadderConfig {
    fn default() -> Self {
        Self {
            slot_failure_threshold: default_slot_failure_threshold(),
            slot_failure_window_secs: default_slot_failure_window_secs(),
            slot_cooldown_secs: default_slot_cooldown_secs(),
            fleet_open_slot_threshold: default_fleet_open_slot_threshold(),
            fleet_cooldown_secs: default_fleet_cooldown_secs(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct AlertConfig {
    /// How many consecutive `ensure_count` failures should trigger an alert.
    #[serde(default = "default_failure_alert_threshold")]
    pub failure_alert_threshold: u32,
    /// Re-alert cooldown in seconds for the same event class.
    #[serde(default = "default_alert_cooldown_seconds")]
    pub alert_cooldown_secs: u64,
    /// Optional Slack Incoming Webhook URL.
    pub slack_webhook_url: Option<String>,
    /// Optional Slack Bot User OAuth Token (xoxb-...).
    #[serde(default)]
    pub slack_bot_token: Option<String>,
    /// Optional Slack Channel ID or Name (e.g. C0AJ3SD5C79 or #channel).
    #[serde(default)]
    pub slack_channel: Option<String>,
    /// Optional email destination; requires `sendmail` in PATH.
    pub email_to: Option<String>,
    /// Optional sender address for `sendmail`.
    pub email_from: Option<String>,
    /// Optional durable local JSONL alert log path.
    pub log_path: Option<PathBuf>,
    /// Dead-man's switch: if no alert has been delivered within this many
    /// seconds, the daemon fires a CRITICAL self-test to prove the alert
    /// pipeline is still alive. Set to 0 to disable.
    #[serde(default = "default_deadman_threshold_seconds")]
    pub deadman_threshold_seconds: u64,
    /// Alert when registration failures exceed this burst threshold.
    #[serde(default = "default_registration_burst_threshold")]
    pub registration_burst_threshold: u32,
    /// Alert when reclaim loops exceed this burst threshold.
    #[serde(default = "default_reclaim_burst_threshold")]
    pub reclaim_burst_threshold: u32,
}

impl Default for AlertConfig {
    fn default() -> Self {
        Self {
            failure_alert_threshold: default_failure_alert_threshold(),
            alert_cooldown_secs: default_alert_cooldown_seconds(),
            slack_webhook_url: None,
            slack_bot_token: None,
            slack_channel: None,
            email_to: None,
            email_from: None,
            log_path: None,
            deadman_threshold_seconds: default_deadman_threshold_seconds(),
            registration_burst_threshold: default_registration_burst_threshold(),
            reclaim_burst_threshold: default_reclaim_burst_threshold(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct QueueMonitorConfig {
    /// Enable daemon-side queued GitHub Actions run monitoring.
    ///
    /// **Blast Radius Note**: When enabled, this actively polls the GitHub API for queued workflows.
    /// Under severe API rate-limiting conditions, this secondary polling could compete with the
    /// core runner provisioning loop for budget, though the client is configured to back off.
    #[serde(default = "default_queue_monitor_enabled")]
    pub enabled: bool,
    /// Repository to monitor as `owner/repo`. Defaults to `github.target` for repo-scoped configs.
    pub repo: Option<String>,
    /// Alert when the oldest fresh queued run is older than this many minutes.
    #[serde(default = "default_queue_tail_warn_minutes")]
    pub tail_warn_minutes: u64,
    /// Minimum seconds between queue health checks in the serve loop.
    #[serde(default = "default_queue_check_interval_seconds")]
    pub check_interval_seconds: u64,
    /// Treat queued runs older than this many hours as stale GitHub artifacts.
    #[serde(default = "default_queue_stale_hours")]
    pub stale_hours: u64,
    /// Require this many consecutive bad samples before alerting.
    #[serde(default = "default_queue_consecutive_alert_threshold")]
    pub consecutive_alert_threshold: u32,
    /// REST-budget-aware deprioritization floor (bead ez-gh-actions-4jv):
    /// when `gh api rate_limit`'s `resources.core.remaining` count drops
    /// below this value, `drive_with_fetcher`'s read-heavy fetches (queue
    /// snapshot enumeration, invariant sampler polling) are SKIPPED for that
    /// tick instead of firing, leaving headroom in the REST bucket for the
    /// critical write path (`generate_jitconfig`/runner registration, in
    /// `docker_backend::ensure_count`, which is NEVER gated by this check --
    /// it runs on its own path in `main.rs`, entirely independent of
    /// `drive_with_fetcher`). Default 500 leaves ~10% of the 5000/hr REST
    /// bucket as headroom.
    #[serde(default = "default_queue_rest_budget_floor")]
    pub rest_budget_floor: u32,
}

impl Default for QueueMonitorConfig {
    fn default() -> Self {
        Self {
            enabled: default_queue_monitor_enabled(),
            repo: None,
            tail_warn_minutes: default_queue_tail_warn_minutes(),
            check_interval_seconds: default_queue_check_interval_seconds(),
            stale_hours: default_queue_stale_hours(),
            consecutive_alert_threshold: default_queue_consecutive_alert_threshold(),
            rest_budget_floor: default_queue_rest_budget_floor(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct CanaryConfig {
    /// Enable daemon-side canary scheduling. `canary-once` can still run manually.
    #[serde(default)]
    pub enabled: bool,
    /// Minimum seconds between daemon-scheduled canary dispatches.
    #[serde(default = "default_canary_check_interval_seconds")]
    pub check_interval_seconds: u64,
    /// Repository containing the canary workflow as `owner/repo`. Defaults to `github.target` for repo-scoped configs.
    pub repo: Option<String>,
    /// Workflow file name or workflow id accepted by GitHub's workflow dispatch API.
    #[serde(default = "default_canary_workflow")]
    pub workflow: String,
    /// Git ref used for workflow_dispatch.
    #[serde(default = "default_canary_ref")]
    pub ref_name: String,
    /// Warn/alert when dispatch-to-runner-start exceeds this many seconds.
    #[serde(default = "default_canary_slo_start_seconds")]
    pub slo_start_seconds: u64,
    /// Maximum seconds a one-shot canary check waits for completion.
    #[serde(default = "default_canary_poll_timeout_seconds")]
    pub poll_timeout_seconds: u64,
    /// Seconds between canary run/job polls.
    #[serde(default = "default_canary_poll_interval_seconds")]
    pub poll_interval_seconds: u64,
    /// Optional durable JSONL canary history path.
    pub history_path: Option<PathBuf>,
}

impl Default for CanaryConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            check_interval_seconds: default_canary_check_interval_seconds(),
            repo: None,
            workflow: default_canary_workflow(),
            ref_name: default_canary_ref(),
            slo_start_seconds: default_canary_slo_start_seconds(),
            poll_timeout_seconds: default_canary_poll_timeout_seconds(),
            poll_interval_seconds: default_canary_poll_interval_seconds(),
            history_path: None,
        }
    }
}

/// E1 ironclad exit-criterion sampler (goals/2026-07-07-1920-runner-truly-healthy/
/// 02-exit-criteria-ironclad.md): evaluates INV-1 (fleet utilization) and INV-2
/// (job duration) once per tick across the hardcoded monitored-repo list in
/// `queue_monitor::MONITORED_INVARIANT_REPOS`, and appends one JSON line per
/// sample to `history_path`. This is deliberately separate from
/// `QueueMonitorConfig`, which drives a different, single-repo alerting concern.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct InvariantSamplerConfig {
    /// Enable the invariant sampler in the daemon serve loop. Defaults on
    /// (unlike `queue_monitor.enabled`) because E1 requires this running
    /// automatically without extra config-file surgery.
    #[serde(default = "default_invariant_sampler_enabled")]
    pub enabled: bool,
    /// Minimum seconds between invariant samples. Must stay <= 300 (5 min) to
    /// satisfy E1's sampling-cadence requirement; enforced in `validate()`.
    #[serde(default = "default_invariant_check_interval_seconds")]
    pub check_interval_seconds: u64,
    /// Optional override for the durable JSONL invariant-history path.
    /// Defaults to `$XDG_STATE_HOME/ezgha/invariant_history.jsonl`
    /// (`~/.local/state/ezgha/...` when XDG_STATE_HOME is unset), matching
    /// this repo's existing alerts.jsonl/canary_history.jsonl convention.
    pub history_path: Option<PathBuf>,
}

impl Default for InvariantSamplerConfig {
    fn default() -> Self {
        Self {
            enabled: default_invariant_sampler_enabled(),
            check_interval_seconds: default_invariant_check_interval_seconds(),
            history_path: None,
        }
    }
}

fn default_invariant_sampler_enabled() -> bool {
    true
}

fn default_invariant_check_interval_seconds() -> u64 {
    240
}

fn maximum_invariant_check_interval_seconds() -> u64 {
    300
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct GithubConfig {
    /// "repo" or "org"
    pub scope: Scope,
    /// "owner/repo" for repo scope, "org" for org scope.
    pub target: String,
    /// GitHub runner group ID used for JIT registration. Defaults to the
    /// GitHub-managed Default group (ID 1) when omitted.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runner_group_id: Option<NonZeroU64>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Scope {
    Repo,
    Org,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct RunnerConfig {
    pub labels: Vec<String>,
    /// How many concurrent ephemeral runners to keep available.
    pub count: u32,
    /// Container image used by the docker backend.
    pub image: String,
    /// Stable prefix for ephemeral runner names. The docker backend appends
    /// `-{slot}` (slot in `1..=count`) so the full name is
    /// `{name_prefix}-{slot}` (e.g. `ez-org-runner-3`). The prefix is global
    /// across hosts; per-host ownership is tracked via the locally persisted
    /// slot assignment file.
    #[serde(default = "default_runner_name_prefix")]
    pub name_prefix: String,
    /// Seconds the serve loop sleeps after a SUCCESSFUL ensure_count tick.
    /// This is the respawn cadence for finished ephemeral slots: a completed
    /// short job leaves its slot dead for up to `serve_tick_seconds` +
    /// container-startup (~30s) before the next runner is listening. Lowering
    /// it raises effective fleet duty cycle at the cost of proportionally
    /// more GitHub API traffic per hour (each tick lists runners / talks to
    /// gh) — the 2026-07-09 jeff-ubuntu incident measured ~30-50% duty loss
    /// at a 60s cadence with short jobs. Clamped to a 5s floor at read time
    /// so a typo'd 0 cannot hot-loop the daemon against the GitHub API.
    #[serde(default = "default_serve_tick_seconds")]
    pub serve_tick_seconds: u64,
    /// Explicit override for the Docker daemon/VM total memory ceiling in MB
    /// (e.g. the Colima VM's allocated memory — check `colima status` /
    /// `limactl list` output). When unset (`None`), the daemon falls back to
    /// auto-detecting the daemon's reported MemTotal via `docker info` (see
    /// `daemon_capacity()`), matching pre-yz6b behavior. Set this explicitly
    /// to pin the ceiling to ground truth if `docker info` ever under/over
    /// reports. THIS FIELD HAS NO SAFE NUMERIC DEFAULT — if set, it MUST
    /// match the real VM allocation, not be guessed.
    #[serde(default)]
    pub vm_total_mb: Option<u64>,
    /// Memory reserved for the Docker daemon and guest OS overhead inside
    /// the VM — NOT available to runner containers. The pre-yz6b clamp
    /// divided the full VM total by runner count, leaving zero guest
    /// headroom (bead ez-gh-actions-yz6b, 2026-07-10 swap-thrash incident).
    #[serde(default = "default_guest_reserve_mb")]
    pub guest_reserve_mb: u64,
    /// Physical-host RAM reserved outside the Docker VM. A configured
    /// `vm_total_mb` must fit within `physical host RAM - host_reserve_mb`.
    /// Zero preserves behavior for configurations written before this field.
    #[serde(default)]
    pub host_reserve_mb: u64,
    /// Minimum memory a single runner may be budgeted before the daemon
    /// refuses to start rather than silently clamping lower. Research-
    /// validated for this fleet's jest+playwright+rust workloads — do not
    /// lower without checking the historical jest-OOM incident (an earlier
    /// per-runner floor set too low caused a jest OOM failure class).
    #[serde(default = "default_runner_floor_mb")]
    pub runner_floor_mb: u64,
    /// Host-side directory of pre-downloaded Python wheels (e.g. populated by
    /// `pip download -r requirements.txt -d <dir>` on a schedule external to
    /// this daemon), bind-mounted read-only into every runner container at
    /// `/opt/wheelhouse` with `PIP_FIND_LINKS` pointed at it. Opt-in (`None`
    /// by default): ephemeral runners currently write their whole pip
    /// download into the container's writable overlay layer every job, which
    /// is never returned to the host until an explicit fstrim (bead
    /// jleechan-93cf, "Move high-churn runner workspaces and caches out of
    /// ephemeral Docker writable layers"). If the configured path doesn't
    /// exist on the host at container-start time, the mount is skipped
    /// (fail-open) rather than failing the run — this is a pure accelerant,
    /// never correctness-required, and jobs must work identically without it.
    ///
    /// CRITICAL on Colima/Mac: this path MUST live under one of Colima's
    /// configured virtiofs mounts (`colima ssh -- mount | grep virtiofs`),
    /// e.g. a subdirectory of `~/.cache`. A path outside that allowlist does
    /// NOT fail loudly — `docker run -v <host-path>:...` on an unmounted
    /// path silently bind-mounts an empty phantom directory (confirmed live,
    /// 2026-07-17/18); the `is_dir()` check below still passes since the
    /// real directory exists on the macOS host, so the mount is attempted,
    /// but `PIP_FIND_LINKS` ends up pointing at an empty dir inside the
    /// container and pip quietly falls through to a full network download —
    /// looking "configured" while doing nothing.
    #[serde(default)]
    pub wheelhouse_host_path: Option<String>,
    /// Host-side directory for the persistent `pip` download cache,
    /// bind-mounted read-write into each container at
    /// `/home/runner/.cache/pip` (the `pip` default). Complementary to
    /// `wheelhouse_host_path` — that one is a READ-ONLY mount of
    /// pre-staged wheels (via `PIP_FIND_LINKS=/opt/wheelhouse`), this one
    /// is a READ-WRITE mount of the pip download cache (via
    /// `PIP_CACHE_DIR=/home/runner/.cache/pip`). Both together cover
    /// ephemeral-isolated CI runs (e.g. `ENABLE_NETWORK_TESTS=0`):
    /// wheelhouse = pre-staged packages, pip_cache = every install's
    /// `pip download` artifacts. Without pip_cache, every job that does
    /// `pip install` rebuilds the entire wheel metadata cache from
    /// scratch, even when the python deps haven't changed. Bead
    /// jleechan-m66a (combined with worldarchitect.ai jleechan-yov).
    /// Fail-open: missing directory is silently skipped, never a
    /// correctness-required dependency. Default `None`.
    #[serde(default)]
    pub pip_cache_host_path: Option<std::path::PathBuf>,
    /// Optional host-side directory of read-only bare git mirror generations,
    /// bind-mounted read-only into each container at `/opt/ezgha-git-mirrors`
    /// with `EZGHA_GIT_MIRRORS=/opt/ezgha-git-mirrors` so the container git
    /// wrapper can hydrate checkouts from local objects. Fail-open: missing
    /// directory is silently skipped. Default `None`.
    #[serde(default)]
    pub git_mirror_host_path: Option<std::path::PathBuf>,
    /// Optional host-side npm cache directory, bind-mounted read-only into each
    /// container at `/opt/ezgha-npm-cache` with
    /// `EZGHA_NPM_CACHE=/opt/ezgha-npm-cache`. Fail-open: missing directory is
    /// silently skipped. On macOS/Colima, must live under a Colima `virtiofs`
    /// mount (e.g. `~/.cache/...`). Default `None`.
    #[serde(default)]
    pub npm_cache_host_path: Option<std::path::PathBuf>,
    /// Host-side parent directory for per-runner job workspaces
    /// (`{workspace_host_path}/{runner_name}`), bind-mounted read-write into
    /// each container at `/home/runner/_work` -- the actions/runner default
    /// workspace root. Same rationale as `wheelhouse_host_path` (bead
    /// jleechan-93cf): checkout/build/test scratch currently lands in the
    /// container's ephemeral writable overlay layer instead of host-visible,
    /// trim-eligible disk. Opt-in (`None` by default), fail-open if the
    /// parent path is missing. The per-runner subdirectory is wiped by the
    /// daemon immediately before each container start (see
    /// `start_one_with_generate_at_slot`) so no job ever sees a prior job's
    /// checkout, build output, or credentials -- required to preserve the
    /// per-job isolation ephemeral runners exist for.
    ///
    /// CRITICAL on Colima/Mac: same virtiofs-allowlist requirement as
    /// `wheelhouse_host_path` above -- must live under a mount from
    /// `colima ssh -- mount | grep virtiofs` (e.g. a subdirectory of
    /// `~/.cache`), or the mount silently resolves to an empty phantom
    /// directory instead of failing loudly.
    #[serde(default)]
    pub workspace_host_path: Option<String>,
    /// Explicit DNS servers for runner containers, passed straight through to
    /// `docker run --dns`. Opt-in (`None` by default): unset means the
    /// container inherits the host's `/etc/resolv.conf` exactly as today, so
    /// hosts that do not opt in see no behavior change at all.
    ///
    /// Background (issue/bead 229): the cloud-VM fleet ships a single
    /// forwarding resolver with `timeout:1 attempts:2` and no fallback. Under
    /// burst that surfaces inside runner containers as `getaddrinfo EAI_AGAIN`
    /// and multi-minute download stalls, well before the container itself is
    /// unhealthy. Listing the host forwarder first and public resolvers after
    /// it lets the second, third, ... entry absorb a dropped UDP response.
    #[serde(default)]
    pub dns: Option<Vec<String>>,
    /// Extra resolver options handed to `docker run --dns-opt` (e.g.
    /// `timeout:2`, `attempts:3`). Same opt-in contract as `dns` above: unset
    /// keeps the image/host defaults untouched. Relevant to issue/bead 229 —
    /// a 1s timeout is tighter than a cold lookup should be treated as.
    #[serde(default)]
    pub dns_opts: Option<Vec<String>>,
}

impl RunnerConfig {
    /// The effective post-success serve-loop sleep, with the safety floor
    /// applied. Use this instead of reading `serve_tick_seconds` directly.
    pub fn serve_tick(&self) -> std::time::Duration {
        std::time::Duration::from_secs(self.serve_tick_seconds.max(MIN_SERVE_TICK_SECONDS))
    }
}

/// Floor for `serve_tick_seconds`: below this the serve loop degenerates
/// into a GitHub-API hot loop (rate-limit pressure was the root cause of the
/// 2026-07-07 fleet drain).
pub const MIN_SERVE_TICK_SECONDS: u64 = 5;

fn default_serve_tick_seconds() -> u64 {
    30
}

fn default_runner_name_prefix() -> String {
    "ez-org-runner".into()
}

fn default_guest_reserve_mb() -> u64 {
    4096
}

fn default_runner_floor_mb() -> u64 {
    3072
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Limits {
    pub memory_mb: u64,
    pub cpus: f64,
    pub pids: u32,
    /// Refuse to spawn new runners when host free disk drops below this.
    /// Disk exhaustion is the dominant self-hosted runner failure mode.
    #[serde(default = "default_min_free_disk_gb")]
    pub min_free_disk_gb: u64,
    /// Optional systemd cgroup/slice parent for every runner container.
    #[serde(default)]
    pub cgroup_parent: Option<String>,
    /// Opt-in: relax the per-container `cpus` ceiling from
    /// `daemon_ncpu / runner_count` to `min(cfg.limits.cpus, daemon_ncpu)`.
    /// Honored ONLY when the daemon is verified VM-contained AND finite
    /// positive ncpu is discovered; otherwise `effective_limits` returns
    /// `Err` and `Serve` bails before mutating any runner. Default `false`.
    #[serde(default)]
    pub cpu_burst: bool,
    /// Opt-in: permit unprivileged user namespaces inside runner containers
    /// (`unshare -Urn`) by spawning with `--security-opt seccomp=unconfined`.
    ///
    /// Docker's built-in seccomp profile denies `clone(CLONE_NEWUSER)`, so a
    /// CI step that isolates itself with `unshare -Urn` fails
    /// `Operation not permitted` even on a host that allows user namespaces
    /// (bead jleechan-5khv: reproduced on BOTH fleets, with AppArmor disabled
    /// on one of them, which rules AppArmor out as the cause).
    ///
    /// Default `false` keeps the hardened profile. Turning it on is a real
    /// isolation relaxation on a host that runs untrusted PR code -- the
    /// trade is deliberate and must be set by an operator who has weighed it,
    /// never inferred or auto-enabled. Use `seccomp_profile` instead when a
    /// custom profile that allows only CLONE_NEWUSER is available.
    #[serde(default)]
    pub allow_userns: bool,
    /// Opt-in: path to a custom seccomp profile for runner containers
    /// (`--security-opt seccomp=<path>`). This is the narrower alternative to
    /// `allow_userns`: a profile can allow `clone` with `CLONE_NEWUSER` while
    /// keeping every other default denial intact. When both are set the
    /// explicit profile wins and `allow_userns` is not applied (an unconfined
    /// profile must never silently override a narrower one).
    #[serde(default)]
    pub seccomp_profile: Option<String>,
}

fn default_min_free_disk_gb() -> u64 {
    10
}

fn default_failure_alert_threshold() -> u32 {
    3
}

fn default_slot_failure_threshold() -> u32 {
    3
}

fn default_slot_failure_window_secs() -> u64 {
    600
}

fn default_slot_cooldown_secs() -> u64 {
    900
}

fn default_fleet_open_slot_threshold() -> u32 {
    3
}

fn default_fleet_cooldown_secs() -> u64 {
    600
}

fn default_alert_cooldown_seconds() -> u64 {
    900
}

fn default_deadman_threshold_seconds() -> u64 {
    3600
}

fn default_registration_burst_threshold() -> u32 {
    5
}

fn default_reclaim_burst_threshold() -> u32 {
    5
}

fn default_queue_monitor_enabled() -> bool {
    true
}

fn default_queue_tail_warn_minutes() -> u64 {
    20
}

fn default_queue_check_interval_seconds() -> u64 {
    300
}

fn minimum_queue_check_interval_seconds() -> u64 {
    60
}

fn default_queue_stale_hours() -> u64 {
    8
}

/// Independent of the default so retuning the default (as happened
/// 2026-07-07, 24 -> 8) doesn't silently move the validation ceiling too.
fn maximum_queue_stale_hours() -> u64 {
    8
}

fn default_queue_consecutive_alert_threshold() -> u32 {
    2
}

/// Default REST-budget-aware deprioritization floor -- see
/// `QueueMonitorConfig::rest_budget_floor`'s doc comment for rationale.
fn default_queue_rest_budget_floor() -> u32 {
    500
}

fn default_canary_workflow() -> String {
    "selftest.yml".into()
}

fn default_canary_ref() -> String {
    "main".into()
}

fn default_canary_slo_start_seconds() -> u64 {
    90
}

fn default_canary_check_interval_seconds() -> u64 {
    600
}

fn minimum_canary_check_interval_seconds() -> u64 {
    60
}

fn default_canary_poll_timeout_seconds() -> u64 {
    600
}

fn default_canary_poll_interval_seconds() -> u64 {
    15
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Policy {
    /// Refuse to start when the best available backend is weaker than this.
    /// "vm" > "container". Fail closed instead of silently degrading.
    pub minimum_isolation: IsolationLevel,
    /// How this host's *native* Docker is contained. `auto` (default) keeps the
    /// existing rule: a daemon whose Docker shares the bare-metal host kernel
    /// must run runners beneath `limits.cgroup_parent = "actions.slice"`.
    /// `vm` declares that the Docker host is itself a VM (a cloud microVM), so
    /// the VM — not a cgroup slice — is the isolation boundary. It is honored
    /// only when the CPU actually reports virtualization; on a bare-metal host
    /// it is a fail-closed startup refusal, never a waiver.
    #[serde(default)]
    pub host_containment: HostContainment,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum HostContainment {
    /// Native bare-metal Docker needs the `actions.slice` host boundary.
    #[default]
    Auto,
    /// The native Docker host is itself a VM; the VM is the boundary.
    Vm,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "lowercase")]
pub enum IsolationLevel {
    Container,
    Vm,
}

impl std::fmt::Display for IsolationLevel {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            IsolationLevel::Container => write!(f, "container"),
            IsolationLevel::Vm => write!(f, "vm"),
        }
    }
}

/// Shared `validate()` guard: an optional path, if configured, must be non-empty.
/// An empty `PathBuf` (e.g. `path = ""` in TOML) is a config typo that would
/// otherwise surface later as a confusing filesystem error.
fn require_non_empty_path(field: &str, path: &Option<PathBuf>) -> Result<()> {
    if let Some(p) = path {
        if p.as_os_str().is_empty() {
            anyhow::bail!("{field} must not be empty when configured");
        }
    }
    Ok(())
}

/// Shared `validate()` guard: an optional host-side cache path must be non-empty,
/// free of leading/trailing whitespace, and absolute (no leading `~`).
fn require_absolute_host_path(field: &str, path: &Option<PathBuf>) -> Result<()> {
    require_non_empty_path(field, path)?;
    if let Some(p) = path {
        let raw = p.to_string_lossy();
        if raw.trim().is_empty() {
            anyhow::bail!("{field} must not be empty when configured");
        }
        if raw.as_ref() != raw.trim() || !p.is_absolute() {
            anyhow::bail!(
                "{field} must be an absolute path without leading '~' (got {:?})",
                p
            );
        }
    }
    Ok(())
}

/// Shared `validate()` guard: an unsigned field must be at least 1.
fn require_at_least_one(field: &str, value: u64) -> Result<()> {
    if value == 0 {
        anyhow::bail!("{field} must be at least 1 (got {value})");
    }
    Ok(())
}

/// Shared `validate()` guard for `queue_monitor.repo` / `canary.repo`: when
/// configured it must be `owner/repo`; when absent, it's only required if the
/// feature is enabled against an org-scoped target (repo scope already
/// implies a single unambiguous repo).
fn require_scoped_repo(
    prefix: &str,
    repo: &Option<String>,
    enabled: bool,
    scope: Scope,
) -> Result<()> {
    if let Some(r) = repo {
        if !is_owner_repo(r) {
            anyhow::bail!(
                "{prefix}.repo must be exactly \"owner/repo\" when configured (got {r:?})"
            );
        }
    } else if enabled && scope != Scope::Repo {
        anyhow::bail!(
            "{prefix}.repo is required when {prefix}.enabled=true and github.scope is org"
        );
    }
    Ok(())
}

impl Config {
    /// Sensible defaults derived from host capacity: half the RAM (bounded to
    /// [2 GiB, 16 GiB]) and half the cores, so a runaway job cannot take the
    /// host down — the failure mode that motivated this tool.
    pub fn defaults_for(plat: &Platform, target: String, scope: Scope) -> Config {
        let mem = (plat.total_mem_mb / 2).clamp(2048, 16384);
        let cpus = ((plat.cpus / 2).max(1)) as f64;
        Config {
            version: 1,
            state_dir: None,
            github: GithubConfig {
                scope,
                target,
                runner_group_id: None,
            },
            runner: RunnerConfig {
                labels: vec!["self-hosted".into(), "ezgha".into()],
                count: 1,
                image: "ghcr.io/actions/actions-runner:latest".into(),
                name_prefix: default_runner_name_prefix(),
                serve_tick_seconds: default_serve_tick_seconds(),
                vm_total_mb: None,
                guest_reserve_mb: default_guest_reserve_mb(),
                host_reserve_mb: 0,
                runner_floor_mb: default_runner_floor_mb(),
                wheelhouse_host_path: None,
                pip_cache_host_path: None,
                git_mirror_host_path: None,
                npm_cache_host_path: None,
                workspace_host_path: None,
                dns: None,
                dns_opts: None,
            },
            limits: Limits {
                memory_mb: mem,
                cpus,
                pids: 512,
                min_free_disk_gb: default_min_free_disk_gb(),
                cgroup_parent: None,
                cpu_burst: false,
                allow_userns: false,
                seccomp_profile: None,
            },
            policy: Policy {
                minimum_isolation: IsolationLevel::Container,
                host_containment: HostContainment::Auto,
            },
            failure_ladder: FailureLadderConfig::default(),
            alert: AlertConfig {
                failure_alert_threshold: default_failure_alert_threshold(),
                alert_cooldown_secs: default_alert_cooldown_seconds(),
                slack_webhook_url: None,
                slack_bot_token: None,
                slack_channel: None,
                email_to: None,
                email_from: None,
                log_path: None,
                deadman_threshold_seconds: default_deadman_threshold_seconds(),
                registration_burst_threshold: default_registration_burst_threshold(),
                reclaim_burst_threshold: default_reclaim_burst_threshold(),
            },
            queue_monitor: QueueMonitorConfig::default(),
            canary: CanaryConfig::default(),
            invariant_sampler: InvariantSamplerConfig::default(),
        }
    }

    pub fn default_path() -> Result<PathBuf> {
        let dirs = ProjectDirs::from("org", "jleechanorg", "ezgha")
            .context("cannot determine config directory")?;
        Ok(dirs.config_dir().join("config.toml"))
    }

    /// Reject configs that parse syntactically but are semantically unsafe.
    /// The whole point of this tool is bounding runaway jobs, so a `memory_mb`
    /// or `cpus` of 0 (which Docker treats as "unlimited") is a fail-open hole
    /// in the core safety guarantee. We bail rather than clamp: a nonsensical
    /// limit is an operator mistake that should be seen, not silently rewritten.
    pub fn validate(&self) -> Result<()> {
        if self.version != CURRENT_VERSION {
            anyhow::bail!(
                "unsupported config version {} (this binary understands version {}); \
                 re-run `ezgha init` or migrate the config",
                self.version,
                CURRENT_VERSION
            );
        }
        if self.limits.memory_mb < 512 {
            anyhow::bail!(
                "limits.memory_mb must be at least 512 (got {}); 0 means \
                 'unlimited' to Docker and defeats the resource cap",
                self.limits.memory_mb
            );
        }
        if self.runner.runner_floor_mb < 512 {
            anyhow::bail!(
                "runner.runner_floor_mb must be at least 512 (got {}); 0 means the \
                 fail-loud budget guard (bead ez-gh-actions-yz6b) can never trigger \
                 regardless of fleet_budget_mb, silently defeating the safety check \
                 this field exists to enforce",
                self.runner.runner_floor_mb
            );
        }
        if !self.limits.cpus.is_finite() || self.limits.cpus < 0.5 {
            anyhow::bail!(
                "limits.cpus must be a finite value >= 0.5 (got {}); 0 means \
                 'unlimited' to Docker and defeats the resource cap",
                self.limits.cpus
            );
        }
        if self.limits.pids < 1 {
            anyhow::bail!("limits.pids must be at least 1 (got {})", self.limits.pids);
        }
        if let Some(parent) = &self.limits.cgroup_parent {
            validate_cgroup_parent(parent)?;
        }
        // Bead jleechan-5khv: an empty `seccomp_profile` would render as
        // `--security-opt seccomp=` and Docker would start a container with an
        // undefined security option -- a fail-open on the one setting that
        // must never be ambiguous. Refuse rather than guess.
        if let Some(profile) = &self.limits.seccomp_profile {
            require_non_empty_path(
                "limits.seccomp_profile",
                &Some(std::path::PathBuf::from(profile)),
            )?;
        }
        require_at_least_one("limits.min_free_disk_gb", self.limits.min_free_disk_gb)?;
        if self.runner.count == 0 && self.limits.cgroup_parent.is_some() {
            anyhow::bail!(
                "runner.count must be at least 1 when limits.cgroup_parent is set (got {})",
                self.runner.count
            );
        }
        if self.github.target.trim().is_empty() {
            anyhow::bail!("github.target must not be empty");
        }
        require_non_empty_path("state_dir", &self.state_dir)?;
        if self.github.scope == Scope::Repo && self.github.target.matches('/').count() != 1 {
            anyhow::bail!(
                "github.target must be exactly \"owner/repo\" for repo scope (got {:?})",
                self.github.target
            );
        }
        require_at_least_one(
            "alert.failure_alert_threshold",
            self.alert.failure_alert_threshold as u64,
        )?;
        require_at_least_one(
            "failure_ladder.slot_failure_threshold",
            self.failure_ladder.slot_failure_threshold as u64,
        )?;
        require_at_least_one(
            "failure_ladder.slot_failure_window_secs",
            self.failure_ladder.slot_failure_window_secs,
        )?;
        require_at_least_one(
            "failure_ladder.slot_cooldown_secs",
            self.failure_ladder.slot_cooldown_secs,
        )?;
        require_at_least_one(
            "failure_ladder.fleet_open_slot_threshold",
            self.failure_ladder.fleet_open_slot_threshold as u64,
        )?;
        require_at_least_one(
            "failure_ladder.fleet_cooldown_secs",
            self.failure_ladder.fleet_cooldown_secs,
        )?;
        require_at_least_one("alert.alert_cooldown_secs", self.alert.alert_cooldown_secs)?;
        require_non_empty_path("alert.log_path", &self.alert.log_path)?;
        require_at_least_one(
            "queue_monitor.tail_warn_minutes",
            self.queue_monitor.tail_warn_minutes,
        )?;
        if self.queue_monitor.check_interval_seconds < minimum_queue_check_interval_seconds() {
            anyhow::bail!(
                "queue_monitor.check_interval_seconds must be at least {} (got {})",
                minimum_queue_check_interval_seconds(),
                self.queue_monitor.check_interval_seconds
            );
        }
        require_at_least_one("queue_monitor.stale_hours", self.queue_monitor.stale_hours)?;
        if self.queue_monitor.stale_hours > maximum_queue_stale_hours() {
            anyhow::bail!(
                "queue_monitor.stale_hours must be at most {} (got {})",
                maximum_queue_stale_hours(),
                self.queue_monitor.stale_hours
            );
        }
        require_at_least_one(
            "queue_monitor.consecutive_alert_threshold",
            self.queue_monitor.consecutive_alert_threshold as u64,
        )?;
        require_scoped_repo(
            "queue_monitor",
            &self.queue_monitor.repo,
            self.queue_monitor.enabled,
            self.github.scope,
        )?;
        require_scoped_repo(
            "canary",
            &self.canary.repo,
            self.canary.enabled,
            self.github.scope,
        )?;
        if self.canary.workflow.trim().is_empty() {
            anyhow::bail!("canary.workflow must not be empty");
        }
        if self.canary.ref_name.trim().is_empty() {
            anyhow::bail!("canary.ref_name must not be empty");
        }
        require_at_least_one("canary.slo_start_seconds", self.canary.slo_start_seconds)?;
        if self.canary.check_interval_seconds < minimum_canary_check_interval_seconds() {
            anyhow::bail!(
                "canary.check_interval_seconds must be at least {} (got {})",
                minimum_canary_check_interval_seconds(),
                self.canary.check_interval_seconds
            );
        }
        require_at_least_one(
            "canary.poll_timeout_seconds",
            self.canary.poll_timeout_seconds,
        )?;
        require_at_least_one(
            "canary.poll_interval_seconds",
            self.canary.poll_interval_seconds,
        )?;
        if self.canary.poll_interval_seconds > self.canary.poll_timeout_seconds {
            anyhow::bail!("canary.poll_interval_seconds must be <= canary.poll_timeout_seconds");
        }
        require_non_empty_path("canary.history_path", &self.canary.history_path)?;
        require_absolute_host_path(
            "runner.git_mirror_host_path",
            &self.runner.git_mirror_host_path,
        )?;
        require_absolute_host_path(
            "runner.npm_cache_host_path",
            &self.runner.npm_cache_host_path,
        )?;
        // A FUSE-backed runner workspace breaks every job before it starts; see
        // `validate_workspace_filesystem` for the 2026-10-28 incident.
        if let Some(workspace_host_path) = &self.runner.workspace_host_path {
            validate_workspace_filesystem(workspace_host_path)?;
        }
        if self.invariant_sampler.check_interval_seconds == 0
            || self.invariant_sampler.check_interval_seconds
                > maximum_invariant_check_interval_seconds()
        {
            anyhow::bail!(
                "invariant_sampler.check_interval_seconds must be in 1..={} to satisfy \
                 the E1 <=5min sampling-cadence exit criterion (got {})",
                maximum_invariant_check_interval_seconds(),
                self.invariant_sampler.check_interval_seconds
            );
        }
        require_non_empty_path(
            "invariant_sampler.history_path",
            &self.invariant_sampler.history_path,
        )?;
        Ok(())
    }

    /// Fail closed when an explicitly configured Docker VM would consume the
    /// physical host's reserved envelope. The check is separate from the
    /// syntactic/semantic config validation because callers must supply the
    /// physical host capacity and should only apply it when a VM total is
    /// configured (the legacy auto-detected path remains unchanged).
    pub fn validate_host_envelope(&self, physical_host_mem_mb: u64) -> Result<()> {
        self.validate()?;
        let Some(vm_total_mb) = self.runner.vm_total_mb else {
            return Ok(());
        };
        let available = physical_host_mem_mb
            .checked_sub(self.runner.host_reserve_mb)
            .ok_or_else(|| {
                anyhow::anyhow!(
                    "runner.host_reserve_mb ({}) exceeds physical host memory ({} MB)",
                    self.runner.host_reserve_mb,
                    physical_host_mem_mb
                )
            })?;
        if vm_total_mb > available {
            anyhow::bail!(
                "configured VM total ({} MB) exceeds physical host envelope ({} MB total − {} MB reserve = {} MB)",
                vm_total_mb,
                physical_host_mem_mb,
                self.runner.host_reserve_mb,
                available
            );
        }
        Ok(())
    }

    pub fn load(path: &PathBuf) -> Result<Config> {
        let raw = std::fs::read_to_string(path)
            .with_context(|| format!("no config at {} — run `ezgha init` first", path.display()))?;
        let cfg: Config = toml::from_str(&raw)
            .with_context(|| format!("invalid config at {}", path.display()))?;
        cfg.validate()
            .with_context(|| format!("invalid config at {}", path.display()))?;
        Ok(cfg)
    }

    pub fn save(&self, path: &PathBuf) -> Result<()> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let raw = toml::to_string_pretty(self).context("serialize config")?;
        // Atomic write: a crash between truncate and full write would leave a
        // torn config.toml that fails to parse, wedging all subsequent `ezgha`
        // commands until the operator re-runs `init`. Write a sibling temp file
        // then rename(2), which is atomic within a directory on POSIX.
        let tmp = path.with_extension("toml.tmp");
        std::fs::write(&tmp, raw).with_context(|| format!("write temp {}", tmp.display()))?;
        std::fs::rename(&tmp, path)
            .with_context(|| format!("rename {} -> {}", tmp.display(), path.display()))?;
        Ok(())
    }
}

/// Outcome of the `findmnt` probe.
enum FstypeProbe {
    /// findmnt named the filesystem serving the path.
    Reported(String),
    /// No verdict: missing binary, non-zero exit, empty output, or a probe that
    /// outlived its budget. The caller fails open and announces it.
    Unverified(String),
}

/// How long the filesystem probe may run before it is abandoned.
///
/// Startup must never hinge on a filesystem call: `stat(2)` on a wedged FUSE or
/// network mount can park a child in an uninterruptible wait indefinitely, so
/// this is a hard ceiling rather than a hint. `EZGHA_WORKSPACE_PROBE_TIMEOUT_MS`
/// lets tests drive the timeout path without sleeping for seconds.
fn workspace_probe_budget() -> std::time::Duration {
    std::env::var("EZGHA_WORKSPACE_PROBE_TIMEOUT_MS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .map(std::time::Duration::from_millis)
        .unwrap_or_else(|| std::time::Duration::from_secs(5))
}

/// Read a child's stdout without trusting it to close.
///
/// `read_to_end` blocks until every writer closes the pipe, and a descendant that
/// inherited stdout keeps it open after the child itself exits - so a plain read
/// can outlive the probe budget even when the direct child is done. Returns
/// `None` when the pipe did not close in time, which the caller treats as an
/// unverified probe.
fn read_bounded_stdout(mut stdout: impl std::io::Read + Send + 'static) -> Option<Vec<u8>> {
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut buffer = Vec::new();
        let _ = stdout.read_to_end(&mut buffer);
        let _ = sender.send(buffer);
    });
    receiver.recv_timeout(workspace_probe_budget()).ok()
}

/// Ask `findmnt` which filesystem serves `path`, bounded end to end.
///
/// Deliberately not built on `platform::capture_with_timeout`: that helper waits
/// without a deadline once the child's stdout closes, and again after a kill, so
/// a child wedged in an uninterruptible filesystem wait could still hold the
/// caller. Here the child is polled against the budget, killed on expiry, and
/// reaped on a detached thread so nothing blocks daemon startup.
fn probe_workspace_fstype(bin: &str, path: &str) -> FstypeProbe {
    let mut child = match std::process::Command::new(bin)
        .args(["-n", "-o", "FSTYPE", "-T", path])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
    {
        Ok(child) => child,
        Err(err) => return FstypeProbe::Unverified(format!("cannot run {bin}: {err}")),
    };
    let deadline = std::time::Instant::now() + workspace_probe_budget();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                if !status.success() {
                    return FstypeProbe::Unverified(format!("{bin} exited with {status}"));
                }
                let buffer = match child.stdout.take().map(read_bounded_stdout) {
                    Some(Some(buffer)) => buffer,
                    Some(None) => {
                        return FstypeProbe::Unverified(format!(
                            "{bin} left stdout open past its probe budget"
                        ));
                    }
                    None => Vec::new(),
                };
                let listing = String::from_utf8_lossy(&buffer).trim().to_string();
                if listing.is_empty() {
                    return FstypeProbe::Unverified(format!("{bin} reported no filesystem type"));
                }
                return FstypeProbe::Reported(listing);
            }
            Ok(None) => {}
            Err(err) => return FstypeProbe::Unverified(format!("cannot wait for {bin}: {err}")),
        }
        if std::time::Instant::now() >= deadline {
            let _ = child.kill();
            std::thread::spawn(move || {
                let _ = child.wait();
            });
            return FstypeProbe::Unverified(format!("{bin} exceeded its probe budget"));
        }
        std::thread::sleep(std::time::Duration::from_millis(25));
    }
}

/// Reject a `findmnt` FSTYPE listing that shows the workspace on FUSE.
///
/// Why this exists (2026-10-28 incident): the runner bind-mounts
/// `runner.workspace_host_path/<runner_name>` at `/home/runner/_work`, and at
/// job setup the upstream runner deletes and recreates `_work/_actions`
/// (`Runner.Worker`/ActionManager), while git creates loose objects with
/// `open(O_CREAT|O_EXCL|O_RDWR, 0444)`. A FUSE mount satisfies neither: the
/// delete fails with `Device or resource busy: '/home/runner/_work/_actions'`
/// so every job dies in "Set up job" before a single step runs, and the 0444
/// create fails with EACCES so git-based steps break too. Both were observed
/// live while the Disk Magician Scratch image was mounted through the bundled
/// fuse2fs helper instead of its kernel ext4 loop mount. Detecting it at
/// config-validation time turns 20 silently-dead runners into one startup
/// error.
///
/// `findmnt -T` reports the single filesystem serving the path; every non-empty
/// line is still checked defensively so a wrapper (or future findmnt behaviour)
/// that prints several entries cannot slip a FUSE entry past a first-line test.
fn workspace_fstype_rejection(mount_output: &str, path: &str) -> Option<String> {
    let offending = mount_output
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && line.starts_with("fuse"))?;
    Some(format!(
        "runner.workspace_host_path '{path}' is on a FUSE filesystem ('{offending}'). The GitHub \
         runner deletes and recreates _work/_actions when it sets up a job, and git writes 0444 \
         loose objects there; a FUSE mount fails both, so every job dies in \"Set up job\" with \
         \"Device or resource busy\" and git-based steps fail with EACCES. This workspace must \
         live on a kernel-mounted filesystem. The Disk Magician scratch image is expected to be an \
         ext4 loop mount; for that volume the reported type reads ext4, while any other \
         kernel filesystem is also acceptable."
    ))
}

/// The announcement emitted when no filesystem verdict was obtained.
///
/// Kept as a function so a test can assert the wording: a silent fail-open would
/// let an unverified workspace be mistaken for a verified kernel mount.
fn unverified_workspace_warning(path: &str, reason: &str) -> String {
    format!(
        "warning: could not verify the filesystem type of runner.workspace_host_path '{path}' \
         ({reason}); continuing without the FUSE workspace guard"
    )
}

/// Reject a workspace root that lives on a FUSE mount.
///
/// Fail open when the probe cannot produce a verdict (missing `findmnt`, a
/// non-Linux host, empty output, or a probe that outlives its budget): blocking
/// daemon startup on a capability probe would be the self-outage this guard
/// exists to prevent. The unverified case is announced on stderr so a silent
/// pass can never be mistaken for a verified kernel mount.
fn validate_workspace_filesystem(path: &str) -> Result<()> {
    if path.trim().is_empty() {
        anyhow::bail!("runner.workspace_host_path must not be empty when configured");
    }
    let bin = std::env::var("EZGHA_FINDMNT_BIN").unwrap_or_else(|_| "findmnt".to_string());
    match probe_workspace_fstype(&bin, path) {
        FstypeProbe::Reported(listing) => match workspace_fstype_rejection(&listing, path) {
            Some(message) => anyhow::bail!(message),
            None => Ok(()),
        },
        FstypeProbe::Unverified(reason) => {
            eprintln!("{}", unverified_workspace_warning(path, &reason));
            Ok(())
        }
    }
}

/// Check that a cgroup parent is one safe systemd unit/slice component.
/// Docker accepts arbitrary cgroup paths, so reject separators, whitespace,
/// and path traversal rather than passing an unsafe hierarchy to the daemon.
fn validate_cgroup_parent(parent: &str) -> Result<()> {
    if parent.is_empty() || parent.trim() != parent || parent == "." || parent == ".." {
        anyhow::bail!(
            "limits.cgroup_parent must be a non-empty systemd cgroup/slice name without surrounding whitespace"
        );
    }
    if !parent
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.' | b'@'))
    {
        anyhow::bail!(
            "limits.cgroup_parent contains unsafe characters; use a single systemd cgroup/slice name"
        );
    }
    Ok(())
}

fn is_owner_repo(value: &str) -> bool {
    if value.trim() != value {
        return false;
    }
    let mut parts = value.split('/');
    let Some(owner) = parts.next() else {
        return false;
    };
    let Some(repo) = parts.next() else {
        return false;
    };
    parts.next().is_none() && !owner.is_empty() && !repo.is_empty()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn github_runner_group_defaults_when_omitted() {
        let config: GithubConfig = toml::from_str("scope = 'org'\ntarget = 'jleechanorg'\n")
            .expect("legacy GitHub config parses without a runner group ID");

        assert_eq!(config.runner_group_id, None);
    }

    #[test]
    fn github_runner_group_accepts_positive_id() {
        let config: GithubConfig =
            toml::from_str("scope = 'org'\ntarget = 'jleechanorg'\nrunner_group_id = 42\n")
                .expect("positive runner group ID parses");

        assert_eq!(config.runner_group_id, NonZeroU64::new(42));
    }

    #[test]
    fn github_runner_group_rejects_zero() {
        assert!(toml::from_str::<GithubConfig>(
            "scope = 'org'\ntarget = 'jleechanorg'\nrunner_group_id = 0\n"
        )
        .is_err());
    }

    #[test]
    fn serve_tick_defaults_to_30s_when_absent() {
        let raw = r#"
version = 1
[github]
scope = "org"
target = "jleechanorg"
[runner]
labels = ["self-hosted"]
count = 6
image = "ezgha-runner:latest"
[limits]
memory_mb = 8192
cpus = 4.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        let cfg: Config = toml::from_str(raw).expect("config without serve_tick_seconds parses");
        assert_eq!(cfg.runner.serve_tick_seconds, 30);
        assert_eq!(cfg.runner.serve_tick(), std::time::Duration::from_secs(30));
    }

    #[test]
    fn config_parses_git_mirror_host_path() {
        let with_path = r#"
version = 1
[github]
scope = "org"
target = "jleechanorg"
[runner]
labels = ["self-hosted"]
count = 1
image = "ezgha-runner:latest"
git_mirror_host_path = "/tmp/mirrors"
[limits]
memory_mb = 4096
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        let parsed: Config =
            toml::from_str(with_path).expect("config with git_mirror_host_path parses");
        assert_eq!(
            parsed.runner.git_mirror_host_path,
            Some(std::path::PathBuf::from("/tmp/mirrors"))
        );

        let without_path = r#"
version = 1
[github]
scope = "org"
target = "jleechanorg"
[runner]
labels = ["self-hosted"]
count = 1
image = "ezgha-runner:latest"
[limits]
memory_mb = 4096
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        let omitted: Config =
            toml::from_str(without_path).expect("config without git_mirror_host_path parses");
        assert_eq!(omitted.runner.git_mirror_host_path, None);
    }

    #[test]
    fn config_parses_npm_cache_host_path() {
        let with_path = r#"
version = 1
[github]
scope = "org"
target = "jleechanorg"
[runner]
labels = ["self-hosted"]
count = 1
image = "ezgha-runner:latest"
npm_cache_host_path = "/tmp/npm-cache"
[limits]
memory_mb = 4096
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        let parsed: Config =
            toml::from_str(with_path).expect("config with npm_cache_host_path parses");
        assert_eq!(
            parsed.runner.npm_cache_host_path,
            Some(std::path::PathBuf::from("/tmp/npm-cache"))
        );

        let without_path = r#"
version = 1
[github]
scope = "org"
target = "jleechanorg"
[runner]
labels = ["self-hosted"]
count = 1
image = "ezgha-runner:latest"
[limits]
memory_mb = 4096
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        let omitted: Config =
            toml::from_str(without_path).expect("config without npm_cache_host_path parses");
        assert_eq!(omitted.runner.npm_cache_host_path, None);
    }

    #[test]
    fn serve_tick_honors_configured_value_and_clamps_floor() {
        let mut cfg_runner = RunnerConfig {
            labels: vec!["self-hosted".into()],
            count: 6,
            image: "ezgha-runner:latest".into(),
            name_prefix: default_runner_name_prefix(),
            serve_tick_seconds: 20,
            vm_total_mb: None,
            guest_reserve_mb: default_guest_reserve_mb(),
            host_reserve_mb: 0,
            runner_floor_mb: default_runner_floor_mb(),
            wheelhouse_host_path: None,
            pip_cache_host_path: None,
            git_mirror_host_path: None,
            npm_cache_host_path: None,
            workspace_host_path: None,
            dns: None,
            dns_opts: None,
        };
        assert_eq!(cfg_runner.serve_tick(), std::time::Duration::from_secs(20));
        // A typo'd 0 (or anything under the floor) must not hot-loop the
        // daemon against the GitHub API.
        cfg_runner.serve_tick_seconds = 0;
        assert_eq!(
            cfg_runner.serve_tick(),
            std::time::Duration::from_secs(MIN_SERVE_TICK_SECONDS)
        );
    }

    fn fake_platform(mem_mb: u64, cpus: u32) -> Platform {
        Platform {
            os: "linux",
            arch: "x86_64",
            kvm_usable: false,
            has_tart: false,
            has_virsh: false,
            docker_ok: true,
            sysbox_runtime: false,
            daemon_in_vm: false,
            total_mem_mb: mem_mb,
            cpus,
        }
    }

    #[test]
    fn defaults_are_bounded() {
        let tiny = Config::defaults_for(&fake_platform(1024, 1), "o/r".into(), Scope::Repo);
        assert_eq!(tiny.limits.memory_mb, 2048); // floor
        assert_eq!(tiny.limits.cpus, 1.0);
        assert_eq!(tiny.alert.failure_alert_threshold, 3);
        assert_eq!(tiny.alert.alert_cooldown_secs, 900);
        assert_eq!(tiny.alert.slack_webhook_url, None);
        assert_eq!(tiny.alert.slack_bot_token, None);
        assert_eq!(tiny.alert.slack_channel, None);
        assert!(tiny.queue_monitor.enabled);
        assert_eq!(tiny.queue_monitor.tail_warn_minutes, 20);
        assert_eq!(tiny.queue_monitor.check_interval_seconds, 300);
        assert_eq!(tiny.queue_monitor.stale_hours, 8);
        assert_eq!(tiny.queue_monitor.consecutive_alert_threshold, 2);
        assert!(!tiny.canary.enabled);
        assert_eq!(tiny.canary.workflow, "selftest.yml");
        assert_eq!(tiny.canary.ref_name, "main");
        assert_eq!(tiny.canary.slo_start_seconds, 90);
        assert_eq!(tiny.canary.check_interval_seconds, 600);

        let huge = Config::defaults_for(&fake_platform(128 * 1024, 32), "o/r".into(), Scope::Repo);
        assert_eq!(huge.limits.memory_mb, 16384); // ceiling
        assert_eq!(huge.limits.cpus, 16.0);
    }

    #[test]
    fn config_roundtrip() {
        let mut cfg = Config::defaults_for(
            &fake_platform(8192, 8),
            "jleechanorg/ez-gh-actions".into(),
            Scope::Repo,
        );
        cfg.state_dir = Some(std::env::temp_dir().join("ezgha-state-roundtrip"));
        let path = std::env::temp_dir().join(format!("ezgha-test-{}.toml", std::process::id()));
        cfg.save(&path).unwrap();
        let loaded = Config::load(&path).unwrap();
        std::fs::remove_file(&path).ok();
        assert_eq!(cfg, loaded);
    }

    #[test]
    fn isolation_ordering_fail_closed() {
        assert!(IsolationLevel::Vm > IsolationLevel::Container);
    }

    fn valid_config() -> Config {
        Config::defaults_for(&fake_platform(8192, 8), "owner/repo".into(), Scope::Repo)
    }

    /// Write `raw` to a unique temp file and attempt to load it, returning the
    /// result so tests can assert on the (in)validity.
    fn load_from_str(raw: &str, tag: &str) -> Result<Config> {
        let path = std::env::temp_dir().join(format!(
            "ezgha-test-{}-{}-{:?}.toml",
            std::process::id(),
            tag,
            std::thread::current().id()
        ));
        std::fs::write(&path, raw).unwrap();
        let out = Config::load(&path);
        std::fs::remove_file(&path).ok();
        out
    }

    #[test]
    fn valid_config_passes_validation() {
        valid_config().validate().unwrap();
    }

    #[test]
    fn failure_ladder_defaults_are_bounded_and_legacy_compatible() {
        let cfg = valid_config();
        assert_eq!(cfg.failure_ladder.slot_failure_threshold, 3);
        assert_eq!(cfg.failure_ladder.slot_failure_window_secs, 600);
        assert_eq!(cfg.failure_ladder.slot_cooldown_secs, 900);
        assert_eq!(cfg.failure_ladder.fleet_open_slot_threshold, 3);
        assert_eq!(cfg.failure_ladder.fleet_cooldown_secs, 600);

        let raw = r#"
version = 1
[github]
scope = "repo"
target = "owner/repo"
[runner]
labels = ["self-hosted"]
count = 10
image = "img:latest"
[limits]
memory_mb = 2048
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        let loaded = load_from_str(raw, "legacy-failure-ladder").unwrap();
        assert_eq!(loaded.failure_ladder, FailureLadderConfig::default());
    }

    #[test]
    fn failure_ladder_rejects_zero_boundaries() {
        let mut cfg = valid_config();
        cfg.failure_ladder.slot_failure_threshold = 0;
        assert!(cfg.validate().is_err());

        let mut cfg = valid_config();
        cfg.failure_ladder.slot_failure_window_secs = 0;
        assert!(cfg.validate().is_err());

        let mut cfg = valid_config();
        cfg.failure_ladder.slot_cooldown_secs = 0;
        assert!(cfg.validate().is_err());

        let mut cfg = valid_config();
        cfg.failure_ladder.fleet_open_slot_threshold = 0;
        assert!(cfg.validate().is_err());

        let mut cfg = valid_config();
        cfg.failure_ladder.fleet_cooldown_secs = 0;
        assert!(cfg.validate().is_err());
    }

    #[test]
    fn linux_fleet_example_preserves_twenty_runner_bounded_contract() {
        let cfg: Config = toml::from_str(include_str!("../config/config.toml.linux.example"))
            .expect("tracked Linux fleet example must parse");
        cfg.validate()
            .expect("tracked Linux fleet example must validate");
        assert_eq!(cfg.runner.count, 20);
        assert_eq!(cfg.runner.runner_floor_mb, 1400);
        assert_eq!(cfg.runner.vm_total_mb, Some(28672));
        assert_eq!(cfg.runner.guest_reserve_mb, 0);
        assert_eq!(cfg.limits.memory_mb, 1400);
        assert_eq!(cfg.limits.cpus, 1.6);
        assert_eq!(cfg.limits.pids, 512);
        assert_eq!(cfg.runner.image, "ezgha-runner:latest");
        assert_eq!(cfg.limits.cgroup_parent.as_deref(), Some("actions.slice"));
        assert_eq!(cfg.failure_ladder, FailureLadderConfig::default());
    }

    #[test]
    fn legacy_config_without_host_reserve_or_cgroup_parent_still_loads() {
        let raw = r#"
version = 1
[github]
scope = "repo"
target = "owner/repo"
[runner]
labels = ["self-hosted"]
count = 10
image = "img:latest"
[limits]
memory_mb = 2048
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        let cfg = load_from_str(raw, "legacy-host-reserve").unwrap();
        assert_eq!(cfg.runner.host_reserve_mb, 0);
        assert_eq!(cfg.limits.cgroup_parent, None);
    }

    #[test]
    fn legacy_config_without_host_containment_defaults_to_auto() {
        let raw = r#"
version = 1
[github]
scope = "repo"
target = "owner/repo"
[runner]
labels = ["self-hosted"]
count = 4
image = "img:latest"
[limits]
memory_mb = 1400
cpus = 1.6
pids = 512
[policy]
minimum_isolation = "container"
"#;
        let cfg = load_from_str(raw, "legacy-host-containment").unwrap();
        assert_eq!(cfg.policy.host_containment, HostContainment::Auto);
    }

    #[test]
    fn host_containment_parses_vm_boundary() {
        let raw = r#"
version = 1
[github]
scope = "repo"
target = "owner/repo"
[runner]
labels = ["self-hosted"]
count = 4
image = "img:latest"
[limits]
memory_mb = 1400
cpus = 1.6
pids = 512
[policy]
minimum_isolation = "container"
host_containment = "vm"
"#;
        let cfg = load_from_str(raw, "vm-host-containment").unwrap();
        assert_eq!(cfg.policy.host_containment, HostContainment::Vm);
        cfg.validate().unwrap();
    }

    #[test]
    fn host_containment_rejects_unknown_boundary() {
        let raw = r#"
version = 1
[github]
scope = "repo"
target = "owner/repo"
[runner]
labels = ["self-hosted"]
count = 4
image = "img:latest"
[limits]
memory_mb = 1400
cpus = 1.6
pids = 512
[policy]
minimum_isolation = "container"
host_containment = "bare-metal"
"#;
        assert!(
            load_from_str(raw, "bad-host-containment").is_err(),
            "an unknown host_containment value must fail closed"
        );
    }

    #[test]
    fn cgroup_parent_accepts_systemd_slice_name() {
        let mut cfg = valid_config();
        cfg.limits.cgroup_parent = Some("actions.slice".into());
        cfg.validate().unwrap();
    }

    #[test]
    fn cgroup_parent_rejects_path_and_whitespace_injection() {
        let mut cfg = valid_config();
        for parent in ["", " ", "actions.slice/child", "../escape", "actions slice"] {
            cfg.limits.cgroup_parent = Some(parent.into());
            assert!(cfg.validate().is_err(), "unsafe parent: {parent:?}");
        }
    }

    #[test]
    fn host_envelope_rejects_vm_total_above_physical_host_minus_reserve() {
        let mut cfg = valid_config();
        cfg.runner.vm_total_mb = Some(60_000);
        cfg.runner.host_reserve_mb = 4_096;
        assert!(cfg.validate_host_envelope(64_000).is_err());
        cfg.runner.vm_total_mb = Some(59_000);
        assert!(cfg.validate_host_envelope(64_000).is_ok());
    }

    #[test]
    fn reject_zero_memory() {
        let mut cfg = valid_config();
        cfg.limits.memory_mb = 0;
        assert!(cfg.validate().is_err());
    }

    #[test]
    fn reject_zero_runner_floor_mb() {
        let mut cfg = valid_config();
        cfg.runner.runner_floor_mb = 0;
        assert!(cfg.validate().is_err());
    }

    #[test]
    fn reject_memory_below_floor() {
        let mut cfg = valid_config();
        cfg.limits.memory_mb = 511;
        assert!(cfg.validate().is_err());
        cfg.limits.memory_mb = 512;
        assert!(cfg.validate().is_ok());
    }

    #[test]
    fn reject_zero_cpus() {
        let mut cfg = valid_config();
        cfg.limits.cpus = 0.0;
        assert!(cfg.validate().is_err());
    }

    #[test]
    fn reject_subminimum_cpus() {
        let mut cfg = valid_config();
        cfg.limits.cpus = 0.25;
        assert!(cfg.validate().is_err());
        cfg.limits.cpus = 0.5;
        assert!(cfg.validate().is_ok());
    }

    #[test]
    fn reject_non_finite_cpus() {
        let mut cfg = valid_config();
        cfg.limits.cpus = f64::NAN;
        assert!(cfg.validate().is_err());
        cfg.limits.cpus = f64::INFINITY;
        assert!(cfg.validate().is_err());
    }

    #[test]
    fn reject_zero_pids() {
        let mut cfg = valid_config();
        cfg.limits.pids = 0;
        assert!(cfg.validate().is_err());
    }

    #[test]
    fn reject_zero_min_free_disk_gb() {
        let mut cfg = valid_config();
        cfg.limits.min_free_disk_gb = 0;

        let err = cfg.validate().unwrap_err();

        assert!(format!("{err:#}").contains("limits.min_free_disk_gb must be at least 1"));
    }

    #[test]
    fn reject_zero_count() {
        let mut cfg = valid_config();
        cfg.runner.count = 0;
        // Deliberately parked configs without a cgroup slice (e.g. macOS) allow count = 0.
        cfg.limits.cgroup_parent = None;
        assert!(cfg.validate().is_ok());

        cfg.limits.cgroup_parent = Some("actions.slice".into());
        assert!(cfg.validate().is_err());
    }

    /// Bead jleechan-5khv: `seccomp_profile` renders into
    /// `--security-opt seccomp=<path>`. An empty value would produce a
    /// dangling option on the one setting that must never be ambiguous, so it
    /// must be rejected rather than silently accepted.
    #[test]
    fn reject_empty_seccomp_profile() {
        let mut cfg = valid_config();
        cfg.limits.seccomp_profile = Some(String::new());
        let err = cfg.validate().unwrap_err();
        assert!(
            format!("{err:#}").contains("seccomp_profile"),
            "expected an empty-seccomp_profile rejection, got: {err:#}"
        );
    }

    #[test]
    fn userns_opt_ins_default_off() {
        let cfg = valid_config();
        assert!(!cfg.limits.allow_userns, "allow_userns must default off");
        assert!(
            cfg.limits.seccomp_profile.is_none(),
            "seccomp_profile must default unset"
        );
    }

    #[test]
    fn reject_empty_target() {
        let mut cfg = valid_config();
        cfg.github.target = "   ".into();
        assert!(cfg.validate().is_err());
    }

    #[test]
    fn reject_repo_target_without_single_slash() {
        let mut cfg = valid_config();
        cfg.github.scope = Scope::Repo;
        cfg.github.target = "justowner".into();
        assert!(cfg.validate().is_err());
        cfg.github.target = "owner/repo/extra".into();
        assert!(cfg.validate().is_err());
        cfg.github.target = "owner/repo".into();
        assert!(cfg.validate().is_ok());
    }

    #[test]
    fn org_scope_allows_bare_target() {
        let mut cfg = valid_config();
        cfg.github.scope = Scope::Org;
        cfg.github.target = "myorg".into();
        cfg.queue_monitor.enabled = false;
        assert!(cfg.validate().is_ok());
    }

    #[test]
    fn queue_monitor_requires_repo_for_org_scope_when_enabled() {
        let mut cfg = valid_config();
        cfg.github.scope = Scope::Org;
        cfg.github.target = "myorg".into();
        cfg.queue_monitor.enabled = false;
        cfg.queue_monitor.enabled = true;
        assert!(cfg.validate().is_err());
        cfg.queue_monitor.repo = Some("owner/repo".into());
        assert!(cfg.validate().is_ok());
    }

    #[test]
    fn reject_invalid_queue_monitor_values() {
        let mut cfg = valid_config();
        cfg.queue_monitor.tail_warn_minutes = 0;
        assert!(cfg.validate().is_err());
        cfg.queue_monitor.tail_warn_minutes = 20;
        cfg.queue_monitor.check_interval_seconds = 59;
        assert!(cfg.validate().is_err());
        cfg.queue_monitor.check_interval_seconds = 300;
        cfg.queue_monitor.stale_hours = 0;
        assert!(cfg.validate().is_err());
        cfg.queue_monitor.stale_hours = 9;
        assert!(cfg.validate().is_err());
        cfg.queue_monitor.stale_hours = 8;
        cfg.queue_monitor.consecutive_alert_threshold = 0;
        assert!(cfg.validate().is_err());
        cfg.queue_monitor.consecutive_alert_threshold = 2;
        for repo in [
            "owner-only",
            "owner/",
            "/repo",
            " owner/repo",
            "owner/repo ",
        ] {
            cfg.queue_monitor.repo = Some(repo.into());
            assert!(cfg.validate().is_err(), "{repo:?} should be invalid");
        }
        cfg.queue_monitor.repo = Some("owner/repo".into());
        assert!(cfg.validate().is_ok());
    }

    #[test]
    fn canary_requires_repo_for_org_scope_when_enabled() {
        let mut cfg = valid_config();
        cfg.github.scope = Scope::Org;
        cfg.github.target = "myorg".into();
        cfg.queue_monitor.enabled = false;
        cfg.canary.enabled = true;
        assert!(cfg.validate().is_err());
        cfg.canary.repo = Some("owner/repo".into());
        assert!(cfg.validate().is_ok());
    }

    #[test]
    fn reject_invalid_canary_values() {
        let mut cfg = valid_config();
        cfg.canary.repo = Some("owner/".into());
        assert!(cfg.validate().is_err());
        cfg.canary.repo = Some("owner/repo".into());
        cfg.canary.workflow = " ".into();
        assert!(cfg.validate().is_err());
        cfg.canary.workflow = "selftest.yml".into();
        cfg.canary.ref_name = "".into();
        assert!(cfg.validate().is_err());
        cfg.canary.ref_name = "main".into();
        cfg.canary.slo_start_seconds = 0;
        assert!(cfg.validate().is_err());
        cfg.canary.slo_start_seconds = 90;
        cfg.canary.check_interval_seconds = 59;
        assert!(cfg.validate().is_err());
        cfg.canary.check_interval_seconds = 600;
        cfg.canary.poll_timeout_seconds = 0;
        assert!(cfg.validate().is_err());
        cfg.canary.poll_timeout_seconds = 10;
        cfg.canary.poll_interval_seconds = 11;
        assert!(cfg.validate().is_err());
        cfg.canary.poll_interval_seconds = 5;
        assert!(cfg.validate().is_ok());
    }

    #[test]
    fn load_legacy_config_without_queue_monitor_defaults_disabled() {
        let raw = r#"
version = 1
[github]
scope = "repo"
target = "owner/repo"
[runner]
labels = ["self-hosted"]
count = 1
image = "img:latest"
[limits]
memory_mb = 2048
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        let cfg = load_from_str(raw, "legacy-no-queue-monitor").unwrap();
        assert!(cfg.queue_monitor.enabled);
        assert_eq!(cfg.queue_monitor.tail_warn_minutes, 20);
        assert_eq!(cfg.queue_monitor.check_interval_seconds, 300);
        assert!(!cfg.canary.enabled);
        assert_eq!(cfg.canary.workflow, "selftest.yml");
        assert_eq!(cfg.canary.check_interval_seconds, 600);
    }

    #[test]
    fn example_configs_load_without_queue_monitor_block() {
        load_from_str(
            include_str!("../config/config.toml.linux.example"),
            "linux-example",
        )
        .unwrap();
        load_from_str(
            include_str!("../config/config.toml.mac.example"),
            "mac-example",
        )
        .unwrap();
    }

    #[test]
    fn reject_wrong_version() {
        let mut cfg = valid_config();
        cfg.version = CURRENT_VERSION + 1;
        assert!(cfg.validate().is_err());
    }

    #[test]
    fn load_rejects_unknown_field() {
        let raw = r#"
version = 1
[github]
scope = "repo"
target = "owner/repo"
[runner]
labels = ["self-hosted"]
count = 1
image = "img:latest"
[limits]
memory_mb = 2048
cpus = 2.0
pids = 512
typo_min_free_disk_gb = 10
[policy]
minimum_isolation = "container"
"#;
        let err = load_from_str(raw, "unknown").unwrap_err();
        assert!(
            format!("{err:#}").contains("typo_min_free_disk_gb")
                || format!("{err:#}").to_lowercase().contains("unknown"),
            "expected unknown-field error, got: {err:#}"
        );
    }

    #[test]
    fn load_rejects_zero_memory_from_disk() {
        let raw = r#"
version = 1
[github]
scope = "repo"
target = "owner/repo"
[runner]
labels = ["self-hosted"]
count = 1
image = "img:latest"
[limits]
memory_mb = 0
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        assert!(load_from_str(raw, "zeromem").is_err());
    }

    #[test]
    fn load_rejects_wrong_version_from_disk() {
        let raw = r#"
version = 999
[github]
scope = "repo"
target = "owner/repo"
[runner]
labels = ["self-hosted"]
count = 1
image = "img:latest"
[limits]
memory_mb = 2048
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
"#;
        assert!(load_from_str(raw, "ver").is_err());
    }

    #[test]
    fn alert_config_deserializes_slack_bot_token_and_channel() {
        let raw = r#"
version = 1
[github]
scope = "org"
target = "jleechanorg"
[runner]
labels = ["self-hosted"]
count = 1
image = "img:latest"
[limits]
memory_mb = 2048
cpus = 2.0
pids = 512
[policy]
minimum_isolation = "container"
[alert]
slack_bot_token = "xoxb-test-token"
slack_channel = "C0AJ3SD5C79"
"#;
        let cfg: Config = toml::from_str(raw).unwrap();
        assert_eq!(
            cfg.alert.slack_bot_token.as_deref(),
            Some("xoxb-test-token")
        );
        assert_eq!(cfg.alert.slack_channel.as_deref(), Some("C0AJ3SD5C79"));
        assert_eq!(cfg.alert.slack_webhook_url, None);
    }

    /// Owns the temporary directory the probe stubs live in; removed on drop so a
    /// failing assertion cannot leave debris behind.
    struct TempDir(std::path::PathBuf);

    impl TempDir {
        fn new(tag: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("ezgha-wsfs-{}-{tag}", std::process::id()));
            std::fs::create_dir_all(&dir).expect("temp dir");
            Self(dir)
        }

        fn path(&self) -> &std::path::Path {
            &self.0
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// Write a `findmnt` stub honouring `STUB_FSTYPE`, `STUB_EXIT` and `STUB_SLEEP`.
    fn findmnt_stub(dir: &std::path::Path) -> std::path::PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let stub = dir.join("findmnt");
        std::fs::write(
            &stub,
            "#!/bin/sh\n[ -z \"${STUB_SLEEP:-}\" ] || sleep \"$STUB_SLEEP\"\n\
             printf '%s\\n' \"${STUB_FSTYPE:-}\"\nexit \"${STUB_EXIT:-0}\"\n",
        )
        .expect("write findmnt stub");
        std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755))
            .expect("chmod stub");
        stub
    }

    #[test]
    fn workspace_fstype_rejection_blocks_fuse_mounts() {
        // The 2026-10-28 outage shape: a FUSE workspace made every job die in
        // "Set up job" with EBUSY on _work/_actions.
        for listing in [
            "fuse.ext4",
            "fuse2fs",
            "fuse",
            "fuseblk",
            "  fuse.ext4  ",
            "ext4\nfuse.ext4",
        ] {
            let message =
                workspace_fstype_rejection(listing, "/home/user/Scratch").unwrap_or_else(|| {
                    panic!("{listing:?} must be rejected as a workspace filesystem")
                });
            assert!(
                message.contains("Device or resource busy"),
                "rejection must name the observed failure: {message}"
            );
            assert!(
                message.contains("ext4 loop mount"),
                "rejection must describe the kernel-mount remedy: {message}"
            );
            // Repo rule: error strings must describe remediation, never embed a
            // runnable command for the next agent to execute.
            for forbidden in ["umount", "mount -o", "&&", "findmnt -no"] {
                assert!(
                    !message.contains(forbidden),
                    "error text must not embed {forbidden:?}: {message}"
                );
            }
        }
    }

    #[test]
    fn workspace_fstype_rejection_allows_kernel_filesystems() {
        for listing in [
            "ext4",
            "xfs",
            "btrfs",
            "overlay",
            "tmpfs",
            "virtiofs",
            "ext4\noverlay",
            "",
            "   \n",
        ] {
            assert!(
                workspace_fstype_rejection(listing, "/home/user/Scratch").is_none(),
                "{listing:?} must be accepted as a workspace filesystem"
            );
        }
    }

    #[test]
    fn validate_workspace_filesystem_rejects_fuse_accepts_ext4_and_fails_open() {
        let _lock = crate::alert::test_lock();
        let _env =
            crate::alert::EnvVarGuard::new(&["EZGHA_FINDMNT_BIN", "STUB_FSTYPE", "STUB_EXIT"]);
        let dir = TempDir::new("probe");
        let stub = findmnt_stub(dir.path());
        std::env::set_var("EZGHA_FINDMNT_BIN", &stub);

        std::env::set_var("STUB_FSTYPE", "fuse.ext4");
        std::env::remove_var("STUB_EXIT");
        let err = validate_workspace_filesystem("/home/user/Scratch")
            .expect_err("a FUSE workspace must be rejected")
            .to_string();
        assert!(err.contains("FUSE filesystem"), "{err}");

        std::env::set_var("STUB_FSTYPE", "ext4");
        validate_workspace_filesystem("/home/user/Scratch")
            .expect("a kernel-mounted workspace must be accepted");

        // Fail open when the probe exits non-zero ...
        std::env::set_var("STUB_EXIT", "1");
        validate_workspace_filesystem("/home/user/Scratch")
            .expect("an unverifiable workspace must not block startup");

        // ... when it reports nothing ...
        std::env::set_var("STUB_EXIT", "0");
        std::env::set_var("STUB_FSTYPE", "");
        validate_workspace_filesystem("/home/user/Scratch")
            .expect("an empty probe result must not block startup");
        let warning = unverified_workspace_warning("/home/user/Scratch", "no filesystem type");
        assert!(
            warning.contains("could not verify") && warning.contains("FUSE workspace guard"),
            "the unverified case must be announced, not silent: {warning}"
        );

        // ... and when it is missing entirely.
        std::env::set_var("EZGHA_FINDMNT_BIN", stub.with_file_name("does-not-exist"));
        validate_workspace_filesystem("/home/user/Scratch")
            .expect("a missing probe must not block startup");
    }

    #[test]
    fn validate_workspace_filesystem_abandons_a_hung_probe() {
        let _lock = crate::alert::test_lock();
        let _env = crate::alert::EnvVarGuard::new(&[
            "EZGHA_FINDMNT_BIN",
            "STUB_SLEEP",
            "EZGHA_WORKSPACE_PROBE_TIMEOUT_MS",
        ]);
        let dir = TempDir::new("hung");
        let stub = findmnt_stub(dir.path());
        std::env::set_var("EZGHA_FINDMNT_BIN", &stub);
        std::env::set_var("STUB_SLEEP", "30");
        std::env::set_var("EZGHA_WORKSPACE_PROBE_TIMEOUT_MS", "100");

        let started = std::time::Instant::now();
        validate_workspace_filesystem("/home/user/Scratch")
            .expect("a hung probe must fail open, not block startup");
        assert!(
            started.elapsed() < std::time::Duration::from_secs(5),
            "a hung probe must be abandoned at the budget (took {:?})",
            started.elapsed()
        );
    }

    #[test]
    fn probe_abandons_a_pipe_held_open_by_a_surviving_descendant() {
        let _lock = crate::alert::test_lock();
        let _env = crate::alert::EnvVarGuard::new(&[
            "EZGHA_FINDMNT_BIN",
            "EZGHA_WORKSPACE_PROBE_TIMEOUT_MS",
        ]);
        let dir = TempDir::new("pipe");
        use std::os::unix::fs::PermissionsExt;
        let stub = dir.path().join("findmnt");
        // The direct child exits at once; its backgrounded descendant inherits the
        // stdout pipe and sleeps well past the budget, so an unbounded
        // read_to_end would block here.
        std::fs::write(
            &stub,
            "#!/bin/sh\n( sleep 30 ) &\nprintf '%s\\n' ext4\nexit 0\n",
        )
        .expect("write stub");
        std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).expect("chmod");
        std::env::set_var("EZGHA_FINDMNT_BIN", &stub);
        std::env::set_var("EZGHA_WORKSPACE_PROBE_TIMEOUT_MS", "150");

        let started = std::time::Instant::now();
        validate_workspace_filesystem("/home/user/Scratch")
            .expect("an inherited-pipe probe must fail open, not block startup");
        assert!(
            started.elapsed() < std::time::Duration::from_secs(5),
            "an inherited pipe must not extend startup (took {:?})",
            started.elapsed()
        );
    }

    #[test]
    fn config_validate_rejects_a_fuse_backed_workspace() {
        let _lock = crate::alert::test_lock();
        let _env = crate::alert::EnvVarGuard::new(&["EZGHA_FINDMNT_BIN", "STUB_FSTYPE"]);
        let dir = TempDir::new("cfg");
        let stub = findmnt_stub(dir.path());
        std::env::set_var("EZGHA_FINDMNT_BIN", &stub);

        std::env::set_var("STUB_FSTYPE", "fuse.ext4");
        let mut cfg = valid_config();
        cfg.runner.workspace_host_path = Some("/home/user/Scratch".into());
        let err = cfg
            .validate()
            .expect_err("Config::validate must reject a FUSE-backed workspace")
            .to_string();
        assert!(err.contains("runner.workspace_host_path"), "{err}");

        std::env::set_var("STUB_FSTYPE", "ext4");
        cfg.validate()
            .expect("Config::validate must accept a kernel-mounted workspace");
    }

    #[test]
    fn config_validate_rejects_a_blank_workspace_path() {
        let mut cfg = valid_config();
        cfg.runner.workspace_host_path = Some("   ".into());
        let err = cfg
            .validate()
            .expect_err("a blank workspace path must be rejected")
            .to_string();
        assert!(err.contains("must not be empty"), "{err}");
    }

    #[test]
    fn config_validate_enforces_absolute_git_mirror_host_path() {
        for bad in ["", "   ", "~/.cache/ezgha/git-mirrors", "relative/mirrors"] {
            let mut cfg = valid_config();
            cfg.runner.git_mirror_host_path = Some(PathBuf::from(bad));
            let err = cfg
                .validate()
                .expect_err(&format!("git_mirror_host_path={bad:?} must be rejected"))
                .to_string();
            assert!(err.contains("runner.git_mirror_host_path"), "{err}");
        }

        let mut ok_cfg = valid_config();
        ok_cfg.runner.git_mirror_host_path = Some(PathBuf::from("/var/cache/ezgha/git-mirrors"));
        ok_cfg
            .validate()
            .expect("absolute git_mirror_host_path must be accepted");
    }

    #[test]
    fn config_validate_enforces_absolute_npm_cache_host_path() {
        for bad in ["", "  ", "relative/npm", "~/npm", " /leading", "/trailing "] {
            let mut cfg = valid_config();
            cfg.runner.npm_cache_host_path = Some(PathBuf::from(bad));
            let err = cfg
                .validate()
                .expect_err(&format!("npm_cache_host_path={bad:?} must be rejected"))
                .to_string();
            assert!(err.contains("runner.npm_cache_host_path"), "{err}");
            if !bad.trim().is_empty() {
                assert!(
                    err.contains(
                        "runner.npm_cache_host_path must be an absolute path without leading '~'"
                    ),
                    "{err}"
                );
            }
        }

        let mut ok_cfg = valid_config();
        ok_cfg.runner.npm_cache_host_path = Some(PathBuf::from("/var/cache/ezgha/npm-cache"));
        ok_cfg
            .validate()
            .expect("absolute npm_cache_host_path must be accepted");
    }
}
