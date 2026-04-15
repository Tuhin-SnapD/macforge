#!/bin/bash
#
# "One heartbeat for your whole Mac." — MacPulse
#
# Single-pane system health dashboard: battery (SoC + health), RAM pressure,
# disk usage, and CPU thermal load — all in one glance. Fires a macOS
# notification if anything crosses warn/crit thresholds. No sudo needed;
# uses load-average proxy for thermals. Supports --json and --watch modes.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# --- thresholds (configurable via env) ---

# RAM: free % from memory_pressure (lower = worse).
MACPULSE_RAM_WARN="${MACPULSE_RAM_WARN:-22}"
MACPULSE_RAM_CRIT="${MACPULSE_RAM_CRIT:-12}"

# Disk: used % of boot volume.
MACPULSE_DISK_WARN="${MACPULSE_DISK_WARN:-80}"
MACPULSE_DISK_CRIT="${MACPULSE_DISK_CRIT:-92}"

# Thermal: 1-minute load average vs CPU count ratios.
MACPULSE_LOAD_WARN_RATIO="${MACPULSE_LOAD_WARN_RATIO:-0.85}"
MACPULSE_LOAD_CRIT_RATIO="${MACPULSE_LOAD_CRIT_RATIO:-1.15}"

# Battery: SoC floors.
MACPULSE_BAT_WARN="${MACPULSE_BAT_WARN:-25}"
MACPULSE_BAT_CRIT="${MACPULSE_BAT_CRIT:-10}"

# Notification: 1 = print to terminal only (skip Notification Center).
MACPULSE_QUIET="${MACPULSE_QUIET:-0}"

usage() {
  cat <<'EOF'
MacPulse — system health dashboard (no sudo)

Usage:
  macpulse.sh                  One-shot dashboard + notify if anything is off
  macpulse.sh --watch SEC      Re-check every SEC seconds (min 30)
  macpulse.sh --json           Machine-readable JSON output (one object)
  macpulse.sh --dry-run        Show what notifications would fire
  macpulse.sh --help

Environment (all optional):
  MACPULSE_RAM_WARN / _CRIT        free memory % thresholds (default 22 / 12)
  MACPULSE_DISK_WARN / _CRIT       used disk % thresholds   (default 80 / 92)
  MACPULSE_LOAD_WARN_RATIO / _CRIT load vs ncpu ratios      (default 0.85 / 1.15)
  MACPULSE_BAT_WARN / _CRIT        battery SoC % floors     (default 25 / 10)
  MACPULSE_QUIET=1                  terminal-only (no macOS notification)
EOF
}

# ── helpers ───────────────────────────────────────────────────────────

notify_user() {
  local title msg
  title="${1:-MacPulse}"
  msg="${2:-}"
  if [[ "${MACPULSE_QUIET:-0}" == "1" ]]; then
    echo -e "${YELLOW}${title}:${NC} $msg"
    return
  fi
  osascript -e "display notification \"$(echo "$msg" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\" with title \"$(echo "$title" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\"" 2>/dev/null \
    || echo -e "${YELLOW}${title}:${NC} $msg"
}

# tag_level "ok|warn|crit" → coloured tag string
tag_level() {
  case "$1" in
    ok)   echo -e "${GREEN}OK${NC}" ;;
    warn) echo -e "${YELLOW}WARN${NC}" ;;
    crit) echo -e "${RED}CRIT${NC}" ;;
    *)    echo -e "${DIM}?${NC}" ;;
  esac
}

# ── battery ───────────────────────────────────────────────────────────

battery_info() {
  # Outputs: soc (0-100 or empty), source (AC|Battery|unknown)
  local line pct src first
  first=$(pmset -g batt 2>/dev/null | head -1 || true)
  if echo "$first" | grep -qiF "AC Power"; then
    src="AC"
  elif echo "$first" | grep -qiF "Battery Power"; then
    src="Battery"
  else
    src="unknown"
  fi
  line=$(pmset -g batt 2>/dev/null | grep -F 'InternalBattery' | tail -1 || true)
  pct=""
  if [ -n "$line" ]; then
    pct=$(echo "$line" | sed -n 's/^[^%]*[[:space:]]\([0-9][0-9]*\)%;.*/\1/p')
  fi
  echo "${pct:-}|${src}"
}

battery_health() {
  # ioreg cycle count + max capacity vs design
  local cycles max_cap design_cap health_pct ioreg_out
  ioreg_out=$(ioreg -rc AppleSmartBattery -w0 2>/dev/null || true)
  cycles=$(echo "$ioreg_out" | awk -F' = ' '/"CycleCount"/ && !/BatteryData/ {gsub(/[^0-9]/,"",$2); print $2; exit}')
  max_cap=$(echo "$ioreg_out" | awk -F' = ' '/"AppleRawMaxCapacity"/ && !/BatteryData/ {gsub(/[^0-9]/,"",$2); print $2; exit}')
  design_cap=$(echo "$ioreg_out" | awk -F' = ' '/"DesignCapacity"/ && !/BatteryData/ {gsub(/[^0-9]/,"",$2); print $2; exit}')
  health_pct=""
  if [[ "${max_cap:-0}" =~ ^[0-9]+$ ]] && [[ "${design_cap:-0}" =~ ^[0-9]+$ ]] && (( design_cap > 0 )); then
    health_pct=$(awk -v m="$max_cap" -v d="$design_cap" 'BEGIN { printf "%.0f", (m / d) * 100 }')
  fi
  echo "${cycles:-?}|${health_pct:-?}"
}

eval_battery() {
  local info soc src health cycles health_pct level
  info=$(battery_info)
  soc="${info%%|*}"
  src="${info##*|}"

  health=$(battery_health)
  cycles="${health%%|*}"
  health_pct="${health##*|}"

  level="ok"
  if [[ "${soc:-}" =~ ^[0-9]+$ ]]; then
    if (( soc <= MACPULSE_BAT_CRIT )); then
      level="crit"
    elif (( soc <= MACPULSE_BAT_WARN )); then
      level="warn"
    fi
  fi

  echo -e "  $(tag_level "$level")  ${BOLD}Battery${NC}  SoC=${soc:-?}%  source=${src}  health=${health_pct}%  cycles=${cycles}"
  echo "${level}|bat|${soc:-?}% on ${src}, health ${health_pct}%"
}

# ── RAM ───────────────────────────────────────────────────────────────

memory_free_percent() {
  local line pct
  if command -v memory_pressure >/dev/null 2>&1; then
    line=$(memory_pressure 2>/dev/null | grep -F 'System-wide memory free percentage:' || true)
    if [ -n "$line" ]; then
      pct=$(echo "$line" | sed -n 's/.*: *\([0-9][0-9]*\)%.*/\1/p')
      if [[ "$pct" =~ ^[0-9]+$ ]]; then
        echo "$pct"
        return 0
      fi
    fi
  fi
  # fallback: vm_stat
  local page_size pages_free hw
  hw=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
  page_size=$(vm_stat 2>/dev/null | head -1 | sed -n 's/.*page size of \([0-9]*\) bytes.*/\1/p')
  pages_free=$(vm_stat 2>/dev/null | awk '/^Pages free/ {gsub(/\./,"",$NF); print $NF; exit}')
  if [ -z "${page_size:-}" ] || [ -z "${pages_free:-}" ] || [ "${hw:-0}" -eq 0 ] 2>/dev/null; then
    return 1
  fi
  awk -v f="$pages_free" -v p="$page_size" -v h="$hw" 'BEGIN { printf "%.0f", (100 * f * p / h) }' 2>/dev/null
}

total_ram_gb() {
  local bytes
  bytes=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
  awk -v b="$bytes" 'BEGIN { printf "%.0f", b / 1073741824 }' 2>/dev/null || echo "?"
}

eval_ram() {
  local free_pct total level
  free_pct=$(memory_free_percent || true)
  total=$(total_ram_gb)

  level="ok"
  if [[ "${free_pct:-}" =~ ^[0-9]+$ ]]; then
    if (( free_pct <= MACPULSE_RAM_CRIT )); then
      level="crit"
    elif (( free_pct <= MACPULSE_RAM_WARN )); then
      level="warn"
    fi
  fi

  echo -e "  $(tag_level "$level")  ${BOLD}RAM${NC}      free=${free_pct:-?}%  total=${total} GB"
  echo "${level}|ram|free ${free_pct:-?}% of ${total} GB"
}

# ── disk ──────────────────────────────────────────────────────────────

eval_disk() {
  local line used_pct avail total level
  # df on / with APFS — use the "Capacity" (use%) column.
  line=$(df -H / 2>/dev/null | tail -1 || true)
  used_pct=$(echo "$line" | awk '{gsub(/%/,"",$5); print $5}')
  avail=$(echo "$line" | awk '{print $4}')
  total=$(echo "$line" | awk '{print $2}')

  level="ok"
  if [[ "${used_pct:-}" =~ ^[0-9]+$ ]]; then
    if (( used_pct >= MACPULSE_DISK_CRIT )); then
      level="crit"
    elif (( used_pct >= MACPULSE_DISK_WARN )); then
      level="warn"
    fi
  fi

  echo -e "  $(tag_level "$level")  ${BOLD}Disk${NC}     used=${used_pct:-?}%  avail=${avail:-?}  total=${total:-?}"
  echo "${level}|disk|${used_pct:-?}% used, ${avail:-?} free"
}

# ── thermal (load proxy, no sudo) ────────────────────────────────────

eval_thermal() {
  local load n warn_thresh crit_thresh level temp_hint
  load=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}' || echo 0)
  n=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
  warn_thresh=$(awk -v n="$n" -v r="${MACPULSE_LOAD_WARN_RATIO}" 'BEGIN { printf "%.2f", n * r }')
  crit_thresh=$(awk -v n="$n" -v r="${MACPULSE_LOAD_CRIT_RATIO}" 'BEGIN { printf "%.2f", n * r }')

  level=$(awk -v L="$load" -v w="$warn_thresh" -v c="$crit_thresh" 'BEGIN {
    if (L+0 <= 0) { print "ok"; exit }
    if (L >= c) print "crit"
    else if (L >= w) print "warn"
    else print "ok"
  }')

  # Grab pmset thermal state as a bonus hint (no sudo needed).
  temp_hint=""
  local therm_line
  therm_line=$(pmset -g therm 2>/dev/null | grep -i 'CPU_Scheduler_Limit' | head -1 || true)
  if [ -n "$therm_line" ]; then
    temp_hint="  scheduler=$(echo "$therm_line" | awk '{print $NF}')"
  fi

  echo -e "  $(tag_level "$level")  ${BOLD}CPU/Temp${NC} load1=${load}  ncpu=${n}  warn>=${warn_thresh}  crit>=${crit_thresh}${temp_hint}"
  echo "${level}|cpu|load ${load} (${n} cores)"
}

# ── dashboard ─────────────────────────────────────────────────────────

run_dashboard() {
  local dry results=() line level domain detail
  local worst="ok" alerts=()
  dry="${1:-0}"

  echo ""
  echo -e "${BOLD}╔══════════════════════════════════════╗${NC}"
  echo -e "${BOLD}║          MacPulse  Health            ║${NC}"
  echo -e "${BOLD}╚══════════════════════════════════════╝${NC}"
  echo ""

  # Each eval_* prints a display line then echoes a data line on the last line.
  # Capture the data line (last line) for notification logic.
  local output

  output=$(eval_battery)
  echo "$output" | head -1
  results+=("$(echo "$output" | tail -1)")

  output=$(eval_ram)
  echo "$output" | head -1
  results+=("$(echo "$output" | tail -1)")

  output=$(eval_disk)
  echo "$output" | head -1
  results+=("$(echo "$output" | tail -1)")

  output=$(eval_thermal)
  echo "$output" | head -1
  results+=("$(echo "$output" | tail -1)")

  echo ""

  # Determine worst level and collect alert messages.
  for line in "${results[@]}"; do
    level="${line%%|*}"
    detail="${line#*|*|}"
    domain="${line#*|}"
    domain="${domain%%|*}"
    if [[ "$level" == "crit" ]]; then
      worst="crit"
      alerts+=("${domain}: ${detail}")
    elif [[ "$level" == "warn" ]]; then
      [[ "$worst" != "crit" ]] && worst="warn"
      alerts+=("${domain}: ${detail}")
    fi
  done

  if [[ "$worst" == "ok" ]]; then
    echo -e "  ${GREEN}All systems nominal.${NC}"
    echo ""
    return 0
  fi

  local summary
  summary=$(printf '%s; ' "${alerts[@]}")
  summary="${summary%; }"  # strip trailing semicolon+space

  if [[ "$dry" == "1" ]]; then
    echo -e "  ${YELLOW}[dry-run] would notify:${NC} $summary"
    echo ""
    return 0
  fi

  notify_user "MacPulse" "$summary"
  echo -e "  ${YELLOW}Notification sent.${NC}"
  echo ""
}

# ── JSON output ───────────────────────────────────────────────────────

run_json() {
  local bat_info bat_soc bat_src bat_health bat_cycles bat_health_pct
  local ram_free ram_total
  local disk_line disk_used disk_avail disk_total
  local load ncpu

  bat_info=$(battery_info)
  bat_soc="${bat_info%%|*}"
  bat_src="${bat_info##*|}"
  bat_health=$(battery_health)
  bat_cycles="${bat_health%%|*}"
  bat_health_pct="${bat_health##*|}"

  ram_free=$(memory_free_percent || echo "null")
  ram_total=$(total_ram_gb)

  disk_line=$(df -H / 2>/dev/null | tail -1 || true)
  disk_used=$(echo "$disk_line" | awk '{gsub(/%/,"",$5); print $5}')
  disk_avail=$(echo "$disk_line" | awk '{print $4}')
  disk_total=$(echo "$disk_line" | awk '{print $2}')

  load=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}' || echo 0)
  ncpu=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)

  cat <<EOJSON
{
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "battery": {
    "soc_pct": ${bat_soc:-null},
    "source": "${bat_src}",
    "health_pct": ${bat_health_pct:-null},
    "cycle_count": ${bat_cycles:-null}
  },
  "ram": {
    "free_pct": ${ram_free},
    "total_gb": ${ram_total}
  },
  "disk": {
    "used_pct": ${disk_used:-null},
    "available": "${disk_avail:-?}",
    "total": "${disk_total:-?}"
  },
  "cpu": {
    "load_1m": ${load},
    "ncpu": ${ncpu}
  }
}
EOJSON
}

# ── argv ──────────────────────────────────────────────────────────────

DRY=0
WATCH=""
JSON=0

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY=1; shift ;;
    --json) JSON=1; shift ;;
    --watch)
      WATCH="${2:-}"
      if ! [[ "${WATCH:-}" =~ ^[0-9]+$ ]] || [ "$WATCH" -lt 30 ]; then
        echo -e "${RED}--watch requires seconds >= 30${NC}" >&2
        exit 1
      fi
      shift 2
      ;;
    *)
      echo -e "${RED}Unknown: $1${NC}" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$JSON" == "1" ]]; then
  run_json
  exit 0
fi

if [ -n "$WATCH" ]; then
  echo -e "${DIM}Watching every ${WATCH}s (Ctrl+C to stop).${NC}"
  while true; do
    run_dashboard "$DRY" || true
    sleep "$WATCH"
  done
fi

run_dashboard "$DRY"
