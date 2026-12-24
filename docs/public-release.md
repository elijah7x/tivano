# Public releases

Tivano is distributed outside the Mac App Store as an Apple-silicon DMG.
Local Release and Dev packages use the same Developer ID Application team.
A distributable release also needs Apple notarization; a signature alone is
not a notarization ticket.

## Release downloads

Upload exactly one app installer per GitHub Release: the notarized
`Tivano-<version>.dmg`. Its label includes the `.dmg` extension, Apple silicon,
and notarization status. Release notes start with a direct DMG download link.
Do not upload App ZIP files, including from ad-hoc completion scripts; local
package ZIPs and the temporary ZIP submitted to Apple remain local.

GitHub automatically adds **Source code (zip)** and **Source code (tar.gz)**
for the release tag. They are not uploaded assets and cannot be deleted or
hidden through the release-asset API. Keep the tag and leave these archives
alone; the notes explain that they are source snapshots, not app installers.
See [GitHub's release documentation](https://docs.github.com/en/repositories/releasing-projects-on-github/about-releases).

## Static update feeds and the 1.0.2 transition

Update metadata is separate from the brand website. Ordinary users do not need a
GitHub account or token. The current updater requests the configured public mirror,
[GitHub Pages feed](https://elijah7x.github.io/tivano/updates.json), and
[raw feed](https://raw.githubusercontent.com/elijah7x/tivano/gh-pages/updates.json)
concurrently with a bounded response window. It selects the highest successfully
observed version; a source outside the window remains unknown. Pages and raw
content share GitHub infrastructure. See [mirror operations](operations/aliyun-update-mirror.md)
for the trusted installer origins, deadline and retry contract.

When static sources fail or are older than a known cached version, the existing
GitHub Releases API is the fallback. It may reuse the edition's Keychain token or
local GitHub CLI login, including login-shell environment credentials; it respects
the CLI opt-out and never sends tokens to static feeds or installer hosts.

The versioned JSON schema is `{ "schema_version": 1, "releases": [...] }`.
Release fields match the Releases API, with a `sha256` field on the DMG asset.
The client rejects malformed/unknown feeds, missing digests, unexpected installer
URLs, drafts/prereleases and future releases, then tries the next source. It
checks SHA-256 before mounting, then retains the Developer ID team, bundle-ID,
version and Gatekeeper checks. A stale static feed does not replace a newer
locally cached release. The checksum is not an independent signature: the signed
app/Gatekeeper checks remain the authenticity boundary.

`gh-pages` contains published metadata only, independently of app source. The
publisher uses GitHub's Git Database API, refuses version rollback/concurrent
writes, never force-updates refs, and does not alter `main` or disable the
local pre-push hook. GitHub Pages must remain on `gh-pages` at `/`, without a
custom domain; a different existing configuration stops publication for review.

After uploading and publishing the notarized DMG, `publish_release.sh` runs:

```bash
python3 scripts/publish_update_feed.py --tag vX.Y.Z --dmg path/to/Tivano-X.Y.Z.dmg
```

It checks the published stable release, asset name/size and GitHub's SHA-256
digest against the local DMG before advancing the feed. Pages deploys
asynchronously. If feed publication fails after the release goes live, rerun
this command alone: do not re-upload the DMG or recreate its release/tag.
Verify both public JSON URLs after the Pages build completes. Initial Pages
setup uses `--enable-pages`; `--output path/to/updates.json` generates a local
manifest without publishing or enabling Pages.

**1.0.2 and earlier have hard-coded API checks.** A new static feed cannot
remotely change their executable. Keep the repository public, the Releases API,
`v*` tags and `Tivano-<version>.dmg` assets available. They can install the first
version containing the new updater through their original path; all subsequent
checks use the static feeds. An old client already returning API 403 must wait
for its IP quota to reset, use another network, or manually install that
transition version from the public Releases page. Signing into GitHub does not
change old updater code. The static-feed bootstrap describes the existing 1.0.2
installer; it does not itself ship the new updater. Shipping requires the normal
explicitly authorized release process.

## Apple account and local setup

Wait for Apple Developer Program membership to become active. A purchase
acknowledgement alone does not establish active membership. Check enrollment
in the [Apple Developer account](https://developer.apple.com/account/).

Once active:

1. Find the membership's ten-character Team ID.
2. Create a **Developer ID Application** certificate in Xcode or the developer
   account and install it with its matching private key on the build Mac.
   A DMG containing an app does not need a Developer ID Installer certificate.
3. Save notarization credentials in this Mac's Keychain. The Apple ID method
   uses an app-specific password, entered at the command's secure prompt:

   ```bash
   xcrun notarytool store-credentials "Notarize" \
     --apple-id "YOUR_APPLE_ID" --team-id "YOUR_TEAM_ID"
   ```

   Do not add `--password` to shell history or commit credentials. An App Store
   Connect API key is another supported authentication option.
4. Confirm the local identity and profile:

   ```bash
   security find-identity -v -p codesigning
   xcrun notarytool history --keychain-profile "Notarize"
   ```

Apple references: [Developer ID certificates](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/)
and [notarytool credentials](https://developer.apple.com/documentation/technotes/tn3147-migrating-to-the-latest-notarization-tool).

Before archiving, run `scripts/release.sh --preflight`. It checks the signing
team against the updater, requires exactly one matching Developer ID identity,
and validates the saved notarization profile. It does not build or install.

The release build also requires Xcode and XcodeGen.

## Repository changes required before the first release

- Keep the maintainer's Team ID consistent in `config/release.xcconfig`,
  `scripts/release.sh`, and `AppUpdater`'s signature requirement. Keep the Developer ID,
  hardened-runtime, timestamp, bundle-ID, Team-ID, and Gatekeeper checks.
- Local `main` is the single code source for releases. Build from its fixed
  `Prepare` commit on `main`, fast-forward push `origin/main`, and run
  `publish_release.sh` from that clean `main` checkout. Push `main` to `origin`
  only with explicit push authorization or as part of an explicit release
  request (`scripts/ship.sh`); a tag does not update `main`.
- Stable releases come from the stable line only. `scripts/ship.sh` and
  `scripts/ship_preview.sh` run `scripts/release_line_checks.py --expect stable`
  before anything is prepared, built or published, and `scripts/ship_beta.sh`
  runs it with `--expect beta`; a failed check blocks the release. See
  [the stable line and the 4.0 beta line](packaging.md#the-stable-line-and-the-40-beta-line).
- By default, `scripts/ship.sh` adopts the current version in
  `config/dev.xcconfig` (`scripts/set_version.py release catch-up-dev`), or uses
  an explicitly passed `x.y.z` (`scripts/ship.sh x.y.z`, aligning both
  `config/dev.xcconfig` and `config/release.xcconfig`). The release version must
  be strictly newer than the previous stable release tag on `main`, and its build
  number must be above every published Stable, Beta, and Preview build (see
  the build-number rule in [packaging](packaging.md)).
- Add a dated `## [x.y.z]` changelog section with release notes and `### Thanks`,
  following the all-channel Release-note prose standard in
  [docs/packaging.md](packaging.md) (`## [3.0.0]` benchmark); tighten
  `## [Unreleased]` as well as Preview/Beta sections to that standard before
  shipping. Run `python3 scripts/release_credits.py`; it inspects commits
  directly on `main` from the previous stable `vX.Y.Z` tag to `HEAD`
  (`<prev-stable-tag>..HEAD`) to list outside contributors, and
  `publish_release.sh` runs `release_credits.py --check` before publishing.
- Review the local push policy: the tracked `.githooks/pre-push` guard enforces
  fast-forward-only pushes on `main` (and optional `preview` or `beta`), rejects
  history rewrites and pre-migration root ancestry so legacy history cannot flow
  back, permits `v*` tags only when they point at `origin/main` (or a
  reviewed preview or beta commit), and refuses `main`, `preview`, stable tags
  and preview tags whose tree carries a 4.0-only path
  (`config/beta-only-paths.txt`). Do not disable the hook or use `--no-verify`.
- Review the DMG appearance and run a first-install and update smoke check on
  a machine that has not trusted the local development certificate. Confirm
  launch, provider login, permissions, and localization. Changes
  from local to Developer ID signing can require new privacy grants.

## Public repository presentation

Before changing visibility, update the GitHub description to describe Tivano
rather than a private working copy. Set a homepage only after verifying the
public product site. Repository metadata changes require explicit authorization.
Keep upstream attribution and trademark contacts intact. Issue and pull-request
templates in `.github/` help collect reproducible reports without credentials
or private conversation content.

## Build, notarize, and publish

`scripts/release.sh` archives Release, exports Developer ID signing, verifies
its signature, notarizes the app, staples its ticket, creates and signs the
DMG, notarizes and staples the DMG, and assesses it with Gatekeeper. It does
not install, quit or launch anything; the owner updates Release through the
in-app updater. `scripts/install_app.sh` installs a build only on request.

An explicit release request runs the single-mainline pipeline from the `main`
checkout:

```bash
scripts/ship.sh [x.y.z]
```

1. **Prepare on `main`:** sets the release version (defaulting to the current
   `config/dev.xcconfig` version, or using the explicit `x.y.z` argument) and
   converts `## [Unreleased]` in `CHANGELOG.md` into a dated `## [x.y.z]`
   section in one `Prepare Tivano x.y.z` commit on local `main`. Review and
   tighten `## [Unreleased]` (and Preview/Beta sections before `ship_preview.sh`
   or `ship_beta.sh`) to the all-channel Release-note prose standard in
   [docs/packaging.md](packaging.md) (`## [3.0.0]` benchmark) before shipping.
   It stops when the target version is not newer than the previous stable tag on
   `main` or when `[Unreleased]` is empty. (Build-host CI is optional on demand;
   set `TIVANO_REQUIRE_CI_GATE=1` to require a passing `ci_gate.py` record.)
2. **Build and notarize (`scripts/release.sh`):** archives, signs, notarizes,
   and staples the app and `Tivano-<version>.dmg` from that fixed `main` commit.
3. **Fast-forward push `origin/main`:** pushes local `main` to `origin/main`
   through the local pre-push guard (fast-forward only, with no separate `dev`
   branch or release PR).
4. **Tag and publish (`scripts/publish_release.sh`):** runs
   `scripts/release_credits.py --check` over `<prev-stable-tag>..HEAD` on
   `main`, verifies the stapled DMG, tags `vX.Y.Z`, uploads the single notarized
   DMG and release notes to GitHub Release, and updates `gh-pages` static update
   feeds and the update mirror.

Each step skips when already done, so a failed run can be retried subject to the
artifact and publication checks below; this does not promise recovery of an
interrupted notarization. Releases sharing a Git common-dir are serialized with
a temporary lock; if a hard interruption leaves a stale lock, confirm no release
process remains before removing it rather than reclaiming it automatically.

Local Dev, Preview, and Release packaging use the same source checkout; no
separate source directory is needed. Packaging, installation, launching, GitHub
publication and repository visibility changes retain their separate
authorization requirements. A merge does not authorize packaging or
installation. An explicit local package request authorizes installing the
requested edition, not launching it; Release must not be overwritten while
running without explicit quit authorization. Public release does not install or
launch the app, or authorize a visibility change.

After the owner authorizes publication, `scripts/publish_release.sh` checks
notes and credits (`release_credits.py --check` on `<prev-stable-tag>..HEAD`),
verifies the stapled DMG, tags the agreed `main` revision, and uploads the DMG
and release notes. An existing empty, stable draft for the same tag is adopted:
the DMG is uploaded first, then the draft is published with the reviewed notes.
A populated draft or published release is reused only when its reviewed commit,
state and single DMG name, size and SHA-256 match exactly. Matching retries
resume publication, feed and mirror steps without overwriting assets; mismatches
and prereleases are refused. API errors stop the script rather than being
treated as a missing release.

The checkout must be clean and on local `main`, and an existing version tag must
point to that exact revision. Review the exact code revision, version, notes,
and DMG before executing it. Do not treat a local development ZIP as an official
release artifact.

Keep the tracked `.githooks/pre-push` guard installed
(`scripts/install_git_hooks.sh --install` installs it on a fresh clone and
refuses to overwrite a different existing hook). It enforces fast-forward-only
pushes on `main`, `preview`, and `beta`, blocks pre-migration root ancestry so
legacy history cannot flow back, validates `v*` version tags against
`origin/main` (or reviewed preview/beta commits), refuses any `main`, `preview`,
stable-tag or preview-tag push whose tree carries a 4.0-only path (the stable
line never contains Workspace; see
[packaging](packaging.md#the-stable-line-and-the-40-beta-line)), and allows remote
branch cleanup deletion only with the exact reviewed ref and SHA
(`TIVANO_CLEANUP_REF` / `TIVANO_CLEANUP_SHA`).
