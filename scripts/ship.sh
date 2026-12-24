#!/bin/bash
#
# Releases local main in one command:
#   1. Prepares config/dev.xcconfig, config/release.xcconfig and CHANGELOG.md
#      in one "Prepare Tivano x.y.z" commit on local main (unless already prepared).
#   2. scripts/release.sh builds, notarizes and packages that commit.
#   3. Pushes local main to origin/main if needed.
#   4. scripts/publish_release.sh tags and publishes the notarized DMG.
#
#   scripts/ship.sh [x.y.z]
#
# Without an argument, ships Dev's version from config/dev.xcconfig on main; with an
# explicit X.Y.Z argument, ships that version. Each step skips when already done, so
# a failed run can be repeated. Build-host CI gate runs only when
# TIVANO_REQUIRE_CI_GATE=1. Never installs, quits or launches an app; Release is
# updated through its own updater.
#
# main is the stable line: scripts/release_line_checks.py --expect stable runs before anything is
# prepared, built or pushed, so a stable release never carries the 4.0-only Workspace feature.
set -euo pipefail

cd "$(dirname "$0")/.."
step() { printf '\n==> %s\n' "$1"; }
fail() { echo "$1" >&2; exit 1; }

REQUESTED_VERSION=""
if [ "$#" -gt 1 ]; then
  fail "Usage: scripts/ship.sh [x.y.z]"
elif [ "$#" -eq 1 ]; then
  REQUESTED_VERSION="$1"
  [[ "$REQUESTED_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || fail "Version must be numeric X.Y.Z (got: $REQUESTED_VERSION)."
fi

checkout_of() {
  git -c core.quotePath=false worktree list --porcelain | awk -v ref="refs/heads/$1" '
    /^worktree / { path = substr($0, 10) }
    $0 == "branch " ref && !found { print path; found = 1 }'
}
version_in() { git show "$1:config/$2.xcconfig" | sed -nE 's/^MARKETING_VERSION[[:space:]]*=[[:space:]]*([0-9.]+)[[:space:]]*$/\1/p'; }
newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }

COMMON_DIR=$(cd "$(git rev-parse --git-common-dir)" && pwd -P)
TEMP_ROOT="$COMMON_DIR/tivano-worktrees.noindex"
[ ! -L "$TEMP_ROOT" ] || fail "Temporary root is a symlink: $TEMP_ROOT"
if [ -e "$TEMP_ROOT" ]; then
  [ -d "$TEMP_ROOT" ] || fail "Temporary root is not a directory: $TEMP_ROOT"
else
  mkdir "$TEMP_ROOT"
fi
root_identity() {
  python3 - "${1:-$TEMP_ROOT}" <<'PY'
import os, sys
path = sys.argv[1]
if os.path.realpath(path) != path or not os.path.isdir(path):
    sys.exit("Unsafe temporary root: " + path)
stat = os.stat(path)
print(f"{stat.st_dev}:{stat.st_ino}")
PY
}
ROOT_ID=$(root_identity) || fail "Invalid temporary root."
assert_temp_root() {
  [ "$(root_identity)" = "$ROOT_ID" ] || fail "Temporary root identity changed."
}

# Serialize releases sharing the common-dir; never reclaim an interrupted lock blindly.
SHIP_LOCK="$TEMP_ROOT/ship.lock"
mkdir "$SHIP_LOCK" 2>/dev/null || fail "Another release or an interrupted lock exists at $SHIP_LOCK. Inspect it before retrying."
LOCK_ID=$(root_identity "$SHIP_LOCK") || fail "Invalid release lock."
release_lock() {
  python3 - "$SHIP_LOCK" "$LOCK_ID" <<'PY'
import os, sys
path, identity = sys.argv[1:]
try:
    stat = os.lstat(path)
    if not os.path.islink(path) and f"{stat.st_dev}:{stat.st_ino}" == identity:
        os.rmdir(path)
except OSError as error:
    print(f"Release lock retained at {path}: {error}", file=sys.stderr)
PY
}
trap 'status=$?; trap - EXIT; release_lock; exit "$status"' EXIT

# Check both Git's registration and the on-disk identity, including replacement paths.
worktree_identity() {
  assert_temp_root
  python3 - "$1" "$2" "$COMMON_DIR" <<'PY'
import os, subprocess, sys
path, branch, common = sys.argv[1:]
def git(*args):
    return subprocess.check_output(["git", "-C", path, *args], text=True).strip()
try:
    if os.path.realpath(path) != path or os.path.islink(os.path.join(path, ".git")):
        raise ValueError("symlink or nonphysical path")
    records = subprocess.check_output(["git", "worktree", "list", "--porcelain", "-z"]).split(b"\0\0")
    matches = [r.split(b"\0") for r in records if r.split(b"\0")[0] == os.fsencode("worktree " + path)]
    expected = os.fsencode("branch refs/heads/" + branch) if branch != "detached" else b"detached"
    if len(matches) != 1 or expected not in matches[0] or any(
        f.startswith((b"locked", b"prunable")) for f in matches[0]
    ):
        raise ValueError("unexpected worktree registration")
    if git("rev-parse", "--show-toplevel") != path:
        raise ValueError("unexpected worktree root")
    actual = git("rev-parse", "--git-common-dir")
    if os.path.realpath(os.path.join(path, actual)) != common:
        raise ValueError("different common directory")
    if branch == "detached":
        if subprocess.run(["git", "-C", path, "symbolic-ref", "-q", "HEAD"], stdout=subprocess.DEVNULL).returncode != 1:
            raise ValueError("HEAD is not detached")
    elif git("symbolic-ref", "HEAD") != "refs/heads/" + branch:
        raise ValueError("unexpected branch")
    admin = os.path.realpath(os.path.join(path, git("rev-parse", "--git-dir")))
    print(":".join(str(n) for p in (path, os.path.join(path, ".git"), admin)
                   for n in (os.lstat(p).st_dev, os.lstat(p).st_ino)))
except (OSError, ValueError, subprocess.CalledProcessError) as error:
    sys.exit(f"Unsafe worktree {path}: {error}")
PY
}
assert_clean() {
  local changes
  changes=$(git -C "$1" status --porcelain --untracked-files=all) \
    || fail "Could not inspect worktree changes: $1"
  [ -z "$changes" ] || fail "Worktree has user changes: $1"
}
assert_unused_path() {
  assert_temp_root
  [ ! -e "$1" ] && [ ! -L "$1" ] || fail "Unknown existing path: $1"
  if git -c core.quotePath=false worktree list --porcelain | grep -Fx "worktree $1" > /dev/null; then
    fail "Missing but registered worktree: $1"
  fi
}
MAIN_CHECKOUT=$(checkout_of main)
[ -n "$MAIN_CHECKOUT" ] || fail "main needs a local checkout."
MAIN_ID=$(worktree_identity "$MAIN_CHECKOUT" main) || fail "Invalid main checkout."
assert_clean "$MAIN_CHECKOUT"
MAIN_START=$(git rev-parse main)

# The stable line check comes first: nothing is prepared, built or published from a main that
# carries 4.0-only paths or identifiers (docs/packaging.md, "The stable line and the 4.0 beta line").
step "Checking that main is the stable line"
python3 "$MAIN_CHECKOUT/scripts/release_line_checks.py" --ref main --expect stable \
  || fail "main is not a stable-line tree; nothing was prepared, built or published. Only main merges into beta, never beta into main."

step "Checking main and versions"
git fetch origin --prune --tags --quiet
[ "$(git rev-parse main)" = "$MAIN_START" ] || fail "Local main moved during fetch. Resolve that first."
git merge-base --is-ancestor origin/main "$MAIN_START" \
  || fail "Local main is behind or diverged from origin/main. Sync with origin/main first."
if [ "${TIVANO_REQUIRE_CI_GATE:-}" = 1 ]; then
  step "Checking build-host CI for main"
  python3 scripts/ci_gate.py check "$MAIN_START" \
    || fail "Build-host CI gate failed. Run python3 scripts/ci_gate.py kick, then python3 scripts/ci_gate.py check --wait before retrying."
fi
if [ -n "$REQUESTED_VERSION" ]; then
  VERSION="$REQUESTED_VERSION"
else
  VERSION=$(version_in main dev)
fi
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || fail "Could not determine numeric X.Y.Z release version (got: $VERSION)."
TAG="v$VERSION"
# Only tags in main's history count; tags inherited from upstream Droppy do not.
LAST=$(git tag --merged origin/main -l 'v[0-9]*' --sort=-v:refname | awk '/^v[0-9]+\.[0-9]+\.[0-9]+$/ && !found { print; found = 1 }')
if git rev-parse -q --verify "refs/tags/$TAG" > /dev/null; then
  [ "$(git rev-parse "$TAG^{tree}")" = "$(git rev-parse "main^{tree}")" ] \
    || fail "$TAG already exists for other code. Advance the version on main or pass a newer X.Y.Z, then ship."
elif [ -n "$LAST" ] && ! newer "$VERSION" "${LAST#v}"; then
  fail "Version $VERSION is not newer than $LAST. Advance the version on main or pass a newer X.Y.Z."
fi

WORK="$TEMP_ROOT/ship-$VERSION"
PREP_WORK="$WORK-prepare-$$"
PREP_OWNED=0
BUILD_OWNED=0
PREP_ID=""
BUILD_ID=""
PREP_COMMIT=""
BUILD_OUTPUTS=""
release_outputs() {
  python3 - "$WORK" "$VERSION" "$1" "${2:-}" <<'PY'
import hashlib, json, os, subprocess, sys
root, version, action, expected = sys.argv[1:]
allowed = {f"build.noindex/Tivano-{version}.dmg"}
allowed.update("build.noindex/public-release/" + name for name in (
    "archive.log", "export.log", "ExportOptions.plist",
    "Tivano.zip.notary-submit.json", f"Tivano-{version}.dmg.notary-submit.json"))
try:
    paths = subprocess.check_output(["git", "-C", root, "ls-files", "--others",
                                    "--ignored", "--exclude-standard", "-z"]).split(b"\0")
    snapshot = {}
    for raw in filter(None, paths):
        name = os.fsdecode(raw)
        path = os.path.join(root, name)
        if name not in allowed or os.path.realpath(path) != path or not os.path.isfile(path):
            sys.exit("Unknown ignored content retained: " + path)
        stat = os.stat(path)
        with open(path, "rb") as stream:
            digest = hashlib.sha256()
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
            digest = digest.hexdigest()
        snapshot[name] = [stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns, digest]
    encoded = json.dumps(snapshot, sort_keys=True)
    if action == "capture":
        print(encoded)
    elif encoded != expected:
        sys.exit("Release outputs changed; retained: " + root)
    else:
        for name in snapshot:
            os.unlink(os.path.join(root, name))
        for name in ("build.noindex/public-release", "build.noindex"):
            try:
                os.rmdir(os.path.join(root, name))
            except OSError:
                pass
except (OSError, subprocess.CalledProcessError) as error:
    sys.exit(str(error))
PY
}
report_retained() {
  status=$?
  trap - EXIT
  for kind in PREP BUILD; do
    case "$kind" in
      PREP) owned=$PREP_OWNED; path=$PREP_WORK ;;
      BUILD) owned=$BUILD_OWNED; path=$WORK ;;
    esac
    if [ "$owned" = 1 ]; then
      echo "Release exited ($status); retained $kind worktree: $path" >&2
      git -C "$path" rev-parse HEAD >&2 || true
    fi
  done
  release_lock
  exit "$status"
}
trap report_retained EXIT

assert_main_at() {
  [ "$(checkout_of main)" = "$MAIN_CHECKOUT" ] \
    && [ "$(worktree_identity "$MAIN_CHECKOUT" main)" = "$MAIN_ID" ] \
    && [ "$(git rev-parse main)" = "$1" ] \
    && [ "$(git -C "$MAIN_CHECKOUT" rev-parse HEAD)" = "$1" ] || fail "main moved or its checkout identity changed."
  assert_clean "$MAIN_CHECKOUT"
}
remove_owned_worktree() {
  local path="$1" branch="$2" identity="$3" commit="$4" ignored changes
  changes=$(git -C "$path" status --porcelain --untracked-files=all) || {
    echo "Could not inspect changes; worktree retained: $path" >&2
    return 1
  }
  if [ "$(worktree_identity "$path" "$branch")" != "$identity" ] \
    || [ "$(git -C "$path" rev-parse HEAD)" != "$commit" ] \
    || [ -n "$changes" ]; then
    echo "Changed worktree retained: $path" >&2
    return 1
  fi
  ignored=$(git -C "$path" ls-files --others --ignored --exclude-standard) || {
    echo "Could not inspect ignored contents; worktree retained: $path" >&2
    return 1
  }
  if [ -n "$ignored" ]; then
    # Only outputs observed after our fresh build are eligible, never a reused directory.
    if [ "$path" != "$WORK" ] || [ "$BUILD_OWNED" != 1 ] || [ -z "$BUILD_OUTPUTS" ]; then
      echo "Ignored contents require inspection; worktree retained: $path" >&2
      return 1
    fi
    release_outputs remove "$BUILD_OUTPUTS" || return 1
  fi
  git worktree remove "$path" || {
    echo "Worktree could not be safely removed; retained: $path" >&2
    return 1
  }
}
assert_main_at "$MAIN_START"

PREPARE=full
if [ "$(version_in main release)" = "$VERSION" ] \
  && [ "$(version_in main dev)" = "$VERSION" ] \
  && git show main:CHANGELOG.md | awk -v prefix="## [$VERSION]" 'index($0, prefix) == 1 { found = 1 } END { exit !found }'; then
  if git show main:CHANGELOG.md | python3 -c '
import re, sys
text = sys.stdin.read()
m = re.search(r"^## \[Unreleased\]\n(.*?)(?=^## \[)", text, re.S | re.M)
sys.exit(0 if m and re.search(r"^### ", m.group(1), re.M) else 1)'; then
    fail "CHANGELOG.md has new entries under ## [Unreleased] after $VERSION was prepared. Advance the version or pass a newer X.Y.Z before shipping."
  fi
  TAG_COMMIT=$(git rev-parse -q --verify "refs/tags/$TAG^{commit}" 2>/dev/null || true)
  [ "$(git log -1 --format=%s main)" = "Prepare Tivano $VERSION" ] \
    || { [ -n "$TAG_COMMIT" ] && [ "$TAG_COMMIT" = "$MAIN_START" ]; } \
    || fail "main advanced past Prepare Tivano $VERSION without changing version. Advance the version or pass a newer X.Y.Z before shipping."
  step "main already prepared for $VERSION"
  PREPARE=""
  # A Beta or Preview published after this Prepare (so publishing refused its build) leaves an
  # untagged Prepare whose build is no longer the highest: take the next one in a new Prepare
  # commit, which this check accepts on the next run. Tags are fresh from the fetch above.
  if [ -z "$TAG_COMMIT" ] \
    && ! python3 "$MAIN_CHECKOUT/scripts/build_number.py" check --exclude-tag "$TAG" > /dev/null 2>&1; then
    PREPARE=build
  fi
fi
if [ "$PREPARE" = full ]; then
  step "Preparing $VERSION on main"
  git show main:CHANGELOG.md | python3 -c '
import re, sys
text = sys.stdin.read()
m = re.search(r"^## \[Unreleased\]\n(.*?)(?=^## \[)", text, re.S | re.M)
sys.exit(0 if m and re.search(r"^### ", m.group(1), re.M) else 1)' \
    || fail "CHANGELOG.md has nothing under ## [Unreleased]. Add release notes there before shipping."
elif [ "$PREPARE" = build ]; then
  step "Taking a newer build number for $VERSION on main"
fi
if [ -n "$PREPARE" ]; then
  assert_unused_path "$PREP_WORK"
  assert_main_at "$MAIN_START"
  PREP_BASE=$MAIN_START
  git worktree add --detach --quiet "$PREP_WORK" "$PREP_BASE"
  PREP_OWNED=1
  PREP_ID=$(worktree_identity "$PREP_WORK" detached) || fail "Invalid preparation worktree."
  (
    cd "$PREP_WORK"
    if [ "$PREPARE" = build ]; then
      python3 scripts/set_version.py release "$VERSION"
      git add config/release.xcconfig
      git commit --quiet -m "Prepare Tivano $VERSION" \
        -m "Release takes the next build number; a newer build was published after $VERSION was prepared."
      exit 0
    fi
    if [ "$(version_in HEAD dev)" != "$VERSION" ]; then
      python3 scripts/set_version.py dev "$VERSION"
    fi
    python3 scripts/set_version.py release "$VERSION"
    THANKS=$(python3 scripts/release_credits.py | python3 -c 'import sys; print(sys.stdin.read().strip())')
    [ -n "$THANKS" ] || THANKS="- No outside contributors."
    python3 - "$VERSION" "$(date +%F)" "$THANKS" <<'PY'
import re, sys
from pathlib import Path
version, day, thanks = sys.argv[1:]
path = Path("CHANGELOG.md")
text = path.read_text()
m = re.search(r"^## \[Unreleased\]\n(.*?)(?=^## \[)", text, re.S | re.M)
body = m.group(1).strip()
if "### Thanks" not in body:
    body += "\n\n" + (thanks if thanks.startswith("### Thanks\n") else "### Thanks\n\n" + thanks)
path.write_text(text[:m.start()] + f"## [Unreleased]\n\n## [{version}] - {day}\n\n{body}\n\n" + text[m.end():])
PY
    git add config/dev.xcconfig config/release.xcconfig CHANGELOG.md
    git commit --quiet -m "Prepare Tivano $VERSION" -m "Release takes version $VERSION; the Unreleased changelog becomes $VERSION."
  )
  assert_main_at "$PREP_BASE"
  [ "$(worktree_identity "$PREP_WORK" detached)" = "$PREP_ID" ] || fail "Preparation identity changed."
  assert_clean "$PREP_WORK"
  PREP_COMMIT=$(git -C "$PREP_WORK" rev-parse HEAD)
  git -C "$MAIN_CHECKOUT" merge --ff-only --quiet "$PREP_COMMIT" \
    || fail "main moved while preparing; rerun."
  assert_main_at "$PREP_COMMIT"
  if remove_owned_worktree "$PREP_WORK" detached "$PREP_ID" "$PREP_COMMIT"; then
    PREP_OWNED=0
  fi
fi
MAIN_COMMIT=${PREP_COMMIT:-$MAIN_START}
assert_main_at "$MAIN_COMMIT"
MAIN_TREE=$(git rev-parse "$MAIN_COMMIT^{tree}")
(cd "$MAIN_CHECKOUT" && python3 scripts/release_credits.py --range-base > /dev/null)
assert_main_unchanged() {
  assert_main_at "$MAIN_COMMIT"
}

DMG="$WORK/build.noindex/Tivano-$VERSION.dmg"
if [ -e "$WORK" ] || [ -L "$WORK" ]; then
  BUILD_ID=$(worktree_identity "$WORK" detached) || fail "Invalid existing build worktree."
  [ "$(git -C "$WORK" rev-parse HEAD)" = "$MAIN_COMMIT" ] \
    && [ "$(git -C "$WORK" rev-parse 'HEAD^{tree}')" = "$MAIN_TREE" ] \
    || fail "Existing build worktree has another commit; retained at $WORK."
  assert_clean "$WORK"
else
  assert_unused_path "$WORK"
fi
if [ -f "$DMG" ] && xcrun stapler validate "$DMG" > /dev/null 2>&1 \
  && [ "$(git -C "$WORK" rev-parse 'HEAD^{tree}')" = "$MAIN_TREE" ]; then
  step "Notarized DMG for $VERSION already built"
else
  step "Building and notarizing $VERSION"
  assert_main_unchanged
  if [ ! -d "$WORK" ]; then
    assert_unused_path "$WORK"
    git worktree add --detach --quiet "$WORK" "$MAIN_COMMIT"
    BUILD_OWNED=1
    BUILD_ID=$(worktree_identity "$WORK" detached) || fail "Invalid build worktree."
  fi
  [ "$(worktree_identity "$WORK" detached)" = "$BUILD_ID" ] \
    && [ "$(git -C "$WORK" rev-parse HEAD)" = "$MAIN_COMMIT" ] || fail "Build worktree moved."
  assert_clean "$WORK"
  if [ "$BUILD_OWNED" = 1 ]; then
    [ ! -e "$WORK/build.noindex" ] && [ ! -L "$WORK/build.noindex" ] \
      || fail "Unexpected build output path in fresh worktree."
  fi
  (cd "$WORK" && scripts/release.sh)
  if [ "$BUILD_OWNED" = 1 ]; then
    BUILD_OUTPUTS=$(release_outputs capture) || {
      BUILD_OUTPUTS=""
      echo "Build outputs include unknown contents; cleanup will retain $WORK." >&2
    }
  fi
fi

assert_main_unchanged
[ "$(worktree_identity "$WORK" detached)" = "$BUILD_ID" ] \
  && [ "$(git -C "$WORK" rev-parse HEAD)" = "$MAIN_COMMIT" ] || fail "Build worktree identity changed."
assert_clean "$WORK"

if [ "$(git rev-parse origin/main)" != "$MAIN_COMMIT" ]; then
  step "Pushing main to origin"
  assert_main_unchanged
  git -C "$MAIN_CHECKOUT" push origin refs/heads/main:refs/heads/main
  [ "$(git rev-parse origin/main)" = "$MAIN_COMMIT" ] \
    || fail "origin/main did not advance to $MAIN_COMMIT after push."
else
  step "origin/main already at $MAIN_COMMIT"
fi

assert_main_unchanged
[ "$(worktree_identity "$WORK" detached)" = "$BUILD_ID" ] \
  && [ "$(git -C "$WORK" rev-parse HEAD)" = "$MAIN_COMMIT" ] || fail "Build worktree identity changed."
assert_clean "$WORK"
step "Publishing $TAG"
"$MAIN_CHECKOUT/scripts/publish_release.sh" "$DMG"

step "Cleaning up"
if [ "$BUILD_OWNED" = 1 ]; then
  if remove_owned_worktree "$WORK" detached "$BUILD_ID" "$MAIN_COMMIT"; then
    BUILD_OWNED=0
  fi
else
  echo "Reused build worktree retained at $WORK."
fi
printf '\nShipped %s from main %s. Update Release through its own updater.\n' "$TAG" "$MAIN_COMMIT"
