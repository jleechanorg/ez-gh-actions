#!/usr/bin/env bash
# Shared, fail-closed selector for optional larger interactive-agent budgets.
# Source this file, then call agents_slice_budget_init with MemTotal in KiB.
agents_slice_budget_init() {
  local mem_total_kib="$1" high_gib="${AGENTS_SLICE_MEMORY_HIGH_GIB:-}" max_gib="${AGENTS_SLICE_MEMORY_MAX_GIB:-}"
  [[ "$mem_total_kib" =~ ^[1-9][0-9]*$ ]] || {
    echo "FAIL: invalid MemTotal for agents.slice budget" >&2; return 1;
  }
  if [ -z "$high_gib" ] && [ -z "$max_gib" ]; then
    AGENTS_MEMORY_MAX_BYTES=12348030976
    AGENTS_MEMORY_HIGH_BYTES=10737418240
    AGENTS_MEMORY_MAX_SYSTEMD=11776M
    AGENTS_MEMORY_HIGH_SYSTEMD=10G
  else
    [[ "$high_gib" =~ ^[1-9][0-9]*$ && "$max_gib" =~ ^[1-9][0-9]*$ ]] || {
      echo "FAIL: set both AGENTS_SLICE_MEMORY_HIGH_GIB and AGENTS_SLICE_MEMORY_MAX_GIB to positive whole GiB values" >&2; return 1;
    }
    local host_gib max_safe_gib
    host_gib=$(( mem_total_kib / 1048576 ))
    max_safe_gib=8589934591 # Largest whole GiB that fits signed 64-bit byte math.
    [ "$host_gib" -le "$max_safe_gib" ] || host_gib="$max_safe_gib"
    decimal_le() {
      local value="$1" limit="$2"
      [ "${#value}" -lt "${#limit}" ] || { [ "${#value}" -eq "${#limit}" ] && { [[ "$value" < "$limit" ]] || [ "$value" = "$limit" ]; }; }
    }
    decimal_le "$high_gib" "$host_gib" && decimal_le "$max_gib" "$host_gib" || {
      echo "FAIL: agents.slice GiB values cannot exceed host MemTotal ($host_gib whole GiB)" >&2; return 1;
    }
    [ "$high_gib" -lt "$max_gib" ] || {
      echo "FAIL: AGENTS_SLICE_MEMORY_HIGH_GIB must be below AGENTS_SLICE_MEMORY_MAX_GIB" >&2; return 1;
    }
    AGENTS_MEMORY_HIGH_BYTES=$((high_gib * 1073741824))
    AGENTS_MEMORY_MAX_BYTES=$((max_gib * 1073741824))
    AGENTS_MEMORY_HIGH_SYSTEMD="${high_gib}G"
    AGENTS_MEMORY_MAX_SYSTEMD="${max_gib}G"
  fi
  # Keep the Release 1 four-cap envelope and reserve intact: Actions 28G,
  # QEMU 10G, agents selected cap, automation 5G, plus max(2G, 10% MemTotal).
  ENFORCED_ACTIONS_MAX_BYTES=30064771072
  ENFORCED_QEMU_MAX_BYTES=10737418240
  ENFORCED_AGENTS_MAX_BYTES="$AGENTS_MEMORY_MAX_BYTES"
  ENFORCED_AUTOMATION_MAX_BYTES=5368709120
  AGENTS_HARD_LIMITS_SUM_KIB=$(( ENFORCED_ACTIONS_MAX_BYTES / 1024 + ENFORCED_QEMU_MAX_BYTES / 1024 + AGENTS_MEMORY_MAX_BYTES / 1024 + ENFORCED_AUTOMATION_MAX_BYTES / 1024 ))
  AGENTS_RESERVE_KIB=$(( mem_total_kib / 10 ))
  [ "$AGENTS_RESERVE_KIB" -ge 2097152 ] || AGENTS_RESERVE_KIB=2097152
  AGENTS_COMPUTED_FLOOR_KIB=$(( AGENTS_HARD_LIMITS_SUM_KIB + AGENTS_RESERVE_KIB ))
  [ "$mem_total_kib" -ge "$AGENTS_COMPUTED_FLOOR_KIB" ] || {
    echo "FAIL: host MemTotal (${mem_total_kib} KiB) is below the required computed floor (${AGENTS_COMPUTED_FLOOR_KIB} KiB: four hard caps ${AGENTS_HARD_LIMITS_SUM_KIB} KiB + reserve ${AGENTS_RESERVE_KIB} KiB)" >&2
    return 1
  }
}

# GNU sed on the Linux target replaces the unit via a unique temporary file.
render_agents_slice() {
  sed -i -e "s|^MemoryHigh=.*|MemoryHigh=${AGENTS_MEMORY_HIGH_SYSTEMD}|" \
         -e "s|^MemoryMax=.*|MemoryMax=${AGENTS_MEMORY_MAX_SYSTEMD}|" "$1"
}
