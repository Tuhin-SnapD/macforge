#!/bin/bash
#
# "Evict the squatters from your startup." — BootClean
#
# Lists GUI login items and user LaunchAgents, hunts orphaned plists whose
# binaries have gone missing, and lets you disable or quarantine them one by
# one. Conservative by design — no mass-disable, no sudo.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

USER_AGENTS_DIR="$HOME/Library/LaunchAgents"
QUARANTINE_DIR="${BOOTCLEAN_QUARANTINE_DIR:-$HOME/Library/LaunchAgents.bootclean-quarantine}"

usage() {
  cat <<'EOF'
Boot clean — login items & LaunchAgents (user-safe by default)

  System LaunchDaemons in /Library/LaunchDaemons are only listed/reported, not
  removed (needs root and risks bricking services).

Usage:
  bootclean.sh | bootclean.sh list       Full report (login items + agents + hints)
  bootclean.sh login-items               GUI “Open at Login” items (osascript)
  bootclean.sh agents                    User LaunchAgents plists + disable state
  bootclean.sh scan-orphans             Plists whose Program / argv0 path is missing
  bootclean.sh disable --label ID       launchctl bootout + disable (user domain)
  bootclean.sh enable --label ID        launchctl enable (undo disable)
  bootclean.sh quarantine-orphans [--dry-run|--yes]   Move orphan plists to quarantine dir

Examples:
  bootclean.sh scan-orphans
  bootclean.sh disable --label com.example.agent
  bootclean.sh enable --label com.example.agent

Notes:
  • First osascript login-items run may prompt for Automation (System Events).
  • Disable affects your user (gui/$(id -u)/…), not system daemons.
EOF
}

list_login_items() {
  echo -e "${BOLD}GUI login items (Open at Login)${NC}"
  osascript <<'APPLESCRIPT' 2>/dev/null || echo "  (osascript failed — grant Terminal/Cursor Automation for System Events)"
tell application "System Events"
  set L to login items
  if (count of L) is 0 then
    return "  (none)"
  end if
  set out to ""
  repeat with li in L
    set n to name of li
    try
      set p to path of li as string
      set out to out & "  • " & n & " → " & p & linefeed
    on error
      set out to out & "  • " & n & linefeed
    end try
  end repeat
  return out
end tell
APPLESCRIPT
  echo ""
}

plist_executable() {
  local plist prog
  plist="$1"
  prog=$(plutil -extract Program raw "$plist" 2>/dev/null || true)
  if [ -z "${prog:-}" ] || [ "$prog" = "null" ]; then
    prog=$(plutil -extract ProgramArguments.0 raw "$plist" 2>/dev/null || true)
  fi
  if [ -z "${prog:-}" ] || [ "$prog" = "null" ]; then
    echo ""
    return 1
  fi
  # Skip non-absolute paths (shell builtins, etc.)
  if [[ "$prog" != /* ]]; then
    echo ""
    return 2
  fi
  printf '%s' "$prog"
}

list_user_agents() {
  echo -e "${BOLD}User LaunchAgents${NC} ($USER_AGENTS_DIR)"
  local f label prog st uid
  uid=$(id -u)
  shopt -s nullglob 2>/dev/null || true
  for f in "$USER_AGENTS_DIR"/*.plist; do
    [ -f "$f" ] || continue
    label=$(plutil -extract Label raw "$f" 2>/dev/null || basename "$f" .plist)
    prog=$(plist_executable "$f" || true)
    st=""
    if [[ "$prog" == /* ]]; then
      if [ ! -e "$prog" ]; then
        st="${RED}(missing binary)${NC}"
      else
        st="${GREEN}ok${NC}"
      fi
    elif [ -z "$prog" ]; then
      st="${DIM}(no Program / argv0)${NC}"
    else
      st="${DIM}(non-absolute argv0 — skipped orphan check)${NC}"
    fi
    dis=""
    if launchctl print-disabled "gui/$uid" 2>/dev/null | grep -F "\"$label\"" | grep -qF '=> disabled'; then
      dis=" ${YELLOW}[launchctl disabled]${NC}"
    fi
    echo -e "  • ${BOLD}${label}${NC}${dis}"
    echo -e "    ${DIM}$f${NC}"
    if [[ "$prog" == /* ]]; then
      echo -e "    → $prog  $st"
    fi
  done
  shopt -u nullglob 2>/dev/null || true
  echo ""
}

hint_launchctl_list() {
  echo -e "${BOLD}Loaded user jobs (excerpt)${NC} ${DIM}launchctl list | head -25${NC}"
  launchctl list 2>/dev/null | head -25 || true
  echo ""
}

list_system_daemon_names() {
  echo -e "${BOLD}System LaunchDaemons${NC} ${DIM}(/Library/LaunchDaemons — read-only list)${NC}"
  if [ -d /Library/LaunchDaemons ]; then
    ls -1 /Library/LaunchDaemons/*.plist 2>/dev/null | sed 's/^/  /' | head -40
    local n
    n=$(ls -1 /Library/LaunchDaemons/*.plist 2>/dev/null | wc -l | tr -d ' ')
    echo -e "  ${DIM}($n plists; do not delete without knowing what they do.)${NC}"
  fi
  echo ""
}

scan_orphans() {
  echo -e "${BOLD}Orphan scan (user LaunchAgents)${NC}"
  local f prog n
  n=0
  shopt -s nullglob 2>/dev/null || true
  for f in "$USER_AGENTS_DIR"/*.plist; do
    [ -f "$f" ] || continue
    prog=$(plist_executable "$f" 2>/dev/null || true)
    if [[ "$prog" == /* ]] && [ ! -e "$prog" ]; then
      echo -e "${YELLOW}ORPHAN${NC} $(basename "$f")"
      echo -e "  ${DIM}$f${NC}"
      echo -e "  → missing: $prog"
      echo ""
      n=$((n + 1))
    fi
  done
  shopt -u nullglob 2>/dev/null || true
  if (( n == 0 )); then
    echo -e "${GREEN}No orphaned user agents (missing absolute binary).${NC}"
  else
    echo -e "${YELLOW}Found $n orphan plist(s).${NC} Review before: ${BOLD}quarantine-orphans${NC}"
  fi
  echo ""
}

cmd_disable() {
  local label uid
  label="${1:-}"
  if [ -z "$label" ]; then
    echo -e "${RED}Usage: bootclean.sh disable --label com.example.agent${NC}" >&2
    exit 1
  fi
  uid=$(id -u)
  echo -e "${CYAN}Bootout (ignore errors if not loaded)…${NC}"
  launchctl bootout "gui/${uid}/${label}" 2>/dev/null || true
  echo -e "${CYAN}Disable gui/${uid}/${label}${NC}"
  launchctl disable "gui/${uid}/${label}" || {
    echo -e "${RED}disable failed${NC}" >&2
    exit 1
  }
  echo -e "${GREEN}Disabled.${NC} Undo: ${BOLD}$0 enable --label $label${NC}"
}

cmd_enable() {
  local label uid
  label="${1:-}"
  if [ -z "$label" ]; then
    echo -e "${RED}Usage: bootclean.sh enable --label com.example.agent${NC}" >&2
    exit 1
  fi
  uid=$(id -u)
  launchctl enable "gui/${uid}/${label}" || {
    echo -e "${RED}enable failed${NC}" >&2
    exit 1
  }
  echo -e "${GREEN}Enabled.${NC} Reload manually or log out/in if needed."
}

quarantine_orphans() {
  local dry yes f prog n dest
  dry="${1:-0}"
  yes="${2:-0}"
  n=0
  mkdir -p "$QUARANTINE_DIR"
  shopt -s nullglob 2>/dev/null || true
  for f in "$USER_AGENTS_DIR"/*.plist; do
    [ -f "$f" ] || continue
    prog=$(plist_executable "$f" 2>/dev/null || true)
    if [[ "$prog" == /* ]] && [ ! -e "$prog" ]; then
      n=$((n + 1))
      dest="$QUARANTINE_DIR/$(basename "$f").$(date +%Y%m%d%H%M%S)"
      echo -e "${YELLOW}Would quarantine:${NC} $f → $dest"
    fi
  done
  shopt -u nullglob 2>/dev/null || true
  if (( n == 0 )); then
    echo -e "${GREEN}Nothing to quarantine.${NC}"
    return 0
  fi
  if [[ "$dry" == "1" ]]; then
    echo -e "${DIM}Dry-run only ($n plist(s)).${NC}"
    return 0
  fi
  if [[ "$yes" != "1" ]]; then
    echo -e "${RED}Refusing to move $n plist(s) without --yes (or use --dry-run).${NC}" >&2
    exit 1
  fi
  shopt -s nullglob 2>/dev/null || true
  for f in "$USER_AGENTS_DIR"/*.plist; do
    [ -f "$f" ] || continue
    prog=$(plist_executable "$f" 2>/dev/null || true)
    if [[ "$prog" == /* ]] && [ ! -e "$prog" ]; then
      dest="$QUARANTINE_DIR/$(basename "$f").$(date +%Y%m%d%H%M%S).$$"
      mv "$f" "$dest" && echo -e "${GREEN}Moved:${NC} $dest"
    fi
  done
  shopt -u nullglob 2>/dev/null || true
}

cmd_list() {
  echo ""
  list_login_items
  list_user_agents
  hint_launchctl_list
  list_system_daemon_names
  echo -e "${DIM}Run ${BOLD}scan-orphans${NC} to find stale user agents. Use ${BOLD}disable --label${NC} for one job at a time.${NC}"
  echo ""
}

# --- argv ---
ACTION="list"
LABEL=""
DRY=0
YES=0

case "${1:-}" in
  --help|-h) usage; exit 0 ;;
esac

while [ $# -gt 0 ]; do
  case "$1" in
    list) ACTION=list; shift || true; break ;;
    login-items) ACTION=login; shift || true; break ;;
    agents) ACTION=agents; shift || true; break ;;
    scan-orphans) ACTION=scan; shift || true; break ;;
    disable) ACTION=disable; shift ;;
    enable) ACTION=enable; shift ;;
    quarantine-orphans) ACTION=quarantine; shift ;;
    --label)
      LABEL="${2:-}"
      if [ -z "$LABEL" ]; then echo -e "${RED}--label needs a value${NC}" >&2; exit 1; fi
      shift 2
      ;;
    --dry-run) DRY=1; shift ;;
    --yes) YES=1; shift ;;
    *)
      echo -e "${RED}Unknown: $1${NC}" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "$ACTION" in
  list) cmd_list ;;
  login) echo ""; list_login_items ;;
  agents) echo ""; list_user_agents; hint_launchctl_list ;;
  scan) echo ""; scan_orphans ;;
  disable)
    echo ""
    if [ -z "$LABEL" ]; then
      echo -e "${RED}Missing --label${NC}" >&2
      exit 1
    fi
    cmd_disable "$LABEL"
    ;;
  enable)
    echo ""
    if [ -z "$LABEL" ]; then
      echo -e "${RED}Missing --label${NC}" >&2
      exit 1
    fi
    cmd_enable "$LABEL"
    ;;
  quarantine) echo ""; quarantine_orphans "$DRY" "$YES" ;;
esac
