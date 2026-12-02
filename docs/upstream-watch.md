# 上游依赖巡检规范（upstream-watch）

Tivano 编排的外部 agent CLI 一旦重写或破坏性变更，会直接伤害 Tivano。本规范定义前瞻巡检的观察清单、渠道、判断口径与报告格式。巡检由 ZCode 定时 automation 执行（每 2 天 13:00，无人值守），跨机器职责：上游巡检在 owner host 跑，机器得开着。

## 任务约束

- 每轮先读本文件，再以本地 `main` 分支为代码基线（单一主线，`dev` 分支已退役）抽查 `Tivano/Services/Providers/ProviderRegistry.swift`、`Tivano/Core/Models/Provider.swift` 与 `docs/providers.md`——观察清单与代码有出入时以 `main` 代码为准，并在报告中注明漂移；新增 provider case 在当轮并入观察清单。若当前检出不在 `main` 或含未提交改动，一律经 `git grep <pattern> main` / `git show main:<path>` 读取 `main` 代码并在报告中注明。
- 时间窗 = 报告目录里文件名严格为 `YYYY-MM-DD.md` 的最新日期到今天（忽略 `*-audit.md`、`handoff-*.md` 等其他文件）；无匹配文件或目录为空则取最近 7 天。漏跑不丢覆盖，窗口自动顺延。
- 只读巡检：不修改任何仓库文件（含本规范，修订建议写入报告），不构建、不启动 app，不安装/升级/登录/登出任何 CLI 或改动其配置，绝不以 `-p` / prompt / `exec` 模式调用被巡检 CLI（不经其发起任何模型请求），不推送、不发消息，不创建或修改定时任务，仅写入报告目录下的当日报告文件。

## 观察清单

- **P0（每轮深查）**：Codex CLI、Claude Code、OpenCode、pi、omp、ACP 协议
- **P1（每轮快查 releases/changelog）**：Grok Build（2.x 统一 CLI，已合并原 Cursor CLI）、Kimi Code、Copilot CLI、Devin CLI、Antigravity CLI、Command Code、DeepSeek Harness（dsh）、MiniMax Code（mcode）、ZCode（zcode.cjs，随桌面 app 分发）
- **P2（低频扫公告）**：Z.ai Coding Plan 端点与限额、DeepSeek API 公告、Meta、models.dev

清单以 `Provider.swift` 的 `ProviderKind` 实测为准。

## 渠道

| 上游 | 渠道 |
| --- | --- |
| Codex CLI | github.com/openai/codex（releases、CHANGELOG、commits） |
| Claude Code | npm `anthropics/claude-code` + 官方 CHANGELOG（闭源，推断） |
| OpenCode | anomalyco/opencode（原 sst）；主线 V2 npm `@opencode/cli`，GitHub Releases 只挂 V1——以 npm + opencode.ai/changelog 为准 |
| pi | earendil-works/pi（原 badlogic/pi-mono）+ npm `@earendil-works/pi-coding-agent`（旧 `@mariozechner/pi` 停滞勿用） |
| omp | can1357/oh-my-pi（omp.sh）；不经 npm；跟踪 omp² 重写 |
| ACP | agentclientprotocol/agent-client-protocol（原 zed-industries）；v1 稳定 + v2 alpha 双线 |
| Grok Build | 2.x 闭源（合并原 Grok CLI 与 Cursor CLI）：公开仓库 github.com/xai-org/grok-build 仅停留在 1.x，`https://x.ai/changelog/build` 现 308 跳转至 `https://grok.com/product/build/changelog`（同样拦截自动抓取，返回 403）；巡检盯 `https://docs.grok.com/build/whats-new`、2.x 版本流 `https://x.ai/cli/unified/latest`（GCS 备选 `https://storage.googleapis.com/grok-build-public-artifacts/cli/unified/latest`）及旧 1.x 版本流 `https://storage.googleapis.com/grok-build-public-artifacts/cli/stable` |
| Copilot CLI | `https://github.com/github/copilot-cli/releases` |
| Devin CLI | `https://github.com/CognitionAI/devin-cli/releases` + `https://docs.devin.ai/cli/changelog/stable` |
| Antigravity CLI | `https://github.com/google-antigravity/antigravity-cli/releases` |
| DeepSeek Harness（dsh） | github.com/deepseek-ai/deepseek-harness + npm `@deepseek-ai/dsh` + deepseek.com/en/harness + api-docs.deepseek.com（news / updates）；npm `latest` 标 rc、GitHub releases 偶滞后于 npm `next` |
| MiniMax Code（mcode） | code.minimax.io/docs/changelog.md + npm `@minimax-ai/code`（安装脚本与 npm 双分发；`~/.minimax-code/bin`） |
| ZCode | zcode.z.ai 官网 + zcode.z.ai/cn/changelog（桌面 app 版本流，最新版面上可见）；CLI 无独立分发——是 app 内 `ZCode.app/Contents/Resources/glm/zcode.cjs`；npm `zcode` 为无关占位包，勿用 |
| 其余 | 各官方 changelog / releases，见 `docs/providers.md` 的 Source 列 |

渠道顺序：gh api（本机已登录）→ GitHub releases.atom / commits → npm registry JSON → 官方 docs changelog → WebSearch。某渠道失败换下一个并在报告中记录，不静默跳过。

## 集成面（判断口径）

巡检验证的是「变更是否落在 Tivano 的集成面上」，而非「有没有新版本」：

- `--version` 输出解析（正则 `数字.数字[.数字]`）。
- `ProviderRegistry.fallbackExecutables` 的 PATH / 常见安装位发现。
- `Provider.loginCommand` 与 auth/status 输出文本及格式。已知格式约定：Codex `login status` 的登录判定需兼容 0.164.0 起 API-key 路径的 `API key configured - {key}` 文案（旧为 `Logged in using an API key`）；OpenCode `auth list` 已表格化，Tivano 兼容 legacy `●` 行与 V2 三列表行，长期更稳做法是读 `~/.local/share/opencode/auth.json`。
- CLI 参数 / 子命令、ACP 会话与协议方法（Tivano 经 ACP 驱动 opencode、grok、devin、agy、kimi、dsh、mcode）。
- **ZCode（脆弱私有路径）**：可执行发现指向 app 内 `ZCode.app/Contents/Resources/glm/zcode.cjs`（/Applications 与 ~/Applications）——桌面 app 更新若重组 Resources 即断，版本流里盯这条；内置 CLI 0.18.x 已提供 `zcode login` / `logout`，但 Tivano 不调用它们，认证仍复用 `.zai` 的 GLM Coding Plan key（经 `app-server` 的 `interaction/requestProviderRuntimeHeaders` 注入，key 变更联动刷新 zcode 状态）；模型目录除按区域（z.ai / open.bigmodel.cn）走 Coding Plan 端点外，还依赖两处 `zcode-builtin.json`——bundle 内 `ZCode.app/Contents/Resources/config/provider/zcode-builtin.json` 与热更新运行时目录 `~/.zcode/v2/runtime/provider/<darwin-aarch64|darwin-x64>/<appVersion>/endpoint-*/zcode-builtin.json`（`<appVersion>` 取自 `ZCode.app/Contents/Info.plist` 的 `CFBundleShortVersionString`，择最高有效 `revision` 并经 `ZCODE_BUILTIN_PROVIDER_CONFIG_FILE` 传入）；subagent 展示依赖其输出结构（dev-2.1.18 起）。Z.ai 端点与限额面由 P2 覆盖。
- **Kimi Code（脆弱私有路径）**：活跃 Kimi Code ACP 会话额外 tail `<sessionDir>/agents/main/wire.jsonl`（`<sessionDir>` 自 `KIMI_CODE_HOME` 或 `~/.kimi-code` 下的 `sessions/<sessionID>`、`session_index.jsonl` 或 `sessions/<bucket>/<sessionID>` 解析），用于补收 Kimi 2.8.1 `acp-server` 在初始 `session/prompt` driver 结束后丢弃的后台任务状态与 `notify` 续轮输出；该文件的位置或格式一旦变更即破坏 Tivano。
- **Antigravity（已完成 `agy acp` 迁移，per-session MCP 观察项已关闭）**：对话已迁至 `agy acp`（需 `agy` 1.5.0+），Tivano 已连接的 MCP 服务器经 ACP `session/new` 传入（HTTP 经 `mcp-remote`），不再受限于全局 `~/.gemini/config/mcp_config.json`。模型列表、计划限额与一次性独立审查仍使用 `agy models`、`agy -p /usage` / `/credits` 与 headless stream-json，巡检需继续盯住这些子命令及 `agy acp` 协议变更。
- **ACP 权限模式映射基线**：Kimi（`ACPSession+Kimi.swift`，非 plan）`.supervised` / `.autoAcceptEdits` → `default`、`.auto` → `auto`、`.fullAccess` → `yolo`；Antigravity（`ACPSession+Antigravity.swift`，非 plan）`.supervised` → `default`、`.autoAcceptEdits` → `accept-edits`、`.auto` → `auto`、`.fullAccess` → `default`（`.fullAccess` 另在启动参数传 `--dangerously-skip-permissions`）；`ACPSession` 客户端在 `.autoAcceptEdits` 下对路径未越出允许目录（工作目录及附加目录）的 ACP `edit`、`read`、`search` 工具权限请求自动批准。
- **已决口径（2026-12-02 owner 决定接受现状）**：以下三条均保持现状、不改代码、不做实测回合：
  - (1) **Antigravity `auto` 工作区外写文件**：Tivano `.auto` 映射 `agy` `auto`；`agy` 1.5.16 起 `auto` 在目标文件位于 VCS 仓库（Git / Jujutsu / Mercurial）或变更仅新增内容时免询问创建/编辑工作区外文件，且 Tivano 无法拦截（`agy` 进程内直写——Tivano 声明 `fs.writeTextFile: false` 且 `agy` 1.5.21 无客户端 fs 写路径，`agy acp` 无 `--settings`，ACP `session/new` 与 config options 均无权限规则通道）。接受理由：Tivano 将 Auto 定义为 `"The provider's reviewer approves routine actions"`（`Tivano/Core/Models/Provider.swift` `RuntimeMode.summary`），与 Claude / Kimi / Grok 的 Auto 委托口径一致，仅 Codex 额外以 `workspace-write` 沙盒约束 Auto 写入范围。
  - (2) **Kimi `default` 静态只读 `Bash` 免审**：Tivano `.supervised` 与 `.autoAcceptEdits` 映射 ACP `default`，Kimi Code 2.8.1 打包 `dist/main.mjs`（`packages/acp-server/src/modes.ts`）的 `acpModeToToggles` 显式将其映射为内部最严非 plan 档 `permission: "manual"`（`"Always Ask"`，ACP 模式为 `default`、`plan`、`auto`、`yolo`），但 2.8.0 起通过静态只读检查（`tree-sitter-bash` AST 白名单，如 `ls`、`cat`、`rg`、`grep`、无 `-exec`/`-delete` 的 `find`、`git status`/`diff`/`log`/`show`，排除敏感文件与 `.git` 内部路径）的 `Bash` 命令直接执行、不发 `session/request_permission`。接受理由：与 Codex、Devin 在 Supervised 下对只读命令的处理相当。
  - (3) **Kimi `default` 在 Git 工作树内免审 `Write` / `Edit`**：Kimi Code 2.8.1 的 `git-cwd-write-approve` 策略（`packages/agent-core-v2/.../git-cwd-write-approve.ts`，自已安装包源码核实、未做实测回合）不检查权限模式——POSIX 主机上会话 `cwd` 位于 Git 工作树内时，路径留在工作区及附加目录内的 `Write` / `Edit` 即使在 `default` / Always Ask 下也免询问批准（敏感文件与 `.git` 控制路径因前置策略先运行仍会询问），使 Git 仓库内 Kimi Supervised 行为接近 Auto-accept edits。接受理由：按现状接受；Kimi 无按会话权限规则通道（无 CLI 参数、环境变量或 ACP 字段，重定向 `KIMI_CODE_HOME` 会割裂登录与会话，项目 `.kimi-code/local.toml` 写入仓库且仅对受信任工作区生效），需弹窗提示的用户可在 `~/.kimi-code/config.toml` 自行配置全局规则（副作用见 `docs/kimi-code.md`）。
  - 巡检不再将这三条列为待判定或行动项；上轮复核中标「已解决（接受现状）」；仅当上游再次改变相关行为（如 agy 新增 acp 会话级规则通道、Kimi 新增按会话规则或改变 git-cwd-write-approve 的模式判断）时作为新事实重新展开。
- config 路径（如 `~/.grok/auth.json`、`~/.commandcode/auth.json`、`~/.minimax/config.yaml`、`DSH_HOME`）。
- 模型 id 与目录规则：live 模型列表是唯一可信源；Command Code 等目录随官方 catalog 漂移，解析需容忍未知 id。
- 计划限额口径、运行时要求（Codex 含 app-server 会话、计划窗口与 banked resets）。

## 影响判定规则

1. **调用点举证**：凡评为高或中的条目，必须引用 Tivano `main` 的具体调用点（`file:line` 及所涉参数、子命令、协议方法或路径名）与触发条件，在 `main` 上用 `rg` / `git grep` 检索核实。若变更是对既有参数、子命令、路径、输出字段或协议方法的修改、改名或移除，而 `main` 未使用它们，判为「不影响 Tivano」并记录检索词——严禁仅凭「集成面」列表推断受影响。例外：上游新增必填参数、必须处理的协议方法或能力协商、必经的认证步骤，或改变 Tivano 在用路径的默认行为时，「未使用」恰是风险——须对照 Tivano 现有调用路径（启动参数、`initialize` / `session/*` 握手、事件处理）判断新契约是否兼容，无法确认时标「待查」。
2. **离线先证**：对本机已安装 CLI（从 `PATH` 及 `/opt/homebrew/bin`、`~/.bun/bin`、`~/.npm-global/bin`、`~/.volta/bin`、`~/.local/bin` 定位；遇坏包装脚本或悬空软链须记录并回退到真实二进制，如 `~/.local/share/claude/versions/<ver>`）跑 `--version` 记录与最新版的差距；凡涉及参数语法、子命令或输出格式的变更，在得出「未证实」结论前，须先只读采集本机已安装 CLI 证据（`--help`、子命令 `--help`、`--version`，或读取包内 `package.json` / `README` / 内置 schema），并记录命令与简短输出摘录。失败不阻塞巡检。
3. **分级与置信度**：高 = 已发布的上游版本在当前或下次常规升级时即破坏 Tivano 现有在用路径；中 = 对 Tivano 在用路径存在合理的破坏或行为变更可能，需验证或小幅适配；低 = 纯信息项，未触及 Tivano 路径。闭源上游按版本流 + changelog 推断并标注置信度；证据不足写「不确定 + 缺什么证据」；宁可标待查，不断言。
4. **行动建议**：每条高/中项（含「待查」）末尾须附「建议动作」：最小离线验证命令（若有）、一句话改法建议与涉及文件——仅作提案，巡检绝不实施。
5. **无影响说明**：判定不影响 Tivano 的上游变更，用一句话写明原因（Tivano 未走该路径，或已容忍的代码位置），避免后续轮次重复排查。
6. **挂起压缩**：连续 3 轮无上游新事实的遗留未关闭项，在复核表中压成单行：「挂起（第 N 轮，待 owner 决策｜待升级触发）」，不再展开重论；仅当出现新事实时重新展开。
7. **环境问题分离**：本机环境问题（悬空软链、坏 `PATH` 包装脚本、陈旧安装等）归入「环境与运维注记」，不评为上游影响。

## 报告格式

写入 artifact 根下 `private-artifacts/upstream/YYYY-MM-DD.md`（仓库根的上一级目录；仓库内 `reports/upstream` 是指向它的软链，不作为写入位置），目录不存在则创建，已存在则覆盖。最新报告日期决定下轮时间窗，勿只删最新一份。中文，结构：

1. 窗口区间 + 一句话结论。
2. 上轮未关闭行动项复核（表格：上轮项 / 状态 已解决·仍在·升级·挂起 / 本轮事实；无事写「上轮无未关闭项」）。
3. 需要关注（高/中/低；每条按「上游事实与原文摘录 → Tivano 调用点 → 判定与置信度 → 建议动作」组织，低优先级按规则简写；无事时明确写「本窗口没有需要关注的上游变更」）。
4. 行动清单（供 owner 派发：每行写清动作、涉及文件、触发条件或时机；无事写「无」）。
5. 逐上游一览（表格：上游 / 最新版本（日期）/ 窗口内变更 / 本机版本 / 来源；不影响 Tivano 的一句话说明可放此处）。
6. P2 低频。
7. 仓库漂移注记（规范或文档漂移，含非干净 `main` 检出时的回退读取说明；每处附行号与可直接粘贴的「原文 → 建议新文」）。
8. 环境与运维注记。
9. 未能检查项与原因。

写完即结束：不提问、不修改任何仓库文件（含本规范）、不构建或启动 app、不安装/升级/登录/登出任何 CLI 或改动其配置、不以 `-p` / prompt / `exec` 模式调用被巡检 CLI、不推送、不发消息、不创建或修改定时任务、不做任何后续动作。

## 沿革

- 2026-10-16 建立；原文件曾随 tivano.dev 工作区丢失（未跟踪文件），2026-10-23 自创建会话历史还原并入库，同时更新：OpenCode 单一 provider（Zen/Go 已合并）、报告改落 `private-artifacts/upstream/`、Grok Build 开源渠道、新增 dsh 与 MiniMax Code 观察项、报告增加「上轮未关闭行动项复核」一节。
- 2026-10-28 新增 ZCode 观察项（Tivano 新增 `.zcode` provider，agentCLI 组、共享 `.zai` key、无独立 CLI 分发）；同时补齐 dsh 与 MiniMax 的 npm/GitHub 渠道名（挂起两轮清账），Grok 渠道注记改为「镜像滞后以 x.ai changelog 为主」。
- 2026-11-23 Antigravity 对话迁至 `agy acp`（需 1.5.0+），将 `agy` 加入 ACP 驱动列表，关闭 `agy acp` 迁移机会项及 per-session MCP 观察项（MCP 已通过 ACP 传入）。
- 2026-12-01 Cursor CLI 并入 Grok Build 2.x，Tivano 移除独立 Cursor provider（存储值 `cursor` 现按 `grok` 读取），P1 观察项合并为单一 Grok Build 项，并纳入 2.x unified 渠道巡检（unified 安装脚本、`agent-host-*` 布局、`[cli.channels.unified]`、`cli/unified/latest`）。
- 2026-12-01 本机实测 Grok CLI 1.x → 2.x 切换与未登录握手：`1.0.92` 经 `grok update` 升至 `1.0.97`，再执行 `grok update --channel unified` 切至 `grok 2.0.6 (945b2101f8a1, public 1.0.97) [unified]`（`1.0.97` 的 `grok update --help` 未列出 `--channel` 但实际接受，且拒绝与 `--check` 同传）；该切换仅在 `~/.grok/config.toml` 的 `[cli]` 下写入 `channel = "unified"`（无安装脚本写的 `[cli.channels.unified]` 表），另记录 `~/.grok/channel-switch.json`（`{previous_target, binary: "agent-host", cause: "chosen", channel: "unified"}`）与 `~/.grok/agent-host-version.json`，并将 `~/.grok/bin/grok`、`~/.grok/bin/agent` 链向 `agent-host` -> `../downloads/agent-host-2.0.6-macos-aarch64`（Tivano 现同时识别该切换布局与安装脚本布局的更新）；2.x 不复用 1.x 登录态——切换后 `~/.grok/auth.json` 仍有有效 1.x 记录时，`grok whoami --format json` 报 `status: "unauthenticated"` / `isAuthenticated: false`、`grok models` 输出 `You are not authenticated.`，须重新 `grok login`，Tivano 现对 2.x 仅读 `grok whoami --format json`、`~/.grok/auth.json` 仅用于 1.x；`2.0.6` ACP `initialize` 返回 `promptCapabilities.image: true`、`loadSession: true`、`sessionCapabilities` `list`/`resume`/`close`、`authMethods` `[{id: "grok.com", name: "Cursor", description: "Sign in with Cursor"}]`，未登录时 `_meta.modelState` 仅列 `default`（名称 `"Auto"`，`acceptsUnlistedModelIds: true`），`session/new` 与 `session/load` 均答 `-32000 "Authentication required"`（`data: "no auth method id provided"`），Tivano 不对 Grok 调用 `authenticate`，改为提示在「设置 › 服务商配置」中登录；同日 `grok login` 后实测（2.x 登录写入 `~/.grok/auth.json` 的 `cursor::session` 条目）：`grok whoami --format json` 返回 `status: "authenticated"`、`isAuthenticated: true`，账号在 `userInfo.email`（另含 `userId`、`firstName`、`lastName`、`createdAt`），纯文本为 `✓ Logged in as <email>`，Tivano 从 `userInfo.email` 取账号名；`session/new` 返回 `models`（49 个，`currentModelId` `grok-4.7`，每个模型 `_meta.reasoningEfforts` 含 `value`/`default`，`_meta.modelOptions` 含 `fast` 布尔项）与 `configOptions`（`model`、`reasoning_effort`、`fast`），以及 `modes`（Agent / Plan / Ask），Tivano 现有解析均覆盖；2.x 对未知会话的 `session/load` 与 1.0.92 相同，答 `-32603 "Path not found."`、`data.code` `FS_NOT_FOUND`，会话丢失后自动重开同样适用；首个 `session/new` 会拉起 Grok 后台服务（stderr 提示 `still waiting for Grok's background service to start`）。
- 2026-12-02 按巡检漂移注记同步规范：定时时间更正为每 2 天 13:00，代码核对基线明确为本地单一主线 `main`（`dev` 已退役），渠道表补入 Copilot CLI、Devin CLI（含 CLI changelog）与 Antigravity CLI 官方 releases、更新 MiniMax changelog 域名为 `code.minimax.io` 并注记 Grok `x.ai/changelog/build` 308 跳至 `grok.com/product/build/changelog`（仍 403），集成面补齐 ZCode 两处 `zcode-builtin.json` 目录路径与 CLI 0.18.x `login`/`logout` 口径、Kimi `<sessionDir>/agents/main/wire.jsonl` 脆弱路径依赖，以及 Kimi / Antigravity 权限模式映射与 `.autoAcceptEdits` 自动批准 ACP 读写搜索请求的基线。
- 2026-12-02 ZCode 定时任务提示词收敛为指向本规范的薄入口，新增「影响判定规则」（调用点举证、离线先证、分级定义、建议动作、无影响说明、挂起压缩、环境问题分离），补齐时间窗仅计 `YYYY-MM-DD.md` 文件名与非干净 `main` 检出时经 `git grep` / `git show` 读取 `main` 基线的约束，并将报告格式对齐实际巡检结构（含新增「行动清单」）。
- 2026-12-02 记录 owner「接受现状」决定：对 Antigravity `auto` 工作区外 VCS/纯新增写文件（1.5.16+）、Kimi `default` 静态只读 `Bash` 自动执行（2.8.0+），以及源码核实发现的 Kimi 2.8.1 `git-cwd-write-approve` 不检查权限模式而在 Git 工作树内免审批准工作区及附加目录内 `Write` / `Edit` 三项均保持现状、不改代码，巡检不再将其列为待判定或行动项（仅当上游再次改变相关行为时重新展开）。
