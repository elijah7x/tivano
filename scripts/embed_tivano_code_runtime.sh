#!/bin/bash
# Xcode post-build phase for the Tivano target: builds (or reuses) the Bun-compiled
# tivano-code-runtime helper, copies it into Contents/Helpers/tivano-code-runtime,
# and signs it with Developer ID, hardened runtime, secure timestamp, and JIT
# entitlements before Xcode seals the app bundle.
set -euo pipefail

: "${SRCROOT:?SRCROOT is required}"
: "${TARGET_BUILD_DIR:?TARGET_BUILD_DIR is required}"
: "${CONTENTS_FOLDER_PATH:?CONTENTS_FOLDER_PATH is required}"
: "${CONFIGURATION:?CONFIGURATION is required}"

BUILD_SCRIPT="$SRCROOT/scripts/build_tivano_code_runtime.sh"
ENTITLEMENTS="$SRCROOT/config/tivano-code-runtime.entitlements"
DEFAULT_SOURCE="$SRCROOT/build.noindex/tivano-code-runtime/tivano-code-runtime"
DEST_DIR="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
DEST="$DEST_DIR/tivano-code-runtime"
SIGNING_ALLOWED="${CODE_SIGNING_ALLOWED:-YES}"
SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-}"

is_strict_configuration() {
  case "$CONFIGURATION" in
    Release|Preview) return 0 ;;
    *) return 1 ;;
  esac
}

handle_failure() {
  local reason="$1"
  if is_strict_configuration; then
    echo "error: Tivano Code runtime build failed: $reason" >&2
    exit 1
  else
    echo "warning: Tivano Code runtime not embedded: $reason" >&2
    rm -f "$DEST"
    exit 0
  fi
}

# Never allow ad hoc signing ("-") for the embedded helper.
if [ "$SIGNING_ALLOWED" != "NO" ] && [ "$SIGN_IDENTITY" = "-" ]; then
  handle_failure 'ad hoc code signing identity ("-") is not allowed'
fi

if [ ! -f "$BUILD_SCRIPT" ]; then
  handle_failure "build script not found at $BUILD_SCRIPT"
fi

TMP_OUT=$(mktemp)
TMP_ERR=$(mktemp)
trap 'rm -f "$TMP_OUT" "$TMP_ERR"' EXIT

BUILD_STATUS=0
if [ -x "$BUILD_SCRIPT" ]; then
  "$BUILD_SCRIPT" >"$TMP_OUT" 2>"$TMP_ERR" || BUILD_STATUS=$?
else
  bash "$BUILD_SCRIPT" >"$TMP_OUT" 2>"$TMP_ERR" || BUILD_STATUS=$?
fi

if [ "$BUILD_STATUS" -ne 0 ]; then
  REASON=$(awk 'NF { line = $0 } END { print line }' "$TMP_ERR")
  if [ -z "$REASON" ]; then
    REASON=$(awk 'NF { line = $0 } END { print line }' "$TMP_OUT")
  fi
  if [ "$BUILD_STATUS" -eq 2 ] && [ -z "$REASON" ]; then
    REASON="Bun is not installed (exit 2)"
  elif [ -z "$REASON" ]; then
    REASON="build script exited with status $BUILD_STATUS"
  fi
  if is_strict_configuration && [ -s "$TMP_ERR" ]; then
    cat "$TMP_ERR" >&2
  fi
  # Strip any leading "error:" in Debug so Xcode does not promote the warning line to an error.
  if ! is_strict_configuration; then
    REASON="${REASON#error: }"
    REASON="${REASON#error:}"
  fi
  handle_failure "$REASON"
fi

SOURCE_BIN=$(awk 'NF { line = $0 } END { print line }' "$TMP_OUT")
if [ -z "$SOURCE_BIN" ]; then
  SOURCE_BIN="$DEFAULT_SOURCE"
fi
case "$SOURCE_BIN" in
  /*) ;;
  *) handle_failure "build script did not output an absolute binary path: $SOURCE_BIN" ;;
esac
if [ ! -f "$SOURCE_BIN" ]; then
  handle_failure "runtime binary not found at $SOURCE_BIN"
fi

# Skip copy and signing when the destination is already up to date, same size, and validly signed.
if [ -f "$DEST" ] && [ ! "$DEST" -ot "$SOURCE_BIN" ]; then
  SRC_SIZE=$(stat -f %z "$SOURCE_BIN")
  DEST_SIZE=$(stat -f %z "$DEST")
  if [ "$SRC_SIZE" = "$DEST_SIZE" ] && codesign --verify --strict "$DEST" >/dev/null 2>&1; then
    exit 0
  fi
fi

mkdir -p "$DEST_DIR"
rm -f "$DEST"
ditto "$SOURCE_BIN" "$DEST"
chmod 755 "$DEST"

if [ "$SIGNING_ALLOWED" != "NO" ] && [ -n "$SIGN_IDENTITY" ]; then
  if [ ! -f "$ENTITLEMENTS" ]; then
    handle_failure "entitlements file not found at $ENTITLEMENTS"
  fi
  codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS" "$DEST"
fi
