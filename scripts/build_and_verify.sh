#!/bin/bash
# Builds Prisim for the Simulator, captures verification screenshots
# (top bar / bottom bar × light / dark, plus the tab overview), then builds the
# unsigned Release IPA at build/verify/Prisim.ipa (never on the Desktop: ~/Desktop/Prisim.ipa is the published one).
#
# Usage:  bash scripts/build_and_verify.sh
# Output: build/verify/*.png, build/verify/*.log, build/verify/Prisim.ipa

set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
UDID="AA2D6322-BFEF-44B3-B52A-C0278E998271"
BUNDLE_ID="com.alzaden.prisim"
OUT="$PROJECT_DIR/build/verify"
IPA="$OUT/Prisim.ipa"

cd "$PROJECT_DIR"
mkdir -p "$OUT"
rm -f "$OUT"/*.png "$OUT"/status.txt

status() { echo "$1" | tee -a "$OUT/status.txt"; }

# 1. Simulator build -----------------------------------------------------------
status "== Simulator build"
if ! xcodebuild -project Prisim.xcodeproj -scheme Prisim -configuration Release \
      -sdk iphonesimulator -destination "id=$UDID" \
      -derivedDataPath build/SimDerivedData build > "$OUT/sim_build.log" 2>&1; then
  grep -E "error:|warning: .*(deprecated|unavailable)" "$OUT/sim_build.log" | head -60 > "$OUT/sim_errors.txt"
  status "SIM BUILD FAILED - see build/verify/sim_errors.txt"
  exit 1
fi
grep -E "warning:" "$OUT/sim_build.log" | sort -u | head -80 > "$OUT/sim_warnings.txt"
status "Simulator build OK"

# 2. Install + screenshots -----------------------------------------------------
open -a "Simulator" 2>/dev/null || open -a "Device Hub" 2>/dev/null || true
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b > /dev/null
xcrun simctl install "$UDID" build/SimDerivedData/Build/Products/Release-iphonesimulator/Prisim.app

shoot() { # layout(top|bottom) appearance(light|dark) [extra launch args...]
  local layout="$1" look="$2"; shift 2
  local bottom=false; [ "$layout" = "bottom" ] && bottom=true
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  sleep 1
  xcrun simctl ui "$UDID" appearance "$look"
  # `simctl spawn defaults write` doesn't reach the app's sandboxed preferences, so pass the setting
  # as a launch argument. Use plist booleans: @AppStorage(Bool) ignores the string "YES" from `-key YES`.
  # The app defaults to Dark; `-ag_appearance system` lets the simulator's light/dark setting drive the shot.
  xcrun simctl launch "$UDID" "$BUNDLE_ID" -ag_bottomBarEnabled "$([ "$bottom" = true ] && echo "<true/>" || echo "<false/>")" \
    -ag_appearance system "$@" > /dev/null
  sleep "${SHOT_DELAY:-9}"
  local name="${layout}_${look}"
  [ -n "${SHOT_NAME:-}" ] && name="${name}_${SHOT_NAME}" || { [ $# -gt 0 ] && name="${name}_tabs"; }
  xcrun simctl io "$UDID" screenshot "$OUT/$name.png" > /dev/null 2>&1
  status "screenshot $name.png"
}

SHOT_DELAY=15 shoot top light   # first launch compiles the filter lists (~10 s; cached afterwards)
shoot top dark
shoot bottom light
shoot bottom dark
shoot bottom light -AGOpenTabSwitcher YES
shoot top dark -AGOpenTabSwitcher YES
# Bottom bar over full-height web apps: 100dvh / position:fixed;bottom:0 content must end above the bar.
SHOT_NAME=krillion SHOT_DELAY=14 shoot bottom light -AGOpenURL "https://krillion.io"
SHOT_NAME=google SHOT_DELAY=12 shoot bottom dark -AGOpenURL "https://www.google.com"
# Sparkle AI center + Settings tabs, in both appearances.
for look in light dark; do
  SHOT_NAME=sparkle shoot bottom "$look" -AGOpenAgentDrawer YES -AGSparkleDemoChat YES
  SHOT_NAME=sparkle_winter shoot bottom "$look" -AGOpenAgentDrawer YES -AGSparkleDemoChat YES -mayo_themePreset winter
  for tab in customization ai privacy; do
    SHOT_NAME="settings_$tab" shoot top "$look" -AGOpenSettingsTab "$tab"
  done
done
# Warm relaunch in light mode, to compare against the cold first launch above.
cp "$OUT/top_light.png" "$OUT/top_light_cold.png"
shoot top light

xcrun simctl ui "$UDID" appearance light
xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true

# 3. Unsigned device IPA -------------------------------------------------------
status "== Device (IPA) build"
if ! xcodebuild -project Prisim.xcodeproj -scheme Prisim -configuration Release \
      -sdk iphoneos -derivedDataPath build/DerivedData \
      CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build > "$OUT/ipa_build.log" 2>&1; then
  grep -E "error:" "$OUT/ipa_build.log" | head -60 > "$OUT/ipa_errors.txt"
  status "IPA BUILD FAILED - see build/verify/ipa_errors.txt"
  exit 1
fi
rm -rf build/Payload "$IPA"
mkdir -p build/Payload
cp -R build/DerivedData/Build/Products/Release-iphoneos/Prisim.app build/Payload/
(cd build && zip -qry "$IPA" Payload)
status "IPA written: $IPA ($(du -h "$IPA" | cut -f1))"
status "DONE"
