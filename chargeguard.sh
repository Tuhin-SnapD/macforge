#!/bin/bash
#
# "Nag you before your battery regrets it." — ChargeGuard
#
# Monitors battery SoC via ioreg + pmset and nudges you to unplug at a
# configurable ceiling (default 83%) or replug at a floor (default 38%).
# Reduces calendar aging with timely Notification Center alerts, overnight
# hints, and cooldown-based anti-spam. No sudo, no kernel hacks.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
LAUNCH_LABEL="com.local.utils.chargeguard"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/chargeguard"
STATE_FILE="$STATE_DIR/last_events"
LAUNCH_PLIST="$HOME/Library/LaunchAgents/${LAUNCH_LABEL}.plist"

# Stop advising above this SoC while on AC (plugged in).
CHARGEGUARD_MAX_SOC="${CHARGEGUARD_MAX_SOC:-83}"
# After unplugging / on battery, "good to plug in again" below this SoC.
CHARGEGUARD_RESUME_SOC="${CHARGEGUARD_RESUME_SOC:-38}"

# Seconds between repeat notifications of the same kind (anti-spam).
CHARGEGUARD_COOLDOWN_SEC="${CHARGEGUARD_COOLDOWN_SEC:-7200}"

# Local hour [0-23] overnight extra hint (wraps midnight if start > end). Set
# CHARGEGUARD_OVERNIGHT_HINTS=0 to disable.
CHARGEGUARD_OVERNIGHT_HINTS="${CHARGEGUARD_OVERNIGHT_HINTS:-1}"
CHARGEGUARD_NIGHT_START="${CHARGEGUARD_NIGHT_START:-23}"
CHARGEGUARD_NIGHT_END="${CHARGEGUARD_NIGHT_END:-7}"

usage() {
  cat <<'USAGE'
Smart Charging Guard — ioreg + pmset monitoring, Notification Center nudges

  Apple does not provide arbitrary charge ceilings through pmset. For a fixed
  80% (or similar) cap, use System Settings → Battery → Charging on supported
  Macs, or a tool such as bclm (github.com/zackelia/bclm). This script still
  USES pmset and ioreg for readings and tells you when to unplug / replug by
  SoC relative to your own targets.

Usage:
  chargeguard.sh [--check]       Evaluate thresholds once (default)
  chargeguard.sh --stats         Print pmset + ioreg snapshot
  chargeguard.sh --dry-run       Print actions without notifying
  chargeguard.sh --watch SEC     Loop every SEC seconds (min 60)
  chargeguard.sh --install-agent   LaunchAgent: run --check every 5 min
  chargeguard.sh --uninstall-agent
  chargeguard.sh --help

Environment:
  CHARGEGUARD_MAX_SOC       default 83   (on AC: notify if SoC >= this)
  CHARGEGUARD_RESUME_SOC   default 38   (on battery: notify if SoC <= this)
  CHARGEGUARD_COOLDOWN_SEC default 7200 (min seconds between same alert)
  CHARGEGUARD_OVERNIGHT_HINTS default 1   (0 = skip overnight extra line)
  CHARGEGUARD_NIGHT_START/END  local hour window for overnight hint
  CHARGEGUARD_QUIET=1      log to tty instead of Notification Center

Hardware charge limits are not settable via pmset. For scheduled sleep/wake
you can still use pmset yourself, e.g.:
  sudo pmset repeat wake MTWRFSU 07:00:00 sleep MTWRFSU 01:00:00
USAGE
}

notify_user() {
  local title msg
  title="${1:-ChargeGuard}"
  msg="${2:-}"
  if [[ "${CHARGEGUARD_QUIET:-0}" == "1" ]]; then
    echo -e "${YELLOW}${title}:${NC} $msg"
    return
  fi
  osascript -e "display notification \"$(echo "$msg" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\" with title \"$(echo "$title" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\"" 2>/dev/null \
    || echo -e "${YELLOW}${title}:${NC} $msg"
}

# SoC 0–100 from pmset InternalBattery line, or empty.
soc_from_pmset() {
  local line pct
  line=$(pmset -g batt 2>/dev/null | grep -F 'InternalBattery' | tail -1 || true)
  if [ -z "$line" ]; then
    return 1
  fi
  pct=$(echo "$line" | sed -n 's/^[^%]*[[:space:]]\([0-9][0-9]*\)%;.*/\1/p')
  if [[ "${pct:-}" =~ ^[0-9]+$ ]]; then
    echo "$pct"
    return 0
  fi
  return 1
}

# Yes / No
external_connected_ioreg() {
  local v
  v=$(ioreg -c AppleSmartBattery -w0 2>/dev/null | grep '"ExternalConnected"' | head -1 | grep -o 'Yes\|No' || true)
  echo "${v:-No}"
}

is_ac_power() {
  local first
  first=$(pmset -g batt 2>/dev/null | head -1 || true)
  if echo "$first" | grep -qiF "AC Power"; then
    return 0
  fi
  return 1
}

in_overnight_window() {
  local h start end
  if [[ "${CHARGEGUARD_OVERNIGHT_HINTS:-1}" != "1" ]]; then
    return 1
  fi
  h=$(date +%H)
  h=$((10#$h))
  start="${CHARGEGUARD_NIGHT_START:-23}"
  end="${CHARGEGUARD_NIGHT_END:-7}"
  if (( start > end )); then
    # e.g. 23–07 crosses midnight
    if (( h >= start || h <= end )); then
      return 0
    fi
  else
    if (( h >= start && h <= end )); then
      return 0
    fi
  fi
  return 1
}

now_epoch() {
  date +%s
}

can_notify() {
  local key cooldown last now
  key="$1"
  cooldown="${CHARGEGUARD_COOLDOWN_SEC:-7200}"
  mkdir -p "$STATE_DIR"
  touch "$STATE_FILE" 2>/dev/null || true
  last=$(grep "^${key}=" "$STATE_FILE" 2>/dev/null | tail -1 | cut -d= -f2-)
  now=$(now_epoch)
  if [[ "${last:-}" =~ ^[0-9]+$ ]] && (( now - last < cooldown )); then
    return 1
  fi
  grep -v "^${key}=" "$STATE_FILE" 2>/dev/null >"${STATE_FILE}.tmp" || true
  mv "${STATE_FILE}.tmp" "$STATE_FILE" 2>/dev/null || true
  echo "${key}=${now}" >>"$STATE_FILE"
  return 0
}

print_stats() {
  echo -e "${BOLD}pmset -g batt${NC}"
  pmset -g batt 2>/dev/null || true
  echo ""
  echo -e "${BOLD}pmset -g ps${NC}"
  pmset -g ps 2>/dev/null || true
  echo ""
  echo -e "${BOLD}pmset -g adapter${NC}"
  pmset -g adapter 2>/dev/null || true
  echo ""
  echo -e "${BOLD}ioreg AppleSmartBattery (selected)${NC}"
  ioreg -c AppleSmartBattery -w0 2>/dev/null | grep -E '"CycleCount"|"ExternalConnected"|"IsCharging"|"Temperature"|"AppleRawMaxCapacity"|"DesignCapacity"|"StateOfCharge"' | head -12 || true
  echo ""
  local soc ext
  soc=$(soc_from_pmset || echo "?")
  ext=$(external_connected_ioreg)
  echo -e "${BOLD}Parsed:${NC} SoC≈${soc}%  ExternalConnected(ioreg)=${ext}  AC(pmset)=$(is_ac_power && echo Yes || echo No)"
}

run_check() {
  local dry soc ext on_ac msg night
  dry="${1:-0}"
  soc=$(soc_from_pmset || true)
  ext=$(external_connected_ioreg)
  on_ac=false
  if is_ac_power || [[ "$ext" == "Yes" ]]; then
    on_ac=true
  fi

  if [[ -z "${soc:-}" ]]; then
    echo -e "${RED}Could not read battery SoC (pmset).${NC}" >&2
    return 1
  fi

  echo -e "${BOLD}ChargeGuard${NC}  SoC=${soc}%  AC=${on_ac}  max=${CHARGEGUARD_MAX_SOC}%  resume≤${CHARGEGUARD_RESUME_SOC}%"

  night=""
  if in_overnight_window; then
    night=" Overnight: prefer not to sit at high SoC on the charger — unplug or use Battery → Charging limit in Settings."
  fi

  if [[ "$on_ac" == true ]] && (( soc >= ${CHARGEGUARD_MAX_SOC:-83} )); then
    msg="Battery at ${soc}% on AC — unplug until around ${CHARGEGUARD_RESUME_SOC}% to reduce calendar aging. Enable a charge limit in System Settings if your Mac supports it.${night}"
    if [[ "$dry" == "1" ]]; then
      echo -e "${YELLOW}[dry-run] high-SoC advisory:${NC} $msg"
      return 0
    fi
    if can_notify high_soc; then
      notify_user "ChargeGuard" "$msg"
      echo -e "${YELLOW}Notified: high SoC on AC.${NC}"
    else
      echo -e "${DIM}High-SoC advisory suppressed (cooldown).${NC}"
    fi
    return 0
  fi

  if [[ "$on_ac" == false ]] && (( soc <= ${CHARGEGUARD_RESUME_SOC:-38} )); then
    msg="Battery at ${soc}% — good window to recharge if you need full capacity later.${night}"
    if [[ "$dry" == "1" ]]; then
      echo -e "${YELLOW}[dry-run] low-SoC replug hint:${NC} $msg"
      return 0
    fi
    if can_notify low_soc; then
      notify_user "ChargeGuard" "$msg"
      echo -e "${YELLOW}Notified: low SoC (recharge window).${NC}"
    else
      echo -e "${DIM}Low-SoC hint suppressed (cooldown).${NC}"
    fi
    return 0
  fi

  echo -e "${GREEN}Within band — no advisory.${NC}"
  return 0
}

install_agent() {
  mkdir -p "$HOME/Library/LaunchAgents"
  if [ -f "$LAUNCH_PLIST" ]; then
    launchctl bootout "gui/$(id -u)" "$LAUNCH_PLIST" 2>/dev/null || true
  fi
  cat >"$LAUNCH_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LAUNCH_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${SCRIPT_PATH}</string>
    <string>--check</string>
  </array>
  <key>StartInterval</key>
  <integer>300</integer>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
EOF
  if ! launchctl bootstrap "gui/$(id -u)" "$LAUNCH_PLIST" 2>/dev/null; then
    launchctl load -w "$LAUNCH_PLIST" 2>/dev/null || {
      echo -e "${RED}Failed to load LaunchAgent.${NC}" >&2
      exit 1
    }
  fi
  echo -e "${GREEN}Installed${NC} $LAUNCH_PLIST (every 5 min + at login)."
}

uninstall_agent() {
  if [ -f "$LAUNCH_PLIST" ]; then
    launchctl bootout "gui/$(id -u)" "$LAUNCH_PLIST" 2>/dev/null || launchctl unload "$LAUNCH_PLIST" 2>/dev/null || true
    rm -f "$LAUNCH_PLIST"
    echo -e "${GREEN}Removed LaunchAgent.${NC}"
  else
    echo -e "${DIM}No plist at $LAUNCH_PLIST${NC}"
  fi
}

# --- argv ---
MODE="check"
DRY=0
WATCH=""

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --check) MODE="check"; shift ;;
    --stats) MODE="stats"; shift ;;
    --dry-run) DRY=1; shift ;;
    --watch)
      WATCH="${2:-}"
      if ! [[ "${WATCH:-}" =~ ^[0-9]+$ ]] || [ "$WATCH" -lt 60 ]; then
        echo -e "${RED}--watch requires seconds ≥ 60${NC}" >&2
        exit 1
      fi
      shift 2
      ;;
    --install-agent) MODE="install"; shift ;;
    --uninstall-agent) MODE="uninstall"; shift ;;
    *)
      echo -e "${RED}Unknown: $1${NC}" >&2
      usage >&2
      exit 1
      ;;
  esac
done

echo ""

case "$MODE" in
  stats) print_stats ;;
  install) install_agent ;;
  uninstall) uninstall_agent ;;
  check)
    if [ -n "$WATCH" ]; then
      echo -e "${DIM}Watching every ${WATCH}s (Ctrl+C).${NC}"
      while true; do
        run_check "$DRY" || true
        echo ""
        sleep "$WATCH"
      done
    else
      run_check "$DRY"
    fi
    ;;
esac
