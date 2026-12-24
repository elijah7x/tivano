# AGENTS.md — Tivano agent workflow

## Worktrees & mainline

- The single mainline is local `main` (the legacy `dev` branch and `integrate-dev` worktree are retired).
  The long-lived checkout always stays on local `main`; never check out `main` in another worktree.
- When the long-lived checkout is clean and there is no concurrent conflict, single-task changes may be made
  directly on `main` in the long-lived checkout. When multiple tasks or agents run concurrently, the main
  checkout has unfinished changes, or the change is large, use an isolated worktree branched from `main`
  (e.g., `worktrees.noindex/<task>` or a Tivano session worktree) and merge back into local `main` when done.
  On macOS, `<worktrees-dir>` should end with `.noindex` or `.metadata_never_index`.
- From 4.0 on, the branches diverge for good: `beta` is the permanent 4.0 line and `main`, the 3.x
  releases and `preview` are the stable line, which never contains Workspace or any later 4.0-only
  feature. Only `main` merges into `beta` (ordinary merge commit); nothing merges from `beta` into
  `main` or `preview`, and the split ends only on the owner's explicit decision. 4.0-only work
  branches from `beta`; fixes that also apply to 3.x land on `main` first and merge over. A new
  4.0-only file goes into `config/beta-only-paths.txt` (identical on both lines) in the same commit;
  `scripts/release_line_checks.py` and the pre-push guard enforce the line (`docs/packaging.md`).
- Ask before discarding a task worktree after merge; remove only authorized safe worktrees (`git worktree remove
  <path>`, never force-remove unfinished work), and never delete the long-lived checkout or another agent's worktree.

## Workspace hygiene

- Maintained source, active assets, design decisions, and generators belong in Git; exploratory mockups,
  rejected candidates, recordings, ad hoc deliveries, and recovery archives belong outside source checkouts
  (never use `.gitignore` as a filing system).
- Resolve the external artifact root from the physical Git common-dir (parent of shared `.git` is the
  long-lived checkout; its parent is the default root, overridable by absolute external `TIVANO_ARTIFACTS_ROOT`).
  Never derive shared storage from a task worktree's parent or hardcode host paths.
- Keep disposable DerivedData/logs in ignored `build.noindex/`. Never mix unique evidence or rollback bundles
  into caches, treat compatibility symlinks as output roots or deletion permission, or execute historical
  runners as migration/restore tools.
- Captures use a fresh `private-artifacts/product-captures/<run-id>/` directory; never clear or reuse an
  archive root. See `docs/operations/product-captures.md` and `docs/packaging.md` for artifact layout/relocation.

## Build host

- Heavy builds, optional CI, and dispatched tasks can run on the build host; only the owner host reviews, merges,
  packages, or releases (`main` lives there). Never hardcode SSH aliases or host paths in public docs.
- The build host fetches only (`origin`, `owner`), never pushes or runs `package_local.sh`/`ship.sh`; rework
  ("打回") adds a new commit on the same `build/<slug>` branch without rebasing or force-resetting.
- On Thor, quitting, launching, and relaunching task-related Dev or isolated capture instances for builds or
  validation is preauthorized without re-asking (never on the owner host). Record lasting decisions in
  `AGENTS.md` or `docs/` on the owner host, not only in one machine's memory. See `docs/operations/build-host-ci.md`.

## Layout (four layers, one way)

- `Tivano/Core` (`Models`, `Support`) reaches into nothing else in the app.
- `Tivano/Services` (`Control`, `Git`, `MCP`, `Providers`, `RemoteMCP`, `Store`, `TokenUsage`) and `Tivano/UI`
  (`Charts`, `Chrome`, `Common`, `Markdown`, `Sound`, `Theme`) reach only into Core.
- `Tivano/App` (entry, model, runtime, window, captures, control, quick chat, token usage, views) reaches all.
- Place new code in the lowest layer whose dependencies it needs; split upward dependencies into an extension
  above (see `App/HydraCookbook+Resolve.swift`). Hostless `Core` + `Services` logic tests live in the Swift
  Testing target `Tests/TivanoLogicTests/` (`python3 scripts/tivano_logic_tests.py`, also wired into
  `python3 scripts/verify.py`); write new `Core`/`Services` regression tests there in Swift rather than adding
  new Python-wrapped `swiftc` check scripts, and keep `Tests/` strictly isolated from real user data, Keychain,
  `UserDefaults.standard`, and network. App/UI/fake-peer/CLI verification continues via `python3 scripts/verify.py`.
- `runtime/tivano-code` is the TypeScript sidecar that runs Tivano Code on Pi (built with Bun by
  `scripts/build_tivano_code_runtime.sh`, contract in `docs/architecture/tivano-code-runtime.md`, checked by
  `scripts/tivano_code_runtime_checks.py`); it must never load user or project Pi extensions.

## Checks

- Run `python3 scripts/verify.py` locally before merging into `main` or finalizing a release; any `FAIL`,
  `TIMEOUT`, or missing prerequisite blocks merge or release. Independent fast checks run in a bounded worker
  pool (`--check-workers N`, `1` for serial) with locked per-slot Swift module caches; `tivano_logic_tests` runs
  the incremental `TivanoLogicTests` target when `Core`, `Services`, or `Tests/TivanoLogicTests/` change. Never
  weaken assertions, timeouts, or thresholds.
- For bugs an offline check can catch, add a Swift Testing case in `Tests/TivanoLogicTests/` (for `Core`/`Services`
  logic) or add/extend a `scripts/*_checks.py` suite registered in `verify.py` in the same commit. Check scripts
  must fail explicitly on mismatched markers/targets and never fall back to real network, Keychain, or user data.
- Thor build-host CI (`ci_gate.py` / `thor_ci.py`, tracking `main` by default) is an optional on-demand
  capability and does not block `scripts/ship.sh` by default; set `TIVANO_REQUIRE_CI_GATE=1` to enforce a
  passing build-host CI record. See `docs/operations/build-host-ci.md` for `verify.py`, `ci_gate.py`, and `reused_from`.

## Refactoring, provider quirks and fix ledger

- Never modify an acceptance-referee check in the same commit as the refactoring it guards; if a check must
  change, prove with a negative control that it still catches the old bug.
- Every vendor/provider bug fix includes a fake-peer test case. Put vendor-specific ACP logic in
  `ACPSession+<Vendor>.swift` or capability flags — never add hardcoded vendor branches to `ACPSession.swift`.
- Prefer extracting new logic into dedicated files or extensions and avoid unnecessary growth in hotspot files
  (`ThreadRuntime.swift`, `ThreadTimeline.swift` / `ThreadTimelineView`, `ACPSession.swift`, `Storage.swift`).
- Any change to library load, partition, or recovery paths (`Storage.loadLibraryRecovering`,
  `Storage.recoverLibraryElements`, `LibraryPartitionStore.swift`) must add or extend a
  `scripts/library_split_checks.py` case in the same commit.
- Downgrades are unsupported; migrations only guarantee forward upgrades. A one-time migration that writes the new
  format can go in the next minor release; a fallback that only reads an old key needs a write-back release first.
  Decoders for stored threads, and migrations whose removal would change a security default, stay.
- Bug-fix commits on `main` should carry a `Fix-Class: <bucket>` trailer (`render`, `lifecycle`, `vendor`,
  `storage`, `checks`, `other`), with bucket names validated by `python3 scripts/fix_ledger.py --check`. Do not
  start proactive structural refactors; see `docs/architecture/maintenance-triggers.md`.

## Performance work

- Before performance work, read `docs/performance/README.md`; measure current symptoms first, never trade
  appearance, interaction semantics, or data safety for speed, and log completed rounds in `docs/performance/`.
- Before editing timeline/text rendering, embedded SwiftUI hosting views, `NSTextView` subclasses, or window
  layout, read `docs/performance/render-path-invariants.md`.

## Hydra heads (the chat team)

- Heads never build or verify (`xcodebuild`, `scripts/quick_run.sh`, `scripts/verify.py`, etc.); they edit only
  briefed files and report. The lead runs builds and checks after heads report, within owner authorization.

## Authorization, packaging, merging and releasing

- **Relaunching (owner host):** NEVER run `scripts/quick_run.sh` or launch/relaunch Tivano without explicit
  current-turn authorization ("finish", "merge", "done", "test it" never imply relaunch). The owner host does
  not keep `Tivano Dev.app` installed in `/Applications`: when the owner explicitly asks in the current turn
  to open an app instance for UI/visual verification, run `scripts/quick_run.sh [args...]` (builds Debug into
  `build.noindex`, verifies Developer ID signing, opens an ephemeral isolated `--website-captures` instance
  with `--rehearse-sends --quit-on-close` without installing to `/Applications`, and quits automatically when
  its last window closes). Build-only worktree verification is fine and does not install.
- **Local packaging & quitting:** Package only on explicit owner request (`scripts/package_local.sh --release|--preview`
  are the normal owner-host install targets; `--dev` and `--both` are opt-in only if the owner explicitly
  requests a permanent `/Applications/Tivano Dev.app` install). A merge or release never packages or installs.
  Explicit Preview packaging/showing authorizes quitting Preview in one detached job (even when this session
  runs inside it); Release packaging never authorizes quitting or launching — never overwrite a running
  Release bundle.
- **Signing & edition isolation:** Every launched build (including scratch/diagnostic builds and ephemeral
  `scripts/quick_run.sh` / `--website-captures` instances) must use Developer ID Application signing with
  stable bundle IDs and hardened runtime — never ad hoc (`CODE_SIGN_IDENTITY=-`), unsigned, or local dev
  signing. Release, Preview, and Dev own isolated stores and Keychain services; ephemeral `quick_run.sh` /
  `--website-captures` instances run outside `/Applications` with per-run storage and preferences and skip
  Keychain, library locks, control sockets, and the updater. Never auto-import production data or share
  stores with Droppy Code (`docs/shared-library.md`).
- **Merging, committing & remote boundaries:** Daily changes land on local `main` by default; NEVER run
  `git commit` or `git push` without explicit authorization. When landing code changes on `main`, advance
  the local Dev version by default (`python3 scripts/set_version.py dev patch` or `x.y.z`) so each merge
  has a distinct visible version, and update `## [Unreleased]` in `CHANGELOG.md` for user-facing changes.
  "Merge" and "package" authorize local work only —
  pushing, PRs, creating/pushing/deleting `preview` or `beta`, or publishing require separate explicit authorization.
  Merging from `beta` into `main` or `preview`, deleting `beta`, or otherwise ending the 4.0 split needs
  the owner's explicit decision.
  Never rewrite history, force-push unprompted, or bypass the pre-push guard.
- **Version stepping (shared by all Hushwood products):** Step the last number (`dev patch`) once for every
  merge of code into `main`, including fixes and small features; docs, CI and script-only changes do not step
  it. The middle number (accumulated changes, or a clearly visible feature or large change such as the 3.5 base
  switch) and the first number (framework or look substantially reworked, or a flagship feature) are the
  maintainer's decision: suggest them, never step them unasked. A release ships the current Dev version, a
  released version is never reused, and never release with only a higher build. Rebuild the same version only
  when it is unreleased and its code is unchanged after packaging or notarization failed.
- **Releasing:** Explicit "发版" authorizes `scripts/ship.sh [x.y.z]` (uses the current `config/dev.xcconfig`
  version by default or an explicit `x.y.z`; creates the `Prepare` commit on `main`, builds and notarizes the
  DMG, fast-forward pushes `origin/main`, tags `vX.Y.Z`, and publishes the GitHub Release and static update
  feeds; never overwrites or installs local Release). Explicit "发 preview" authorizes `scripts/ship_preview.sh`.
  Explicit "发 beta" authorizes `scripts/ship_beta.sh` (the permanent 4.0 line). `ship.sh` and
  `ship_preview.sh` verify the stable line and `ship_beta.sh` the 4.0 line
  (`scripts/release_line_checks.py`) before anything is built; a failed check blocks the release.
  Public GitHub Releases upload only one installer (`Tivano-<version>.dmg`, never an App ZIP) and credit
  contributors via `### Thanks` + `release_credits.py --check`.
- **Release notes (all channels):** Applies to Stable (`X.Y.Z`), Preview (`X.Y.Z-preview.N`), Beta
  (`X.Y.Z-beta.N`), and `## [Unreleased]`, using `## [3.0.0]` in `CHANGELOG.md` as the style benchmark. Write
  1–2 short user-facing sentences per bullet leading with the subject or outcome rather than commit verbs;
  omit internal work, CLI flags/subcommands, CLI version gates, protocols, code symbols, and pixel specs;
  group small fixes/tweaks; write natural English and idiomatic `zh-Hans` independently instead of translating
  nested English clauses word-for-word. Review and tighten before every `ship.sh`, `ship_preview.sh`, or
  `ship_beta.sh` (full criteria in `docs/packaging.md`).
- Runbooks: `docs/packaging.md` (editions, packaging, versions, Preview/Beta, outside-PR credits, release-note prose)
  and `docs/public-release.md` (single-mainline release pipeline, notarization, static update feeds, publication).

## Project contracts

- **UI & Design:** Reuse shared UI primitives (`ChromeSection`, `ChromeCard`, `ChromeRow`, `GlassPickerButton`,
  `ChromeVisualPicker`, `SettingsSwitch`, `.chromePillButton()`) and follow `docs/design/CONTRACT.md` (read
  before UI work; update in the same commit when a rule changes).
- **Localization:** English is the key in `Tivano/Resources/Localizable.xcstrings`; every new user-facing string
  needs a natural `zh-Hans` entry (keep English for product/provider/model names, MCP, Git, worktree, token, and
  native language names). Follow `docs/i18n/CONVENTIONS.md`.
