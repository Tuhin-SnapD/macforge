#!/bin/bash
#
# "Tame the runaway processes before your fans scream." — CPU Guard
#
# On battery, detects your heaviest user processes (node, Docker, Gradle, etc.)
# and gently dials them back via renice or taskpolicy background class. Plug
# back in and it restores everything. Optional Docker container pause. No sudo.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/cpuguard"
STATE_FILE="$STATE_DIR/throttle.state"

# Extra nice to add (macOS: renice +N -p pid). Capped toward 19.
CPUGUARD_NICE_BUMP="${CPUGUARD_NICE_BUMP:-6}"
# Minimum pcpu%% to consider a process (ps -Ao pcpu=).
CPUGUARD_MIN_CPU="${CPUGUARD_MIN_CPU:-35}"
# Max processes touched per apply.
CPUGUARD_MAX_PIDS="${CPUGUARD_MAX_PIDS:-18}"
# Extended regex matched against full ps args (case-insensitive).
CPUGUARD_MATCH="${CPUGUARD_MATCH:-(Docker|docker|com\\.docker|Docker Desktop|node|npm|npx|yarn|pnpm|mdworker|java|Gradle|webpack|esbuild|tsserver)}"
# Regex for processes to never touch.
CPUGUARD_EXCLUDE="${CPUGUARD_EXCLUDE:-(Cursor|Code Helper|WindowServer|kernel_task|loginwindow|sshd|Terminal|iTerm|kitty|ghostty)}"
# 1 = run docker pause on all running containers when apply runs (opt-in).
CPUGUARD_DOCKER_PAUSE="${CPUGUARD_DOCKER_PAUSE:-0}"

usage() {
  cat <<'EOF'
CPU guard — throttle heavy dev/background work on battery (no sudo by default).

  • Picks your high-CPU processes matching CPUGUARD_MATCH, skips CPUGUARD_EXCLUDE.
  • Tries `renice +N` first; if denied, uses `taskpolicy -b -p pid` (Darwin BG).
  • mdworker (Spotlight) is matched by default — mild “indexing slowdown”, not a full stop.
  • Optional: CPUGUARD_DOCKER_PAUSE=1 runs `docker pause` on all running containers.

Commands:
  cpuguard.sh status            Battery + pending restore entries (default)
  cpuguard.sh apply [--force] [--dry-run]   Throttle (battery only unless --force)
  cpuguard.sh restore           Undo throttle.state (renice / taskpolicy / docker pause)
  cpuguard.sh watch SEC [--dry-run]   Every SEC s: apply on battery, restore on AC

Environment: CPUGUARD_NICE_BUMP, CPUGUARD_MIN_CPU, CPUGUARD_MAX_PIDS,
  CPUGUARD_MATCH, CPUGUARD_EXCLUDE, CPUGUARD_DOCKER_PAUSE

Full Spotlight off needs admin: sudo mdutil -i off /
EOF
}

power_on_battery() {
  local first
  first=$(pmset -g batt 2>/dev/null | head -1 || true)
  echo "$first" | grep -qiF "Battery Power"
}

ensure_state_dir() {
  mkdir -p "$STATE_DIR"
}

append_state() {
  ensure_state_dir
  echo "$1" >>"$STATE_FILE"
}

pid_already_tracked() {
  local pid
  pid="$1"
  [ ! -f "$STATE_FILE" ] && return 1
  awk -F'	' -v p="$pid" '$2 == p { f = 1 } END { exit(f ? 0 : 1) }' "$STATE_FILE" 2>/dev/null
}

# Record then throttle. Line format: kind<TAB>pid<TAB>extra
# kind = renice -> extra = old_nice_integer
# kind = taskpolicy-bg -> extra = -
throttle_pid() {
  local pid dry old new kind
  pid="$1"
  dry="${2:-0}"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 0
  pid_already_tracked "$pid" && return 0

  old=$(ps -o nice= -p "$pid" 2>/dev/null | tr -d ' ' || echo "")
  [[ "$old" =~ ^-?[0-9]+$ ]] || old=0
  new=$((old + ${CPUGUARD_NICE_BUMP:-6}))
  (( new > 19 )) && new=19

  if [[ "$dry" == "1" ]]; then
    echo -e "  ${DIM}[dry-run] pid=$pid nice $old→$new or taskpolicy -b${NC}"
    return 0
  fi

  if renice +"${CPUGUARD_NICE_BUMP:-6}" -p "$pid" 2>/dev/null; then
    append_state "renice	$pid	$old"
    echo -e "  ${GREEN}renice +${CPUGUARD_NICE_BUMP}${NC} pid=$pid (was nice $old)"
    return 0
  fi

  if taskpolicy -b -p "$pid" 2>/dev/null; then
    append_state "taskpolicy-bg	$pid	-"
    echo -e "  ${GREEN}taskpolicy -b${NC} pid=$pid (renice denied)"
    return 0
  fi

  echo -e "  ${DIM}skip pid=$pid (no permission)${NC}"
}

collect_pids() {
  local me
  me=$(whoami)
  ps -Ao 'user= pcpu= pid= args=' -r 2>/dev/null | awk -v me="$me" -v min="${CPUGUARD_MIN_CPU:-35}" -v max="${CPUGUARD_MAX_PIDS:-18}" \
    -v pat="${CPUGUARD_MATCH}" -v ex="${CPUGUARD_EXCLUDE}" '
    BEGIN { IGNORECASE=1; n=0 }
    $1 == me && $2+0 >= min {
      line = $0
      sub(/^[^ ]+[[:space:]]+[^ ]+[[:space:]]+[^ ]+[[:space:]]+/, "", line)
      if (line ~ ex) next
      if (line !~ pat) next
      print $3
      n++; if (n>=max) exit
    }
  '
}

cmd_apply() {
  local force dry
  force="${1:-0}"
  dry="${2:-0}"
  if ! power_on_battery && [[ "$force" != "1" ]]; then
    echo -e "${YELLOW}On AC power — nothing to do.${NC} Use ${BOLD}--force${NC} to throttle anyway, or ${BOLD}restore${NC} after unplugging."
    return 0
  fi

  echo -e "${BOLD}CPU guard — apply${NC} $([[ "$dry" == "1" ]] && echo '(dry-run)' || true)"
  ensure_state_dir

  local pid n
  n=0
  while read -r pid; do
    [ -z "$pid" ] && continue
    throttle_pid "$pid" "$dry"
    n=$((n + 1))
  done < <(collect_pids)

  if (( n == 0 )); then
    echo -e "${DIM}No matching high-CPU processes right now.${NC}"
  fi

  if [[ "${CPUGUARD_DOCKER_PAUSE:-0}" == "1" ]] && command -v docker >/dev/null 2>&1; then
    if [[ "$dry" == "1" ]]; then
      echo -e "  ${DIM}[dry-run] docker pause (all running containers)${NC}"
    else
      echo -e "${CYAN}Docker pause (opt-in)…${NC}"
      docker ps -q 2>/dev/null | while read -r cid; do
        [ -z "$cid" ] && continue
        docker pause "$cid" 2>/dev/null && echo "  paused $cid" || true
      done
      append_state "docker-pause-marker	-	-"
    fi
  fi

  echo ""
}

cmd_restore() {
  echo -e "${BOLD}CPU guard — restore${NC}"
  if [ ! -f "$STATE_FILE" ]; then
    echo -e "${DIM}No state file.${NC}"
    return 0
  fi
  local kind pid extra
  while IFS=$'\t' read -r kind pid extra; do
    [[ "$kind" == \#* ]] && continue
    [[ -z "$kind" ]] && continue
    if [[ "$kind" == "docker-pause-marker" ]]; then
      if command -v docker >/dev/null 2>&1; then
        echo -e "${CYAN}Docker unpause…${NC}"
        docker ps -aq -f status=paused 2>/dev/null | while read -r cid; do
          [ -z "$cid" ] && continue
          docker unpause "$cid" 2>/dev/null && echo "  unpaused $cid" || true
        done
      fi
      continue
    fi
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    kill -0 "$pid" 2>/dev/null || { echo -e "  ${DIM}gone pid=$pid${NC}"; continue; }
    case "$kind" in
      renice)
        if [[ "$extra" =~ ^-?[0-9]+$ ]]; then
          if renice "$extra" -p "$pid" 2>/dev/null; then
            echo -e "  ${GREEN}renice $extra${NC} pid=$pid"
          else
            echo -e "  ${YELLOW}renice restore failed pid=$pid${NC}"
          fi
        fi
        ;;
      taskpolicy-bg)
        if taskpolicy -B -p "$pid" 2>/dev/null; then
          echo -e "  ${GREEN}taskpolicy -B${NC} pid=$pid"
        else
          echo -e "  ${YELLOW}taskpolicy -B failed pid=$pid${NC}"
        fi
        ;;
      *) echo -e "  ${DIM}skip unknown kind=$kind${NC}" ;;
    esac
  done <"$STATE_FILE"
  rm -f "$STATE_FILE"
  echo -e "${GREEN}State cleared.${NC}"
  echo ""
}

cmd_status() {
  echo -e "${BOLD}Power:${NC} $(power_on_battery && echo Battery || echo AC)"
  if [ -f "$STATE_FILE" ]; then
    echo -e "${BOLD}Pending restore lines:${NC} $(wc -l <"$STATE_FILE" | tr -d ' ')"
    head -15 "$STATE_FILE" | sed 's/^/  /'
  else
    echo -e "${DIM}No throttle state (apply on battery first).${NC}"
  fi
  echo ""
}

DRY=0
FORCE=0
WATCH_SEC=""

CMD="${1:-status}"
shift || true

if [[ "$CMD" == "watch" ]]; then
  WATCH_SEC="${1:-120}"
  shift || true
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --force) FORCE=1; shift ;;
    *) echo -e "${RED}Unknown: $1${NC}" >&2; usage >&2; exit 1 ;;
  esac
done

echo ""

case "$CMD" in
  --help|-h|help) usage; exit 0 ;;
  status) cmd_status ;;
  apply) cmd_apply "$FORCE" "$DRY" ;;
  restore) cmd_restore ;;
  watch)
    SEC="${WATCH_SEC:-120}"
    if ! [[ "$SEC" =~ ^[0-9]+$ ]] || [ "$SEC" -lt 30 ]; then
      echo -e "${RED}watch needs seconds ≥ 30${NC}" >&2
      exit 1
    fi
    echo -e "${DIM}Watching every ${SEC}s (Ctrl+C).${NC}"
    while true; do
      if power_on_battery; then
        cmd_apply 0 0 || true
      else
        [ -f "$STATE_FILE" ] && cmd_restore || true
      fi
      sleep "$SEC"
    done
    ;;
  *)
    echo -e "${RED}Unknown command: $CMD${NC}" >&2
    usage >&2
    exit 1
    ;;
esac
