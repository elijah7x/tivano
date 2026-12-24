# tivano-code-runtime

The engine of Tivano Code: one sidecar process that hosts every Tivano Code session of the app on
[Pi](https://github.com/earendil-works/pi)'s SDK (`@earendil-works/pi-coding-agent`, pinned to an exact version).
Tivano talks to it over JSONL on stdin/stdout.

The binding contract — wire protocol v1, types, isolation rules, and the Tivano extension's behavior — is
[`docs/architecture/tivano-code-runtime.md`](../../docs/architecture/tivano-code-runtime.md). Change the contract
first, then this runtime and its Swift client together.

## Build

```sh
scripts/build_tivano_code_runtime.sh            # -> build.noindex/tivano-code-runtime/tivano-code-runtime
scripts/build_tivano_code_runtime.sh --output DIR
```

The script needs [Bun](https://bun.sh) (`$BUN`, `bun` on `PATH`, `~/.bun/bin/bun`, or `/opt/homebrew/bin/bun`),
installs the locked dependencies with `bun install --frozen-lockfile` when `bun.lock` changed, compiles
`src/main.ts` with `bun build --compile --target=bun-darwin-arm64`, skips the build when the binary is newer than
the sources, and prints the binary path as its last line. It does not sign; the app build embeds and signs the
binary (`scripts/embed_tivano_code_runtime.sh`). Point `TIVANO_CODE_RUNTIME=/abs/path` at a binary to use it from a
dev build.

## Layout

| File | Role |
|---|---|
| `src/main.ts` | stdout guard (protocol lines only), console to stderr, JSONL reader, signals |
| `src/host.ts` | startup isolation, in-memory offline `ModelRuntime`, command dispatch |
| `src/session.ts` | one Pi `AgentSession` per Tivano session: resources, session file, extension UI, commands |
| `src/models.ts` | BYOK endpoint → Pi provider + model; API keys in memory only |
| `src/extension.ts` | the compiled-in Tivano extension (gate, prompt additions, MCP, Hydra budget) |
| `src/gate.ts`, `src/readOnlyCommands.ts` | approvals; ported from the Pi provider's `tivano-gate` (`PiCLI.swift`) |
| `src/mcp.ts` | MCP tools served by Tivano's MCP hub (`mcp_call` / `mcp_result`) |
| `src/hydra.ts` | Hydra head budget |
| `src/jsonEvent.ts` | Pi's RPC event serialization |
| `src/protocol.ts` | wire types |

## Bumping Pi

1. Read Pi's changelog between the pinned and the new version, especially the SDK (`createAgentSession`,
   `DefaultResourceLoader`, `SettingsManager`, `SessionManager`, `ModelRuntime`), RPC mode
   (`dist/modes/rpc/rpc-mode.js`, `dist/modes/json-event.js`), and extension event changes.
2. Edit the exact version of `@earendil-works/pi-coding-agent` in `package.json` (no ranges), and `PI_VERSION` in
   `src/protocol.ts`. Keep `@earendil-works/pi-codemode`, `quickjs-wasi`, and `typebox` on the exact versions Pi
   depends on.
3. Regenerate `bun.lock`: `cd runtime/tivano-code && bun install`.
4. Rebuild with `scripts/build_tivano_code_runtime.sh` and rerun `python3 scripts/tivano_code_runtime_checks.py`
   (then the rest of `python3 scripts/verify.py`).
5. Update the memory numbers in the contract if they moved, and `THIRD_PARTY_NOTICES.md` if Pi's dependency set did.

## Rules

- The runtime must never load user extensions: no `~/.pi/agent/extensions`, no project `.pi/extensions`, no packages,
  skills, prompt templates, or themes, and neither of Pi's built-in `tool_search` and MCP extensions. The only
  extensions are compiled in: Tivano's, and Pi's `codemode` without its `models` globals. Project context files (`AGENTS.md`, `CLAUDE.md`) load as Pi loads them.
- The project is never trusted: project `.pi/settings.json`, `.pi/SYSTEM.md`, and `.pi/APPEND_SYSTEM.md` are ignored.
- API keys never reach the environment, argv, or disk: they arrive in `open_session` / `set_model` and stay in memory.
  The `ModelRuntime` reads no `auth.json` or `models.json` and never refreshes catalogs over the network.
- stdout carries protocol lines only; everything else goes to stderr.
