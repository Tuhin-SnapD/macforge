#!/bin/bash
#
# "Don't let your Mac cook itself." — Thermal Sentry
#
# Monitors CPU die temperature via powermetrics (sudo) or falls back to a
# load-average proxy (no sudo). Notifies at warn/critical thresholds and
# can optionally launch Macs Fan Control or SIGSTOP a single runaway
# process you've explicitly whitelisted. Conservative and opt-in.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# Celsius: trip warn / critical when powermetrics thermal is available.
THERMAL_WARN_C="${THERMAL_WARN_C:-75}"
THERMAL_CRIT_C="${THERMAL_CRIT_C:-88}"

# When powermetrics is unavailable: 1-minute load vs CPU count.
THERMAL_LOAD_WARN_RATIO="${THERMAL_LOAD_WARN_RATIO:-0.85}"
THERMAL_LOAD_CRIT_RATIO="${THERMAL_LOAD_CRIT_RATIO:-1.15}"

# Optional: open Macs Fan Control when critical (1=yes).
THERMAL_OPEN_MFC="${THERMAL_OPEN_MFC:-0}"

# Triple opt-in SIGSTOP: THERMAL_ALLOW_STOP=1 and pattern set and --apply-stop
THERMAL_ALLOW_STOP="${THERMAL_ALLOW_STOP:-0}"
THERMAL_STOP_PATTERN="${THERMAL_STOP_PATTERN:-}"

# Skip acting on battery (same idea as ramguardian / powertune).
THERMAL_SKIP_ON_BATTERY="${THERMAL_SKIP_ON_BATTERY:-0}"

usage() {
  cat <<'USAGE'
Thermal Sentry — thermal / load watchdog for macOS

  powermetrics (CPU die temperature) normally requires root. Run either:
    sudo ./thermalsentry.sh              # one sample + actions
    ./thermalsentry.sh --no-sudo         # load-average proxy only (no temp)

Usage:
  thermalsentry.sh [--no-sudo] [--dry-run] [--once]
  thermalsentry.sh --stats              # print temp or load + top CPU (no actions)
  thermalsentry.sh --help

Flags:
  --no-sudo       Never invoke sudo; use loadavg proxy only
  --dry-run       Print what would happen (no stop, no open -a, notify → echo)
  --once          Same as default single pass (explicit)
  --apply-stop    If THERMAL_ALLOW_STOP=1 and THERMAL_STOP_PATTERN set, SIGSTOP
                  one matching high-CPU process you own (dangerous — read header)

Environment:
  THERMAL_WARN_C / THERMAL_CRIT_C       °C thresholds (powermetrics path)
  THERMAL_LOAD_WARN_RATIO / _CRIT_     multipliers vs (hw.ncpu) for load proxy
  THERMAL_OPEN_MFC=1                    open "Macs Fan Control" on critical
  THERMAL_SKIP_ON_BATTERY=1             skip open/stop on battery (notify still)
  THERMAL_ALLOW_STOP=1                allow SIGSTOP path (needs --apply-stop)
  THERMAL_STOP_PATTERN=Gradle         substring match on ps args (one process)
  THERMAL_STOP_MIN_CPU=55             minimum pcpu% to consider for SIGSTOP

Macs Fan Control:
  No stable public CLI for fan curves. This script can open the app (THERMAL_OPEN_MFC=1)
  so you can raise fans manually. Fan control still requires that app / drivers.

sudoers (optional, advanced): allow powermetrics without a password
  youruser ALL=(root) NOPASSWD: /usr/bin/powermetrics
USAGE
}

power_on_battery() {
  local first
  first=$(pmset -g batt 2>/dev/null | head -1 || true)
  echo "$first" | grep -qiF "Battery Power"
}

notify_user() {
  local title msg
  title="${1:-Thermal Sentry}"
  msg="${2:-Thermal attention}"
  if [[ "${THERMAL_QUIET:-0}" == "1" ]]; then
    echo -e "${YELLOW}${title}:${NC} $msg"
    return
  fi
  osascript -e "display notification \"$(echo "$msg" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\" with title \"$(echo "$title" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\"" 2>/dev/null \
    || echo -e "${YELLOW}${title}:${NC} $msg"
}

ncpu() {
  sysctl -n hw.ncpu 2>/dev/null || echo 4
}

loadavg1() {
  sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}'
}

# Echo: ok | warn | crit
thermal_state_from_load() {
  local load n warnl critl
  load=$(loadavg1 || echo 0)
  n=$(ncpu)
  warnl=$(awk -v L="$load" -v n="$n" -v r="${THERMAL_LOAD_WARN_RATIO}" 'BEGIN { printf "%.2f", n * r }')
  critl=$(awk -v L="$load" -v n="$n" -v r="${THERMAL_LOAD_CRIT_RATIO}" 'BEGIN { printf "%.2f", n * r }')
  awk -v L="$load" -v w="$warnl" -v c="$critl" 'BEGIN {
    if (L+0 <= 0) { print "ok"; exit }
    if (L >= c) { print "crit" }
    else if (L >= w) { print "warn" }
    else print "ok"
  }'
}

# If sudo works: print max CPU / SOC die temp (integer °C) or empty.
cpu_die_temp_c() {
  local out best t
  if ! command -v powermetrics >/dev/null 2>&1; then
    return 1
  fi
  if [[ "$(id -u)" -eq 0 ]]; then
    out=$(powermetrics -s thermal -n 1 -i 900 --format text 2>/dev/null) || return 1
  else
    out=$(sudo powermetrics -s thermal -n 1 -i 900 --format text 2>/dev/null) || return 1
  fi
  best=$(echo "$out" | grep -iE 'die temperature|CPU die|PECI CPU|SOC die|GPU die' \
    | grep -oE '[0-9]{2,3}\.[0-9]+' | awk -F. '{print $1+0}' | sort -nr | head -1)
  if [[ "${best:-0}" =~ ^[0-9]+$ ]] && (( best > 0 )); then
    echo "$best"
    return 0
  fi
  t=$(echo "$out" | grep -oiE '[0-9]{2,3}\.[0-9]+ C' | head -1 | awk -F. '{print $1}')
  if [[ "${t:-}" =~ ^[0-9]+$ ]]; then
    echo "$t"
    return 0
  fi
  return 1
}

thermal_state_from_temp() {
  local t w c
  t="${1:-0}"
  w="${THERMAL_WARN_C}"
  c="${THERMAL_CRIT_C}"
  if (( t >= c )); then
    echo crit
  elif (( t >= w )); then
    echo warn
  else
    echo ok
  fi
}

print_top_cpu() {
  echo -e "${BOLD}Top CPU (user processes)${NC}"
  ps -Ao %cpu=,pid=,user=,comm= 2>/dev/null | sort -nr | awk -v me="$(whoami)" '$3==me && $1>5.0 {print}' | head -8 | sed 's/^/  /'
  echo ""
}

maybe_open_macs_fan_control() {
  if [[ "${THERMAL_OPEN_MFC:-0}" != "1" ]]; then
    return 0
  fi
  if [ -d "/Applications/Macs Fan Control.app" ]; then
    echo -e "${CYAN}Opening Macs Fan Control…${NC}"
    open -a "Macs Fan Control" 2>/dev/null || true
  else
    echo -e "${DIM}Macs Fan Control.app not found in /Applications — install from crystalidea.com/fan-control${NC}"
  fi
}

# SIGSTOP one owned process: args substring match + pcpu >= min (BSD ps).
apply_stop_one() {
  local min pattern me pid cpu
  min="${THERMAL_STOP_MIN_CPU:-55}"
  pattern="${THERMAL_STOP_PATTERN:-}"
  me=$(whoami)
  if [[ "${THERMAL_ALLOW_STOP:-0}" != "1" ]] || [ -z "$pattern" ]; then
    echo -e "${DIM}SIGSTOP skipped (set THERMAL_ALLOW_STOP=1 and THERMAL_STOP_PATTERN).${NC}"
    return 0
  fi
  read -r pid cpu <<<"$(
    ps -Ao user=,pcpu=,pid=,args= -r 2>/dev/null | awk -v me="$me" -v min="$min" -v pat="$pattern" '
      $1 == me && $2+0 >= min {
        rest = $0
        sub(/^[^ ]+[[:space:]]+[^ ]+[[:space:]]+[^ ]+[[:space:]]+/, "", rest)
        if (index(rest, pat) > 0) { print $3, $2; exit }
      }
    '
  )"
  if [[ ! "${pid:-}" =~ ^[0-9]+$ ]]; then
    echo -e "${DIM}No owned process matched pattern=${pattern} above ${min}% CPU.${NC}"
    return 0
  fi
  echo -e "${YELLOW}SIGSTOP pid=$pid (~${cpu}% CPU) pattern=${pattern}${NC}"
  kill -STOP "$pid" 2>/dev/null || true
  notify_user "Thermal Sentry" "SIGSTOP pid $pid ($pattern). Resume: kill -CONT $pid"
}

evaluate() {
  local mode state temp load n proxy dry skip_bat apply_stop
  mode="${1:-sudo}"   # sudo | nosudo
  dry="${2:-0}"
  apply_stop="${3:-0}"
  skip_bat=false
  if power_on_battery && [[ "${THERMAL_SKIP_ON_BATTERY:-0}" == "1" ]]; then
    skip_bat=true
  fi

  temp=""
  if [[ "$mode" != "nosudo" ]]; then
    temp=$(cpu_die_temp_c 2>/dev/null || true)
  fi

  if [[ -n "${temp:-}" ]]; then
    state=$(thermal_state_from_temp "$temp")
    echo -e "${BOLD}Thermal (powermetrics)${NC}  CPU die ≈ ${temp}°C  → state=${state}"
  else
    load=$(loadavg1 || echo 0)
    n=$(ncpu)
    state=$(thermal_state_from_load)
    proxy=$(awk -v L="$load" -v n="$n" -v w="${THERMAL_LOAD_WARN_RATIO}" -v c="${THERMAL_LOAD_CRIT_RATIO}" \
      'BEGIN { printf "load1=%.2f  ncpu=%d  warn≥%.2f  crit≥%.2f", L, n, n*w, n*c }')
    echo -e "${BOLD}Thermal (load proxy)${NC}  ${proxy}  → state=${state}"
    if [[ "$mode" != "nosudo" ]]; then
      echo -e "${DIM}Tip: run with sudo for real die temperature: sudo $0${NC}"
    fi
  fi

  if [[ "$state" == "ok" ]]; then
    echo -e "${GREEN}Within comfortable range.${NC}"
    return 0
  fi

  local msg
  if [[ "$state" == "warn" ]]; then
    msg="Elevated heat or load. Close heavy tabs, Docker, or builds."
  else
    msg="Critical heat or load. Pause compilers, games, or exports; check Activity Monitor."
  fi

  if [[ -n "${temp:-}" ]]; then
    msg="CPU die ~${temp}°C. ${msg}"
  fi

  if [[ "$dry" == "1" ]]; then
    echo -e "${YELLOW}[dry-run] would notify:${NC} $msg"
    if [[ "$state" == "crit" ]]; then
      [[ "${THERMAL_OPEN_MFC:-0}" == "1" ]] && echo -e "${DIM}[dry-run] would open Macs Fan Control${NC}"
      if [[ "$apply_stop" == "1" ]]; then
        echo -e "${DIM}[dry-run] would consider SIGSTOP if allowlist matches${NC}"
      fi
    fi
    return 0
  fi

  notify_user "Thermal Sentry" "$msg"

  if [[ "$state" != "crit" ]]; then
    return 0
  fi

  if [[ "$skip_bat" == true ]]; then
    notify_user "Thermal Sentry" "On battery — skipped fan app / SIGSTOP (THERMAL_SKIP_ON_BATTERY=1)."
    echo -e "${DIM}Skipped actions on battery.${NC}"
    return 0
  fi

  if [[ "${THERMAL_OPEN_MFC:-0}" == "1" ]]; then
    maybe_open_macs_fan_control
  fi

  if [[ "$apply_stop" == "1" ]]; then
    apply_stop_one
  fi

  return 0
}

print_stats() {
  local temp load
  temp=""
  if [[ "$(id -u)" -eq 0 ]] || sudo -n true 2>/dev/null; then
    temp=$(cpu_die_temp_c 2>/dev/null || true)
  fi
  if [[ -n "${temp:-}" ]]; then
    echo -e "${BOLD}CPU die (approx):${NC} ${temp}°C"
  else
    echo -e "${DIM}CPU die: run ${BOLD}sudo $0 --stats${NC} for powermetrics (needs admin).${NC}"
  fi
  load=$(loadavg1 || echo "?")
  echo -e "${BOLD}Load average (1m):${NC} $load  (${BOLD}ncpu:${NC} $(ncpu))"
  echo -e "${BOLD}pmset therm (snapshot):${NC}"
  pmset -g therm 2>/dev/null | head -8 || true
  echo ""
  print_top_cpu
}

# --- argv ---
MODE="sudo"
DRY=0
APPLY_STOP=0
STATS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --no-sudo) MODE="nosudo"; shift ;;
    --dry-run) DRY=1; shift ;;
    --once) shift ;;
    --stats) STATS=1; shift ;;
    --apply-stop) APPLY_STOP=1; shift ;;
    *)
      echo -e "${RED}Unknown option: $1${NC}" >&2
      usage >&2
      exit 1
      ;;
  esac
done

echo ""

if [[ "$STATS" == "1" ]]; then
  print_stats
  exit 0
fi

if [[ "$MODE" == "sudo" ]] && [[ "$(id -u)" -ne 0 ]] && ! sudo -n true 2>/dev/null; then
  echo -e "${YELLOW}Note:${NC} powermetrics needs admin — you may be prompted once. Use ${BOLD}--no-sudo${NC} for load-only mode (no password)."
  echo ""
fi

evaluate "$MODE" "$DRY" "$APPLY_STOP" || exit $?
