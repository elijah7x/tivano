#!/usr/bin/env bash
# Package a built app into its styled installer DMG.
#
# Stages the app, an Applications alias with its own icon, and the pre-baked window
# styling (background, .DS_Store, volume icon), then builds a compressed ULMO image
# through a read-write intermediate so the volume root can carry the custom-icon flag.
# Signing and notarization stay with the caller.
#
# Shared by every Hushwood app. Source: hushwood-studio, scripts/installer.
#
# Usage: package_dmg.sh --app <path/to/Name.app> --output <path/to/out.dmg>
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

error() { echo "package_dmg: $1" >&2; exit 1; }

APP_PATH=""
OUTPUT_PATH=""
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP_PATH="${2:-}"; shift 2 ;;
        --output) OUTPUT_PATH="${2:-}"; shift 2 ;;
        *) error "Unknown argument: $1" ;;
    esac
done
[ -n "$APP_PATH" ] && [ -n "$OUTPUT_PATH" ] || error "Usage: --app <Name.app> --output <out.dmg>"
[ -d "$APP_PATH" ] || error "App bundle not found at $APP_PATH"

ASSET_DIR="$SCRIPT_DIR/dmg"
[ -d "$ASSET_DIR" ] || ASSET_DIR="$SCRIPT_DIR/../release/dmg"
BACKGROUND_ASSET="$ASSET_DIR/installer-background.tiff"
DSSTORE_ASSET="$ASSET_DIR/installer-DS_Store.base64"
APPLICATIONS_ICON="$ASSET_DIR/applications-icon.png"
ALIAS_TOOL="$ASSET_DIR/applications_alias.swift"
for asset in "$BACKGROUND_ASSET" "$DSSTORE_ASSET" "$APPLICATIONS_ICON" "$ALIAS_TOOL"; do
    [ -f "$asset" ] || error "Missing installer asset at $asset"
done

APP_BUNDLE_NAME="$(basename "$APP_PATH")"
VOLNAME="${APP_BUNDLE_NAME%.app}"
ICON_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
VOLUME_ICON_SOURCE="$APP_PATH/Contents/Resources/${ICON_NAME%.icns}.icns"
[ -n "$ICON_NAME" ] && [ -f "$VOLUME_ICON_SOURCE" ] || error "Missing app icon at $VOLUME_ICON_SOURCE (needed for the DMG volume icon)"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/installer-dmg.XXXXXX")"
MOUNT_POINT="$WORK_DIR/mnt"
MOUNTED=0
# Beside the output, so the final rename is atomic and a failed run keeps the previous DMG.
PARTIAL_PATH="$(dirname "$OUTPUT_PATH")/.$(basename "$OUTPUT_PATH" .dmg).partial.$$.dmg"
cleanup() {
    if [ "$MOUNTED" -eq 1 ]; then
        hdiutil detach "$MOUNT_POINT" -force -quiet >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK_DIR"
    rm -f "$PARTIAL_PATH"
}
trap cleanup EXIT

STAGE_PATH="$WORK_DIR/dmg-root"
DSSTORE_PATH="$WORK_DIR/DS_Store"
RW_DMG_PATH="$WORK_DIR/rw.dmg"

# Decoded before any disk-image work so a bad asset fails in a second, not a minute.
# The layout keys everything by name; a mismatch would silently ship a plain window.
base64 -d < "$DSSTORE_ASSET" > "$DSSTORE_PATH" || error "Failed to decode $DSSTORE_ASSET"
LC_ALL=C grep -a -q -- "/Volumes/$VOLNAME" "$DSSTORE_PATH" \
    || error "The installer layout was not baked for \"$VOLNAME\"; re-bake it (see README.md beside the assets)"

mkdir -p "$STAGE_PATH" "$MOUNT_POINT"
# ditto, not cp: it keeps the bundle's signature, extended attributes and stapled ticket.
ditto "$APP_PATH" "$STAGE_PATH/$APP_BUNDLE_NAME"
xcrun swift "$ALIAS_TOOL" "$APPLICATIONS_ICON" "$STAGE_PATH/Applications" || error "Failed to create the Applications alias"
cp "$BACKGROUND_ASSET" "$STAGE_PATH/.background.tiff"
cp "$VOLUME_ICON_SOURCE" "$STAGE_PATH/.VolumeIcon.icns"

hdiutil create -volname "$VOLNAME" -srcfolder "$STAGE_PATH" -ov -format UDRW -fs HFS+ "$RW_DMG_PATH" >/dev/null \
    || error "Failed to create read-write image"
hdiutil attach "$RW_DMG_PATH" -nobrowse -noverify -mountpoint "$MOUNT_POINT" >/dev/null \
    || error "Failed to mount read-write image"
MOUNTED=1

cp "$DSSTORE_PATH" "$MOUNT_POINT/.DS_Store" || error "Failed to write the installer layout"
# Volume root FinderInfo: finderFlags at byte offset 8, kHasCustomIcon = 0x0400.
# This is what makes Finder honor /.VolumeIcon.icns for the mounted volume.
xattr -wx com.apple.FinderInfo \
    "00 00 00 00 00 00 00 00 04 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00" \
    "$MOUNT_POINT" || error "Failed to set the volume custom-icon flag"

# The alias is the install target: make sure it survived the copy as an alias with an icon.
xattr "$MOUNT_POINT/Applications" | grep -c -e com.apple.FinderInfo -e com.apple.ResourceFork | grep -qx 2 \
    || error "The Applications alias lost its Finder metadata"

for _ in 1 2 3 4 5 6 7 8; do
    if hdiutil detach "$MOUNT_POINT" -quiet >/dev/null 2>&1; then
        MOUNTED=0
        break
    fi
    sleep 1
done
if [ "$MOUNTED" -eq 1 ]; then
    hdiutil detach "$MOUNT_POINT" -force >/dev/null 2>&1 || error "Failed to detach read-write image"
    MOUNTED=0
fi

hdiutil convert "$RW_DMG_PATH" -format ULMO -ov -o "$PARTIAL_PATH" >/dev/null \
    || error "Failed to convert image to ULMO"
[ -f "$PARTIAL_PATH" ] || error "hdiutil convert did not produce $PARTIAL_PATH"
mv -f "$PARTIAL_PATH" "$OUTPUT_PATH"

echo "Styled DMG packaged at $OUTPUT_PATH"
