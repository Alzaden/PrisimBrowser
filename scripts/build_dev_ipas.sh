#!/usr/bin/env bash
# Builds an unsigned Release-iphoneos development IPA for Prisim (liquid-glass)
# with isolated temporary DerivedData, automatic backup, safe token patching/restore,
# and post-build IPA verification.

set -euo pipefail

ROOT_DIR="/Users/fares/AGBrowser"
BACKUP_ROOT="$ROOT_DIR/build/ipa_backups"
DSYM_ROOT="$ROOT_DIR/build/dsyms"
PLACEHOLDER="<YOUR-PRISIM-FREE-AI-TOKEN>"
TOKEN_REL="Prisim/Services/AgentTakeoverController.swift"
REF_IPA_NAME="Prism Development (LiquidGlass).ipa"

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
                         If unset, extracts silently from the newest dev IPA in
                         build/ipa_backups/<timestamp>/ that contains it.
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
  # Newest backup first. Only file names and match counts are ever reported (stderr), never the token.
  PRISIM_FREE_AI_TOKEN="$(python3 - "$BACKUP_ROOT" "$REF_IPA_NAME" <<'PY'
import pathlib, re, sys, zipfile
root, name = pathlib.Path(sys.argv[1]), sys.argv[2]
NEEDLE = b"ai.prisimbrowser.online"
WINDOW = 1024
TOKEN = re.compile(rb"(?<![0-9A-Za-z])[0-9a-f]{48}(?![0-9A-Za-z])")
ipas = sorted(root.glob("*/" + name), key=lambda p: p.parent.name, reverse=True)
if not ipas:
    sys.exit(f"ERROR: No reference IPA in {root} and PRISIM_FREE_AI_TOKEN is unset.")
for ipa in ipas:
    label = ipa.parent.name
    try:
        with zipfile.ZipFile(ipa) as zf:
            data = zf.read("Payload/Prisim.app/Prisim")
    except (OSError, KeyError, zipfile.BadZipFile) as error:
        print(f"Skipping backup {label}: {type(error).__name__}", file=sys.stderr)
        continue
    # Keyed by offset: overlapping windows around several endpoint strings must not count one token twice.
    found = {}
    for hit in re.finditer(re.escape(NEEDLE), data):
        start = max(0, hit.start() - WINDOW)
        for m in TOKEN.finditer(data, start, hit.end() + WINDOW):
            found[m.start()] = m.group(0)
    if not found:
        # E.g. a build made from the sanitized source: an older backup may still have it.
        print(f"Skipping backup {label}: no token near the endpoint", file=sys.stderr)
        continue
    if len(found) != 1:
        sys.exit(f"ERROR: Expected exactly 1 token candidate near the endpoint in backup {label}, found {len(found)}")
    sys.stdout.write(next(iter(found.values())).decode("ascii"))
    break
else:
    sys.exit("ERROR: No backup IPA contains the token; set PRISIM_FREE_AI_TOKEN.")
PY
)"
  if [[ ! "$PRISIM_FREE_AI_TOKEN" =~ ^[0-9a-f]{48}$ ]]; then
    echo "ERROR: Token lookup returned an unexpected format." >&2
    exit 1
  fi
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

# Keeps the build's .dSYM (for symbolicating crash logs of the stripped app). xcodebuild writes it from the unstripped
# binary, then strips the app. Fails before the old IPA is replaced if the dSYM is missing, belongs to another build or
# contains the live token.
save_dsym() {
  local app="$1"
  local dsym="$2"
  local dest="$3"
  local binary="$app/Prisim"
  local app_uuid dsym_uuid
  if [[ ! -d "$dsym" ]]; then
    echo "ERROR: Missing dSYM at $dsym." >&2
    exit 1
  fi
  app_uuid="$(xcrun dwarfdump --uuid "$binary" | awk '{print $2}' | sort)"
  dsym_uuid="$(xcrun dwarfdump --uuid "$dsym" | awk '{print $2}' | sort)"
  if [[ -z "$app_uuid" || "$app_uuid" != "$dsym_uuid" ]]; then
    echo "ERROR: dSYM UUID doesn't match the app binary." >&2
    exit 1
  fi
  python3 - "$dsym" <<'PY'
import os, pathlib, sys
token = os.environ.get("PRISIM_FREE_AI_TOKEN", "").encode("ascii")
if token and any(token in p.read_bytes() for p in pathlib.Path(sys.argv[1]).rglob("*") if p.is_file()):
    sys.exit("ERROR: The dSYM contains the live token; not saving it.")
PY
  mkdir -p "$dest"
  rm -rf "$dest/Prisim.app.dSYM"
  cp -R "$dsym" "$dest/"
  echo "Saved dSYM -> $dest/ (stripped app binary: $(stat -f %z "$binary") bytes)"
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
    DEBUG_INFORMATION_FORMAT=dwarf-with-dsym \
    DEPLOYMENT_POSTPROCESSING=YES \
    STRIP_INSTALLED_PRODUCT=YES \
    STRIP_STYLE=non-global \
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

  save_dsym "$app_path" "$app_path.dSYM" "$DSYM_ROOT/$STAMP"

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
