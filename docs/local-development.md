# Local development signing

Debug and locally packaged Release use the same **Developer ID Application**
team. Their bundle IDs remain distinct and stable: `dev.tivano.Tivano.dev`
and `dev.tivano.Tivano`. See [packaging](packaging.md) for the package-and-install
contract and independently versioned editions.

Keep one long-lived source checkout; it always stays on local `main` (the legacy
`dev` branch and `integrate-dev` worktree are retired; never check out `main`
elsewhere). On the owner host, when the long-lived checkout is clean and there
is no concurrent conflict, single-task changes may be made directly on local
`main`. When multiple tasks or agents run concurrently, the main checkout has
unfinished changes, or the change is large, develop in an isolated worktree
branched from `main` (such as `worktrees.noindex/<task>` or a Tivano session
worktree). Before merging or finalizing changes, run `python3 scripts/verify.py`,
which automatically uses `main` as its baseline (or `preview` when `HEAD`
carries unmerged preview commits), then merge finished worktree changes back
into local `main` (updating `## [Unreleased]` for user-facing changes and
optionally bumping the local Dev version with
`python3 scripts/set_version.py dev patch` or `<x.y.z>`). The owner host does
not keep a permanent `Tivano Dev.app` installed: for visual checks, use
`scripts/quick_run.sh` (only when explicitly requested), which builds Debug in
`build.noindex`, verifies Developer ID signing, and launches a temporary isolated
`--website-captures` instance with `--rehearse-sends` and `--quit-on-close`
(auto-quitting when its last window closes, without installing to `/Applications`).
Run `scripts/ship.sh [x.y.z]` only for an explicit public release request. This
source-layout contract does not mean a physical directory migration has already
been completed.

Offline checkout consolidation keeps its runtime and backups outside every
registered worktree. The background worker may use a private umask; Git child
processes use normal source permissions, while recovered local work and rollback
restore exact file modes from the verified snapshot. Original directories,
including empty ones, are preserved. Git diff's automatic index refresh is
disabled for the worker so verification cannot change its own checkpoint.
Never delete lock files to bypass an
offline check. Run `python3 scripts/consolidate_checkout_checks.py` for clean
and dirty migration/rollback fixtures, including a private `0077` worker umask.

## One-time setup

Install the team's Developer ID Application certificate and matching private
key in the build Mac's login Keychain. Both xcconfig files must specify the same
`DEVELOPMENT_TEAM`. The packaging script requires exactly one usable matching
identity and refuses local or ad-hoc fallback. Preserve the private key in a
secure backup; do not recreate signing identities between builds.

If macOS asks whether `codesign` may use the signing private key, authorize
that tool using Keychain's “Always Allow” option. Do not enable access for all
applications. A locked Keychain can still require its password.

## Build without launching

```bash
xcodebuild -project Tivano.xcodeproj -scheme Tivano -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build.noindex/dev \
  -skipPackagePluginValidation build
```

Both configurations use Developer ID, hardened runtime and secure timestamps.
Local signing does not automatically notarize the app. Public distribution
must use the [public release workflow](public-release.md); keep the updater's
production signature checks.

## Visual check and local packaging (only when explicitly requested)

```bash
scripts/quick_run.sh
```

This builds Debug in `build.noindex`, verifies Developer ID signing, and
launches a temporary isolated instance with `--website-captures`,
`--rehearse-sends`, and `--quit-on-close` (defaulting to `--blank-home`, with
demo arguments forwarded) for visual checks. Closing its last window quits the
temporary app automatically; it does not install to `/Applications` and does not
touch Release data, Keychain, library locks, control sockets, or the updater.
Run it only on an explicit owner request.

Local packaging into `/Applications` uses `scripts/package_local.sh` with an
explicit edition flag: `--release` and `--preview` are the normal owner-host
install targets, while `--dev` and `--both` are explicit opt-in only when a
permanent `/Applications/Tivano Dev.app` install is requested. It installs only
the requested edition(s), without launching. Release packaging requires explicit
quit authorization if Release is running; an explicit request to package Preview
(or show a change in it) authorizes quitting Preview first (in a detached job if
the session runs inside it; confirm it has exited before replacing its bundle).
A merge or public release does not authorize local packaging or installation.
Keep stable install paths and bundle IDs; the editions use
[independent production and test stores](shared-library.md).

Keychain recognizes updated code by its designated requirement rather than
its changing content hash. Switching from the old local identity to Developer
ID may require a one-time authorization for each edition and existing Keychain
item. Choose “Always Allow” for a trusted edition when prompted. The two bundle
IDs remain separate identities even though they share a signing team.
Accessibility, screen recording and automation grants follow their own macOS
policies. Permission persistence must be checked across explicitly authorized
installs/relaunches; signing alone does not prove it.

## Verification

```bash
codesign --verify --deep --strict --verbose=2 \
  'build.noindex/dev/Build/Products/Debug/Tivano Dev.app'
codesign -d -r- 'build.noindex/dev/Build/Products/Debug/Tivano Dev.app'
```

The designated requirement must retain the bundle ID and Apple Developer ID
team identity, with no build-dependent `cdhash`. The packaging script also
checks hardened runtime and a secure timestamp.

Sources: [Apple TN3127 — Code Signing Requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)
and [Xcode build settings](https://developer.apple.com/documentation/xcode/build-settings-reference).

## Contributor credits

Release credits identify maintainers by GitHub username. Private historical email
identities must be supplied outside source control, either with repeated local
`git config --local --add tivano.maintainerEmail <email>` entries or the
comma-separated `TIVANO_MAINTAINER_EMAILS` environment variable. Other contributors
using GitHub noreply addresses remain eligible for credit.

## Development product screenshots

Only with explicit launch authorization, run
`uv run --with Pillow scripts/product_captures.py` to build and launch an isolated
Debug capture instance. It uses mock conversations, independent storage/defaults
and a generated backdrop from existing theme colors. It does not read the desktop
wallpaper or Keychain. The `--website-captures` flag is disabled in Release builds.
Raw stills, framing sidecars and resized PNGs are written to a fresh
`<artifact-root>/private-artifacts/product-captures/<run-id>/` directory (see
[product captures](operations/product-captures.md)); the tool does not add
application assets.

## CLI discovery

Tivano reads the login shell environment with a 15-second budget. If shell startup
fails, it uses the standard fallback PATH without caching the failed probe as a
successful load. Subsequent CLI operations may retry after 30 seconds. The
Providers refresh button also requests a new probe immediately, including after a
CLI installation or a shell configuration change. If discovery still fails, check
shell startup files or set the provider's executable path explicitly. Tivano does
not guess which nvm/fnm Node version a project should use.
