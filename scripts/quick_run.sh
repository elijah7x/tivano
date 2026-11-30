#!/bin/bash
# Build and launch a temporary, isolated Debug instance from build.noindex without
# installing into /Applications. Run only when the user explicitly asks to launch or
# inspect a visual instance in this moment.
#
# Isolation (--website-captures <run-dir>): app storage, preferences, Keychain access,
# library locks, control socket and icon writes stay completely separate from the
# production Release app. Every instance passes --rehearse-sends, so sending rehearses a
# local reply instead of calling a real provider. Quit the window/app
# when finished; nothing is installed, and the run directory path is printed below.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/quick_run.sh [capture-args...]

Build the Debug app in build.noindex/product-captures-build and open a temporary
isolated instance with `--website-captures <fresh-run-dir>`. When no arguments are
given, defaults to `--blank-home`. Any arguments are forwarded verbatim.

Interactive entries:
  --blank-home [--no-providers]     Empty first-launch home (default)
  --mention-demo                    Seeded composer with inline @file mention chips
  --review-demo                     Seeded folded Hydra independent-review card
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
  build > "$DERIVED/build.log" 2>&1; then
  grep -E 'error:|BUILD FAILED' "$DERIVED/build.log" | tail -30 >&2 || true
  echo "Build failed. See $DERIVED/build.log" >&2
  exit 1
fi

if [ ! -d "$APP" ]; then
  echo "Built app not found: $APP" >&2
  exit 1
fi

echo "==> Launching temporary isolated instance (${LAUNCH_ARGS[*]})"
open -n "$APP" --args --website-captures "$RUN_DIR" --rehearse-sends "${LAUNCH_ARGS[@]}"
echo "Run directory: $RUN_DIR"
