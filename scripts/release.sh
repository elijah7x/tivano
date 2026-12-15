#!/bin/bash
# Builds, signs, notarizes and packages Tivano into a DMG. Never installs, quits or
# launches the app: Release is updated through its own updater (scripts/install_app.sh
# installs a build by hand when explicitly asked).
#
#   scripts/release.sh
#   scripts/release.sh --preflight  # checks setup without building or installing
#
# Needs Xcode, XcodeGen, a Developer ID Application certificate for the team below
# and a notarytool keychain profile (NOTARY_PROFILE, "Tivano-Notarize" by default).
set -euo pipefail

PREFLIGHT_ONLY=0
case "${1:-}" in
  "") ;;
  --preflight) PREFLIGHT_ONLY=1 ;;
  *) echo "Usage: scripts/release.sh [--preflight]" >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || { echo "Usage: scripts/release.sh [--preflight]" >&2; exit 2; }

cd "$(dirname "$0")/.."
ROOT=$(pwd -P)
TEAM_ID="5WF7HRPLRX"
NOTARY_PROFILE="${NOTARY_PROFILE:-Tivano-Notarize}"
APP_NAME="Tivano"
# ".noindex" keeps Spotlight and Launchpad from listing the build copies of the app.
BUILD="$ROOT/build.noindex/public-release"
ARCHIVE="$BUILD/Tivano.xcarchive"
EXPORT="$BUILD/export"
NUMERIC_VERSION=$(scripts/version.sh release)
VERSION=$(scripts/version.sh release full)
DMG="$ROOT/build.noindex/Tivano-$VERSION.dmg"

step() { printf '\n==> %s\n' "$1"; }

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

preserve_dsyms() {
  local common_dir SOURCE_ROOT artifacts_root channel build_number executable binary_path binary_uuid dsym_dest
  local search_dir dsym dsym_name copied_names=$'\n' copied=0 failed=0 found=0
  if ! common_dir=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir); then
    echo "Warning: could not resolve Git common-dir; dSYMs not copied." >&2
    return 1
  fi
  if ! common_dir=$(cd "$common_dir" && pwd -P); then
    echo "Warning: could not resolve physical Git common-dir; dSYMs not copied." >&2
    return 1
  fi
  SOURCE_ROOT=$(dirname "$common_dir")
  artifacts_root=${TIVANO_ARTIFACTS_ROOT-$(dirname "$SOURCE_ROOT")}
  case "$artifacts_root" in
    /*) ;;
    *)
      echo "Warning: TIVANO_ARTIFACTS_ROOT must be an absolute directory path; dSYMs not copied." >&2
      return 1 ;;
  esac
  if ! artifacts_root=$(external_directory "$artifacts_root"); then
    echo "Warning: unusable external artifact root; dSYMs not copied." >&2
    return 1
  fi
  for search_dir in \
    "$ARCHIVE/dSYMs" \
    "$BUILD/DerivedData/Build/Intermediates.noindex/ArchiveIntermediates"/*/BuildProductsPath/Release \
    "$BUILD/DerivedData/Build/Products/Release"
  do
    [ -d "$search_dir" ] || continue
    for dsym in "$search_dir"/*.dSYM; do
      [ -d "$dsym" ] || continue
      found=1
      break 2
    done
  done
  if [ "$found" -eq 0 ]; then
    echo "Warning: no .dSYM bundles found in $ARCHIVE/dSYMs or $BUILD/DerivedData; field samples cannot be symbolicated." >&2
    return 1
  fi
  case "$VERSION" in
    *-preview.*) channel="preview" ;;
    *-beta.*) channel="beta" ;;
    *) channel="release" ;;
  esac
  build_number=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist" 2>/dev/null || true)
  if [ -z "$build_number" ]; then
    echo "Warning: could not read CFBundleVersion from $APP/Contents/Info.plist; using 'unknown' for dSYM directory." >&2
    build_number="unknown"
  fi
  executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist" 2>/dev/null || true)
  binary_path="$APP/Contents/MacOS/$executable"
  binary_uuid=""
  if [ -n "$executable" ] && [ -f "$binary_path" ]; then
    binary_uuid=$(dwarfdump --uuid "$binary_path" 2>/dev/null | awk '
      /^UUID: [0-9A-Fa-f-]+ \(arm64\) / { print $2; found=1; exit }
      /^UUID: [0-9A-Fa-f-]+ / && !first { first=$2 }
      END { if (!found && first) print first }
    ' || true)
  fi
  if [ -z "$binary_uuid" ] && [ -d "$ARCHIVE/dSYMs/$APP_NAME.app.dSYM" ]; then
    binary_uuid=$(dwarfdump --uuid "$ARCHIVE/dSYMs/$APP_NAME.app.dSYM" 2>/dev/null | awk '
      /^UUID: [0-9A-Fa-f-]+ \(arm64\) / { print $2; found=1; exit }
      /^UUID: [0-9A-Fa-f-]+ / && !first { first=$2 }
      END { if (!found && first) print first }
    ' || true)
  fi
  if [ -z "$binary_uuid" ]; then
    echo "Warning: could not determine binary UUID for $APP; using 'unknown' for dSYM directory." >&2
    binary_uuid="unknown"
  fi
  if ! dsym_dest=$(external_directory "$artifacts_root/private-artifacts/dsyms/$channel/${VERSION}-b${build_number}-${binary_uuid}"); then
    echo "Warning: unusable dSYM destination for $channel ${VERSION} (b${build_number}); dSYMs not copied." >&2
    return 1
  fi
  if ! mkdir -p "$dsym_dest"; then
    echo "Warning: could not create dSYM directory $dsym_dest; dSYMs not copied." >&2
    return 1
  fi
  for search_dir in \
    "$ARCHIVE/dSYMs" \
    "$BUILD/DerivedData/Build/Intermediates.noindex/ArchiveIntermediates"/*/BuildProductsPath/Release \
    "$BUILD/DerivedData/Build/Products/Release"
  do
    [ -d "$search_dir" ] || continue
    for dsym in "$search_dir"/*.dSYM; do
      [ -d "$dsym" ] || continue
      dsym_name=$(basename "$dsym")
      case "$copied_names" in
        *$'\n'"$dsym_name"$'\n'*) continue ;;
      esac
      if ditto "$dsym" "$dsym_dest/$dsym_name"; then
        copied_names="${copied_names}${dsym_name}"$'\n'
        copied=$((copied + 1))
      else
        echo "Warning: failed to copy $dsym to $dsym_dest/$dsym_name." >&2
        failed=1
      fi
    done
  done
  if [ "$copied" -eq 0 ] || [ "$failed" -ne 0 ]; then
    echo "Warning: incomplete dSYM archive at $dsym_dest ($copied copied)." >&2
    return 1
  fi
  echo "Saved $copied dSYM bundle(s) to $dsym_dest"
}

notarize() {
  local file="$1" result status id attempt receipt
  receipt="$BUILD/$(basename "$file").notary-submit.json"
  # submit and info are separate operations (notarytool --help and Apple's TN3147).
  result=$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --output-format json)
  printf '%s\n' "$result" > "$receipt"
  id=$(printf '%s' "$result" | plutil -extract id raw - 2>/dev/null || true)
  [ -n "$id" ] || { echo "No submission ID returned; inspect $receipt before retrying." >&2; exit 1; }
  echo "Notarization submitted: $id; receipt saved at $receipt"
  for ((attempt=0; attempt<2880; attempt++)); do
    if result=$(xcrun notarytool info "$id" --keychain-profile "$NOTARY_PROFILE" --output-format json); then
      status=$(printf '%s' "$result" | plutil -extract status raw - 2>/dev/null || true)
      case "$status" in
        Accepted) echo "Notarization accepted for $(basename "$file")"; return ;;
        "In Progress") ;;
        Invalid)
          printf '%s\n' "$result"
          xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true
          exit 1
          ;;
        *) echo "Unexpected status response for $id; retrying." >&2 ;;
      esac
    else
      echo "Status check failed for $id; retrying without resubmitting." >&2
    fi
    sleep 30
  done
  echo "Notarization still unresolved for $id. Receipt preserved at $receipt; do not resubmit blindly." >&2
  exit 1
}

# Validate saved credentials without submitting an app; fail before archiving.
# Apple: https://developer.apple.com/documentation/technotes/tn3147-migrating-to-the-latest-notarization-tool
step "Checking Developer ID and notarization setup"
[[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid release Team ID." >&2; exit 1; }
UPDATER_TEAM=$(python3 - <<'PYTEAM'
import re
from pathlib import Path
text = Path("Tivano/App/AppUpdater.swift").read_text()
match = re.search(r'static let teamID = "([A-Z0-9]{10})"', text)
print(match.group(1) if match else "")
PYTEAM
)
RELEASE_TEAM=$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([A-Z0-9]{10})[[:space:]]*$/\1/p' config/release.xcconfig)
[ "$UPDATER_TEAM" = "$TEAM_ID" ] && [ "$RELEASE_TEAM" = "$TEAM_ID" ] || {
  echo "Release build, updater and packaging script must use the same Team ID." >&2
  exit 1
}
IDENTITIES=$(security find-identity -v -p codesigning | sed -nE "s/^[[:space:]]*[0-9]+\) ([0-9A-F]{40}) \"Developer ID Application: .*\($TEAM_ID\)\".*/\1/p")
IDENTITY_COUNT=$(printf '%s\n' "$IDENTITIES" | awk 'NF { n++ } END { print n+0 }')
[ "$IDENTITY_COUNT" = 1 ] || {
  echo "Expected one usable Developer ID Application identity for team $TEAM_ID; found $IDENTITY_COUNT." >&2
  echo "Create/import the certificate and matching private key before packaging." >&2
  exit 1
}
IDENTITY="$IDENTITIES"
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" --output-format json > /dev/null

# Stable, Beta and Preview all ship as the Release app: its build must top every published one.
step "Checking the build number"
python3 scripts/build_number.py check --fetch --exclude-tag "v$VERSION"
if [ "$PREFLIGHT_ONLY" = 1 ]; then
  echo "Public release setup is usable; no app was built, submitted, installed or launched."
  exit 0
fi

step "Generating the Xcode project"
python3 scripts/xcodegen_generate.py
# xcodegen_generate.py restores options.knownRegions from project.yml; XcodeGen still
# orders the two top-level "Tivano" groups (the app's synced folder and the CLI's
# shared sources) at random. When that order is the only difference, keep the committed
# project so the release builds dev's exact tree and leaves the worktree clean for ship.sh.
PROJECT_FILE=Tivano.xcodeproj/project.pbxproj
if ! git diff --quiet -- "$PROJECT_FILE" \
  && cmp -s <(git show "HEAD:$PROJECT_FILE" | LC_ALL=C sort) <(LC_ALL=C sort "$PROJECT_FILE"); then
  git checkout --quiet -- "$PROJECT_FILE"
fi

step "Archiving $APP_NAME $VERSION"
rm -rf "$BUILD"
mkdir -p "$BUILD"
if ! xcodebuild archive \
  -project Tivano.xcodeproj \
  -scheme Tivano \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$ARCHIVE" \
  -derivedDataPath "$BUILD/DerivedData" \
  -skipPackagePluginValidation \
  -skipMacroValidation \
  ARCHS=arm64 \
  EXCLUDED_ARCHS=x86_64 \
  ONLY_ACTIVE_ARCH=NO \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$IDENTITY" > "$BUILD/archive.log" 2>&1; then
  grep -E "error:" "$BUILD/archive.log" | head -40 || tail -40 "$BUILD/archive.log"
  exit 1
fi

step "Exporting with Developer ID"
cat > "$BUILD/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>developer-id</string>
  <key>teamID</key>
  <string>$TEAM_ID</string>
  <key>signingStyle</key>
  <string>manual</string>
  <key>signingCertificate</key>
  <string>Developer ID Application</string>
</dict>
</plist>
PLIST
if ! xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportPath "$EXPORT" \
  -exportOptionsPlist "$BUILD/ExportOptions.plist" > "$BUILD/export.log" 2>&1; then
  tail -40 "$BUILD/export.log"
  exit 1
fi
APP="$EXPORT/$APP_NAME.app"

[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")" = "$NUMERIC_VERSION" ] &&
[ "$(/usr/libexec/PlistBuddy -c 'Print :TivanoReleaseVersion' "$APP/Contents/Info.plist")" = "$VERSION" ] || {
  echo "Built app version does not match $VERSION ($NUMERIC_VERSION)." >&2
  exit 1
}

step "Verifying the signature"
codesign --verify --deep --strict --verbose=2 \
  -R="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$TEAM_ID\" and identifier \"dev.tivano.Tivano\"" "$APP"
details=$(codesign -dv --verbose=4 "$APP" 2>&1)
grep -q "Authority=Developer ID Application" <<< "$details"
grep -qx "TeamIdentifier=$TEAM_ID" <<< "$details"
grep -q "flags=.*runtime" <<< "$details"
grep -q "Timestamp=" <<< "$details"
archs=$(lipo -archs "$APP/Contents/MacOS/$APP_NAME")
if [ "$archs" != "arm64" ]; then
  echo "Expected an Apple silicon binary, got: $archs"
  exit 1
fi

step "Notarizing the app"
ditto -c -k --keepParent "$APP" "$BUILD/Tivano.zip"
notarize "$BUILD/Tivano.zip"
xcrun stapler staple "$APP"

step "Building the disk image"
# The styled window (background, baked .DS_Store, volume icon) lives in release/dmg, see release/dmg/README.md.
"$ROOT/scripts/package_dmg.sh" --app "$APP" --output "$DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"

step "Notarizing the disk image"
notarize "$DMG"
xcrun stapler staple "$DMG"

step "Checking Gatekeeper"
spctl --assess --type execute --ignore-cache --no-cache --verbose "$APP"
spctl --assess --type open --context context:primary-signature --ignore-cache --no-cache --verbose "$DMG"
xcrun stapler validate "$DMG"

step "Preserving dSYMs"
preserve_dsyms || true

step "Cleaning up"
# Only the disk image stays, so Spotlight and Launchpad never list a second copy of the app.
rm -rf "$ARCHIVE" "$EXPORT" "$BUILD/Tivano.zip" "$BUILD/DerivedData"

printf '\nReady: %s\nscripts/ship.sh publishes it; by hand, scripts/publish_release.sh once CHANGELOG.md has a ## [%s] section.\n' "$DMG" "$VERSION"
