#!/usr/bin/env bash
# Ensures only ONE simulator is booted, builds/installs Prisim (liquid-glass)
# QA into an isolated bundle ID (com.alzaden.prisim.qa104glass), launches it,
# and saves a screenshot to build/qa104/.

set -euo pipefail

ROOT_DIR="/Users/fares/AGBrowser"
OUT_DIR="$ROOT_DIR/build/qa104"

PRO_UDID="AA2D6322-BFEF-44B3-B52A-C0278E998271"
DUO_UDID="21D69A86-C88E-4FDC-8D91-40509CCC439B"

usage() {
  cat <<'EOF'
Usage: scripts/qa_sim.sh <pro|duo> [glass] [options] [-- <extra launch args...>]

Options:
  --url <url>                Pass -AGOpenURL <url> on launch
  --display <1|3>            Screenshot display (default: 1 for pro, 3 for duo)
  --name <stem>              Screenshot filename stem in build/qa104/ (without .png)
  --delay <seconds>          Wait before screenshot (default: 6)
  --appearance <light|dark>  Set simulator appearance before launch
  --no-build                 Skip xcodebuild and launch currently installed QA app
  -h, --help                 Show this help text

Examples:
  scripts/qa_sim.sh duo --url "https://example.com" --name duo-test
  scripts/qa_sim.sh pro --appearance dark -- -AGOpenAgentDrawer YES
  scripts/qa_sim.sh duo glass --display 1 --url "https://apple.com"
EOF
}

if [[ $# -eq 0 ]]; then
  usage >&2
  exit 2
fi

if [[ "$1" == "-h" || "$1" == "--help" ]]; then
  usage
  exit 0
fi

DEVICE="$1"
shift

case "$DEVICE" in
  pro)
    UDID="$PRO_UDID"
    DISPLAY="1"
    ;;
  duo)
    UDID="$DUO_UDID"
    DISPLAY="3"
    ;;
  *)
    echo "ERROR: Invalid device '$DEVICE' (expected pro or duo)." >&2
    exit 2
    ;;
esac

if [[ $# -gt 0 ]]; then
  case "$1" in
    glass)
      shift
      ;;
    main|both)
      echo "ERROR: '$1' QA builds are retired. Only 'liquid-glass' is supported." >&2
      exit 2
      ;;
  esac
fi

URL=""
NAME=""
DELAY="6"
APPEARANCE=""
NO_BUILD=0
EXTRA_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --url) URL="$2"; shift 2 ;;
    --display) DISPLAY="$2"; shift 2 ;;
    --name) NAME="$2"; shift 2 ;;
    --delay) DELAY="$2"; shift 2 ;;
    --appearance) APPEARANCE="$2"; shift 2 ;;
    --no-build) NO_BUILD=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; EXTRA_ARGS=("$@"); break ;;
    *) echo "ERROR: Unknown option '$1'" >&2; usage >&2; exit 2 ;;
  esac
done

mkdir -p "$OUT_DIR"

# Enforce strictly ONE booted simulator at a time.
echo "== Ensuring only $DEVICE ($UDID) is booted =="
OTHER_BOOTED="$(python3 - "$UDID" <<'PY'
import json, subprocess, sys
target = sys.argv[1]
raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "booted", "-j"])
data = json.loads(raw)
for runtime, devs in data.get("devices", {}).items():
    for d in devs:
        if d.get("state") == "Booted" and d.get("udid") != target:
            print(d["udid"])
PY
)"
if [[ -n "$OTHER_BOOTED" ]]; then
  while IFS= read -r other; do
    [[ -n "$other" ]] || continue
    echo "Shutting down other simulator: $other"
    xcrun simctl shutdown "$other" || true
  done <<< "$OTHER_BOOTED"
fi

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b > /dev/null

if [[ -n "$APPEARANCE" ]]; then
  xcrun simctl ui "$UDID" appearance "$APPEARANCE"
fi

run_glass() {
  local workdir="$ROOT_DIR"
  local dd="$ROOT_DIR/build/DerivedData-Sim-LG"
  local bundle_id="com.alzaden.prisim.qa104glass"
  local shot_stem log_file app_path

  if [[ -n "$NAME" ]]; then
    shot_stem="$NAME"
  else
    shot_stem="qa-${DEVICE}-glass-$(date +%Y%m%d_%H%M%S)"
  fi

  if [[ "$NO_BUILD" -eq 0 ]]; then
    log_file="$OUT_DIR/sim-build-glass.log"
    echo "== Building liquid-glass ($bundle_id) =="
    xcodebuild \
      -project "$workdir/Prisim.xcodeproj" \
      -scheme Prisim \
      -configuration Debug \
      -sdk iphonesimulator \
      -destination "id=$UDID" \
      -derivedDataPath "$dd" \
      PRODUCT_BUNDLE_IDENTIFIER="$bundle_id" \
      build > "$log_file" 2>&1 || {
        echo "ERROR: Simulator build failed for liquid-glass. Tail of $log_file:" >&2
        tail -n 60 "$log_file" >&2
        exit 1
      }
    app_path="$dd/Build/Products/Debug-iphonesimulator/Prisim.app"
    xcrun simctl install "$UDID" "$app_path"
  fi

  xcrun simctl terminate "$UDID" "$bundle_id" 2>/dev/null || true

  local launch_args=("-ag_diagnosticsShareConsent" "declined")
  if [[ -n "$URL" ]]; then
    launch_args+=("-AGOpenURL" "$URL")
  fi
  if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
    launch_args+=("${EXTRA_ARGS[@]}")
  fi

  echo "== Launching $bundle_id =="
  xcrun simctl launch "$UDID" "$bundle_id" "${launch_args[@]}" > /dev/null
  sleep "$DELAY"

  local shot_path="$OUT_DIR/${shot_stem}.png"
  xcrun simctl io "$UDID" screenshot --display="$DISPLAY" "$shot_path" > /dev/null
  echo "Saved screenshot: $shot_path (display=$DISPLAY)"
}

run_glass
