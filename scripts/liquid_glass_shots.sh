#!/bin/bash
# Liquid Glass verification screenshots (Debug build in build/LGDerivedData).
# Usage: bash scripts/liquid_glass_shots.sh [name-filter]
set -uo pipefail
UDID="AA2D6322-BFEF-44B3-B52A-C0278E998271"
BUNDLE_ID="com.alzaden.prisim"
DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$DIR/build/lg_shots"
APP="$DIR/build/LGDerivedData/Build/Products/Debug-iphonesimulator/Prisim.app"
FILTER="${1:-}"
mkdir -p "$OUT"
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b > /dev/null
xcrun simctl install "$UDID" "$APP"

shot() { # name look delay [launch args...]
  local name="$1" look="$2" delay="$3"; shift 3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  sleep 1
  xcrun simctl ui "$UDID" appearance "$look"
  xcrun simctl launch "$UDID" "$BUNDLE_ID" -ag_bottomBarEnabled "<true/>" -ag_appearance system "$@" > /dev/null
  sleep "$delay"
  xcrun simctl io "$UDID" screenshot "$OUT/${name}_${look}.png" > /dev/null 2>&1
  echo "shot ${name}_${look}"
}

for look in light dark; do
  shot home "$look" 8 -ag_startupBehavior favorites
  shot bar "$look" 12 -AGOpenURL "https://en.wikipedia.org/wiki/Liquid"
  shot minimized "$look" 16 -AGOpenURL "https://en.wikipedia.org/wiki/Liquid" -AGCollapseBars YES
  shot tabs "$look" 12 -AGOpenTabSwitcher YES
  shot editing "$look" 8 -ag_startupBehavior favorites -AGEditAddress YES
done
xcrun simctl ui "$UDID" appearance light
