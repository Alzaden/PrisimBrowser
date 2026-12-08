#!/bin/bash
# Extracts LegacyWebKitPolyfills.source from ContentBlockerManager.swift, checks it parses as ES2020 (acorn),
# and runs scripts/ios15_polyfills_test.js under node (V8) and macOS JavaScriptCore with the natives removed.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
awk '/static let source = #"""/{f=1;next} /^"""#/{f=0} f' Prisim/Services/ContentBlockerManager.swift > "$WORK/polyfill.js"
[ -s "$WORK/polyfill.js" ] || { echo "polyfill source not found"; exit 1; }
echo "Polyfill: $(wc -c < "$WORK/polyfill.js") bytes"

if command -v npx >/dev/null; then
  npx --yes acorn@8 --ecma2020 --silent "$WORK/polyfill.js" && echo "ES2020 syntax: OK (acorn --ecma2020)"
fi

node -e 'process.stdout.write("var POLYFILL_SOURCE = " + JSON.stringify(require("fs").readFileSync(process.argv[1], "utf8")) + ";\n")' "$WORK/polyfill.js" > "$WORK/source.js"
echo "--- node $(node --version)"
cat "$WORK/source.js" scripts/ios15_polyfills_test.js > "$WORK/run.js"
node "$WORK/run.js"
JSC=/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc
if [ -x "$JSC" ]; then
  echo "--- macOS JavaScriptCore"
  "$JSC" "$WORK/run.js"
fi
