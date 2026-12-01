# Local package contract

An owner-requested build/package produces a package **and updates the corresponding
installed app** in `/Applications` (never leave a requested package only in
DerivedData), unless explicitly requested as build-only. Agent-initiated
verification builds remain build-only. Release is normally updated by the owner
through the in-app updater, which keeps that path tested. The owner host does not
keep a permanent `Tivano Dev.app` installed: for visual checks, run
`scripts/quick_run.sh` (only on an explicit owner request), which builds Debug in
`build.noindex` and launches a temporary isolated `--website-captures` instance
(default `--blank-home`, with demo arguments forwarded) without installing or
touching Release data or Keychain; see [product captures](operations/product-captures.md).

An explicit request to package Tivano Preview (or to show a change in it)
authorizes quitting a running Preview app before replacing its bundle (do the
quit-wait-package(-reopen when showing was asked) sequence in one detached job
when the session runs inside Preview, and verify the old process has exited
first). Release packaging requires separate authorization to quit a running
Release app. Packaging never authorizes launching or publishing.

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

Across the external artifact root, keep non-Git artifacts organized by purpose:
`design-archive/` (versioned design process files), `promo/` (promotional
images/videos and source projects), `local-packages/<edition>/` (local ZIPs),
`private-artifacts/` (captures, release evidence, install backups, shared verify
caches), and `worktree-archives/` (recovery archives). When relocating originals,
keep version/selection evidence and a path manifest (unknown approval stays
unknown); when moving files used by another process, record old/new paths,
preserve safe read compatibility where needed, and hand off before old tools
write again. Compatibility symlinks are neither output roots nor permission to
delete their targets, and historical runners must never be executed as migration
or restore tools.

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

All editions retain hardened runtime, secure timestamps, and Developer ID
Application signing. Every build an agent launches — including scratch,
diagnostic, and validation builds outside a worktree — must sign with the
project's Developer ID Application identity (default or matching override, as
`scripts/package_local.sh` and `scripts/release.sh` do); never build ad hoc
(`CODE_SIGN_IDENTITY=-`), unsigned, or with a local development identity, because
an ad hoc build gets a new identity on every rebuild and forces the owner to
re-enter the edition's Keychain password on each launch. Over SSH the login
keychain is locked, so build in the logged-in GUI session (see
[product captures](operations/product-captures.md)). Local packaging does not
submit to Apple notarization or upload publicly; public distribution uses the
release pipeline, requires notarization, and must not relax the updater's
production verification. The public `release.sh` pipeline builds and notarizes
Release without installing, quitting or launching it, and keeps its temporary
outputs separate from local app backups.

## Independent versions

The authoritative version/build files are `config/release.xcconfig` and
`config/dev.xcconfig`, attached to the corresponding target configurations in both
the Xcode project and XcodeGen spec. Apple's `CFBundleShortVersionString` stays
numeric; Dev's UI and package filenames add `dev-` as presentation metadata.

```bash
scripts/set_version.py dev 0.0.2
scripts/package_local.sh --dev
# Release remains unchanged.
```

Versions follow `dev`'s code: every merge into `dev` advances Dev's patch version
in the same commit (`scripts/set_version.py dev x.y.z`), so one Dev version maps
to one `dev` revision and Dev always leads or equals Release. Packaging alone
does not invent a new version or synchronize editions; version changes are
explicit and the setter increments that edition's internal build number.

Release never chooses its own version — a release takes Dev's when approved
(`scripts/ship.sh` runs `set_version.py release catch-up-dev`). If Dev is not
newer than the last release, fix the missed Dev bump rather than doing a
Release-only bump:

```bash
scripts/set_version.py release catch-up-dev
scripts/package_local.sh --release
```

Before building, use the approved Dev code revision; copying a version number
alone does not promote code. The DEV badge is a derived icon — never modify the
approved v1 original or the release icon; Release keeps its display name and
unbadged icon even when the numeric version catches up.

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

## Merging and integration

- Mainline and squash: daily development uses local `dev` (`main` is maintained
  only by `scripts/ship.sh` during releases; `preview` is created only on
  demand). Every task integration lands as exactly one squashed commit on the
  requested target branch.
- Integration worktrees: `dev` stays local. Reuse a clean detached per-target
  integration worktree (`integrate-dev` detached at `dev`, or `integrate-preview`
  detached at `preview`) so a stable Xcode `SRCROOT` lets shared
  `verify-derived.noindex` reuse incremental Swift object files across merges.
  Squash task changes into one commit there, then fast-forward `dev` in the
  long-lived checkout (`git -C <checkout> merge --ff-only <commit>`).
- Merge commit contents ("合入 dev"): one commit holding the change, its
  `## [Unreleased]` CHANGELOG entry for anything user-facing, and Dev's patch
  version bump. A merge never packages; afterwards ask the owner whether to
  discard the task worktree.
- GitHub pushes and history: local merge and package requests never authorize
  pushing, creating a GitHub PR, promoting `main`, pushing/deleting `preview`,
  or publishing. When GitHub integration is separately authorized, use `gh` and
  squash; never push straight to `main`. Keep the local pre-push guard and do
  not bypass it (it allows `main`, fast-forward `preview`, and reviewed `v*`
  tags: `vX.Y.Z` on `origin/main` or preview tags). Never rewrite existing
  history or force-push unless the owner explicitly authorizes a specific
  history migration (past migrations never carry forward).
- Outside pull requests: never merge outside PRs on GitHub, because `main` must
  stay `dev`'s exact tree. Fetch with `git fetch origin pull/<N>/head:pr-<N>`,
  test in a worktree based on `dev`, and if accepted squash into `dev` like any
  task integration. Preserve the contributor's identity from their PR commits
  (`git log pr-<N> --format='%an <%ae>'`): set them as author
  (`git commit --author=...`) when the change is mostly theirs, otherwise add a
  `Co-authored-by:` trailer. Add them to `## [Unreleased]`'s `### Thanks` right
  away, then close the PR with a note that it ships in the next release.
  `scripts/ship.sh` carries these authors onto `main`'s release commit.

## Release notes, credits, and shipping

- Shipping stable (`scripts/ship.sh`): authorized only by an explicit owner
  release request ("发版"). It moves Release to Dev's version and converts
  `[Unreleased]` on `dev`, builds and notarizes the DMG, squash-merges a PR so
  `main` matches `dev`'s exact tree, and publishes the tag and GitHub Release
  (see [public releases](public-release.md) for notarization, static update
  feeds, and single-DMG asset rules). A release is always all of `dev`; `ship.sh`
  stops if Dev's version is not newer or `main`'s tree differs from `dev`'s, and
  it never installs Release.
- Release worktrees: `scripts/ship.sh` does not require a permanent `main`
  checkout; it may reuse an existing clean `main` checkout without claiming
  ownership or cleaning it, or create a temporary worktree under
  `$COMMON_DIR/tivano-worktrees.noindex` (not Git's `$COMMON_DIR/worktrees`
  registration directory; ordinary Hydra worktrees are unchanged). On success it
  removes only safe worktrees created by that run; on failure it preserves
  remaining worktrees and artifacts and never auto-cleans reused worktrees.
- Release-note prose: describe what changed since the previous stable release
  for its users. Merge every change to one feature or problem — even across
  versions or previews — into one line about its final state. A bug introduced
  and fixed between two stable releases (including in previews) is not a fix.
  Leave out internal work, and write plain, short sentences using the app's
  current UI names. A stable `X.Y.Z` entry aggregates its preview sections this
  way, and the preview sections remain below it as history.
- Contributor credits (`### Thanks`): every `## [x.y.z]` entry in `CHANGELOG.md`
  that ships outside work carries a `### Thanks` section after Refinements, one
  bullet per person in the form `- Name (@github-handle): what they did (#PR).`.
  Run `python3 scripts/release_credits.py` while writing the entry to print the
  block for everything merged since the previous stable `vX.Y.Z` tag;
  `scripts/publish_release.sh` runs `scripts/release_credits.py --check` and
  refuses to publish while anyone is missing. The app's About cards ignore the
  `### Thanks` heading, so it does not affect in-app display. Add outside PR
  contributors to `## [Unreleased]`'s `### Thanks` immediately upon merge rather
  than waiting until release time.

## Edition data

See [independent edition libraries](shared-library.md). Release, Preview, and
Dev each own their library and never read another edition's, so Dev or Preview
experiments cannot modify production conversations. Project folders and provider
CLI configuration remain shared; keep backups before risky experiments on them.

Source: [Apple CFBundleShortVersionString](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleshortversionstring)
requires three period-separated integers, so `dev-` is intentionally not stored
in that system field.
