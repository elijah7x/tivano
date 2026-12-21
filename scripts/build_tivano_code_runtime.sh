#!/usr/bin/env bash
# Builds the Tivano Code runtime (runtime/tivano-code, Pi SDK sidecar) into one Bun-compiled
# executable. Prints the absolute binary path as the last stdout line. Signs it with the team's
# Developer ID Application identity and hardened runtime (Bun's own ad hoc signature is invalid
# on macOS and the binary is killed at launch); the app build re-signs the embedded copy with a
# secure timestamp (scripts/embed_tivano_code_runtime.sh).
#
# Usage: scripts/build_tivano_code_runtime.sh [--output DIR]
#   --output DIR   where tivano-code-runtime is written (default: build.noindex/tivano-code-runtime)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME_DIR="$ROOT/runtime/tivano-code"
OUT="$ROOT/build.noindex/tivano-code-runtime"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--output needs a directory" >&2; exit 64; }
      OUT="$2"
      shift 2
      ;;
    --output=*)
      OUT="${1#--output=}"
      [[ -n "$OUT" ]] || { echo "--output needs a directory" >&2; exit 64; }
      shift
      ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      exit 64
      ;;
  esac
done

find_bun() {
  local candidate
  if [[ -n "${BUN:-}" ]]; then
    if [[ -x "$BUN" ]]; then
      echo "$BUN"
      return 0
    fi
    candidate="$(command -v "$BUN" 2>/dev/null || true)"
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  fi
  candidate="$(command -v bun 2>/dev/null || true)"
  if [[ -n "$candidate" && -x "$candidate" ]]; then
    echo "$candidate"
    return 0
  fi
  for candidate in "$HOME/.bun/bin/bun" /opt/homebrew/bin/bun; do
    if [[ -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

if ! BUN_BIN="$(find_bun)"; then
  echo "bun not found: install Bun (https://bun.sh) to build the Tivano Code runtime" >&2
  exit 2
fi

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
BIN="$OUT/tivano-code-runtime"

cd "$RUNTIME_DIR"

if [[ ! -f bun.lock ]]; then
  echo "runtime/tivano-code/bun.lock is missing: run \`bun install\` in runtime/tivano-code once to create it" >&2
  exit 1
fi

STAMP="node_modules/.tivano-install-stamp"
if [[ ! -d node_modules || ! -f "$STAMP" || bun.lock -nt "$STAMP" || package.json -nt "$STAMP" ]]; then
  # Installs exactly the locked dependency tree; lifecycle scripts never run.
  "$BUN_BIN" install --frozen-lockfile --ignore-scripts >&2
  touch "$STAMP"
fi

# The same Developer ID lookup as scripts/quick_run.sh, deduplicated like the scale harness
# (one certificate is listed once per keychain that holds it): never ad hoc.
TEAM_ID=$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([A-Z0-9]{10})[[:space:]]*$/\1/p' "$ROOT/config/dev.xcconfig")
if [[ -z "$TEAM_ID" ]]; then
  echo "expected a 10-character DEVELOPMENT_TEAM in config/dev.xcconfig" >&2
  exit 3
fi
IDENTITIES=$(security find-identity -v -p codesigning | sed -nE "s/^[[:space:]]*[0-9]+\) ([0-9A-F]{40}) \"Developer ID Application: .*\($TEAM_ID\)\".*/\1/p" | sort -u)
if [[ "$(printf '%s\n' "$IDENTITIES" | sed '/^$/d' | wc -l | tr -d ' ')" != "1" ]]; then
  echo "expected one usable Developer ID Application identity for team $TEAM_ID to sign the runtime" >&2
  exit 3
fi
ENTITLEMENTS="$ROOT/config/tivano-code-runtime.entitlements"

if [[ -x "$BIN" ]] && codesign --verify --strict "$BIN" >/dev/null 2>&1 \
  && [[ -z "$(find src package.json bun.lock "$STAMP" "$ENTITLEMENTS" "$ROOT/scripts/build_tivano_code_runtime.sh" -newer "$BIN" -print -quit)" ]]; then
  echo "up to date"
  echo "$BIN"
  exit 0
fi

TMP_BIN="$BIN.tmp.$$"
trap 'rm -f "$TMP_BIN"' EXIT

# No runtime autoload of .env or bunfig.toml from the working directory: the runtime environment
# is exactly what Tivano passes. The codemode worker is the one extra entrypoint; --root keeps it at the
# relative path Pi starts it by (./src/extensions/codemode/worker.ts). Pi's image-resize worker only runs with images.autoResize (off in the runtime) and
# falls back in-process.
# --minify: about 5 MB less on disk and in memory (measured); --bytecode is not used, as Pi's
# ESM output (import.meta) does not load as bytecode.
"$BUN_BIN" build --compile --minify \
  --target=bun-darwin-arm64 \
  --root . \
  --no-compile-autoload-dotenv \
  --no-compile-autoload-bunfig \
  ./src/main.ts ./src/extensions/codemode/worker.ts \
  --outfile "$TMP_BIN" >&2

codesign --force --sign "$IDENTITIES" --options runtime --timestamp=none \
  --entitlements "$ENTITLEMENTS" "$TMP_BIN" >&2
codesign --verify --strict "$TMP_BIN" >&2

mv -f "$TMP_BIN" "$BIN"
trap - EXIT
echo "$BIN"
