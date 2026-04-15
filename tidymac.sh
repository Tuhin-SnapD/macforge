#!/bin/bash
#
# "Marie Kondo for your Mac." — TidyMac
#
# Sweeps user caches, logs, Homebrew leftovers, Xcode derived data, npm/pip
# stores, and other space hogs. Supports --dry-run to preview what would be
# cleaned. No sudo needed for user-level paths.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

DRY_RUN=0

usage() {
  cat <<'EOF'
"Marie Kondo for your Mac." — TidyMac

Usage:
  tidymac.sh              Run cleanup (actually deletes files)
  tidymac.sh --dry-run    Preview what would be cleaned (no deletions)
  tidymac.sh --help       Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo -e "${RED}Unknown: $1${NC}" >&2; usage >&2; exit 1 ;;
  esac
done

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

  if [[ "$DRY_RUN" != "1" ]]; then
    if [ "$pattern" = "*" ]; then
      rm -rf "$dir"/* "$dir"/.[!.]* 2>/dev/null || true
    else
      find "$dir" -name "$pattern" -delete 2>/dev/null || true
    fi
  fi

  total_freed=$(( total_freed + size ))
}

clean_files_older_than() {
  local label="$1"
  local dir="$2"
  local days="$3"

  if [ ! -d "$dir" ]; then
    return
  fi

  local size=0
  size=$(find "$dir" -maxdepth 1 -type f -mtime +"$days" -print0 2>/dev/null | xargs -0 du -sk 2>/dev/null | awk '{s+=$1} END {print s+0}' || echo 0)
  size=${size:-0}
  size=$(( size * 1024 ))

  if (( size == 0 )); then
    return
  fi

  printf "  ${CYAN}%-45s${NC} %s\n" "$label" "$(bytes_to_human $size)"
  if [[ "$DRY_RUN" != "1" ]]; then
    find "$dir" -maxdepth 1 -type f -mtime +"$days" -delete 2>/dev/null || true
  fi
  total_freed=$(( total_freed + size ))
}

echo ""
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
if [[ "$DRY_RUN" == "1" ]]; then
  echo -e "${BOLD}  Mac Cleanup — ${YELLOW}DRY RUN${NC}${BOLD} (No Sudo)${NC}"
else
  echo -e "${BOLD}  Mac Cleanup — Free Memory & Disk Space (No Sudo)${NC}"
fi
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

disk_before=$(df -k / | tail -1 | awk '{print $4}')

# ── 1. Purge inactive RAM ──────────────────────────────────────────────

echo -e "${YELLOW}[1/9]${NC} ${BOLD}Purging inactive memory...${NC}"
if [[ "$DRY_RUN" == "1" ]]; then
  echo -e "  ${DIM}[dry-run] would run: purge${NC}"
else
  memory_before=$(vm_stat | awk '/Pages free/ {print $3}' | tr -d '.')
  purge 2>/dev/null || true
  memory_after=$(vm_stat | awk '/Pages free/ {print $3}' | tr -d '.')
  mem_freed=$(( (memory_after - memory_before) * 4096 ))
  if (( mem_freed > 0 )); then
    echo -e "  ${GREEN}Freed $(bytes_to_human $mem_freed) of RAM${NC}"
  else
    echo -e "  ${DIM}Memory already optimized${NC}"
  fi
fi
echo ""

# ── 2. User caches ─────────────────────────────────────────────────────

echo -e "${YELLOW}[2/9]${NC} ${BOLD}Cleaning user caches...${NC}"
clean_dir "Browser caches (Chrome)"       "$HOME/Library/Caches/Google/Chrome/Default/Cache"
clean_dir "Browser caches (Chrome Media)"  "$HOME/Library/Caches/Google/Chrome/Default/Media Cache"
clean_dir "Browser caches (Firefox)"       "$HOME/Library/Caches/Firefox"
clean_dir "Browser caches (Edge)"          "$HOME/Library/Caches/Microsoft Edge"
clean_dir "Browser caches (Arc)"           "$HOME/Library/Caches/company.thebrowser.Browser"
clean_dir "Safari caches"                  "$HOME/Library/Caches/com.apple.Safari"
clean_dir "Spotify cache"                  "$HOME/Library/Caches/com.spotify.client"
clean_dir "Slack cache"                    "$HOME/Library/Caches/com.tinyspeck.slackmacgap"
clean_dir "Discord cache"                  "$HOME/Library/Caches/com.hnc.Discord"
clean_dir "VS Code cache"                  "$HOME/Library/Caches/com.microsoft.VSCode"
clean_dir "Cursor cache"                   "$HOME/Library/Caches/com.todesktop.230313mzl4w4u92"
clean_dir "Teams cache"                    "$HOME/Library/Caches/com.microsoft.teams2"
clean_dir "Zoom cache"                     "$HOME/Library/Caches/us.zoom.xos"
clean_dir "pip cache"                      "$HOME/Library/Caches/pip"
clean_dir "Homebrew cache"                 "$HOME/Library/Caches/Homebrew"
clean_dir "CocoaPods cache"               "$HOME/Library/Caches/CocoaPods"
clean_dir "Yarn cache"                     "$HOME/Library/Caches/Yarn"
clean_dir "TypeScript cache (tsbuildinfo)" "$HOME" "*.tsbuildinfo"
echo ""

# ── 3. System & Apple caches (user-level) ──────────────────────────────

echo -e "${YELLOW}[3/9]${NC} ${BOLD}Cleaning Apple & system caches (user-level)...${NC}"
clean_dir "CloudKit caches"               "$HOME/Library/Caches/CloudKit"
clean_dir "Apple CacheDelete"             "$HOME/Library/Caches/com.apple.cache_delete"
clean_dir "Metadata spotlight index"      "$HOME/Library/Caches/com.apple.metadata"
echo ""

# ── 4. Logs ─────────────────────────────────────────────────────────────

echo -e "${YELLOW}[4/9]${NC} ${BOLD}Cleaning old logs...${NC}"
clean_files_older_than "User logs (>7 days)"      "$HOME/Library/Logs" 7
clean_dir "Homebrew logs"                          "$HOME/Library/Logs/Homebrew"
clean_dir "DiagnosticReports"                      "$HOME/Library/Logs/DiagnosticReports"
clean_dir "CoreSimulator logs"                     "$HOME/Library/Logs/CoreSimulator"
echo ""

# ── 5. Trash ────────────────────────────────────────────────────────────

echo -e "${YELLOW}[5/9]${NC} ${BOLD}Emptying Trash...${NC}"
trash_size=$(du -sk "$HOME/.Trash" 2>/dev/null | awk '{print $1+0}' || echo 0)
trash_size=${trash_size:-0}
trash_size=$(( trash_size * 1024 ))
if (( trash_size > 0 )); then
  printf "  ${CYAN}%-45s${NC} %s\n" "Trash" "$(bytes_to_human $trash_size)"
  if [[ "$DRY_RUN" != "1" ]]; then
    rm -rf "$HOME/.Trash"/* "$HOME/.Trash"/.[!.]* 2>/dev/null || true
  fi
  total_freed=$(( total_freed + trash_size ))
else
  echo -e "  ${DIM}Trash is empty${NC}"
fi
echo ""

# ── 6. Developer junk ──────────────────────────────────────────────────

echo -e "${YELLOW}[6/9]${NC} ${BOLD}Cleaning developer artifacts...${NC}"
clean_dir "Xcode DerivedData"             "$HOME/Library/Developer/Xcode/DerivedData"
clean_dir "Xcode Archives"                "$HOME/Library/Developer/Xcode/Archives"
clean_dir "Xcode iOS DeviceSupport"       "$HOME/Library/Developer/Xcode/iOS DeviceSupport"
clean_dir "Xcode watchOS DeviceSupport"   "$HOME/Library/Developer/Xcode/watchOS DeviceSupport"
clean_dir "CoreSimulator devices"         "$HOME/Library/Developer/CoreSimulator/Devices"
clean_dir "CoreSimulator caches"          "$HOME/Library/Developer/CoreSimulator/Caches"
clean_dir "Gradle cache"                  "$HOME/.gradle/caches"
clean_dir "Maven cache"                   "$HOME/.m2/repository"
clean_dir "npm cache"                     "$HOME/.npm/_cacache"
clean_dir "pnpm store"                    "$HOME/Library/pnpm/store"
clean_dir "Cargo registry cache"          "$HOME/.cargo/registry/cache"
echo ""

# ── 7. Miscellaneous junk ──────────────────────────────────────────────

echo -e "${YELLOW}[7/9]${NC} ${BOLD}Cleaning miscellaneous junk...${NC}"

ds_count=$(find "$HOME" -maxdepth 5 -name ".DS_Store" -type f 2>/dev/null | wc -l | tr -d ' ' || echo 0)
ds_count=${ds_count:-0}
if (( ds_count > 0 )); then
  ds_bytes=$(( ds_count * 8192 ))
  printf "  ${CYAN}%-45s${NC} %s (%d files)\n" ".DS_Store files" "$(bytes_to_human $ds_bytes)" "$ds_count"
  if [[ "$DRY_RUN" != "1" ]]; then
    find "$HOME" -maxdepth 5 -name ".DS_Store" -type f -delete 2>/dev/null || true
  fi
  total_freed=$(( total_freed + ds_bytes ))
fi

clean_dir "macOS thumbnail caches"        "$HOME" ".Spotlight-V100" 2>/dev/null || true

thumb_size=0
while IFS= read -r -d '' f; do
  s=$(du -sk "$f" 2>/dev/null | awk '{print $1+0}' || echo 0)
  thumb_size=$(( thumb_size + ${s:-0} ))
  if [[ "$DRY_RUN" != "1" ]]; then
    rm -rf "$f" 2>/dev/null || true
  fi
done < <(find "$HOME" -maxdepth 4 -name "__MACOSX" -type d -print0 2>/dev/null)
if (( thumb_size > 0 )); then
  printf "  ${CYAN}%-45s${NC} %s\n" "__MACOSX folders" "$(bytes_to_human $(( thumb_size * 1024 )))"
  total_freed=$(( total_freed + thumb_size * 1024 ))
fi

clean_dir "Adobe cache"                   "$HOME/Library/Caches/Adobe"
clean_dir "Google crash reports"          "$HOME/Library/Application Support/Google/Chrome/Crash Reports"
clean_dir "Crashpad (Electron apps)"      "$HOME/Library/Application Support/Crashpad"
echo ""

# ── 8. Old downloads (optional) ────────────────────────────────────────

echo -e "${YELLOW}[8/9]${NC} ${BOLD}Checking old downloads...${NC}"
old_downloads=$(find "$HOME/Downloads" -maxdepth 1 -type f -mtime +90 2>/dev/null | wc -l | tr -d ' ' || echo 0)
old_downloads=${old_downloads:-0}
if (( old_downloads > 0 )); then
  old_size=$(find "$HOME/Downloads" -maxdepth 1 -type f -mtime +90 -print0 2>/dev/null | xargs -0 du -sk 2>/dev/null | awk '{s+=$1} END {print s+0}' || echo 0)
  old_size=${old_size:-0}
  echo -e "  ${DIM}Found ${old_downloads} files older than 90 days ($(bytes_to_human $(( old_size * 1024 ))))${NC}"
  echo -e "  ${DIM}Run to clean: find ~/Downloads -maxdepth 1 -type f -mtime +90 -delete${NC}"
else
  echo -e "  ${DIM}No old downloads found${NC}"
fi
echo ""

# ── 9. Flush DNS cache ─────────────────────────────────────────────────

echo -e "${YELLOW}[9/9]${NC} ${BOLD}Flushing DNS cache...${NC}"
if [[ "$DRY_RUN" == "1" ]]; then
  echo -e "  ${DIM}[dry-run] would flush DNS cache${NC}"
else
  dscacheutil -flushcache 2>/dev/null || true
  echo -e "  ${GREEN}DNS cache flushed${NC}"
fi
echo ""

# ── Summary ─────────────────────────────────────────────────────────────

disk_after=$(df -k / | tail -1 | awk '{print $4}')
actual_freed=$(( (disk_after - disk_before) * 1024 ))
if (( actual_freed < 0 )); then
  actual_freed=0
fi

echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
if [[ "$DRY_RUN" == "1" ]]; then
  echo -e "${YELLOW}${BOLD}  Dry-run complete — nothing was deleted.${NC}"
  echo ""
  echo -e "  Would free (est):  ${BOLD}$(bytes_to_human $total_freed)${NC}"
else
  echo -e "${GREEN}${BOLD}  Cleanup complete!${NC}"
  echo ""
  echo -e "  Estimated freed:   ${BOLD}$(bytes_to_human $total_freed)${NC}"
  echo -e "  Actual disk freed: ${BOLD}$(bytes_to_human $actual_freed)${NC}"
fi
disk_avail=$(df -h / | tail -1 | awk '{print $4}')
echo -e "  Disk available:    ${BOLD}${disk_avail}B${NC}"
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
