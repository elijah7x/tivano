# Tivano Code runtime

Tivano Code runs on [Pi](https://github.com/earendil-works/pi): one bundled sidecar process, `tivano-code-runtime`, hosts
every Tivano Code session of the app on Pi's SDK (`@earendil-works/pi-coding-agent`, pinned). The harness (agent loop,
tools, provider wire formats, compaction, retries, session files) is Pi's; Tivano keeps the product layer (BYOK endpoints
and Keychain, approvals, MCP hub, Hydra budgets, timeline). There is no second engine and no switch: a copy of the app
without the runtime (a Debug build made without Bun) reports it as missing instead of starting a session.

Swift side, in `Tivano/Services/Providers/TivanoCode/`: `TivanoCodeSession` (a `PiSession`), `TivanoCodeRuntimeHost` (the
process and its channels), `TivanoCodePiModels` (endpoint and model configs), `BYOKCatalog` (presets, credential checks,
readable errors), `WireModelList` (`/models` lists), `GeminiFiles` (video uploads).

## Threads from before 3.5

Until 3.5 Tivano Code ran an in-process Swift agent with its own session files (`tivano-code/sessions/`). Session ids now
start with `pi-`; a stored id without that prefix cannot resume, so the thread's next message opens a new session seeded
with its recent text exchanges (`seedMessages`, at most 40 messages and 60,000 characters). Nothing reads the old files;
deleting a thread or rewinding it removes them.

## Process model

- One runtime process per app instance, started lazily by `TivanoCodeRuntimeHost` on the first Tivano Code session and
  terminated after 5 minutes without open sessions or when the app quits. A crash closes every open channel (each
  session reports `exited`), and the next session start relaunches the process.
- Binary: `Tivano.app/Contents/Helpers/tivano-code-runtime` (Developer ID, hardened runtime, timestamp,
  `config/tivano-code-runtime.entitlements`). `TIVANO_CODE_RUNTIME=/abs/path` overrides the location (checks and dev).
  `scripts/build_tivano_code_runtime.sh` signs its own output with the team's Developer ID too: the signature
  `bun build --compile` leaves is invalid on macOS and the kernel kills the binary at launch.
- Environment: the provider environment Tivano already builds for CLIs (login-shell `PATH` etc.), plus
  `PI_OFFLINE=1`, `PI_SKIP_VERSION_CHECK=1`, and `PI_CODING_AGENT_DIR=<StoragePaths.root>/tivano-code/pi-agent`. The
  runtime itself defaults `PI_CODEMODE_MAX_WORKERS` to 32 (see Codemode).
  API keys are never put in the environment, argv, or on disk; they travel only inside `open_session` / `set_model`.
  An endpoint that takes no key (`apiKey: null`: Ollama, LM Studio) gets an in-memory placeholder key, because Pi
  refuses to send without one, and its requests carry no auth header (`before_provider_headers` sets `authorization` /
  `x-api-key` to `null`, which the OpenAI and Anthropic clients treat as removal). An auth
  header the endpoint sets in its own headers is kept.
- Isolation: the runtime writes `<agent dir>/settings.json` itself at startup (no secrets) with
  `defaultProjectTrust: "never"`, `images.autoResize: false`, `enableSkillCommands: false`. It loads no extensions from
  disk (no `~/.pi/agent/extensions`, no project `.pi/extensions`), no skills, prompt templates, or themes, and neither of
  Pi's built-in `tool_search` and MCP extensions. Two extensions are compiled in: Tivano's and Pi's `codemode` (below).
- Project rules (`src/guidance.ts`): Pi loads one rules file per folder (`AGENTS.override.md`, `AGENTS.md`, then
  `CLAUDE.md`, first match) from the filesystem root down to the working directory, as Claude Code and Codex read
  ancestors too. The old engine read only the project root, but read both `AGENTS.md` and `CLAUDE.md`. Pi has no size
  limit, so the runtime holds the files to 16 KB each and 32 KB together, nearest folder first; a file that does not
  fit is replaced by its path and an instruction to read it. Pi reads them when the session opens.
- Session files: `<StoragePaths.root>/tivano-code/pi-sessions/<sessionId>.jsonl` (Pi's own session format). Ephemeral
  sessions (`SessionConfiguration.isEphemeral`) stay in memory (`sessionFile: null`). Fork copies the source file to
  the new id before `open_session`.
- Cost (Pi 1.10.0, Bun 1.4, signed binary, local fake provider, M4 Air): launch to `hello` ~0.55 s, to the first
  delta of a new session ~0.7 s; `open_session` on a running runtime ~12 ms. Physical footprint ~49 MB idle,
  ~78 MB with one session after 10 turns, ~103 MB with 5, ~117 MB with 20 such sessions (RSS reads 85 / 117 / 147 /
  174 MB; earlier prototype: 20 concurrent 40-turn sessions peaked at ~260 MB RSS). The process is the main cost of
  running on Pi; the comparison with the old in-process agent is in
  `docs/performance/tivano-code-pi-engine-2026-12-21.md`.
- Where the idle memory goes (measured with single-purpose binaries): Bun itself ~17 MB; loading the 12 MB bundle
  ~34 MB; evaluating `@earendil-works/pi-coding-agent`'s module graph ~30 MB, most of it terminal UI, interactive
  mode, and extension-loading code the runtime never calls (`pi-agent-core` alone is ~3 MB, the OpenAI and Anthropic
  SDKs ~10 MB). The package has no side-effect-free entry for the SDK: its core modules pull the same graph, and
  blanket stubs fail at startup (the TUI theme and telemetry initialize at import time). A curated slim entry with
  hand-written replacements could bring idle memory to roughly 40-50 MB at the cost of upkeep on every Pi upgrade.
- Idle sessions: a session resumes from its file, so an idle thread's session (10 minutes unselected) and a finished
  Hydra head's session are stopped like CLI sessions. With no channel left, the runtime quits after 5 minutes.
- Memory after sessions close: closed sessions are collected and their memory is reused (four rounds of 30 sessions x
  6 turns stay at ~160-195 MB RSS). One second after the last session closes, the runtime runs a full collection and
  `Bun.shrink()` so the pages go back to the system (physical footprint ~119 MB with 30 sessions, ~43 MB 10 s after
  they close; without it ~72-97 MB). It never runs while a session is open or opening. Measure the runtime by
  physical footprint (`footprint`, `proc_pid_rusage`), not `ps` RSS: RSS keeps pages the allocator already freed
  until the system reclaims them, so it reads far higher (175 MB RSS at ~45 MB footprint after closing).

## Wire protocol (v1)

UTF-8 JSON, one object per line (LF), over the runtime's stdin (commands) and stdout (responses and events). stderr is
free-form diagnostics. Every session-scoped line carries `"session": "<sessionId>"`; host-level lines carry none.
Command ids (`id`) are unique per host connection; every command gets exactly one `response`:

```json
{"type":"response","session":"pi-…","id":"7","command":"prompt","success":true,"data":{}}
{"type":"response","session":"pi-…","id":"8","command":"set_model","success":false,"error":"…"}
```

### Commands (Tivano → runtime)

| `type` | Fields | Response `data` |
|---|---|---|
| `hello` | — (host-level) | `{protocol: 1, runtimeVersion, piVersion}` |
| `open_session` | `session`, `cwd`, `sessionFile` (abs path or `null`), `model` (ModelConfig), `apiKey` (string or `null`), `thinkingLevel` (or `null`), `gate` (Gate), `mcpTools` ([McpTool]), `hydra` (HydraBudget or `null`), `additionalDirectories` ([string]), `readOnlyFiles` ([string]), `deniesShell` (bool), `coordinator?` (bool, default `false`), `seedMessages` (`[{role: "user"|"assistant", text}]`, appended as plain text history only when the session is new and empty; used when a thread switches to Tivano Code mid-conversation or predates 3.5) | State |
| `close_session` | `session` | `{}` — disposes the session; no events follow |
| `prompt` | `session`, `message`, `images?` (`[{type:"image", data:<base64>, mimeType}]`), `videos?` (`[{mimeType, fileUri}]`, below) | `{}`; fails while the session is streaming |
| `steer` / `follow_up` | `session`, `message` | `{}` |
| `abort` | `session` | `{}` |
| `compact` | `session` | `{}` |
| `set_model` | `session`, `model`, `apiKey`, `thinkingLevel?` | State |
| `set_thinking_level` | `session`, `level` | `{}` |
| `set_gate` | `session`, `gate` | `{}` |
| `get_state` | `session` | State |
| `get_branch_messages` | `session` | `{messages: [BranchMessage]}` — user messages on the active branch (`sessionManager.getBranch()`), in branch order |
| `branch` | `session`, `entryId` | `{cancelled: bool, state: State}` — rewinds the session tree to before `entryId` via `navigateTree`; fails while streaming or when `entryId` is not on the active branch |
| `extension_ui_response` | `session`, `id` (the request's id), one of `value` / `confirmed` / `cancelled`, or `answers` (`Record<string, string[]>`) + `written` (`Record<string, string>`) for `ask_user` | none (no response line) |
| `mcp_result` | `session`, `id` (the call's id), `content` (`[{type:"text",text}` or `{type:"image",data,mimeType}]`), `isError` | none |

`open_session` on an id that is still open replaces that session: Tivano reopens a thread whose earlier session it
never stopped. The earlier session is closed quietly (its pending dialogs and MCP calls end, and it writes nothing more
under the id) before the new one opens.

`branch` rewinds the conversation tree in place in the same JSONL session file. Because `navigateTree` only moves
Pi's in-memory leaf pointer, a non-cancelled `branch` on a non-empty session appends a `tivano-rewind` custom entry
(`{rewoundFrom: entryId}`) to the session file: custom entries do not enter LLM context, and making it the file's
last entry ensures reopening the session later lands on the rewound branch instead of the old tail.

### Events (runtime → Tivano)

- Pi `AgentSessionEvent`s serialized exactly as `pi --mode rpc` does (`toJsonEvent`: `message_update` carries `usage`
  and an `assistantMessageEvent` without `partial`), plus `session`. Consecutive `text_delta`, `thinking_delta`, and
  `toolcall_delta` updates of one content block are merged for up to 30 ms into one `message_update` with the joined `delta` and the latest `usage`; any other line of the session
  writes the pending delta first, so order is kept. Events: `agent_start`, `agent_end` (with `willRetry`),
  `turn_start`, `turn_end`, `message_start`, `message_update`, `message_end`, `tool_execution_start`,
  `tool_execution_update`, `tool_execution_end`, `compaction_start`, `compaction_end`, `auto_retry_start`,
  `auto_retry_end`, …
- `extension_ui_request`: `{session, id, method, title?, options?, questions?, message?, notifyType?, targetId?}`, the same shape
  as Pi's RPC mode (`select`, `confirm`, `input`, `editor`, `notify`, `cancel`) plus `ask_user` (`questions: [AskUserQuestion]`).
- `user_entry`: `{session, entryId}`, emitted after Pi persists a user message to the session file so Tivano can store the
  exact `entryId` on `TurnRecord.providerTurnID` for deterministic `branch` rewind.
- `mcp_call`: `{session, id, name, arguments}`; Tivano answers with `mcp_result`.
- `extension_error`: `{session, error, …}`; `runtime_error`: `{session?, message}`.

### Types

- **ModelConfig**: `{provider, api, baseUrl, headers, authHeader, compat, omitMaxTokens?, wire?, model: {id, name, reasoning,
  input, contextWindow, maxTokens, thinkingLevelMap?}}`. `omitMaxTokens: true` (Chat Completions endpoints whose
  `WireCompat.maxTokensField` is `omit`) strips `max_tokens` / `max_completion_tokens`, which Pi always sends, from
  the request body (`before_provider_request`). `headers` include Tivano's standard headers
  (`User-Agent`, and `x-opencode-session` for opencode hosts) unless the endpoint's extra headers set them. `provider` is `"tivano-" + endpoint.id`; `api` is
  `openai-completions` (`openAIChat`), `openai-responses` (`openAIResponses`), `anthropic-messages`
  (`anthropicMessages`), or, for a turn with videos, `google-generative-ai` (provider `tivano-<id>-gemini`); `compat` is Pi's per-API compat object, mapped in Swift from `WireCompat`
  (`TivanoCodePiModels`); `input` is `["text"]` or `["text","image"]`; `thinkingLevelMap` maps Pi levels
  (`off|minimal|low|medium|high|xhigh|max`) to the endpoint's effort strings, `null` hiding a level.
- **Wire** (`wire?`, applied by `src/wire.ts`): request adjustments Swift has already decided per model, so the runtime
  knows no vendors. `bearerOnly` drops the `x-api-key` Pi's Anthropic client adds beside Bearer auth;
  `stripMessageExtras` drops the beta header and thinking `display` field on Messages gateways; `thinkingBudgets`
  (per level) sets budget thinking to `min(budget, max_tokens - 1)` and drops it at `max_tokens <= 1024`;
  `reasoningOff` (`omit|none|nestedNone|disabled|adaptive|between_tools`) is what the `off` level sends;
  `parallelToolCalls: false` goes on requests with tools. Together with the compat flags (adaptive thinking for Claude
  4.7+ and 5.x, `max_completion_tokens` for o-series and GPT-5/6 ids, no `store` or prompt cache key, the effort for
  Z.ai and Moonshot) these reproduce the requests of the in-process agent before 3.5; `TivanoCodeWireMappingTests` (`tivano_logic_tests`)
  checks the Swift decisions and the `wire_*` runtime scenarios the requests.
- **Gate**: `{runtimeMode: "supervised"|"autoAcceptEdits"|"auto"|"fullAccess", interactionMode: "build"|"plan",
  finalReport: bool, systemPrompt: string}`.
- **McpTool**: `{name: "mcp__<server>__<tool>", description, inputSchema}` from `MCPHub.shared`.
- **HydraBudget**: `{maxTools, maxSeconds, wrapUpTools, wrapUpSeconds, pacingTools, finalNote, wrapUpNote, pacingNote,
  reportTrailer}` from `HydraBudget` (Hydra heads only).
- **State**: `{sessionId, sessionFile, model: {provider, id, contextWindow}, thinkingLevel, isStreaming, messageCount}`.
- **BranchMessage**: `{entryId, text}`.
- **TodoItem**: `{text, status: "pending"|"in_progress"|"done"}`.
- **AskUserQuestion**: `{id, header, prompt, choices: [{label, detail?}], allowsMultiple, allowsOther, isSecret}`.

## Tivano extension (inside the runtime)

- **Gate** (`tool_call`), the Pi provider's `tivano-gate` rules plus the project boundary below: read-only tools (`read`,
  `grep`, `find`, `ls`, `todo`, `ask_user`, `web_fetch`, `web_search`) pass; `finalReport` blocks every tool; plan mode blocks the rest; `fullAccess` passes; `autoAcceptEdits`
  and `auto` pass `edit`/`write`; `auto` passes read-only shell commands (same `isReadOnlyCommand` rules and
  rewrite); a `codemode` script passes (below); everything else, including MCP tools and unknown tools, asks through
  `ctx.ui.select("tivano-gate " + JSON.stringify({kind, toolName, toolCallId, parentToolCallId, input}),
  ["Allow", "Allow for session", "Deny"])`. A declined call is blocked with `"The user declined this …"`. Writes to
  `readOnlyFiles` are blocked outright, matched by real path (symlinks resolved through the longest existing ancestor,
  so a new file reached through a symlinked directory still matches). `deniesShell` removes `bash` from the tool set.
- **Project boundary** (`outsideAccess` in `gate.ts`): Pi's file tools reach any path, so in every mode but `fullAccess` a
  file tool whose real path lies outside `cwd` asks first, with its own kinds `outsideRead` and `outsideChange` and the
  real path in `outsidePath`. `auto` still reads anywhere, because it passes the same reads as shell commands.
  `additionalDirectories`, the thread's `readOnlyFiles`, and the files Pi writes for the model to read back
  (`$TMPDIR/pi-bash-*`, `pi-codemode-*`) are readable without asking, while writes or edits under `additionalDirectories`
  still require `outsideChange` approval. In Swift both kinds are `.permissions` requests with
  their own `grantScope`: accepting edits inside the project, or approving them for the session, never covers them, and
  unattended `agent run` sessions decline them. Commands are not bounded: approving one is approving what it does.
- **Hashline read & edit** (`src/hashline.ts`, `src/hashlineTools.ts`): replaces Pi's `read` and `edit` tools under
  the same names and schemas (plus `outputSchema`/`structuredContent` on `read` for `codemode`). Text reads prefix each
  1-indexed line with `LINE#HASH| ` (two-letter `xxHash32` tag over exact line content including indentation and
  whitespace, seeded with the line number when the line has no letter or digit) while preserving Pi's 2,000-line / 50 KB
  head truncation and delegating image files untouched to Pi's built-in `read`. `edit` accepts Hashline operations
  (`replace`, `insert_after`, `insert_before`, `delete`) anchored by `LINE#HASH` (`insert_after` / `insert_before`
  without `pos` append to EOF or prepend to BOF), validates all explicit anchors plus every interior line of multiline
  `replace`/`delete` ranges against the session's recorded 32-bit line hashes from `read`/`grep` atomically before
  mutating disk (returning `±2` live context lines marked with `>>> ` and fresh anchors on mismatch or unread interior
  lines), preserves UTF-8 BOM, per-line endings on untouched
  lines (using the dominant line ending for inserted lines), and trailing-newline semantics, defensively strips echoed
  `LINE#HASH| ` prefixes when absent from the original target slice, and
  returns `{diff, patch, firstChangedLine}` in `details` (`PiSession.editDiff` reads `details.patch` for Hashline
  edits). Both `gate.ts` and `read` resolve macOS screenshot filename fallbacks through the same `resolveReadPathSync`
  helper so symlinked fallback paths cannot bypass `outsideRead`. Legacy `{oldText, newText}` replacements (including top-level `{path, oldText, newText}` and stringified or
  single-object `edits` normalized via `prepareArguments`) remain supported by delegating to Pi's built-in `edit`;
  mixing Hashline and legacy entries in a single call is rejected.
- **Search** (`src/search.ts`): Pi leaves `grep`, `find`, and `ls` off and runs the first two on ripgrep and fd, which it
  downloads when they are missing. Here all three are on, so a supervised model searches without an approval per shell
  command and a session without a shell can search at all. `grep` and `find` are replaced under the same names and
  schemas: files come from `git ls-files` (or a walk outside Git), contents are searched by up to four `/usr/bin/grep`
  processes, symlinks are never followed out of a searched directory, and a search ends after 30 seconds. `grep` hashes
  each untruncated line before applying line-length truncation and formats matches as `file:line#HASH| text` and
  context lines as `file-line#HASH| text` so anchors pass directly into `edit`. About as fast as ripgrep on this
  repository (~0.1 s).
- **Web fetch & search** (`src/webSafety.ts`, `src/webTools.ts`): headless `web_fetch` and `web_search` tools (both
  read-only in the gate; mapped to `.web` in `PiSession.describeTool`). `web_fetch` fetches public `http:`/`https:` URLs
  through `safeFetch` and converts HTML to Markdown (`node-html-parser` stripping chrome elements + `node-html-markdown`),
  extracts page-delimited PDF text via `unpdf` (calling `definePDFJSModule(() => import("unpdf/pdfjs"))` lazily so Bun
  bundles the serverless PDF.js build into the single binary, bounded to 100 pages, 512 KB extracted text, and a 15 s
  timeout with abort checks and `loadingTask.destroy()` cleanup), passes through text/Markdown/JSON/XML (pretty-printing
  small valid JSON), and bounds output with optional `maxLength` and Pi's `truncateHead`. `safeFetch` enforces SSRF
  protections on every redirect hop: rejects non-`http:`/`https:` schemes, embedded credentials, local/internal hostnames
  (`localhost`, `*.localhost`, `*.local`, `*.internal`, `metadata.google.internal`), and private/reserved IPv4/IPv6 ranges
  (including IPv4-mapped IPv6); pins `node:http`/`node:https` socket `lookup` to the DNS-validated IP while preserving TLS
  SNI and `Host`; strips `Authorization`/`Cookie` across origins; and enforces upfront + streaming + decompressed byte
  limits (2 MB non-PDF, 10 MB PDF). For offline checks only, `TIVANO_WEB_ALLOW_LOOPBACK_PORT` permits exact `127.0.0.1`
  on that single port while keeping all other loopback/private/scheme blocks intact. `web_search` routes through a
  pluggable `WebSearchProvider` interface defaulting to zero-key DuckDuckGo HTML (`POST` via `safeFetch`, `TIVANO_WEB_SEARCH_URL`
  override for offline checks, Lite fallback when unset and primary is non-200/empty, explicit failure without bypass on
  HTTP 202/403/429 or bot/CAPTCHA pages).
- **Todo** (`src/todo.ts`): replaces the session's structured checklist (`{items: [{text, status}]}`), normalizes aliases
  (`active` → `in_progress`, `completed` → `done`), persists each update to the session file as a `tivano-todo` custom entry,
  and returns `{items}` in `details`. `TivanoCodeSession` hides `todo` tool rows and maps completed `details.items` to `.todos`.
- **Ask user** (`src/askUser.ts`): asks 1–4 structured questions via an `ask_user` `extension_ui_request` dialog and
  resolves with `answers` + `written` (falling back to legacy `value` on the first question if present). Turn abort
  throws an abort error; user dismissal or unattended cancellation returns a non-error note instructing the model not
  to take unconfirmed actions depending on the missing answer. Only registered when
  `hydra` is null (Hydra sub-agents never block on human questions); `TivanoCodeSession` hides `ask_user` tool rows.
- **System prompt** (`before_agent_start`): Pi's own, except that it names Tivano Code instead of Pi and leaves out the
  pointers to Pi's docs, which the app does not ship. Tivano appends the final-report instruction, plan-mode instruction, `gate.systemPrompt`, and
  a line listing `additionalDirectories`.
- **MCP**: each `McpTool` registers as a Pi tool whose `execute` emits `mcp_call` and awaits `mcp_result` (aborts on the
  tool's signal). Above 8 tools, only `mcp_search` (query → names, descriptions, schemas) and `mcp_call`
  (`{name, arguments}`) register, so a large hub does not fill the context. Pi's own MCP extension, which
  starts MCP server processes per session, is never loaded.
- **Coordinator mode** (`coordinator: true` on `open_session`): used for a workspace's main thread. Registers every
  provided workspace tool directly even when there are more than `MCP_DIRECT_LIMIT` (8), omits `codemode` and Pi's
  `ask_user`, and restricts built-in tools to a strict allow list (`read`, `grep`, `find`, `ls`, `web_fetch`,
  `web_search`, `todo`), excluding `bash`, `edit`, `write`, and any other mutating or execution tool. As a second fence,
  the gate blocks any tool call outside that allow list plus the session's workspace tools in every runtime mode
  (including `fullAccess`) without asking the user; workspace tools themselves pass the gate without prompting and route
  through `mcp_call` to `WorkspaceToolServer`. Sessions without `coordinator: true` behave unchanged.
- **Hydra budget** (when `hydra` is set), per prompt: steer `pacingNote` every `pacingTools` tools without a successful
  `edit`/`write`; steer `wrapUpNote + reportTrailer` once at `wrapUpTools` tools or `wrapUpSeconds`; at `maxTools` or
  `maxSeconds`, steer `finalNote + reportTrailer` and block every further tool. The tool count for the hard stop is
  taken as the gate admits each call, so one parallel batch cannot run past `maxTools`.
- **Usage**: the Swift session reports context usage once per assistant message (`message_end`), not on every
  `message_update`.
- **Errors**: Pi reports the provider's raw text (`429: {json}`, Responses' `<provider> API error (429): {json}`).
  `BYOKCatalog.friendlyError(endpoint:runtimeError:)` turns it into the message the thread shows; when that matches
  `UsageLimitSignal`, the session emits `.usageLimit` so the thread offers auto-continue.
- **Retries** (`src/retry.ts`): Pi retries a failed request 3 times. Billing and plan-limit failures
  (`insufficient_quota`, `credit_balance_exhausted`, `billing_not_configured`, Z.ai 1113, 1308-1311, 1316-1321) are
  never retried, and 529 or overloaded always is. It wraps Pi's internal `_isRetryableError`; if a Pi upgrade renames it,
  every session fails to open, so the runtime checks fail at once.
- **Images**: a model without vision gets none of the images, and its prompt names them instead; others get at most 8.
- **Videos**: Pi has no video content. Swift uploads the files to the Gemini Files API, switches the session to
  `google-generative-ai`, and sends `videos` with the prompt; the extension adds them as `fileData` parts to the turn's
  user message in every request of the turn (`before_provider_request`), never to the session file. The uploads are deleted
  when the turn ends, and the next turn without videos switches back.

## Codemode

Pi's `codemode` tool is on in every session (Pi itself ships it off): the model writes a JavaScript script that calls the
session's other tools, so it can batch calls and filter large output before any of it reaches the context. The other
tools stay available directly (`codemode.mode: "on"`).

- **Reach**: a script runs in QuickJS (WebAssembly) on its own worker, with no file system, network, process, or module
  access. It reaches the outside only through `tools.*`: the built-in tools and the session's MCP tools. Pi's `models.*`
  globals are left out (`models: false`) because they call providers directly, past the gate and the Hydra budget.
- **Gate**: every nested call passes `tool_call` with its own name, input, and `parentToolCallId`, so approvals, plan
  mode, `readOnlyFiles`, and `deniesShell` hold inside a script as outside. The script itself asks for nothing (only
  `finalReport` and a spent budget block it): asking would prompt twice, and "Allow for session" on it would grant every
  MCP tool.
- **Hydra budget**: nested calls count, the script around them does not.
- **Events**: nested calls emit their own `tool_execution_*` events with `parentToolCallId` (ids `<script id>/<n>`), so
  the timeline shows them as rows after the script's row ("Ran a script", which opens to the source and the output).
- **Cost**: ~0.7 MB of binary; nothing is loaded before the first script. ~35 ms per scripted turn against a local fake,
  ~6 MB per running script, no growth over 300 scripts (66-68 MB footprint). `PI_CODEMODE_MAX_WORKERS` is 32 because all
  threads share the pool and a script holds its worker while a nested call waits for approval; at Pi's default of 2, two
  waiting scripts block every other thread's scripts and fail them after 60 s. A script has no deadline unless it sets
  `timeout_ms`; stopping the turn ends even one that never yields.
- **Build**: `src/extensions/codemode/worker.ts` is a second entrypoint, built with `--root .` because Pi starts the
  worker by that exact relative path, and `src/codemode.ts` hands Pi the embedded `quickjs.wasm` through
  `setEmbeddedQuickJSWasmPath`, which Pi does not export. A Pi upgrade can move either; `codemode_nested_calls` fails then.

## Verification

- `scripts/tivano_code_runtime_checks.py` drives the compiled runtime against local fake providers (OpenAI Chat,
  Anthropic Messages): protocol, multiplexing, gate matrix and project boundary with side-effect markers, codemode, MCP round trip, resume, abort,
  key-never-on-disk, and isolation from `~/.pi/agent` and project `.pi/`.
- `scripts/tivano_code_session_checks.py` drives `TivanoCodeSession` against a fake runtime peer;
  `scripts/tivano_code_model_list_checks.py` covers model lists, Gemini uploads, and readable errors.
- `scripts/build_tivano_code_runtime.sh` builds `build.noindex/tivano-code-runtime/tivano-code-runtime` with Bun;
  `scripts/embed_tivano_code_runtime.sh` (Xcode build phase) copies and signs it into the app.
