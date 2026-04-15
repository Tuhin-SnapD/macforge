#!/bin/bash
#
# "Your Downloads folder called — it wants its dignity back." — File Sense
#
# Tidies Desktop screenshots into ~/Screenshots/YYYY-MM, sorts flat Downloads
# by file type into neat subfolders, and normalises ugly filenames on the way.
# Dry-run by default so you see the plan before anything moves.
#

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# Root for dated screenshot folders (each month: YYYY-MM)
FILESENSE_SCREENSHOT_ROOT="${FILESENSE_SCREENSHOT_ROOT:-$HOME/Screenshots}"
# Where macOS usually drops captures (add more paths space-separated if needed)
FILESENSE_SCREENSHOT_SOURCES="${FILESENSE_SCREENSHOT_SOURCES:-$HOME/Desktop}"
FILESENSE_DOWNLOADS="${FILESENSE_DOWNLOADS:-$HOME/Downloads}"

# Max filename stem length after cleaning (extension separate)
FILESENSE_NAME_MAX="${FILESENSE_NAME_MAX:-120}"

APPLY=0
RENAME_RECURSE=0
RENAME_DEPTH=1

usage() {
  cat <<'EOF'
File sense — Desktop screenshots → ~/Screenshots/YYYY-MM, Downloads by type, clean names

  status              Show what would move (dry-run counts)
  screenshots         Move Screenshot / Screen Shot / Screen Recording* from sources
  downloads           Move only loose files in ~/Downloads into type subfolders
  rename DIR          Clean filenames in DIR (default: top-level files only)
  run                 screenshots + downloads (same flags)

  --apply             Actually move/rename (default is dry-run only)
  rename [--apply] [--recursive] DIR   Flags may appear before or after DIR

Environment:
  FILESENSE_SCREENSHOT_ROOT    default ~/Screenshots
  FILESENSE_SCREENSHOT_SOURCES space-separated dirs (default ~/Desktop)
  FILESENSE_DOWNLOADS          default ~/Downloads
  FILESENSE_NAME_MAX           max chars for name stem (default 120)

Download buckets: Images, Videos, Audio, Archives, Documents, Code, Packages, Other
EOF
}

# macOS mtime → YYYY-MM
file_month_dir() {
  stat -f '%Sm' -t '%Y-%m' "$1" 2>/dev/null || date '+%Y-%m'
}

# Strip path; split last extension; return cleaned "stem.ext" (ext may be empty)
clean_filename() {
  local base="$1"
  local stem ext
  base="${base##*/}"
  if [[ "$base" == .* ]]; then
    printf '%s' "$base"
    return
  fi
  if [[ "$base" == *.* ]] && [[ "$base" != *.tar.* ]]; then
    ext="${base##*.}"
    stem="${base%.*}"
    # keep short extension as-is (single segment)
    if [[ "$ext" == *.* ]] || (( ${#ext} > 8 )); then
      stem="$base"
      ext=""
    fi
  else
    stem="$base"
    ext=""
  fi

  stem=$(printf '%s' "$stem" | sed -E \
    -e 's/[:*?"<>|\\]/-/g' \
    -e 's/[()]/-/g' \
    -e 's/[[:cntrl:]]//g' \
    -e 's/[[:space:]]+/-/g' \
    -e 's/-+/-/g' \
    -e 's/^-+|-+$//g')
  stem="${stem#.}"
  local max="${FILESENSE_NAME_MAX:-120}"
  if (( ${#stem} > max )); then
    stem="${stem:0:max}"
    stem="${stem%-}"
  fi
  if [ -z "$stem" ]; then
    stem="file"
  fi
  if [ -n "$ext" ]; then
    ext=$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9]//g')
    [ -n "$ext" ] && printf '%s.%s' "$stem" "$ext" || printf '%s' "$stem"
  else
    printf '%s' "$stem"
  fi
}

is_screenshot_name() {
  local bn="$1" low
  low=$(printf '%s' "$bn" | tr '[:upper:]' '[:lower:]')
  case "$low" in
    screenshot* | "screen shot"* | "screen recording"*) return 0 ;;
    *) return 1 ;;
  esac
}

bucket_for_file() {
  local f="$1"
  local e="${f##*.}"
  e=$(printf '%s' "$e" | tr '[:upper:]' '[:lower:]')
  case "$e" in
    png|jpg|jpeg|gif|webp|heic|heif|bmp|tif|tiff|svg|ico|raw|cr2|nef|avif)
      echo Images ;;
    mp4|mov|mkv|avi|webm|m4v|mpg|mpeg|wmv|flv|3gp)
      echo Videos ;;
    mp3|wav|flac|m4a|aac|ogg|opus|wma|aiff)
      echo Audio ;;
    zip|gz|tgz|bz2|xz|7z|rar|tar|dmg|iso|zst)
      echo Archives ;;
    pdf|doc|docx|xls|xlsx|ppt|pptx|odt|ods|odp|rtf|epub|txt|md|csv|tsv|xml|json|yaml|yml)
      echo Documents ;;
    js|jsx|ts|tsx|mjs|cjs|py|go|rs|java|class|php|rb|swift|kt|scala|sh|bash|zsh|fish|sql|r|pl)
      echo Code ;;
    pkg|mpkg)
      echo Packages ;;
    app|exe)
      echo Other ;;
    *)
      echo Other ;;
  esac
}

unique_dest() {
  local dest="$1" src="${2:-}"
  local dir base ext n try
  dir="${dest%/*}"
  base="${dest##*/}"
  if [[ "$base" == *.* ]] && [[ "$base" != *.tar.* ]]; then
    ext=".${base##*.}"
    base="${base%.*}"
  else
    ext=""
  fi
  try="$dest"
  n=2
  while [ -e "$try" ]; do
    if [ -n "$src" ] && [ "$try" -ef "$src" ]; then
      printf '%s' "$try"
      return
    fi
    try="${dir}/${base}-${n}${ext}"
    n=$((n + 1))
  done
  printf '%s' "$try"
}

log_move() {
  echo -e "  ${CYAN}→${NC} $1"
}

do_mv() {
  local src="$1" dest="$2"
  if [[ "$APPLY" != "1" ]]; then
    log_move "$dest"
    return 0
  fi
  mkdir -p "${dest%/*}" 2>/dev/null || true
  if mv "$src" "$dest" 2>/dev/null; then
    echo -e "  ${GREEN}mv${NC} $(basename "$src") → $dest"
    return 0
  fi
  echo -e "  ${RED}failed${NC} $src" >&2
  return 1
}

cmd_screenshots() {
  local src_dir f bn month dest clean
  local moved=0
  echo -e "${BOLD}Screenshots → ${FILESENSE_SCREENSHOT_ROOT}/YYYY-MM${NC}"
  for src_dir in $FILESENSE_SCREENSHOT_SOURCES; do
    [ -d "$src_dir" ] || continue
    echo -e "${DIM}Source: $src_dir${NC}"
    while IFS= read -r -d '' f; do
      bn=$(basename "$f")
      [[ "$bn" == .DS_Store ]] && continue
      is_screenshot_name "$bn" || continue
      month=$(file_month_dir "$f")
      clean=$(clean_filename "$bn")
      dest="${FILESENSE_SCREENSHOT_ROOT}/${month}/${clean}"
      dest=$(unique_dest "$dest" "$f")
      if [[ "$f" == "$dest" ]]; then
        continue
      fi
      if [[ "$f" == "${FILESENSE_SCREENSHOT_ROOT}"/* ]]; then
        continue
      fi
      do_mv "$f" "$dest"
      moved=$((moved + 1))
    done < <(find "$src_dir" -maxdepth 1 -type f -print0 2>/dev/null)
  done
  if (( moved == 0 )); then
    echo -e "  ${DIM}(none matched)${NC}"
  elif [[ "$APPLY" != "1" ]]; then
    echo -e "  ${YELLOW}Dry-run: $moved file(s). Use --apply to move.${NC}"
  fi
  echo ""
}

cmd_downloads() {
  local d="$FILESENSE_DOWNLOADS" f bn bucket clean dest parent moved=0
  echo -e "${BOLD}Downloads → type folders under${NC} $d"
  [ -d "$d" ] || {
    echo -e "  ${RED}Not a directory: $d${NC}"
    return 1
  }
  while IFS= read -r -d '' f; do
    bn=$(basename "$f")
    [[ "$bn" == .DS_Store ]] && continue
    [[ "$bn" == .localized ]] && continue
    parent=$(dirname "$f")
    if [[ "$parent" != "$d" ]]; then
      continue
    fi
    bucket=$(bucket_for_file "$f")
    clean=$(clean_filename "$bn")
    dest="${d}/${bucket}/${clean}"
    dest=$(unique_dest "$dest" "$f")
    if [[ "$f" == "$dest" ]]; then
      continue
    fi
    do_mv "$f" "$dest"
    moved=$((moved + 1))
  done < <(find "$d" -maxdepth 1 -type f -print0 2>/dev/null)
  if (( moved == 0 )); then
    echo -e "  ${DIM}(no loose files to sort)${NC}"
  elif [[ "$APPLY" != "1" ]]; then
    echo -e "  ${YELLOW}Dry-run: $moved file(s). Use --apply to move.${NC}"
  fi
  echo ""
}

cmd_rename() {
  local dir="$1" maxd="$RENAME_DEPTH" f bn new base dest
  local changed=0
  echo -e "${BOLD}Clean names${NC} in $dir (depth $maxd)"
  [ -d "$dir" ] || {
    echo -e "  ${RED}Not a directory: $dir${NC}"
    return 1
  }
  if [[ "$RENAME_RECURSE" == "1" ]]; then
    while IFS= read -r -d '' f; do
      bn=$(basename "$f")
      [[ "$bn" == .* ]] && continue
      new=$(clean_filename "$bn")
      [[ "$bn" == "$new" ]] && continue
      base="${f%/*}/$new"
      dest=$(unique_dest "$base" "$f")
      if [[ "$f" == "$dest" ]]; then
        continue
      fi
      if [[ "$APPLY" != "1" ]]; then
        echo -e "  ${DIM}$bn${NC} → ${CYAN}$(basename "$dest")${NC}"
        changed=$((changed + 1))
        continue
      fi
      if mv "$f" "$dest" 2>/dev/null; then
        echo -e "  ${GREEN}ren${NC} $bn → $(basename "$dest")"
        changed=$((changed + 1))
      else
        echo -e "  ${RED}fail${NC} $bn" >&2
      fi
    done < <(find "$dir" -type f -print0 2>/dev/null)
  else
    while IFS= read -r -d '' f; do
      bn=$(basename "$f")
      [[ "$bn" == .* ]] && continue
      new=$(clean_filename "$bn")
      [[ "$bn" == "$new" ]] && continue
      base="${f%/*}/$new"
      dest=$(unique_dest "$base" "$f")
      if [[ "$f" == "$dest" ]]; then
        continue
      fi
      if [[ "$APPLY" != "1" ]]; then
        echo -e "  ${DIM}$bn${NC} → ${CYAN}$(basename "$dest")${NC}"
        changed=$((changed + 1))
        continue
      fi
      if mv "$f" "$dest" 2>/dev/null; then
        echo -e "  ${GREEN}ren${NC} $bn → $(basename "$dest")"
        changed=$((changed + 1))
      else
        echo -e "  ${RED}fail${NC} $bn" >&2
      fi
    done < <(find "$dir" -maxdepth "$maxd" -mindepth "$maxd" -type f -print0 2>/dev/null)
  fi
  if (( changed == 0 )); then
    echo -e "  ${DIM}(nothing to rename)${NC}"
  elif [[ "$APPLY" != "1" ]]; then
    echo -e "  ${YELLOW}Dry-run: $changed rename(s). Use --apply.${NC}"
  fi
  echo ""
}

cmd_status() {
  APPLY=0
  echo -e "${BOLD}File sense — status (dry-run)${NC}\n"
  cmd_screenshots
  cmd_downloads
}

# --- main ---
cmd="${1:-status}"
if [ $# -ge 1 ]; then
  shift
fi

APPLY=0
RENAME_RECURSE=0

case "$cmd" in
  --help|-h|help)
    usage
    ;;
  status|"")
    cmd_status
    ;;
  screenshots)
    while [ $# -gt 0 ]; do
      case "$1" in
        --apply) APPLY=1; shift ;;
        *) echo -e "${RED}Unknown option: $1${NC}" >&2; exit 1 ;;
      esac
    done
    cmd_screenshots
    ;;
  downloads)
    while [ $# -gt 0 ]; do
      case "$1" in
        --apply) APPLY=1; shift ;;
        *) echo -e "${RED}Unknown option: $1${NC}" >&2; exit 1 ;;
      esac
    done
    cmd_downloads
    ;;
  run)
    while [ $# -gt 0 ]; do
      case "$1" in
        --apply) APPLY=1; shift ;;
        *) echo -e "${RED}Unknown option: $1${NC}" >&2; exit 1 ;;
      esac
    done
    echo -e "${BOLD}File sense — run${NC}\n"
    cmd_screenshots
    cmd_downloads
    ;;
  rename)
    dir=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --apply) APPLY=1; shift ;;
        --recursive) RENAME_RECURSE=1; shift ;;
        -*)
          echo -e "${RED}Unknown option: $1${NC}" >&2
          exit 1
          ;;
        *)
          if [ -n "$dir" ]; then
            echo -e "${RED}rename: only one directory allowed (extra: $1)${NC}" >&2
            exit 1
          fi
          dir="$1"
          shift
          ;;
      esac
    done
    if [ -z "${dir:-}" ]; then
      echo -e "${RED}rename: directory argument required${NC}" >&2
      usage >&2
      exit 1
    fi
    cmd_rename "$dir"
    ;;
  *)
    echo -e "${RED}Unknown command: $cmd${NC}" >&2
    usage >&2
    exit 1
    ;;
esac
