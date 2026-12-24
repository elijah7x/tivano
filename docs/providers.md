# Providers

## Vocabulary

- Agent: the program that runs the tool loop, tools, approvals and session state—either a vendor CLI or **Tivano Code**, Tivano's own built-in BYOK engine (`TivanoCodeSession`) that talks directly to OpenAI Chat and Anthropic Messages endpoints.
- Account: what the user signs in with or pays for—a subscription, prepaid credits, or an API key.
- Model: what the account offers; many agents offer other vendors' models.

`ProviderKind` is still one fused (agent, account) pair. OpenCode is one provider on the `opencode` CLI. Pi, omp and OpenCode leave the account to the user's own setup.

## Groups

- **Agent CLIs**: the tool loop runs in a program the user installs, which Tivano starts and relays. This covers the vendors' own agents (Codex, Claude Code, Grok Build, Devin, Kimi Code, Antigravity, Copilot, Command Code), OpenCode and the community agents Pi and omp. OpenCode needs the `opencode` CLI: models are probed from `opencode acp`, sessions run through it, and sign-in is read from its credential list. Grok Build, Devin, Antigravity and Command Code are started as `grok agent stdio`, `devin acp`, `agy acp` (Antigravity requires `agy` 1.5.0+) and `cmd acp` (Command Code requires `cmd` 1.74.0+); Tivano advertises no file-system or terminal capability to them, so it executes none of their tools. Antigravity's model list, plan limits and one-shot reviews still use `agy models`, `agy -p /usage`/`/credits` and headless stream-json.
- **Tivano Code**: Tivano's unified built-in BYOK engine (`ProviderKind.tivanoCode`) for providers that need no external CLI and talk directly to OpenAI Chat or Anthropic Messages APIs with user-supplied keys. Ships with built-in presets for DeepSeek, Meta, and Z.ai, optional starter templates (Anthropic, OpenAI, OpenRouter, Gemini, Ollama), and custom endpoints.

The Settings provider list keeps the Agent CLIs A-Z by display name followed by Tivano Code; Choose providers renders the Agent CLIs in a 3-column grid with Tivano Code as a standalone row beneath. Every other list of providers is A-Z too. Model catalogue lists are A-Z by name (numbers in natural order) at display time; the stored catalogue keeps the provider's order because default and newest-model logic depends on it; the pinned model list keeps the user's own order.

An API-only route to a plan that today needs a CLI (OpenCode's Zen or Go) can be added as an endpoint inside Tivano Code rather than a separate provider.

## Where the UI shows it

The `agent · account` line appears in the settings provider header, the welcome checklist row and the model chip tooltip. The model picker is deliberately unchanged.

## Adding a provider

Add cases to `agentName`, `accountLabel` and `group`; all three are exhaustive switches, so the compiler enforces coverage. Add a zh-Hans entry per new account label to `Localizable.xcstrings`, and add a row to the table below.

## Providers

Verified against vendor documentation on 2026-10-16 (ZCode row: 2026-10-28).

| Provider | Agent | Account label | Credentials accepted and billing | Source |
| --- | --- | --- | --- | --- |
| Codex | Codex CLI | ChatGPT plan or API key | ChatGPT sign-in (plan allowances or credits) or an OpenAI API key (usage-based) | https://developers.openai.com/codex/auth/ |
| Claude Code | Claude Code CLI | Claude plan or API key | Claude Pro, Max, Team or Enterprise subscription, or a Console/API key; also Bedrock, Vertex, Foundry | https://code.claude.com/docs/en/authentication |
| OpenCode | OpenCode CLI | Set up in OpenCode | Whatever the user set up in the opencode CLI: OpenCode Zen (prepaid pay-as-you-go balance, models opencode/), OpenCode Go (flat monthly subscription with optional pay-as-you-go overage, models opencode-go/) or any other provider. The entry lists every model the CLI reports; signed in means the CLI holds any credential. Rows keep the CLI's names, so Zen and Go rows of one model stay distinguishable. | https://opencode.ai/docs/zen/ and https://opencode.ai/docs/go/ |
| Grok Build | Grok Build CLI | Grok, Cursor or X plan, or API key | Browser or device login (`grok login`), a Cursor account carried over from the Cursor CLI, enterprise OIDC, or `XAI_API_KEY`; subscription and xAI API billing are separate | https://docs.grok.com/build/whats-new |
| Tivano Code | Tivano Code | API keys | Built-in BYOK engine supporting OpenAI Chat and Anthropic Messages endpoints with Keychain keys, shell environment variables, or unauthenticated local servers (e.g. Ollama). Includes built-in presets for DeepSeek (prepaid credits), Meta Model API (pay-as-you-go), and Z.ai GLM Coding Plan (`/api/coding/paas/v4` by region, with plan windows and reset cards), starter templates (Anthropic, OpenAI, OpenRouter, Gemini, Ollama), and custom endpoints. Models use composite `<endpoint>/<model>` IDs. | https://api-docs.deepseek.com/quick_start/pricing, https://dev.meta.ai/docs/pricing-rate-limits, and https://docs.z.ai/devpack/tool/others |
| Devin | Devin CLI | Devin account | Devin account login or token; `WINDSURF_API_KEY` for ACP | https://docs.devin.ai/cli/reference/commands |
| Antigravity | Antigravity CLI | Google account or API key | Google account (Free, AI Pro, Ultra) or a Gemini API key with separate billing; chats run over `agy acp` (requires `agy` 1.5.0+), while model list, plan limits and one-shot reviews still use `agy models`, `agy -p /usage`/`/credits` and headless stream-json | https://antigravity.google/docs/install?tab=cli |
| Copilot | Copilot CLI | Copilot plan or API key | GitHub Copilot plan, or the user's own model-provider keys (BYOK) | https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli/authenticate-copilot-cli |
| Command Code | Command Code CLI | Subscription or credits | Browser login (`cmd login`) or a Studio API key (`COMMAND_CODE_API_KEY` or `~/.commandcode/auth.json`); subscription credits plus on-demand credits; chats and model discovery run over `cmd acp` (requires `cmd` 1.74.0+) | https://commandcode.ai/docs/resources/pricing-limits |
| Pi | Pi CLI | Set up in Pi | Configured inside Pi (OAuth logins, API keys, custom endpoints); models arrive as `provider/model` | https://pi.dev/docs/latest/providers |
| Kimi Code | Kimi Code CLI | Kimi membership or API key | Kimi Code OAuth membership, Console keys, or Platform pay-as-you-go keys | https://www.kimi.com/code/docs/en/kimi-code-cli/guides/getting-started.html |
| omp | omp CLI | Set up in omp | Configured inside omp (subscription logins, API keys, custom providers); models are `provider/model-id` | https://omp.sh/docs/providers |
| DeepSeek Harness | dsh CLI | API key | DeepSeek account or API key in external DSH home (`DSH_HOME`, otherwise `~/.dsh`, `records[deepseek-account-platform/default]`); default-home login opens the installed app and custom-home login uses a web-login process (no CLI login command), driven over ACP by `dsh` | https://www.deepseek.com/en/harness/, https://github.com/deepseek-ai/deepseek-harness, and npm `@deepseek-ai/dsh` |
| MiniMax Code | MiniMax Code CLI | Token Plan or API key | CLI-owned credentials via `mcode`: Token Plan login (`mcode login` / `mcode login --region global`) or BYOK/API key (`mcode provider set-minimax-key`, persisted in `config.yaml`); runs `@minimax-ai/code` over `mcode acp` | https://code.minimax.io/docs/cli/quick-start, https://code.minimax.io/docs/changelog.md, and npm `@minimax-ai/code` |
| ZCode | ZCode CLI | GLM Coding Plan | Uses the GLM Coding Plan key configured for the Z.ai preset inside Tivano Code (no separate `zcode login`); the CLI is bundled inside the ZCode desktop app (`ZCode.app/Contents/Resources/glm/zcode.cjs`) and models come from the Coding Plan endpoint by region | https://zcode.z.ai |

### Tivano Code (BYOK)

Tivano Code unifies Tivano's built-in direct-API agent under a single provider (`ProviderKind.tivanoCode`), replacing the separate DeepSeek, Meta, and Z.ai provider entries. Each configured endpoint carries its own base URL, wire protocol (`OpenAI Chat` or `Anthropic Messages`), authentication source (`Keychain`, shell `Environment variable`, or `None` for local servers such as Ollama), and model list. Models are addressed as `<endpoint>/<model>` and grouped by endpoint name across Settings, model pickers, and combos.

Existing DeepSeek, Meta, and Z.ai chats, pinned models, Keychain API keys, and region settings map directly onto the built-in `deepseek`, `meta`, and `zai` endpoints. DeepSeek prepaid credits and Z.ai GLM Coding Plan windows and banked resets remain available both inline inside their Settings › Provider management › Tivano Code drawers and in the chat usage popover when the active thread uses a model from those presets.

#### Engine

Tivano Code runs on Pi 1.10.0 (see [`docs/architecture/tivano-code-runtime.md`](architecture/tivano-code-runtime.md)): a bundled sidecar (`tivano-code-runtime`), one shared process per app instance. Pi runs the agent harness while Tivano keeps endpoints, Keychain API keys (passed to the sidecar in memory only—never in the environment, arguments, or on disk), approvals, plan mode, MCP servers through Tivano's shared MCP hub (`MCPHub.shared`), and Hydra head budgets. It never loads the user's own Pi extensions or project `.pi` files, and it is independent of the Pi CLI provider.

Except in Full access, a file tool that reaches outside the project folder asks first (Auto still reads anywhere). Chats from before 3.5 used an in-process agent; their next message starts a new session with their recent exchanges as context. Video attachments work with multimodal Gemini models on Google's own endpoint.

### Grok Build and the retired Cursor CLI

On 2026-11-30 the vendor merged xAI's Grok CLI and the Cursor CLI into Grok Build 2.x (`grok --version` starts with `2.`, e.g. `grok 2.0.6 (...) [unified]`; legacy Grok CLI users switch with `grok update --channel unified`, legacy Cursor CLI users with `cursor-agent update --channel grok`, and fresh installs use `curl -fsSL https://x.ai/cli/unified/install.sh | bash`). Tivano no longer has a separate Cursor provider; Grok Build is the single entry, and its Get/Install link opens https://docs.grok.com/build/whats-new. Data stored under the old Cursor provider—chats, pinned models, saved effort and Fast per pinned model, default provider, and Hydra and Chimera picks—reads back as Grok Build, with a model pinned under both shown once. If that data shows Cursor in use (default provider, a last-used model, or a pinned model) and Cursor was not turned off, Grok Build turned off in Settings › Provider management is turned back on once at upgrade; later changes to that switch stand. The external editor option named Cursor (`Cursor.app`), Cursor Origin Git hosting (`origin.cursor.com`), and Token Taken history rows labelled Cursor are unrelated and unchanged.

An old Cursor chat cannot resume its Cursor session. On its next message Tivano starts a new Grok Build session, gives it the earlier messages as context (the same handoff Tivano uses when switching providers mid-chat), resets the Cursor model choice to Grok Build's default model, and shows a notice that Cursor CLI is now part of Grok Build. A Grok Build chat whose saved session the CLI no longer stores (Grok Build 1.0.92 and 2.0.6 both answer `session/load` with `Path not found.` and the code `FS_NOT_FOUND`) also starts a new session with a notice instead of failing every send. If Grok Build is not installed, Settings › Provider management › Grok Build and the chat error explain that Cursor CLI is now part of Grok Build: run `cursor-agent update --channel grok` to switch, or install Grok Build and sign in with `grok login`. With a signed-out Grok CLI 1.x installed instead (1.x cannot use a Cursor account), Settings › Provider management › Grok Build shows “Not signed in” with the same `cursor-agent update --channel grok` hint.

Tivano finds `grok` at `~/.grok/bin/grok` or `~/.local/bin/grok` even when not on `PATH`, and keeps `grok agent stdio` as the ACP entry for both 1.x and 2.x (2.x has no `acp` subcommand). For 2.x (closed source; `github.com/xai-org/grok-build` holds 1.x only), Tivano detects and installs CLI updates from the unified channel across both layouts—`~/.grok/bin/grok` and `~/.grok/bin/agent` linked through `agent-host` to `~/.grok/downloads/agent-host-<version>-<platform>` with `channel = "unified"` under `[cli]` in `~/.grok/config.toml`, whether written with `[cli.channels.unified]` by the `curl` installer or without that table by `grok update --channel unified` (which also records `~/.grok/channel-switch.json` and `~/.grok/agent-host-version.json`)—using version feed `https://x.ai/cli/unified/latest` (GCS fallback `https://storage.googleapis.com/grok-build-public-artifacts/cli/unified/latest`), while 1.x keeps its stable channel. Grok Build 2.x does not reuse a Grok CLI 1.x sign-in (with a valid 1.x entry still in `~/.grok/auth.json`, `grok whoami --format json` reports `status: "unauthenticated"` / `isAuthenticated: false` and `grok models` prints `You are not authenticated.`, so upgraders must sign in again with `grok login`); Tivano reads 2.x sign-in only from `grok whoami --format json` and reads `~/.grok/auth.json` only for 1.x. When signed out on 2.x, ACP `initialize` advertises `authMethods` (`id: "grok.com"`, `name: "Cursor"`, “Sign in with Cursor”) and lists only `default` (“Auto”, `acceptsUnlistedModelIds: true`) in `_meta.modelState`, and `session/new` and `session/load` answer `-32000 "Authentication required"` (`data: "no auth method id provided"`); Tivano does not call `authenticate` for Grok Build and tells the user to sign in from Settings › Provider management. Signed in, 2.0.6's `grok whoami --format json` puts the account in `userInfo.email`, and `session/new` lists the full catalog in `models` (per-model `_meta.reasoningEfforts`) with `model`, `reasoning_effort` and `fast` config options. Image attachments are enabled for Grok Build and sent when the installed CLI advertises image support in ACP `initialize` (1.0.92 and 2.x do); for a build that does not, Tivano refuses the send with a message asking to update Grok Build CLI.

### Command Code (`cmd acp`)

Command Code chats, ephemeral helpers, and model/effort discovery run over `cmd acp` (`ACPSession`, requiring `cmd` 1.74.0 or later; builds below 1.74.0 or without the `acp` subcommand fail start with an update prompt, and stderr reasons such as a disabled `acp` mod are surfaced if `initialize` closes early). Tivano keeps the CLI executable lookup (`command-code`, `commandcode`, `cmd`), `COMMAND_CODE_API_KEY` environment injection ahead of `~/.commandcode/auth.json`, and Studio billing/plan-limit endpoints (`CommandCodeAPI`), while passing connected MCP servers over ACP `mcpServers` (stdio + HTTP).

Models and reasoning effort come from ACP session state (`models` plus `configOptions` `model` and `effort`, category `thought_level`, updated with string values via `session/set_config_option`). Existing conversations resume via `session/resume` when advertised (`session/load` fallback), falling back to a fresh session on generic lost-session errors. Per-turn token spend is read from the `session/prompt` result `usage` payload and plan-limit run errors (`data.kind == "usage_limit"` with `resetsAt`, shipped in `cmd` 1.93.6+) emit `.usageLimit(resetsAt:)` so AutoContinue can schedule resume; `-32000` `Not authenticated` maps to the `cmd login` / Studio API key sign-in error.

Because `cmd acp` persists `currentModeId` across CLI runs (potentially starting in `bypass`), Tivano always sets the target ACP session mode before the first prompt and whenever runtime or interaction mode changes, while catalog/effort probes (`applyingSelection == false`) never touch the persisted mode. If the required mode ID is not advertised in `availableModes`, Tivano fails before sending any prompt. Mode mapping:
- `plan` interaction mode → `plan`
- `supervised` → `default`
- `autoAcceptEdits` → `auto-accept` (`default` when `deniesShell` is set)
- `auto` → `auto-accept`, plus Tivano auto-answering `allow_once` on shell-command `session/request_permission` requests whose `command` passes `ShellReadOnlyApproval.allows`: a fail-closed allowlist of reading tools and reporting Git subcommands, with option checks (`git branch` only lists, no `--output`, no `sed` script beyond a line-range print, no paths or assignments in front of the tool, no redirection or substitution), judged on the words the shell passes after removing quotes and backslashes, so `find . '-delete'` asks like `find . -delete`; expansions, unquoted parentheses and, for tools checked by their options, unquoted globs or braces also ask. Anything else, including `git branch -D` and `git config`, still asks
- `fullAccess` → `bypass`

Hydra final-report turns are refused before any prompt (`rejectsFinalReport`, as for MiniMax Code): `cmd acp` offers no way to keep that turn tool-free.

## External CLI logins

Tivano follows the default logins for Codex and Claude Code, including changes made by external account switchers such as TURNA. When Tivano detects an account identity change, it refreshes plan limits and rebuilds affected sessions on the next send.

Claude usage checks read existing CLI credentials without modifying them or refreshing tokens. Claude Code handles token refresh during normal use.
