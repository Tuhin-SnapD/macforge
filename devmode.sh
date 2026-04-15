#!/bin/bash
#
# "One command to enter the zone." — Dev Mode
#
# Flips your Mac into coding mode: starts Docker, applies the AC performance
# profile, triggers Focus/DND via Shortcuts, and launches your IDE. Run "off"
# to reverse everything. State-tracked so nothing gets left behind.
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
BATTERY_SCRIPT="$UTIL_DIR/powertune.sh"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/devmode"
STATE_FILE="$STATE_DIR/state"

# Directory with docker-compose.yml (or compose.yaml).
DEVMODE_COMPOSE_DIR="${DEVMODE_COMPOSE_DIR:-}"
# Extra args before "up", e.g. -f docker-compose.dev.yml
DEVMODE_DOCKER_COMPOSE_ARGS="${DEVMODE_DOCKER_COMPOSE_ARGS:-}"
# App name for open -a (e.g. Cursor, "Visual Studio Code").
DEVMODE_IDE_APP="${DEVMODE_IDE_APP:-Cursor}"
# Shortcuts app names (create in Shortcuts.app) — only run if non-empty.
DEVMODE_SHORTCUT_ON="${DEVMODE_SHORTCUT_ON:-}"
DEVMODE_SHORTCUT_OFF="${DEVMODE_SHORTCUT_OFF:-}"
# Optional shell hooks (run from your home or project as needed).
DEVMODE_START_HOOK="${DEVMODE_START_HOOK:-}"
DEVMODE_STOP_HOOK="${DEVMODE_STOP_HOOK:-}"
# If 1, on "off" send TERM to listeners on DEVMODE_PORTS (space-separated).
DEVMODE_KILL_PORTS="${DEVMODE_KILL_PORTS:-0}"
DEVMODE_PORTS="${DEVMODE_PORTS:-8000 3000 5173}"

usage() {
  cat <<EOF
Dev mode — work session toggle (Django + React friendly)

on      Apply performance profile ($BATTERY_SCRIPT --ac), optional Docker
        Compose up, optional Shortcuts (Focus / DND), start hook, open IDE.
off     Kill dev ports (if DEVMODE_KILL_PORTS=1), stop hook, compose down if
        this session started Docker, Shortcuts off, powertune --sync.
status  Show saved session state.

Environment (e.g. in ~/.zshrc):

  export DEVMODE_COMPOSE_DIR="\$HOME/Dev/yourproject"
  export DEVMODE_IDE_APP="Cursor"
  export DEVMODE_SHORTCUT_ON="Dev Focus"
  export DEVMODE_SHORTCUT_OFF="Dev Focus Off"
  export DEVMODE_DOCKER_COMPOSE_ARGS="-f docker-compose.dev.yml"   # optional
  export DEVMODE_START_HOOK='cd "\$HOME/Dev/yourproject" && ...'   # optional
  export DEVMODE_STOP_HOOK='...'                                    # optional
  export DEVMODE_KILL_PORTS=1                                       # optional

Notifications: create matching Shortcuts; there is no stable DND CLI.

Usage: $(basename "$0") on | off | status | toggle [--force]
EOF
}

run_shortcut() {
  local name
  name="${1:-}"
  if [ -z "$name" ]; then
    return 0
  fi
  if ! command -v shortcuts >/dev/null 2>&1; then
    echo -e "${YELLOW}shortcuts CLI not found — install Xcode CLT / use Shortcuts.app${NC}"
    return 1
  fi
  echo -e "${CYAN}Running Shortcut:${NC} $name"
  shortcuts run "$name" 2>/dev/null || {
    echo -e "${RED}Shortcut failed (check name matches exactly): $name${NC}" >&2
    return 1
  }
}

battery_ac() {
  if [ -f "$BATTERY_SCRIPT" ]; then
    bash "$BATTERY_SCRIPT" --ac
  else
    echo -e "${YELLOW}Missing $BATTERY_SCRIPT — skip performance profile.${NC}"
  fi
}

battery_sync() {
  if [ -f "$BATTERY_SCRIPT" ]; then
    bash "$BATTERY_SCRIPT" --sync
  else
    echo -e "${YELLOW}Missing $BATTERY_SCRIPT — skip profile restore.${NC}"
  fi
}

docker_up() {
  local dir
  local -a cargs=()
  dir="${DEVMODE_COMPOSE_DIR:-}"
  if [ -z "$dir" ]; then
    echo -e "${DIM}DEVMODE_COMPOSE_DIR unset — skip docker compose up.${NC}"
    return 0
  fi
  if [ ! -d "$dir" ]; then
    echo -e "${RED}DEVMODE_COMPOSE_DIR is not a directory: $dir${NC}" >&2
    return 1
  fi
  # shellcheck disable=SC2206
  cargs=( ${DEVMODE_DOCKER_COMPOSE_ARGS:-} )
  echo -e "${CYAN}Docker Compose up${NC} in $dir"
  ( cd "$dir" && docker compose "${cargs[@]}" up -d ) || {
    echo -e "${RED}docker compose up failed${NC}" >&2
    return 1
  }
}

docker_down() {
  local dir
  local -a cargs=()
  dir="${DEVMODE_COMPOSE_DIR:-}"
  if [ -z "$dir" ] || [ ! -d "$dir" ]; then
    return 0
  fi
  # shellcheck disable=SC2206
  cargs=( ${DEVMODE_DOCKER_COMPOSE_ARGS:-} )
  echo -e "${CYAN}Docker Compose down${NC} in $dir"
  ( cd "$dir" && docker compose "${cargs[@]}" down ) || true
}

kill_listening_ports() {
  local p pid
  if [[ "${DEVMODE_KILL_PORTS:-0}" != "1" ]]; then
    return 0
  fi
  for p in ${DEVMODE_PORTS:-}; do
    pid=$(lsof -nP -iTCP:"$p" -sTCP:LISTEN -t 2>/dev/null || true)
    if [ -n "${pid:-}" ]; then
      echo -e "${YELLOW}Sending TERM to PID(s) $pid on port $p${NC}"
      kill -TERM $pid 2>/dev/null || true
    fi
  done
}

open_ide() {
  local app
  app="${DEVMODE_IDE_APP:-Cursor}"
  echo -e "${CYAN}Opening IDE:${NC} $app"
  open -a "$app" 2>/dev/null || {
    echo -e "${RED}Could not open app: $app${NC}" >&2
    return 1
  }
}

write_state() {
  local docker_started
  docker_started="${1:-0}"
  mkdir -p "$STATE_DIR"
  {
    echo "ACTIVE=1"
    echo "STARTED_EPOCH=$(date +%s)"
    echo "COMPOSE_DIR=${DEVMODE_COMPOSE_DIR:-}"
    echo "DOCKER_STARTED=$docker_started"
    echo "IDE_APP=${DEVMODE_IDE_APP:-}"
  } >"$STATE_FILE"
}

clear_state() {
  rm -f "$STATE_FILE"
}

read_state_var() {
  local key
  key="$1"
  grep "^${key}=" "$STATE_FILE" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

cmd_on() {
  local force docker_started
  force="${1:-0}"
  if [ -f "$STATE_FILE" ] && [[ "$force" != "1" ]]; then
    echo -e "${YELLOW}Dev mode already active (use: devmode on --force).${NC}"
    read_state
    return 1
  fi

  echo -e "${BOLD}━━ Dev mode ON ━━${NC}"
  battery_ac

  run_shortcut "${DEVMODE_SHORTCUT_ON:-}" || true

  docker_started=0
  if [ -n "${DEVMODE_COMPOSE_DIR:-}" ]; then
    if ! docker_up; then
      echo -e "${YELLOW}Rolling back performance profile (docker failed).${NC}"
      battery_sync
      return 1
    fi
    docker_started=1
  fi

  if [ -n "${DEVMODE_START_HOOK:-}" ]; then
    echo -e "${CYAN}Start hook${NC}"
    eval "$DEVMODE_START_HOOK" || echo -e "${YELLOW}Start hook returned non-zero (continuing).${NC}"
  fi

  open_ide || true

  write_state "$docker_started"
  echo -e "${GREEN}Dev mode is ON.${NC} State: $STATE_FILE"
}

cmd_off() {
  local docker_started dir had_state
  echo -e "${BOLD}━━ Dev mode OFF ━━${NC}"

  had_state=0
  [ -f "$STATE_FILE" ] && had_state=1

  kill_listening_ports

  if [ -n "${DEVMODE_STOP_HOOK:-}" ]; then
    echo -e "${CYAN}Stop hook${NC}"
    eval "$DEVMODE_STOP_HOOK" || true
  fi

  if [[ "$had_state" == "1" ]]; then
    docker_started=$(read_state_var DOCKER_STARTED)
    dir=$(read_state_var COMPOSE_DIR)
    if [[ "$docker_started" == "1" ]] && [ -n "$dir" ] && [ -d "$dir" ]; then
      DEVMODE_COMPOSE_DIR="$dir" docker_down
    fi
  else
    echo -e "${DIM}No saved devmode session — skipping docker compose down (run ${BOLD}devmode on${NC} first).${NC}"
  fi

  run_shortcut "${DEVMODE_SHORTCUT_OFF:-}" || true

  battery_sync
  clear_state
  echo -e "${GREEN}Dev mode is OFF.${NC}"
}

read_state() {
  if [ ! -f "$STATE_FILE" ]; then
    echo -e "${DIM}No active dev mode session (no state file).${NC}"
    return 1
  fi
  echo -e "${BOLD}State file:${NC} $STATE_FILE"
  cat "$STATE_FILE" | sed 's/^/  /'
}

cmd_status() {
  if [ ! -f "$STATE_FILE" ]; then
    echo "inactive"
    return 1
  fi
  echo "active"
  read_state
}

cmd_toggle() {
  local force
  force="${1:-0}"
  if [ -f "$STATE_FILE" ]; then
    cmd_off
  else
    cmd_on "$force"
  fi
}

# --- main ---
FORCE=0
case "${1:-}" in
  on)
    shift || true
    while [ $# -gt 0 ]; do
      case "$1" in
        --force) FORCE=1; shift ;;
        *) echo -e "${RED}Unknown: $1${NC}" >&2; exit 1 ;;
      esac
    done
    echo ""
    cmd_on "$FORCE"
    ;;
  off)
    echo ""
    cmd_off
    ;;
  status)
    echo ""
    cmd_status
    ;;
  toggle)
    shift || true
    while [ $# -gt 0 ]; do
      case "$1" in
        --force) FORCE=1; shift ;;
        *) echo -e "${RED}Unknown: $1${NC}" >&2; exit 1 ;;
      esac
    done
    echo ""
    cmd_toggle "$FORCE"
    ;;
  --help|-h|"")
    echo ""
    usage
    exit 0
    ;;
  *)
    echo -e "${RED}Unknown command: ${1:-}${NC}" >&2
    usage >&2
    exit 1
    ;;
esac
