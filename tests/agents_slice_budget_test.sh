#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/scripts/host/agents-slice-budget.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

unset AGENTS_SLICE_MEMORY_HIGH_GIB AGENTS_SLICE_MEMORY_MAX_GIB
agents_slice_budget_init 63808340 || fail "default profile rejected its measured host"
[ "$AGENTS_MEMORY_MAX_BYTES" = 12348030976 ] || fail "default cap changed"
[ "$AGENTS_MEMORY_HIGH_BYTES" = 10737418240 ] || fail "default high watermark changed"

AGENTS_SLICE_MEMORY_HIGH_GIB=24
AGENTS_SLICE_MEMORY_MAX_GIB=28
agents_slice_budget_init 83886080 || fail "24G profile rejected an 80-GiB host"
[ "$AGENTS_MEMORY_MAX_BYTES" = 30064771072 ] || fail "28G max bytes incorrect"
[ "$AGENTS_MEMORY_HIGH_BYTES" = 25769803776 ] || fail "24G high bytes incorrect"
[ "$AGENTS_SLICE_MEMORY_HIGH_GIB" = 24 ] || fail "configured high input was reassigned"
if agents_slice_budget_init 73400320 >/dev/null 2>&1; then fail "24G/28G profile passed without the required aggregate reserve"; fi

unset AGENTS_SLICE_MEMORY_MAX_GIB
if agents_slice_budget_init 83886080 >/dev/null 2>&1; then fail "partial override accepted"; fi
AGENTS_SLICE_MEMORY_HIGH_GIB=24 AGENTS_SLICE_MEMORY_MAX_GIB=24
if agents_slice_budget_init 83886080 >/dev/null 2>&1; then fail "invalid high/max ordering accepted"; fi
echo "OK: agents.slice budget defaults, byte math, and host reserve are enforced"
