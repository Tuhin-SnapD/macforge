#!/bin/bash
#
# "Because Chrome will eat all your RAM if you let it." — RAM Guardian
#
# Watches memory pressure and nudges you when things get tight. At critical
# levels, runs purge and optionally SIGTERMs the single fattest Chrome
# renderer. Battery-aware — skips aggressive actions on battery by default.
# No sudo needed.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# Free % from memory_pressure / fallback; lower = tighter memory.
RAMGUARDIAN_FREE_PCT_WARN="${RAMGUARDIAN_FREE_PCT_WARN:-22}"
RAMGUARDIAN_FREE_PCT_CRITICAL="${RAMGUARDIAN_FREE_PCT_CRITICAL:-12}"

# 1 = skip purge and renderer kill on battery (still notify unless --quiet-on-battery).
RAMGUARDIAN_SKIP_ON_BATTERY="${RAMGUARDIAN_SKIP_ON_BATTERY:-1}"

# Opt-in: set RAMGUARDIAN_KILL_WORST_RENDERER=1 to SIGTERM the single largest
# "Google Chrome Helper (Renderer)" over RAMGUARDIAN_RENDERER_MIN_RSS_KB (RSS in KB).
RAMGUARDIAN_KILL_WORST_RENDERER="${RAMGUARDIAN_KILL_WORST_RENDERER:-0}"
RAMGUARDIAN_RENDERER_MIN_RSS_KB="${RAMGUARDIAN_RENDERER_MIN_RSS_KB:-$((400 * 1024))}"

usage() {
  cat <<'USAGE'
RAM Guardian — stabilise memory pressure without sudo.

Usage:
  ramguardian.sh              One check: warn / critical thresholds → notify + act
  ramguardian.sh --stats      Print free % and vm_stat summary, exit
  ramguardian.sh --dry-run    Show what would run (no purge, no kill, no notify)
  ramguardian.sh --watch N    Loop every N seconds (e.g. 60)
  ramguardian.sh --help

Environment (optional):
  RAMGUARDIAN_FREE_PCT_WARN       default 22   (notify when free memory falls below this %)
  RAMGUARDIAN_FREE_PCT_CRITICAL   default 12   (purge when free falls below this %, if allowed)
  RAMGUARDIAN_SKIP_ON_BATTERY     default 1    (skip purge/kill on battery)
  RAMGUARDIAN_KILL_WORST_RENDERER default 0    (1 = SIGTERM largest Chrome renderer)
  RAMGUARDIAN_RENDERER_MIN_RSS_KB default 409600 (400 MiB RSS floor for kill)
  RAMGUARDIAN_QUIET              default 0     (1 = print instead of Notification Center)

Battery tie-in: when RAMGUARDIAN_SKIP_ON_BATTERY=1 and you are on Battery Power,
purge and Chrome kills are skipped; notifications still fire. Override with
  RAMGUARDIAN_SKIP_ON_BATTERY=0  or  --force-on-battery
USAGE
}

power_on_battery() {
  local first
  first=$(pmset -g batt 2>/dev/null | head -1 || true)
  echo "$first" | grep -qiF "Battery Power"
}

# Echo integer 0–100 (approx free memory %), or empty on failure.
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
  memory_free_percent_vmstat
}

memory_free_percent_vmstat() {
  local page_size pages_free hw pages_pct
  hw=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
  page_size=$(vm_stat 2>/dev/null | head -1 | sed -n 's/.*page size of \([0-9]*\) bytes.*/\1/p')
  pages_free=$(vm_stat 2>/dev/null | awk '/^Pages free/ {gsub(/\./,"",$NF); print $NF; exit}')
  if [ -z "${page_size:-}" ] || [ -z "${pages_free:-}" ] || [ "${hw:-0}" -eq 0 ] 2>/dev/null; then
    return 1
  fi
  pages_pct=$(awk -v f="$pages_free" -v p="$page_size" -v h="$hw" 'BEGIN { printf "%.0f", (100 * f * p / h) }' 2>/dev/null || true)
  if [[ "${pages_pct:-}" =~ ^[0-9]+$ ]]; then
    echo "$pages_pct"
    return 0
  fi
  return 1
}

notify_user() {
  local title msg
  title="${1:-RAM Guardian}"
  msg="${2:-Memory pressure elevated}"
  if [[ "${RAMGUARDIAN_QUIET:-0}" == "1" ]]; then
    echo -e "${YELLOW}${title}:${NC} $msg"
    return
  fi
  osascript -e "display notification \"$(echo "$msg" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\" with title \"$(echo "$title" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\"" 2>/dev/null \
    || echo -e "${YELLOW}${title}:${NC} $msg"
}

run_purge() {
  echo -e "${CYAN}Flushing inactive memory (purge)…${NC}"
  purge 2>/dev/null || true
  echo -e "${GREEN}purge completed.${NC}"
}

# SIGTERM largest Chrome Helper (Renderer) above min RSS KB; one PID only.
kill_worst_chrome_renderer() {
  local line rss pid min
  min="${RAMGUARDIAN_RENDERER_MIN_RSS_KB}"
  line=$(ps -axo rss=,pid=,args= 2>/dev/null | sort -nr | awk -v min="$min" '
    $1 >= min && $0 ~ /Google Chrome Helper \(Renderer\)/ { print $1, $2; exit }
  ')
  if [ -z "$line" ]; then
    echo -e "${DIM}No large Chrome renderer over ${min} KB RSS — skip kill.${NC}"
    return 0
  fi
  read -r rss pid <<<"$line"
  if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
    return 0
  fi
  echo -e "${YELLOW}SIGTERM Chrome renderer pid=$pid (RSS ~$((rss / 1024)) MiB)${NC}"
  kill -TERM "$pid" 2>/dev/null || true
}

evaluate_and_act() {
  local free_pct warn crit on_bat skip_actions dry
  dry="${1:-0}"

  free_pct=$(memory_free_percent || true)
  if [ -z "${free_pct:-}" ]; then
    echo -e "${RED}Could not read memory free percentage.${NC}" >&2
    return 1
  fi

  warn="${RAMGUARDIAN_FREE_PCT_WARN}"
  crit="${RAMGUARDIAN_FREE_PCT_CRITICAL}"

  on_bat=false
  if power_on_battery; then
    on_bat=true
  fi

  skip_actions=false
  if [[ "$on_bat" == true ]] && [[ "${RAMGUARDIAN_SKIP_ON_BATTERY:-1}" == "1" ]]; then
    skip_actions=true
  fi

  echo -e "${BOLD}RAM Guardian${NC}  free ≈ ${free_pct}%  (warn <${warn}%  critical <${crit}%)  power=$(
    power_on_battery && echo battery || echo AC
  )"

  if (( free_pct >= warn )); then
    echo -e "${GREEN}OK — within comfortable free memory.${NC}"
    return 0
  fi

  if (( free_pct >= crit )); then
    echo -e "${YELLOW}Warn — memory pressure elevated.${NC}"
    if [[ "$dry" == "1" ]]; then
      echo -e "${DIM}[dry-run] would notify only.${NC}"
      return 0
    fi
    if [[ "${RAMGUARDIAN_QUIET_ON_BATTERY:-0}" == "1" ]] && [[ "$on_bat" == true ]]; then
      return 0
    fi
    notify_user "RAM Guardian" "Memory pressure elevated (free ~${free_pct}%). Close heavy apps or tabs."
    return 0
  fi

  echo -e "${RED}Critical — low free memory (~${free_pct}%).${NC}"
  if [[ "$dry" == "1" ]]; then
    echo -e "${DIM}[dry-run] would notify, purge$(
      [[ "${RAMGUARDIAN_KILL_WORST_RENDERER:-0}" == "1" ]] && echo ', maybe kill one Chrome renderer' || true
    ).${NC}"
    if [[ "$skip_actions" == true ]]; then
      echo -e "${DIM}[dry-run] on battery + skip-on-battery → would skip purge/kill.${NC}"
    fi
    return 0
  fi

  if [[ "${RAMGUARDIAN_QUIET_ON_BATTERY:-0}" == "1" ]] && [[ "$on_bat" == true ]]; then
    return 0
  fi

  if [[ "$skip_actions" == true ]]; then
    notify_user "RAM Guardian" "Low memory (free ~${free_pct}%). On battery — skipped purge/kill. Plug in or set RAMGUARDIAN_SKIP_ON_BATTERY=0."
    echo -e "${DIM}Skipped purge/kill (on battery, RAMGUARDIAN_SKIP_ON_BATTERY=1).${NC}"
    return 0
  fi

  notify_user "RAM Guardian" "Low memory (free ~${free_pct}%). Running maintenance…"

  run_purge

  if [[ "${RAMGUARDIAN_KILL_WORST_RENDERER:-0}" == "1" ]]; then
    kill_worst_chrome_renderer
  fi

  return 0
}

print_stats() {
  local pct
  pct=$(memory_free_percent || echo "?")
  echo -e "${BOLD}Free memory (approx):${NC} ${pct}%"
  echo ""
  vm_stat 2>/dev/null | head -20 || true
  echo ""
  memory_pressure 2>/dev/null | head -25 || true
}

# --- main ---
DRY=0
WATCH_INTERVAL=""
FORCE_ON_BATTERY=0
QUIET_ON_BATTERY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h)
      usage
      exit 0
      ;;
    --stats)
      print_stats
      exit 0
      ;;
    --dry-run)
      DRY=1
      shift
      ;;
    --watch)
      WATCH_INTERVAL="${2:-}"
      if ! [[ "${WATCH_INTERVAL:-}" =~ ^[0-9]+$ ]] || [ "${WATCH_INTERVAL:-0}" -lt 5 ]; then
        echo -e "${RED}--watch requires seconds ≥ 5${NC}" >&2
        exit 1
      fi
      shift 2
      ;;
    --force-on-battery)
      FORCE_ON_BATTERY=1
      RAMGUARDIAN_SKIP_ON_BATTERY=0
      export RAMGUARDIAN_SKIP_ON_BATTERY
      shift
      ;;
    --quiet-on-battery)
      QUIET_ON_BATTERY=1
      RAMGUARDIAN_QUIET_ON_BATTERY=1
      export RAMGUARDIAN_QUIET_ON_BATTERY
      shift
      ;;
    *)
      echo -e "${RED}Unknown option: $1${NC}" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$FORCE_ON_BATTERY" == "1" ]]; then
  RAMGUARDIAN_SKIP_ON_BATTERY=0
  export RAMGUARDIAN_SKIP_ON_BATTERY
fi

echo ""

if [ -n "$WATCH_INTERVAL" ]; then
  echo -e "${DIM}Watching every ${WATCH_INTERVAL}s (Ctrl+C to stop).${NC}"
  echo ""
  while true; do
    if [[ "$DRY" == "1" ]]; then
      evaluate_and_act 1 || true
    else
      evaluate_and_act 0 || true
    fi
    echo ""
    sleep "$WATCH_INTERVAL"
  done
fi

if [[ "$DRY" == "1" ]]; then
  evaluate_and_act 1
else
  evaluate_and_act 0
fi
