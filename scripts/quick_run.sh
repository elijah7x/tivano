#!/bin/bash
# Build and launch a temporary, isolated Debug instance from build.noindex without
# installing into /Applications. Run only when the user explicitly asks to launch or
# inspect a visual instance in this moment.
#
# Isolation (--website-captures <run-dir>): app storage, preferences, Keychain access,
# library locks, control socket and icon writes stay completely separate from the
# production Release app. Every instance passes --rehearse-sends, so sending rehearses a
# local reply instead of calling a real provider, and --quit-on-close, so closing the
# window automatically terminates the temporary instance and leaves nothing in
# /Applications or the Dock.
#
# Signing: builds with Manual Developer ID Application signing, hardened runtime, and a
# secure timestamp, and verifies the bundle with codesign before launching.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/quick_run.sh [capture-args...]

Build the Debug app in build.noindex/product-captures-build (signed with Developer ID
Application, hardened runtime, and timestamp, then verified with codesign) without
installing into /Applications, and open a temporary isolated instance with
`--website-captures <fresh-run-dir> --rehearse-sends --quit-on-close`. Closing the
window automatically terminates the temporary instance, leaving nothing in
/Applications or the Dock. When no arguments are given, defaults to `--blank-home`.
Any arguments are forwarded verbatim.

Interactive entries:
  --blank-home [--no-providers]     Empty first-launch home (default)
  --mention-demo                    Seeded composer with inline @file mention chips
  --review-demo                     Seeded folded Hydra independent-review card
  --model-picker-demo               Model panel with invented combos, groups and models
  --subagent-pill-demo              In-stream sub-agent pill demo
  --split-reply-demo                Two replies split by a tool call
  --hydra-panels-preview            Floating/docked Hydra panels layout
  --dsh-routes-preview              DeepSeek Harness multi-route model picker
  --settings-page-preview <page>    Settings opened to <page> (e.g. appearance)

Environment:
  TIVANO_ARTIFACTS_ROOT             Absolute directory outside source checkouts
EOF
}

if [ "${1-}" = "-h" ] || [ "${1-}" = "--help" ]; then
  usage
  exit 0
fi

cd "$(dirname "$0")/.."
ROOT=$(pwd -P)
COMMON_DIR=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)
COMMON_DIR=$(cd "$COMMON_DIR" && pwd -P)
SOURCE_ROOT=$(dirname "$COMMON_DIR")
ARTIFACTS_ROOT=${TIVANO_ARTIFACTS_ROOT-$(dirname "$SOURCE_ROOT")}

case "$ARTIFACTS_ROOT" in
  /*) ;;
  *) echo 'TIVANO_ARTIFACTS_ROOT must be an absolute directory path.' >&2; exit 1 ;;
esac

lexical_path() {
  local rest="${1#/}"
  local out=""
  local seg
  while [ -n "$rest" ]; do
    seg="${rest%%/*}"
    if [ "$seg" = "$rest" ]; then
      rest=""
    else
      rest="${rest#*/}"
    fi
    case "$seg" in
      ''|'.') ;;
      '..') out="${out%/*}" ;;
      *) out="$out/$seg" ;;
    esac
  done
  printf '%s\n' "${out:-/}"
}

physical_directory() {
  if [ -d "$1" ]; then
    (cd "$1" && pwd -P)
  elif [ -e "$1" ] || [ -L "$1" ]; then
    echo "Not a usable directory: $1" >&2
    return 1
  else
    local parent leaf
    parent=$(physical_directory "$(dirname "$1")") || return 1
    leaf=$(basename "$1")
    case "$leaf" in
      .) printf '%s\n' "$parent" ;;
      ..) dirname "$parent" ;;
      *) printf '%s/%s\n' "${parent%/}" "$leaf" ;;
    esac
  fi
}

is_inside_source() {
  case "$1" in
    "$ROOT"|"$ROOT"/*|"$SOURCE_ROOT"|"$SOURCE_ROOT"/*) return 0 ;;
    *) return 1 ;;
  esac
}

external_directory() {
  local lexical resolved
  lexical=$(lexical_path "$1")
  resolved=$(physical_directory "$1") || return 1
  if is_inside_source "$lexical" || is_inside_source "$resolved"; then
    echo "Output paths must be outside source checkouts: $1" >&2
    return 1
  fi
  printf '%s\n' "$resolved"
}

ARTIFACTS_ROOT=$(external_directory "$ARTIFACTS_ROOT")
RUN_PARENT=$(external_directory "$ARTIFACTS_ROOT/private-artifacts/product-captures")
RUN_ID="visual-$(date -u +%Y%m%dT%H%M%SZ)-$$"
RUN_DIR="$RUN_PARENT/$RUN_ID"

if [ -e "$RUN_DIR" ] || [ -L "$RUN_DIR" ]; then
  echo "Run directory already exists (including symlinks): $RUN_DIR" >&2
  exit 1
fi

TEAM_ID=$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([A-Z0-9]{10})[[:space:]]*$/\1/p' config/dev.xcconfig)
[[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || {
  echo 'Expected a 10-character DEVELOPMENT_TEAM in config/dev.xcconfig.' >&2
  exit 1
}
IDENTITIES=$(security find-identity -v -p codesigning | sed -nE "s/^[[:space:]]*[0-9]+\) ([0-9A-F]{40}) \"Developer ID Application: .*\($TEAM_ID\)\".*/\1/p")
IDENTITY_COUNT=$(printf '%s\n' "$IDENTITIES" | awk 'NF { n++ } END { print n+0 }')
[ "$IDENTITY_COUNT" = 1 ] || {
  echo "Expected one usable Developer ID Application identity for team $TEAM_ID; found $IDENTITY_COUNT." >&2
  exit 1
}
HASH="$IDENTITIES"

mkdir -p "$RUN_PARENT"
mkdir "$RUN_DIR"

if [ "$#" -eq 0 ]; then
  LAUNCH_ARGS=(--blank-home)
else
  LAUNCH_ARGS=("$@")
fi

DERIVED="$ROOT/build.noindex/product-captures-build"
APP="$DERIVED/Build/Products/Debug/Tivano Dev.app"

echo "Run directory: $RUN_DIR"
echo "==> Building Tivano (Debug)"
if command -v xcodegen >/dev/null 2>&1; then
  python3 "$ROOT/scripts/xcodegen_generate.py"
elif [ ! -d "$ROOT/Tivano.xcodeproj" ]; then
  echo 'Install XcodeGen to generate Tivano.xcodeproj' >&2
  exit 1
fi

mkdir -p "$DERIVED"
if ! xcodebuild -project Tivano.xcodeproj -scheme Tivano -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$DERIVED" -skipPackagePluginValidation \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$HASH" DEVELOPMENT_TEAM="$TEAM_ID" \
  ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS="--timestamp" \
  build > "$DERIVED/build.log" 2>&1; then
  grep -E 'error:|BUILD FAILED' "$DERIVED/build.log" | tail -30 >&2 || true
  echo "Build failed. See $DERIVED/build.log" >&2
  exit 1
fi

if [ ! -d "$APP" ]; then
  echo "Built app not found: $APP" >&2
  exit 1
fi

codesign --verify --deep --strict \
  -R="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$TEAM_ID\" and identifier \"dev.tivano.Tivano.dev\"" "$APP"
DETAILS=$(codesign -dv --verbose=4 "$APP" 2>&1)
grep -qx "TeamIdentifier=$TEAM_ID" <<< "$DETAILS" || {
  echo "Expected TeamIdentifier=$TEAM_ID in codesign details." >&2
  exit 1
}
grep -q "flags=.*runtime" <<< "$DETAILS" || {
  echo 'Expected hardened runtime flag in codesign details.' >&2
  exit 1
}
grep -q "Timestamp=" <<< "$DETAILS" || {
  echo 'Expected secure Timestamp= in codesign details.' >&2
  exit 1
}

echo "==> Launching temporary isolated instance (${LAUNCH_ARGS[*]})"
open -n "$APP" --args --website-captures "$RUN_DIR" --rehearse-sends --quit-on-close "${LAUNCH_ARGS[@]}"
echo "Run directory: $RUN_DIR"
