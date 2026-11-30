# Local package contract

An owner-requested build/package produces a package **and updates the corresponding
installed app**, unless explicitly requested as build-only. Agent-initiated
verification builds remain build-only. The owner host does not keep a permanent
`Tivano Dev.app` installed: for visual checks, run `scripts/quick_run.sh` (only
on an explicit owner request), which builds Debug in `build.noindex` and
launches a temporary isolated `--website-captures` instance (default
`--blank-home`, with demo arguments forwarded) without installing or touching
Release data or Keychain; see [product captures](operations/product-captures.md).

An explicit request to package Tivano Preview (or to show a change in it)
authorizes quitting a running Preview app before replacing its bundle (do the
quit-wait-package sequence in one detached job when the session runs inside
Preview, and verify it has exited first). Release packaging requires separate
authorization to quit a running Release app. Packaging never authorizes
launching or publishing.

An edition flag is required; running `scripts/package_local.sh` with no
arguments does not default to `--both`.

```bash
scripts/package_local.sh --release  # build and install Release (/Applications/Tivano.app)
scripts/package_local.sh --preview  # build and install local Preview (/Applications/Tivano Preview.app)
scripts/package_local.sh --dev      # build and install Dev (/Applications/Tivano Dev.app), only when explicitly requested
scripts/package_local.sh --both     # build and install both Release and Dev
```

The script verifies all requested builds before installing any; keeps prior apps
under `<artifact-root>/private-artifacts/install-backups/<timestamp>-<pid>/<App name>.app`;
stages each verified bundle under `/Applications` before a swap;
and refuses to replace a running target. It never copies or deletes live session
data. All local editions use the same Developer ID Application team, with
separate stable bundle IDs and install paths:

| Edition | Installed app | Bundle ID | Initial display version |
| --- | --- | --- | --- |
| Release | `/Applications/Tivano.app` | `dev.tivano.Tivano` | `0.0.1` |
| Preview | `/Applications/Tivano Preview.app` | `dev.tivano.Tivano.preview` | `X.Y.Z-preview.N` |
| Dev | `/Applications/Tivano Dev.app` | `dev.tivano.Tivano.dev` | `dev-0.0.1` |

Local ZIPs are in `<artifact-root>/local-packages/<edition>/`, where `<edition>`
is `dev`, `preview`, or `release`; filenames and ZIP contents are unchanged. DerivedData and
build logs remain in the project's `build.noindex/<edition>/`. Long-lived local
packages and rollback bundles stay outside the source checkouts; old backups are
not automatically removed.

Set `TIVANO_ARTIFACTS_ROOT` to override the external parent containing
`local-packages/` and `private-artifacts/`. It must be an absolute directory path
outside both the current worktree and the long-lived source checkout. The scripts
resolve existing directory symlinks and validate the final package/backup directory
as well as the root, rejecting paths into either checkout before building or replacing
an installed app. Unusable paths fail without replacing it.
Without an override, the scripts obtain the absolute Git common-dir with
`git rev-parse --path-format=absolute --git-common-dir` and resolve its physical
path. Its parent is the long-lived source checkout; that checkout's parent
(the wrapper directory) is the artifact root, shared by all its worktrees.

Backups are copied and verified before the original app is moved into staging,
so rollback stays on the `/Applications` volume even if the artifact root is on
another volume. If rollback fails, the original staged app is preserved for recovery.

All editions retain hardened runtime and secure timestamps. Local packaging does not submit to Apple
notarization or upload publicly; public distribution uses the release pipeline.
The public `release.sh` pipeline builds and notarizes Release without installing,
quitting or launching it, and keeps its temporary outputs separate from local app backups.

## Independent versions

The authoritative version/build files are `config/release.xcconfig` and
`config/dev.xcconfig`, attached to the corresponding target configurations in both
the Xcode project and XcodeGen spec. Apple's `CFBundleShortVersionString` stays
numeric; Dev's UI and package filenames add `dev-`.

```bash
scripts/set_version.py dev 0.0.2
scripts/package_local.sh --dev
# Release remains unchanged.
```

Packaging alone does not invent a new version or synchronize editions. Version
changes are explicit; the setter increments that edition's internal build number.

When the owner approves Dev and asks Release to catch up:

```bash
scripts/set_version.py release catch-up-dev
scripts/package_local.sh --release
```

Before building, use the approved Dev code revision; copying a version number
alone does not promote code. The release display name and unbadged icon remain
Release's even when the numeric version catches up.

## Preview releases

Preview versions use `X.Y.Z-preview.N` (`N` is a positive integer), matching
`^[0-9]+\.[0-9]+\.[0-9]+-preview\.[1-9][0-9]*$`. The tag is `v<full-version>`,
the GitHub title is `Tivano <full-version>`, and the installer is
`Tivano-<full-version>.dmg`. These are GitHub prereleases, never marked latest.

Preview branches are created on demand by the owner, not kept long-lived or
limited to major versions: create `preview` from `dev` only on an explicit owner
request, and never create, keep long-term, or restore a `preview` branch
unprompted. While `preview` exists, it runs parallel to local `dev`; `dev` is
never pushed, while `preview` may be fast-forward pushed to `origin/preview` on
an explicit owner request. Merge dev into preview with an ordinary merge commit
when wanted. When preview features ship stable, squash them into dev as one
commit, then delete the local `preview` branch. Delete the remote `preview` only
on a separate explicit owner instruction (a merge never authorizes it), after
confirming the remote tip is contained in what landed (`git merge-base
--is-ancestor <remote preview SHA> <landed local preview tip>`); pass
`TIVANO_CLEANUP_REF=refs/heads/preview` and `TIVANO_CLEANUP_SHA=<that exact
SHA>` through the pre-push guard.
Current tooling (`scripts/ship_preview.sh`, `scripts/package_local.sh --preview`,
the pre-push guard, and `scripts/verify.py` base auto-detection) assumes a single
active branch named `preview` at a time; running multiple preview lines in
parallel requires updating those tools first. On preview, set
`config/release.xcconfig` with `scripts/set_version.py release X.Y.Z-preview.N`
and write a `## [X.Y.Z-preview.N] - YYYY-MM-DD` CHANGELOG section.
`MARKETING_VERSION` stays numeric; `TivanoReleaseVersion` carries the full identity.

An explicit owner request ("发 preview") authorizes `scripts/ship_preview.sh`.
It publishes a fresh `git commit-tree <preview tree> -p <live remote main sha>`
commit and pushes only `v<full-version>`. It never changes main/dev, update feeds
or the mirror, and does not install. Refresh the installed `.git/hooks/pre-push`
copy from `.githooks/pre-push` so its preview checks are active.

Stable builds never offer previews. Preview builds update in-app to any strictly
newer SemVer preview or stable release. There is no in-app rollback; users who
want an older stable release reinstall its stable DMG manually.

Local `Tivano Preview` is a separate local edition built from the current
`preview` branch when one exists (distinct from public prereleases, which use
the Release identity so testers update in-app): bundle ID
`dev.tivano.Tivano.preview`, data at
`~/Library/Application Support/Tivano Preview` and `~/.tivano-preview`, Keychain
service `Tivano Preview`, a blue PRE icon
(`swift scripts/generate_dev_icon.swift preview`), and no in-app updates. It
uses `config/preview.xcconfig` with version `X.Y.Z-preview.N` and is packaged
with `scripts/package_local.sh --preview`; every commit landing on `preview`
advances `N` in the same commit (`scripts/set_version.py preview next`), while
packaging never changes it.

## Edition data

See [independent edition libraries](shared-library.md). Release, Preview, and
Dev each own their library and never read another edition's, so Dev or Preview
experiments cannot modify production conversations. Project folders and provider
CLI configuration remain shared; keep backups before risky experiments on them.

Source: [Apple CFBundleShortVersionString](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleshortversionstring)
requires three period-separated integers, so `dev-` is intentionally not stored
in that system field.
