#!/bin/bash
# Local package contract: an explicit package request also updates /Applications.
# The owner host does not keep a permanent /Applications/Tivano Dev.app installed
# (visual checks use scripts/quick_run.sh; --dev and --both are explicit opt-in only).
# Build-only checks use xcodebuild instead. This script never quits/launches apps,
# syncs/deletes libraries or advances another edition's version.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1-}" in
  --dev) EDITIONS=(dev) ;;
  --release) EDITIONS=(release) ;;
  --preview) EDITIONS=(preview) ;;
  --both) EDITIONS=(release dev) ;;
  *) echo 'Usage: package_local.sh --release|--preview|--dev|--both' >&2; exit 1 ;;
esac
ROOT=$(pwd -P)
COMMON_DIR=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)
COMMON_DIR=$(cd "$COMMON_DIR" && pwd -P)
SOURCE_ROOT=$(dirname "$COMMON_DIR")
ARTIFACTS_ROOT=${TIVANO_ARTIFACTS_ROOT-$(dirname "$SOURCE_ROOT")}
case "$ARTIFACTS_ROOT" in
  /*) ;;
  *) echo 'TIVANO_ARTIFACTS_ROOT must be an absolute directory path.' >&2; exit 1 ;;
esac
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
external_directory() {
  local directory
  directory=$(physical_directory "$1") || return 1
  case "$directory" in
    "$ROOT"|"$ROOT"/*|"$SOURCE_ROOT"|"$SOURCE_ROOT"/*)
      echo 'Artifact paths must be outside the current and long-lived source checkouts.' >&2
      return 1 ;;
  esac
  printf '%s\n' "$directory"
}
ARTIFACTS_ROOT=$(external_directory "$ARTIFACTS_ROOT")
TEAM_ID=$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([A-Z0-9]{10})[[:space:]]*$/\1/p' config/release.xcconfig)
DEV_TEAM=$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([A-Z0-9]{10})[[:space:]]*$/\1/p' config/dev.xcconfig)
PREVIEW_TEAM=$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([A-Z0-9]{10})[[:space:]]*$/\1/p' config/preview.xcconfig)
[[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] && [ "$DEV_TEAM" = "$TEAM_ID" ] && [ "$PREVIEW_TEAM" = "$TEAM_ID" ] || {
  echo 'Release, Dev and Preview must use the same Developer ID team.' >&2; exit 1;
}
IDENTITIES=$(security find-identity -v -p codesigning | sed -nE "s/^[[:space:]]*[0-9]+\) ([0-9A-F]{40}) \"Developer ID Application: .*\($TEAM_ID\)\".*/\1/p")
IDENTITY_COUNT=$(printf '%s\n' "$IDENTITIES" | awk 'NF { n++ } END { print n+0 }')
[ "$IDENTITY_COUNT" = 1 ] || {
  echo "Expected one usable Developer ID Application identity for team $TEAM_ID; found $IDENTITY_COUNT." >&2
  exit 1
}
HASH="$IDENTITIES"

name_for() {
  case "$1" in
    dev) printf 'Tivano Dev' ;;
    release) printf 'Tivano' ;;
    preview) printf 'Tivano Preview' ;;
    *) echo 'Invalid edition' >&2; return 1 ;;
  esac
}
configuration_for() {
  case "$1" in
    dev) printf 'Debug' ;;
    release) printf 'Release' ;;
    preview) printf 'Preview' ;;
    *) echo 'Invalid edition' >&2; return 1 ;;
  esac
}
identifier_for() {
  case "$1" in
    dev) printf 'dev.tivano.Tivano.dev' ;;
    release) printf 'dev.tivano.Tivano' ;;
    preview) printf 'dev.tivano.Tivano.preview' ;;
    *) echo 'Invalid edition' >&2; return 1 ;;
  esac
}
check_not_running() {
  local name="$1"
  if ps -axo command= | grep -F "/Applications/$name.app/Contents/MacOS/" | grep -v grep >/dev/null; then
    echo "$name is running. Quit it explicitly, then package again; it was not replaced." >&2
    exit 1
  fi
}
for edition in "${EDITIONS[@]}"; do check_not_running "$(name_for "$edition")"; done

# Verify all requested builds before changing any installed bundle.
for edition in "${EDITIONS[@]}"; do
  name=$(name_for "$edition")
  config=$(configuration_for "$edition")
  version=$(scripts/version.sh "$edition")
  display=$(scripts/version.sh "$edition" display)
  packages=$(external_directory "$ARTIFACTS_ROOT/local-packages/$edition")
  derived="build.noindex/$edition"
  mkdir -p "$derived"
  echo "Building $name $display with Developer ID..."
  # Judge scrolling/animation in optimized Dev packages; Xcode Debug stays -Onone.
  optimization=()
  if [ "$edition" = dev ]; then
    optimization=(SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule)
  fi
  # Keep all editions on a stable Apple signing identity and secure timestamp.
  if ! xcodebuild -project Tivano.xcodeproj -scheme Tivano -configuration "$config" \
    -destination 'platform=macOS' -derivedDataPath "$derived" -skipPackagePluginValidation \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$HASH" DEVELOPMENT_TEAM="$TEAM_ID" \
    ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS="--timestamp" \
    ${optimization[@]+"${optimization[@]}"} \
    build > "$derived/build.log" 2>&1; then
    grep -E 'error:|BUILD FAILED' "$derived/build.log" | tail -30 || true
    exit 1
  fi
  product="$derived/Build/Products/$config/$name.app"
  codesign --verify --deep --strict \
    -R="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$TEAM_ID\" and identifier \"$(identifier_for "$edition")\"" "$product"
  details=$(codesign -dv --verbose=4 "$product" 2>&1)
  grep -qx "TeamIdentifier=$TEAM_ID" <<< "$details"
  grep -q "flags=.*runtime" <<< "$details"
  grep -q "Timestamp=" <<< "$details"
  actual=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$product/Contents/Info.plist")
  [[ "$actual" = "$version" ]] || { echo "Version mismatch: $actual != $version" >&2; exit 1; }
  if [ "$edition" = preview ]; then
    full=$(scripts/version.sh preview full)
    actual_full=$(/usr/libexec/PlistBuddy -c 'Print :TivanoReleaseVersion' "$product/Contents/Info.plist")
    [[ "$actual_full" = "$full" ]] || { echo "Full version mismatch: $actual_full != $full" >&2; exit 1; }
  fi
  mkdir -p "$packages"
  ditto -c -k --keepParent "$product" "$packages/$name-$display.zip"
done

for edition in "${EDITIONS[@]}"; do check_not_running "$(name_for "$edition")"; done
for edition in "${EDITIONS[@]}"; do
  name=$(name_for "$edition")
  config=$(configuration_for "$edition")
  scripts/install_app.sh "build.noindex/$edition/Build/Products/$config/$name.app" "$edition"
done
