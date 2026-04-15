#!/bin/bash
#
# "Is it DNS? It's always DNS." — NetPulse
#
# Flushes DNS/mDNS caches, checks latency to your target host, and alerts you
# when things go sideways. Can reorder Wi-Fi vs Ethernet priority and bounce
# interfaces (sudo paths). Watch mode for continuous ping monitoring.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/netpulse"
STATE_FILE="$STATE_DIR/last_latency_notify"

NETPULSE_PING_HOST="${NETPULSE_PING_HOST:-1.1.1.1}"
NETPULSE_WARN_MS="${NETPULSE_WARN_MS:-75}"
NETPULSE_CRIT_MS="${NETPULSE_CRIT_MS:-160}"
NETPULSE_LOSS_WARN="${NETPULSE_LOSS_WARN:-15}"
NETPULSE_COOLDOWN_SEC="${NETPULSE_COOLDOWN_SEC:-300}"
NETPULSE_QUIET="${NETPULSE_QUIET:-0}"

usage() {
  cat <<'EOF'
Network pulse — DNS, optional iface reset & service order, latency alerts

  Reordering services and toggling interfaces usually require admin (sudo).
  Latency and DNS flush work without reorder/reset.

Usage:
  netpulse.sh [--dry-run]              # DNS flush + mDNS flush + latency check
  netpulse.sh --dns-only               # Flush caches only
  netpulse.sh --latency [--watch SEC]  # Ping check (--watch implies --latency, SEC≥30)
  netpulse.sh --stats                  # Service order, default route, quick ping
  netpulse.sh --wifi-first|--ethernet-first [--dry-run]   # sudo networksetup reorder
  netpulse.sh --reset-interfaces [--dry-run]              # sudo bounce default ifaces
  netpulse.sh --help

Environment:
  NETPULSE_PING_HOST   default 1.1.1.1  (use "gateway" for default-route gateway IP)
  NETPULSE_WARN_MS / NETPULSE_CRIT_MS  average RTT thresholds (ms)
  NETPULSE_LOSS_WARN   packet loss %% to warn (default 15)
  NETPULSE_COOLDOWN_SEC  min seconds between duplicate latency notifications
  NETPULSE_QUIET=1     print instead of Notification Center
EOF
}

notify_user() {
  local title msg
  title="${1:-NetPulse}"
  msg="${2:-}"
  if [[ "${NETPULSE_QUIET:-0}" == "1" ]]; then
    echo -e "${YELLOW}${title}:${NC} $msg"
    return
  fi
  osascript -e "display notification \"$(echo "$msg" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\" with title \"$(echo "$title" | sed 's/\\/\\\\/g; s/\"/\\\"/g')\"" 2>/dev/null \
    || echo -e "${YELLOW}${title}:${NC} $msg"
}

resolve_ping_host() {
  local h hl gw
  h="${NETPULSE_PING_HOST:-1.1.1.1}"
  hl=$(echo "$h" | tr '[:upper:]' '[:lower:]')
  if [[ "$hl" == "gateway" ]]; then
    gw=$(route -n get default 2>/dev/null | awk '/^ *gateway:/{print $2}')
    if [[ "${gw:-}" =~ ^[0-9.]+$ ]]; then
      echo "$gw"
      return
    fi
    echo "1.1.1.1"
    return
  fi
  echo "$h"
}

ping_stats_v2() {
  local host out avg loss
  host=$(resolve_ping_host)
  out=$(ping -c 6 -i 0.2 "$host" 2>&1) || true
  avg=$(echo "$out" | grep 'round-trip' | grep -oE '= [0-9./]+ ms' | head -1 | sed 's/= //;s/ ms//')
  avg=$(echo "$avg" | cut -d/ -f2)
  loss=$(echo "$out" | grep 'packet loss' | grep -oE '[0-9.]+%' | head -1 | tr -d '%')
  [[ "${avg:-}" =~ ^[0-9.]+$ ]] || return 1
  [[ "${loss:-}" =~ ^[0-9.]*$ ]] || loss=0
  printf '%s\n%s\n' "$avg" "$loss"
}

flush_dns() {
  echo -e "${CYAN}Flushing DNS / mDNS caches…${NC}"
  dscacheutil -flushcache 2>/dev/null || true
  if sudo -n killall -HUP mDNSResponder 2>/dev/null; then
    echo -e "${GREEN}Signalled mDNSResponder (passwordless sudo).${NC}"
  else
    echo -e "${DIM}mDNSResponder HUP skipped (run: sudo killall -HUP mDNSResponder for full mDNS flush).${NC}"
  fi
  echo -e "${GREEN}DNS flush step done.${NC}"
}

list_service_names() {
  networksetup -listallnetworkservices 2>/dev/null | tail -n +2 | while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    [[ "$line" == *denotes* ]] && continue
    name="$line"
    if [[ "$name" == \** ]]; then
      name="${name#\*}"
      name="${name#"${name%%[![:space:]]*}"}"
    fi
    [[ -n "$name" ]] && echo "$name"
  done
}

is_wifi_name() {
  local s
  s=$(echo "$1" | tr '[:upper:]' '[:lower:]')
  [[ "$s" == *wi-fi* || "$s" == *wifi* ]]
}

is_ethernet_name() {
  local s
  s=$(echo "$1" | tr '[:upper:]' '[:lower:]')
  [[ "$s" == *ethernet* ]] && return 0
  [[ "$s" == *'10/100'* || "$s" == *1000*lan* || "$s" == *gigabit* ]] && return 0
  return 1
}

# Build bash array names in stdout one per line: wifi..., eth..., other...
ordered_services_wifi_first() {
  local -a all wifi eth other s
  all=()
  while IFS= read -r s; do [[ -n "$s" ]] && all+=("$s"); done < <(list_service_names)
  wifi=() eth=() other=()
  for s in "${all[@]}"; do
    if is_wifi_name "$s"; then
      wifi+=("$s")
    elif is_ethernet_name "$s"; then
      eth+=("$s")
    else
      other+=("$s")
    fi
  done
  ((${#wifi[@]})) && for s in "${wifi[@]}"; do echo "$s"; done
  ((${#eth[@]})) && for s in "${eth[@]}"; do echo "$s"; done
  ((${#other[@]})) && for s in "${other[@]}"; do echo "$s"; done
}

ordered_services_ethernet_first() {
  local -a all wifi eth other s
  all=()
  while IFS= read -r s; do [[ -n "$s" ]] && all+=("$s"); done < <(list_service_names)
  wifi=() eth=() other=()
  for s in "${all[@]}"; do
    if is_wifi_name "$s"; then
      wifi+=("$s")
    elif is_ethernet_name "$s"; then
      eth+=("$s")
    else
      other+=("$s")
    fi
  done
  ((${#eth[@]})) && for s in "${eth[@]}"; do echo "$s"; done
  ((${#wifi[@]})) && for s in "${wifi[@]}"; do echo "$s"; done
  ((${#other[@]})) && for s in "${other[@]}"; do echo "$s"; done
}

apply_service_order() {
  local mode dry s label
  local -a ordered=()
  mode="$1"
  dry="${2:-0}"
  label="Ethernet"
  [[ "$mode" == "wifi" ]] && label="Wi-Fi"
  while IFS= read -r s; do [[ -n "$s" ]] && ordered+=("$s"); done < <(
    if [[ "$mode" == "wifi" ]]; then ordered_services_wifi_first
    else ordered_services_ethernet_first
    fi
  )
  if ((${#ordered[@]} < 2)); then
    echo -e "${DIM}Fewer than two network services — skip reorder.${NC}"
    return 0
  fi
  echo -e "${BOLD}New service order (${label}-first heuristic):${NC}"
  printf '  %s\n' "${ordered[@]}"
  if [[ "$dry" == "1" ]]; then
    echo -e "${DIM}[dry-run] sudo networksetup -ordernetworkservices <above>${NC}"
    return 0
  fi
  echo -e "${CYAN}Applying (sudo)…${NC}"
  sudo networksetup -ordernetworkservices "${ordered[@]}" || {
    echo -e "${RED}ordernetworkservices failed (need sudo and correct service names).${NC}" >&2
    return 1
  }
  echo -e "${GREEN}Service order updated.${NC}"
}

reset_default_interfaces() {
  local dry ifs
  dry="${1:-0}"
  ifs=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
  if [ -z "${ifs:-}" ]; then
    echo -e "${YELLOW}No default interface found — skip.${NC}"
    return 0
  fi
  echo -e "${BOLD}Default route interface:${NC} $ifs"
  if [[ "$dry" == "1" ]]; then
    echo -e "${DIM}[dry-run] would: sudo ifconfig $ifs down && sudo ifconfig $ifs up${NC}"
    return 0
  fi
  echo -e "${CYAN}Bouncing interface (sudo)…${NC}"
  sudo ifconfig "$ifs" down && sleep 1 && sudo ifconfig "$ifs" up || {
    echo -e "${RED}Interface bounce failed.${NC}" >&2
    return 1
  }
  echo -e "${GREEN}Interface $ifs reset.${NC}"
}

can_notify_latency() {
  local key cooldown last now
  key="latency"
  cooldown="${NETPULSE_COOLDOWN_SEC:-300}"
  mkdir -p "$STATE_DIR"
  touch "$STATE_FILE" 2>/dev/null || true
  last=$(grep "^${key}=" "$STATE_FILE" 2>/dev/null | tail -1 | cut -d= -f2-)
  now=$(date +%s)
  if [[ "${last:-}" =~ ^[0-9]+$ ]] && (( now - last < cooldown )); then
    return 1
  fi
  grep -v "^${key}=" "$STATE_FILE" 2>/dev/null >"${STATE_FILE}.tmp" || true
  mv "${STATE_FILE}.tmp" "$STATE_FILE" 2>/dev/null || true
  echo "${key}=${now}" >>"$STATE_FILE"
  return 0
}

check_latency() {
  local dry avg loss warn crit lw host msg
  dry="${1:-0}"
  warn="${NETPULSE_WARN_MS:-75}"
  crit="${NETPULSE_CRIT_MS:-160}"
  lw="${NETPULSE_LOSS_WARN:-15}"
  host=$(resolve_ping_host)

  stats=()
  while IFS= read -r line; do [[ -n "$line" ]] && stats+=("$line"); done < <(ping_stats_v2)
  if ((${#stats[@]} < 2)); then
    echo -e "${RED}Ping to ${host} failed.${NC}" >&2
    return 1
  fi
  avg="${stats[0]}"
  loss="${stats[1]}"
  echo -e "${BOLD}Latency${NC}  host=${host}  avg RTT=${avg}ms  loss=${loss}%  (warn>${warn}ms or loss>${lw}%)"

  msg=""
  if awk -v a="$avg" -v c="$crit" 'BEGIN{exit !(a+0>=c)}'; then
    msg="High latency: ${avg} ms avg to ${host} (>${crit} ms)."
  elif awk -v a="$avg" -v w="$warn" 'BEGIN{exit !(a+0>=w)}'; then
    msg="Elevated latency: ${avg} ms avg to ${host}."
  fi
  if awk -v l="$loss" -v w="$lw" 'BEGIN{exit !(l+0>=w)}'; then
    msg="${msg}${msg:+ }Packet loss ${loss}%."
  fi
  msg=$(echo "$msg" | sed 's/^[[:space:]]*//')
  if [ -z "$msg" ]; then
    echo -e "${GREEN}Latency looks fine.${NC}"
    return 0
  fi
  if [[ "$dry" == "1" ]]; then
    echo -e "${YELLOW}[dry-run] would notify:${NC} $msg"
    return 0
  fi
  if can_notify_latency; then
    notify_user "NetPulse" "$msg"
    echo -e "${YELLOW}Notification sent.${NC}"
  else
    echo -e "${DIM}Notify suppressed (cooldown).${NC}"
  fi
}

print_stats() {
  echo -e "${BOLD}networksetup -listnetworkserviceorder${NC}"
  networksetup -listnetworkserviceorder 2>/dev/null || true
  echo ""
  echo -e "${BOLD}Default IPv4 route${NC}"
  route -n get default 2>/dev/null | head -12 || true
  echo ""
  echo -e "${BOLD}Quick ping${NC}"
  NETPULSE_PING_HOST="${NETPULSE_PING_HOST:-1.1.1.1}" ping_stats_v2 2>/dev/null | paste - - | awk '{print "avg_ms="$1" loss%="$2}' || echo "(ping failed)"
}

DRY=0
ACTION="all"
WATCH=""
MODE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY=1; shift ;;
    --dns-only) ACTION="dns"; shift ;;
    --latency) ACTION="latency"; shift ;;
    --watch)
      WATCH="${2:-}"
      if ! [[ "${WATCH:-}" =~ ^[0-9]+$ ]] || [ "$WATCH" -lt 30 ]; then
        echo -e "${RED}--watch requires seconds ≥ 30${NC}" >&2
        exit 1
      fi
      ACTION="latency"
      shift 2
      ;;
    --stats) ACTION="stats"; shift ;;
    --wifi-first) MODE="wifi"; ACTION="reorder"; shift ;;
    --ethernet-first) MODE="eth"; ACTION="reorder"; shift ;;
    --reset-interfaces) ACTION="reset"; shift ;;
    *)
      echo -e "${RED}Unknown: $1${NC}" >&2
      usage >&2
      exit 1
      ;;
  esac
done

echo ""

case "$ACTION" in
  stats) print_stats ;;
  dns)
    flush_dns
    ;;
  latency)
    if [ -n "$WATCH" ]; then
      while true; do
        check_latency "$DRY" || true
        echo ""
        sleep "$WATCH"
      done
    else
      check_latency "$DRY"
    fi
    ;;
  reorder)
    if [[ "$MODE" == "wifi" ]]; then
      apply_service_order wifi "$DRY"
    else
      apply_service_order eth "$DRY"
    fi
    ;;
  reset)
    reset_default_interfaces "$DRY"
    ;;
  all)
    flush_dns
    check_latency "$DRY" || true
    echo -e "${DIM}Tip: --wifi-first / --ethernet-first / --reset-interfaces for deeper changes (sudo).${NC}"
    ;;
esac
