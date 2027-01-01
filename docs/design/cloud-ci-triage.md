# Cloud CI triage prototype

## Problem

`./doctor-runner` is the authority on runner health, but it needs the runner host. A
cloud agent has only GitHub. When a pull request is red or stuck, each agent works out
the same facts by hand from several API calls, and three mistakes are easy to make:

- reading an empty answer as a pass, when GitHub lists no runs for a commit
- reading an expired run as a setup failure, because GitHub drops steps and logs from old runs
- blaming the runner, or the test, from a phrase in a log

## Proposal

One read-only script gathers those facts once and says where each job broke. The agent
still decides why. A small workflow runs the script whenever CI fails, so the evidence
is saved before GitHub drops the steps and log.

| Stage | Structured fact behind it |
| --- | --- |
| `not_started`, `running` | the job's status |
| `cancelled`, `timed_out` | the job's conclusion |
| `never_got_a_runner` | the job failed with no runner ID |
| `runner_setup_failed` | the failed step is GitHub's own "Set up job" |
| `workflow_step_failed` | another step failed |
| `failed_without_a_failed_step` | the job failed, but none of its steps did |
| `steps_unavailable` | GitHub returned no steps, which also happens on old runs |

Log and annotation text is attached as untrusted evidence. It never changes the stage,
so new wording in a log can't misroute anything.

## Related work

Bead `bd-mfm2` has an earlier packet tool that turns a failed run into a message for a
chat agent and checks the reply. It needs a protected default branch, so it can't read
this repository yet, and it lists nothing for a job that is still waiting. This script
covers those cases. It doesn't redact secrets beyond GitHub's own masking or check an
agent's reply. If both are kept, they should share one collector.

## Limits

- It doesn't name a cause, rerun, cancel, comment or change anything.
- It says nothing about fleet health. `not_started` can mean a busy, broken or paused
  fleet, a concurrency group or an approval gate.
- The workflow never sees a job that never finishes. Use `--pr` or `--run` for those.
- The workflow covers this repository only. The script reads any repository that the
  caller's GitHub login can read.
- `--pr` reads up to 100 runs, and each run up to 100 jobs. Anything past that is listed
  as a gap.

## Blast radius

- **Fleet:** none. The workflow runs on `ubuntu-latest` and takes no fleet slot.
- **API:** at most 20 GET requests per failed run, on the workflow's own token and not
  the fleet's App token. The busiest hour in the visible history had 22 failed runs of
  the three watched workflows (2026-07-08, 09:00 UTC). That makes 440 requests at most,
  against GitHub's limit of 1,000 an hour per repository for that token.
- **Cost:** none expected. Standard hosted runners are free for public repositories, and
  `scripts/gh-actions-cost-alert.sh` already permits them.
- **Rollback:** delete the workflow file. Nothing else calls the script.

## Next steps, not built

1. Say whether the same job also fails on the default branch.
2. Call the workflow from other repositories.
