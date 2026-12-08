#!/bin/bash
# Web compatibility tests (no simulator needed):
#  1. LegacyWebKitPolyfills (ContentBlockerManager.swift) + Pre164WebKitPolyfills (WebCompatibility.swift), as loaded
#     on iOS 15: ES2020 syntax check (acorn), then scripts/ios15_polyfills_test.js under node (V8) and macOS
#     JavaScriptCore with the natives removed.
#  2. Pre164WebKitPolyfills alone (iOS 16.0–16.3): scripts/pre164_polyfills_test.js under node and jsc.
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
cat "$WORK/legacy.js" "$WORK/pre164.js" > "$WORK/ios15.js"

if command -v npx >/dev/null; then
  npx --yes acorn@8 --ecma2020 --silent "$WORK/legacy.js" && npx --yes acorn@8 --ecma2020 --silent "$WORK/pre164.js" \
    && echo "ES2020 syntax: OK (acorn --ecma2020)"
fi

jsvar() { node -e 'process.stdout.write("var " + process.argv[2] + " = " + JSON.stringify(require("fs").readFileSync(process.argv[1], "utf8")) + ";\n")' "$1" "$2"; }
{ jsvar "$WORK/ios15.js" POLYFILL_SOURCE; cat scripts/ios15_polyfills_test.js; } > "$WORK/run15.js"
{ jsvar "$WORK/pre164.js" PRE164_SOURCE; jsvar "$WORK/legacy.js" LEGACY_SOURCE; cat scripts/pre164_polyfills_test.js; } > "$WORK/run164.js"

JSC=/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc
for test in run15 run164; do
  echo "=== ${test/run15/iOS 15 (Legacy + Pre164)}" | sed 's/run164/iOS 16.0–16.3 (Pre164)/'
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
