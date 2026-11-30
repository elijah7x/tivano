# AGENTS.md — Tivano agent workflow

## Worktrees (mandatory for coding)

- The long-lived source checkout always stays on local `dev`: never switch or
  create branches in it, never code directly in it, and fast-forward it whenever
  `dev` moves (`git -C <checkout> merge --ff-only <commit>`). Every coding task
  gets its own worktree first. Integration worktrees stay detached at `dev`
  (`git switch --detach dev`); never check out the `dev` branch in any other
  worktree.
- Owner-host setup per task:
  1. `git fetch origin --prune`
  2. `git worktree add -b <branch> <worktrees-dir>/<task> dev`
     (or use the explicitly agreed base instead of local `dev`)
  3. Do all edits, builds and explicitly authorized `scripts/quick_run.sh` runs
     inside that worktree. Build-host tasks follow the base rules below.
- After a task is done/merged, ask before discarding its worktree. Preserve
  unfinished work; remove only an authorized, safe worktree with
  `git worktree remove <path>`, then prune stale registrations as needed.
  Do not force removal to bypass unfinished work.
- Never delete the long-lived source checkout or another agent's worktree.
- On macOS, external `<worktrees-dir>` folders should end with `.noindex`
  (e.g., `worktrees.noindex/<task>`) or carry `.metadata_never_index` so
  Spotlight does not index temporary checkouts during creation, merge, or
  removal.

## Workspace hygiene

- Keep maintained source, active application/installer assets, useful design decisions
  and the generators needed to maintain them in Git. Store exploratory mockups,
  rejected candidates, recordings, ad hoc deliveries and recovery archives outside
  source checkouts; do not use `.gitignore` as their filing system.
- Resolve the external artifact root from the physical Git common-dir: the parent
  of the shared `.git` is the long-lived source checkout; its parent is the default
  artifact root. `TIVANO_ARTIFACTS_ROOT` may select another absolute external root.
  Never derive shared storage from a task worktree's parent or hardcode a host path.
- Use `design-archive/` for versioned design process files, `promo/` for promotional
  images/videos and their source projects, `local-packages/<edition>/` for local
  ZIPs, `private-artifacts/` for captures, release evidence and install backups,
  and `worktree-archives/` for recovery archives. Keep version/selection evidence
  and a path manifest when relocating originals; unknown approval stays unknown.
- Normal DerivedData and build logs may remain in ignored `build.noindex/`. Do not
  mix unique evidence or rollback bundles into disposable caches, or move active
  caches and release temporary worktrees merely for tidiness.
- Captures use a fresh `private-artifacts/product-captures/<run-id>/` directory;
  never clear or reuse an archive root. See `docs/operations/product-captures.md`
  and `docs/packaging.md` for output paths and authorization boundaries.
- When relocating files used by another process, record old/new paths, preserve
  safe read compatibility where needed, and hand off the change before old tools
  write again. Compatibility symlinks are not output roots or permission to delete
  their targets. Never execute historical runners as a migration or restore tool.

## Build host

- The build host does heavy builds and runs dispatched tasks. The owner host is
  the only machine that reviews, merges, packages or releases; `dev` lives there.
  SSH aliases, repository roots and worktree roots are supplied by the task's
  local configuration, never hardcoded in public documentation.
- The build host fetches, never pushes. Configure `origin` for GitHub and an
  `owner` remote for the owner host's repository root. Before every task run
  `git fetch origin --prune && git fetch owner`, then branch from the named base
  (default `owner/dev`; `origin/main` only when told). If the base is behind
  `origin/main`'s tree, report it instead of guessing.
- One task, one worktree under `<worktrees-dir>/<slug>` on `build/<slug>`.
  Commit the result there (one commit, plain message); the owner host fetches
  its configured build-host remote and squashes the task into `dev`.
- A rework request ("打回") continues on the same task branch with a new commit;
  never rebase or force-reset a branch the owner host has already fetched.
- The build host may build, run and debug its own Dev build within task authorization;
  it never runs `scripts/package_local.sh`, `scripts/ship.sh`, pushes, or touches
  GitHub beyond fetch. When working remotely on Thor, the owner's independent
  build environment, quitting, launching and relaunching task-related app
  instances for builds or validation is preauthorized; do not ask again.
  This exception does not extend to apps on the owner host.
- Each task ends with a short report: base commit, branch, what changed, build result
  with the first errors verbatim, and anything left unverified.
- Decisions that should outlive a task go into this file or `docs/` on the owner
  host, never only into one machine's agent memory.

## Layout (four layers, one way)

- `Tivano/Core` (models, pure support) reaches into nothing else in the app.
  `Tivano/Services` (Git, Store, Providers) and `Tivano/UI` (Chrome, Common,
  Markdown, Theme, Sound) reach only into Core. `Tivano/App` (entry, model, runtime,
  windows, captures and every feature view) reaches into everything.
- New code goes in the lowest layer whose dependencies it has. A Core file that needs
  the provider registry, the settings or a view is in the wrong layer: split the part
  that needs them into an extension in the layer above (see `App/HydraCookbook+Resolve.swift`).
- There is no test target; verification uses `python3 scripts/verify.py` (see Checks).

## Checks

- Before merging into dev, run `python3 scripts/verify.py` in the integration
  worktree. It runs the fast checks the change touches and builds only when app
  inputs changed; slow and GUI checks run on the build host (`--slow` or `--all`
  locally when the change is aimed at them). Any FAIL, TIMEOUT or missing
  prerequisite blocks the merge. Never weaken assertions, timeouts or thresholds
  to make checks pass.
- `scripts/verify.py` auto-selects `preview` as `--base` when `HEAD` carries
  unmerged preview commits (otherwise `dev`), reuses a lock-guarded shared
  `<artifact-root>/private-artifacts/verify-derived.noindex` across local
  worktrees (falling back to worktree-local `build.noindex/verify-derived` when
  busy or on `tivano.ci.owned=true`), and runs local non-GUI builds/checks under
  mild utility QoS + `nice 10` reserving 2 CPU cores (`--full-speed`,
  `TIVANO_VERIFY_FULL_SPEED=1`, or `git config tivano.verify.fullSpeed true`
  runs unthrottled).
- Run long checks so the result survives the session (background with an
  output file) and wait with `python3 scripts/ci_gate.py check --wait`, not
  sleep loops. A flaky build-host check is rerun alone with
  `python3 scripts/ci_gate.py rerun <rev> --only <check>`; the record keeps the
  rerun history so recurring flakes get fixed, not retried forever.
- When fixing a bug an offline check can catch, add or extend that check in the
  same commit and register its covered files in the `verify.py` registry.
- Check scripts must fail explicitly when extraction markers or replacement
  targets do not match; never silently fall back to real network, Keychain or
  user data.
- The build host re-runs `scripts/verify.py --all` on every new dev commit
  (see docs/operations/build-host-ci.md); after fast-forwarding dev,
  `python3 scripts/ci_gate.py kick` starts it immediately. A commit that differs
  from a passing ancestor only in CHANGELOG.md and version keys, on an unchanged
  build-host toolchain, reuses that pass (`reused_from`).
- `scripts/ship.sh` refuses to release a dev commit without a passing build-host
  record; `TIVANO_SKIP_CI_GATE=1` overrides only on an explicit owner instruction
  for that release.

## Refactoring, provider quirks and fix ledger

- A check used as the acceptance referee for a refactoring must not be modified
  in the same commit; when a check genuinely must change, prove with a negative
  control that it still catches the old bug.
- Every vendor/provider bug fix includes a corresponding fake-peer test case.
- New vendor-specific ACP logic belongs in `ACPSession+<Vendor>.swift` or
  provider capability flags; never add new hardcoded vendor-name branches to
  the shared `ACPSession.swift` core.
- Hotspot files (such as `ThreadRuntime.swift`, `ThreadTimeline.swift` /
  `ThreadTimelineView`, `ACPSession.swift`, and `Storage.swift`) must not grow
  net lines; place new logic in dedicated files or extensions.
- Any change to library load, partition, or recovery paths
  (`Storage.loadLibraryRecovering`, `Storage.recoverLibraryElements`, or
  `LibraryPartitionStore.swift`) must add or extend a
  `scripts/library_split_checks.py` case in the same commit.
- Every bug-fix commit on `dev` must carry a `Fix-Class` trailer: leave a blank
  line after the subject followed by `Fix-Class: <bucket>`, where `<bucket>` is
  one of `render`, `lifecycle`, `vendor`, `storage`, `checks`, or `other`. Run
  `python3 scripts/fix_ledger.py` to output monthly bucket counts (and hotspot
  attribution), and `python3 scripts/fix_ledger.py --check` to validate
  trailers.
- Do not start proactive structural refactors; see `docs/architecture/maintenance-triggers.md` for quantitative maintenance-mode triggers, campaign baselines, and rejected proposals.

## Performance work

- Before a performance pass, an audit of past regressions or a new
  optimization direction, read `docs/performance/README.md`: hot-area map,
  techniques that worked, rejected or reverted attempts, patch-on-patch
  areas, a routine checklist, open debt and the measurement toolbox.
- It narrows where to look; it is not a recipe. Measure the current symptom
  first, treat historical numbers as observations rather than thresholds,
  and never trade appearance, interaction semantics or data safety for speed.
- After a performance round, add its row to the README's case index and
  update the sections it changed; keep the detailed report as its own file in
  `docs/performance/`.
- Before changing timeline or text rendering, embedded SwiftUI hosting views,
  `NSTextView` subclasses or window layout, read
  `docs/performance/render-path-invariants.md`; it records mechanisms to
  preserve, not code to freeze.

## Hydra heads (the chat team)

- A head never builds or otherwise verifies: no `xcodebuild`, no `scripts/quick_run.sh`, no `scripts/verify.py` or other check command. It edits the files the lead briefed it on and reports, nothing more.
- The lead runs the build and checks (`python3 scripts/verify.py`) in the checkout after the heads report, within the owner's authorization.

## Relaunching

- On the owner host, NEVER run `scripts/quick_run.sh` or otherwise launch or relaunch Tivano unless the owner explicitly asks for it in that moment. For visual checks on the owner host, `scripts/quick_run.sh` builds Debug in `build.noindex` and launches a temporary isolated instance (`--website-captures`, default `--blank-home`, demo args passable) without installing or touching Release data or Keychain. Remote work on Thor follows the standing quit/launch/relaunch authorization above.
- Agent-initiated build-only verification inside the worktree is fine and does not install. An explicit owner request to build/package an app also authorizes updating the requested edition(s) in `/Applications` via `scripts/package_local.sh`, unless the owner explicitly asks for build-only.
- An explicit request to package Tivano Preview (or to show a change in it) authorizes the agent to quit the running Preview app before packaging, even when the agent's own session runs inside it; do not ask again. Do the quit-wait-package(-reopen when showing was asked) in one detached job so it survives the session ending, and verify the old process exited before replacing the bundle.
- For Release, packaging alone does not authorize quitting or launching. If it is running, request an explicit quit; do not overwrite its running bundle.
- On the owner host, "finish", "merge", "done" or "test it" do not imply relaunch — only an explicit request to run/relaunch the app does. Thor's standing authorization also covers isolated capture instances used for validation.

## Local packaging, editions and shared data

- Package locally only on an explicit owner request; a merge or a release never packages or installs. The owner host does not keep a permanent `Tivano Dev.app` installed; use `scripts/quick_run.sh` for visual checks (only on explicit request). `scripts/package_local.sh` requires an explicit edition flag (`--release`, `--preview`, `--dev`, or `--both`) and updates only the requested edition(s) in `/Applications` (never leave a requested package only in DerivedData). Release is normally updated by the owner through the in-app updater, which keeps that path tested. See `docs/packaging.md` for full local packaging and preview rules.
- Release owns production data: `~/Library/Application Support/Tivano`, `~/.tivano` and Keychain service `Tivano`. Dev / Debug builds (`dev.tivano.Tivano.dev`) own test data: `~/Library/Application Support/Tivano Dev`, `~/.tivano-dev` and Keychain service `Tivano Dev`. Never import production data/preferences/credentials into Dev or Preview automatically or share any edition’s store with Droppy Code.
- Compatible isolated editions may run together; keep edition leases, the cross-edition repository lock for Hydra merges and isolated capture storage. Each edition is its library's only writer, so stores are written directly, without cross-process merges or polling. Provider CLI credentials and user-owned project folders remain external, not edition-owned. For one-time offline separation of legacy shared Tivano/Droppy libraries, see `docs/shared-library.md`.
- Tivano Preview is the local edition built from the current `preview` branch when one exists, separate from the public prereleases (which use the Release identity so testers update in-app): bundle id `dev.tivano.Tivano.preview`, `~/Library/Application Support/Tivano Preview`, `~/.tivano-preview`, Keychain service `Tivano Preview`, a blue PRE icon (`swift scripts/generate_dev_icon.swift preview`), no in-app updates. It uses `config/preview.xcconfig` with version `X.Y.Z-preview.N` and is packaged with `scripts/package_local.sh --preview`. Every commit the owner asks to land in pre advances N in the same commit (`scripts/set_version.py preview next`); packaging never changes it.
- Release uses `config/release.xcconfig`; Dev uses `config/dev.xcconfig`. Versions are set in their respective xcconfig files; Dev displays a `dev-` prefix. Keep Apple's bundle version numeric; Dev's prefix is presentation metadata.
- Versions follow dev's code. Every merge into dev advances Dev's patch version in the same commit (`scripts/set_version.py dev x.y.z`), so one Dev version is one dev revision and Dev always leads or equals Release. Packaging never changes a version.
- Release never chooses its own version: a release takes Dev's (`scripts/ship.sh` runs `set_version.py release catch-up-dev`). If Dev is not newer than the last release, the fix is a missed Dev bump, never a Release-only bump.
- The DEV badge is a derived icon; never modify the approved v1 original or the release icon.
- Local builds and packages across editions use the same Developer ID Application team, with stable bundle IDs and hardened runtime. Do not fall back to local/ad-hoc signing. This covers every build an agent launches, including scratch, diagnostic and validation builds outside a worktree: sign with the project's Developer ID Application identity (the default, or an override that selects it, as `scripts/package_local.sh` and `scripts/release.sh` do) and never build ad hoc (`CODE_SIGN_IDENTITY=-`), unsigned or with a local development identity. An ad hoc build gets a new identity on every rebuild, so each launch asks the owner for the edition's Keychain password again. Over SSH the login keychain is locked, so build in the logged-in GUI session (see `docs/operations/product-captures.md`). Public distribution also requires notarization and must not relax the updater's production verification.

## Merging (local dev, always squash)

- Daily development has one mainline: local `dev` (`main` is maintained only by
  `scripts/ship.sh` during releases; `preview` is created only on demand). The
  history inherited from upstream is already bloated: thousands of tiny Hydra
  head commits plus one merge commit per MR. Every task integration MUST land as
  exactly one new commit on the requested target branch.
- `dev` stays local. Reuse a clean detached per-target integration worktree
  (`integrate-dev` detached at `dev`, or `integrate-preview` detached at
  `preview`) so a stable Xcode `SRCROOT` lets shared `verify-derived.noindex`
  reuse incremental Swift object files across merges. Squash task changes into
  one commit there, then fast-forward `dev` in the long-lived checkout
  (`git -C <checkout> merge --ff-only <commit>`).
- A merge into dev ("合入 dev") is one commit holding the change, its
  `## [Unreleased]` CHANGELOG entry for anything user-facing, and Dev's version
  bump. It does not package. Afterwards ask the owner whether to discard the
  task worktree.
- "Merge" and "package" authorize local work only: pushing, creating a GitHub
  PR, promoting to `main`, pushing `preview`, or publishing requires a separate
  explicit owner instruction; never infer it from a local merge request. When
  GitHub integration is separately authorized, use `gh` and squash; never push
  straight to `main`. Keep the local pre-push guard and do not bypass it (it
  allows `main`, fast-forward `preview`, and reviewed `v*` tags: `vX.Y.Z` on
  `origin/main` or preview tags).
- Do not rewrite existing history or force-push unless the owner explicitly
  authorizes a specific history migration (past migrations never carry forward).
  Squash applies to ordinary task integrations.
- Outside pull requests never merge on GitHub: main must stay dev's exact tree.
  Fetch one with `git fetch origin pull/<N>/head:pr-<N>`, test it in a worktree
  based on `dev`, and if accepted squash it into dev like any task integration.
  Keep the contributor's identity from their PR commits
  (`git log pr-<N> --format='%an <%ae>'`): they are the author
  (`git commit --author=...`) when the change is mostly theirs, otherwise a
  `Co-authored-by:` trailer. Then close the PR with a note that it ships in the
  next release. `scripts/ship.sh` carries these authors onto main's release commit.

## Releasing (credit every contributor)

- An explicit owner request to release ("发版") authorizes `scripts/ship.sh`, which does the whole release: Release takes Dev's version and `[Unreleased]` becomes it on dev, the DMG is built and notarized, a squash-merged PR makes main dev's exact tree, and the tag and GitHub Release are published. A release is always all of dev; never assemble main from selected commits. ship.sh stops if Dev's version is not newer or main's tree differs from dev's. It does not install Release.
- `scripts/ship.sh` does not require a permanent `main` checkout. It may reuse
  an existing clean `main` checkout without claiming ownership or cleaning it;
  otherwise it creates a temporary one. Release worktrees live under
  `$COMMON_DIR/tivano-worktrees.noindex` (not Git's `$COMMON_DIR/worktrees`
  registration directory); this does not change how the app manages ordinary
  Hydra worktrees. On success, remove only worktrees created by this run that
  are safe to remove; on failure, preserve remaining worktrees and artifacts.
  Never auto-clean reused worktrees.
- Preview branches are created on demand from `dev` only on an explicit owner request (never long-lived, never limited to major versions, and never created, kept long-term, or restored unprompted; current tooling assumes a single active `preview` branch at a time). While `preview` exists it runs parallel to local `dev` (`dev` is never pushed; `preview` may be fast-forward pushed to `origin/preview` only on explicit request). Merge `dev` into `preview` with an ordinary merge commit when wanted; land preview features in `dev` as one squashed commit when stable, then delete local `preview`. Delete remote `preview` only on a separate explicit owner instruction (a merge never authorizes it) after confirming ancestry (`git merge-base --is-ancestor <remote preview SHA> <landed local preview tip>`) with `TIVANO_CLEANUP_REF=refs/heads/preview` and `TIVANO_CLEANUP_SHA=<that exact SHA>`.
- An explicit owner request ("发 preview") authorizes `scripts/ship_preview.sh`: publish a GitHub-only prerelease (`X.Y.Z-preview.N`, tag `v<full-version>`, never latest) via `git commit-tree`, push only its tag, never touch `main`/dev/feeds/mirror, and do not install. Stable builds never offer previews; preview builds update in-app to any strictly newer SemVer preview or stable, with no in-app rollback (reinstall a stable DMG manually). See `docs/packaging.md` for full preview versioning, CHANGELOG, `config/release.xcconfig`, and pre-push hook details.
- Public GitHub Releases contain exactly one uploaded app installer: the notarized `Tivano-<version>.dmg`. Never upload an App ZIP as a second download, including from one-off completion scripts. Local package ZIPs and notarization submission ZIPs stay local. GitHub's automatic Source code archives are platform-generated; do not delete release tags to remove them.

- Release notes describe what changed since the previous stable release, for its users: merge every change to one feature or problem, even across versions or previews, into one line about its final state; a bug introduced and fixed between two stable releases (including in previews) is not a fix; leave out internal work; write plain, short sentences using the app's current UI names. A stable `X.Y.Z` entry aggregates its preview sections this way, and the preview sections stay below it as history.
- Every `## [x.y.z]` entry in CHANGELOG.md that ships outside work carries a `### Thanks` section, one bullet per person in the form `- Name (@github-handle): what they did (#PR).`, after Refinements.
- `python3 scripts/release_credits.py` prints the block for everything merged since the previous stable `vX.Y.Z` tag (run it while writing the entry).
- `scripts/publish_release.sh` runs `scripts/release_credits.py --check` on the notes and refuses to publish while anyone is missing.
- The app's About cards ignore the Thanks heading, so it changes nothing there.
- When a pull request from outside merges between releases, add the person to the `## [Unreleased]` entry's Thanks right away rather than at release time.

## Project contracts

- UI: always reuse ChromeSection, ChromeCard, ChromeRow, GlassPickerButton, ChromeVisualPicker and SettingsSwitch; action buttons use `.chromePillButton()`. Never invent styles, colors, fonts, spacing or custom controls.
- Design: read `docs/design/CONTRACT.md` before UI work. It records settled principles, component sizes and rejected forms; update it in the same commit when a rule changes.
- Localization: English text is the key in `Tivano/Resources/Localizable.xcstrings`. Every new user-facing string needs a zh-Hans entry. Translate faithfully, clearly and naturally; keep English for product names, provider/model names, MCP, Git, worktree, token and anything that reads worse translated. Native language names stay native.
- Follow `docs/i18n/CONVENTIONS.md` for catalog lookup and translation fragments.
