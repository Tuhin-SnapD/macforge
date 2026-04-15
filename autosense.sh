#!/bin/bash
#
# "Set it and forget it." — AutoSense
#
# Smart scheduler that wires your Mac utilities into launchd so they run
# themselves. Installs user LaunchAgents for weekly cleanup, periodic
# battery profile sync, and weekday dev-mode on/off — no cron, no sudo.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

UTIL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$UTIL_DIR/$(basename "${BASH_SOURCE[0]}")"

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/autosense"
LOG_DIR="$STATE_DIR/logs"
ENV_FILE="$STATE_DIR/env.sh"

# Sunday = 0 (same as launchd Weekday)
AUTOSENSE_CLEANUP_WEEKDAY="${AUTOSENSE_CLEANUP_WEEKDAY:-0}"
AUTOSENSE_CLEANUP_HOUR="${AUTOSENSE_CLEANUP_HOUR:-4}"
AUTOSENSE_CLEANUP_MINUTE="${AUTOSENSE_CLEANUP_MINUTE:-0}"

# How often to run powertune --sync (seconds)
AUTOSENSE_BATTERY_INTERVAL="${AUTOSENSE_BATTERY_INTERVAL:-300}"

# Weekdays for dev mode: 1=Mon … 5=Fri (comma-separated)
AUTOSENSE_WORK_DAYS="${AUTOSENSE_WORK_DAYS:-1,2,3,4,5}"
AUTOSENSE_WORK_START_HOUR="${AUTOSENSE_WORK_START_HOUR:-9}"
AUTOSENSE_WORK_START_MINUTE="${AUTOSENSE_WORK_START_MINUTE:-0}"
AUTOSENSE_WORK_END_HOUR="${AUTOSENSE_WORK_END_HOUR:-18}"
AUTOSENSE_WORK_END_MINUTE="${AUTOSENSE_WORK_END_MINUTE:-0}"

LABEL_CLEANUP="com.local.utils.autosense.cleanup-weekly"
LABEL_BATTERY="com.local.utils.autosense.battery-sync"
LABEL_DEV_ON="com.local.utils.autosense.devmode-on"
LABEL_DEV_OFF="com.local.utils.autosense.devmode-off"

AGENTS_DIR="$HOME/Library/LaunchAgents"
BATTERY_CONFLICT_PLIST="$AGENTS_DIR/com.local.utils.powertune-sync.plist"

DEVMODE_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/devmode/state"

usage() {
  cat <<'EOF'
Smart scheduler — launchd LaunchAgents for cleanup, battery sync, dev hours

  install [--dry-run] [--replace-battery-agent]
      Writes plists under ~/Library/LaunchAgents and bootstraps (gui session).
      Optional ~/.local/state/autosense/env.sh is sourced before devmode on/off
      (export DEVMODE_COMPOSE_DIR, PATH for docker, etc.).

  uninstall
      bootout + remove autosense plists only.

  status
      Lists autosense agents and recent log paths.

  run cleanup | battery-sync | devmode-on | devmode-off
      Invoked by launchd (you can run manually to test).

Environment (for install-time overrides):
  AUTOSENSE_CLEANUP_WEEKDAY  0–7 (0 and 7 = Sunday)
  AUTOSENSE_CLEANUP_HOUR / AUTOSENSE_CLEANUP_MINUTE
  AUTOSENSE_BATTERY_INTERVAL   seconds between --sync (default 300)
  AUTOSENSE_WORK_DAYS            e.g. 1,2,3,4,5
  AUTOSENSE_WORK_START_HOUR / _MINUTE / _END_HOUR / _END_MINUTE

Note: Do not run both this battery agent and powertune.sh
  --install-sync-agent (duplicate --sync). Use --replace-battery-agent to remove
  the powertune sync plist when installing.
EOF
}

gui_domain() {
  echo "gui/$(id -u)"
}

ensure_dirs() {
  mkdir -p "$STATE_DIR" "$LOG_DIR" "$AGENTS_DIR"
}

write_env_example() {
  if [ -f "$ENV_FILE" ]; then
    return 0
  fi
  cat >"${ENV_FILE}.example" <<'EOF'
# Copy to env.sh and adjust. Sourced by launchd before devmode on/off.
# export DEVMODE_COMPOSE_DIR="$HOME/Dev/yourproject"
# export DEVMODE_IDE_APP="Cursor"
# export PATH="/usr/local/bin:/opt/homebrew/bin:$PATH"
EOF
}

source_env_optional() {
  if [ -f "$ENV_FILE" ]; then
    # shellcheck source=/dev/null
    set -a
    . "$ENV_FILE"
    set +a
  fi
}

cmd_run() {
  local job
  mkdir -p "$LOG_DIR" 2>/dev/null || true
  job="${1:-}"
  case "$job" in
    cleanup)
      source_env_optional
      exec /bin/bash "$UTIL_DIR/tidymac.sh"
      ;;
    battery-sync)
      source_env_optional
      exec /bin/bash "$UTIL_DIR/powertune.sh" --sync
      ;;
    devmode-on)
      source_env_optional
      if [ -f "$DEVMODE_STATE" ]; then
        echo "$(date '+%Y-%m-%dT%H:%M:%S') devmode-on: already active, skip" >>"$LOG_DIR/devmode-on.log"
        exit 0
      fi
      exec /bin/bash "$UTIL_DIR/devmode.sh" on
      ;;
    devmode-off)
      source_env_optional
      exec /bin/bash "$UTIL_DIR/devmode.sh" off
      ;;
    *)
      echo "autosense: unknown run job: $job" >&2
      exit 1
      ;;
  esac
}

xml_escape() {
  # Minimal escaping for plist string values
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  printf '%s' "$s"
}

write_plist_cleanup() {
  local out="$1"
  local wd="$AUTOSENSE_CLEANUP_WEEKDAY"
  local h="$AUTOSENSE_CLEANUP_HOUR"
  local m="$AUTOSENSE_CLEANUP_MINUTE"
  cat >"$out" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$LABEL_CLEANUP")</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml_escape "$SELF")</string>
    <string>run</string>
    <string>cleanup</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Weekday</key><integer>${wd}</integer>
    <key>Hour</key><integer>${h}</integer>
    <key>Minute</key><integer>${m}</integer>
  </dict>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_DIR/cleanup.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_DIR/cleanup.err.log")</string>
</dict>
</plist>
EOF
}

write_plist_battery() {
  local out="$1"
  local sec="$AUTOSENSE_BATTERY_INTERVAL"
  cat >"$out" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$LABEL_BATTERY")</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml_escape "$SELF")</string>
    <string>run</string>
    <string>battery-sync</string>
  </array>
  <key>StartInterval</key>
  <integer>${sec}</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_DIR/battery-sync.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_DIR/battery-sync.err.log")</string>
</dict>
</plist>
EOF
}

# Build StartCalendarInterval array XML for weekdays 1–5 etc.
build_calendar_array_xml() {
  local hour="$1"
  local minute="$2"
  local days_csv="$3"
  local day
  local buf=""
  buf='  <key>StartCalendarInterval</key>
  <array>'
  while IFS= read -r day; do
    [ -z "$day" ] && continue
    buf="${buf}
    <dict>
      <key>Weekday</key><integer>${day}</integer>
      <key>Hour</key><integer>${hour}</integer>
      <key>Minute</key><integer>${minute}</integer>
    </dict>"
  done <<<"$(echo "$days_csv" | tr ',' '\n' | sed '/^$/d')"
  buf="${buf}
  </array>"
  printf '%s\n' "$buf"
}

write_plist_devmode() {
  local out="$1"
  local label="$2"
  local run_arg="$3"
  local hour="$4"
  local minute="$5"
  local days_csv="$6"
  local logbase cal_xml
  logbase="$LOG_DIR/${run_arg}"
  cal_xml=$(build_calendar_array_xml "$hour" "$minute" "$days_csv")
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0">'
    echo '<dict>'
    echo '  <key>Label</key>'
    echo "  <string>$(xml_escape "$label")</string>"
    echo '  <key>ProgramArguments</key>'
    echo '  <array>'
    echo '    <string>/bin/bash</string>'
    echo "    <string>$(xml_escape "$SELF")</string>"
    echo '    <string>run</string>'
    echo "    <string>$(xml_escape "$run_arg")</string>"
    echo '  </array>'
    echo "$cal_xml"
    echo '  <key>StandardOutPath</key>'
    echo "  <string>$(xml_escape "${logbase}.log")</string>"
    echo '  <key>StandardErrorPath</key>'
    echo "  <string>$(xml_escape "${logbase}.err.log")</string>"
    echo '</dict>'
    echo '</plist>'
  } >"$out"
}

validate_time() {
  local name="$1" v="$2" max="$3"
  if ! [[ "$v" =~ ^[0-9]+$ ]]; then
    echo -e "${RED}${name} must be an integer${NC}" >&2
    return 1
  fi
  if (( v < 0 || v > max )); then
    echo -e "${RED}${name} out of range (0–${max})${NC}" >&2
    return 1
  fi
  return 0
}

normalize_workdays() {
  # Output one weekday per line, integers 0–7
  local csv="$1"
  local d
  echo "$csv" | tr ',' '\n' | while IFS= read -r d; do
    d=$(echo "$d" | tr -d ' ')
    [ -z "$d" ] && continue
    echo "$d"
  done | sort -u
}

install_one() {
  local plist="$1"
  local domain
  domain=$(gui_domain)
  launchctl bootout "$domain" "$plist" 2>/dev/null || true
  if ! launchctl bootstrap "$domain" "$plist" 2>/dev/null; then
    launchctl load -w "$plist" 2>/dev/null || {
      echo -e "${RED}Failed to load $plist${NC}" >&2
      return 1
    }
  fi
  return 0
}

cmd_install() {
  local dry=0 replace_bat=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) dry=1; shift ;;
      --replace-battery-agent) replace_bat=1; shift ;;
      *) echo -e "${RED}Unknown option: $1${NC}" >&2; exit 1 ;;
    esac
  done

  if [ -f "$BATTERY_CONFLICT_PLIST" ] && [[ "$replace_bat" != "1" ]]; then
    echo -e "${YELLOW}Found powertune sync agent:${NC}"
    echo "  $BATTERY_CONFLICT_PLIST"
    echo -e "${YELLOW}Re-install with --replace-battery-agent to remove it and avoid duplicate --sync.${NC}"
  fi

  if [[ "$replace_bat" == "1" ]] && [[ "$dry" != "1" ]] && [ -f "$BATTERY_CONFLICT_PLIST" ]; then
    echo -e "${CYAN}Removing powertune sync agent…${NC}"
    launchctl bootout "$(gui_domain)" "$BATTERY_CONFLICT_PLIST" 2>/dev/null || true
    rm -f "$BATTERY_CONFLICT_PLIST"
  fi
  if [[ "$replace_bat" == "1" ]] && [[ "$dry" == "1" ]] && [ -f "$BATTERY_CONFLICT_PLIST" ]; then
    echo -e "${DIM}[dry-run] would remove $BATTERY_CONFLICT_PLIST${NC}"
  fi

  validate_time "AUTOSENSE_CLEANUP_WEEKDAY" "$AUTOSENSE_CLEANUP_WEEKDAY" 7 || exit 1
  validate_time "AUTOSENSE_CLEANUP_HOUR" "$AUTOSENSE_CLEANUP_HOUR" 23 || exit 1
  validate_time "AUTOSENSE_CLEANUP_MINUTE" "$AUTOSENSE_CLEANUP_MINUTE" 59 || exit 1
  validate_time "AUTOSENSE_WORK_START_HOUR" "$AUTOSENSE_WORK_START_HOUR" 23 || exit 1
  validate_time "AUTOSENSE_WORK_START_MINUTE" "$AUTOSENSE_WORK_START_MINUTE" 59 || exit 1
  validate_time "AUTOSENSE_WORK_END_HOUR" "$AUTOSENSE_WORK_END_HOUR" 23 || exit 1
  validate_time "AUTOSENSE_WORK_END_MINUTE" "$AUTOSENSE_WORK_END_MINUTE" 59 || exit 1
  if ! [[ "${AUTOSENSE_BATTERY_INTERVAL:-}" =~ ^[0-9]+$ ]] || (( AUTOSENSE_BATTERY_INTERVAL < 60 )); then
    echo -e "${RED}AUTOSENSE_BATTERY_INTERVAL must be integer >= 60${NC}" >&2
    exit 1
  fi

  local days_norm
  days_norm=$(normalize_workdays "$AUTOSENSE_WORK_DAYS" | tr '\n' ',' | sed 's/,$//')
  if [ -z "$days_norm" ]; then
    echo -e "${RED}AUTOSENSE_WORK_DAYS produced no weekdays${NC}" >&2
    exit 1
  fi

  local wd
  for wd in $(echo "$days_norm" | tr ',' ' '); do
    validate_time "work weekday $wd" "$wd" 7 || exit 1
  done

  local p_clean p_bat p_on p_off
  p_clean="$AGENTS_DIR/${LABEL_CLEANUP}.plist"
  p_bat="$AGENTS_DIR/${LABEL_BATTERY}.plist"
  p_on="$AGENTS_DIR/${LABEL_DEV_ON}.plist"
  p_off="$AGENTS_DIR/${LABEL_DEV_OFF}.plist"

  echo -e "${BOLD}Writing LaunchAgents${NC} (utils dir: $UTIL_DIR)"
  if [[ "$dry" == "1" ]]; then
    echo -e "${DIM}Cleanup: weekday=$AUTOSENSE_CLEANUP_WEEKDAY ${AUTOSENSE_CLEANUP_HOUR}:$(printf '%02d' "$AUTOSENSE_CLEANUP_MINUTE")${NC}"
    echo -e "${DIM}Battery: every ${AUTOSENSE_BATTERY_INTERVAL}s${NC}"
    echo -e "${DIM}Devmode: days=$days_norm start ${AUTOSENSE_WORK_START_HOUR}:$(printf '%02d' "$AUTOSENSE_WORK_START_MINUTE") end ${AUTOSENSE_WORK_END_HOUR}:$(printf '%02d' "$AUTOSENSE_WORK_END_MINUTE")${NC}"
    echo -e "${DIM}Plists: ${LABEL_CLEANUP}.plist, ${LABEL_BATTERY}.plist, ${LABEL_DEV_ON}.plist, ${LABEL_DEV_OFF}.plist${NC}"
    echo -e "${DIM}(no files written; run install without --dry-run)${NC}"
    return 0
  fi

  ensure_dirs
  write_env_example

  write_plist_cleanup "$p_clean"
  write_plist_battery "$p_bat"
  write_plist_devmode "$p_on" "$LABEL_DEV_ON" "devmode-on" "$AUTOSENSE_WORK_START_HOUR" "$AUTOSENSE_WORK_START_MINUTE" "$days_norm"
  write_plist_devmode "$p_off" "$LABEL_DEV_OFF" "devmode-off" "$AUTOSENSE_WORK_END_HOUR" "$AUTOSENSE_WORK_END_MINUTE" "$days_norm"

  install_one "$p_clean"
  install_one "$p_bat"
  install_one "$p_on"
  install_one "$p_off"

  echo -e "${GREEN}Installed.${NC}"
  echo "  $p_clean"
  echo "  $p_bat"
  echo "  $p_on"
  echo "  $p_off"
  echo ""
  echo -e "${DIM}Logs: $LOG_DIR${NC}"
  echo -e "${DIM}Optional dev env: $ENV_FILE (see ${ENV_FILE}.example)${NC}"
}

cmd_install_dry() {
  AUTOSENSE_CLEANUP_WEEKDAY="${AUTOSENSE_CLEANUP_WEEKDAY:-0}"
  cmd_install --dry-run
}

cmd_uninstall() {
  local domain plist
  domain=$(gui_domain)
  for plist in \
    "$AGENTS_DIR/${LABEL_CLEANUP}.plist" \
    "$AGENTS_DIR/${LABEL_BATTERY}.plist" \
    "$AGENTS_DIR/${LABEL_DEV_ON}.plist" \
    "$AGENTS_DIR/${LABEL_DEV_OFF}.plist"; do
    if [ -f "$plist" ]; then
      launchctl bootout "$domain" "$plist" 2>/dev/null || launchctl unload "$plist" 2>/dev/null || true
      rm -f "$plist"
      echo -e "${GREEN}Removed${NC} $plist"
    else
      echo -e "${DIM}Missing (skip): $plist${NC}"
    fi
  done
}

cmd_status() {
  local domain lab
  domain=$(gui_domain)
  echo -e "${BOLD}Autosense LaunchAgents${NC}"
  for lab in "$LABEL_CLEANUP" "$LABEL_BATTERY" "$LABEL_DEV_ON" "$LABEL_DEV_OFF"; do
    if launchctl print "$domain/$lab" &>/dev/null; then
      echo -e "  ${GREEN}●${NC} $lab"
    else
      echo -e "  ${DIM}○${NC} $lab (not loaded or missing)"
    fi
  done
  echo ""
  echo -e "${BOLD}Plist files${NC}"
  ls -la "$AGENTS_DIR"/com.local.utils.autosense.*.plist 2>/dev/null || echo "  (none)"
  echo ""
  echo -e "${BOLD}Log directory${NC} $LOG_DIR"
  ls -la "$LOG_DIR" 2>/dev/null || echo "  (no logs yet)"
}

# --- main ---
case "${1:-}" in
  run)
    shift
    cmd_run "$@"
    ;;
  install)
    shift
    cmd_install "$@"
    ;;
  uninstall)
    cmd_uninstall
    ;;
  status)
    cmd_status
    ;;
  --help|-h|"")
    usage
    ;;
  *)
    echo -e "${RED}Unknown: ${1:-}${NC}" >&2
    usage >&2
    exit 1
    ;;
esac
