#!/bin/bash
#
# "X-ray vision for your storage." — Disk Brain
#
# Finds giant files, detects duplicates (bounded SHA-256), tracks folder growth
# against a saved baseline, and points you at what's eating your disk. Read-only
# by default — optionally hands off to ncdu or tidymac.sh for action.
#

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLEANUP_SCRIPT="$SCRIPT_DIR/tidymac.sh"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/diskbrain"
BASELINE_FILE="$STATE_DIR/baseline.tsv"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# Minimum file size to report as “large” (GB).
DISKBRAIN_LARGE_GB="${DISKBRAIN_LARGE_GB:-1}"
# If set, only show large files not modified in this many days (“unused” hint).
DISKBRAIN_LARGE_MIN_DAYS="${DISKBRAIN_LARGE_MIN_DAYS:-}"

# Duplicate scan roots (space-separated). Keep narrow — full home is slow.
DISKBRAIN_DUP_ROOTS="${DISKBRAIN_DUP_ROOTS:-$HOME/Downloads $HOME/Desktop}"

usage() {
  cat <<EOF
${BOLD}Disk brain${NC} — storage intelligence (read-only unless you run cleanup)

Commands:
  ${BOLD}report${NC}          Large files + heavy folders + duplicate summary (default)
  ${BOLD}large${NC}           List files ≥ DISKBRAIN_LARGE_GB GB (under \$HOME, -xdev)
  ${BOLD}du-hot${NC}          Largest top-level folders under key paths (now)
  ${BOLD}duplicates${NC}       Same-size + SHA-256 match (Python; see env limits)
  ${BOLD}save-baseline${NC}   Record du sizes for growth compare later
  ${BOLD}growth${NC}          Compare current du to last baseline (fastest-growing)
  ${BOLD}ncdu${NC} [DIR]     Run ${BOLD}ncdu${NC} on DIR (default ~/Downloads) if installed
  ${BOLD}run-cleanup${NC}     Run ${CLEANUP_SCRIPT} if present

Environment:
  DISKBRAIN_LARGE_GB=1
  DISKBRAIN_LARGE_MIN_DAYS=90   with ${BOLD}large${NC}: only files older than N days
  DISKBRAIN_DUP_ROOTS="\$HOME/Downloads \$HOME/Desktop"
  DISKBRAIN_DUP_MIN_BYTES=1048576   (1 MiB) minimum size for duplicate scan
  DISKBRAIN_DUP_MAX_FILES=4000     max files enumerated per root for duplicates

Baseline file: $BASELINE_FILE
EOF
}

bytes_human() {
  local b=$1
  if (( b >= 1073741824 )); then printf '%.2f GB' "$(echo "scale=2; $b/1073741824" | bc)"
  elif (( b >= 1048576 )); then printf '%.2f MB' "$(echo "scale=2; $b/1048576" | bc)"
  elif (( b >= 1024 )); then printf '%.2f KB' "$(echo "scale=2; $b/1024" | bc)"
  else printf '%s B' "$b"
  fi
}

cmd_large() {
  local gb
  gb="${DISKBRAIN_LARGE_GB:-1}"
  echo -e "${BOLD}Files ≥ ${gb} GiB${NC} (under \$HOME, -xdev, first 40 hits)"
  if [[ -n "${DISKBRAIN_LARGE_MIN_DAYS:-}" ]]; then
    echo -e "${DIM}Also requiring mtime older than ${DISKBRAIN_LARGE_MIN_DAYS} days.${NC}"
  fi
  {
    if [[ -n "${DISKBRAIN_LARGE_MIN_DAYS:-}" ]]; then
      find "$HOME" -xdev -type f -size "+${gb}G" -mtime "+${DISKBRAIN_LARGE_MIN_DAYS}" 2>/dev/null
    else
      find "$HOME" -xdev -type f -size "+${gb}G" 2>/dev/null
    fi
  } | head -40 | while IFS= read -r f; do
    [ -z "$f" ] && continue
    sz=$(stat -f%z "$f" 2>/dev/null || echo 0)
    echo -e "$(bytes_human "$sz")\t$f"
  done
  echo ""
}

cmd_du_hot() {
  echo -e "${BOLD}Heaviest folders (one level deep)${NC}"
  local root d sz
  shopt -s nullglob 2>/dev/null || true
  for root in "$HOME/Downloads" "$HOME/Desktop" "$HOME/Documents" "$HOME/Library/Caches" "$HOME/Dev"; do
    [ -d "$root" ] || continue
    echo -e "${CYAN}── $root${NC}"
    du -sk "$root"/* 2>/dev/null | sort -nr | head -12 | while read -r kb path; do
      if [[ "$path" == "$root/." ]] || [[ "$(basename "$path")" == "." ]]; then
        continue
      fi
      echo -e "  $(bytes_human $((kb * 1024)))\t$path"
    done
    echo ""
  done
  shopt -u nullglob 2>/dev/null || true
}

save_baseline() {
  mkdir -p "$STATE_DIR"
  local ts line kb path
  ts=$(date +%s)
  {
    echo "# diskbrain baseline epoch=$ts"
    for path in "$HOME/Downloads" "$HOME/Desktop" "$HOME/Documents" "$HOME/Library/Caches" "$HOME/Dev" "$HOME/Movies" "$HOME/Pictures"; do
      [ -e "$path" ] || continue
      kb=$(du -sk "$path" 2>/dev/null | awk '{print $1+0}')
      echo -e "${kb}\t${path}"
    done
  } >"$BASELINE_FILE.tmp"
  mv "$BASELINE_FILE.tmp" "$BASELINE_FILE"
  echo -e "${GREEN}Wrote${NC} $BASELINE_FILE"
}

cmd_growth() {
  if [ ! -f "$BASELINE_FILE" ]; then
    echo -e "${RED}No baseline. Run:${NC} $0 save-baseline"
    exit 1
  fi
  echo -e "${BOLD}Growth since last baseline${NC} ${DIM}($BASELINE_FILE)${NC}"
  local kb_old path kb_new delta
  while IFS= read -r line; do
    [[ "$line" == \#* ]] && continue
    [[ -z "$line" ]] && continue
    [[ "$line" =~ ^[0-9] ]] || continue
    kb_old=$(echo "$line" | awk -F'	' '{print $1}')
    path=$(echo "$line" | cut -f2-)
    [ -z "$path" ] && continue
    [ ! -e "$path" ] && continue
    kb_new=$(du -sk "$path" 2>/dev/null | awk '{print $1+0}')
    delta=$((kb_new - kb_old))
    echo -e "${delta}\t${kb_old}\t${kb_new}\t${path}"
  done <"$BASELINE_FILE" | sort -nr | head -20 | while IFS=$'\t' read -r d old new p; do
    ad=$d
    (( d < 0 )) && ad=$((0 - d))
    ad_bytes=$((ad * 1024))
    echo -e "  ${BOLD}Δ $(bytes_human "$ad_bytes")${NC} $([ "$d" -lt 0 ] && echo shrink || echo grow)  →  $p"
    echo -e "     ${DIM}was $(bytes_human $((old*1024))) → now $(bytes_human $((new*1024)))${NC}"
  done
  echo ""
}

cmd_duplicates() {
  export DISKBRAIN_DUP_ROOTS="${DISKBRAIN_DUP_ROOTS:-$HOME/Downloads $HOME/Desktop}"
  export DISKBRAIN_DUP_MIN_BYTES="${DISKBRAIN_DUP_MIN_BYTES:-$((1024 * 1024))}"
  export DISKBRAIN_DUP_MAX_FILES="${DISKBRAIN_DUP_MAX_FILES:-4000}"
  echo -e "${BOLD}Duplicate candidates${NC} ${DIM}(SHA-256, same size; roots: $DISKBRAIN_DUP_ROOTS)${NC}"
  if ! command -v python3 >/dev/null 2>&1; then
    echo -e "${RED}python3 required for duplicate scan.${NC}"
    exit 1
  fi
  python3 - <<'PY'
import os, sys, hashlib, collections, stat
roots = os.environ.get("DISKBRAIN_DUP_ROOTS", "").split()
min_b = int(os.environ.get("DISKBRAIN_DUP_MIN_BYTES", 1048576))
max_f = int(os.environ.get("DISKBRAIN_DUP_MAX_FILES", 4000))
files = []
for root in roots:
    root = os.path.expanduser(root)
    if not os.path.isdir(root):
        continue
    for dirpath, dirnames, filenames in os.walk(root):
        if len(files) >= max_f:
            break
        for fn in filenames:
            if len(files) >= max_f:
                break
            fp = os.path.join(dirpath, fn)
            try:
                st = os.lstat(fp)
            except OSError:
                continue
            if not stat.S_ISREG(st.st_mode) or st.st_size < min_b:
                continue
            files.append((st.st_size, fp))
by_sz = collections.defaultdict(list)
for sz, p in files:
    by_sz[sz].append(p)
shown = 0
for sz in sorted(by_sz.keys(), reverse=True):
    plist = by_sz[sz]
    if len(plist) < 2:
        continue
    buckets = collections.defaultdict(list)
    for p in plist:
        h = hashlib.sha256()
        try:
            with open(p, "rb") as f:
                for chunk in iter(lambda: f.read(1024 * 1024), b""):
                    h.update(chunk)
        except OSError:
            continue
        buckets[h.hexdigest()].append(p)
    for digest, ps in buckets.items():
        if len(ps) < 2:
            continue
        mb = sz * len(ps) / (1024 * 1024)
        print(f"{mb:.1f} MiB total in {len(ps)} copies ({sz} bytes each)")
        for p in ps[:6]:
            print(f"    {p}")
        if len(ps) > 6:
            print(f"    … and {len(ps)-6} more")
        shown += 1
        if shown >= 25:
            sys.exit(0)
if shown == 0:
    print("(no duplicate groups found in sampled files)")
PY
  echo ""
}

cmd_ncdu() {
  local dir
  dir="${1:-$HOME/Downloads}"
  if ! command -v ncdu >/dev/null 2>&1; then
    echo -e "${RED}ncdu not installed.${NC} Try: brew install ncdu"
    exit 1
  fi
  echo -e "${CYAN}Launching ncdu…${NC} $dir"
  exec ncdu "$dir"
}

cmd_run_cleanup() {
  if [ -f "$CLEANUP_SCRIPT" ]; then
    bash "$CLEANUP_SCRIPT"
  else
    echo -e "${RED}Missing $CLEANUP_SCRIPT${NC}"
    exit 1
  fi
}

cmd_report() {
  echo ""
  echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo -e "${BOLD}  Disk brain — report${NC}"
  echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo ""
  cmd_large | head -25
  cmd_du_hot
  if [ -f "$BASELINE_FILE" ]; then
    echo -e "${BOLD}Growth (top deltas)${NC}"
    cmd_growth | head -35
  else
    echo -e "${DIM}No baseline yet — run: $0 save-baseline${NC}"
    echo ""
  fi
  cmd_duplicates | head -80
}

CMD="${1:-report}"
shift || true

case "$CMD" in
  --help|-h|help) usage; exit 0 ;;
  report) cmd_report ;;
  large) cmd_large ;;
  du-hot) echo ""; cmd_du_hot ;;
  duplicates) echo ""; cmd_duplicates ;;
  save-baseline) echo ""; save_baseline ;;
  growth) echo ""; cmd_growth ;;
  ncdu) cmd_ncdu "${1:-}" ;;
  run-cleanup) echo ""; cmd_run_cleanup ;;
  *)
    echo -e "${RED}Unknown: $CMD${NC}" >&2
    usage >&2
    exit 1
    ;;
esac
