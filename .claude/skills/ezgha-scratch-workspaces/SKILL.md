---
name: ezgha-scratch-workspaces
description: Policy and migration script for placing agent workspaces and captures on Disk Magician Scratch instead of /tmp (bead jleechan-0yic), including the Linux fuse2fs caveat (bead jleechan-tshq).
---

## Scratch, not /tmp, for agent workspaces (bead jleechan-0yic)

`/tmp` lives on the root filesystem that the runner-admission floor protects: on 2026-10-28
jeff-ubuntu hit 14 GB free with 232 GB of stale agent scratch in `/tmp`, ezgha correctly paused
admission, and the fleet drained from 20 to 3 runners. The Disk Magician scratch volume is a
separate, sparse, quota-bounded filesystem (`/Volumes/diskm-scratch` on macOS, `~/Scratch` on
Linux), so scratch growth there cannot starve CI admission.

Every workspace- and capture-scale producer must therefore resolve its root:

```bash
SCRATCH="$(~/.claude/skills/scratch-space/scripts/scratch-dir.sh <purpose> 2>/dev/null || echo /tmp)"
```

`scripts/install_scratch_migration.py` is the git-tracked encoding of that migration: it applies
the pattern set to a host's `~/.claude`, idempotently, and refuses to guess when a file has drifted
or a pattern is ambiguous.

```bash
./scripts/install_scratch_migration.py                    # dry-run, prints the plan
./scripts/install_scratch_migration.py --apply            # migrate this host
./scripts/install_scratch_migration.py --root <dir> --json report.json
```

KB-scale temp files (export exclusion lists, status markers, watchdog logs) intentionally stay in
`/tmp`; only workspace and capture producers are migrated. Never relocate an existing live
workspace — moving a checkout invalidates absolute git worktree/config paths.

**Linux caveat (bead jleechan-tshq).** The Linux scratch volume is mounted with `fuse2fs`, which
rejects `open(O_CREAT|O_EXCL|O_RDWR, 0444)` — exactly how git creates a loose object — so
`git clone`/`add`/`commit` fail there with `EACCES` while plain writes succeed. macOS is unaffected
(`/Volumes/diskm-scratch` is APFS). Everything git-based therefore probes the root before trusting
it and falls back to `${TMPDIR:-/tmp}` until the mount defect is fixed.
