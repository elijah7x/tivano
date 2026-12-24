#!/bin/bash
# Publishes a GitHub-only beta prerelease without touching the stable update feed or mirror.
# Run scripts/ship_beta.sh from a clean local beta branch. Never installs.
# beta is the permanent 4.0 line: the release-line check runs before anything is built or published.
set -euo pipefail

cd "$(dirname "$0")/.."
PROJECT="elijah7x/tivano"
step() { printf '\n==> %s\n' "$1"; }
fail() { echo "$1" >&2; exit 1; }
[ "$#" = 0 ] || fail "Usage: scripts/ship_beta.sh"
[ "$(git branch --show-current)" = beta ] || fail "Run from local branch beta."
[ -z "$(git status --porcelain)" ] || fail "Commit pending changes before shipping."
# beta is the 4.0 line and must still carry the Workspace feature behind its gate, with a 4.x
# MARKETING_VERSION (docs/packaging.md, "The stable line and the 4.0 beta line").
python3 scripts/release_line_checks.py --ref HEAD --expect beta \
  || fail "beta is not a 4.0-line tree; nothing was built or published."
VERSION=$(scripts/version.sh release full)
[[ "$VERSION" =~ ^([0-9]+\.[0-9]+\.[0-9]+)-beta\.([1-9][0-9]*)$ ]] || fail "Release version must be X.Y.Z-beta.N."
TITLE="Tivano ${BASH_REMATCH[1]} Beta ${BASH_REMATCH[2]}"
TAG="v$VERSION"
BETA_HEAD=$(git rev-parse HEAD)
TREE=$(git rev-parse 'HEAD^{tree}')
assert_beta() {
  [ "$(git branch --show-current)" = beta ] &&
  [ "$(git rev-parse HEAD)" = "$BETA_HEAD" ] &&
  [ -z "$(git status --porcelain)" ] || fail "Beta checkout changed; artifacts retained."
}
require_new_tag() {
  if git show-ref --verify --quiet "refs/tags/$TAG"; then fail "$TAG already exists locally."; fi
  local refs
  refs=$(git ls-remote origin "refs/tags/$TAG") || fail "Could not read remote tags."
  [ -z "$refs" ] || fail "$TAG already exists remotely."
}
require_new_tag
NOTES=$(mktemp -t tivano-beta-notes)
trap 'rm -f "$NOTES"' EXIT
python3 - "$VERSION" <<'PY'
import re, sys
from pathlib import Path
text = Path('CHANGELOG.md').read_text(encoding='utf-8')
if not re.search(r'^## \[' + re.escape(sys.argv[1]) + r'\] - [0-9]{4}-[0-9]{2}-[0-9]{2}\s*$', text, re.M):
    sys.exit('Missing dated beta changelog section (## [X.Y.Z-beta.N] - YYYY-MM-DD).')
PY
python3 scripts/build_changelog.py --section "$VERSION" > "$NOTES" || fail "No ## [$VERSION] section in CHANGELOG.md. Add one before shipping."
[ -s "$NOTES" ] || fail "Empty release notes for $VERSION."
if ! grep -qE '^## (New features|Bug fixes|Refinements)' "$NOTES"; then
  fail "CHANGELOG.md section [$VERSION] needs at least one of: ### New features, ### Bug fixes, ### Refinements."
fi
step "Fetching origin"
git fetch origin --prune --quiet
step "Building $TITLE"
scripts/release.sh
assert_beta
require_new_tag
step "Creating the public beta commit"
REMOTE_MAIN=$(git ls-remote --exit-code origin refs/heads/main | awk '{print $1}')
[ -n "$REMOTE_MAIN" ] || fail "Remote main is missing."
# Fetch its object if main advanced while the notarized build was running.
git fetch --quiet origin "$REMOTE_MAIN"
assert_beta
# Another channel may have published while this one built; recheck against this DMG.
python3 scripts/build_number.py check --fetch --exclude-tag "$TAG" --dmg "build.noindex/Tivano-$VERSION.dmg"
PUBLIC_COMMIT=$(printf '%s\n' "$TITLE" | git commit-tree "$TREE" -p "$REMOTE_MAIN")
git tag -a "$TAG" "$PUBLIC_COMMIT" -m "$TITLE"
step "Pushing $TAG to $PROJECT"
git push origin "refs/tags/$TAG"
step "Publishing $TITLE"
scripts/publish_release.sh "build.noindex/Tivano-$VERSION.dmg"
printf '\nShipped %s from beta %s. GitHub-only prerelease.\n' "$TAG" "$BETA_HEAD"
