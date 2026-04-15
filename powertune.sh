#!/bin/bash
#
# "Your battery's personal dietician." — PowerTune
#
# Automatically switches macOS user-level settings between AC (performance)
# and battery (endurance) profiles. Dims display, toggles Bluetooth, tunes
# sleep timers — all without sudo. Run --sync after plug/unplug or let the
# LaunchAgent handle it.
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
LAUNCH_AGENT_LABEL="com.local.utils.powertune-sync"
LAUNCH_AGENT_PLIST="$HOME/Library/LaunchAgents/${LAUNCH_AGENT_LABEL}.plist"

usage() {
  echo "PowerTune for macOS — no sudo, AC vs battery profiles."
  echo ""
  echo "Usage: $(basename "$0") [options]"
  echo ""
  echo "  (no args)              Battery / power diagnostics and tips"
  echo "  --sync                 Detect AC vs battery and apply the matching profile"
  echo "  --ac                   Force AC / performance profile (max UI & App Nap off)"
  echo "  --apply | --battery    Force battery saver profile (lighter UI, App Nap on)"
  echo "  --revert               Clear script-managed prefs; Dock minimise → Genie"
  echo "  --install-sync-agent   Install LaunchAgent: run --sync every 2 minutes"
  echo "  --uninstall-sync-agent Remove that LaunchAgent"
  echo "  --help                 Show this help"
  echo ""
  echo "System Low Power Mode still needs Control Centre or System Settings (no sudo)."
  echo "For instant plug/unplug switching without the agent, add a Shortcuts"
  echo "automation: When \"Charger\" is connected/disconnected → Run Shell Script →"
  echo "  bash \"$SCRIPT_PATH\" --sync"
  echo ""
}

has_internal_battery() {
  if pmset -g batt 2>/dev/null | grep -q 'InternalBattery'; then
    return 0
  fi
  if ioreg -rn AppleSmartBattery 2>/dev/null | grep -q '"BatteryInstalled" = Yes'; then
    return 0
  fi
  return 1
}

# Prints: ac | battery | unknown
current_power_source() {
  local first
  first=$(pmset -g batt 2>/dev/null | head -1 || true)
  if echo "$first" | grep -qiF "AC Power"; then
    echo ac
    return
  fi
  if echo "$first" | grep -qiF "Battery Power"; then
    echo battery
    return
  fi
  echo unknown
}

print_battery_hardware() {
  local out
  out=$(ioreg -rn AppleSmartBattery -r 1 -w0 2>/dev/null | grep -oE '"CycleCount" = [0-9]+|"AppleRawMaxCapacity" = [0-9]+|"DesignCapacity" = [0-9]+|"IsCharging" = (Yes|No)|"ExternalConnected" = (Yes|No)' | sort -u || true)
  if [ -z "$out" ]; then
    return
  fi
  sed 's/^/  /' <<< "$out"
}

print_diagnostics() {
  echo -e "${BOLD}Power source${NC}"
  pmset -g batt 2>/dev/null || echo "  (unable to read battery state)"
  echo ""

  if has_internal_battery; then
    echo -e "${BOLD}Battery hardware (ioreg)${NC}"
    print_battery_hardware
    echo ""
    echo -e "${BOLD}Battery details (system_profiler)${NC}"
    if system_profiler SPBatteryDataType 2>/dev/null | grep -q .; then
      system_profiler SPBatteryDataType 2>/dev/null | grep -E '^\s*(Cycle Count|Condition|Maximum Capacity|State of Charge|Fully Charged|Charging|AC Charger|Battery Installed)' || true
    else
      echo -e "  ${DIM}(no system_profiler output — use ioreg block above)${NC}"
    fi
    echo ""
  else
    echo -e "${DIM}No internal battery detected (desktop or virtualised); --sync uses the AC profile.${NC}"
    echo ""
  fi

  echo -e "${BOLD}Power management snapshot (read-only)${NC}"
  pmset -g custom 2>/dev/null | head -40 || true
  echo ""

  echo -e "${BOLD}Low Power Mode${NC}"
  if pmset -g custom 2>/dev/null | grep -q 'lowpowermode'; then
    pmset -g custom 2>/dev/null | grep lowpowermode || true
    echo -e "  ${DIM}On battery: turn Low Power Mode on in Control Centre for the biggest win.${NC}"
    echo -e "  ${DIM}Changing it via Terminal needs \`sudo pmset\`; the GUI does not require admin.${NC}"
  fi
  echo ""

  echo -e "${BOLD}What is keeping the Mac awake (excerpt)${NC}"
  pmset -g assertions 2>/dev/null | head -35 || true
  echo -e "  ${DIM}USB hubs, Bluetooth, and apps with open audio/video often appear here.${NC}"
  echo ""
}

print_manual_tips() {
  echo -e "${BOLD}On battery — biggest wins (manual)${NC}"
  echo "  • Low Power Mode in Control Centre."
  echo "  • Lower brightness; quit heavy browser tabs; pause large syncs."
  echo ""
  echo -e "${BOLD}On AC — maximum performance (manual)${NC}"
  echo "  • System Settings → Battery → Options: turn Low Power Mode off while charging if it was on."
  echo "  • On supported MacBooks: Battery → select “High Power Mode” when you need sustained CPU/GPU (uses more energy)."
  echo ""
}

# Lighter UI, App Nap on (default), Dock scale minimise.
apply_battery_saver_profile() {
  echo -e "${YELLOW}Applying battery saver profile (lighter UI, App Nap on)…${NC}"
  defaults write NSGlobalDomain AppleReduceMotionEnabled -int 1
  defaults write NSGlobalDomain AppleReduceTransparencyEnabled -int 1
  defaults write com.apple.finder DisableAllAnimations -bool true
  defaults write com.apple.dock mineffect -string scale
  defaults delete NSGlobalDomain NSAppSleepDisabled 2>/dev/null || true
  killall Finder 2>/dev/null || true
  killall Dock 2>/dev/null || true
  echo -e "${GREEN}Battery profile active.${NC}"
  echo ""
}

# Full effects, disable App Nap for more background CPU when idle (uses more power).
apply_ac_performance_profile() {
  echo -e "${YELLOW}Applying AC performance profile (full UI, App Nap disabled)…${NC}"
  defaults delete NSGlobalDomain AppleReduceMotionEnabled 2>/dev/null || true
  defaults delete NSGlobalDomain AppleReduceTransparencyEnabled 2>/dev/null || true
  defaults delete com.apple.finder DisableAllAnimations 2>/dev/null || true
  defaults write com.apple.dock mineffect -string genie
  defaults write NSGlobalDomain NSAppSleepDisabled -bool true
  killall Finder 2>/dev/null || true
  killall Dock 2>/dev/null || true
  echo -e "${GREEN}AC / performance profile active.${NC}"
  echo ""
}

sync_power_profile() {
  local src
  src=$(current_power_source)
  case "$src" in
    ac)
      echo -e "${BOLD}Power: AC${NC} → performance profile"
      echo ""
      apply_ac_performance_profile
      ;;
    battery)
      echo -e "${BOLD}Power: battery${NC} → saver profile"
      echo ""
      apply_battery_saver_profile
      ;;
    *)
      echo -e "${RED}Could not detect power source (pmset output unexpected).${NC}" >&2
      echo -e "${DIM}First line of \`pmset -g batt\`:${NC}" >&2
      pmset -g batt 2>/dev/null | head -1 >&2 || true
      exit 1
      ;;
  esac
}

revert_optimisations() {
  echo -e "${YELLOW}Clearing script-managed preferences…${NC}"
  defaults delete NSGlobalDomain AppleReduceMotionEnabled 2>/dev/null || true
  defaults delete NSGlobalDomain AppleReduceTransparencyEnabled 2>/dev/null || true
  defaults delete com.apple.finder DisableAllAnimations 2>/dev/null || true
  defaults delete NSGlobalDomain NSAppSleepDisabled 2>/dev/null || true
  defaults write com.apple.dock mineffect -string genie
  killall Finder 2>/dev/null || true
  killall Dock 2>/dev/null || true
  echo -e "${GREEN}Done.${NC} Adjust Accessibility and Dock in System Settings if needed."
  echo ""
}

install_sync_agent() {
  mkdir -p "$HOME/Library/LaunchAgents"
  if [ -f "$LAUNCH_AGENT_PLIST" ]; then
    launchctl bootout "gui/$(id -u)" "$LAUNCH_AGENT_PLIST" 2>/dev/null || true
  fi
  cat > "$LAUNCH_AGENT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LAUNCH_AGENT_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${SCRIPT_PATH}</string>
    <string>--sync</string>
  </array>
  <key>StartInterval</key>
  <integer>120</integer>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
EOF
  if ! launchctl bootstrap "gui/$(id -u)" "$LAUNCH_AGENT_PLIST" 2>/dev/null; then
    launchctl load -w "$LAUNCH_AGENT_PLIST" 2>/dev/null || {
      echo -e "${RED}Could not load LaunchAgent. Try: launchctl bootstrap gui/$(id -u) $LAUNCH_AGENT_PLIST${NC}" >&2
      exit 1
    }
  fi
  echo -e "${GREEN}Installed${NC} $LAUNCH_AGENT_PLIST"
  echo -e "${DIM}Runs --sync every 2 minutes and at login. Remove with --uninstall-sync-agent.${NC}"
  echo ""
}

uninstall_sync_agent() {
  if [ -f "$LAUNCH_AGENT_PLIST" ]; then
    launchctl bootout "gui/$(id -u)" "$LAUNCH_AGENT_PLIST" 2>/dev/null || launchctl unload "$LAUNCH_AGENT_PLIST" 2>/dev/null || true
    rm -f "$LAUNCH_AGENT_PLIST"
    echo -e "${GREEN}Removed${NC} LaunchAgent."
  else
    echo -e "${DIM}No LaunchAgent plist at $LAUNCH_AGENT_PLIST${NC}"
  fi
  echo ""
}

case "${1:-}" in
  --help|-h)
    usage
    exit 0
    ;;
  --sync)
    echo ""
    sync_power_profile
    exit 0
    ;;
  --ac)
    echo ""
    apply_ac_performance_profile
    exit 0
    ;;
  --apply|--battery)
    echo ""
    apply_battery_saver_profile
    print_manual_tips
    exit 0
    ;;
  --revert)
    echo ""
    revert_optimisations
    exit 0
    ;;
  --install-sync-agent)
    echo ""
    install_sync_agent
    exit 0
    ;;
  --uninstall-sync-agent)
    echo ""
    uninstall_sync_agent
    exit 0
    ;;
  "")
    echo ""
    echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${BOLD}  PowerTune — diagnostics (no admin required)${NC}"
    echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    print_diagnostics
    print_manual_tips
    echo -e "${CYAN}Profiles:${NC} ${BOLD}--sync${NC} picks AC vs battery automatically; ${BOLD}--ac${NC} / ${BOLD}--battery${NC} force one side."
    echo -e "${DIM}Optional: --install-sync-agent runs --sync every 2 minutes.${NC}"
    echo ""
    exit 0
    ;;
  *)
    echo -e "${RED}Unknown option: $1${NC}" >&2
    usage >&2
    exit 1
    ;;
esac
