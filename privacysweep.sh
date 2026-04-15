#!/bin/bash
#
# "Shred the breadcrumbs." — Privacy Sweep
#
# Wipes browser caches (Safari, Chrome), empties the clipboard, clears
# recent-file lists, and purges user-level Spotlight/suggestion caches.
# No sudo needed. A privacy-first companion to tidymac.sh.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

DRY="${PRIVACYSWEEP_DRY:-0}"
KILL_PB=0

bytes_to_human() {
  local bytes=$1
  if (( bytes >= 1073741824 )); then
    printf "%.2f GB" "$(echo "scale=2; $bytes / 1073741824" | bc)"
  elif (( bytes >= 1048576 )); then
    printf "%.2f MB" "$(echo "scale=2; $bytes / 1048576" | bc)"
  elif (( bytes >= 1024 )); then
    printf "%.2f KB" "$(echo "scale=2; $bytes / 1024" | bc)"
  else
    printf "%d bytes" "$bytes"
  fi
}

total_freed=0

clean_dir() {
  local label="$1"
  local dir="$2"
  local pattern="${3:-*}"

  if [ ! -d "$dir" ]; then
    return
  fi

  local size=0
  if [ "$pattern" = "*" ]; then
    size=$(du -sk "$dir" 2>/dev/null | awk '{print $1+0}' || echo 0)
  else
    size=$(find "$dir" -name "$pattern" -print0 2>/dev/null | xargs -0 du -sk 2>/dev/null | awk '{s+=$1} END {print s+0}' || echo 0)
  fi
  size=${size:-0}
  size=$(( size * 1024 ))

  if (( size == 0 )); then
    return
  fi

  printf "  ${CYAN}%-45s${NC} %s\n" "$label" "$(bytes_to_human $size)"

  if [[ "$DRY" == "1" ]]; then
    total_freed=$(( total_freed + size ))
    return
  fi

  if [ "$pattern" = "*" ]; then
    rm -rf "$dir"/* "$dir"/.[!.]* 2>/dev/null || true
  else
    find "$dir" -name "$pattern" -delete 2>/dev/null || true
  fi

  total_freed=$(( total_freed + size ))
}

clear_clipboard() {
  echo -e "${YELLOW}[clipboard]${NC} ${BOLD}Current pasteboard${NC}"
  if [[ "$DRY" == "1" ]]; then
    echo -e "  ${DIM}[dry-run] would: printf '' | pbcopy${NC}"
  else
    printf '' | pbcopy 2>/dev/null || true
    echo -e "  ${GREEN}Cleared (empty pasteboard).${NC}"
  fi

  if [[ "$KILL_PB" == "1" ]]; then
    echo -e "  ${YELLOW}Restarting pasteboard server (pboard)…${NC}"
    if [[ "$DRY" == "1" ]]; then
      echo -e "  ${DIM}[dry-run] would: killall pboard${NC}"
    else
      killall pboard 2>/dev/null || true
      sleep 1
      echo -e "  ${GREEN}Done (apps may repopulate clipboard).${NC}"
    fi
  fi
}

clear_recent_lists() {
  echo -e "${YELLOW}[recent files]${NC} ${BOLD}Shared file list recents${NC}"
  local base globbed
  base="$HOME/Library/Application Support/com.apple.sharedfilelist"
  if [[ "$DRY" == "1" ]]; then
    shopt -s nullglob 2>/dev/null || true
    globbed=( "$base"/com.apple.LSSharedFileList.RecentDocuments.* "$base"/com.apple.LSSharedFileList.RecentHosts.* )
    shopt -u nullglob 2>/dev/null || true
    if ((${#globbed[@]})); then
      echo -e "  ${DIM}[dry-run] would remove ${#globbed[@]} recent-list file(s) under sharedfilelist${NC}"
    else
      echo -e "  ${DIM}(no matching recent list files)${NC}"
    fi
    return
  fi
  shopt -s nullglob 2>/dev/null || true
  for f in "$base"/com.apple.LSSharedFileList.RecentDocuments.* "$base"/com.apple.LSSharedFileList.RecentHosts.*; do
    [ -f "$f" ] || continue
    rm -f "$f" 2>/dev/null && echo -e "  ${GREEN}Removed${NC} $(basename "$f")"
  done
  shopt -u nullglob 2>/dev/null || true

  echo -e "  ${BOLD}Recent Places (Finder)${NC}"
  if [[ "$DRY" == "1" ]]; then
    echo -e "  ${DIM}[dry-run] would: defaults delete com.apple.finder RecentPlaces${NC}"
  else
    defaults delete com.apple.finder RecentPlaces 2>/dev/null && echo -e "  ${GREEN}RecentPlaces cleared.${NC}" || echo -e "  ${DIM}(RecentPlaces key absent — ok)${NC}"
  fi
}

# Only the well-known “Paste” clipboard manager folder (exact name).
clean_paste_app() {
  local d
  d="$HOME/Library/Application Support/Paste"
  if [ ! -d "$d" ]; then
    echo -e "  ${DIM}(Paste app support folder not present)${NC}"
    return 0
  fi
  clean_dir "Paste (clipboard manager)" "$d"
}

usage() {
  cat <<'EOF'
Privacy sweep — Safari/Chrome caches, clipboard, recent lists, Spotlight/suggestion caches (no sudo).

  Close Safari and Chrome first so caches are not locked.

Usage:
  privacysweep.sh [--dry-run] [--kill-pboard]

  --dry-run       Show sizes only (set PRIVACYSWEEP_DRY=1)
  --kill-pboard   Also restart pboard (clears in-memory pasteboard more aggressively)

Environment:
  PRIVACYSWEEP_DRY=1       same as --dry-run
  PRIVACYSWEEP_KILL_PBOARD=1   with --kill-pboard behaviour without flag
EOF
}

# --- main ---
while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY=1; shift ;;
    --kill-pboard) KILL_PB=1; shift ;;
    *) echo -e "${RED}Unknown: $1${NC}" >&2; usage >&2; exit 1 ;;
  esac
done

echo ""
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${BOLD}  Privacy sweep${NC} $([[ "$DRY" == "1" ]] && echo '(dry-run)' || true)"
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

echo -e "${YELLOW}[1/5]${NC} ${BOLD}Browser caches (Safari / Chrome)${NC}"
clean_dir "Chrome — Default Cache"           "$HOME/Library/Caches/Google/Chrome/Default/Cache"
clean_dir "Chrome — Code Cache"             "$HOME/Library/Caches/Google/Chrome/Default/Code Cache"
clean_dir "Chrome — GPUCache"               "$HOME/Library/Caches/Google/Chrome/Default/GPUCache"
clean_dir "Chrome — Media Cache"            "$HOME/Library/Caches/Google/Chrome/Default/Media Cache"
clean_dir "Safari — Caches"                 "$HOME/Library/Caches/com.apple.Safari"
clean_dir "Safari — WebKit networking"      "$HOME/Library/Caches/com.apple.WebKit.Networking"
clean_dir "Safari — WebKit webcontent"      "$HOME/Library/Caches/com.apple.WebKit.WebContent"
clean_dir "WebKit — peer connection"       "$HOME/Library/Caches/WebKit/AlternativeServices"
echo ""

echo -e "${YELLOW}[2/5]${NC} ${BOLD}Clipboard${NC}"
[[ "${PRIVACYSWEEP_KILL_PBOARD:-0}" == "1" ]] && KILL_PB=1
clear_clipboard
echo ""

echo -e "${YELLOW}[3/5]${NC} ${BOLD}Recent files & places${NC}"
clear_recent_lists
echo ""

echo -e "${YELLOW}[4/5]${NC} ${BOLD}Spotlight & suggestion caches (user)${NC}"
clean_dir "Spotlight (parsecd)"            "$HOME/Library/Caches/com.apple.parsecd"
clean_dir "Spotlight cache"                "$HOME/Library/Caches/com.apple.Spotlight"
clean_dir "Metadata / mdwrite cache"       "$HOME/Library/Caches/com.apple.metadata"
clean_dir "Siri analytics (user cache)"    "$HOME/Library/Caches/com.apple.SiriAnalytics"
clean_dir "CoreSpotlight (user cache)"     "$HOME/Library/Caches/com.apple.corespotlightd"
echo ""

echo -e "${YELLOW}[5/5]${NC} ${BOLD}Paste clipboard manager (optional)${NC}"
clean_paste_app
echo ""

echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
if [[ "$DRY" == "1" ]]; then
  echo -e "${CYAN}Dry-run total (would free ~):${NC} ${BOLD}$(bytes_to_human $total_freed)${NC}"
else
  echo -e "${GREEN}Done.${NC} Estimated freed: ${BOLD}$(bytes_to_human $total_freed)${NC}"
fi
echo -e "${DIM}Cookies & passwords were not removed — only caches and recents metadata.${NC}"
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
