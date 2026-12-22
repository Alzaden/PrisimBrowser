#!/usr/bin/env bash
# Builds an unsigned Release-iphoneos development IPA for Prisim (liquid-glass)
# with isolated temporary DerivedData, automatic backup, safe token patching/restore,
# and post-build IPA verification.

set -euo pipefail

ROOT_DIR="/Users/fares/AGBrowser"
BACKUP_ROOT="$ROOT_DIR/build/ipa_backups"
PLACEHOLDER="<YOUR-PRISIM-FREE-AI-TOKEN>"
TOKEN_REL="Prisim/Services/AgentTakeoverController.swift"
REF_IPA_PRIMARY="$ROOT_DIR/build/release-1.0.4.1/Prisim-v1.0.4.1-Liquid-Glass.ipa"
REF_IPA_FALLBACK="$ROOT_DIR/build/release-1.0.4/Prisim-v1.0.4-Liquid-Glass.ipa"

SKIP_BACKUP=0
PATCHED_FILES=()
TEMP_DIRS=()

usage() {
  cat <<'EOF'
Usage: scripts/build_dev_ipas.sh [glass] [--skip-backup]

Builds an unsigned Release-iphoneos development IPA for Prisim (liquid-glass):
  glass  -> ~/Desktop/Prism Development (LiquidGlass).ipa (default)

Options:
  --skip-backup   Skip backing up the existing Desktop IPA to build/ipa_backups/
  -h, --help      Show this help text

Environment:
  PRISIM_FREE_AI_TOKEN   Optional live 48-hex token override (never logged).
                         If unset, extracts silently from build/release-1.0.4.1/
                         (fallback build/release-1.0.4/).
EOF
}

for arg in "$@"; do
  case "$arg" in
    glass) ;;
    main|both)
      echo "ERROR: '$arg' dev builds are retired. Only 'liquid-glass' is supported." >&2
      exit 2
      ;;
    --skip-backup) SKIP_BACKUP=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $arg" >&2; usage >&2; exit 2 ;;
  esac
done

restore_tokens() {
  if [[ ${#PATCHED_FILES[@]} -gt 0 ]]; then
    python3 - "$PLACEHOLDER" "${PATCHED_FILES[@]}" <<'PY'
import os, re, sys
placeholder = sys.argv[1]
pat = re.compile(r'(static\s+let\s+prisimFreeBearerToken\s*=\s*")[^"]*(")')
for path in sys.argv[2:]:
    if not os.path.exists(path):
        continue
    text = open(path, "r", encoding="utf-8").read()
    new_text, n = pat.subn(rf'\g<1>{placeholder}\g<2>', text, count=1)
    if n == 1 and new_text != text:
        open(path, "w", encoding="utf-8").write(new_text)
PY
    PATCHED_FILES=()
  fi
}

cleanup() {
  local rc=$?
  set +e
  restore_tokens
  for d in "${TEMP_DIRS[@]:-}"; do
    [[ -n "$d" && -d "$d" ]] && rm -rf "$d"
  done
  exit "$rc"
}
trap cleanup EXIT INT TERM

get_live_token_to_env() {
  if [[ -n "${PRISIM_FREE_AI_TOKEN:-}" ]]; then
    if [[ ! "$PRISIM_FREE_AI_TOKEN" =~ ^[0-9a-f]{48}$ ]]; then
      echo "ERROR: PRISIM_FREE_AI_TOKEN does not match expected 48-char lowercase hex format." >&2
      exit 1
    fi
    return 0
  fi
  local ref_ipa=""
  if [[ -f "$REF_IPA_PRIMARY" ]]; then
    ref_ipa="$REF_IPA_PRIMARY"
  elif [[ -f "$REF_IPA_FALLBACK" ]]; then
    ref_ipa="$REF_IPA_FALLBACK"
  else
    echo "ERROR: No reference IPA found and PRISIM_FREE_AI_TOKEN is unset." >&2
    exit 1
  fi
  PRISIM_FREE_AI_TOKEN="$(python3 - "$ref_ipa" <<'PY'
import re, sys, zipfile
ipa = sys.argv[1]
with zipfile.ZipFile(ipa, "r") as zf:
    data = zf.read("Payload/Prisim.app/Prisim")
needle = b"ai.prisimbrowser.online"
idx = data.find(needle)
if idx == -1:
    sys.exit("ERROR: ai.prisimbrowser.online not found in reference IPA")
window = data[max(0, idx - 256): idx + len(needle) + 256]
m = re.search(rb"\b([0-9a-f]{48})\b", window)
if not m:
    sys.exit("ERROR: Could not locate 48-hex token near endpoint in reference IPA")
sys.stdout.write(m.group(1).decode("ascii"))
PY
)"
  export PRISIM_FREE_AI_TOKEN
}

patch_token_if_needed() {
  local workdir="$1"
  local file="$workdir/$TOKEN_REL"
  if [[ ! -f "$file" ]]; then
    echo "ERROR: Missing $file" >&2
    exit 1
  fi
  if grep -qF "$PLACEHOLDER" "$file"; then
    get_live_token_to_env
    PATCHED_FILES+=("$file")
    python3 - "$file" <<'PY'
import os, re, sys
path = sys.argv[1]
token = os.environ["PRISIM_FREE_AI_TOKEN"]
text = open(path, "r", encoding="utf-8").read()
pat = re.compile(r'(static\s+let\s+prisimFreeBearerToken\s*=\s*")<YOUR-PRISIM-FREE-AI-TOKEN>(")')
new_text, n = pat.subn(rf'\g<1>{token}\g<2>', text, count=1)
if n != 1:
    sys.exit(f"ERROR: Expected placeholder token in {path}")
open(path, "w", encoding="utf-8").write(new_text)
PY
    echo "Patched token temporarily in $file"
  fi
}

backup_ipa() {
  local src="$1"
  local stamp="$2"
  [[ "$SKIP_BACKUP" -eq 1 || ! -f "$src" ]] && return 0
  mkdir -p "$BACKUP_ROOT/$stamp"
  cp -p "$src" "$BACKUP_ROOT/$stamp/"
  echo "Backed up $(basename "$src") -> $BACKUP_ROOT/$stamp/"
}

build_one() {
  local workdir="$ROOT_DIR"
  local out_ipa="$HOME/Desktop/Prism Development (LiquidGlass).ipa"
  local dd="/tmp/dd-prisim-rel-glass-$$"
  local stage="/tmp/prisim-ipa-stage-glass-$$"
  local app_path
  TEMP_DIRS+=("$dd" "$stage")

  echo "== Building liquid-glass ($workdir) =="
  patch_token_if_needed "$workdir"

  rm -rf "$dd" "$stage"
  mkdir -p "$stage/Payload"

  xcodebuild \
    -project "$workdir/Prisim.xcodeproj" \
    -scheme Prisim \
    -configuration Release \
    -sdk iphoneos \
    -derivedDataPath "$dd" \
    CODE_SIGN_IDENTITY="" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    build > "/tmp/prisim-build-glass-$$.log" 2>&1 || {
      echo "ERROR: xcodebuild failed for liquid-glass. Tail of /tmp/prisim-build-glass-$$.log:" >&2
      tail -n 60 "/tmp/prisim-build-glass-$$.log" >&2
      exit 1
    }

  app_path="$dd/Build/Products/Release-iphoneos/Prisim.app"
  if [[ ! -d "$app_path" ]]; then
    echo "ERROR: Missing built app at $app_path" >&2
    exit 1
  fi

  cp -R "$app_path" "$stage/Payload/"
  rm -f "$out_ipa"
  (cd "$stage" && zip -qry -9 -X "$out_ipa" Payload)

  # Verify built IPA contents
  python3 - "$out_ipa" "$PLACEHOLDER" <<'PY'
import hashlib, os, plistlib, sys, zipfile
ipa, placeholder = sys.argv[1], sys.argv[2].encode("utf-8")
with zipfile.ZipFile(ipa, "r") as zf:
    names = zf.namelist()
    assert not any("_CodeSignature/" in n for n in names), "Unexpected _CodeSignature/ in unsigned IPA"
    info = plistlib.loads(zf.read("Payload/Prisim.app/Info.plist"))
    binary = zf.read("Payload/Prisim.app/Prisim")
bid = info.get("CFBundleIdentifier")
ver = info.get("CFBundleShortVersionString")
bld = info.get("CFBundleVersion")
minos = info.get("MinimumOSVersion")
assert bid == "com.alzaden.prisim", f"Unexpected bundle ID: {bid}"
assert b"ai.prisimbrowser.online" in binary, "Missing ai.prisimbrowser.online in binary"
assert placeholder not in binary, "Sanitized placeholder token leaked into binary"
assert b"PRISIM_BENCH" not in binary, "PRISIM_BENCH found in Release binary"
sha = hashlib.sha256(open(ipa, "rb").read()).hexdigest()
size_mb = os.path.getsize(ipa) / (1024 * 1024)
print(f"VERIFIED {os.path.basename(ipa)}: {bid} {ver} ({bld}) minOS={minos} size={size_mb:.2f}MB sha256={sha}")
PY

  rm -rf "$dd" "$stage"
  rm -f "/tmp/prisim-build-glass-$$.log"
}

STAMP="$(date +%Y%m%d_%H%M%S)"
backup_ipa "$HOME/Desktop/Prism Development (LiquidGlass).ipa" "$STAMP"
build_one
restore_tokens

if ! grep -qF "$PLACEHOLDER" "$ROOT_DIR/$TOKEN_REL"; then
  echo "ERROR: Token not restored to placeholder in $ROOT_DIR/$TOKEN_REL" >&2
  exit 1
fi

echo "Done. Source token verified sanitized."
