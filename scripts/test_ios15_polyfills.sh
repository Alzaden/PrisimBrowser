#!/bin/bash
# Web compatibility tests (no simulator needed). Every polyfill tier is tested as it's loaded on each OS range:
#  1. iOS 15: LegacyWebKitPolyfills (ContentBlockerManager.swift) + Pre164WebKitPolyfills + Pre17SetMethodsPolyfill +
#     Pre174WebKitPolyfills (WebCompatibility.swift): ES2020 syntax check (acorn), then scripts/ios15_polyfills_test.js
#     under node (V8) and macOS JavaScriptCore with the natives removed.
#  2. iOS 16.0–16.3: Pre164 + Pre17 + Pre174: scripts/pre164_polyfills_test.js under node and jsc.
#  3. iOS 16.4–16.7: Pre17 + Pre174, and iOS 17.0–17.3: Pre174 alone: scripts/pre174_polyfills_test.js.
#     (iOS 17.5+ attaches no polyfill and no CSS bridge at all.)
#  3. CSSCompatRewriter + WebTextSanitizer (the `WebCompatPure` block of WebCompatibility.swift), compiled with
#     scripts/css_compat_rewriter_test.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

extract() { # <file> <marker> <out>
  awk -v m="$2" '$0 ~ "// BEGIN " m "$" {f=1; next} $0 ~ "// END " m "$" {f=0} f' "$1" \
    | awk '/static let source = #"""/{f=1;next} /^"""#/{f=0} f' > "$3"
  [ -s "$3" ] || { echo "$2 source not found"; exit 1; }
  echo "$2: $(wc -c < "$3" | tr -d ' ') bytes"
}
extract Prisim/Services/ContentBlockerManager.swift LegacyWebKitPolyfills "$WORK/legacy.js"
extract Prisim/Services/WebCompatibility.swift Pre164WebKitPolyfills "$WORK/pre164.js"
extract Prisim/Services/WebCompatibility.swift Pre17SetMethodsPolyfill "$WORK/pre17.js"
extract Prisim/Services/WebCompatibility.swift Pre174WebKitPolyfills "$WORK/pre174.js"
cat "$WORK/legacy.js" "$WORK/pre164.js" "$WORK/pre17.js" "$WORK/pre174.js" > "$WORK/ios15.js"
cat "$WORK/pre164.js" "$WORK/pre17.js" "$WORK/pre174.js" > "$WORK/ios160.js"

if command -v npx >/dev/null; then
  for f in legacy pre164 pre17 pre174; do npx --yes acorn@8 --ecma2020 --silent "$WORK/$f.js"; done \
    && echo "ES2020 syntax: OK (acorn --ecma2020)"
fi

jsvar() { node -e 'process.stdout.write("var " + process.argv[2] + " = " + JSON.stringify(require("fs").readFileSync(process.argv[1], "utf8")) + ";\n")' "$1" "$2"; }
{ jsvar "$WORK/ios15.js" POLYFILL_SOURCE; cat scripts/ios15_polyfills_test.js; } > "$WORK/run15.js"
{ jsvar "$WORK/ios160.js" PRE164_SOURCE; jsvar "$WORK/legacy.js" LEGACY_SOURCE; cat scripts/pre164_polyfills_test.js; } > "$WORK/run164.js"
for tier in 16.4 17.0; do
  { echo "var TIER = '$tier';"; jsvar "$WORK/pre17.js" PRE17_SOURCE; jsvar "$WORK/pre174.js" PRE174_SOURCE
    cat scripts/pre174_polyfills_test.js; } > "$WORK/tier${tier/./}.js"
done

JSC=/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc
label() {
  case "$1" in
    run15) echo "iOS 15 (Legacy + Pre164 + Pre17 + Pre174)" ;;
    run164) echo "iOS 16.0–16.3 (Pre164 + Pre17 + Pre174)" ;;
    tier164) echo "iOS 16.4–16.7 (Pre17 + Pre174)" ;;
    tier170) echo "iOS 17.0–17.3 (Pre174)" ;;
  esac
}
for test in run15 run164 tier164 tier170; do
  echo "=== $(label $test)"
  echo "--- node $(node --version)"
  node "$WORK/$test.js"
  if [ -x "$JSC" ]; then
    echo "--- macOS JavaScriptCore"
    "$JSC" "$WORK/$test.js"
  fi
done

echo "=== CSS compat rewriter + sanitizer (Swift)"
{ echo "import Foundation"; awk '/^\/\/ BEGIN WebCompatPure$/{f=1;next} /^\/\/ END WebCompatPure$/{f=0} f' Prisim/Services/WebCompatibility.swift; } > "$WORK/pure.swift"
[ "$(wc -l < "$WORK/pure.swift")" -gt 10 ] || { echo "WebCompatPure block not found"; exit 1; }
cp scripts/css_compat_rewriter_test.swift "$WORK/main.swift"
xcrun swiftc -O -o "$WORK/csstest" "$WORK/pure.swift" "$WORK/main.swift"
"$WORK/csstest"
