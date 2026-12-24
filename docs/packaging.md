# Local package contract

An owner-requested build/package produces a package **and updates the corresponding
installed app** in `/Applications` (never leave a requested package only in
DerivedData), unless explicitly requested as build-only. Agent-initiated
verification builds remain build-only. Release is normally updated by the owner
through the in-app updater, which keeps that path tested. The owner host does not
keep a permanent `Tivano Dev.app` installed: for visual checks, run
`scripts/quick_run.sh` (only on an explicit owner request), which builds Debug in
`build.noindex`, verifies Developer ID signing, and launches a temporary isolated
`--website-captures` instance with `--rehearse-sends` and `--quit-on-close`
(default `--blank-home`, with demo arguments forwarded, and closing the window
quits the temporary app) without installing to `/Applications` or touching Release
data or Keychain; see [product captures](operations/product-captures.md).

An explicit request to package Tivano Preview (or to show a change in it)
authorizes quitting a running Preview app before replacing its bundle (do the
quit-wait-package(-reopen when showing was asked) sequence in one detached job
when the session runs inside Preview, and verify the old process has exited
first). Release packaging requires separate authorization to quit a running
Release app. Packaging never authorizes launching or publishing.

An edition flag is required; running `scripts/package_local.sh` with no
arguments does not default to `--both`. On the owner host, `--release` and
`--preview` are the normal install targets; `--dev` and `--both` are explicit
opt-in only when a permanent `/Applications/Tivano Dev.app` install is requested.

```bash
scripts/package_local.sh --release  # build and install Release (/Applications/Tivano.app)
scripts/package_local.sh --preview  # build and install local Preview (/Applications/Tivano Preview.app)
scripts/package_local.sh --dev      # explicit opt-in only: permanent /Applications/Tivano Dev.app install
scripts/package_local.sh --both     # explicit opt-in only: install Release and permanent /Applications/Tivano Dev.app
```

The script verifies all requested builds before installing any; keeps prior apps
under `<artifact-root>/private-artifacts/install-backups/<timestamp>-<pid>/<App name>.app`;
stages each verified bundle under `/Applications` before a swap;
and refuses to replace a running target. It never copies or deletes live session
data. The three app editions — **Tivano** (Release), **Tivano Preview**, and
**Tivano Dev** — are build variants selected by `config/*.xcconfig` with
isolated app data and Keychain services; they are independent of Git branches
(for example, `Tivano Dev` does not imply a `dev` branch — daily work lives on
`main`). All local editions use the same Developer ID Application team, with
separate stable bundle IDs and install paths:

| Edition | Installed app | Bundle ID | Config | Initial display version |
| --- | --- | --- | --- | --- |
| Release (`Tivano`) | `/Applications/Tivano.app` | `dev.tivano.Tivano` | `config/release.xcconfig` | `0.0.1` |
| Preview (`Tivano Preview`) | `/Applications/Tivano Preview.app` | `dev.tivano.Tivano.preview` | `config/preview.xcconfig` | `X.Y.Z-preview.N` |
| Dev (`Tivano Dev`) | Not permanently installed on owner host (visual checks run from `build.noindex` via `scripts/quick_run.sh`; `/Applications/Tivano Dev.app` only on explicit `--dev`/`--both` opt-in) | `dev.tivano.Tivano.dev` | `config/dev.xcconfig` | `dev-0.0.1` |

Local ZIPs are in `<artifact-root>/local-packages/<edition>/`, where `<edition>`
is `dev`, `preview`, or `release`; filenames and ZIP contents are unchanged. DerivedData and
build logs remain in the project's `build.noindex/<edition>/`. Long-lived local
packages and rollback bundles stay outside the source checkouts; old backups are
not automatically removed.

Across the external artifact root, keep non-Git artifacts organized by purpose:
`design-archive/` (versioned design process files), `promo/` (promotional
images/videos and source projects), `local-packages/<edition>/` (local ZIPs),
`private-artifacts/` (captures, dSYMs, release evidence, install backups, shared verify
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

The authoritative version/build files are `config/release.xcconfig`,
`config/preview.xcconfig`, and `config/dev.xcconfig`, attached to the
corresponding target configurations in both the Xcode project and XcodeGen spec.
Apple's `CFBundleShortVersionString` stays numeric; Dev's UI and package
filenames add `dev-` as presentation metadata.

```bash
python3 scripts/set_version.py dev patch   # or: python3 scripts/set_version.py dev <x.y.z>
# Tracks mainline incremental Debug versions; Release remains unchanged.
# For an explicitly requested temporary visual check (without installing to /Applications):
scripts/quick_run.sh
```

On the `main` single mainline, `config/dev.xcconfig` tracks local incremental
Debug versions between public releases: when landing changes on `main`, advance
Dev's version with `python3 scripts/set_version.py dev patch` (or an explicit
`x.y.z`) to distinguish each build, and use `scripts/quick_run.sh` (only when
explicitly requested) for temporary visual checks instead of installing Dev into
`/Applications`. The last number steps on every merge of code; the maintainer
decides when to step the middle or first number (see `AGENTS.md`). Packaging
alone does not invent a new version or synchronize editions; version changes are explicit and the setter increments that edition's
internal build number.

Build numbers (`CURRENT_PROJECT_VERSION`, shipped as `CFBundleVersion`) count
per app identity, not per channel. Stable, Beta, and Preview releases all ship
as the Release app (`dev.tivano.Tivano`), so they share one strictly increasing
counter in `config/release.xcconfig`: a stable after `3.2.3-beta.4` (build 84)
takes 85, never main's own file + 1. Because prereleases are prepared on their
own branches and tagged on commits outside `main`, `set_version.py release`
takes the next build after the highest one in any public `v*` tag and in local
or `origin` `main`/`beta`/`preview` (`scripts/build_number.py highest` prints
it). `scripts/release.sh` (before archiving, also in `--preflight`),
`scripts/ship_beta.sh` and `scripts/ship_preview.sh` (again just before tagging,
in case another channel published during the build), and
`scripts/publish_release.sh` (for any tag not yet on `origin`, even one an earlier
run left locally) fetch `origin`'s tags and refuse a build that is not above every
published one; the last three also refuse a DMG whose app carries a different
build than the checkout. For a stable release, just rerun `scripts/ship.sh
<version>`: when its untagged `Prepare` was overtaken, it commits another
`Prepare Tivano <version>` with the next build (remove any build worktree it
reported as retained first). On `beta` or `preview`, rerun `set_version.py
release <version>`, commit, and ship again. Never edit the number by hand. Local `Tivano Dev` and `Tivano Preview` editions have their own
bundle IDs and keep their own counters. `3.3.0` shipped as build 81 (equal to
`3.2.3-beta.1`, below `3.2.3-beta.4`) before this rule was enforced.

When shipping a stable release, `scripts/ship.sh [x.y.z]` adopts the current
`config/dev.xcconfig` version by default (`set_version.py release catch-up-dev`)
or uses the explicit `x.y.z` argument (keeping `config/dev.xcconfig` and
`config/release.xcconfig` aligned on `main`). For local Release packaging
without shipping, you can still align Release to Dev's version explicitly:

```bash
python3 scripts/set_version.py release catch-up-dev
scripts/package_local.sh --release
```

Copying a version number alone does not promote or verify code. The DEV badge is
a derived icon — never modify the approved v1 original or the release icon;
Release keeps its display name and unbadged icon even when the numeric version
catches up.

## Preview and Beta releases

Preview versions use `X.Y.Z-preview.N` (`N` is a positive integer), matching
`^[0-9]+\.[0-9]+\.[0-9]+-preview\.[1-9][0-9]*$`, with GitHub title
`Tivano X.Y.Z Preview N`. Beta versions follow the symmetric `X.Y.Z-beta.N`
format (`^[0-9]+\.[0-9]+\.[0-9]+-beta\.[1-9][0-9]*$`), with GitHub title
`Tivano X.Y.Z Beta N`. For both prerelease lines, the tag is `v<full-version>`
and the installer is `Tivano-<full-version>.dmg`. These are GitHub-only
prereleases, never marked latest.

Public Stable, Preview, and Beta releases all ship under the Release app
identity (`dev.tivano.Tivano`) with the unbadged Release icon — never a `PRE`,
`BETA`, or `DEV` badge. Those icon badges exist strictly for separate local
`Tivano Preview` (`dev.tivano.Tivano.preview`) and `Tivano Dev`
(`dev.tivano.Tivano.dev`) editions.

`preview` is created on demand by the owner and is not kept long-lived: create
`preview` from `main` only on an explicit owner request, never create, keep
long-term, or restore it unprompted, and merge `main` into `preview` with an
ordinary merge commit when wanted. When preview features ship stable, merge or
squash them into `main`, then delete the local `preview` branch. Delete remote
`preview` only on a separate explicit owner instruction (a merge never authorizes
it), after confirming the remote tip is contained in what landed
(`git merge-base --is-ancestor <remote branch SHA> <landed local branch tip>`);
pass `TIVANO_CLEANUP_REF=refs/heads/preview` and
`TIVANO_CLEANUP_SHA=<that exact SHA>` through the pre-push guard. `preview`
belongs to the stable line and never contains Workspace or any other 4.0-only
feature.

`beta` is not an on-demand branch: it is the permanent 4.0 line, described under
[The stable line and the 4.0 beta line](#the-stable-line-and-the-40-beta-line).
It may be fast-forward pushed to `origin/beta` on an explicit owner request and
is deleted only when the owner ends the split. Current tooling
(`scripts/ship_preview.sh`, `scripts/ship_beta.sh`,
`scripts/package_local.sh --preview`, the pre-push guard, and
`scripts/verify.py` base auto-detection) assumes at most one branch named
`preview` and one named `beta` at a time; running multiple preview or beta lines
in parallel requires updating those tools first. On `preview` or `beta`, set
`config/release.xcconfig` with `scripts/set_version.py release X.Y.Z-preview.N`
(or `X.Y.Z-beta.N`) and write a `## [X.Y.Z-preview.N] - YYYY-MM-DD` (or
`## [X.Y.Z-beta.N] - YYYY-MM-DD`) CHANGELOG section following the same
Release-note prose standard below (matching `## [3.0.0]`). `MARKETING_VERSION`
stays numeric; `TivanoReleaseVersion` carries the full identity.

An explicit owner request ("发 preview") authorizes `scripts/ship_preview.sh`;
an explicit owner request ("发 beta") authorizes `scripts/ship_beta.sh`. Each
publishes a fresh `git commit-tree <branch tree> -p <live remote main sha>`
commit and pushes only `v<full-version>`. Neither changes `main`, update feeds
or the mirror, and neither installs. Refresh the installed
`.git/hooks/pre-push` copy from `.githooks/pre-push` so its preview and beta
checks are active.

In-app updates follow the user's selected update channel (defaulting to
**Stable**): **Stable** offers official Stable releases only; **Preview**
follows strictly newer SemVer Preview and Stable releases; **Beta** follows
strictly newer SemVer Beta, Preview, and Stable releases. There is no in-app
downgrade — switching to a more conservative channel waits until a newer
eligible release arrives, and users who want an older stable release reinstall
its stable DMG manually.

Local `Tivano Preview` is a separate local edition built from the current
`preview` branch when one exists (distinct from public prereleases, which use
the Release identity so testers update in-app): bundle ID
`dev.tivano.Tivano.preview`, data at
`~/Library/Application Support/Tivano Preview` and `~/.tivano-preview`, Keychain
service `Tivano Preview`, a violet PRE icon
(`swift scripts/generate_dev_icon.swift preview`), and no in-app updates. It
uses `config/preview.xcconfig` with version `X.Y.Z-preview.N` and is packaged
with `scripts/package_local.sh --preview`; every commit landing on `preview`
advances `N` in the same commit (`scripts/set_version.py preview next`), while
packaging never changes it.

## The stable line and the 4.0 beta line

From 4.0 on, the branches diverge for good. `beta` is the permanent 4.0 line
(`4.0.0-beta.1`, `4.0.0-beta.2`, ...). `main`, the 3.x releases and `preview`
form the stable line. **Stable releases do not contain Workspace** — nor any
later 4.0-only feature — while `beta` receives everything `main` gets, including
the 3.x fixes and improvements.

- **Direction:** `main` -> `beta` only, by ordinary merge commit (`git merge main`
  on `beta`). Nothing ever merges from `beta` into `main` or `preview`; the split
  ends only on the owner's explicit decision, and until then the remote `beta`
  branch is never deleted.
- **Conflicts** are expected only in `CHANGELOG.md` and `config/release.xcconfig`.
  Keep beta's release version (its `MARKETING_VERSION`, `TIVANO_RELEASE_VERSION`
  and `CURRENT_PROJECT_VERSION`; `main` carries the 3.x line), keep all of
  `main`'s changelog sections, and put the beta sections in date order among them.
- **4.0-only work** branches from `beta` and merges back to `beta`. Fixes that
  also apply to 3.x are made on `main` first and then merged over to `beta`.
- **New 4.0-only files** are added to `config/beta-only-paths.txt` in the same
  commit that adds the file (and to the fallback copy in `.githooks/pre-push`).
  That list lives on both lines unchanged. Shared files that reference the
  feature (such as `AppModel.swift` or `Library.swift`) need no entry: the check
  also refuses the identifiers `WorkspaceCenter`, `WorkspaceFeature` and
  `workspaceRef` in any Swift file under `Tivano/` on the stable line.
- **`beta.N` steps by one** for each published beta:
  `python3 scripts/set_version.py release X.Y.Z-beta.<N+1>` in the commit that
  carries the new changelog section.
- **Enforcement:** `scripts/release_line_checks.py` decides the line of a tree
  and verifies it. With `--expect auto` the branches `main` and `preview` are
  always stable and `beta` is always beta; any other branch is beta when
  `TIVANO_RELEASE_VERSION` is `X.Y.Z-beta.N` with `X >= 4`. `scripts/ship.sh`
  and `scripts/ship_preview.sh` run it with `--expect stable` and `scripts/ship_beta.sh` with `--expect beta`
  before anything is built or published; `scripts/package_local.sh` runs it with
  `--expect auto` before building Release. The pre-push guard refuses `main`,
  `preview`, stable tags and preview tags whose tree contains a listed path,
  reading the list from the pushed commit's own `config/beta-only-paths.txt`
  and from its built-in fallback, so deleting the list cannot disarm it. Only
  trees are inspected, never ancestry, which is why `ship_beta.sh` keeps
  publishing a commit whose parent is live `main`.

## Merging and integration

- Single mainline (`main`): daily development for the stable line uses local
  `main` (the legacy `dev` branch and `integrate-dev` worktree are retired;
  `preview` is created from `main` only on demand and `beta` is the permanent
  4.0 line). The long-lived checkout always stays on local `main`.
- Direct edits vs. worktrees: when the long-lived checkout is clean and there is
  no concurrent conflict, single-task changes may be made directly on `main`.
  When multiple tasks or agents run concurrently, `main` has unfinished work, or
  a change is large, work in an isolated worktree branched from `main` (such as
  `worktrees.noindex/<task>` or a Tivano session worktree) and merge back into
  local `main` after `python3 scripts/verify.py` passes. (Keep the worktree used
  to integrate `preview` or `beta` detached, e.g. `integrate-preview` or
  `integrate-beta`.)
- Landing changes on `main`: include a `## [Unreleased]` CHANGELOG entry for
  user-facing changes — written in the same concise Release-note prose style
  defined below — and, for code changes, advance the local Dev version
  (`python3 scripts/set_version.py dev patch`) to distinguish
  incremental local builds. A local merge never packages or pushes; afterwards
  ask the owner before discarding a task worktree.
- GitHub pushes and history: local edits, merges, and package requests never
  authorize `git commit`, `git push`, creating/merging GitHub PRs,
  pushing/deleting `preview` or `beta`, or publishing. Pushing `main` to `origin`
  happens only on explicit push authorization or as part of an explicit release
  (`scripts/ship.sh`). Keep the local pre-push guard (`.githooks/pre-push`) and
  do not bypass it (it allows fast-forward `main`, `preview`, and `beta` pushes,
  blocks pre-migration root history from flowing back, validates `v*` tags:
  `vX.Y.Z` on `origin/main` or reviewed preview/beta tags, and refuses `main`,
  `preview`, stable tags and preview tags whose tree carries a 4.0-only path).
  Never rewrite existing history or force-push unless the owner explicitly
  authorizes a specific history migration (past migrations never carry forward).
- Outside pull requests: because `main` is the single mainline, accepted
  external PRs can be merged directly or cherry-picked/squashed onto `main`
  after local testing and verification. Preserve the contributor's identity from
  their PR commits (keep their commit author on merge/cherry-pick, or set
  `git commit --author=...` / add a `Co-authored-by:` trailer when squashing),
  and add them to `## [Unreleased]`'s `### Thanks` right away so
  `scripts/release_credits.py --check` stays satisfied at release time.

## Release notes, credits, and shipping

- Shipping stable (`scripts/ship.sh [x.y.z]`): authorized only by an explicit
  owner release request ("发版"). On `main`, it sets the target version
  (defaulting to the current `config/dev.xcconfig` version, or using the
  explicit `x.y.z` argument) and converts `## [Unreleased]` into a dated
  `## [x.y.z]` section in a `Prepare` commit, builds and notarizes the DMG
  (`scripts/release.sh`), fast-forward pushes `origin/main`, and runs
  `scripts/publish_release.sh` to tag `vX.Y.Z`, publish the single-DMG GitHub
  Release, and update the static update feeds and mirror (see
  [public releases](public-release.md)). It stops if the target version is not
  newer than the last stable tag on `main` or if `[Unreleased]` is empty, and it
  never installs or overwrites local Release.
- Release-note prose (all channels): applies equally to Stable (`X.Y.Z`),
  Preview (`X.Y.Z-preview.N`), Beta (`X.Y.Z-beta.N`), and `## [Unreleased]`,
  using `## [3.0.0]` in `CHANGELOG.md` as the style benchmark:
  - **Length and scannability:** write 1–2 short, scannable sentences per bullet
    (typically ~15–40 English words / ~25–80 Chinese characters). Avoid
    multi-clause walls of text and stacked parentheses or semicolons.
  - **Lead with the user-visible subject or outcome:** open with what changed
    for the user rather than mechanical commit-log past-tense verbs ("Added…",
    "Fixed…", "Refined…").
  - **User perspective and UI names only:** use the app's current UI names
    (`docs/i18n/CONVENTIONS.md`). Omit internal refactors, protocols, CLI
    subcommands/flags, dependency or CLI version matrices, code symbols, and
    pixel measurements.
  - **Consolidate and group:** merge repeated changes to one feature or problem
    (across commits, previews, or betas) into a single final-state line, drop
    bugs introduced and fixed within the same unreleased cycle, and group minor
    fixes or polish (e.g. `Provider fixes` / `Smaller things` / `Retired`;
    `服务商修复` / `一些小改动` / `移除`).
  - **Independent bilingual cadence:** write idiomatic English and `zh-Hans`
    with matching rhythm instead of translating nested English modifiers
    word-for-word.
  - **Channel scope and pre-ship review:** Stable aggregates all changes since
    the previous stable release (keeping prior preview and beta sections below
    as history), while Preview and Beta cover changes since the previous release
    on that channel (or since the last stable release if first in the line).
    Review and tighten the section to this standard before every
    `scripts/ship.sh`, `scripts/ship_preview.sh`, or `scripts/ship_beta.sh`.
- Contributor credits (`### Thanks`): every `## [x.y.z]` entry in `CHANGELOG.md`
  that ships outside work carries a `### Thanks` section after Refinements, one
  bullet per person in the form `- Name (@github-handle): what they did (#PR).`.
  Run `python3 scripts/release_credits.py` while writing the entry to print the
  block for everything in `<prev-stable-tag>..HEAD` on `main`;
  `scripts/publish_release.sh` runs `scripts/release_credits.py --check` and
  refuses to publish while anyone is missing. The app's About cards ignore the
  `### Thanks` heading, so it does not affect in-app display. Add outside PR
  contributors to `## [Unreleased]`'s `### Thanks` immediately upon merge rather
  than waiting until release time.

## Debug symbols (dSYMs)

Release and Preview builds emit `.dSYM` bundles (`DEBUG_INFORMATION_FORMAT =
dwarf-with-dsym` in the project's `Release` and `Preview` configurations; Debug
stays `dwarf`). Both `scripts/package_local.sh` (for `--release` and `--preview`)
and `scripts/release.sh` (before cleaning up `Tivano.xcarchive`) copy every
produced `.dSYM` bundle — the app and embedded helpers such as `tivano-control`
— outside the source checkouts to:

```text
<artifact-root>/private-artifacts/dsyms/<channel>/<marketing-version>-b<build-number>-<binary-UUID>/
```

`<channel>` is `release`, `preview`, or `beta` (derived from the edition or
prerelease version suffix), `<build-number>` comes from `CFBundleVersion`, and
`<binary-UUID>` is read with `dwarfdump --uuid`. dSYMs are never placed inside
the `.app` bundle, local ZIP, or shipped DMG; if copying dSYMs fails, the script
prints a warning without failing packaging or release.

To symbolicate addresses from `sample`, `HangWatchdog` `hang-*.txt` reports, or
`HostNestingSentinel` stacks, match the UUID shown in the report's Binary Images
section (or run `dwarfdump --uuid` on the installed binary) to its archived
directory and run `atos`:

```bash
dwarfdump --uuid /Applications/Tivano.app/Contents/MacOS/Tivano
atos -o <dSYM>/Contents/Resources/DWARF/Tivano -l <load address> <addresses>
```

For local Preview or helper stacks, substitute `Tivano Preview` or
`tivano-control` for the DWARF binary name inside the corresponding `.dSYM`
bundle.

## Tivano Code runtime

Tivano Code's engine ships as a compiled standalone helper binary,
`Contents/Helpers/tivano-code-runtime`, alongside `tivano-control`. It embeds
the Bun runtime and the pinned `@earendil-works/pi-*` SDK packages, adding
roughly 75 MB to the `.app` bundle.

**Bun requirement:** Bun must be installed on both the owner host and the build
host to build `Release` and `Preview` packages (and to run the runtime checks).
`scripts/build_tivano_code_runtime.sh` builds the binary from
`runtime/tivano-code/` into `build.noindex/tivano-code-runtime/tivano-code-runtime`.

**Embed build phase:** The `Tivano` target runs
`scripts/embed_tivano_code_runtime.sh` in its `"Embed Tivano Code runtime"`
post-build script phase (`ENABLE_USER_SCRIPT_SANDBOXING = NO` on the `Tivano`
target so the phase can read `runtime/tivano-code` and write `build.noindex`).
The phase invokes `scripts/build_tivano_code_runtime.sh`, copies the binary into
`Contents/Helpers/tivano-code-runtime` when missing or stale, and signs it
before Xcode seals the `.app` bundle.

**Signing and entitlements:** When code signing is enabled, the embed phase
signs `Contents/Helpers/tivano-code-runtime` with the build's Developer ID
Application identity, hardened runtime (`--options runtime`), secure timestamp
(`--timestamp`), and `config/tivano-code-runtime.entitlements`. That plist
grants only `com.apple.security.cs.allow-jit` and
`com.apple.security.cs.allow-unsigned-executable-memory`, which Bun's
JavaScriptCore JIT requires under the hardened runtime while keeping those
entitlements off the main `Tivano` app binary. Ad hoc signing (`-`) is rejected.

**Debug fallback:** In `Release` and `Preview`, a missing Bun installation,
runtime build error, or ad hoc signing identity fails the build. In `Debug`,
the embed phase emits a build warning, removes any stale embedded copy, and
lets the build succeed; Tivano Code then reports that its runtime is missing.

**Updating Pi and verification:** Follow `runtime/tivano-code/README.md` to
bump the pinned Pi packages (and update `THIRD_PARTY_NOTICES.md` when bundled
dependencies or licenses change). `scripts/tivano_code_runtime_checks.py` (run
through `python3 scripts/verify.py`) must pass before merging or releasing.

## Edition data

See [independent edition libraries](shared-library.md). Release, Preview, and
Dev each own their library and never read another edition's, so Dev or Preview
experiments cannot modify production conversations. Ephemeral
`scripts/quick_run.sh` / `--website-captures` instances go a step further: each
run uses a fresh per-run directory for storage and preferences outside
`/Applications`, skips Keychain, library locks, control sockets, and the updater,
and leaves installed edition libraries untouched. Project folders and provider
CLI configuration remain shared; keep backups before risky experiments on them.

Source: [Apple CFBundleShortVersionString](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleshortversionstring)
requires three period-separated integers, so `dev-` is intentionally not stored
in that system field.
