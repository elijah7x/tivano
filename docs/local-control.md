# Local-control CLI (protocol v1)

Local control controls **an already-running Tivano**. Its switch in
Settings → Connections is off by default; turn on Local control yourself to
enable the general CLI and read/write commands (`only its own switch needs to be
on`). The local socket listens whenever the library is loaded so the headless
`agent` bridge (`agentModels`, `agentRun`) and local-app draft staging
(`draftAppend`) work without turning on Local control; every other command
requires the switch and returns `disabled` while it is off. Turning the switch
off rejects new switch-gated requests without cancelling already-accepted turns
or worktree preparation. Approvals and questions remain in the App; clients can
observe waiting but cannot approve, answer, log in or grant permissions.

This is a **same-account capability**, not protection against malicious processes
with your UID. Other processes in your account can read exposed conversation
history and perform the allowed actions while it is enabled. Local control
itself has no TCP listener, background daemon, automatic App launch or direct CLI
access to library files. [Remote MCP](remote-mcp.md) is a separate switch that
serves eligible commands to cloud agents over a loopback HTTP listener; agent
bridge commands, `draftAppend`, `branch` and `settingsSet` are local-socket only.

## Install, repair and remove the PATH entry

The native `tivano-control` helper ships inside each signed App's
`Contents/Helpers`, using the App's Developer ID team and hardened runtime.
Settings → Connections → Local control → Install or repair CLI creates
a symlink in `~/.local/bin`:

- Release: `tivano`
- Dev: `tivano-dev`

Installation, repair and uninstall are **explicit user actions**. None changes
Local-control permission. Tivano never edits shell startup files; add
`~/.local/bin` to PATH yourself if necessary. Symlinks handle spaces without shell
quoting. Repair after moving the App replaces only the link identified by the
saved installation receipt. An unrelated file/link is a collision, not permission
to overwrite it. Uninstall likewise removes only the receipt-owned link. Regular
updates at the same App path need no new PATH entry.

The helper's edition is compiled in, not selected with a CLI flag. Release and Dev
have distinct socket locations, instance handshakes, data owners and PATH names.
Do not copy a helper between editions.

## Commands

Examples use Dev; substitute `tivano` for Release. UUIDs are stable thread/project
identities, not sidebar names. The CLI's working directory is never an execution
directory.

```sh
tivano-dev info
tivano-dev providers
tivano-dev projects --limit 25
tivano-dev threads --archive active --role normal --limit 25
tivano-dev threads --affiliation standalone
tivano-dev threads --affiliation project --project PROJECT_UUID
tivano-dev threads --affiliation missing_project --role all --archive all
tivano-dev thread THREAD_UUID
tivano-dev history THREAD_UUID --limit 25
# Continue a page with the returned nextCursor:
tivano-dev history THREAD_UUID --limit 25 --cursor CURSOR

# No project means an explicit standalone task, not the current UI project.
tivano-dev create --workspace local --provider codex
# Explicit project checkout or new worktree:
tivano-dev create --project PROJECT_UUID --workspace local --provider claude --model MODEL_ID
tivano-dev create --project PROJECT_UUID --workspace worktree --provider codex

# Branch an existing thread into a new chat at a turn boundary (default: through; --before keeps earlier turns and drafts that turn's prompt):
tivano-dev branch THREAD_UUID --turn TURN_UUID
tivano-dev branch THREAD_UUID --turn TURN_UUID --before

tivano-dev send THREAD_UUID --text 'Investigate the failure.'
printf '%s' 'Continue the investigation.' | tivano-dev send THREAD_UUID --stdin
tivano-dev send THREAD_UUID --text 'Continue.' --continuation providerSession
tivano-dev interrupt THREAD_UUID --turn TURN_UUID

tivano-dev operation 'INSTANCE_UUID/OPERATION_UUID/ISSUED_MILLISECONDS'
tivano-dev settings get
tivano-dev settings set textGeneration automatic
tivano-dev settings set weatherWindow false
```

`info` reports protocol/instance/edition, methods, limits and retention.
`providers` is a cached availability/capability summary, not a refresh or login.
It contains no account name, auth diagnostic, credential or environment. Unknown
authentication is reported as unknown and does not authorize submission. Provider,
model and negotiated session capabilities are checked again on a write. A model
option must be in the App's current catalog; refresh providers in the UI if needed.

Creation never inherits the selected thread's model, permissions, Hydra pair,
selection or draft. New threads use supervised permissions and Hydra off unless
`--hydra on` is passed (`--hydra off` explicitly disables it). Passing
`--hydra on` enables Hydra for the created thread and applies the provider's
saved Hydra pair, including its lead model only when `--model` is omitted. This
does not change the UI's default for new chats. A provider that cannot operate
supervised cannot be externally created. Ordinary
existing threads keep their current permissions; the CLI cannot change them.
Missing project records are errors, never standalone tasks.

A standalone task resolves to `StoragePaths.taskWorkspace(threadUUID)`; its
workspace is created on submission, not by queries. A project thread explicitly
uses either its project directory or its worktree. Worktree creation is
asynchronous: the operation and thread expose `preparing`, `ready` or `failed`.
Configured setup scripts must actually exit successfully before ready (at most
16 scripts, 120 seconds each, bounded diagnostic capture). Send is rejected while
preparing or failed. A failed checkout is retained for owner inspection, never
silently replaced with the project directory. Preparation interrupted by App
restart is marked failed rather than assumed successful. UI-created worktrees also
record pending/failed intent for CLI admission. A UI/legacy worktree whose setup
was only spawned in an interactive terminal has no observed completion boundary:
it is explicitly unsupported for CLI submission, not advertised ready. This does
not replace the UI's independent terminal workflow; worktrees created through this
CLI use the completion-observed path above.

Send is text-only. Slash-command input, attachments, queue/steering, helpers,
head/voice targets, archived threads, reverting/busy runtimes, pending
provider-history operations, working children and unsupported targets are
rejected. Eligibility/configuration/directory are rechecked after asynchronous
boundaries. The external path uses the existing persistence/execution chain but
never consumes/repopulates the UI draft or silently queues a rejected message.
The App remains the sole runtime and Store owner.

`branch` forks an eligible existing thread into a new chat at a turn boundary
(`--turn TURN_UUID`, discoverable from each entry's `turnID` field in `history`).
The default mode (`through`) keeps turns up to and including the target turn;
`--before` keeps earlier turns and populates the new thread's draft with that
turn's user text. Validation matches `send` (ordinary, unarchived thread with a
ready workspace). The operation begins in `preparing` with the source `threadID`
and transitions to `ready` with the new thread's `threadID` once created, or
`failed` (`notFound`, `busy`, `conflict` for an unavailable branch point, or
`directoryUnavailable`). `branch` is local-control only and is not exposed
through Remote MCP.

A Hydra lead accepts send/interrupt. Send is rejected as busy while any of its
heads is working or reporting. A send's operation ends with the lead's
turn; later turns the lead takes on head reports are not tracked by that operation.
Heads always run with full access, so a Remote MCP send to a Hydra lead fails
with `permission` / `hydra_requires_remote_full_access` unless Remote MCP full
access is on.

### Continuation and outcomes

- `automatic`: fresh for an unsent thread; transcript reconstruction for native
  API providers; provider-session continuation otherwise.
- `fresh`: only an unsent thread with no prior conversation.
- `providerSession`: the exact persisted session, with no start-new fallback.
  A changed resume identity or unsupported resume fails explicitly. Process-only
  Command Code startup is not advertised as exact continuation.
- `transcript`: only native API providers. This is bounded user/assistant
  transcript reconstruction (not exact tool/session recovery).

An operation progresses through `accepted`, `preparing`/`ready` for workspace
creation and thread branching, `accepted`, `ended`/`failed` for `draftAppend`,
or `accepted`, `started`, `waiting`, `ended`/`failed` for turns. Adapters
may report completion without a separate started event. `started` is the
normalized adapter's turn event, not an assertion that useful work happened.
`completed` is the adapter/provider's completion report, **not proof that the task
was done correctly**. Method return, process liveness and emitted text are not
success tests. Waiting approvals/questions stay in the UI. Provider failures
retain safe categories; full provider diagnostics stay in the App, not in a
credential-bearing transport error dump.

Interrupt acceptance is not a stopped turn. Its outcome waits for runtime
finalization and any submission stack to unwind. `stopEvidence` distinguishes
`provider_reported_interrupted` from `runtime_ended_only`; the latter does not
independently confirm provider-process termination. Completion persistence
failure is reported as failure, even if the provider reported completed.

## Write tickets, disconnects and restart limits

Before delivery, the CLI prints a ticket to stderr:
`INSTANCE_UUID/OPERATION_UUID/ISSUED_MILLISECONDS`. Save it. stdout is a JSON
response envelope. Exit 0 can mean only acceptance; exit 2 is a transport/request
error, 3 a failed operation receipt, and 4 unknown outcome.

The ledger retains a canonical payload SHA-256 and outcome, not the submitted
text. Within one instance/window, the same ticket and payload returns its receipt;
a changed payload conflicts. There are at most 16 nonterminal operations and 256
receipts. Terminal receipts are retained for one hour from ticket issuance;
capacity rejects new writes rather than evicting an unexpired receipt. Pending
operations remain tracked (bounded) until they end. A first delivery more than
30 seconds after issuance is unknown and is not executed. This prevents a stale,
evicted ticket being mistaken for a new write. Deliberately minting a new ticket
is a new operation, not an exactly-once guarantee.

For a known ticket, an explicit `--operation TICKET` on the original command can
retrieve its same-payload receipt without repeating the mutation (`draftAppend`
uses the same write-ticket ledger even when the Local control switch is off, so
replaying the identical `draftAppend` request returns its stored receipt while
`operation TICKET` itself remains switch-gated). **The client
never automatically retries a write.** After disconnect, query `operation TICKET`
first (or replay the exact `draftAppend` ticket). The in-memory ledger does not survive App restart: an old query is unknown,
and an old ticket cannot write to a new instance. Expired or unknown outcomes
require owner reconciliation, not blind resubmission. Accepted history/thread/turn
identifiers help that reconciliation but are not a durable exactly-once ledger.

## Queries and pagination

- Threads: default active (`!isArchived`) and normal (`!isHelper && !isHydraHead`).
  The `hydra` field reports whether Hydra is enabled for the thread.
  Helpers exclude heads; heads take precedence over helper status. `all` is
  explicit. Affiliation is standalone only when projectID is nil; a non-nil UUID
  with no project record is `missing_project`.
- Search is case-insensitive **title metadata only**, never transcript search.
- Projects/threads are ordered by UUID string. Limit is 1–100. Metadata cursor
  membership/order binds the filter, App instance and library-index revisions;
  any index mutation invalidates it. Volatile runtime status is sampled only for
  the requested window. A single bounded ID cache avoids full-library DTO
  serialization for small pages. Libraries over 100,000 threads or 10,000 projects
  are rejected by this interface rather than allocating without a bound.
- History is **persisted-only**, strict and read-only. It never creates a runtime,
  provider or task directory, repairs/migrates a corrupt document, or forces a
  live runtime save. It uses Store serialization and a read-only projection.
  At most the 8 MiB head plus four 8 MiB turn files are read per page. Indexed
  bodies outside that window are not loaded. Oversize legacy heads fail explicitly.
- History limit is 1–50 entries. Indexed turns follow the stored reference order;
  embedded turns follow index/UUID order; unscoped notices are last. Within a
  group, ordering is position, date, then item ID. Text is a 4,000-byte excerpt
  with an explicit `truncated` flag; attachment bytes/metadata are not exported.
  A page may be short or empty with a next cursor due to the four-file bound.
- History cursors bind the exact persisted head hash, instance and thread. A
  changed head invalidates the cursor; restart pagination explicitly. Corruption,
  missing sent-thread documents and absent referenced turns are errors, never
  empty successful recovery.

## Typed settings

Only `textGeneration` (`automatic|claude|codex|grok|pi|off`) and `weatherWindow` (Bool)
are exposed. Invalid key/type pairs are rejected before any setter runs. Writes
use AppSettings setters, not arbitrary defaults or view-only onChange behavior.
Reads/writes return stored preference and effective value separately where
different.

Non-Liquid Glass theme styles and macOS Reduce Motion suppress effective weather
window visibility (`showsWeatherNow`) without erasing `weatherWindowEnabled`.
Returning to Liquid Glass with Reduce Motion off restores that preferred
visibility. Text-generation effectiveness is the App's no-preferred-provider
choice; individual threads can prefer a different engine.

## Agent bridge (headless CLI protocol v1.1)

The `agent` subcommands run ephemeral headless sessions without creating or
persisting any `ChatThread`, do not require the Local control switch, and can
start Tivano hidden if it is not already running.

```sh
tivano-dev agent models [--json]
printf '%s' 'Summarize the workspace.' | tivano-dev agent run [--json] \
  --cwd DIR \
  [--model ID] \
  [--session SID] \
  [--system-prompt TEXT] \
  [--add-dir DIR]... \
  [--image PATH]... \
  [--video PATH]... \
  [--allow-shell] \
  [--strict-session]
```

### `agent models`

Returns a single JSON object containing `version` (`1`), `capabilities`, and
`models`. `capabilities` advertises bridge-level feature support, including
`"images": true` and `"videos": true` when `agent run` accepts local image and
video file paths (older builds without those keys decode them as `false`). Each
entry in `models` includes opaque `id`, `label`, `providerName`, and
`isDefault`, plus additive optional capability fields `provider` (the provider
identifier, such as `"claude"`, `"codex"`, `"antigravity"`, or `"tivanoCode"`),
`supportsImages`, and `supportsVideo`:

```json
{
  "version": 1,
  "capabilities": {
    "addDir": true,
    "allowShell": true,
    "images": true,
    "strictSession": true,
    "systemPrompt": true,
    "videos": true
  },
  "models": [
    {
      "id": "antigravity/gemini-2.5-pro",
      "isDefault": true,
      "label": "Gemini 2.5 Pro",
      "provider": "antigravity",
      "providerName": "Antigravity",
      "supportsImages": true,
      "supportsVideo": true
    }
  ]
}
```

### `agent run` options

- `--cwd DIR` (required): working directory for the run (resolved to an absolute
  existing directory).
- `--model ID`: opaque `id` from `agent models`; omitted uses Tivano's default
  model (or the reused session's model when `--session` hits).
- `--session SID`: reuse an existing in-memory ephemeral session when provider,
  model, `cwd`, `systemPrompt`, canonicalized `addDirs`, and `allowShell` match,
  and any attached videos' parent directories are already covered by `cwd` or
  the session's authorized directories.
- `--system-prompt TEXT`: optional caller-supplied system instructions. Forwarded
  natively where supported and prepended in `<system_instructions>` on the first
  turn of a fresh session for providers without a native append-system-prompt hook.
- `--add-dir DIR` (repeatable): additional existing directories allowed alongside
  `--cwd`. Invalid or missing directories fail with `bad_request`.
- `--image PATH` (repeatable): attach up to `8` local image files (`public.image`,
  at most `25 MiB` / `26,214,400` bytes each). Relative CLI paths are resolved
  against the CLI's current directory; `ControlAgentRun.images` carries absolute
  file paths rather than inline base64 to stay within the `1 MiB` (`1,048,576`-byte)
  socket frame cap. Validated images are forwarded natively to vision-capable
  providers (such as Claude Code, Antigravity ACP, Codex, Pi, and Tivano Code).
  Missing, non-regular, non-image, oversized, or excessive files—or selecting a
  model with `supportsImages: false`—fail with `bad_request`.
- `--video PATH` (repeatable): attach up to `4` local video files (`public.movie`,
  at most `100 MiB` / `104,857,600` bytes each). Like `--image`,
  `ControlAgentRun.videos` uses path-based validation rather than inline base64
  to stay within the `1 MiB` socket frame cap, and each video's symlink-resolved
  parent directory is automatically authorized alongside `--add-dir` for the
  session. Missing, non-regular, non-video, oversized, or excessive files fail
  with `bad_request`.
- `--allow-shell`: permits shell command execution in the headless session. By
  default shell execution and interactive prompts are disabled.
- `--strict-session`: when `--session` is given and expired, unknown, or has a
  changed configuration, fail with `error` (`code: "session_expired"`) instead of
  starting a fresh session.

When `--video` (or `ControlAgentRun.videos`) is supplied, `agent run` delivers
each validated video according to the selected model's video capability rather
than silently degrading to text-only execution:

- **Native video protocol**: Where supported—such as Tivano Code configured with
  a Google Gemini endpoint and a multimodal Gemini model—Tivano uploads the
  video via the resumable Google Gemini Files API, streams the turn over native
  `generateContent` (`fileData`), and automatically cleans up the remote uploaded
  file.
- **Local media context and directory authorization**: For video-capable CLI
  engines that inspect local video files directly (such as Antigravity Gemini
  models), Tivano authorizes each video's parent directory alongside `--add-dir`
  and appends an explicit `<attached_videos>` context block listing the resolved
  absolute file paths and MIME types so the agent reads the video directly via
  its native file-reading tool.
- **Unsupported models**: When the selected model cannot process video
  (`supportsVideo: false`), `agent run` fails immediately with terminal `error`
  `code: "unsupported_video_modality"`.

### NDJSON event stream

Every event on stdout is one JSON object per line. Protocol v1.1 is strictly
additive over v1.0:

- `{"type":"session","session":"<id>","resumed":true|false}` — emitted on valid
  reuse (`resumed: true`) or after a new provider session starts (`resumed: false`).
- `{"type":"text","delta":"..."}` / `{"type":"thinking","delta":"..."}`
- `{"type":"tool_start","id":"...","name":"...","input":{...}}`
- `{"type":"tool_end","id":"...","ok":true|false,"status":"completed"|"failed"|"declined","summary":"..."}`
  — `status` and trimmed `summary` (capped at 500 characters) are included when available.
- `{"type":"file","path":"/abs/path"}`
- `{"type":"done","stopReason":"end_turn"}` — terminal success event (`stopReason` optional).
- `{"type":"error","code":"...","message":"..."}` — terminal error event. Error
  codes: `app_unavailable`, `model_unavailable`, `bad_request`, `internal`,
  `session_expired`, `policy_denied`, `interrupted`, `unsupported_video_modality`.

When a headless policy auto-declines a tool call and the provider aborts or ends
with no emitted text and no touched files, Tivano performs at most one automatic
recovery turn on the same session explaining the policy constraint. If the run
still ends aborted or empty due to policy denial, it emits `error` with
`code: "policy_denied"` rather than a false `done`.

## Drafts from local apps (`draftAppend`)

Companion macOS apps running under the same user account (such as Markode) can
stage prompt text and media attachments—images (`public.image`) and videos
(`public.movie`, such as `.mp4`, `.mov`, and `.m4v`)—into an ordinary chat's
composer draft so you can inspect, edit, or switch chats before pressing Send.
`draftAppend` **never** submits a turn, queues a follow-up, creates a thread, or
reads conversation history. `tivano` / `tivano-dev` / `tivano-preview` expose no
CLI subcommand for `draftAppend`; local apps speak the Unix socket directly.
`LocalControl.methods` ends with `"draftAppend"` and `ControlWelcome` advertises
`"maxDraftAttachments": 8`.

### Admission and gates

- **No Local control switch required**: `ControlCommand.worksWithoutLocalControlSwitch`
  is `true` for `agentModels`, `agentRun`, and `draftAppend` (and `false` for all
  other commands); `isAgent` remains `false` for `draftAppend`.
- **Local socket only**: Tivano does not expose `draftAppend` over Remote MCP,
  and any `.remote` request is refused with top-level `permission`.
- **Transport and ticket rules still apply**: `0700` account/edition directories,
  `0600` socket permissions, `getpeereid` same-UID verification, handshake and
  per-request `instance` pinning, active-request and pending-operation bounds,
  and full `ControlLedger` write-ticket semantics. Replaying the same ticket and
  payload returns the original receipt (`ended` or `failed`) without appending a
  second time; reusing a ticket ID with a modified payload fails with `conflict`;
  a new ticket whose `issuedAtMilliseconds` is more than 30 seconds off Tivano's
  clock returns an operation outcome with `state: "unknown"` without touching the
  draft.

### Wire JSON examples

Request targeting the front window's selected chat (`threadID` omitted):

```json
{
  "command": {
    "draftAppend": {
      "_0": {
        "activate": true,
        "attachments": [
          "/Users/alice/Library/Application Support/Markode/bundles/20261130-172000-a1b2c3/overview-1.png",
          "/Users/alice/Library/Application Support/Markode/bundles/20261130-172000-a1b2c3/crop-1.png"
        ],
        "source": "Markode",
        "text": "Please make this UI change. The number matches the numbered red box in the screenshots.\n\n…",
        "ticket": {
          "id": "33333333-3333-3333-3333-333333333333",
          "instance": "22222222-2222-2222-2222-222222222222",
          "issuedAtMilliseconds": 1764494400000
        }
      }
    }
  },
  "id": "11111111-1111-1111-1111-111111111111",
  "instance": "22222222-2222-2222-2222-222222222222"
}
```

Success response (`state: "ended"` with the resolved `threadID`):

```json
{
  "id": "11111111-1111-1111-1111-111111111111",
  "result": {
    "operation": {
      "_0": {
        "state": "ended",
        "threadID": "44444444-4444-4444-4444-444444444444",
        "ticket": {
          "id": "33333333-3333-3333-3333-333333333333",
          "instance": "22222222-2222-2222-2222-222222222222",
          "issuedAtMilliseconds": 1764494400000
        },
        "updatedAt": "2026-11-30T09:20:00Z"
      }
    }
  }
}
```

### Failure shapes, validation rules, and `code` / `detail` values

`draftAppend` failures have two wire shapes depending on whether the write ticket
has been accepted into `ControlLedger`:

1. **Pre-ticket gate / transport failures** return a **top-level `error`**
   (`{"id": "...", "error": {"code": "...", "detail": "..."}}`): `disabled` (not
   listening), `permission` (Remote MCP caller), `instanceMismatch`, `shutdown`,
   active-request or ledger-capacity `busy`, `conflict` (same ticket with
   different payload), request-frame `bounds`, `persistence` (external writes
   blocked), or malformed JSON `invalidRequest`. Tickets more than 30 seconds off
   Tivano's clock return `result.operation` with `state: "unknown"`.
2. **Post-ticket target and input validation failures** return an **operation
   result** (`result.operation._0`) with `state: "failed"` and
   `error: {"code": "...", "detail": "..."}`:

| Rule | `code` | `detail` |
| --- | --- | --- |
| `source` exceeds 256 UTF-8 bytes | `bounds` | `source_too_long` |
| `text` exceeds `maxText` (`65,536` UTF-8 bytes) | `bounds` | `text_too_long` |
| `text` is empty after trimming whitespace and newlines | `invalidRequest` | `empty_text` |
| Trimmed `text` starts with `"/"` | `invalidRequest` | `slash_command` |
| `threadID` omitted and no chat is selected in the front window | `notFound` | `no_selected_thread` |
| `threadID` does not match a known thread | `notFound` | *(nil)* |
| Target thread is archived | `archived` | *(nil)* |
| Target thread is a helper, Hydra head, or voice session | `unsupported` | *(nil)* |
| Target thread's `projectID` has no matching project record | `missingProject` | *(nil)* |
| User is editing an already-sent message in the target chat | `busy` | `editing_message` |
| `attachments.count` exceeds remaining draft slots (`room`, checked before filesystem access and again after the copies land) | `bounds` | `attachment_room=<room>` |
| Attachment path does not start with `"/"` | `invalidRequest` | `attachment_not_absolute` |
| `resolvingSymlinksInPath` + `resourceValues` lookup fails | `invalidRequest` | `attachment_missing` |
| Resolved attachment target is not a regular file | `invalidRequest` | `attachment_not_file` |
| Resolved attachment `contentType` conforms to neither `public.image` nor `public.movie` (`.mp4` / `.mov` / `.m4v`) | `invalidRequest` | `attachment_not_image` |
| Resolved attachment exceeds `26,214,400` bytes (25 MiB) for `public.image` or `52,428,800` bytes (50 MiB) for `public.movie` | `bounds` | `attachment_too_large` |
| An attachment could not be copied into Tivano's storage | `invalidRequest` | `attachment_unreadable` |

`requireOrdinaryThread(_:app:requireReady: false)` is used for target lookup, so
a preparing or failed worktree can still accept a composer draft.

### All-or-nothing attachments, draft mutation, activation, and limits

- **All-or-nothing attachments & `attachment_room` re-planning**: Every text,
  target, and attachment check runs before mutating the draft. When
  `attachments.count` exceeds the composer's free slots (`8` minus attachments
  already in the draft), Tivano fails with `bounds` and
  `detail: "attachment_room=<free_slots>"` without touching the draft. Callers
  such as Markode use `<free_slots>` to re-plan once—keeping that many attached
  media files and moving the remaining attachments to file-path references in
  `text`—before sending a new ticket.
- **Draft mutation**: Tivano first copies every symlink-resolved image or video
  attachment into its own storage with the composer's import routine
  (`Storage.importSource`), off the main actor. If any copy fails
  (`attachment_unreadable`), or the target chat, its message-edit state or its
  free slots changed meanwhile, it removes the copies and fails without touching
  the draft. Otherwise it updates the draft in one assignment: when the draft
  already contains non-whitespace characters, Tivano strips trailing whitespace
  from `existing` and sets the text to `existing + "\n\n" + trimmedText + "\n"`
  (otherwise `trimmedText + "\n"`), leaving the caret on a new line ready for
  further typing without stacking extra blank lines across repeated additions,
  and the attachments are appended in their original order, so the text never
  shows, or is sent, without its attachments.
- **Activation**: When `activate` is `nil` or `true`, Tivano closes Settings if
  open, brings the main window to the front, selects the target chat, leaves the
  tokens page and the voice stage (even when the chat was already selected), and
  focuses the composer input. Passing `activate: false` stages the draft without
  changing window focus or selection.
- **Limits**: `maxText` = `65,536` UTF-8 bytes (64 KiB); `maxDraftAttachments` =
  `8` total attachments per draft; `maxDraftAttachmentBytes` = `26,214,400`
  bytes (25 MiB) per image (`public.image`); `maxDraftVideoAttachmentBytes` =
  `52,428,800` bytes (50 MiB) per video (`public.movie`, `.mp4` / `.mov` /
  `.m4v`); `source` ≤ `256` UTF-8 bytes; non-streaming request frame ≤
  `maxRequest` (`131,072` bytes / 128 KiB).

## Transport and shutdown contract

The endpoint is under `/private/tmp/tivano-control-<uid>/<release|preview|dev>/control.sock`.
Both account/edition directories are owner-only 0700, the socket is 0600, and both
peers check UID. Symlinks/permissive or foreign endpoint entries are rejected.
An owner-only flock lease prevents two listeners from stealing an edition's
endpoint. Only its lease holder removes a stale socket; stop unlinks only the
socket inode it created. Private directories/lease file are deliberately retained.

Frames are four-byte big-endian lengths followed by JSON. The first frame is a
version/edition/optional-expected-instance handshake; every subsequent request
also pins the negotiated instance. Limits: eight connections/active handlers,
one request in flight per connection, no pipelining, 128 KiB request, 1 MiB frame,
64 KiB text, and 30-second connection deadlines. The CLI uses a 15-second bounded
exchange, and `--stdin` has a 15-second/64 KiB bound. A connection flood cannot
create unbounded detached read handlers. While the library is loaded and Local
control is off, the socket listens idle (no repeating poll or provider work) and
admits only `agentModels`, `agentRun` and `draftAppend`; enabled idle likewise
does not poll the request handler.

Before the updater/quit flush boundary, the service stops admission and revokes
connections. A pending accepted mutation (including preparation and post-send
cleanup) refuses the flush rather than silently cancelling work or allowing
post-flush writes. Wait for the operation or stop it in the UI, then retry.
A failed flush/installer launch/refused handoff restores admission if the gates
are still enabled. Successful quit keeps it closed. A new App process always
requires a new handshake and has unknown old operation outcomes.

## Validation and owner-side gates

The maintained checks are build-only or synthetic non-GUI:

```sh
# Use fresh, external, sufficiently short artifact paths; never put these in source.
python3 scripts/local_control_checks.py /absolute/external/short-run
python3 scripts/local_control_domain_checks.py /absolute/external/domain-run
```

The first runs production protocol/socket/client/ledger/Store projection/installer
code with synthetic fixtures (including `draftAppend` wire encoding/decoding,
`ControlWelcome.maxDraftAttachments`, `worksWithoutLocalControlSwitch`,
`ControlLedger` dedup/conflict/30-second freshness, and `maxText` socket
framing), plus compiled-edition native CLI parser
checks. The second injects selected production App/runtime/settings/draft
declarations verbatim into synthetic framework/provider/disk dependencies
(covering `validatedDraftText`, `joinedDraftText`, `validatedDraftAttachments`
room/symlink/UTType/25 MiB image and 50 MiB video checks, and structural
assertions for switch-off
local admission, Remote MCP refusal, pre-mutation validation order, and never
sending from `appendDraft`). Its front-door and
failure checks **do not execute a real provider or the full App**. Structural
assertions supplement, not replace, execution/persistence integration tests.
No harness initializes the App entry point or accesses a real library/account,
install directory or live updater. All fixtures, binaries, caches and logs go
under the supplied external artifact path.

Validation remains four rounds, not a fixed retry count:

1. Connection/isolation: disabled, handshake, wrong edition/instance/version,
   permissions, revocation, framing/connection/handler limits.
2. Functional: standalone/project/worktree readiness and actual setup completion,
   metadata/history pages, creation/submission/continuation/interruption, settings.
3. Failure/recovery: duplicate/simultaneous writes, disconnect, missing directory,
   persistence failure, restart/unknown receipts, shutdown/version mismatch.
4. Performance/regression: disabled vs enabled-idle vs controlled queries, bounded
   descriptors/memory, no unintended runtime/provider creation.

**Pending owner authorization/verification:** a successful prescribed signed
Debug xcodebuild and embedded-helper signature/link/resource verification; actual
App/GUI enable/disable/revocation; each real provider/model/session continuation
and interruption; approvals; real setup/persistence faults; moved-App PATH repair
and update/quit failure restoration; real disabled/idle/query performance and UI
regression measurements. Synthetic timings and type diagnostics are not passes
for these. Do not launch, package, install or exercise live update/provider paths
without the owner's separate authorization.
