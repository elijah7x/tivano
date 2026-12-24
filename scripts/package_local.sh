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
# The stable line never contains the 4.0-only Workspace feature, so a Release-identity build is
# refused unless the tree fits its line; main and preview are always stable (docs/packaging.md).
case " ${EDITIONS[*]} " in
  *' release '*)
    python3 scripts/release_line_checks.py --expect auto \
      || { echo 'This tree is not fit for a Release package; nothing was built or installed.' >&2; exit 1; } ;;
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
preserve_dsyms() {
  local channel="$1" marketing_version="$2" app="$3" products_dir="$4"
  local dsym dsym_name found=0 build_number executable binary_path binary_uuid dsym_dest copied=0 failed=0
  for dsym in "$products_dir"/*.dSYM; do
    [ -d "$dsym" ] || continue
    found=1
    break
  done
  if [ "$found" -eq 0 ]; then
    echo "Warning: no .dSYM bundles found in $products_dir; field samples cannot be symbolicated." >&2
    return 1
  fi
  build_number=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist" 2>/dev/null || true)
  if [ -z "$build_number" ]; then
    echo "Warning: could not read CFBundleVersion from $app/Contents/Info.plist; using 'unknown' for dSYM directory." >&2
    build_number="unknown"
  fi
  executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist" 2>/dev/null || true)
  binary_path="$app/Contents/MacOS/$executable"
  binary_uuid=""
  if [ -n "$executable" ] && [ -f "$binary_path" ]; then
    binary_uuid=$(dwarfdump --uuid "$binary_path" 2>/dev/null | awk '
      /^UUID: [0-9A-Fa-f-]+ \(arm64\) / { print $2; found=1; exit }
      /^UUID: [0-9A-Fa-f-]+ / && !first { first=$2 }
      END { if (!found && first) print first }
    ' || true)
  fi
  if [ -z "$binary_uuid" ] && [ -d "$products_dir/$(basename "$app").dSYM" ]; then
    binary_uuid=$(dwarfdump --uuid "$products_dir/$(basename "$app").dSYM" 2>/dev/null | awk '
      /^UUID: [0-9A-Fa-f-]+ \(arm64\) / { print $2; found=1; exit }
      /^UUID: [0-9A-Fa-f-]+ / && !first { first=$2 }
      END { if (!found && first) print first }
    ' || true)
  fi
  if [ -z "$binary_uuid" ]; then
    echo "Warning: could not determine binary UUID for $app; using 'unknown' for dSYM directory." >&2
    binary_uuid="unknown"
  fi
  if ! dsym_dest=$(external_directory "$ARTIFACTS_ROOT/private-artifacts/dsyms/$channel/${marketing_version}-b${build_number}-${binary_uuid}"); then
    echo "Warning: unusable dSYM destination for $channel ${marketing_version} (b${build_number}); dSYMs not copied." >&2
    return 1
  fi
  if ! mkdir -p "$dsym_dest"; then
    echo "Warning: could not create dSYM directory $dsym_dest; dSYMs not copied." >&2
    return 1
  fi
  for dsym in "$products_dir"/*.dSYM; do
    [ -d "$dsym" ] || continue
    dsym_name=$(basename "$dsym")
    if ditto "$dsym" "$dsym_dest/$dsym_name"; then
      copied=$((copied + 1))
    else
      echo "Warning: failed to copy $dsym to $dsym_dest/$dsym_name." >&2
      failed=1
    fi
  done
  if [ "$copied" -eq 0 ] || [ "$failed" -ne 0 ]; then
    echo "Warning: incomplete dSYM archive at $dsym_dest ($copied copied)." >&2
    return 1
  fi
  echo "Saved $copied dSYM bundle(s) to $dsym_dest"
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
  if [ "$edition" = release ] || [ "$edition" = preview ]; then
    preserve_dsyms "$edition" "$display" "$product" "$derived/Build/Products/$config" || true
  fi
done

for edition in "${EDITIONS[@]}"; do check_not_running "$(name_for "$edition")"; done
for edition in "${EDITIONS[@]}"; do
  name=$(name_for "$edition")
  config=$(configuration_for "$edition")
  scripts/install_app.sh "build.noindex/$edition/Build/Products/$config/$name.app" "$edition"
done
