# Changelog

All notable changes to Tivano are documented here, newest first. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions are the release tags without the `v`. The dated entries below are inherited from Droppy Code and kept as written.

`scripts/publish_release.sh` reads the section whose heading matches the version in `config/release.xcconfig` (for example `## [1.5.4] - 2026-09-17`) and publishes it as the GitHub release notes, which Settings › Version shows as its New / Bugs / Refinements cards (opening New features / Bug fixes / Refinements popovers). Work that has merged but not shipped sits under `## [Unreleased]`, which publishing skips; the next release renames that heading to its version and date. A `### Thanks` heading under a version names every outside contributor whose pull request shipped in it, in the form `- Name (@github-handle): what they did (#PR).`; `python3 scripts/release_credits.py` prints the block for the changes since the previous tag, and publishing stops until every contributor is named.

New entries use `### English` and `### 简体中文` sections, each with the existing third-level category headings: New features / Bug fixes / Refinements in English, 新功能 / 问题修复 / 优化改进 in Chinese. Settings › Version selects the app's active language; a missing Chinese section, or one containing only whitespace and category headings, falls back to English. A single shared `### Thanks` section follows both languages.

Release-note prose rules apply to every channel — Stable, Preview, Beta, and `## [Unreleased]` — using `## [3.0.0]` as the style benchmark: write 1–2 short, user-facing sentences per bullet leading with the subject or outcome, omit internal implementation details, CLI flags, version gates, and pixel measurements, group small fixes and tweaks, and write natural, idiomatic English and 简体中文 independently (see `docs/packaging.md` for the full rules).

## [Unreleased]

### English

### Bug fixes

- The usage panel no longer shows some context window percentages one point too low.
- The model button's icons should no longer slip out of line with its text when a sub-agent panel closes.

### Refinements

- Detailed sub-agent panels now open taller by default, so the opening brief stays clear of the top bar instead of scrolling behind it.

### 简体中文

### 问题修复

- 用量面板里的上下文占用百分比不再偶尔少显示 1%。
- 子代理面板收起时，模型按钮的图标不应再和文字错开。

### 优化改进

- 展开详情的子代理浮窗现在默认更高，开头的任务简报不会再被顶栏挡住，一眼就能和精简进度面板区分开。

## [4.0.0-beta.1] - 2026-12-24

### English

### New features

- Workspaces, only in the 4.0 beta. A workspace holds several projects and one conversation: say what you want, and the main thread splits it into tasks, hands them to other agents and tells you when it is done.
- The main thread never edits your code. Each task runs in its own copy of the project, and its work joins your branch only after its check has passed again in Tivano. Undo takes a task back out.
- You are asked only when a choice is yours. Questions show up in one place, and pushing or publishing always waits for your click, whatever you typed before.
- Sub-agent roles from Settings do the tasks, each on its own model. A role can have a backup model for when the first one is unavailable; without one, Tivano asks you instead of switching quietly.
- The main thread runs on Claude Code, Codex or Tivano Code. Change its model at any time and the workspace carries on, also after a restart.

### Refinements

- This beta has everything in 3.5.9. The stable version does not include workspaces.

### 简体中文

### 新功能

- 新增工作区，仅在 4.0 测试版提供。一个工作区可以放多个项目，只有一条对话：你说想要什么，主线程负责拆任务、派给其他智能体，做完再告诉你。
- 主线程不碰代码。每个任务都在独立的项目副本里进行，Tivano 重新跑一遍检查，通过后才合入你的分支；不想要了，点「撤销」就能退回。
- 只有真正该你决定的事才会问你，问题只出现在一个地方。推送和发布一定要你点按钮，打字说「好」不算批准。
- 任务由「设置」里的子代理角色来做，每个角色可以用不同的模型，还能设一个备用模型。没设备用时，模型不可用会先问你，不会悄悄换掉。
- 主线程可以用 Claude Code、Codex 或 Tivano Code。中途换模型、重启应用，工作区都能接着做。

### 优化改进

- 包含 3.5.9 的全部内容。正式版不包含工作区。

## [3.5.9] - 2026-12-24

### English

### Refinements

- The model picker is simpler: the lead and its sub-agents each have a card, and saved combos sit alongside, one click away. Change either side without disturbing the other, and save a mix you like as a combo.
- The model button in the composer shows the lead with a colored effort badge, then the model and effort your sub-agents really use in gray, so the two are hard to mix up.
- Same-model sub-agents now have their own reasoning effort in the model picker, replacing the switch in Settings. By default they still work at a lower effort than a hard-thinking lead.
- Screenshots that tools take along the way now fold with the turn's steps, so a finished chat shows the reply first. Pictures the agent generates or sends you stay in view.
- Sub-agents no longer stop to ask for a go-ahead when your chat has full access. What was approved is noted in the sub-agent's chat, and a real question can now be answered by clicking its notice.
- The installer window has a new look: a misty pine valley, with the wind carrying Tivano toward Applications.
- When a tool never finishes after an agent's reply, the notice now says so and suggests checking the reply, instead of looking like the whole turn failed.
- Smaller things: the button that opens a sub-agent's chat has a clearer icon, the @ button is properly round, and combos no longer ask what their sub-agents are good at.

### 简体中文

### 优化改进

- 模型选择面板更简单了：主代理和子代理各一张卡，保存过的搭配常驻左侧，点一下就换。只换其中一边不会影响另一边，换出满意的组合还能直接存为搭配。
- 输入框的模型按钮用彩色小徽标标出主模型的推理强度，后面用灰色写明子代理实际用的模型和强度，一眼就能分清主次。
- 同模型子代理的推理强度现在可以直接在模型面板里选，设置里原来的开关已移除；不选时仍默认用较低的强度。
- 工具执行过程中的截图现在会随步骤一起折叠，回合结束后直接看到回复；智能体生成或发给你的图片仍会直接显示。
- 对话开了完全访问后，子代理不会再停下来等你点同意，同意过什么会记在它的对话里；真有问题要问你时，点一下提示就能进去回答。
- 安装窗口换了新设计：薄雾中的松林山谷，一缕风将 Tivano 送往「应用程序」。
- 代理回复之后，如果有个工具一直没结束，提示会直接说明并提醒你核对回复，不再看起来像整轮都失败了。
- 一些小改动：进入子代理对话的按钮换了更显眼的图标，输入框的 @ 图标更圆更匀称，编辑搭配时也不用再填「子代理擅长什么」。

### Thanks

- No outside contributors.

## [3.5.1] - 2026-12-22

### English

### New features

- Tivano Code now runs on Pi, the open-source agent harness, built into the app. Your endpoints, approvals, plan mode and MCP servers work as before, and existing chats pick up from their recent messages.
- Tivano Code searches the web and reads public pages and PDFs on its own, with no extra key or browser. Addresses on your Mac or local network stay blocked.
- Tivano Code keeps a live checklist while it works, and can stop to ask you multiple-choice questions.
- Files outside the project folder are now within reach in Tivano Code. It asks before changing them unless you use Full access, and before reading them except in Auto and Full access.
- Several tool calls can run from one short script in Tivano Code, and each call still follows your approval settings.
- Pi chats show remaining plan limits and prepaid balances in the usage popover for supported providers, next to the chat's own tokens and cost.
- A Hushwood page at the bottom of the Settings sidebar introduces the studio, with contact details and links to its other apps.

### Bug fixes

- Messages sent while a Chinese or other input method is still composing no longer lose their last words.
- Words typed right after a web address and Chinese punctuation no longer vanish from your message (#74).
- Turning sub-agents off mid-chat no longer leaves a reply stuck on "Starting sub-agents". The model finishes the task itself.
- Chats you are no longer using give their memory back, instead of holding it until you quit.
- Provider fixes: Claude models work on OpenCode Go and OpenCode Zen endpoints, Claude Code stops asking for permission in Full access, and new Claude models appear soon after Claude Code updates.

### Refinements

- Your message appears the moment you send it, even while Tivano prepares a worktree or stops the previous reply.
- Everyday actions are much smoother in long chats: sending, switching and archiving chats, hiding the sidebar, and changing between light and dark.
- Reverting a turn in Tivano Code rewinds the same session, so earlier messages and tool results stay in context.
- File edits in Tivano Code land more reliably in long or repetitive files, and are refused if the file changed in the meantime.
- Codex and Claude Code follow the account you are signed in to on your Mac. Switch accounts elsewhere and Tivano picks it up on the next message.
- Sub-agents take less room: finished ones gather into one expandable pill, long titles stay on one line, and the sidebar lists them only when you click the triangle.
- Smaller things: Settings › About has a cleaner layout with release notes you can filter, file paths in replies become links only when the file exists, and Tivano Code also follows AGENTS.md or CLAUDE.md in folders above the project.
- Retired: in-app account lists and automatic account switching for Codex and Claude Code, and the experimental decision model's role in trimming long Tivano Code chats.

### 简体中文

### 新功能

- Tivano Code 改用开源智能体框架 Pi，已内置在应用里。端点、审批、计划模式和 MCP 服务器照常使用，已有对话会接着最近的消息继续。
- Tivano Code 可以自己搜索网页，也能读取公开网页和 PDF，无需另配密钥或打开浏览器。本机和内网地址始终会被拦截。
- Tivano Code 工作时会列出实时清单，需要你拿主意时会停下来，给出选项让你选。
- Tivano Code 可以读写项目文件夹之外的文件。除「完全访问」外，修改前都会先问你；读取前也会问，「自动」和「完全访问」除外。
- Tivano Code 可以用一小段脚本连续完成多步工具调用，每一步仍遵循你的审批设置。
- Pi 对话的用量浮层会显示受支持服务商的套餐余量和预付余额，以及当前对话的 Token 与费用。
- 设置侧栏底部新增 Hushwood 页面，可以了解工作室、找到联系方式和其他应用。

### 问题修复

- 输入法还没上屏就点发送，末尾的文字不会再丢。
- 网址后面紧跟中文标点时，后半句不会再从消息里消失（#74）。
- 对话中途关闭子代理后，回复不会再卡在「正在派出子代理」，模型会自己把任务做完。
- 不再使用的对话会释放内存，不会一直占到退出应用。
- 服务商修复：OpenCode Go 与 OpenCode Zen 端点可以正常使用 Claude 模型；Claude Code 在「完全访问」下不再弹出权限确认；Claude Code 更新后，新模型很快就会出现在列表里。

### 优化改进

- 点击发送后，消息立刻显示，准备工作树或停止上一条回复时也不用等。
- 长对话里的日常操作流畅了许多，包括发送消息、切换和归档对话、收起侧栏，以及切换深浅色。
- 在 Tivano Code 中回退某一轮时，会直接在原会话里退回，之前的消息和工具结果都还在上下文中。
- Tivano Code 在长文件或重复内容较多的文件里改得更准，文件中途有变动时会拒绝过时的修改。
- Codex 和 Claude Code 直接使用你在 Mac 上登录的账号。在别处切换账号后，下一条消息就会跟上。
- 子代理更省地方：先完成的合并成一个可展开的胶囊，长标题只占一行，侧栏里点击三角才会列出。
- 一些小改动：「设置 › 关于」版式更清爽，更新说明可以筛选；回复中的文件路径只在文件存在时才显示为链接；Tivano Code 也会遵循项目上层文件夹里的 AGENTS.md 或 CLAUDE.md。
- 移除：Codex 与 Claude Code 的应用内账号列表和自动切号，以及实验性决策模型对 Tivano Code 长对话的精简。

### Thanks

- No outside contributors.

## [3.4.2] - 2026-12-18

### English

### Bug fixes

- Long chats no longer lose replies or append them onto earlier turns when an agent restarts its session and reuses a previous message or tool ID. Recycled tool calls also clear prior tool metadata so approvals never inherit an earlier read-only step.

### Refinements

- The floating sub-agent panel header now groups the team count and menu arrow inside a soft trailing pill, keeping the count visually distinct from the active model's name.

### 简体中文

### 问题修复

- 长对话中智能体切换或重启会话并复用早先的消息或工具编号时，本轮回复与工具记录不再消失或误拼到历史轮次末尾。复用的工具调用也会同步清空旧缓存，避免审批沿用前一次只读步骤的属性。

### 优化改进

- 子代理悬浮面板顶栏将团队数量与下拉箭头收进右侧柔雾微签，不再与当前模型名连成一体引起误读。

### Thanks

- No outside contributors.

## [3.4.1] - 2026-12-17

### English

### Bug fixes

- Claude Code sub-agents thinking silently past 10 minutes now keep running while the model is still reasoning—up to 30 minutes without edits or tool calls—instead of being stopped as stalled. Stopped or failed sub-agents no longer show a misleading "Report format not followed." warning.
- Compact replies keeps the right state when resuming Tivano Code chats or reverting earlier turns. Dispatched sub-agent cards stay visible outside collapsed steps, and duplicate or malformed dispatch blocks no longer leave raw JSON in the reply.
- Mouse wheel and trackpad scrolling in the floating chat orb window now work reliably over assistant and streaming replies, instead of passing scroll events through the glass background to windows behind it.
- Tivano Code reasoning models on DeepSeek and third-party gateways now use their full output limits instead of cutting off long edits mid-tool-call. When a tool call is still truncated, Tivano Code automatically retries with smaller steps.

### Refinements

- Compact replies now asks lead models to synthesize sub-agent results directly instead of listing every sub-agent one by one, and to finish local checks before summarizing.
- Default step folding now keeps substantial summaries before tool calls visible when a turn ends with only a brief status note, while still tucking routine progress updates into steps.
- Floating sub-agent panels now combine the count, active sub-agent, and model name into a single header pill that stays within the top bar, so long names or narrow panels never crowd out the pop-out and close buttons. The sub-agent list also adds a direct button to open any sub-agent's chat.

### 简体中文

### 问题修复

- Claude Code 子代理静默思考超过 10 分钟时，只要模型仍在推理就不会被误判为卡住而中止，连续无文件修改或工具调用最多持续 30 分钟。已停止或失败的子代理也不再误报「报告未遵循规定格式」警告。
- 「极简回复」在恢复 Tivano Code 对话或还原早先轮次后仍保持准确状态。已派出的子代理卡片会显示在折叠步骤之外，重复或格式有误的派发块也不再在回复中残留原始 JSON。
- 悬浮对话球展开窗现可在助手回复与流式消息区域正常使用鼠标滚轮与触控板上下滚动，不再穿透玻璃背景落到后方窗口。
- DeepSeek 与第三方网关上的 Tivano Code 推理模型现使用完整输出上限，较长编辑不再在工具调用中途被截断。若工具调用仍被截断，Tivano Code 会自动以更小步骤重试。

### 优化改进

- 「极简回复」现会让主模型直接汇总子代理结果，不再逐条复述每个子代理，并在完成本地检查后再给出结论。
- 当一轮回复仅以简短状态收尾时，工具调用前的主要总结会直接保留在正文中，常规过程说明则继续默认收进当轮步骤。
- 子代理悬浮面板顶栏现将数量、当前子代理与模型名合为单个胶囊，名称较长或面板收窄时也不会超出栏外或挤占弹出与关闭按钮。子代理列表还新增按钮，可直接打开任意子代理的对话。

### Thanks

- No outside contributors.

## [3.4.0] - 2026-12-16

### English

### New features

- Tivano Code groups endpoint presets under Model providers and Third-party & plans, with region switchers where supported. New presets cover xAI (Grok), Moonshot (Kimi), Kimi Code, MiniMax, Qwen, Qwen Coding Plan, Z.ai API, OpenCode Go / Plus, OpenCode Zen, Command Code GOAT, and Ollama Cloud / Pro.
- Floating chat orb in Settings › Conversation waits above other apps in the background, showing live progress, replies, and approvals. Click it for a theme-matched chat window that follows your active chat, with header buttons to switch chats or open Tivano.
- New thread defaults in Settings › Conversation and Quick chat can now turn on Adaptive sub-agents directly, paired with either Last selection or a fixed lead model.
- Disable sleep on lid close in Settings › Conversation lets MacBooks finish tasks with the lid shut and screen off, even unplugged, after administrator approval. A red dot stays on Settings and Conversation until normal sleep is restored.
- Companion macOS apps can now send images and videos to supported models in background agent runs. They can also attach videos alongside images and text in chat drafts for you to review first.
- Compact replies in Settings › Conversation asks models across providers for short, direct answers without filler, repeated summaries, or unsolicited code dumps. Changes take effect on your next message without resetting existing chats.
- An opt-in Experimental page in Settings › Extensions connects your own decision model from Google AI Studio, OpenRouter, TypeSafe (Jev), OpenAI, or a custom endpoint. It quietly keeps key context in long Tivano Code chats, focuses large sub-agent reviews, and checks interface screenshots.

### Bug fixes

- Models on OpenRouter, third-party gateway presets, and custom Tivano Code endpoints now unlock all supported reasoning levels—including Off, Extra High, and Max—instead of staying locked or capped at High.
- New threads set to Last selection now carry over Adaptive sub-agents from the active chat and across relaunches, instead of resetting to same-model sub-agents.
- Adaptive sub-agent dispatches now appear as compact cards while streaming and stay out of copied replies, matching other sub-agent modes instead of showing dispatch text inline.
- Tivano Code requests to OpenCode Go, OpenRouter, Z.ai GLM-5.3/5.4, and newer Claude, GPT-5/GPT-6, and Gemini 3/4 models no longer fail over session, thinking, or output-limit mismatches.

### Refinements

- Floating sub-agent panels now stack in one right-hand column, starting with a single panel and popping out more as vertical space allows. Card headers no longer clip the close button, and running lists show each sub-agent's model instead of "working".
- Plan limits in the usage popover, Settings › Provider management, and multi-account summaries now show remaining quota with full-to-empty bars and low-quota warnings. Untouched windows read Idle, and non-percentage AI credits appear as plain balance rows.
- Progress updates before tool calls now fold into each turn's steps by default, keeping the final reply in focus with the full steps one click away.
- Model menus in Settings and sub-agent pickers now group Tivano Code models by endpoint and show clean model names without long endpoint prefixes.
- Background tasks run through Codex, Claude Code, and Pi—including titles, suggestions, thread cues, commit messages, and reviews—now record local token usage for companion usage trackers without saving prompts or replies.
- The routing table in Settings › Sub-agent Modes now highlights only the hovered dot instead of the whole column. Inactive Other models slots stay blank until hovered while keeping saved picks a click away.
- Smaller things: Settings › Extensions rows keep only their toggle switches without extra Open buttons, Settings › Version drops the duplicate channel comparison footnote below the version card, and Settings › Sub-agent Modes removes the retired floating-panel layout switch.

### 简体中文

### 新功能

- Tivano Code 添加端点菜单现按「大模型原厂」与「第三方与套餐」分组，支持多区域一键切区，并内置 xAI（Grok）、Moonshot（Kimi）、Kimi Code、MiniMax、通义千问及 Coding Plan、Z.ai API、OpenCode Go / Plus、OpenCode Zen、Command Code GOAT 与 Ollama Cloud / Pro 预设。
- 「设置 › 对话」的「悬浮对话球」可在后台悬浮于其他应用上方，实时显示进度、新回复与待审批。轻点即可展开贴合主题的对话窗，默认跟随当前对话，顶栏可切换对话或打开主窗口。
- 「设置 › 对话」的「新对话默认配置」与「快速对话」现支持直接开启自适应子代理，可搭配「上一次选择」或指定主模型。
- MacBook 可在「设置 › 对话」中经管理员授权临时关闭合盖休眠，不插电合盖也能自动熄屏并跑完任务。开启期间，设置按钮与「对话」页会持续亮红点提醒恢复。
- 本机配套应用在后台运行智能体时可向支持的模型传入图片与视频，也可将视频连同图文一并加入对话草稿供你检查后发送。
- 「设置 › 对话」的「极简回复」开关可让各服务商模型直给简短结论，省去寒暄、重复总结与多余代码。切换后从下一条消息起生效，不重置现有对话。
- 「设置 › 延展」中的「实验性功能」页（默认关闭）支持配置 Google AI Studio、OpenRouter、TypeSafe (Jev)、OpenAI 或自定义决策模型。启用后可在 Tivano Code 长对话保留关键上下文、聚焦大型子代理审查并核查界面截图。

### 问题修复

- OpenRouter、第三方网关预设与自定义 Tivano Code 端点下的模型现已完整开放所支持的推理强度档位（含关闭、超高与最高），不再被锁死或限制在「高」。
- 新对话默认设为「上一次选择」时，会沿用当前对话的自适应子代理并在重开应用后保持，不再退回同模型子代理。
- 自适应子代理在流式输出时与其他子代理模式一样直接显示为紧凑派发卡片，复制回复时也会自动略过，不再在正文中露出派发指令。
- Tivano Code 调用 OpenCode Go、OpenRouter、Z.ai GLM-5.3/5.4 及新版 Claude、GPT-5/GPT-6、Gemini 3/4 模型时，不再因会话标识、思考配置或输出上限不匹配而被拒绝请求。

### 优化改进

- 子代理悬浮面板现固定在对话右侧单列排布，默认展示单个面板，并可按纵向空间弹出更多。卡片不再裁切关闭按钮，运行列表改为直接显示模型名而非重复「工作中」。
- 用量弹窗、「设置 › 服务商配置」与多账号摘要现统一显示剩余额度，配以满格递减进度条与低额预警色。未开始周期标为「空闲」，非百分比 AI 额度则以余额行直接展示。
- 工具调用前的过程说明现默认收进当轮步骤中，让最终回复清晰醒目，点开步骤即可查看完整过程。
- 设置与子代理选择器中的 Tivano Code 模型菜单现按端点分组，按钮与列表直接显示完整模型名，不再因拼接端点名而截断。
- 通过 Codex、Claude Code 与 Pi 运行的标题、输入建议、会话脉络、提交信息及审查任务，现会在本地记录 token 用量供配套工具统计，不保存提示词与回复。
- 「设置 › 子代理模式」路由表悬停时仅点亮当前圆点而非整列。未启用的「其他模型」槽位平时留白、悬停显形，点击即可恢复已存的自选模型。
- 一些小改动：「设置 › 延展」各行仅保留开关并去掉相邻的「打开」按钮，「设置 › 版本」移除卡片下方重复的通道对比说明，「设置 › 子代理模式」移除原有的悬浮面板排布选项。

### Thanks

- No outside contributors.

## [3.3.1-beta.6] - 2026-12-16

### English

### New features

- Settings › Extensions adds an optional Experimental page (off by default) for connecting a decision model from Google AI Studio, OpenRouter, TypeSafe (Jev), OpenAI, or a custom endpoint. Once enabled, it quietly keeps relevant context in long Tivano Code sessions, highlights high-risk changes in large sub-agent reviews, and checks interface screenshots for visual defects.

### Bug fixes

- Tivano Code endpoints now unlock full reasoning effort tiers—including off, extra-high, and max where supported—across gateway models and server-advertised reasoning capabilities, instead of stopping at high.
- Tivano Code requests now work reliably with OpenCode Go, newer Claude, GPT-5/GPT-6, Gemini 3/4, OpenRouter, and Z.ai GLM-5.3/5.4 models, fixing rejected sessions, stale upgraded presets, and complex tool schemas.

### Refinements

- Model pickers in Settings and sub-agent selectors now group Tivano Code models under endpoint headings with clean titles, instead of repeating long endpoint names on every row.
- Settings › Version removes the duplicate channel comparison note below the version card, leaving each channel's summary right beneath the picker.

### 简体中文

### 新功能

- 「设置 › 延展」新增默认关闭的「实验性功能」入口，可接入 Google AI Studio、OpenRouter、TypeSafe (Jev)、OpenAI 或自定义决策模型。开启后，会在长对话中协助保留关键上下文、在大规模子代理审查中突出高风险改动，并对界面截图做轻量视觉核查。

### 问题修复

- Tivano Code 各端点现已完整解锁受支持模型的全套推理强度档位（含关闭、超高与最高），并支持读取服务端声明的推理能力，不再停在「高」。
- Tivano Code 现可稳定对接 OpenCode Go 及新版 Claude、GPT-5/GPT-6、Gemini 3/4、OpenRouter 与 Z.ai GLM-5.3/5.4 模型，修复会话标识缺失、旧预设未迁移及工具参数结构不兼容导致的请求被拒。

### 优化改进

- 设置页与子代理选择器中的 Tivano Code 模型菜单现按端点分组展示并直接显示干净的模型名，不再每行重复拼接冗长的端点前缀。
- 「设置 › 版本」移除了版本卡片下方重复的更新通道对比说明，只保留选择器下方对应通道的简介。

### Thanks

- No outside contributors.

## [3.3.1-beta.5] - 2026-12-16

### English

### New features

- Tivano Code organizes endpoint presets into Model providers and Third-party & plans—adding xAI (Grok), Moonshot (Kimi), Kimi Code, MiniMax, Qwen, Qwen Coding Plan, Z.ai API, OpenCode Go / Plus, OpenCode Zen, Command Code GOAT, and Ollama Cloud / Pro—with region switchers for multi-region providers.
- Settings › Conversation upgrades Compact replies (off by default) to ask models across providers for short, direct answers without filler, repeated summaries, or unsolicited code dumps. Switching it takes effect on your next message without resetting existing chats.

### Bug fixes

- Models added through OpenCode Go, OpenCode Zen, Command Code GOAT, OpenRouter, Ollama Cloud, and custom Tivano Code endpoints now unlock adjustable reasoning effort instead of staying locked to the default level.

### Refinements

- Progress updates written before tool calls now fold automatically into each turn's steps by default, keeping the final answer in view while leaving the full trace one click away.
- Floating sub-agent panels now stack in a single right-hand column, starting with one panel and letting you pop out more as vertical room allows. Each card moves its status and timer below the activity counts so the close button never clips, the running sub-agents list shows each model beside its name, and the Settings › Sub-agent Modes layout toggle is retired.
- The floating chat window now matches the main window's elevated message box card for clearer separation and uses distinct list and open-window icons in its header.
- Hovering a slot in the Settings › Sub-agent Modes routing table now lights up only that dot instead of the entire column.

### 简体中文

### 新功能

- Tivano Code 添加端点菜单现分为「大模型原厂」与「第三方与套餐」，内置 xAI（Grok）、Moonshot（Kimi）、Kimi Code、MiniMax、通义千问及 Coding Plan、Z.ai 按量接口、OpenCode Go / Plus、OpenCode Zen、Command Code GOAT 与 Ollama Cloud / Pro，并为多区域服务商提供一键切区。
- 「设置 › 对话」中的「极简回复」（默认关闭）现升级为真正的极简回答模式，会在各服务商对话中要求模型先给结论、少废话，省略寒暄、重复总结与未要求的大段代码；切换后从下一条消息起立即生效，不重置现有对话。

### 问题修复

- 通过 OpenCode Go、OpenCode Zen、Command Code GOAT、OpenRouter、Ollama Cloud 及自定义 Tivano Code 端点接入的推理模型现可正常调节推理强度，不再固定锁在「默认推理强度」。

### 优化改进

- 工具调用前的过程旁白现默认自动收进每轮的步骤折叠区，正文只保留最终答复，点开步骤仍可查看完整过程。
- 子代理悬浮面板改为右侧单列排布：默认显示单个面板，点击弹出箭头可按纵向空间继续弹出更多面板并在排不下时自动置灰，并移除「设置 › 子代理模式」里的排布开关。卡片状态与计时移至统计下方避免关闭按钮被裁切，运行中子代理列表改为在名称旁直接显示模型名。
- 悬浮对话窗底部输入框卡片现与主窗口保持一致的悬浮分离质感，顶栏「切换对话」与「在 Tivano 中打开」改为更清晰区分的列表与窗口图标。
- 「设置 › 子代理模式」路由表悬停时现只点亮当前光标所在的圆点，不再整列高亮分散注意力。

### Thanks

- No outside contributors.

## [3.3.1-beta.4] - 2026-12-16

### English

### Bug fixes

- Adaptive sub-agent dispatches now appear as the compact dispatch card while streaming and stay out of copied replies, matching same-model and combo sub-agents instead of showing raw JSON. Code examples inside replies stay untouched.

### Refinements

- The floating chat orb now uses a clear single-rim crystal glass shell with a luminous porcelain core and swirling mist layers, eliminating the double-ring bezel, plastic sheen, and dark outer shadow halo while keeping low background overhead.
- The floating chat window now matches your active theme, wallpaper, and transparency setting, simplifies its header by removing the New chat and Pin buttons, follows the main window's active conversation without discarding unsent drafts, and lets you switch across all eligible chats in a scrollable list.
- Settings › Extensions rows now show only the toggle switch without a neighboring Open button, avoiding confusion next to the switch.

### 简体中文

### 问题修复

- 自适应子代理在流式派发时现已与其他子代理模式一样显示为紧凑派发卡片，复制回复时也会自动略过，不再在正文中露出原始派发内容，正文里的代码示例不受影响。

### 优化改进

- 悬浮对话球升级为通透单边水晶壁搭配凝脂白瓷光核与流动丝雾，消除双层外圈、塑料反光与外圈暗影环，同时保持极低后台开销。
- 悬浮对话窗现与当前主题材质、壁纸及透明度设置保持一致；顶栏去掉新建对话与钉住按钮更简洁，默认跟随主窗口当前对话且不丢失未发送草稿，并支持在可滚动列表中切换全部可用对话。
- 「设置 › 延展」各行现仅保留右侧开关，移除紧邻开关的「打开」按钮，避免与开关状态产生误解。
<<<<<<< HEAD

### Thanks

- No outside contributors.

## [3.3.1-beta.3] - 2026-12-15

### English

### Bug fixes

- Messages near the top of the floating chat pod stay crisp and legible below the header, instead of fading out behind a tall white veil.
- Unsent drafts typed in the main window for the floating orb's active chat are still rescued if that chat is deleted while the pod is closed.

### Refinements

- The floating chat orb now keeps its clear-sky blue depth, highlights, and layered reflections over both dark and light wallpapers instead of turning flat gray.
- The orb stays completely still at rest and pauses motion when the pod is open or under Low Power Mode and thermal throttling, while working and approval animations run smoothly with minimal background overhead.

### 简体中文

### 问题修复

- 悬浮对话窗顶部紧邻标题栏的正文现保持清晰可读，不再被过高的白色羽化遮挡。
- 收起悬浮对话窗后，若在主窗口为同一对话输入草稿并删除该对话，未发送的草稿仍会被保留救援。

### 优化改进

- 悬浮对话球重塑了晴空蓝釉的通透层次、高光与折射反光，在深浅壁纸上都能保持饱满立体感，不再发灰发平。
- 悬浮对话球在空闲与未读态保持完全静止，展开对话窗、开启低电量模式或机身偏热时自动暂停动效，运行中与待审批动效顺滑且显著降低常驻后台开销。

### Thanks

- No outside contributors.

## [3.3.1-beta.2] - 2026-12-15

### English

### New features

- Settings › Conversation offers an optional Floating chat orb above Quick chat that stays quietly above other apps in the background, reflects live progress, replies, and approvals, and opens a compact companion window.
- Settings › Conversation adds an optional Compact replies toggle that folds mid-turn progress updates into the turn's steps, keeping only the final answer in view while leaving the full trace one click away.
- Companion macOS apps can send images and videos to supported models in background agent runs, and add videos alongside images and text to a chat draft before you send.

### Refinements

- Inactive Other models slots in Settings › Sub-agent Modes stay blank until hovered, keeping your saved custom picks ready to restore with a click.
- One-shot helper runs through Codex, Claude Code, and pi record aggregate token counts locally so companion usage trackers can include them without storing prompts or replies.

### 简体中文

### 新功能

- 「设置 › 对话」在快速对话上方新增可选的「悬浮对话球」：Tivano 在后台时自动轻贴在其他应用上方，实时反映运行、新回复与待审批状态，轻点即可打开轻量伴随对话窗。
- 「设置 › 对话」新增可选的「极简回复」开关，将工具调用前的过程旁白收进回合步骤折叠区，正文只保留最终答复，展开步骤随时可查看完整过程。
- 本机配套应用在后台运行智能体时现可直接向支持的模型传入图片和视频，也支持把视频连同图片、文字一并加入草稿供你检查后发送。

### 优化改进

- 「设置 › 子代理模式」路由表右侧未启用的「其他模型」槽位默认留白、悬停显形，此前选过的自选模型仍会保留，点击圆点即可恢复。
- 通过 Codex、Claude Code 和 pi 执行的一次性辅助调用现会在本机记录聚合 token 用量，方便配套用量工具纳入统计，且不保存任何提示词或回复内容。

### Thanks

- No outside contributors.

## [3.3.1-beta.1] - 2026-12-14

### English

### New features

- Settings › Conversation lets you turn on Adaptive sub-agents from the New thread defaults card, paired with Last selection or a fixed lead model. Quick chat supports the same toggle.
- Settings › Conversation on MacBooks lets you temporarily disable lid-close sleep with administrator approval so tasks finish while closed, even on battery, with the screen off. A red dot on Settings and Conversation stays visible until sleep is restored.

### Bug fixes

- New threads set to Last selection now carry over Adaptive sub-agents from the active chat and across relaunches, instead of resetting to same-model sub-agents.

### 简体中文

### 新功能

- 「设置 › 对话」的新对话默认配置卡片支持直接开启自适应子代理，可搭配「上一次选择」或固定主模型。「快速对话」的模型选择器也同步支持。
- MacBook 可在「设置 › 对话」中经管理员授权临时关闭合盖休眠，不插电也能合盖跑完任务，并在合盖时自动熄屏。开启期间，设置按钮与「对话」标签会亮红点提醒及时恢复。

### 问题修复

- 新对话默认配置选为「上一次选择」时，现在会沿用当前对话的自适应子代理模式，重开应用后也能保持，不再退回同模型子代理。

### Thanks

- No outside contributors.
=======
- 「设置 › 版本」移除了版本卡片下方与选项重复的更新通道对比说明，只保留选择器下方对应通道的简介。
- 「设置 › 子代理模式」路由表悬停时现仅点亮当前光标所在圆点（不再整列高亮），右侧未启用的「其他模型」槽位默认留白、悬停显形，此前选过的自选模型仍会保留，点击圆点即可恢复。
- 通过 Codex、Claude Code 和 pi 执行的一次性辅助调用（如生成标题、续写建议、线程提示、提交说明和评审）现会在本机记录仅含聚合数字的 token 用量，方便配套用量工具纳入统计，且不保存任何提示词或回复内容。
- 设置与子代理选择器中的 Tivano Code 模型下拉菜单现按端点分组标题展示，按钮与列表行直接显示完整模型名，不再每行拼接过长端点名导致模型名被截断。
- 工具调用前的过程旁白现默认自动收进每轮的步骤折叠区，正文只保留最终答复，点开步骤即可查看完整过程。
>>>>>>> main

## [3.3.0] - 2026-12-14

### English

### New features

- Settings › Extensions, above Version, lets you turn on optional pages such as Connections and Token usage. They start off in new setups and stay on if you already used them.
- Codex voice styles in Settings › Conversation now sync with your ChatGPT account, and a Play sample button lets you hear each voice before a call.

### Bug fixes

- Disabled adaptive roles stay out of the role list and can no longer be invoked, continued, or launched from the queue, even when turned off mid-conversation or referenced from earlier turns.
- Creating a custom role in Settings › Sub-agent Modes opens a popover right at the button, instead of quietly adding blank roles at the bottom of the page.
- Chats with tables or an open sub-agent panel stay inside the chat area as the sidebar toggles or the window resizes, instead of sliding under the sidebar or pushing buttons out of place.
- Sidebar hover magnification and drag-to-reorder keep working on every row after scrolling or dragging, instead of stopping on rows that scrolled out of view and back.
- The pointer reliably returns to an arrow after scrolling over replies, leaving a message box or the Settings drawer, or switching views, instead of staying stuck as a text cursor.

### Refinements

- Switching chats, scrolling a sidebar full of sub-agents, typing in a new chat, and opening Settings stay responsive with large sub-agent teams. Chats you return to no longer rebuild from scratch, and the keyboard goes straight to their message box.
- Large sub-agent teams now start as memory allows, putting the chat in view first and launching independent agents in parallel. The panel and timeline show what is waiting and why, and finished sub-agents free their memory promptly.
- Sub-agent reports now have their own database, keeping saves fast across thousands of runs. If it can't be opened at launch, your chats still open and Tivano explains how to restore the reports.
- Settings › Sub-agent Modes, formerly Sub-agents & Combos, compares the three modes side by side and routes adaptive roles through a compact table. You now pick a mode per chat in the model picker instead of flipping global switches.
- Sub-agent concurrency comes in three tiers—Conservative, Relaxed, and Unlimited—with the lead model choosing the exact count. Working-directory options now explain when an isolated copy beats a shared folder.
- Sub-agent report and brief popovers show each sub-agent's provider icon and model, with its status and duration under the task title.
- Settings pages have larger section headings and more breathing room. Conversation and Provider management are simpler, installed CLIs are checked for updates automatically, and finished Codex sub-agent sessions are archived.
- Settings › Connections shows the full connected-servers note, folds Tivano CLI and Tivano MCP into collapsible cards, and drops the GitHub avatar.
- The Quick chat shortcut now lives in Settings › Conversation, above Realtime voice.
- Retired: the separate Shortcuts page and app-level chat, window, and jump-to-chat shortcuts (message box keys still work), plus automatic commit, push, and pull-request merging when sub-agents finish.

### 简体中文

### 新功能

- 新增「设置 › 延展」，可按需开启「连接」「词元用量」等可选页面，侧栏更清爽；新安装默认关闭，此前用过的会自动保持开启。
- 「设置 › 对话」中的 Codex 语音风格现与 ChatGPT 账号同步，新增「试听」按钮，通话前就能先听听各个音色。

### 问题修复

- 已停用的自适应角色不再出现在角色列表中，也不会再被调起、续跑或从队列启动，即使是对话中途关闭或沿用早先轮次的引用。
- 在「设置 › 子代理模式」新建自定义角色时，会直接在按钮旁弹出创建浮层，不再在页面底部悄悄追加空白角色。
- 带表格或子代理面板的对话在收展侧栏、缩放窗口时始终留在对话区内，不再钻到侧栏下方或把按钮挤出原位。
- 侧栏上下滚动或拖拽排序后，每一行的悬停放大与拖拽排序都能持续生效，不再在滚出又滚回的行上失灵。
- 在回复上滚动、移出输入框或设置抽屉、切换界面后，鼠标指针都会恢复为箭头，不再卡成文本光标。

### 优化改进

- 大批子代理运行时，切换对话、滚动侧栏、在新对话里打字和打开设置都更跟手；切回的对话不再整段重建，键盘焦点也直接落到输入框。
- 大批子代理会按可用内存陆续启动，优先当前对话，互不依赖的任务并行拉起；面板与时间线实时显示排队情况和原因，结束的子代理也会及时释放内存。
- 子代理报告改存独立数据库，上千次运行后保存依旧轻快；若启动时打不开，对话照常可用，并会提示如何恢复报告。
- 「设置 › 子代理模式」（原「子代理与组合」）新增三种模式的并排对比和紧凑的自适应角色路由表；模式改在每个对话的模型选择器中直接选用，不再依赖全局开关。
- 并发子代理改为「保守」「宽松」「不限」三档，具体数量由主模型决定；工作目录选项也说明了何时该用独立副本、何时共用文件夹。
- 子代理报告与简报气泡会显示服务商图标和模型名，完成状态与耗时移到任务标题下方。
- 设置页标题更大、分区更疏朗；「对话」与「服务商配置」更精简，会自动检查已安装 CLI 的更新，并自动归档已完成的 Codex 子代理会话。
- 「设置 › 连接」完整显示已连接服务器的说明，Tivano CLI 与 Tivano MCP 收进可折叠卡片，并去掉了 GitHub 头像。
- 「快速对话」快捷键设置移至「设置 › 对话」的「实时语音」上方。
- 移除：独立的「快捷键」页及对话、窗口、数字跳转快捷键（输入框内置按键不变），以及子代理完成后的自动提交、推送与合并。

### Thanks

- No outside contributors.

## [3.2.3-beta.4] - 2026-12-14

### English

### New features

- Settings › Extensions (above Version) turns Connections and Token usage into optional pages so the sidebar stays clean. Both start off on new setups and stay on automatically if you already used them.

### Bug fixes

- Disabled adaptive sub-agent roles stay out of the available list and can no longer be invoked, continued, or launched from the queue, even when turned off mid-conversation or referenced from earlier turns.
- Sidebar hover magnification and drag-to-reorder stay responsive on every project folder and conversation row after scrolling or dragging, instead of stopping on rows that left and re-entered view.

### Refinements

- Sub-agent report and brief popovers now show each sub-agent's provider icon and model name beside its name, with status and duration tucked neatly below the task title.
- Settings › Sub-agent Modes (formerly Lead Model & Sub-agents) folds Follow the lead into the Other models column with a Clear slot option, unifies the active slot highlight across columns, and uses consistent model colors across the three-mode comparison card.
- Settings › Connections shows the full connected-servers note without truncation, folds Tivano CLI and Tivano MCP into collapsible cards, and removes the signed-in GitHub avatar.
- Quick chat global shortcut settings now live in Settings › Conversation directly above Realtime voice, while the standalone Shortcuts page and app-level chat, window, and jump-to-chat shortcuts are retired (built-in composer keys remain).

### 简体中文

### 新功能

- 「设置 › 延展」（位于「版本」上方）将「连接」与「词元用量」设为按需开启的可选页面，让侧栏保持清爽。新安装默认关闭，已有用户若此前用过任一项会自动保持开启。

### 问题修复

- 自适应模式下，已停用的子代理角色不再出现在可用列表中，也无法被继续调起、续派或从队列中启动，即使是在对话中途关闭开关或沿用历史引用也不会触发。
- 侧边栏上下滚动或拖拽排序后，所有项目文件夹和对话行的悬停放大与拖拽排序都能持续生效，不再对滚出又滚回视野的行失效。

### 优化改进

- 子代理完成报告与简报气泡现会在名称旁展示对应的服务商图标与模型名，并将完成状态与耗时收拢到任务标题下方。
- 「设置 › 子代理模式」（原「主模型和子代理」）将「跟随主模型」并入「其他模型」列并支持一键清除自定义槽位，统一四列选中高亮，并让三模式对比卡片里的模型配色保持一致。
- 「设置 › 连接」现完整显示已连接服务器的说明而不再截断，将 Tivano CLI 与 Tivano MCP 收拢为可折叠卡片，并移除了 GitHub 登录后的头像。
- 「快速对话」全局快捷键设置移至「设置 › 对话」中「实时语音」上方，同时移除了独立的「快捷键」页面以及对话、窗口和数字跳转快捷键（保留输入框内置按键）。

### Thanks

- No outside contributors.

## [3.2.3-beta.3] - 2026-12-13

### English

### Bug fixes

- Conversations with tables or an open sub-agent panel stay within the detail area when toggling the sidebar or resizing the window, instead of overflowing under the sidebar, clipping the top-right controls, or shifting the collapsed sidebar toggle over the window buttons.

### Refinements

- Large sub-agent teams across multiple chats now pace starts automatically by available memory—prioritizing the active chat and noting queued tasks in the timeline—while starting independent agent CLIs and isolated worktrees in parallel.
- Finished sub-agents release their memory promptly, and sidebar status animations pause automatically while hidden or covered.
- Sub-agent reports now live in a dedicated database alongside your chat library, keeping routine saves fast even across thousands of runs. If that database is unavailable at launch, chats still open with every report reference intact and clear recovery guidance.

### 简体中文

### 问题修复

- 带有表格或子代理悬浮面板的对话在收展侧栏、缩放窗口或切换回来后都会稳定收敛在详情区内，不再向左穿入侧栏、将右上角按钮挤出窗口，或把收起后的侧栏按钮推到窗口红绿灯上。

### 优化改进

- 在多个对话中同时运行大批量子代理时，Tivano 会根据可用内存自动调度并发容量，优先放行当前查看的对话并在时间线提示排队状态，同时并行启动独立 CLI 与工作副本。
- 已结束的子代理会及时释放内存，侧栏被收起或遮盖时状态动画也会自动暂停。
- 子代理报告现已独立存放在旁路数据库中，即便累计上千次子代理运行，日常保存依然轻快；若启动时未能读取该数据库，对话仍会照常打开并保留全部报告引用与恢复提示。

### Thanks

- No outside contributors.

## [3.2.3-beta.2] - 2026-12-13

### English

### New features

- Codex voice styles in Settings › Chat sync with your signed-in ChatGPT account and add a Play sample button so you can preview voices before starting a call.
- Settings › Lead Model & Sub-agents adds an expandable visual guide comparing Same model, Model combos, and Adaptive roles across concrete model setups and trade-offs.

### Bug fixes

- Creating a custom role in Settings › Lead Model & Sub-agents now opens a popover right at the button and scrolls the new role into view, instead of silently adding a blank card offscreen.
- Conversations with an open sub-agent panel or a narrower window wrap cleanly inside the detail area after switching back from another chat or Settings, instead of clipping under the sidebar.
- The pointer returns to the arrow reliably after scrolling over replies, leaving a composer or collapsed Settings drawer, or switching views, instead of getting stuck as an I-beam.

### Refinements

- Adaptive roles now use a compact 3+1 routing table—three configurable common model slots plus a remembered per-role custom model—with disabled roles preserved in the role library for one-click restoration.
- Model combos place Suggested combos and Add combo together in the section header with streamlined guidance, while Settings › Lead Model & Sub-agents removes redundant global enable switches so modes are picked directly per chat.
- Concurrent sub-agents use three lead-guided tiers—Conservative (1–4), Relaxed (4–8), and Unlimited—working-directory descriptions clarify isolated copies versus shared folders, and completed Codex sub-agent sessions archive automatically.
- Settings pages use clearer section headings and wider spacing, while Chat and Provider cards keep the card working indicator and check installed CLIs for updates automatically.
- Retired: automatic commit, push, and pull-request merging when sub-agents finish, leaving commits and merges under the lead model's and your control.

### 简体中文

### 新功能

- 「设置 › 对话」中的 Codex 语音风格现已与已登录的 ChatGPT 账号同步，并新增「试听」按钮，发起语音通话前即可试听各音色。
- 「设置 › 主模型和子代理」页顶新增可按需展开的三模式对比卡片，结合具体模型示意与四维权衡直观呈现「同模型」「模型搭配」与「自适应角色」的差异。

### 问题修复

- 在「设置 › 主模型和子代理」中新建自定义角色时，现会直接在按钮旁弹出创建浮窗并在创建后自动滚动定位，不再在页面底部视野外静默追加空白角色。
- 从其他对话或设置页切回带有子代理悬浮面板的对话、或在后台窄化窗口后，对话内容与顶栏都会在详情区内正常排版，不再向左穿入侧栏被裁切。
- 在回复正文上滚动、移出输入框或收起的设置抽屉、以及切换界面后，鼠标指针都能稳定恢复为箭头，不再残留为文本竖杠光标。

### 优化改进

- 自适应角色重排为简洁的 3+1 路由台：3 个可自由选配的常用模型槽位搭配每角色独立记忆的自选模型，一键即可在常用与自选之间来回切换，停用角色保留在角色库中随时恢复。
- 模型搭配将「推荐模型搭配」与「+ 添加模型搭配」并排收拢至标题行并精简了说明文案；同时移除易生歧义的全局开关，统一在每个对话的模型选择器中按需选用子代理模式。
- 并发子代理改为「保守（1–4）」「宽松（4–8）」「不限」三档由主模型自主决定数量，工作目录补充了独立副本与共用的适用场景说明，已完成的 Codex 子代理会话现默认自动归档。
- 设置页放大了板块标题字号并拉宽模块间距，对话与服务商配置也精简了冗余开关，默认采用卡片式工作状态栏并自动检查已安装 CLI 更新。
- 移除：子代理完成后的自动提交、推送与合并功能，代码提交与合并交由主模型与你自主决定。

### Thanks

- No outside contributors.

## [3.2.2] - 2026-12-07

### English

### Refinements

- Current focus replaces Today's focus in the sidebar, showing threads active in the last 24 hours—along with any that are still running or waiting for your reply—so late-night work stays in view past midnight.
- Tables in replies now balance column widths by content density, align cells to the top of each row, and hug compact tables cleanly instead of stretching them out. Inline line breaks and escaped pipes inside cells also render accurately.

### 简体中文

### 优化改进

- 侧栏的「今日聚焦」改为「当前聚焦」，按过去 24 小时滚动显示活跃对话，并保留仍在运行或等待回复的任务，跨过零点后手头的工作也不会突然消失。
- 回复中的表格现在会根据内容密度分配列宽，单元格统一顶部对齐，小表格紧贴内容呈现而不再被强行拉宽；单元格内的换行与转义竖线也能正确显示。

### Thanks

- No outside contributors.

## [3.2.1] - 2026-12-06

### English

### Bug fixes

- Tivano's default app icon is now the blue Liquid Glass icon across the Dock, Finder, notifications, and updates, so launching or updating no longer briefly flashes the older green icon.
- Deleting text across a line wrap in the composer or Quick Chat no longer makes the input box, banners, and conversation bounce or flash a scrollbar.
- Provider sign-in status and install guidance now match across Settings, the welcome screen, usage popovers, and the model picker. Signed-out providers no longer look ready, DeepSeek Harness shows Sign in, ZCode opens Tivano Code, and missing-CLI notices include install links.
- Multiple-choice questions from Antigravity and other agents now show their actual prompts and option labels instead of bare numbers, and fold free-form Other answers onto the same question page.
- ZCode and DeepSeek Harness keep using your Z.ai and DeepSeek keys even when those endpoints are off in Tivano Code, and their plan limits, resets, balance, and sign-in hints follow Settings › Provider management.
- Sub-agents no longer receive overlapping files—such as a folder and a file inside it, differing letter cases, or a file another sub-agent is still editing—including when continuing a stopped one. Full and subfolder paths now target the right files.
- Sub-agent jobs stay open while background commands run—even if you close a sub-agent's panel—and carry forward when a command wakes the chat. Never-ending commands hold a job for at most 30 minutes before wrapping up and listing what is still running.
- Dispatched sub-agents are no longer lost on overlapping messages or quick stop-and-resends, and auto-continued chats pass sub-agents your original request. Stopping, reverting, or canceling an early message wraps up the job cleanly without duplicate, post-revert, or quit-time reviews.
- Chats with unreadable older history leave those files untouched while opening newer messages, ask before archiving, and resume saving once readable or moved aside without repeating warnings. Deleting them moves files to Unreadable, and @-mentions keep readable messages.
- Archive thread… scrolls the chat into view and asks on its row whenever the sidebar or Shelved projects lists it, archives directly otherwise, and no longer deletes a new chat while its first message is still preparing a workspace.
- Remote MCP servers reconnect automatically after a session ends, signing out stays signed out across concurrent token refreshes, and quitting Tivano stops leftover local MCP processes. Checking models, sign-in status, and plan limits no longer starts connected MCP servers.
- Agents flooding output stop with an error instead of growing memory, pre-error output appears before the error, and nothing appears after stopping. Background commands cut short when a session stops or exits mid-turn are reported as failed and named in the error and sub-agent report.
- Command Code's Auto mode now asks before commands that could change Git branches, settings, or files—including quoted or escaped flags—instead of running them as read-only.
- Provider fixes: Grok Build's Fast toggle, Command Code's shared billing refresh, Adaptive sub-agent role proposals with retired provider names, Pi and omp non-text MCP results, GitHub Copilot timeout cleanup, stepped Kimi Code log catch-up, and extra code blocks after a sub-agent request.
- Smaller fixes: Preview and Beta updates stay off the Stable mirror, MCP configs follow proxy port changes, Tivano Code's Settings card aligns with other providers, Windows (CRLF) diffs and @ filenames with quotes or backslashes display cleanly, /tmp and /var projects handle created and deleted files, and duplicate project IDs no longer crash search.

### Refinements

- Command Code chats stay on one running session instead of restarting per message, so replies start sooner, approvals appear right away, and models and reasoning levels come straight from your account. Timed-out Command Code sub-agents now end with a clear notice.
- Tivano Code now supports OpenAI Responses endpoints, and the built-in Meta preset uses it so Muse models keep their reasoning across tool calls. You can also add custom OpenAI Responses endpoints.
- MiniMax Code adds image attachments, per-turn token counts, faster model discovery, and safer session permissions, with a cleaner Settings card showing your signed-in region and live update checks.
- Signing in or updating a provider in Terminal now refreshes its status and model list automatically when finished, even if you close Settings first.
- Typing stays smooth in long messages, including ones with many @ mentions and attachments.
- Smaller things: Changes · Git in the toolbox uses your theme's diff colors, archiving slides threads out with standard capsule buttons, the composer `@` button scales with interface text size, prompt popovers follow the theme, Skip on agent questions is now Don't Answer, Adaptive sub-agent leads use a compact reminder, and background merge checks skip unchanged chats.
- Retired: the Merge action on pull and merge request links (and its helper chat) and the hidden Labs settings page.

### 简体中文

### 问题修复

- Tivano 的默认应用图标已统一为蓝色液态玻璃版本，启动、更新或在访达和通知中显示时，不再先闪现旧版绿色图标。
- 在主输入框或快速对话中退格删字跨行缩回时，输入框、横幅与对话内容不再上下跳动或闪出滚动条。
- 设置、欢迎页、用量弹窗与模型选择器的登录状态保持一致：未登录服务商不再显示就绪，DeepSeek Harness 显示登录按钮，ZCode 直达 Tivano Code，缺 CLI 时附带安装链接。
- Antigravity 等智能体发来的选择题现在显示真实的题目与选项文字，不再只显示数字编号，补充填写的自定义回答也合并在同一页内。
- 在 Tivano Code 中关闭 Z.ai 或 DeepSeek 端点后，ZCode 与 DeepSeek Harness 仍可使用对应密钥；额度、重置、余额与登录提示统一指向「设置 › 服务商配置」。
- 多个子代理不再分到重叠文件（如文件夹与其中文件、大小写不同的同一路径，或仍在编辑的文件），继续已停止的子代理时也同样检查。完整路径与子文件夹现在指向正确文件。
- 后台命令运行期间，即使关闭子代理面板，子代理任务仍保持开启并在命令完成后继续衔接。开发服务器这类不会自行结束的命令最多等待 30 分钟，随后收尾并列出仍在运行的命令。
- 消息重叠或快速中止重发不再丢失子代理，自动续接也会把你的原请求交给子代理。停止、还原或取消首条消息后任务正常收尾，不再触发多余、还原后或退出时审查。
- 旧历史无法读取的对话会保留原文件、照常打开较新消息并在归档前询问，恢复可读或移走后即自动恢复保存、不再反复提醒；删除时文件移入 Unreadable，@ 提及保留可读消息。
- 侧栏或「已搁置项目」列出对话时，「归档对话…」会先滚动到位并在行上确认，未列出时直接归档；新对话的首条消息仍在准备工作区时，也不再误删对话与消息。
- 远程 MCP 服务器断开会话后会自动重连，退出登录撞上令牌刷新也保持退出，退出 Tivano 时会清理本地 MCP 残留进程。检查模型、登录状态与套餐额度时也不再启动 MCP 服务器。
- 智能体输出过快时会报错中止而非持续占用内存，失败前的输出先于错误显示，停止后也不再冒出残余内容。会话停止或中途退出时被中断的后台命令，都会按失败提示并在报错与子代理汇报中列出。
- Command Code 的「自动」模式遇到可能修改 Git 分支、配置或文件的命令（含带引号或转义的参数）时会先征求确认，不再当作只读命令执行。
- 服务商修复：Grok Build「快速」开关、Command Code 合并计费刷新、自适应子代理角色方案兼容旧服务商名、Pi 与 omp 非文本 MCP 结果、GitHub Copilot 超时关闭、Kimi Code 长日志分段读取，以及子代理派发后的多余代码块。
- 其他修复：预览版与测试版更新不再回退到稳定版镜像，MCP 配置跟随代理端口切换，Tivano Code 设置卡片与其他服务商对齐，Windows（CRLF）差异与含引号或反斜杠的 @ 文件名正常显示，/tmp 与 /var 下的项目正确处理增删文件，重复项目 ID 不再导致搜索索引崩溃。

### 优化改进

- Command Code 对话改为持续复用同一会话，不再每条消息都重启：回复更快开始，审批即时弹出，模型与推理强度直接来自账号；子代理超时后也会给出明确提示。
- Tivano Code 支持 OpenAI Responses 端点，内置 Meta 预设已改用该方式，让 Muse 模型在多轮工具调用间延续推理；也支持添加自定义端点。
- MiniMax Code 适配新版 CLI：支持发送图片、单轮 token 统计、更快探测模型，且切换权限不再改动本机配置；设置卡片同步精简，显示已登录区域与版本更新状态。
- 在终端完成服务商登录或更新后，即使提前关闭设置页，Tivano 也会自动刷新对应的登录状态与模型列表。
- 长消息中即使包含大量 @ 提及和附件，输入也保持流畅。
- 一些小改动：百宝箱「变更 · Git」改用当前主题的差异配色，归档对话改用平滑滑出与标准胶囊按钮，输入框 `@` 按钮随界面字号缩放，提示词弹窗跟随主题，智能体提问的「跳过」更名为「不作答」，自适应子代理主代理改用精简提醒节省上下文，后台合并检查跳过未变化的近期对话。
- 移除：对话中合并与拉取请求链接上的「合并」操作（及其辅助对话），以及隐藏的「实验室」设置页。

### Thanks

- No outside contributors.

## [3.2.1-beta.3] - 2026-12-05

### English

### Bug fixes

- Sub-agents no longer receive overlapping files—such as a folder and a file inside it, differing letter cases, or a file another sub-agent is still editing—including when continuing a failed or stopped one. Full paths and project subfolders now target the right files.
- Closing a sub-agent's panel keeps its background commands running and leaves it marked busy in the sidebar and chat. Never-ending commands like dev servers hold a sub-agent job for at most 30 minutes, then wrap up and list what is still running.
- Sub-agents are no longer lost when a new message or waking background command lands as a reply finishes, or when you stop a starting message and resend. When Tivano auto-continues a chat, sub-agents now get your request instead of the continue prompt.
- Sub-agent jobs wrap up cleanly after a stop, a revert, or canceling a first message while the project is still loading. Reverting a job no longer triggers a review or merge afterwards, and reviews no longer run twice or start when quitting Tivano.
- Chats whose older history can't be read or moved aside keep those files untouched on disk while still opening newer messages, showing a notice that changes won't be saved. Archiving such a chat asks first instead of deleting it as empty.
- Chats with unreadable history resume saving without a relaunch once Tivano can read or move those files aside, and stop repeating their warning on open. Deleting them moves their files to the Unreadable folder, and @-mentioning them brings the readable messages.
- Agents flooding output now stop with an error instead of growing memory; output before a failed turn shows ahead of the error, and nothing appears after you stop them. Mid-turn exit errors and sub-agent reports also flag and name any background commands cut short.
- Remote MCP servers reconnect automatically on the next call after a session ends, such as a server restart. Quitting Tivano stops leftover local MCP server processes, and signing out stays signed out even if a token refresh finishes at the same moment.
- Deleting text across a line wrap in the composer or Quick Chat no longer makes the input box, banners, and conversation bounce between one and two lines or flash a scrollbar.
- Provider fixes: unresponsive GitHub Copilot CLIs close on timeout instead of lingering, long Kimi Code logs catch up in steps and pick up logs replaced mid-chat, and extra code blocks after a lead's sub-agent request are no longer mistaken for part of it.
- Smaller things: diffs display Windows (CRLF) line endings properly, @ file suggestions stop escaping quotes and backslashes, projects under /tmp or /var properly handle created and deleted files across reverts, diffs, and sub-agents, and search indexing handles duplicate project IDs without crashing and matches sidebar names.

### Refinements

- Typing stays smooth in long messages, including ones with many @ mentions and attachments.

### 简体中文

### 问题修复

- 多个子代理不再分到重叠文件，例如文件夹与其中文件、大小写不同的同一路径，或同任务中仍在编辑的文件；继续失败或中止的子代理时也同样检查。完整路径与子文件夹现在指向正确文件。
- 关闭子代理面板不再停止它的后台命令，侧边栏和对话末尾仍会显示忙碌。开发服务器这类不会自行结束的命令最多让子代理任务等待 30 分钟，随后正常收尾并列出仍在运行的命令。
- 回复刚结束时发来新消息或被后台命令唤醒，以及消息刚启动就停止并重发，都不再丢失派出的子代理。Tivano 自动继续对话时，子代理现在会收到你的请求，而不是系统的继续提示。
- 会话停止、还原，或在项目仍在读取时中止首条消息，子代理任务现在都能正常收尾、不留残余。还原发起任务的消息后不再触发审查或合并，审查也不会重复执行或在退出 Tivano 时启动。
- 对话的较早历史无法读取且无法移走时，文件会原样留在磁盘上，较新消息仍能照常打开，并提示后续更改不会保存。归档这类对话也会先询问，不再当作空对话直接删除。
- 历史无法读取的对话一旦恢复可读或被移走，无需重启就能恢复保存，警告也不再反复提示。删除这类对话会把文件移入 Unreadable 文件夹，@ 提及它时也会带上可读消息。
- 智能体输出过快时会报错中止，不再让内存持续增长；失败前的输出先于错误显示，停止后也不再冒出残余内容。中途退出报错与子代理汇报现在也会按失败列出被中断的后台命令。
- 远程 MCP 服务器因重启等原因断开会话后，下次调用会自动重连。退出 Tivano 会清理本地 MCP 残留的后台进程，退出 MCP 登录即使恰好撞上令牌刷新也会保持退出状态。
- 在主输入框或快速对话中连续退格删字跨行缩回时，输入框、上方横幅与对话内容不再上下跳动或闪出滚动条。
- 服务商修复：无响应的 GitHub Copilot CLI 超时即关闭不再残留，Kimi Code 长日志分段读取并在中途替换后继续跟上，主代理派发子代理后的后续代码块不再被误作请求。
- 一些小改动：Windows（CRLF）换行差异正常显示，@ 文件建议不再转义引号和反斜杠，/tmp 或 /var 下的项目在还原、差异与子代理中正确处理增删文件，重复项目 ID 不再导致搜索索引崩溃且项目名与侧边栏一致。

### 优化改进

- 长消息中即使有大量 @ 提及和附件，输入也保持流畅。

### Thanks

- No outside contributors.

## [3.2.1-beta.2] - 2026-12-04

### English

### Bug fixes

- Provider sign-in status and install guidance now match across Settings, the welcome screen, usage popovers, and the model picker: signed-out or unverified providers no longer appear ready, DeepSeek Harness shows its Sign in button, ZCode opens Tivano Code when its key is missing, and missing-CLI notices include install links.
- Multiple-choice questions from Antigravity and other agents now show their actual prompts and option labels instead of bare numbers, and fold free-form Other answers onto the same question page.
- Chats with sub-agents on keep the current team open while background commands run and carry it forward once a finished command wakes the chat, instead of closing early.
- ZCode and DeepSeek Harness keep using your Z.ai and DeepSeek keys even when those endpoints are switched off in Tivano Code, and their plan limits, resets, balance, and sign-in hints follow Settings › Provider management.
- Archive thread… scrolls the chat into view and asks on its row whenever the sidebar or Shelved projects shows it, and no longer deletes a brand-new chat while its first message is still preparing a workspace.
- Command Code's Auto mode asks before commands that could change Git branches, settings, or files—including quoted or escaped flags—instead of running them as read-only.
- Checking models, sign-in status, and plan limits no longer starts your connected MCP servers. When the local MCP proxy switches to a free port, agent configs follow it automatically, and Pi and omp receive non-text or structured MCP results accurately.
- Provider and update fixes: Grok Build's Fast toggle takes effect on boolean options, Command Code shares one billing request on refresh, Adaptive sub-agent role proposals handle retired provider names cleanly, and Preview or Beta updates no longer fall back to the Stable mirror.

### Refinements

- Command Code chats stay on one running session instead of restarting on every message, so replies start sooner, approvals appear right away, and models and reasoning levels come straight from your account. Sub-agents that run out of time end with a clear notice.
- Tivano Code supports OpenAI Responses endpoints, and the built-in Meta preset now uses it so Muse models keep their reasoning across tool calls.
- MiniMax Code has a streamlined Settings card showing your signed-in region and live update status, and signing in or updating providers in Terminal automatically refreshes Tivano when finished.
- Smaller things: Changes · Git in the toolbox uses your theme's diff colors instead of fixed system green and red, archiving slides threads out smoothly with standard capsule buttons, Skip on agent questions is now Don't Answer, Merge on pull-request links and the Labs page are retired, prompt popovers follow the theme, Adaptive sub-agent leads use a compact per-turn reminder, and background merge checks skip unchanged chats.

### 简体中文

### 问题修复

- 设置页、欢迎页、用量弹窗与模型选择器的服务商登录状态和安装引导保持一致：未登录或待验证的服务商不再显示为就绪，DeepSeek Harness 正常显示登录按钮，ZCode 缺少密钥时可直接打开 Tivano Code，缺少 CLI 时的提示附带安装链接。
- Antigravity 等智能体发来的选择题现在显示真实的题目与选项文字，不再只显示数字编号；补充填写的自定义回答也合并在同一问题页内。
- 开启子代理的对话在后台命令运行期间会保持当前团队开启，待后台命令完成唤醒对话后继续衔接，不再提前结束。
- 即使在 Tivano Code 中关闭 Z.ai 或 DeepSeek 端点，ZCode 与 DeepSeek Harness 仍可使用对应密钥；套餐额度、重置、余额与登录提示统一跟随「设置 › 服务商配置」。
- 只要侧栏或「已搁置项目」列出该对话，「归档对话…」就会先滚动到位并在行上询问；新对话的首条消息仍在准备工作区时，也不再误删对话与消息。
- Command Code 的「自动」模式遇到可能修改 Git 分支、配置或文件的命令（含带引号或转义的参数）时会先征求确认，不再当作只读命令直接执行。
- 检查模型、登录状态与套餐额度时不再启动已连接的 MCP 服务器；本地 MCP 代理改用空闲端口时配置会自动跟随，Pi 与 omp 也能准确接收非文本与结构化工具结果。
- 服务商与更新修复：Grok Build 的「快速」开关可正常生效，Command Code 刷新用量时合并为一次计费请求，应用自适应子代理角色方案时兼容旧服务商名称，预览版与测试版更新失败时不再回退到稳定版镜像。

### 优化改进

- Command Code 对话改为持续复用同一会话，不再每条消息都重启：回复更快开始，审批即时弹出，模型与推理强度直接来自账号；子代理超时后也会给出明确提示。
- Tivano Code 支持 OpenAI Responses 端点，内置 Meta 预设已默认采用该方式，让 Muse 模型在多轮工具调用之间延续推理。
- MiniMax Code 设置卡片更精炼，直接展示已登录区域与版本更新状态；在终端完成服务商登录或更新后，Tivano 会自动刷新状态与模型目录。
- 一些小改动：百宝箱「变更 · Git」改用主题差异配色，归档对话改为平滑滑出并统一胶囊按钮，智能体提问的「跳过」更名为「不作答」，移除合并请求链接上的「合并」按钮与实验室页面，提示词弹窗跟随主题，自适应子代理主代理改用精简提醒节省上下文，后台合并检查跳过未变化的近期对话。

### Thanks

- No outside contributors.

## [3.2.1-beta.1] - 2026-12-04

### English

### Bug fixes

- Fixed the Tivano Code card header in Settings › Provider management so its icon matches the 28pt size used by other provider cards and Settings › Model selection, keeping its title and subtitle aligned flush with the cards above it.

### Refinements

- Enlarged the `@` context trigger icon in the composer and Quick Chat—and scaled it with the interface text size—so it balances visually with the adjacent permissions button and context ring.
- Upgraded the MiniMax Code adapter for `@minimax-ai/code` 0.8.2: enabled image attachments when advertised by the CLI (0.7.6+) and per-turn token usage accounting (plan balances remain unexposed by `mcode` ACP), added Global/CN region-aware ACP authentication and recognition of newer `mcode` provider routes (managed public/subscription providers and OpenAI Codex OAuth), accelerated model and reasoning-effort probing within a single session on 0.7.10+ with `session/resume` restoration (falling back to `session/load`), adopted process-scoped permissions on 0.7.7+ without mutating CLI config, clarified local startup and exit diagnostics, and updated Settings links and CLI update guidance to include `mcode update`.

### 简体中文

### 问题修复

- 修复「设置 › 服务商配置」中 Tivano Code 卡片头部图标偏小且标题左偏的问题，统一使用与其他服务商卡片及「设置 › 模型选择」一致的 28pt 图标与左对齐排版。

### 优化改进

- 放大主输入框与快速对话底栏中的 `@` 上下文入口图标并随界面字号缩放，使其在视觉体量上与相邻的权限按钮和上下文圆环更协调。
- 升级 MiniMax Code 适配至 `@minimax-ai/code` 0.8.2：在 CLI 声明支持时（0.7.6+）启用图片附件与单轮 token 消耗统计（套餐余额暂未由 `mcode` ACP 开放）；新增区分 Global/CN 区域的 ACP 认证与更多 `mcode` 服务商路由识别（托管服务商与 OpenAI Codex OAuth）；在 0.7.10+ 上改为单会话探测模型与推理档位并优先通过 `session/resume` 恢复会话（不支持时回退至 `session/load`）；在 0.7.7+ 上使用进程级权限模式而不再触动 CLI 全局配置；细化启动与异常退出诊断提示，并更新设置页文档链接及包含 `mcode update` 的更新引导。

## [3.2.0] - 2026-12-03

### English

### New features

- Added a Software update channel selector in Settings › Version with Stable, Preview, and Beta channels (defaulting to Stable), along with notes explaining how the channels differ: Preview and Beta still update to newer Stable releases, while Beta follows faster experimental builds.
- Redesigned **Tivano Code** as Tivano's unified built-in BYOK coding engine (`OpenAI Chat` and `Anthropic Messages`), consolidating the separate DeepSeek, Meta, and Z.ai API-key entries into one standalone row in Settings › Active providers with an inline multi-endpoint manager in Settings › Provider management › Tivano Code. You can configure built-in presets (DeepSeek, Meta, Z.ai with region and GLM Coding Plan limits, Anthropic, OpenAI, OpenRouter, Gemini, and keyless local endpoints such as Ollama) or custom endpoints, authenticate via macOS Keychain, shell environment variables, or keyless local URLs, fetch `/models` or add custom model IDs with context window, vision, and reasoning effort metadata, and mix Tivano Code freely with external agent CLIs in Hydra 2 and Adaptive roles. Existing DeepSeek, Meta, and Z.ai API keys, chats, pinned models, model preferences, and sub-agent pairings carry over automatically.
- Added a unified `@` context picker on the right side of the composer and Quick Chat (leaving the left side exclusively for the model selector) covering workspace files, recent downloads, skills, and conversation references in one popover.
- You can now reference other conversations inline with `@` across the current project, other projects, and standalone chats—with scope filters, clickable reference pills on sent messages, and per-session read-only context snapshots—and dock `/` skills even when typed mid-sentence.

### Bug fixes

- Claude chats with Hydra on, and Claude sessions that run without shell access, now pass their blocked tools to Claude Code as one comma-separated list, so they keep starting on Claude Code 2.1.333 and later, which may refuse a tool list given as several values.
- Live captions in Codex voice calls now expand to multiple lines with the window height and scroll smoothly to follow the latest spoken sentences, while letting you scroll back through long replies instead of freezing on the first two lines.

### Refinements

- Refined the Home back row at the top of the Settings sidebar so it matches the sidebar’s body size and secondary text color until hovered, uses a rounded swallowtail mark aligned with the window controls while keeping “Home” aligned with the category labels below, and tightens the gap above the category list so the top of Settings lines up across both panes.
- Drafts added by local apps such as Markode now end on a new line so you can keep typing right away without stacking blank lines on repeated additions, and pressing Return to interrupt and send trims surrounding whitespace like an ordinary send.
- Renamed the Grok and Claude providers to Grok Build and Claude Code (with agent subtitles Grok Build CLI and Claude Code CLI) across Settings, provider pickers, runtime and CLI notices, and Token Usage.
- Unified Settings › Connections › Code hosts into a single parallel card covering GitHub, Cursor Origin, GitLab, and Gitea / Forgejo with matching monochrome platform icons, inline sign-in and install panels, CLI sign-out confirmation (including `origin auth logout`, `glab auth logout`, and `tea logout`), Cursor Origin Git credential setup, and self-hosted remote forge detection.
- Moved the Token Usage freshness timestamp and circular Refresh button to the top period row in Settings › Token usage, leaving the Data source card focused on Token Taken version and sync warnings, and added automatic background refresh when opening or returning to the page after 15 minutes or across a new calendar day.

### 简体中文

### 新功能

- 在「设置 › 版本」的「软件更新」中新增「更新通道」选择器，可在稳定版（默认）、预览版与测试版（Beta）之间切换，并在设置页内说明各通道差异：预览版与测试版（Beta）在稳定版更新时仍会继续升级到更新的稳定版，测试版（Beta）则跟进更快的实验性构建。
- 重构内置极简智能体 **Tivano Code** 为统一的 BYOK 多端点编码引擎（原生支持 `OpenAI Chat` 与 `Anthropic Messages` 协议），将原先独立的 DeepSeek、Meta 与 Z.ai 三个 API 密钥入口收敛为「设置 › 启用服务商」底部的独立开关行，并在「设置 › 服务商管理 › Tivano Code」提供内联多端点配置抽屉：支持一键添加预设（DeepSeek 余额查询、Meta、带区域与 GLM Coding Plan 用量/重置卡的 Z.ai、Anthropic、OpenAI、OpenRouter、Gemini 以及 Ollama 等免密钥本地端点）或自定义端点，支持 macOS Keychain、环境变量或无密钥鉴权、`/models` 自动拉取与手动添加模型（含上下文窗口、视觉能力与推理档位），并可在 Hydra 2 与自适应角色中与外部智能体 CLI 无缝混编；原有 DeepSeek、Meta 与 Z.ai 的密钥、对话、置顶模型、档位偏好与子代理组合均自动延续。
- 在主输入框和快速对话右侧新增统一的 `@` 上下文选择器（左侧仅保留模型选择器），一站式添加工作区文件、最近下载、技能与对话引用。
- 支持用 `@` 内联引用当前项目、其他项目及独立对话，提供范围筛选、已发消息上的可点击引用胶囊与按会话独立的只读上下文快照，并支持在句中输入 `/` 时直接停靠技能。

### 问题修复

- 开启 Hydra 的 Claude 对话以及禁用 shell 的 Claude 会话，现在以单个逗号分隔值向 Claude Code 传递禁用工具列表，避免 Claude Code 2.1.333 起因多值工具列表而拒绝启动。
- Codex 语音通话的实时字幕现在会随窗口高度展开为多行，并平滑滚动跟随最新说出的内容，不再停在开头两行；长回复中也支持随时向上滚动回看。

### 优化改进

- 调整「设置」左侧栏顶部的「主界面」返回行：字号与侧栏正文对齐、平时使用次要文字色并在悬停时提亮，换用左缘对齐窗口控制灯的圆润燕尾返回标并让「主界面」文字与下方分类标签纵向对齐，同时收紧与分类列表的间距，使左右两栏顶部横向齐平。
- Markode 等本机应用追加到当前对话草稿的文字现在会在末尾自动换行，方便直接接着输入且连续追加不会叠出多余空行；回复过程中按回车打断并发送也会像普通发送一样裁掉首尾空白。
- 将 Grok 和 Claude 服务商在设置、服务商选择器、运行与 CLI 提示以及 Token 用量中统一改名为 Grok Build 与 Claude Code，并在副标题中统一标明 Grok Build CLI 与 Claude Code CLI。
- 重构「设置 › 连接 › 代码托管」为单卡平行列表，统一管理 GitHub、Cursor Origin、GitLab 与 Gitea / Forgejo，补齐 Cursor Origin 与 Gitea 单色矢量图标、未安装平台的卡片内引导与登录面板、各 CLI 退出登录内联确认（含 `origin auth logout`、`glab auth logout`、`tea logout`）、Cursor Origin Git 凭据配置以及自托管远程地址的平台识别。
- 将「设置 › 词元用量」的更新时间与圆形刷新按钮移至顶部周期选择栏右侧，底部「数据源」卡片仅保留 Token Taken 版本、打开入口与同步提醒；同时新增打开或切回页面时超过 15 分钟或跨自然日的后台自动刷新。

### Thanks

- No outside contributors.

## [3.1.9] - 2026-12-02

### English

### New features

- Following the vendor merge of Grok CLI and Cursor CLI into Grok Build 2.x, Tivano replaces its separate Cursor provider with Grok (Grok Build) as the single entry: existing Cursor chats, pinned models (shown once if pinned under both), saved effort and Fast mode settings per pinned model, default provider, and sub-agent combo and Adaptive roles picks carry over to Grok. On its next message, an existing Cursor chat starts a new Grok Build session on Grok Build’s default model with the earlier messages passed as context and shows a notice. When Grok Build is not installed, Settings › Provider management › Grok and the chat error explain how to switch with `cursor-agent update --channel grok`, or how to install Grok Build and sign in with `grok login`; a signed-out Grok CLI 1.x, which cannot use a Cursor account, shows the same hint next to “Not signed in” there. If you used Cursor in Tivano while Grok was turned off, Grok is turned back on once so your Cursor chats and picks stay available.
- Added Grok Build 2.x support: Tivano finds Grok Build in `~/.grok/bin` and `~/.local/bin` even when not on `PATH`, detects and installs CLI updates from the 2.x unified channel—including a CLI switched from 1.x with `grok update --channel unified`—while keeping 1.x on its stable channel, and sends image attachments to Grok Build (a build that does not accept images gets a message asking to update it). Settings › Provider management › Grok now reads “Grok, Cursor or X plan, or API key”, links to `https://docs.grok.com/build/whats-new`, and on 2.x shows the sign-in Grok Build itself reports; Grok Build 2.x does not reuse a 1.x sign-in, so after `grok update --channel unified`, sign in again with `grok login`.
- Local apps such as Markode can now add text and screenshots to the current chat’s draft so you can review and send them yourself, even when Local control in Settings › Connections is off. Tivano never sends a draft for you.

### Bug fixes

- A Grok chat whose saved session Grok Build no longer has now starts a new session with a notice instead of failing on every send.
- Continuing a finished sub-agent in a chat that runs in its own Git worktree is no longer refused as a Tivano data folder, and a delegation block that sends out zero sub-agents no longer spends a round.
- Sub-agent task instructions that mention build or test commands, remind a sub-agent not to run them, or quote indented command examples are no longer truncated before the sub-agent starts.
- The pointer no longer stays an I-beam after it leaves a text field, such as the search field in the Threads list or the Add a model popover, or a field in Settings; it turns back into the arrow over buttons, rows and empty space.

### Refinements

- Long multi-stage requests can now use up to 20 rounds of sub-agents (up from 5), stopping early only after 3 rounds in a row produce no file changes or lead progress, and read-only sub-agents share the checkout directly instead of creating extra Git worktree copies.

### 简体中文

### 新功能

- 随着厂商将 Grok CLI 与 Cursor CLI 合并为 Grok Build 2.x，Tivano 移除独立的 Cursor 服务商并统一归入 Grok（Grok Build）：原有的 Cursor 对话、置顶模型（两边都置顶的模型只显示一次）、每个置顶模型保存的推理强度与快速模式设置、默认服务商，以及模型搭配与自适应角色选择都会自动归入 Grok。旧 Cursor 对话在下次发送消息时会改用 Grok Build 默认模型开启新会话、传入此前消息作为上下文并显示提示。未安装 Grok Build 时，「设置 › 服务商配置 › Grok」与对话报错会说明可运行 `cursor-agent update --channel grok` 切换，或安装 Grok Build 后用 `grok login` 登录；已安装但未登录的 Grok CLI 1.x 无法使用 Cursor 账号，该处会在「未登录」旁给出同样的提示。若你在 Tivano 中用过 Cursor 且曾关闭 Grok，Grok 会被重新开启一次，让原 Cursor 对话与选择继续可用。
- 支持 Grok Build 2.x：即使不在 `PATH` 中也能在 `~/.grok/bin` 与 `~/.local/bin` 下发现 Grok Build，支持从 2.x unified 通道检测并安装 CLI 更新（含通过 `grok update --channel unified` 从 1.x 切换的 CLI，1.x 仍保持 stable 通道），并为 Grok Build 启用图片附件（不支持图片的旧版本会提示更新 Grok Build）。「设置 › 服务商配置 › Grok」账号说明更新为「Grok、Cursor 或 X 套餐，或 API 密钥」，链接指向 `https://docs.grok.com/build/whats-new`，且在 2.x 下显示 Grok Build 自身汇报的登录状态；Grok Build 2.x 不会沿用 1.x 的登录状态，运行 `grok update --channel unified` 后请再用 `grok login` 重新登录。
- Markode 等本机应用现在可以把文字和截图加到当前对话的草稿里，由你检查后自己发送，即使「设置 › 连接」中的「本地控制」关着也能使用；Tivano 不会替你发送。

### 问题修复

- Grok 对话在 Grok Build 已找不到所保存的会话时，现在会开启新会话并显示提示，不再每次发送都报错。
- 在使用独立 Git worktree 的对话中让已结束的子代理继续工作时，不再被误判为 Tivano 自用数据目录而拒绝；最终未派出任何子代理的批次也不再消耗轮次额度。
- 子代理任务说明在提及构建或测试命令、提醒不要运行这些命令或包含缩进命令示例时，不再在启动前被误删截断。
- 指针离开输入框（例如「对话」列表或「添加模型」浮层的搜索框，或「设置」中的输入框）后不再保持为竖线；移到按钮、列表行和空白处时会变回箭头。

### 优化改进

- 多阶段长任务的单次请求子代理上限从 5 轮放宽到 20 轮，仅在连续 3 轮无文件改动且主代理无构建或编辑进展时提前收口；只读子代理直接共享工作目录，不再额外创建 Git worktree 副本。

### Thanks

- No outside contributors.

## [3.1.3] - 2026-11-30

### English

### New features

- Redesigned Adaptive roles in Settings › Sub-agents & Combos into two-column cards ordered from light to deep tasks, added Tester and Solver to the 8 core roles alongside an on-demand Role library and inline prompt editing, and added an Analyze & configure chat workflow that summarizes your last 30 days of usage and lets you apply recommended role models and custom roles in one click.
- Turn on Thread cues in Settings › Conversation to have your background model keep a brief Goal and Stage summary for each chat, shown when hovering a chat in the sidebar or clicking the Cue tag next to the branch tag in the chat header.
- Search in the command palette (⌘K), the collapsed sidebar’s Threads popover, and Settings › Storage › Archived chats now matches conversation messages as well as titles, showing matching context snippets, previewing top archived matches directly in ⌘K, and collapsing larger archived result sets into a single link to Archived chats.

### Bug fixes

- Pressing Toolbox, Settings, or the Hydra button in the chat header no longer clips the Hydra working-count badge or the Settings update dot against the glass button edge.

### Refinements

- In a chat that works in the project folder itself, switching or creating a branch from the toolbox now asks first, since it moves the folder and every new chat or worktree that starts from it. Creating a branch also offers a new worktree instead when the chat is still empty.
- Archived chats are now stored in a separate `library-cold.json` index so routine saves write far less data while preserving older chats. Older versions of Tivano do not show archived chats; updating back restores them.

### 简体中文

### 新功能

- 在「设置 › 子代理与搭配」中重做了「自适应角色」视觉与体系：改为按任务难易度从轻到重分组的双列角色工牌与页内展开编辑，默认核心角色扩充至 8 个（新增「测试」与「攻坚」），其余专项角色收纳进「角色库」选好模型即可加入，并新增「去对话分析配置」引导，汇总近 30 天使用记录生成可微调并一键应用的角色配置方案卡。
- 在「设置 › 对话」中开启「会话脉络」后，后台模型会为每条对话提炼简短客观的「主线」与「阶段」摘要，悬停左侧会话列表即可浮卡速览，也可点击对话顶部分支微签旁的「脉络」标签查看或刷新。
- 命令面板（⌘K）、收起侧边栏时的「对话」浮层与「设置 › 存储 › 已归档对话」现在除标题外也支持搜索对话正文并显示命中上下文摘要；⌘K 会直接展示前几条命中的已归档对话，命中较多时自动折叠为跳转至「已归档对话」的入口。

### 问题修复

- 按下对话顶部栏的「百宝箱」、「设置」或 Hydra 按钮时，Hydra 工作计数角标与「设置」更新圆点不再沿玻璃按钮边缘被裁切。

### 优化改进

- 在直接使用项目文件夹的对话里，从工具箱切换或新建分支前会先确认，因为这会把文件夹本身切到别的分支，之后新开的对话和 worktree 也会从那里开始。对话还没有内容时，新建分支还可以改为新建 worktree。
- 已归档对话现改为单独保存在 `library-cold.json` 索引中，在不删减旧对话的前提下大幅减少日常保存的写入量。退回旧版本时看不到已归档对话，更新回来即恢复。

### Thanks

- No outside contributors.

## [3.0.41] - 2026-11-29

### English

### Bug fixes

- Kimi Code sessions no longer stall silently or fail with a false “without a reply” error when background commands or sub-agent notifications trigger follow-up turns or queue new messages.
- Replies no longer go blank or collapse to an empty gap: in folded turns, while sub-agents are dispatched or report back, when you click or switch chats while a reply is streaming, or while you type with an input method such as Chinese Pinyin. Previously the text often came back only after switching to another chat and back.
- Choosing the Texture app icon in Settings › Appearance (or following the Texture theme) now updates the Dock icon immediately instead of staying on the previous Liquid Glass or Creation icon.

### Refinements

- Resizing the window or floating panels in long chats, opening `@` file suggestions in large repositories, scrolling the sidebar, right-clicking messages, and keeping Kimi Code chats open while idle all use less work on the main thread and in the background.
- External `tivano agent run` sessions now support `--system-prompt`, repeatable `--add-dir`, `--allow-shell`, and `--strict-session`, report session reuse (`resumed`) and tool failure summaries in `--json` output, and automatically recover or report `policy_denied` instead of ending silently when a headless tool call is blocked by policy.
- Swapped the Toolbox and Settings buttons in the chat header so Settings stays at the far right while the floating Toolbox panel stays flush with the right edge, replaced the header branch capsule with a subtle tag beside the chat title that opens Changes · Git, and moved branch switching and worktree actions into the Changes · Git card in the Toolbox.
- Refined the Liquid Glass app icon with a deeper clear-sky glass backdrop and stronger porcelain sheen and edge contrast on the teru teru bozu, keeping its silhouette sharper at small Dock sizes.

### 简体中文

### 问题修复

- Kimi Code 在后台命令或子代理通知触发后续回合、或将新发消息排队合并时，不再静默卡住无输出或误报「没有回复」失败。
- 回复正文不会再变成空白或塌成空隙：无论是折叠的轮次、派出子代理或子代理回报前后、回复流式输出时点击或切换会话，还是用中文等输入法打字时。此前常常要切到别的会话再切回来才会显示。
- 在「设置 › 外观」中选择「质感」应用图标（或跟随「质感」主题）时，Dock 栏图标会立即切换，不再停留在上一次的「液态玻璃」或「创作」图标。

### 优化改进

- 长对话中拖拽调整窗口或悬浮面板尺寸、在大仓库输入 `@` 唤出文件建议、滚动侧边栏、右键消息以及 Kimi Code 会话空闲等待时的响应更快、后台占用更低。
- 外部 `tivano agent run` 无头会话新增 `--system-prompt`、可重复 `--add-dir`、`--allow-shell` 与 `--strict-session` 参数，在 `--json` 输出中透出 `resumed` 会话复用状态与工具失败摘要，并在工具调用被无头策略拦截时自动纠偏重试或明确返回 `policy_denied` 错误，不再静默中断为空回合。
- 对换对话顶部栏「百宝箱」与「设置」按钮位置（「设置」固定在最右侧，展开的「百宝箱」悬浮面板保持贴右边缘不变），将原工作树胶囊简化为紧邻对话标题右侧的柔雾微签（点击直达「变更 · Git」），并将分支切换、新建/重命名分支与 worktree 操作统一收纳至百宝箱「变更 · Git」底卡中。
- 优化「液态玻璃」应用图标：加深晴空玻璃背板层次，增强晴天娃娃凝脂质感与边缘对比度，在 Dock 小尺寸下轮廓更清晰。

### Thanks

- No outside contributors.

## [3.0.26] - 2026-11-27

### English

### New features

- A new Toolbox button to the right of Settings opens a fixed-size floating panel over the chat without shifting messages, bringing together outputs created in the chat (documents, webpages, images and videos, opened in their default apps, with Show in Finder and @ reference), changes with inline Git commit, push and pull request actions, and a terminal that runs in the toolbox or docks to the bottom of the chat. The branch and worktree menu now stays visible in the chat header.
- Local file paths in replies—both bare paths and inline code spans across images, videos, webpages, documents and code—now highlight as clickable links that open in their default app, with Open, Show in Finder and Copy Path on right-click.

### Bug fixes

- Typing @ in the message box keeps the suggestion list above the @ instead of jumping below as matches narrow, fits the available space near the top of the screen, and shows only the parent folder with middle truncation in a wider list so similarly named files stay distinguishable.
- In Auto-accept edits mode (including external calls via the Tivano agent CLI), ACP agents can now read and search files without being blocked or silently rejected, while shell commands and web access still require approval.

### 简体中文

### 新功能

- 「设置」右侧新增「百宝箱」按钮，点击后在对话上方打开一个固定尺寸的悬浮面板，不挤压消息排版。面板整合了对话中生成的产出物（文档、网页、图片和视频，点击以默认应用打开，支持「在 Finder 中显示」和 @ 引用）、改动（内置 Git 提交、推送和 Pull Request 操作），以及可在百宝箱内运行或停靠到对话底部的终端。分支与 worktree 菜单现在常驻在对话顶部栏中。
- 回复中的本地文件路径——无论是纯文本路径还是行内代码中的路径，涵盖图片、视频、网页、文档和代码文件——现在都会高亮为可点击链接，点击用默认应用打开，右键支持「打开」、「在 Finder 中显示」和「复制路径」。

### 问题修复

- 在输入框中输入 @ 时，候选列表会保持在 @ 上方，不再随着匹配收窄跳到下方；靠近屏幕顶部时会自动适应剩余空间；列表也更宽，仅显示上级目录并采用中间省略，让名称相近的文件更容易区分。
- 在「自动接受编辑」模式下（含外部通过 Tivano CLI 桥接调用），ACP Agent 读取与本地搜索文件不再被拦截或静默拒绝，命令行执行与联网操作仍保持审批限制。

### Thanks

- No outside contributors.

## [3.0.24] - 2026-11-26

### English

### New features

- Right-click any message and choose Branch from here to continue the chat in a new one from that point; the original stays as it was. On a reply, the new chat keeps everything up to it; on your own message, it keeps what came before and puts that message back in the message box to edit. A line under the copied history says where it came from and opens the original.
- Typing @ in the message box now suggests folders as well as files, and shows more matches; a folder is passed to the agent as its path.

### Bug fixes

- After you type in the message box, the pointer no longer stays a text cursor over the thread list and other controls.
- A finished reply no longer sometimes shows as a blank space of the right height until Tivano is restarted, as could happen under its "Worked for" line after it sent out sub-agents.
- In a numbered or bulleted item whose text continues on the next line, the continuation no longer starts back under the number; every line now lines up with the item's text.
- Menus and panels that open from a button, such as a thread's … menu, the model and effort picker and the combo list, no longer jump to another spot a moment after opening when Tivano has been running for a long time.

### Refinements

- When a chat's sub-agents are folded in the sidebar, the line under it now also says how many are still running, such as "5 sub-agents · 2 running".
- Full access now shows a shield with an exclamation mark, and an independent review in the chat shows a checkmark seal, so the two no longer share one icon.
- Tivano does less on the main thread: more startup work waits until the window is up, MCP, account, Git and token reads run in the background, and streaming replies use less CPU.

### 简体中文

### 新功能

- 右键任意消息，选择「从这里分叉」，即可从这一点开一个新对话接着聊，原对话保持不变。在回复上分叉时，新对话保留到这条回复为止；在你自己的消息上分叉时，保留这条之前的内容，并把这条消息放回输入框供你修改。复制来的历史下方会标明来源，并可打开原对话。
- 在输入框中输入 @ 时，除文件外也会建议文件夹，并显示更多匹配项；引用文件夹时只把路径交给 Agent。

### 问题修复

- 在输入框打字后，把鼠标移到对话列表等控件上，指针不再一直显示为文字光标。
- 已完成的回复不再偶尔显示成一块等高的空白、要重启 Tivano 才恢复；派出子代理后「已工作」行下方的回复以前可能出现这种情况。
- 编号或项目符号列表中，条目文字换行续写时，续写的那一行不再缩回到编号下方，所有行都与条目文字对齐。
- 从按钮弹出的菜单和面板（如对话行的「…」菜单、模型与推理强度选择器、组合列表）在 Tivano 长时间运行后，不再在打开片刻后跳到另一个位置。

### 优化改进

- 侧边栏中折叠起来的子代理行现在会同时显示还有几个在运行，例如「5 个子代理 · 2 个在运行」。
- 「完全访问」改用带感叹号的盾牌图标，对话里的「独立审查」改用带勾的印章图标，两者不再共用同一个图标。
- Tivano 主线程更轻：更多启动工作推迟到窗口出现之后，MCP、账户、Git 和 token 的读取改在后台进行，流式回复占用的 CPU 也更少。

### Thanks

- No outside contributors.

## [3.0.15] - 2026-11-23

### English

### New features

- The `tivano agent` command lets reader apps such as BeRead run one agent turn with the models configured in Tivano: `agent models` lists them, and `agent run` streams the reply, tool use and changed files as JSON lines. It works without the Local control switch, starts Tivano in the background when needed, edits files automatically but never runs shell commands (Codex may still run commands inside its sandbox), and leaves no chat in the sidebar.
- New GLM models now show up on their own: ZCode uses the model list the ZCode app downloads, so GLM-5.4 is available, and Z.ai lists every GLM-5.3 or newer model your plan offers, picking the newest as the default.
- Antigravity chats now run over agy's ACP mode: screenshots and images reach the model, approvals and questions appear in Tivano, stopping a turn keeps the session, model, thinking level and mode switch without restarting, and Tivano's MCP servers are available. Requires agy 1.5.0 or later.

### Bug fixes

- A reply that ends by sending out sub-agents no longer stays blank under its "Worked for" line until the sub-agent panel is collapsed; it draws itself again when it was laid out but not painted.
- When adaptive sub-agents wait for you to assign models, the chat now shows the same attention state as a question: the sidebar dot, the Needs attention group, the window weather, and a notification with sound and a Dock bounce.
- When Antigravity retries after its connection to the model drops mid-reply, the chat now says so, as it already did for other failed requests.
- The "Remove this project?" confirmation now opens next to the project you chose instead of at the edge of the sidebar.
- With adaptive sub-agents on, the sub-agent button at the top of the chat now shows the Chimera mark and the working count, and clicking it shows or hides the sub-agent panel instead of trying to switch the chat to Hydra.

### Refinements

- In the model and reasoning popover, the chevron now follows the model name, which is what it opens; the reasoning level sits right above its slider.

### 简体中文

### 新功能

- 新增 `tivano agent` 命令，让 BeRead 等阅读器用 Tivano 里配置好的模型跑一轮 agent：`agent models` 列出可用模型，`agent run` 以 JSON 行流式返回回复、工具调用和改动的文件。无需打开「本地控制」开关，Tivano 未运行时会在后台启动；文件改动自动接受，但不执行 shell 命令（Codex 仍可在其沙箱内运行命令），侧边栏不会留下对话。
- GLM 新模型会自动出现：ZCode 改用 ZCode 应用下载的最新模型清单，现在可以选 GLM-5.4；Z.ai 会列出套餐提供的所有 GLM-5.3 及更新的模型，并默认选最新的。
- Antigravity 对话改用 agy 的 ACP 模式运行：截图和图片可以发送给模型，审批与提问直接出现在 Tivano 中，停止当前轮次时保留会话，切换模型、思考深度与模式不再重启进程，并可使用 Tivano 连接的 MCP 服务器。需要 agy 1.5.0 或更高版本。

### 问题修复

- 以派出子代理结尾的回复，不会再在“已工作”下方显示为空白、直到收起子代理面板才出现；排好版却没画出来时会自动重画。
- 自适应子代理等待你分配模型时，对话会像有问题待回答一样提醒你：侧边栏指示点、“需要处理”分组、窗口天气，以及带提示音和 Dock 跳动的通知。
- Antigravity 与模型的连接在回复中途断开并重试时，对话里现在也会显示提示，与其他请求失败时一致。
- “移除这个项目？”确认框现在出现在所选项目旁边，而不是侧边栏边缘。
- 开启自适应子代理时，对话顶部的子代理按钮现在显示 Chimera 标志和工作中的数量，点击它会显示或收起子代理面板，而不是尝试把对话切回 Hydra。

### 优化改进

- 模型与推理强度浮层中，箭头改为跟在模型名后面（点它切换模型），推理强度标题移到滑块正上方。

### Thanks

- No outside contributors.

## [3.0.0] - 2026-11-20

### English

### New features

- Sub-agents, redesigned. Hydra, combos and Chimera become three plain modes — Same-model, Preset and Adaptive sub-agents — set up in one place, Settings › Sub-agents & Combos.
- Adaptive sub-agents work with identities. Six built-in identities (Scout, Builder, Reviewer, Designer, Researcher, Writer) plus your own, each a name, a short prompt and a model. Adaptive sub-agents leave Alpha, and Auto-dispatch can skip confirming every team.
- Floating panels can stay out of the way. Choose Single panel, One per sub-agent or Off; with Off, working sub-agents show as a small pill at the end of the chat. Closing a panel no longer stops its sub-agent.
- Independent review can use Grok, Pi or Antigravity as well as Codex and Claude, and finishes as one card listing what was accepted or rejected. Background models (titles, suggestions, commit messages) can also be Grok or Pi.
- Weather window replaces Skylight. Porthole is a small ink scene above the thread list: wind when a chat waits on you, sun when work finishes, rain when it fails, and the sky follows the time of day. Full window spreads the weather across the window; Off hides it.
- Token usage page. Settings › Token usage shows how many tokens you used over 7, 30 or 90 days or a year, roughly what they cost, and which tools and models took them. It reads locally from the companion app Token Taken.
- New Creation theme with solid paper-white surfaces, serif type and hand-drawn icons, alongside Liquid Glass and the new Texture theme.
- The app icon follows your theme in the Dock, Finder and Launchpad, or pin the one you like.
- Runs on macOS 15 Sequoia. Liquid Glass still needs macOS 26; earlier systems use Texture or Creation.
- Four more languages: Traditional Chinese, Japanese, Korean and French.
- Workspace: Auto (the new default) edits your project folder directly and moves a chat into its own worktree only when another chat is already working in the same repository.
- Files picked with @ become chips in the message box.
- What's new after every update, including silent ones, in Settings › Version.
- Model groups. Settings › Models sorts your models into groups, and the model picker follows them. New chats and Quick chat can also start from a sub-agent preset.

### Bug fixes

- Multiple Claude accounts stay signed in and can always be removed. CSWAP import is gone.
- Antigravity chats fail far less: slow sign-ins, brief network blips and agy's own retries no longer end a turn with an error. Supervised mode asks before editing again with newer agy versions.
- Quick chat uses the model you pick in it, even in a project with a default combo.
- Cursor and Grok no longer open sign-in pages on their own when a saved sign-in expires.
- Long chats no longer jump while you scroll, whether loading earlier messages or moving through the middle.
- The pointer no longer sticks as a text cursor, and you can select text across a whole finished reply.
- A new chat's first message shows up the moment you send it, and a finished reply no longer stays hidden until you switch chats.
- Deleting or archiving a chat at an awkward moment no longer brings it back or leaves a half-made worktree, and long forwarded chats keep their handover.
- Provider fixes: Codex rewind, DeepSeek Harness profiles, Pi tool approvals, OpenCode mode switches, and a resumed Codex chat with sub-agents turned off.

### Refinements

- A calmer window: the sidebar is a floating tray, the top bar keeps only what you use daily (click the +/− numbers or press ⌘D for the changes), and Settings is reorganized into fewer, clearer pages.
- Much lighter on your Mac: a chat waiting on the model uses about a seventh of the CPU it did, animations stop when Tivano is in the background, floating panels stream without stalling (#56), and archiving a chat is instant.
- Codex background tasks download under 1 MB per run instead of 35–65 MB.
- Settings › Storage frees up space in one click and finds archived chats; MCP, remote MCP, local control and code hosts now live together in Settings › Connections, with servers shown as compact chips.
- A request can send out up to 5 rounds of sub-agents, failed rounds don't count, and when the concurrency limit holds tasks back the chat says so. The reviewer can read your code, so it raises fewer false alarms.
- Replies are easier to read: tables wrap to fit, and turns, lines and lists have more breathing room.
- Smaller things: the right-click menu has a single Copy, the first-launch page offers Work in a project or Just chat, accent colors are 12 named colors, the sidebar no longer shows an archive button on hover, and Antigravity tells you when it is retrying.
- Retired: Performance Mode and Clearer glass (their lighter look is now the Texture theme), Concise AI replies, the "Notify when a turn finishes" switch (it now always notifies), commit message instructions, and handing out keepsakes (ones you already have stay lit).

### 简体中文

### 新功能

- 子代理全面改版。Hydra、组合和 Chimera 合并为三种模式：同模型子代理、模型搭配和自适应子代理，统一在「设置 › 子代理与组合」里配置。
- 自适应子代理改用角色。内置侦察、实现、评审、设计、调研、文案六个角色，也可以自己写：起个名字、写段提示词、选个模型。自适应子代理正式脱离 Alpha，打开「自动派发」后不用每次确认。
- 悬浮面板可以不打扰你。可选单个面板、独立面板或关闭；关闭时，正在工作的子代理在对话末尾显示为一个小胶囊。关掉面板也不会再停掉子代理。
- 独立审查可以用 Grok、Pi 或 Antigravity，不再只限 Codex 和 Claude；审查结束后折叠成一张卡片，列出采纳和驳回的意见。后台模型（标题、输入建议、提交信息）也可以选 Grok 或 Pi。
- 天气窗取代晴天窗。舷窗是对话列表上方的一幅墨线小景：有对话等你时起风，完成时出太阳，失败时下雨，天色随时间变化。落地窗让天气铺满整个窗口，也可以关闭。
- 词元用量页。「设置 › 词元用量」显示近 7、30、90 天或一年用了多少 token、大概花了多少钱、花在哪些工具和模型上，数据在本地读取自配套应用 Token Taken。
- 新主题「创作」：纸白实色界面、衬线字体、手绘图标；另有液态玻璃和新的质感主题。
- 应用图标跟随主题，程序坞、访达和启动台里都会变；也可以固定一款。
- 支持 macOS 15 Sequoia。液态玻璃仍需 macOS 26，更早的系统使用质感或创作主题。
- 新增四种语言：繁体中文、日语、韩语、法语。
- 工作区「自动」（新默认）：平时直接改项目文件夹，同一仓库已有别的对话在跑时才自动开独立 worktree。
- 用 @ 选的文件在输入框里显示为标签。
- 每次更新后都能看到更新内容（包括静默更新），在「设置 › 版本」里。
- 模型分组。「设置 › 模型」可以把模型分组，模型选择器也按组显示；新对话和快速对话也能直接用模型搭配开始。

### 问题修复

- 多个 Claude 账号保持登录，也总能顺利移除；移除了 CSWAP 导入。
- Antigravity 对话失败大幅减少：登录慢、网络短暂波动或 agy 自身重试不再让一轮对话报错；新版 agy 下，「需确认」模式在改文件前会重新征求确认。
- 快速对话会用你在里面选的模型，即使项目设了默认模型搭配。
- Cursor 和 Grok 登录过期时不再自己弹出登录页。
- 长对话滚动不再跳动，无论是加载更早的消息还是在中间来回翻。
- 鼠标指针不再卡成文字光标；一轮完成的回复可以整段选中。
- 新对话的第一条消息发出即显示；完成的回复不再要切换对话才出现。
- 在不凑巧的时刻删除或归档对话，不会再让它复活或留下半成品 worktree；转交到其他服务商的长对话也不再丢失交接状态。
- 服务商修复：Codex 回退、DeepSeek Harness 配置、Pi 工具审批、OpenCode 模式切换，以及关闭子代理后恢复的 Codex 对话。### 优化改进

### 优化改进

- 界面更清爽：侧栏变成悬浮托盘，顶栏只留常用按钮（点 +/− 数字或按 ⌘D 查看改动），设置页重新整理，页数更少、更好找。
- 更省资源：等待模型回复时 CPU 占用降到原来的约七分之一，Tivano 在后台时动画全部暂停，悬浮面板快速输出不再卡顿（#56），归档对话即点即走。
- Codex 后台任务每次下载不到 1 MB，原来要 35–65 MB。
- 「设置 › 存储空间」一键清理空间、搜索已归档对话；MCP、远程 MCP、本地控制和代码托管合并到「设置 › 连接」，服务器收成紧凑的标签。
- 一次请求最多可派 5 轮子代理，全部失败的轮次不计数；并发达到上限时对话里会说明。审查模型可以读代码，误报更少。
- 回复更好读：表格自动换行适应宽度，段落、行距和列表更舒展。
- 一些小改动：右键菜单只保留一个「复制」；首次启动可选「在项目里工作」或「直接对话」；强调色精简为 12 种有名字的颜色；侧栏悬停时不再出现归档按钮；Antigravity 重试时会提示。
- 移除：性能模式和「更通透的玻璃」（轻量的外观现在是质感主题）、简洁 AI 回复、「本轮完成时通知」开关（现在始终通知）、提交信息指引、信物发放（已点亮的保持不变）。

### Thanks

- No outside contributors.

## [3.0.0-preview.91] - 2026-11-20

### English

### Bug fixes

- A wallpaper in the Texture theme keeps the Texture look: it sits on Texture's frosted desktop under a light veil instead of switching to Liquid Glass, the window is never clearer than Texture without a wallpaper, and the picture stays partly visible even at the clearest transparency setting.
- A finished reply no longer stays blank under its "Worked for" line until you switch chats and back: a reply whose space was measured empty while its turn folded now notices it and lays itself out again on its own.
- Antigravity chats in Supervised mode ask before editing again: Antigravity CLI 1.5.7 and later start a session with no saved mode in Auto, which approves workspace edits on its own, so Tivano now pins Supervised chats to Antigravity's Default mode for that session only, without changing your Antigravity settings.

### 简体中文

### 问题修复

- 质感主题下设置壁纸后保留质感效果：壁纸铺在质感的磨砂桌面之上，并覆盖一层淡淡的面纱，不再变成液态玻璃效果；窗口不会比没有壁纸的质感主题更透，透明度调到最低时也仍能看到部分壁纸。
- 回复完成后，「已工作」下方不再一直空白、要切到别的对话再切回来才显示：回合折叠时如果回复的高度被量成了空，回复会自己发现并重新排版显示。
- 「需确认」模式下的 Antigravity 对话恢复为编辑前先征求同意：Antigravity CLI 1.5.7 起，未保存模式的会话会以 Auto 启动并自动批准工作区内的编辑，Tivano 现在把「需确认」模式的对话固定为 Antigravity 的 Default 模式，只作用于本次会话，不改动你的 Antigravity 设置。

## [3.0.0-preview.87] - 2026-11-20

### English

### Bug fixes

- Multiple Claude accounts stay signed in and can always be removed: adding or re-signing an account now runs the official `claude auth login` directly in its isolated `CLAUDE_CONFIG_DIR` instead of copying Keychain items across profiles, keeps standard proxy variables aligned with the default profile, releases idle sessions before running `claude auth logout` on removal (with a local-only escape hatch if macOS Keychain denies deletion), keeps saved chat history without blocking removal, and removes CSWAP import.
- Quick chat (the global shortcut panel) can change its model again: a model you pick there now wins over the project's default combo, and the whole Open in Tivano button responds, on the first click, bringing the main window up at once.
- The text cursor no longer lingers over buttons after you select text in a reply: the top bar (including More and Settings), floating panels, the command palette, composer cards, popover menus, copy buttons and the terminal tab bar now show the arrow, and reply text scrolled under the top bar no longer turns the pointer into a text cursor.

### Refinements

- Buttons in Settings share one size: actions in rows, card and section headers, and popover footers now stand as tall as the pickers beside them, a smaller size is kept only for actions on secondary lines such as plan-limit errors and banked resets, the add-account button is a round icon button, and destructive actions such as Revoke access turn red when you point at them.
- The independent review card now opens in place: the card grows to list each finding (accepted or rejected, click one for its full text), the reviewer's own findings, the steps and the edited files, while the lead's closing summary stays visible below it whether the card is open or not.
- Sub-agents get more room on big jobs: a request can send out up to 5 rounds of sub-agents instead of 3, a round in which every sub-agent failed or was stopped without landing anything no longer counts (up to twice per request), and a message you send yourself, including Continue, starts the count over even while sub-agents are still working. Automatic continues and retries do not.

### 简体中文

### 问题修复

- 修复多 Claude 账号容易掉登录和删不掉的问题：新增或重新登录账号时直接在独立 `CLAUDE_CONFIG_DIR` 中调用官方 `claude auth login`，不再跨目录复制或代写钥匙串凭证；保留标准代理环境变量以与默认账号保持一致；移除账号前自动释放空闲会话并调用官方 `claude auth logout`，保留历史聊天记录不再硬拦截删除（钥匙串被拒时提供仅从 Tivano 移除的兜底选项），并移除了 CSWAP 导入功能。
- 快捷键呼出的快捷对话可以正常换模型了：在这里选的模型优先于项目的默认组合；「在 Tivano 中打开」整个按钮都能点、第一下就生效，主窗口会立即出现。
- 在回复里选中文字后，按钮上不再残留文本光标：顶栏（包括「更多」和设置）、浮动面板、命令面板、输入框上方的卡片、弹出菜单、复制按钮和终端标签栏都显示箭头，滚到顶栏下方的回复文字也不会再把指针变成文本光标。

### 优化改进

- 设置里的按钮统一为同一尺寸：行内、卡片和区块标题上、弹窗底部的操作按钮都与旁边的选择器等高；只有额度报错、重置次数这类次要小字行里的操作保留较小尺寸；添加账号改为圆形图标按钮；「撤销授权」等危险操作在指针移上去时变红。
- 独立审查卡现在就地展开：卡片本身变长，列出每条审查发现（采纳或驳回，点一条看全文）、审查原文、过程和改动文件；主代理最后的总结始终显示在卡片下方，展开与否都看得到。
- 大任务里子代理的轮数更宽裕：每个请求最多可派 5 轮子代理（原为 3 轮）；一轮里所有子代理都失败或被中止且没有落地改动时，这一轮不计数（每个请求最多 2 次）；你亲自发出的消息（包括点「继续」）会重新计数，即使子代理仍在工作。自动续接和自动重试不会重新计数。

## [3.0.0-preview.77] - 2026-11-19

### English

### New features

- A file picked from the composer's @ suggestions now shows as an inline chip with its icon and name (full path on hover); Backspace and undo remove a chip whole, copying gives @path, and pasting @path of a project file makes a chip again. The message you send still contains @path.
- A finished Hydra independent review folds into one card showing the reviewer, how many findings were accepted or rejected, the diff size and the duration; open it to see the full review turn.
- Sub-agent tasks held back by the concurrency limit are now announced in the chat ("Sub-agent limit reached") with how many are waiting and where to change the limit, instead of looking lost.
- Hydra's review models can now be Grok, Pi or Antigravity besides Codex and Claude, and background models (titles, prompt suggestions, commit messages) can be set to Grok or Pi. Automatic still picks Claude or Codex; an unset model uses the CLI's own default.

### Bug fixes

- Scrolling through the middle of a long chat no longer jumps a few lines now and then: messages above the screen keep their height when they come back into view (tables, edited-file cards, expanded code blocks and step lists, image previews), and if one still changes size the reading place is held where it was.
- The app icon you choose in Settings › Appearance now also shows in Stage Manager, Finder, Launchpad and the Dock while Tivano is not running, not only in the running Dock tile, when Tivano is installed in Applications (or ~/Applications).
- A reply that ends by sending out sub-agents no longer shows as a blank gap when its turn folds into "Worked for …"; the text is drawn as soon as it is on screen.
- Memory pressure releases hidden chats and caches again with automatic shelving off (the default); turning shelving off had also switched the memory warning handling off.
- When the lead is still replying, a skipped Chimera casting or a sub-agent that cannot start no longer stops the reply mid-stream, and the note to the lead is sent as its own message after the reply instead of appearing in your queue as if you had written it.
- API keys kept in the old settings store by Tivano 2.x are read again after updating and moved into the Keychain, without overwriting a key you change at the same moment.
- Reopening a long chat (more than six turns) that was forwarded to another provider keeps its handover state; it used to be lost on the next save.
- Deleting a chat while its history was still loading can no longer write the chat back to disk.
- Archiving a chat while its worktree is being created stops the creation and removes the half-made copy and branch; restoring the chat asks for a new worktree instead of running in the project folder.
- Archived chats filtered by a project return to All projects once that project has no archived chats left, instead of showing an empty list.
- Links in replies follow the Creation theme's serif font after switching themes.
- The Token usage page stops animating while Settings or Voice covers it, and clears its charts when Token Taken is removed, including after Refresh.

### Refinements

- Settings › Sub-agent control is now called Sub-agents & Combos, in every language and in every hint that points to it.
- The first-launch page is simpler: instead of the app icon and a full provider list, it offers two ways to start, Work in a project or Just chat, with ready providers folded into one line you can expand. Without any provider it lists what to install, and Start a chat waits until one is ready.
- Liquid Glass now starts on a firmer backdrop (85% instead of 50%), so the desktop shows through less. A backdrop you set yourself in Settings › Appearance is kept, and Texture and Creation are unchanged.
- The reasoning effort choice in Settings › Model selection › Add a model uses the same pop-up as the rest of Settings instead of a system menu.
- Traditional Chinese, Japanese, Korean and French now cover every 3.0 string, including the porthole weather window, adaptive sub-agent roles and the first-launch page.

### 简体中文

### 新功能

- 在输入框用 @ 选中的文件，现在显示为带图标和文件名的内联标签（悬停显示完整路径）；退格和撤销会整体删除标签，复制得到 @路径，粘贴项目文件的 @路径 会重新变成标签。发送的消息中仍是 @路径。
- Hydra 独立审查结束后折叠成一张卡片，显示审查模型、采纳与驳回的条数、改动大小和用时；展开可查看完整的审查过程。
- 因并发上限而排队的子代理任务，现在会在对话中提示「已达子代理上限」，并显示排队数量和调整上限的位置，不再像是丢失了。
- Hydra 审查模型除 Codex 和 Claude 外，现在也可以选 Grok、Pi 或 Antigravity；后台模型（标题、输入预测、提交信息）可以手动选 Grok 或 Pi。「自动」仍只使用 Claude 或 Codex；未指定模型时使用对应 CLI 的默认模型。

### 问题修复

- 在长对话中间上下滑动时，画面不再偶尔突然跳动几行：滑出屏幕再回来的消息保持原有高度（表格、文件改动卡片、已展开的代码块和步骤列表、图片预览），即使上方内容仍有高度变化，当前阅读位置也会保持不动。
- 在「设置 › 外观」中选择的 App 图标，现在也会显示在台前调度、访达、启动台以及 Tivano 未运行时的 Dock 中，不再只有运行时的 Dock 图标跟着变（Tivano 需安装在「应用程序」或 ~/Applications 中）。
- 以派出子代理结尾的回复，在本轮折叠成「已工作…」时不再显示成一片空白，文字出现在屏幕上即会绘制。
- 关闭自动搁置（默认设置）时，内存紧张会重新释放隐藏的对话和缓存；之前关闭搁置时会把内存告警的处理一并关掉。
- 主代理还在回复时，跳过 Chimera 选角或子代理无法启动，不再打断正在输出的回复；给主代理的说明会在回复结束后作为单独一条发出，不再以你的名义出现在跟进队列里。
- Tivano 2.x 保存在旧设置里的 API Key，更新后能重新读到并迁入钥匙串，不会覆盖你同时修改的 Key。
- 重新打开转交给其他服务商、且超过六轮的长对话时，交接状态不再在下次保存时丢失。
- 对话历史还在加载时删除该对话，不会再把它写回磁盘。
- 在 worktree 创建过程中归档对话，会停止创建并移除做了一半的副本和分支；恢复对话后会提示重新创建 worktree，不会直接在项目目录里运行。
- 已归档对话按项目筛选后，该项目的归档清空时会回到「所有项目」，不再停在空列表。
- 切换主题后，回复中链接所在段落会跟随创作主题的衬线字体。
- 词元用量页被设置或语音界面遮住时不再空转动画；移除 Token Taken 后（包括点「刷新」后）会清空图表。

### 优化改进

- 「设置 › 子代理控制」更名为「子代理与组合」（英文 Sub-agents & Combos，其他语言同步），各处提示中的入口名称同步更新。
- 首次启动的页面更简洁：去掉 App 图标和完整的服务商列表，改为「在项目里工作」和「直接对话」两种开始方式，已就绪的服务商收成一行，可展开查看。还没有服务商时会列出可安装的选项，「开始对话」在至少一个服务商就绪后才可用。
- 液态玻璃主题的默认背景更实（不透明度由 50% 提高到 85%），桌面透出更少。在「设置 › 外观」中自己调过的背景透明度保持不变，质感和创作主题不受影响。
- 「设置 › 模型选择 › 添加模型」中的推理强度选择改用与设置其他地方一致的弹出面板，不再是系统菜单。
- 繁体中文、日语、韩语和法语补齐了 3.0 的全部文案，包括舷窗天气、自适应子代理角色和首次启动页。

## [3.0.0-preview.60] - 2026-11-18

### English

### Refinements

- The top bar is simpler: the Open in, Scripts and Changes (±) buttons are gone, and the branch actions share one capsule with the terminal. Click the +/− numbers to show the thread's changes; the panel now opens right below them (⌘D too) instead of over the composer.

### Bug fixes

- Expanding or collapsing a running turn's work card no longer flashes blank, slides rows under the composer or restarts its progress wave; it opens and closes instantly, like a finished turn's card.
- An Antigravity tool step without a usable name no longer shows a bare "Used" row: the name is taken from agy's tool info when the step's own name is empty, and a step with no name at all reads "Used tool".
- Text selection in chat now works across a finished turn's replies: the replies before and after its folded tool steps can be drag-selected in one go, and selecting new text clears the previous selection instead of leaving it behind in gray.
- The mouse pointer is calmer: in replies the text cursor appears only over the words themselves (links show the hand, empty space the arrow), and buttons, option rows and menus in popovers, question cards and the diff no longer show a text cursor.

### 简体中文

### 优化改进

- 顶栏更简洁：去掉「打开方式」「脚本」和「改动（±）」按钮，分支操作与终端合为一个胶囊。点击 +/− 数字查看本会话的改动，面板改为在数字正下方弹出（⌘D 同样），不再盖在输入框上。

### 问题修复

- 运行中的工作卡展开或收起时，不再闪一下空白、把行露到输入框下方或让进度波纹重新开始；它和已完成的卡一样直接展开、收起。
- Antigravity 中没有可用名称的工具步骤不再只显示「已用」：步骤名称为空时改从 agy 的工具信息中取名，完全没有名称时显示「已用工具」。
- 对话中的文字选择现在可以跨越已完成回合的多段回复：折叠的工具步骤前后的回复可以一次拖选，选中新文字时也会清除上一处选区，不再留下一块灰色。
- 鼠标指针更安静：回复里只有指在文字本身上才出现文本光标（链接是手形，空白处是箭头），弹窗、提问卡片和 diff 里的按钮、选项和菜单不再显示文本光标。

## [3.0.0-preview.55] - 2026-11-18

### English

### Bug fixes

- Antigravity chats and sub-agents fail less on Tivano's side: a slow agy sign-in at launch gets 90 seconds instead of 30 and no longer shows a wrong "Is agy signed in?" message; models are passed as agy's full ids (such as gemini-4-carbon-high), so a brief network hiccup at launch no longer ends in "invalid model selection"; Tivano no longer retries on top of agy's own retries when the server has no capacity; and a turn that worked is no longer marked failed because of an earlier turn's error.
- A retried sub-agent keeps its real start time, so its reported duration is right, and a failed sub-agent no longer keeps showing "Thinking for N min".

### Refinements

- Sub-agent model pickers show just the model and effort, so the model name is no longer cut off behind the provider name; the provider icon stays, hovering shows the provider, and the menu is unchanged.
- When Antigravity's agy retries a model request that failed or got no answer, the chat now says so (for example "no response for 5 minutes; agy is retrying, attempt 2") instead of sitting silently; nothing about the retry itself changes.
- With floating panels Off, or after closing a sub-agent's panel, a sub-agent still at work shows as a pill at the end of the conversation ("Walter is working", or how many are working); clicking it opens its panel. Closing a working sub-agent's panel no longer asks whether to stop it: the panel folds away and the sub-agent keeps working.
- In Settings › Models, the All view's model chips can now be dragged: drop one on another chip to reorder it or place it in that group, in a group's empty space to move it to the end, or on a group in the left list.
- A provider's model list in Settings › Model selection has fewer lines: route headings such as DeepSeek account or API key are set apart by space instead of dividers, and the remaining dividers are inset evenly on both sides instead of running to the card's right edge.

### 简体中文

### 问题修复

- Antigravity 对话和子代理由 Tivano 引起的失败更少：agy 启动时登录较慢可等待 90 秒（原为 30 秒），不再误报“agy 是否已登录”；模型按 agy 的完整 ID 传递（如 gemini-4-carbon-high），启动时网络短暂波动不再导致“invalid model selection”；服务器容量不足时 Tivano 不再在 agy 自身重试之外重复重试；正常完成的回合不再因之前回合的错误被标记为失败。
- 子代理重试后保留真实开始时间，耗时统计正确；失败的子代理不再一直显示“已思考 N 分钟”。

### 优化改进

- 子代理的模型选择按钮只显示模型和推理强度，模型名不再被服务商名称挤到截断；服务商图标保留，悬停仍可看到服务商，点开的菜单不变。
- Antigravity 的 agy 重试失败或无回应的模型请求时，对话中会显示说明（例如“5 分钟没有回应，agy 正在重试，第 2 次”），不再静默等待；重试行为本身不变。
- 浮窗布局设为“关闭”时，或关闭子代理面板后，仍在工作的子代理会以胶囊形式显示在对话流末尾（「Walter 正在工作」或正在工作的数量），点击即可打开其面板。关闭正在工作的子代理面板不再询问是否停止：面板直接收起，子代理继续工作。
- “设置 › 模型”的“全部”视图中，模型胶囊现在可以拖动：拖到另一个胶囊上可调整顺序或放入其所在分组，拖到分组空白处移到末尾，拖到左侧分组卡片上移入该分组。
- “设置 › 模型选择”中服务商的模型列表线条更少：“DeepSeek 账号”“API 密钥”等接入方式小标题改用留白分隔，不再上下加线；其余分隔线左右等距缩进，不再一直延伸到卡片右边缘。

## [3.0.0-preview.46] - 2026-11-18

### English

### New features

- Token usage has its own page in Settings, right below Storage. One sentence sums up how many tokens you used in the last 7, 30 or 90 days or the last year and roughly what they cost, with a trend line, a share bar by tool or model, and the token breakdown folded away. It reads from the companion app Token Taken, which you can now get from the page.
- Adaptive sub-agents now work with identities instead of model strengths. Six built-in identities (Scout, Builder, Reviewer, Designer, Researcher, Writer) are ready to use, and you can write your own with a name, a short prompt and a model. The lead picks an identity for each role and the identity's prompt goes to that sub-agent. A model left on Follow the lead uses the lead's own model, so you no longer pick one for every role.
- A new Auto-dispatch switch, in Settings › Sub-agents and under Adaptive sub-agents in the model menu, sends sub-agents out as soon as the lead picks them. It is off by default, so you still confirm each team first.
- Settings › Floating panel layout gains Off, which keeps sub-agents running without opening floating panels automatically, shows a small running indicator in the chat's top bar, and lets a sidebar helper row open its panel.

### Bug fixes

- Tivano no longer opens Cursor or Grok sign-in pages on its own when their saved sign-in has expired, for example while loading the model list at launch. A chat on them now says to sign in from Settings › Provider management instead.
- A floating sub-agent panel streaming quickly does less layout work: the working card no longer forces the panel wider than it is, the panel uses the main chat's cheaper top fade, and its stream updates are paced, addressing the sustained CPU use and stalls reported in #56.
- After archiving a chat, the chat Tivano switches to no longer shows an empty message bubble above its turn summary.
- At night, a finished task no longer puts the sun next to the moon in the sidebar porthole: the moon turns full, with a soft cool glow and slightly brighter stars.

### Refinements

- Model strengths you wrote earlier become your own identities, with their text kept as the prompt and the same models, order and on/off state.
- Settings copy is clearer throughout: labels now say what their control does (Interrupt and send, Revoke access, Blur, Working directory), archived chats are no longer called threads, and help text points to the right page and button.
- A running chat uses far less CPU while it waits on the model: the working title's breathing now runs in Core Animation instead of redrawing the window eight to twelve times a second, which cut a quiet running chat from about 30% of a core to about 4% in our measurements, with the same look. Floating panels also stream at a calmer pace when they are not the chat you are in.
- Archiving a chat now moves to the next one without the brief pause: the next chat is kept ready in the background and showing it no longer redraws the whole conversation, cutting the main-thread stall after the switch from about 200 ms to about 50 ms in our measurements.
- Settings › Credits is shorter: the Droppy Code attribution and the license sit in one row, and the projects Tivano builds on are a compact list with one line each, now including Synara.
- Keepsakes are a single card without the branch, and still open into the large view. From 3.0 they are no longer given or lit: a keepsake lit earlier stays lit and flips as before; everyone else sees the manuscript edition.

### 简体中文

### 新功能

- 设置里新增「词元用量」页，位于「存储空间」下方。一句话告诉你近 7 天、30 天、90 天或一年用了多少 tokens、大约花了多少钱，配一条趋势线和按工具或模型的占比条，token 构成默认折叠。数据来自配套应用 Token Taken，未安装时可直接从这里获取。
- 自适应子代理改为按「角色」分工，取代原来的模型特长。内置侦察、实现、评审、设计、调研、文案六个角色，开箱即用；也可以自定义角色，只需名称、一小段提示词和模型。主代理为每部分工作挑选角色，角色的提示词会交给对应的子代理。模型设为「跟随主代理」时直接用主代理的模型，不用再逐个挑选。
- 新增「自动派发」开关，位于设置 › 子代理，以及模型菜单中的「自适应子代理」下方。打开后主代理选好角色和模型就直接派出子代理；默认关闭，仍由你确认后再派出。
- 设置 › 悬浮面板排布新增「关闭」：不会自动打开悬浮面板，子代理仍会继续运行；对话顶栏显示小巧的运行指示，点击侧栏中的子代理行即可打开其面板。

### 问题修复

- Cursor 或 Grok 的登录过期时，Tivano 不会再自己弹出登录网页（例如启动时加载模型列表）。在对应对话里会提示你到 “设置 › 服务商配置”中登录。
- 悬浮子代理面板快速流式输出时布局开销更低：工作卡片不再把面板撑得比实际更宽，面板改用主对话更轻量的顶部渐隐，流式更新也做了节流，针对 #56 报告的持续高 CPU 占用与界面卡顿。
- 归档对话后自动切换到的对话，不会再在回合摘要上方显示一个空白的消息气泡。
- 夜里任务完成时，侧栏舷窗不再出现太阳与月亮同框：改为月亮变圆，带一圈柔和的冷色月光，星星也稍亮一些。

### 优化改进

- 之前写的模型特长会自动变成「自定义角色」，原文作为提示词，模型、顺序和开关状态都保持不变。
- 设置页文案全面梳理：「服务商管理」改名「服务商配置」，「模型」改名「模型选择」；子代理的「身份」统一称「角色」，主代理与子代理的模型组合统一称「模型搭配」；按钮和说明改为直接说明作用（如「打断并立即发送」「撤销授权」「工作目录」），术语前后一致，提示指向正确的页面和按钮。
- 对话运行中、等待模型时的 CPU 占用大幅降低：工作标题的呼吸效果改由 Core Animation 驱动，不再每秒让整个窗口重绘 8–12 次；在我们的测量中，静默运行的对话从约 30% 的单核占用降到约 4%，观感不变。不是当前对话的悬浮面板，流式更新的节奏也更平缓。
- 归档对话后切换到下一个对话不再顿一下：下一个对话会提前在后台准备好，显示时也不再重绘整段对话；在我们的测量中，切换后的主线程卡顿从约 200 ms 降到约 50 ms。
- 设置 › 致谢更精简：Droppy Code 署名与许可证合为一行，所依赖的项目改为每项一行的紧凑列表，并补上 Synara。
- 信物改为一张卡片，去掉树枝，点开仍可查看大图。自 3.0 起不再发放和点亮：之前点亮过的保持点亮、仍可翻面，其他人看到的是手稿版。

## [3.0.0-preview.36] - 2026-11-17

### English

### New features

- The small weather window above the thread list is back. Settings › Appearance › Weather window now offers Porthole, Full window or Off. The Porthole is a quiet ink scene that fades into the sidebar: the sky follows the time of day, wind blows while a chat waits on you, the sun comes out when a turn finishes and it rains when one fails. It works in the Liquid Glass and Texture themes, cannot be clicked, and pauses whenever it is out of view. Porthole is the default for anyone who never changed this setting; each option is shown as a small picture of the window so the choice is clear, and a sub-agent waiting on your approval or answer also brings the wind.

### Bug fixes

- The model chip under the message box shows the full name of the selected sub-agent preset; short names such as two Chinese characters no longer collapse to "…".

### 简体中文

### 新功能

- 对话列表上方的天气小窗回来了。设置 › 外观 › 天气窗口现在可选舷窗、落地窗或关闭。舷窗是一幅融入侧栏的墨线小景：天色随时间变化，有对话等你回复时起风，回合完成时出太阳，失败时下雨。在液态玻璃和质感主题下可用，不可点击，看不到时自动暂停。没改过这项设置的用户默认使用舷窗；三个选项都配有窗口缩略图，一眼就能看出区别。子代理等你审批或回答时，同样会起风。

### 问题修复

- 输入框下方的模型按钮会完整显示所选子代理预设的名称，两个汉字这类短名称不再只显示成“…”。

## [3.0.0-preview.32] - 2026-11-17

### English

### Refinements

- Tables in replies wrap long cells to fit the chat width instead of stretching sideways, so narrow chats (for example beside Hydra cards) need far less horizontal scrolling; only a table with too many columns to fit still scrolls.
- Less overhead in everyday work: DeepSeek, Meta and Z.ai replies and remote MCP responses are read in chunks instead of byte by byte, the Hydra recovery check no longer opens chats whose work is all merged, reverting a turn looks up only its own files instead of listing the whole repository, a chat's activity no longer rebuilds the whole library index, and agent CLIs are asked for their version and model list once instead of twice at launch.
- Tivano does less work in the background: animations, timers and glass effects pause while the app is inactive, minimized or out of view, and resume where they were when you come back. Streaming replies add only the new text to the paragraph being written, the timeline outline finds your place without rescanning, and the snapshot taken after each command reuses the file changes macOS already reports.
- With the old Performance Mode retired, the sidebar magnifier and the shadow under the settings icon rail now work for everyone who had it turned on.
- Hydra's independent review gives fewer false alarms: the reviewer may now read the project's code to check callers and declarations, and it no longer flags work as missing or unverified just because it cannot see the lead's replies, builds or files outside Git. Review statistics count findings and accepted fixes more accurately.
- The app icon is refined for Liquid Glass and Creation: the Liquid Glass icon's sky is a clearer blue at the top so the doll's head stands apart from it, and a stray ink line at the hem of the Creation icon is gone.
- Settings › Connections is far more compact: connected servers stay on top, and every other server appears as a small chip you can filter by category. Click a chip to see what it does and connect; tool names stay hidden until you ask for them, and adding a custom server is the last chip.
- The Concise AI replies setting is gone. Tivano no longer adds its own reply-style guidance to Claude Code, Codex, Copilot, OMP and other agents, which manage that themselves; the guidance is now a fixed part of Tivano's own harness for DeepSeek, Meta and Z.ai.
- The default model for new chats in Settings › Conversation, and the model picker in Quick Chat, can now pick a sub-agent preset, so new chats start with that preset's lead model and sub-agents. If the preset is deleted, new chats go back to Last selection; if its provider is unavailable, they use Last selection until it is back.
- Codex background work uses far less network data: thread titles, prompt predictions, commit messages, Hydra reviews, and model, usage and reset-credit checks start Codex without plugins, apps or telemetry, so each run downloads under 1 MB instead of 35–65 MB of plugin catalog, and finishes faster. Regular Codex chats keep your plugins.
- Settings › Storage is reorganized around what you come there to do: one total with a single Free up button for files that come back on their own (old diagnostic reports, obsolete updates, and dependencies and build output in idle worktrees), a search box with your latest archived chats, and a worktree summary with a button that opens a new chat prefilled with a review prompt and a list of your worktrees, so an agent can suggest which are safe to delete. It is not sent until you send it. The full archive, the per-worktree list and the diagnostics controls are one click away, and the page no longer slows down while other chats are working.
- Archiving a chat feels instant: its row leaves the sidebar right away, and the next chat opens just after instead of holding the sidebar back while it loads. A chat with many sub-agents archives with them in one step.

### Bug fixes

- In Today's focus, thread titles show more before truncating: the row now reserves only the width its project or task tag actually takes, not a fixed maximum.
- The model and effort popover above the composer no longer slides sideways when you pick another sub-agent preset, and the preset name in the chip no longer briefly shrinks to an ellipsis.
- The mouse pointer no longer gets stuck as the text cursor across the whole window, including the sidebar and toolbar, after passing over a link in a message.
- Sub-agent mode cards in the model and effort popover select on a click anywhere in the card, including its edges, instead of only on the title and description text.
- A finished reply no longer sometimes stays hidden under the turn's Worked for summary until you switch to another chat and back.
- A Codex chat that had sub-agents turned off no longer keeps following the earlier sub-agent instructions after it is resumed.

### 简体中文

### 优化改进

- 回复中的表格会按对话宽度自动换行，不再整体横向撑开；对话变窄时（例如旁边有 Hydra 卡片）基本不用左右滚动，只有列数多到放不下的表格才保留横向滚动。
- 日常开销更低：DeepSeek、Meta 和 Z.ai 的回复以及远程 MCP 响应改为成块读取，不再逐字节处理；Hydra 恢复检查不再打开工作已全部合并的对话；撤销一轮时只查这一轮涉及的文件，不再列出整个仓库；对话有活动时不再重建整个库的索引；启动时向各 agent CLI 查询版本和模型列表各只查一次，不再两次。
- Tivano 在后台做的事更少：应用未激活、最小化或界面不可见时，动画、计时器和玻璃效果会暂停，回来后从原处继续。流式回复只往正在写的段落追加新文字，时间线大纲不再每次重新扫描就能定位，每条命令结束后的快照直接复用 macOS 已报告的文件变化。
- 旧的性能模式已退役，之前开过它的用户现在也能用侧栏放大效果，设置图标栏下的阴影也恢复了。
- Hydra 独立审查误报更少：审查者现在可以只读查看项目代码，核对调用方和声明；也不会再因为看不到主智能体的回复、构建或 Git 之外的文件，就把工作报成缺失或未验证。审查统计对问题数和采纳数的计数更准确。
- 应用图标细修：液态玻璃图标顶部改为更清澈的晴空蓝，娃娃的头不再和背景融在一起；创作图标去掉了裙摆下沿多出的一笔墨线。
- 设置 › 连接页面大幅精简：已连接的服务保留在顶部，其余服务改为可按分类筛选的小标签，点开即可查看说明并连接；工具名默认隐藏，需要时再展开，添加自定义服务器也收进最后一个标签。
- 移除「简洁 AI 回复」设置。Tivano 不再向 Claude Code、Codex、Copilot、OMP 等自带管理的 Agent 额外注入回复风格指引；这套指引改为 Tivano 自有 harness（DeepSeek、Meta、Z.ai）的固定部分。
- 设置 › 对话中的新对话默认模型，以及 Quick Chat 的模型选择，现在都可以选子代理预设，新对话直接以该预设的主模型和子代理开始。预设被删除后改回「上一次选择」；预设的 provider 不可用时暂时使用「上一次选择」，恢复后自动生效。
- Codex 后台任务大幅节省网络流量：生成对话标题、预测下一句、写提交信息、Hydra 审查，以及读取模型、用量和重置额度时，启动 Codex 不再加载插件、apps 和遥测，单次下载从 35–65 MB 的插件目录降到 1 MB 以内，也更快完成。正常的 Codex 对话仍保留你的插件。
- 设置 › 存储按用途重新组织：顶部是总占用和一个「释放空间」按钮，只清理会自动重新生成的文件（旧诊断报告、过期更新包、闲置工作树里的依赖和构建产物）；中间是搜索框和最近归档的对话；工作树部分给出概况，并可一键新建一个预填好整理 prompt 和工作树清单的对话，让 AI 建议哪些可以安全删除，由你决定是否发送。完整归档列表、逐个工作树和诊断文件管理都收在下一层，其他对话运行时页面也不再卡顿。
- 归档对话更跟手：对话行立即从侧栏移走，下一个对话随后再打开，不再等它加载完侧栏才动。带多个子代理的对话会连同子代理一次归档。

### 问题修复

- 今日聚焦中的对话标题能显示更多内容：行尾只按项目或任务标签的实际宽度留位，不再固定预留最大宽度。
- 切换子代理预设时，输入框上方的模型与强度面板不再左右跳动，胶囊里的预设名也不再短暂缩成省略号。
- 鼠标经过消息里的链接后，指针不再卡在文字输入的竖杠形态，在侧栏和工具栏也能正常恢复。
- 模型与强度面板里的子代理模式卡片，点卡片任意位置（包括边缘）都能选中，不再只有标题和说明文字可点。
- 一轮结束后的回复不会再偶尔不显示，只剩「已工作」摘要、要切到别的对话再切回来才看得到。
- Codex 对话关闭子代理后再恢复，不会再沿用之前的子代理指令。

## [3.0.0-preview.10] - 2026-11-16

### English

### New features

- Tivano runs on macOS 15 Sequoia again. Below macOS 26 it uses the Texture theme, drawn without Liquid Glass, and Liquid Glass is unavailable in Settings › Appearance with a note that it needs macOS 26 or later; Creation works on both. On macOS 26 nothing changes.

### Bug fixes

- On a first launch with no earlier version recorded, What's new no longer labels an older version's notes as the current version's.

### 简体中文

### 新功能

- Tivano 重新支持 macOS 15 Sequoia。低于 macOS 26 时使用不依赖液态玻璃绘制的质感主题，「设置 › 外观」中的液态玻璃不可选，并提示需要 macOS 26 或更高版本；创作主题在两种系统上都可用。macOS 26 上没有变化。

### 问题修复

- 首次启动且没有记录过旧版本时，「新功能」不再把较早版本的说明标成当前版本。

## [3.0.0-preview.8] - 2026-11-16

### English

### New features

- After Tivano updates, including a silent automatic update, Settings › Version shows a one-time Updated to banner; View or close it and the Version information card keeps a What's new row that expands into the new features, fixes and refinements of every version since the last one you ran.

### Bug fixes

- The effort name above the slider (for example Medium) no longer disappears after switching a new chat from Preset sub-agents to Adaptive sub-agents.
- Scrolling up through a long chat with the trackpad no longer jumps while earlier messages load: the loaded page is compensated in the same layout pass, so the reading place stays under your fingers.

### Refinements

- Switching into or out of the Creation theme no longer freezes the window: the hitch drops from about half a second to about a tenth with several chats open, and the Dock icon follows a moment later instead of holding up the switch.
- A message's right-click menu now has one copy item: Copy copies the selected text, and when nothing is selected it reads Copy all and copies the whole message as Markdown. Copy message as markdown and Copy last code block are gone; code blocks keep their own copy button.
- Settings pages no longer show a search field in the top-right corner.
- The chat header's More controls (…) stay open or closed across chats: expanding them in one chat keeps them expanded when you switch, and collapsing them collapses them everywhere.
- Settings › Conversation has the Concise AI replies switch again, and a choice to turn it off made before 3.0 is kept.

### 简体中文

### 新功能

- Tivano 更新后（包括静默自动更新），「设置 › 版本」会显示一次「已更新到」横幅；点「查看」或关闭后，「版本信息」卡片保留一行「更新内容」，展开即可看到自上次运行的版本以来的新功能、问题修复和优化改进。

### 问题修复

- 新对话从「预设子代理」切换到「自适应子代理」后，滑块上方的强度名称（如「中」）不再消失。
- 用触控板在长对话中往上滑动时，加载更早的消息不再让页面跳动：新加载的内容在同一次布局中完成补偿，阅读位置跟手不变。

### 优化改进

- 切换到「创作」主题或从它切回时窗口不再卡住：开着多个对话时，卡顿从约半秒降到约十分之一秒；程序坞图标稍后跟着更新，不再拖慢切换。
- 消息右键菜单只保留一个复制项：选中内容时为「复制」，只复制选中部分；未选中时为「复制全文」，以 Markdown 复制整条消息。移除「以 Markdown 复制消息」和「复制最后一个代码块」，代码块自带的复制按钮保留。
- 设置各页面右上角不再显示搜索框。
- 对话顶部的「更多控制」（…）展开状态在各对话间保持一致：在一个对话里展开后切换对话仍保持展开，收起则全部收起。
- 「设置 › 对话」重新提供「简洁的 AI 回复」开关，在 3.0 之前关闭该选项的设置也会保留。

## [3.0.0-preview.1] - 2026-11-16

### English

### New features

- A new Creation theme (Settings › Appearance): solid near-white surfaces instead of Liquid Glass, New York and Songti SC serif type, and hand-drawn icons. Entering it selects Coral Red, which you can change; Transparency lets the desktop through a little or deepens the page tone. Coral Red is retuned closer to Claude's coral, slightly softer.
- Tokens now reads usage from Token Taken, a companion app, instead of TokenTracker. Settings › Connections detects Token Taken and opens it; without it installed, token usage is unavailable. Previously saved TokenTracker usage is no longer shown.
- Settings › Conversation › Workspace adds Auto (now the default): new chats edit your project folder directly when it is idle, and create an isolated Git worktree on first send when another chat is already active in that repository.
- Settings › Appearance › App language adds Traditional Chinese, Japanese, Korean and French.
- Settings › Appearance adds App icon: Match Theme (default) switches the Dock icon with the theme — a new Liquid Glass icon, the current green Texture icon, or a new engraved Creation icon — or pin any one of them.

### Bug fixes

- A new chat's first message appears as soon as it is sent instead of seconds later while many chats are busy: the bubble no longer waits for the library save, which takes it back and returns the text to the composer if the save fails, and a just-created chat no longer reads history it cannot have.

### Refinements

- Settings › Sub-agent control renames the two sub-agent panel rows to Floating panel content (Progress bar / Live steps) and Floating panel layout (Single panel / One per sub-agent), with live descriptions explaining what each option changes in the floating panel over the chat and that chat messages and the sidebar stay unchanged.
- Aligns UI wording and localizations across Settings, chat, revert prompts, voice and provider/MCP error messages with current settings pages and runtime behavior.
- Weather window in the Liquid Glass theme (Settings › Appearance) is redesigned: it shows subtle behind-the-glass wind when a chat waits for an answer or approval, warm sunlight on completion, and fine rain with ground ripples on failure, staying completely idle while agents are working.
- Chat messages have slightly more room between turns, lines and paragraphs, with aligned list markers, balanced nested-list and heading spacing, clearer quote bars, table dividers and code line spacing that scale cleanly across font sizes.

### 简体中文

### 新功能

- 新增「创作」主题（「设置 › 外观」）：以近白的实色表面取代液态玻璃，使用 New York 与宋体衬线字体和手绘风格图标。每次进入会切换为珊瑚红，可自行更换；透明度可稍稍透出桌面，或让页面色调更沉。珊瑚红调整为更接近 Claude 的珊瑚色，略微柔和。
- Token 用量改为读取配套应用 Token Taken 的数据，不再使用 TokenTracker。「设置 › 连接」会检测并可直接打开 Token Taken；未安装时该功能不可用。此前保存的 TokenTracker 用量数据不再显示。
- 「设置 › 对话 › 工作区」新增「自动」选项并设为默认：项目目录空闲时直接就地修改，已有其他对话正在该仓库工作时会在首次发送时自动创建独立的 Git worktree。
- 「设置 › 外观 › 应用语言」新增繁体中文、日语、韩语和法语。
- 「设置 › 外观」新增「应用图标」：选「跟随主题」（默认）时 Dock 图标随主题切换——新的液态玻璃图标、现行绿色质感图标或新的铜版创作图标——也可以固定其中任意一个。

### 问题修复

- 多个会话同时运行时，新会话的第一条消息发送后立即显示，不再延迟数秒：消息气泡不再等待会话库保存，保存失败时撤回气泡并把文字放回输入框；刚新建的会话也不再读取不存在的历史。

### 优化改进

- 「设置 › 子代理控制」将两个子代理面板选项更名为「悬浮面板内容」（进度条 / 实时步骤）与「悬浮面板排布」（单个面板 / 独立面板），并随所选项说明对话区上方悬浮面板的变化及主消息流与侧边栏不受影响。
- 校准设置、对话、还原提示、语音及服务商 / MCP 错误提示的中英文案与实际功能及当前设置路径保持一致。
- 液态玻璃主题下的「天气窗」（「设置 › 外观」）重新设计：对话等待回答或确认时在玻璃后拂过微风，完成时洒下暖阳，失败时落下细雨并泛起地面涟漪，代理正在工作时则保持完全静止。
- 适度放大对话消息的回合间距、行距与段距，统一无序与有序列表的标记对齐及嵌套层级留白，并同步优化标题间距、引用竖线、表格分隔线与代码块行距，在不同字号缩放下保持稳定易读。

## [2.5.41] - 2026-11-15

### English

### New features

- Meta's Muse Wonder 1.0 and Muse Ember 1.0 appear in the model list, with image input and max reasoning effort.
- Antigravity offers xhigh and max reasoning effort; models that list those levels no longer show up as extra rows.

### Bug fixes

- Scrolling up with the trackpad while a reply streams in, such as an automatic Hydra review, no longer fights you or jumps back to the bottom: following stops as soon as you move up, holding your fingers still no longer counts as letting go, and a starting turn no longer interrupts your scroll.
- A ZCode turn that was cancelled or stopped with an error is no longer shown as completed, one failing tool no longer ends the whole turn, and ZCode starts when its tool search is set to Native.
- Cursor is found at ~/.local/bin/cursor-agent even when that folder is not on your PATH.
- Command Code's built-in model list offers DeepSeek V4.1 Flash in place of the retired V4 Flash.
- A Claude chat you leave while its background commands run (builds, checks, packaging, polling) keeps its session until they finish, instead of being closed after ten minutes and silently killing them. If the session still ends with tasks running, the chat says which ones stopped and Claude picks the work back up on its own unless you stop or archive the chat first; a session stopped on purpose says which tasks went with it, and the "picked the work back up after a background task finished" notice only appears when one actually finished.

### Refinements

- Settings › Providers is more compact: choosing providers opens inside its card instead of a popover; the provider list shrinks to an icon rail that floats out over the page on hover, and scrolling over it no longer scrolls the page; update checks and executable paths are one switch each above the cards (both off by default), and each provider's accounts fold into one row showing the active account and its usage.
- Alpha › Hydra no longer offers the decision model (Jev) shadow test. It never changed how Hydra works; its judgments are no longer sent to TypeSafe or written to disk. Existing ledger files and the TypeSafe key in your Keychain are left in place.
- Settings › MCP says connected servers do not reach Antigravity, whose CLI reads only its own global MCP settings; Tivano no longer writes a settings file Antigravity ignores.
- Antigravity's built-in model list drops the retired Gemini 3.7 Flash, Gemini 3.6 Flash and Gemini 3.1 Pro.

### 简体中文

### 新功能

- Meta 的 Muse Wonder 1.0 与 Muse Ember 1.0 出现在模型列表中，支持图片输入和 max 推理强度。
- Antigravity 可选 xhigh 与 max 推理强度；带这些档位的模型不再多出单独的一行。

### 问题修复

- 回复正在输出时（例如 Hydra 自动审查），用触控板往上拉不再和你抢页面、也不会跳回底部：一往上移就停止跟随，手指按住不动不再被当成已经松开，新一轮开始时也不会打断你的滚动。
- ZCode 中被取消或因错误结束的一轮不再显示为已完成，单个工具出错不再结束整轮；工具搜索设为「原生」时 ZCode 也能正常启动。
- Cursor 装在 ~/.local/bin/cursor-agent 时，即使该目录不在 PATH 中也能找到。
- Command Code 内置模型列表以 DeepSeek V4.1 Flash 取代已下线的 V4 Flash。
- 离开一个仍在运行后台命令（构建、检查、打包、轮询）的 Claude 对话后，会话会保留到这些命令结束，不再在十分钟后被关闭并悄悄杀掉它们。若会话仍在任务运行中结束，对话里会写明哪些任务被停止，Claude 会自行接着工作（期间若你停止或归档对话则不会）；主动停止会话时也会写明一并停止的任务；「后台任务完成后已继续工作」只在任务真正完成时显示。

### 优化改进

- 「设置 › 服务商」更紧凑：选择服务商直接在卡片内展开，不再弹出；服务商列表平时只显示图标栏，悬停时浮层展开、不挤占右侧，在其上滚动不再带动页面；检查更新与可执行文件路径改为卡片上方的全局开关（默认关闭）；各服务商的账号收拢为一行，显示当前账号与额度，可展开查看全部。
- 「实验室 › Hydra」不再提供决策模型（Jev）影子测试。它从未改变过 Hydra 的运行方式；相关判断也不再发送给 TypeSafe 或写入磁盘。现有的账本文件和钥匙串中的 TypeSafe 密钥会保留在原处。
- 「设置 › MCP」写明已连接的服务器不会提供给 Antigravity——它的 CLI 只读取自己的全局 MCP 设置；Tivano 不再写入 Antigravity 不读取的设置文件。
- Antigravity 内置模型列表移除已下线的 Gemini 3.7 Flash、Gemini 3.6 Flash 与 Gemini 3.1 Pro。

### Thanks

- No outside contributors.

## [2.5.32] - 2026-11-14

### English

### Bug fixes

- Removing or reordering a model preset, an MCP server variable or a project script while editing its text no longer crashes Tivano (#51).
- Long paragraphs with links in a finished conversation are no longer re-measured over and over, which could keep the CPU busy (#51).

### 简体中文

### 问题修复

- 编辑模型预设、MCP 服务器变量或项目脚本的文字时删除或拖动该行，Tivano 不再崩溃（#51）。
- 已完成对话里带链接的长段落不再被反复重新测量，避免因此持续占用 CPU（#51）。

### Thanks

- No outside contributors.

## [2.5.31] - 2026-11-14

### English

### Bug fixes

- Clicking a link to a local file in a reply opens it in its default app again. Relative paths such as `out/report.pdf` or `Foo.swift:12` now resolve against the chat's working directory instead of failing with macOS error -50 (#52); a link to a file that doesn't exist just beeps.
- Selecting text in a reply and then clicking elsewhere no longer leaves a thin blue line under the first selected line.
- Scrolling up through a long conversation now loads older messages smoothly one page at a time while keeping your reading place, instead of chaining through the entire history and jumping to the earliest message.
- A Hydra head running on Antigravity that uses its full time budget is no longer misreported as stopped by the user; its final report now goes out cleanly, and any unlanded changes stay in its copy when the job settles.

### 简体中文

### 问题修复

- 点击回复里指向本地文件的链接，会直接用默认应用打开。`out/report.pdf`、`Foo.swift:12` 这类相对路径现在按对话的工作目录解析，不再弹出 macOS -50 错误（#52）；文件不存在时只发出提示音。
- 选中回复里的文字后点击别处，第一行选中文字下方不再残留一条细蓝线。
- 在长对话里往上滚动时，更早的消息会一页一页平滑接上，阅读位置保持不变，不再一路加载完全部历史并跳到最早的那条消息。
- 运行在 Antigravity 上的 Hydra head 用完时间预算后，不再被误报为用户停止；收尾报告现在可以正常发出，未合入的改动在任务结项时会保留在副本中。

### Thanks

- No outside contributors.

## [2.5.27] - 2026-11-11

### English

### Bug fixes

- An Antigravity conversation that hit one error no longer fails every turn after it. agy keeps repeating a conversation's last error on every later turn; Tivano now judges each turn by what it actually streamed, so automatic retries and Continue work again, and a new error still fails the turn.

### 简体中文

### 问题修复

- Antigravity 对话出过一次错误后，之后的每一轮不会再全部被判为失败。agy 会在之后每一轮都重复这个对话上一次的错误；Tivano 现在按每一轮实际输出的内容判断，自动重试和“继续”恢复正常，真正的新错误仍会判为失败。

### Thanks

- No outside contributors.

## [2.5.26] - 2026-11-11

### English

### Bug fixes

- An Antigravity turn that recovered from a dropped connection and finished its work is no longer reported as failed. Tivano now reads how agy says a turn ended, shows the earlier error as a warning, and ignores the extra result agy sends when its process is stopped after a turn.
- An Antigravity chat or Hydra head whose connection drops for good now continues the same conversation on its own, up to twice, instead of failing. A head keeps the edits in its copy, and its lead hears only the final outcome.
- A failed or stopped turn has a Continue button that resumes the same conversation (Antigravity, Codex and Claude), and a failed or stopped Hydra head can be continued from the Hydra panel in its own session and copy.
- An Antigravity chat or Hydra head is no longer cut off after 30 minutes while it is still working. An Antigravity head that goes completely silent for 30 minutes, even after editing files or while a tool never returns, is now stopped by Tivano and reported as abandoned; its edits stay in its copy.
- Scrolling up through a long conversation no longer goes blank and then drops a batch of older messages at once. Older messages load about a screen before you reach them and land without moving what you are reading, even while you keep scrolling.

### 简体中文

### 问题修复

- Antigravity 的某一轮在连接中断后自行恢复并完成了工作，不会再被标记为失败。Tivano 现在按 agy 报告的结束原因判断，把先前的错误显示为警告，并忽略 head 进程在一轮结束后被停止时 agy 额外发送的那条结果。
- Antigravity 对话或 Hydra head 的连接彻底中断时，现在会自动在同一对话中继续，最多两次，而不是直接失败。head 在副本里的改动会保留，lead 只会收到最终结果。
- 失败或被停止的一轮下方新增“继续”按钮，可在同一对话中接着做（支持 Antigravity、Codex 和 Claude）；失败或被停止的 Hydra head 可以在 Hydra 面板中“继续此 head”，在原会话和副本里接着做。
- Antigravity 对话或 Hydra head 还在工作时，不会再在 30 分钟时被强行中断。Antigravity head 如果连续 30 分钟完全没有动静（包括已经改过文件，或者工具一直不返回的情况），现在由 Tivano 停止，并在汇报中标记为“已放弃”；它的改动保留在副本里。
- 在长对话里往上翻时，不会再先变空白、再一下子冒出一大批旧消息。更早的消息会在你翻到之前大约一屏就开始加载，插入时不会挪动你正在看的内容，连续滚动时也一样。

### Thanks

- No outside contributors.

## [2.5.21] - 2026-11-10

### English

### Bug fixes

- Removing a model preset in Settings › Model presets no longer quits Tivano. Removing a project script or an MCP server variable used the same code and is fixed too.
- An Antigravity chat or Hydra head no longer fails to start with `invalid model selection` when its reasoning effort is one the model does not offer. Tivano now passes only an effort the model lists, and no longer adds High for a model it does not know. Gemini 4 Argon is in the built-in model list with Low, Medium and High.
- Pi's model list now includes the models its extensions provide, such as Google Antigravity through pi-multi-account, and no longer lists models those extensions replace. Pi chats already loaded extensions, so the list now matches what a Pi chat offers.

### 简体中文

### 问题修复

- 在“设置 › 模型预设”中删除预设时，Tivano 不再闪退。删除项目脚本和 MCP 服务器变量用的是同样的写法，也一并修复。
- Antigravity 对话或 Hydra head 设置的推理档位如果模型不支持，不会再因 `invalid model selection` 启动失败。Tivano 现在只传模型列出的档位，也不再给不认识的模型自动加上 High。内置模型列表加入了 Gemini 4 Argon（Low、Medium、High 三档）。
- Pi 的模型列表现在包含扩展提供的模型（例如 pi-multi-account 提供的 Google Antigravity），也不再列出已被扩展替换掉的模型。Pi 对话本来就会加载扩展，现在列表和对话里实际可用的模型一致。

### Thanks

- No outside contributors.

## [2.5.18] - 2026-11-10

### English

### Bug fixes

- A Kimi Code turn that ends without any reply now shows an error instead of finishing silently. Kimi Code reports usage limits, an expired membership and API or network failures this way, so these no longer look like an empty success.
- Switching back to a chat running Hydra after resizing the window, or opening or closing the sidebar, no longer shows its head cards cut off at both window edges with a squeezed chat box for a moment.
- A DeepSeek Harness chat no longer fails every message with "Internal error: the ACP bridge has been disposed". DeepSeek Harness can shut down its ACP connection while its process keeps running; Tivano now drops that process when this happens, so the next message starts a fresh one.
- With the interface in Chinese, Tivano no longer quits when an agent such as DeepSeek Harness or Kimi Code takes longer than 45 seconds to answer a request; it shows the timeout message instead.
- An Antigravity head whose model stops answering no longer just reads "Thinking" for 10 minutes and then stalls. Errors Antigravity reports, such as a model stream that timed out, now show in the head, the stall report names the last one, and a head stopped this way before it changed any file is asked once to continue its conversation.
- Updating Claude Code from Settings no longer always ends with "The CLI was updated, but the model catalog could not be reloaded", and Retry update no longer fails the same way until Tivano restarts. The Claude model picker now offers Fable 5.2 and keeps Fable 5.1 for chats that use it.

### 简体中文

### 问题修复

- Kimi Code 结束一轮却没有任何回复时，现在会显示错误提示，不再悄无声息地结束。用量达到上限、会员过期、接口或网络出错时，Kimi Code 都会这样结束，过去看起来像是成功但没有内容。
- 调整窗口大小或开关侧栏后，切回正在运行 Hydra 的对话时，head 卡片不再短暂地被窗口两侧边缘截断、输入框被挤窄。
- DeepSeek Harness 对话不再每条消息都报“Internal error: the ACP bridge has been disposed”。DeepSeek Harness 可能在进程仍在运行时关闭自己的 ACP 连接；现在 Tivano 遇到这种情况会丢弃这个进程，下一条消息自动启动新进程。
- 中文界面下，DeepSeek Harness、Kimi Code 等 agent 某个请求超过 45 秒未响应时，Tivano 不再闪退，而是显示超时提示。
- Antigravity head 的模型不再回应时，不会只显示“正在思考”10 分钟后被判为卡住。Antigravity 报告的错误（例如模型数据流超时）现在会显示在 head 中，卡住的报告会写明最后一条；这样被停下、且尚未改动任何文件的 head 会自动接着原对话继续一次。
- 在设置中更新 Claude Code 后，不再总是提示“CLI 已更新，但无法重新加载模型目录”，“重试更新”也不会在重启 Tivano 前一直以同样方式失败。Claude 模型选择器现在提供 Fable 5.2，并为仍在使用 Fable 5.1 的对话保留该模型。

### Thanks

- No outside contributors.

## [2.5.12] - 2026-11-08

### English

### Refinements

- The README now links prominently to [tivano.app](https://tivano.app/), the new website and download page.
- Several chats streaming at once keep the app responsive: a chat you are not looking at now updates its text once a second instead of every frame and catches up the moment you open it, and switching back to a chat that is still running no longer rebuilds it from scratch.
- Sidebar thread rows no longer show an archive button on hover; archive from the row’s … menu, so a stray click can’t archive a thread.

### 简体中文

### 优化改进

- README 顶部突出显示新官网与下载页 [tivano.app](https://tivano.app/)。
- 多个对话同时输出时界面更流畅：未在查看的对话改为每秒刷新一次文字，打开时立即补齐；切回仍在运行的对话也不再从头重建。
- 侧栏对话行悬停时不再显示归档按钮，归档改从行右侧的 … 菜单进行，避免误触归档。

### Thanks

- No outside contributors.

## [2.5.7] - 2026-11-06

### English

### Bug fixes

- Picking a model in a model picker (Settings › Default model, the text generation model, Quick Chat, Chimera presets and the Casting card) no longer closes it, so you can pick the reasoning effort right after. Last selection, Automatic and Off still close it.
- DeepSeek Harness chats start again on DeepSeek Harness 0.2.2 with delegation off or in Minimal mode. When a DeepSeek Harness update drops a row that Tivano only switches off, the chat now starts anyway; delegation tools stay off by package name even if they are renamed, and a patch that still can't apply names the DeepSeek Harness version, the missing row and the patch file.

### Refinements

- Settings › Chimera presets: every model pill has the same width so the specialty fields line up, and each preset has a drag handle to reorder it instead of a Model label.
- In a chat with Chimera on, the count of heads at work sits on the Chimera button instead of Hydra's, and clicking it while they work shows or hides their panel. The panel's head count shows the Chimera mark.

### 简体中文

### 问题修复

- 在模型选择器（「设置 › 默认模型」、文本生成模型、快速对话、Chimera 预设和选角卡片）中选完模型后不再自动收起，可以接着选推理强度。选择「上一次选择」「自动」或「关闭」仍会直接收起。
- 关闭委派或使用 Minimal 模式时，DeepSeek Harness 0.2.2 的对话可以正常启动了。DeepSeek Harness 更新后删除了某个 Tivano 只是用来关闭的配置项时，对话仍会照常启动；委派类工具按插件包名关闭，即使上游改名也不会漏开；补丁仍无法应用时，报错会写明 DeepSeek Harness 版本、缺失的配置项和对应补丁文件。

### 优化改进

- 「设置 › Chimera」的模型预设：模型药丸宽度统一，擅长方向输入框对齐；每条预设左侧改为拖动手柄，可调整顺序，不再显示「模型」标签。
- 开启 Chimera 的对话里，工作中的子智能体数量显示在 Chimera 按钮上，不再显示在 Hydra 按钮上；子智能体工作时点击它可显示或隐藏面板。面板上的子智能体计数改用 Chimera 图标。

### Thanks

- No outside contributors.

## [2.5.3] - 2026-11-05

### English

### New features

- Chimera (experimental): turn it on in Settings › Alpha, then light the Chimera button beside Hydra in a chat. The lead names the roles it wants, and a Casting card lets you pick each role's model and effort, switch roles off, or send none; nothing starts until you send. Presets in Settings › Chimera pair a model with a specialty to prefill the card, and a role you cast again in the same chat keeps your last pick. Chimera and Hydra never run together: turning Chimera on turns Hydra off and returns the picker to the lead model.
- Tivano preview builds (such as 3.0.0 Preview 1) can be downloaded from GitHub and installed over the regular app. A preview updates itself to newer previews and to newer regular releases; regular installs never offer previews.

### Bug fixes

- Stopping a Hydra head while its newly listed files are being backed up no longer lets it restart with the old brief, and a head left in one of Tivano's own data folders can no longer be continued.
- A Hydra head that Tivano stops after 10 quiet minutes now shows as Stalled instead of Stopped, and its lead is told Tivano stopped it and that it can be continued, rather than that the user stopped it. The report also says when the provider last produced output (Antigravity for now).
- A Hydra head waiting for your answer or approval now says so (Awaiting your answer / Awaiting approval) on its capsule, in the Hydra panel and in the sidebar, instead of showing as working. Tivano's 10-minute stall check no longer runs while it waits, and the lead's chat notes that the head is waiting for you.

### Refinements

- Alpha › Hydra's Jev shadow test now also notes why the lead sends a head back, what each review finding concerns, and whether your next message corrects the result, so its existing judgments can be scored against what actually went wrong. Hydra still behaves the same and the lead still sees nothing. Review findings accepted in Chinese ("Finding 1：接受") now count as accepted.

### 简体中文

### 新功能

- Chimera（实验功能）：在「设置 › 实验室」中开启后，在对话里点亮 Hydra 旁的 Chimera 按钮。主智能体列出需要的角色，选角卡片让你为每个角色选模型和推理强度，也可以关掉某个角色或都不派；你确认派出前不会开始任何工作。「设置 › Chimera」中的预设把模型和擅长方向配对，用于预填卡片；同一对话里再次出现的角色会沿用你上次的选择。Chimera 与 Hydra 不会同时运行：开启 Chimera 会关闭 Hydra，模型选择器回到主模型。
- 可以从 GitHub 下载 Tivano 预览版（例如 3.0.0 Preview 1），直接覆盖安装正式版。预览版会自动更新到更新的预览版或更高的正式版；正式版不会推送预览版。

### 问题修复

- 在备份新列出的文件期间停止 Hydra 子智能体，它不会再带着旧的任务说明重新开工；位于 Tivano 自用数据目录中的子智能体也不能再被继续派发。
- Hydra 子智能体静默 10 分钟被 Tivano 停止后，状态显示为「卡住」而不是「已停止」；主智能体收到的报告会说明是 Tivano 停止的、可以继续派发，不再误称为用户停止。报告还会写明 provider 最后一次有输出的时间（目前支持 Antigravity）。
- Hydra 子智能体在等你回答或批准时，胶囊、Hydra 面板和侧栏会显示「待回答」或「待批准」，不再显示为工作中；等待期间不计入 10 分钟卡住检测，主智能体的对话里也会提示该子智能体在等你。

### 优化改进

- 「实验室 › Hydra」的 Jev 影子测试新增记录：主智能体为什么把子智能体派回去、每条审查意见涉及什么，以及你的下一条消息是否在纠正结果，用来检验已有判断是否对应真正出错的地方。Hydra 行为不变，主智能体仍看不到这些判断。用中文回复「Finding 1：接受」的审查意见现在也会计为已接受。

### Thanks

- No outside contributors.

## [2.4.2] - 2026-11-03

### English

### New features

- Composer predictions: after a reply, the empty composer suggests your likely next message in gray, with a "Press Tab to accept" hint; Tab or → puts it in the draft for you to edit or send. It uses the Text generation model and can be turned off in Settings › Text generation.
- Settings › Text generation has one Model picker, like Default model. Automatic uses Haiku for Claude chats and GPT Terra at low effort for every other chat; Choose model sets any Claude or Codex model and effort; Off turns titles, commit messages and predictions off. Choosing Codex no longer runs your Codex default model, which could be a costly one.

- Hydra heads can work in your home folder. A head that only reads may use it as is. A head that changes files there works in the narrowest folder holding the files it was given, and does not start if any lies outside home. In any folder that is not a Git repository, Tivano backs up a head's files before it starts and shows the lead their diff and the backup location when it reports. A head that needs to change a file it was not given stops and asks the lead first. Heads never work in Tivano's own data folders (either edition's library, `~/.tivano`, `~/.tivano-dev`) or a folder holding one. The report always lists files that could not be backed up, and a head continued with new files backs those up too.

### Bug fixes

- Chats on ZCode no longer fill the Dock with blank "exec" icons, one for each ZCode background process.
- Switching a forwarded chat to another provider now hands over the chat's own conversation too, not only the context it was forwarded with.
- Undoing a provider switch after a crash, after reverting messages, or while the chat was still loading no longer replays deleted or duplicated history to the previous model.
- Messages can be edited or reverted while a provider switch is waiting, and pressing Escape while the new session starts leaves the switch undoable instead of committing it.
- Editing or reverting messages after undoing a provider switch whose original session was lost now reverts locally instead of failing on a missing Codex or Copilot session.
- Picking the previous provider again after a failed send on a waiting switch no longer sends the chat's history snapshot to the restored session.
- Local control reports the same failure kind for provider errors whether the app is in English or Chinese.
- The CLI's help and connection error point to Settings › General for Local control, and the plan approval title, MCP sign-in pages and MCP sign-in errors are translated.

### Refinements

- The model buttons in Settings take only the width their label needs, so the description beside them no longer wraps early.
- A spent usage limit now shows above a waiting provider switch, and the new model is told it is continuing the same chat rather than a forwarded one.
- The note shown before a provider switch now reads "Context may be incomplete after switching providers".
- In Settings › Providers and Settings › Models, the provider column stays in view while the settings beside it scroll. Picking another provider far down the page brings the page back to its top in one step instead of leaving it blank.

### 简体中文

### 新功能

- 输入框预测：回复结束后，空输入框会用灰字给出你可能要发的下一条消息，并提示“按 Tab 键接受”；按 Tab 或 → 填入草稿，可修改后再发送。它使用文本生成的模型，可在“设置 › 文本生成”中关闭。
- “设置 › 文本生成”改为与“默认模型”相同的单个模型选择器。“自动”在 Claude 对话中使用 Haiku，其他对话使用 GPT Terra（低推理强度）；“自选模型”可指定任意 Claude 或 Codex 模型及推理强度；“关闭”则不再生成标题、提交信息和预测。选择 Codex 时不再使用你的 Codex 默认模型，避免调用昂贵的模型。

- Hydra 子智能体可以在主目录中工作。只读的子智能体可直接使用主目录；需要修改文件的子智能体会在包含其指定文件的最小文件夹中工作，若有文件位于主目录之外则不会启动。在非 Git 仓库的文件夹中，Tivano 会在子智能体开工前备份其指定文件，并在汇报时向主智能体展示 diff 和备份位置。子智能体需要修改未指定的文件时，会先停下并请主智能体确认。子智能体不会在 Tivano 自己的数据文件夹（任一版本的资料库、`~/.tivano`、`~/.tivano-dev`）或包含它们的文件夹中工作。汇报中始终列出未能备份的文件；继续派发并新增文件的子智能体，也会先备份这些新文件。

### 问题修复

- 使用 ZCode 的对话不再在程序坞里为每个 ZCode 后台进程显示一个空白的“exec”图标。
- 转发而来的对话切换服务商时，会一并交接本对话自己的内容，而不只是转发时带来的上下文。
- 在崩溃后、撤回消息后或对话仍在加载时撤销服务商切换，不会再向原模型重放已删除或重复的历史。
- 服务商切换等待生效期间可以编辑或撤回消息；新会话启动时按 Esc，切换仍可撤销，不会被直接提交。
- 撤销服务商切换后，若原会话已丢失，编辑或撤回消息会在本地完成，不再因找不到 Codex 或 Copilot 会话而失败。
- 等待生效的切换发送失败后，重新选回原服务商时，不会再把对话历史快照发给恢复的会话。
- 无论界面是英文还是中文，本地控制对服务商错误报告的失败类型都一致。
- CLI 帮助和连接错误改为指向“设置 › 通用”中的本地控制；计划审批标题、MCP 登录页面和 MCP 登录错误提示已翻译。

### 优化改进

- 设置中的模型按钮只占用标签所需的宽度，旁边的说明文字不再过早换行。
- 用量已用完的提示现在显示在待生效的服务商切换之上；新模型会被告知是在同一对话中接续，而不是转发来的对话。
- 切换服务商前的提示改为“切换服务商后，上下文可能不完整”。
- 设置 › 服务商和设置 › 模型中，右侧内容滚动时左侧服务商列表保持可见。在页面下方选择其他服务商时，页面会一次回到列表顶部，不再出现空白。

### Thanks

- No outside contributors.

## [2.3.0] - 2026-11-02

### English

### New features

- Local control and Remote MCP are out of Alpha and no longer need its switch. Local control, with Install or repair CLI, now sits in Settings › General above Power; Remote MCP sits at the bottom of Settings › MCP. Each keeps the state it had in effect: a feature that was off because Alpha was off stays off.
- A chat that has already started can switch to another provider's model or Hydra pair. The switch waits for the next message: until then a one-line note above the chat box says the handoff may lose context, and Undo restores the previous model, effort and Hydra choice with its session intact. When the message is sent, the new provider starts its own session with the recent conversation as text, and the chat marks where it took over. Switching is unavailable while a turn, a pending request or Hydra heads are still running.

### Refinements

- Provider errors, approval prompts, usage and reset details, tool-call rows in the timeline and model descriptions now appear in Chinese when the app is set to Chinese.
- Interface wording is clearer and consistent in both languages. Chinese now uses one name per concept (子智能体, 主智能体, 对话, 服务商, 组合) and fixes mistranslations such as the “More” button and Creator mode, settings paths read “Settings › …” everywhere, and menus, notifications, update errors and Hydra merge notes that were still English in Chinese are translated.
- Settings › Providers lists providers in a column with a status dot (ready, needs attention, not installed) and shows the selected provider's settings beside it, instead of stacking every provider down the page. An All providers entry at the top of the list shows every provider's settings at once. A search field in the title bar filters the list, and the provider's name and route now head its first card.
- Settings › Models lists providers beside their catalogues, with the number of models chosen from each. Pick one provider to see only its models, or All models to choose across every provider at once. Each catalogue's provider heads its card; catalogues no longer fold.
- With Hydra on, the composer's model picker shows pairs and models side by side, each column scrolling on its own, with the recent pair and recent model at the top of their columns. Search filters both, now including pairs by name, and rows are slightly more compact. Without pairs the picker stays a single column.

### 简体中文

### 新功能

- 本地控制和远程 MCP 已移出实验室，不再受实验室总开关约束。本地控制（含“安装或修复 CLI”）移到设置 › 通用中“电源”上方，远程 MCP 移到设置 › MCP 最底部。各功能保持升级前实际生效的状态：此前因实验室关闭而未生效的功能仍保持关闭。
- 已开始的对话可以改用其他服务商的模型或 Hydra 组合。切换会等到下一条消息才生效：在此之前，输入框上方会显示一行提示，说明接力可能有损耗，点“撤销”即可恢复原来的模型、思考强度和 Hydra 选择，原会话不受影响。消息发出后，新服务商会开启自己的会话，并以文字形式带上近期对话，对话中会标出从哪里开始接力。回合进行中、有待处理的请求或 Hydra heads 仍在运行时不能切换。

### 优化改进

- 中文界面下，各服务商的报错、审批提示、用量与重置明细、时间线里的工具调用行和模型简介也都显示为中文。
- 界面文案更清晰、统一：中文每个概念只用一种叫法（子智能体、主智能体、对话、服务商、组合），修正“更多”按钮、创造模式等错译，设置路径统一写作“设置 › …”；中文界面下仍显示英文的菜单、通知、更新报错和 Hydra 合并提示均已翻译。
- 设置 › 服务商改为左右两栏：左侧列出服务商并以状态点标示（已就绪、需要处理、未安装），右侧只显示所选服务商的设置，不再把所有服务商从上到下堆在一页。列表顶部的“全部服务商”可一次查看所有服务商的设置。标题栏的搜索框可筛选列表，服务商名称和接入方式移到第一张卡片的顶部。
- 设置 › 模型改为左右两栏：左侧列出服务商及各自已选的模型数，选某个服务商只看它的模型，选“全部模型”可跨服务商一次挑选。每个模型目录的服务商名称放在卡片顶部，目录不再折叠。
- Hydra 开启时，输入框的模型选择器改为左右两栏：左侧组合、右侧模型，各自滚动，最近用过的组合和模型分别置于各栏顶部。搜索同时筛选两栏，组合也可按名称搜索，行距略为紧凑。没有组合时仍为单栏。

### Thanks

- No outside contributors.

## [2.2.42] - 2026-11-02

### English

### New features

- The local control CLI can start chats with Hydra on: `tivano create ... --hydra on` uses the provider's saved Hydra pair and needs the app-wide Hydra switch; the UI's default for new chats is unchanged. Hydra-led chats now accept `send` and `interrupt`, sends wait as busy while heads are working, and `thread` reports `hydra`. Remote MCP can send to a Hydra-led chat only with its full-access setting on, because heads run with full access.
- Claude supports manual account management in Settings › Providers › Claude: add, rename, select and remove accounts, or choose which CSWAP accounts to import. Imported logins stay pending until explicitly enabled; importing alone does not check usage or start Claude. Copies may expire, and refreshing a copied login may require CSWAP or another Tivano instance to sign in again.
- Claude account selection applies to new independent chats. Managed chats keep their account and organization binding through retries, rewinds and Claude child chats; selecting another account does not move existing chats. The default profile still follows the external CLI login. Claude does not rotate accounts automatically.
- Claude usage checks read existing credentials and query the usage endpoint without starting the CLI, sending model requests or refreshing login tokens. Each bound chat shows its own account's usage; requests are cached and rate-limited. Expired tokens or HTTP 401 make usage temporarily unavailable until normal Claude use lets the official CLI refresh the login.

### Bug fixes

- A macOS Keychain access prompt no longer freezes Tivano. The default Claude account's usage is read through the system `security` tool again, so it does not ask for access and gives up after five seconds; importing, signing in and removing Claude accounts wait for Keychain and delete profiles in the background, and an unanswered prompt does not hold up other account work.
- Chats on a managed Claude account no longer run `claude auth status` before every message: a verified account is reused for five minutes, shared by Hydra heads, and checked again if its login changes. A check that times out fails only that message instead of ending the running Claude session.
- With the Alpha decision model (Jev) turned off, starting a Hydra review no longer parses the whole patch for it on the main thread; with it on, that work runs in the background. Turning it off stops calls that have not been sent yet, and at most four calls run at once.
- Models added in DeepSeek Harness, such as Kimi through its third-party providers, now appear in Tivano's model list without waiting up to six hours: when the DeepSeek Harness profile, patch or sign-in file has changed since the last listing, opening Settings › Models reloads it.

### Refinements

- The Alpha decision model (Jev) asks fewer, better-supported questions: two that real Hydra jobs showed to carry no signal are gone, the report-level rework question stays unchanged, and a new pre-review question watches for changed files that do not belong to the job. Each judgment records which question set produced it.
- Collapsible section headers in the sidebar, Settings › Models and the model picker show their arrow after the title. A collapsed section always shows it; an expanded one shows it only while the pointer is over the header, so the list stays quiet but still reads as foldable.

### 简体中文

### 新功能

- 本地控制 CLI 可以新建开启 Hydra 的对话：`tivano create ... --hydra on` 会套用该 provider 保存的 Hydra 配对，需要先打开 App 的 Hydra 总开关，不会改变 UI 中新对话的默认设置。开启 Hydra 的对话现在可接受 `send` 和 `interrupt`；heads 仍在工作时发送会返回 busy，`thread` 会报告 `hydra`。由于 heads 以完全访问权限运行，Remote MCP 只有在打开完全访问设置后才能向开启 Hydra 的对话发送消息。
- Claude 支持手动管理多个账号。设置 › Providers › Claude 可添加、重命名、选择和移除账号，也可选择要从 CSWAP 导入的账号。导入的登录凭据需手动启用，单纯导入不会查询额度或启动 Claude。凭据副本可能过期，刷新副本也可能导致 CSWAP 或另一 Tivano 实例需要重新登录。
- Claude 账号选择只影响新建的独立对话。使用独立账号配置的对话会保留绑定的账号和组织，重试、回退及 Claude 子对话均沿用该绑定；选择其他账号不会迁移已有对话。默认配置仍跟随外部 CLI 登录，Claude 不会自动轮换账号。
- Claude 额度查询只读取已有凭据并请求用量接口，不启动 CLI、不发送模型请求，也不刷新登录 token。已绑定的对话显示自身账号的额度，查询带缓存和频率限制。Token 过期或收到 HTTP 401 时，额度暂时不可用；正常使用 Claude，让官方 CLI 刷新登录后即可再次查询。

### 问题修复

- macOS 钥匙串授权弹窗不再冻结 Tivano。默认 Claude 账号的额度重新通过系统 `security` 工具读取，不会请求授权，五秒内没有结果就放弃；导入、登录和移除 Claude 账号时，钥匙串操作和删除账号目录都在后台进行，未处理的弹窗也不会挡住其他账号操作。
- 使用独立 Claude 账号的对话不再在每条消息前运行 `claude auth status`：校验通过的账号五分钟内直接沿用，Hydra 各个头共享这一结果，登录发生变化时会重新校验。校验超时只让这一条消息失败，不再结束正在运行的 Claude 会话。
- 关闭 Alpha 决策模型（Jev）时，发起 Hydra 审查不再为它在主线程解析整份补丁；开启时这部分工作改在后台进行。关闭后尚未发出的调用会停止，同时最多只有四个调用在进行。
- 在 DeepSeek Harness 里新加的模型（例如通过第三方服务商接入的 Kimi）现在会直接出现在 Tivano 的模型列表中，不用再等最多六小时：只要 DeepSeek Harness 的配置、patch 或登录文件在上次读取后有变化，打开设置 › 模型时就会重新读取。

### 优化改进

- Alpha 决策模型（Jev）的题目更精简：真实 Hydra 任务中证明没有信号的两道题已删除，回报是否需要返工的题目保持不变，并新增一道审前题，观察改动中是否夹带不属于本任务的文件。每条判断会记录所用的题目版本。
- 侧栏、设置 › 模型和模型选择器中可折叠的分区标题，折叠箭头改到标题文字之后：收起时始终显示，展开时仅在指针悬停于标题行时出现，界面更安静，同时仍能看出可以折叠。

### Thanks

- No outside contributors.

## [2.2.34] - 2026-10-31

### English

### New features

- Settings › Text generation adds a Thread titles choice. Name once keeps today's behavior; Keep updated looks at a chat again every six completed turns and renames it when the work has moved on, keeping the title when it still fits. Titles you set yourself never change.

- Quick chat opens a minimal glass box over any app with a global shortcut (⇧⌘Space by default; turn it on and change it in Settings › Shortcuts). Return sends it as a new chat, placed and modelled like any other new chat; ⌘Return also opens Tivano; the model chip changes the model for that message, and the expand button carries the draft into the full chat. Esc or clicking away hides it and keeps the draft.

- Settings › Storage shows the total and cleanable size of diagnostic and update files, with separate cleanup confirmations. Manual cleanup keeps the latest hang report, current logs, active update and rollback files, and recovery data; the overview includes successful measurements and identifies recovery patches separately. Automatic hang-report retention remains capped at 10 reports, 30 days and 20 MiB.

- Codex can use several accounts. Settings › Providers › Codex lists each account with its plan and usage, adds one through the browser sign-in, and imports accounts saved by Codex Account Switcher or codex-auth. Pick the account new turns use, or turn on automatic switching: when an account reaches its usage limit, the chat continues on the signed-in account with the most usage left, and when every account is spent it waits for the first one to reset.

### Bug fixes

- An interrupted cleanup-manifest write no longer blocks update storage measurement or cleanup. Incomplete metadata is recoverable only when no update payload is present.
- Hydra heads sent to a folder outside your sidebar projects stay under their chat’s project instead of adding that folder to the sidebar; a chat’s quotes stay readable in a dark chat on a light system.
- Automatic updates no longer install silently while a terminal is running something, such as a build, an SSH session, an editor or a job started in the background with `&` or nohup; a shell waiting at its prompt with nothing running does not hold the update back.
- When Tivano cannot quit for a silent update, it no longer tries again every few minutes without telling you: the update is marked as failed and is checked again, or downloaded again, at the next update check.

### Refinements

- TypeSafe Jev decisions mask private keys, common API tokens (including Google and Z.ai keys) and Bearer credentials in what they send, the same way the offline replay does.
- Z.ai uses the same icon as ZCode.

### 简体中文

### 新功能

- 设置 › 文本生成新增“会话标题”选项。“首次命名”保持原有行为；“持续更新”每完成六个回合重新看一次对话，工作方向变了就重新命名，仍然贴切则保留原标题。你自己设置的标题不会被改动。

- 新增快速对话：用全局快捷键（默认 ⇧⌘Space，可在设置 › 快捷键中开启和修改）在任意应用上方呼出极简玻璃输入框。按 ↩ 发送为新对话，位置和模型与普通新对话一致；⌘↩ 发送并打开 Tivano；模型胶囊可为这条消息换模型，展开按钮把草稿带到完整对话。按 esc 或点击别处收起，草稿保留。

- 设置 › 存储新增诊断与更新文件的总量、可清理量和独立清理确认。手动清理会保留最新卡顿报告、当前日志、正在使用的更新及回滚文件和恢复数据；概览计入成功统计的占用，并单独标明恢复补丁。卡顿报告的自动保留仍以 10 份、30 天和 20 MiB 为上限。
- Codex 支持多个账号。设置 › Providers › Codex 会列出每个账号的套餐和用量，可通过浏览器登录添加账号，也可导入 Codex Account Switcher 或 codex-auth 保存的账号。可以手动选择新一轮使用的账号，也可以开启自动切换：某个账号额度用完时，对话会在剩余额度最多的已登录账号上继续；所有账号都用完时，等最早恢复的账号重置后再继续。

### 问题修复

- 清理清单写入中断后，不再阻塞更新文件的统计和清理；仅在隔离目录内没有更新文件时回收未完成的清单。
- Hydra 助手前往侧边栏项目之外的文件夹时，仍归属主对话的项目，不再把该文件夹添加到侧边栏；系统为浅色、聊天为深色时，引用文字也能清晰阅读。
- 终端里有任务在运行（例如构建、SSH 会话、编辑器，或用 `&`、nohup 放到后台的任务）时，自动更新不再静默安装；停在提示符、没有任务运行的 shell 不会拦住更新。
- Tivano 无法为静默更新退出时，不再每隔几分钟悄悄重试：这次更新会标记为失败，等下一次检查更新时重新校验或重新下载。

### 优化改进

- TypeSafe Jev 决策发出的内容会遮蔽私钥、常见 API token（包括 Google 和 Z.ai 的 key）和 Bearer 凭据，与离线回放的处理方式一致。
- Z.ai 改用与 ZCode 相同的图标。

### Thanks

- No outside contributors.

## [2.2.22] - 2026-10-29

### English

### New features

- Settings › About has an Automatically update switch, on by default: a new version downloads and is verified in the background at low priority, then installs silently once Tivano is idle (nothing running, no unsent drafts, no keyboard or mouse use for 10 minutes) and reopens in the background on the chat you had open. Otherwise it installs when you quit; Restart now installs it at once when nothing is running.
- Right-click Shelved projects in the sidebar to give it your own name; an empty name restores the default.
- Hydra heads can work in any folder, including ones that are not Git repositories: the lead names the folder's path, Tivano adds it to the sidebar (creating it when only its parent exists) and the heads change files there in place. System folders are refused.

### Bug fixes

- A Hydra lead chatting on a repository's main checkout while it works in one of that repository's worktrees now sends its heads' changes to that worktree instead of the main checkout.
- Hydra work in a folder that is not a Git repository no longer reports a failed merge or a failed review; it has nothing to merge and the review is marked not applicable.
- After a Hydra job finishes, its chat row in the sidebar no longer shows a fold arrow that opens nothing; the arrow appears only while there are helpers to show.
- Settings › Storage: the confirmation for deleting all archived chats shows the same count as its button, is translated, and no longer scrolls.
- Update & restart now checks again for running work right before it quits, not only when it is clicked.
- Settings › CLI command now says whether the command is installed, and its button reads Install CLI, Reinstall CLI or Repair CLI to match, instead of always Install or repair CLI.

### Refinements

- The sidebar's Tasks heading now sits farther from the projects above it than collapsed projects sit from each other, so it reads as the start of its own group.

### 简体中文

### 新功能

- 设置 › 关于新增「自动更新」开关，默认开启：新版本会以低优先级在后台下载并完成校验，等 Tivano 空闲时（没有运行中的工作、没有未发送的草稿、键盘鼠标 10 分钟无操作）静默安装，并在后台重新打开、回到原来的对话。没等到空闲则在你退出时安装；没有任务在运行时，可点「立即重启」马上安装。
- 在侧栏右键「已搁置项目」可以给它改成自己的名字；名字留空即恢复默认。
- Hydra head 现在可以在任意文件夹里工作，包括不是 Git 仓库的文件夹：lead 指明文件夹路径后，Tivano 会把它加入侧栏（只有上级文件夹存在时会先创建它），head 直接在原处修改文件。系统文件夹会被拒绝。

### 问题修复

- Hydra lead 的对话开在仓库主 checkout、实际却在该仓库某个 worktree 里工作时，head 的改动现在会落到那个 worktree，而不是主 checkout。
- 在非 Git 文件夹里完成的 Hydra 工作不再报告合并失败或审查失败：没有需要合并的内容，审查记为不适用。
- Hydra 任务结束后，侧栏里该对话行不再显示点开为空的展开箭头；只有存在可显示的子代理时才出现。
- 设置 › 存储：删除全部归档对话的确认框现在显示与按钮一致的数量，标题已翻译，也不再出现滚动。
- 「更新并重启」现在会在真正退出前再次确认没有正在运行的工作，而不只在点击时检查。
- 设置 › CLI 命令现在会显示是否已安装，按钮也随之显示为「安装 CLI」「重新安装 CLI」或「修复 CLI」，不再固定为「安装或修复 CLI」。

### 优化改进

- 侧栏「任务」标题与上方项目之间的距离现在大于收起的项目彼此之间的距离，一眼就能看出它是新的一组。

### Thanks

- No outside contributors.

## [2.2.12] - 2026-10-29

### English

### New features

- Settings › Hydra › When the team is done has an Independent review switch (on by default) and a Review models card: choose a first and a second reviewer, each with its provider (Codex or Claude), model and effort. The review uses the first choice when it can run and falls back to the second; the review row names the model and effort that read the changes.

### Bug fixes

- Tivano no longer grows sluggish everywhere (switching chats, scrolling, typing, opening Settings) after a Hydra head's brief arrives while the head is busy. The brief was put back in the head's queue and then refused and put back again without end, keeping the main thread fully busy even with every turn stopped and the window minimised; a message that cannot start now waits in the queue for the running turn to end.
- A message sent with Return while a turn is still stopping no longer replaces the one already waiting to go out: the second waits at the front of the queue. Archiving a chat whose message was waiting for its turn to stop keeps that message in the queue instead of losing it.
- A Hydra head that cannot start (its checkout unavailable, or the library not saving) now ends as failed, so the lead gets its report instead of waiting on a head that shows it is working forever. A head whose project could not be found shows the routing error once rather than again with every message.
- An automatic Hydra merge that keeps failing stops after its retries and says so once, instead of re-running Git and the forge every minute for as long as the app is open. It tries again when the checkout changes or a new request finishes.
- Waiting for a usage limit to reset is cancelled when the chat's model changes, so no hidden wait keeps the Mac awake; a continuation due while the chat is rewinding waits for the rewind instead of being dropped.
- Token usage is saved off the main thread, so the app no longer pauses briefly every couple of seconds while a session runs, a pause that grew with the usage history. MCP server processes left behind by configuration reloads are released.
- Starting Hydra heads no longer stalls the app for a moment: each new head's first save of the library now runs in the background instead of holding the main thread for a whole-library write (about 30 ms each on a library of 3 MB, paid once per head). Turning Hydra off no longer leaves a check running every tenth of a second when a head's status never leaves running.
- The hang watchdog no longer counts the time it spends writing a report as a stall of its own. Under heavy system load it could sample the app every few seconds, which itself made the app stutter; reports are now at most one a minute.

### Refinements

- The sidebar's Focus on today icon is a little larger and its ring is drawn as short rounded dashes, so it no longer looks smaller than Search and the sidebar toggle beside it.

### 简体中文

### 新功能

- 设置 › Hydra › 团队完成后新增「独立审查」开关（默认开启）和「审查模型」卡片：可分别设置首选和次选审查者的服务商（Codex 或 Claude）、模型和推理强度。审查优先使用首选，无法运行时改用次选；审查记录会显示实际使用的模型和推理强度。

### 问题修复

- 修复 Hydra head 在忙碌时收到任务说明后，Tivano 整体变卡（切换对话、滚动、打字、进入设置都卡顿）的问题。任务说明被放回 head 的待发队列后，会被反复拒绝、再放回，形成无限循环，即使所有对话都已停止、窗口已最小化，主线程仍被占满；现在暂时发不出去的消息会留在队列中，等当前回合结束再发送。
- 回合尚在停止时再次按回车发送，不再覆盖已在等待发出的那条消息，后一条会排在队首等待。归档一个有消息正等待回合停止的对话时，该消息会保留在队列中，不再丢失。
- Hydra head 无法启动（工作副本不可用或资料库无法保存）时，现在会以失败结束，lead 能收到它的报告，不再一直显示工作中。找不到项目的 head 只提示一次路由错误，不再每发一条消息就重复提示。
- 持续失败的 Hydra 自动合并在重试用完后会停止并只提示一次，不再在 App 打开期间每分钟重复运行 Git 和代码托管平台的命令。工作副本有变化或新请求完成时会再次尝试。
- 对话的模型更换后，等待用量重置的操作会被取消，不会再有看不见的等待让 Mac 保持唤醒；对话回退期间到点的自动续写会等回退结束再发送，不再被丢弃。
- Token 用量改在后台保存，会话运行时不再每隔两秒短暂停顿（这种停顿会随用量历史增长而加重）。重新加载配置后遗留的 MCP 服务器进程会被释放。
- 启动 Hydra head 时 App 不再短暂停顿：每个新 head 第一次保存资料库改在后台进行，不再占用主线程完整写一遍资料库（资料库约 3 MB 时每个 head 约 30 毫秒）。关闭 Hydra 后，若有 head 的状态一直停在运行中，也不会再留下每 0.1 秒运行一次的检查。
- 卡死检测不再把自己写报告的时间算作卡顿。系统负载高时，它可能每隔几秒就对 App 采样一次，采样本身又会让 App 卡顿；现在报告最多每分钟一次。

### 优化改进

- 侧栏「今日聚焦」图标略微放大，外圈改为圆头短划，不再比旁边的搜索和侧栏按钮显得小一号。

### Thanks

- No outside contributors.

## [2.2.6] - 2026-10-29

### English

### Bug fixes

- Hydra: a head that takes over an earlier request's part gets its name together with the rest of its block, so the team list each head sees names everyone correctly; a head can no longer be sent back while its copy is being removed; and reports from heads that were never asked for the three closing lines are no longer flagged for leaving them out.
- A Hydra lead asked to rework the part of a head from an earlier request no longer stops with a message that the old head's session cannot be resumed: a new head takes that part over with the same files, starting from the changes already in the checkout. The lead is also told which heads belong to the current request, so it rarely tries.
- Finished Hydra heads no longer raise "Could not remove worktree". Once a head's unfinished work is kept as a recovery patch, its copy is removed even though it still holds that work as uncommitted edits.

### Refinements

- Shelved projects open in a panel beside the sidebar instead of expanding the list. The Shelved projects row now looks like a project folder; clicking it shows the shelved projects, whose threads you can browse there without unshelving them. The panel grows with its contents up to most of the window height, then scrolls. The unshelve button uses a simpler, softer arrow.
- Settings › About lists credits without separate link buttons; the Droppy Code attribution keeps its address. The smaller credits are split into Code, Assets and References.

### 简体中文

### 问题修复

- Hydra：接手之前请求那部分工作的新 head 会和同一批的其他 head 一起分配名字，每个 head 看到的团队名单不再错位；head 的工作副本正在删除时不能再被送回返工；从未被要求写三行结尾的 head，汇报不再被标记为格式缺失。
- Hydra 主智能体要求之前请求里的 head 返工时，不再提示旧会话无法续接：改由一个新 head 接手那部分工作，沿用相同的文件分工，并从 checkout 里已有的改动继续。主智能体也会被告知哪些 head 属于当前请求，因此很少再这样尝试。
- Hydra head 完成后不再弹出「无法移除 worktree」。head 未完成的工作保存为恢复补丁后，即使副本里仍有这些未提交的修改，也会被移除。

### 优化改进

- 已搁置项目改为在侧栏右侧的浮层中打开，不再展开列表。「已搁置项目」一行与项目文件夹行样式一致；点击后显示已搁置项目，可以在浮层里浏览其中的对话，不会放回项目。浮层随内容增高，最高接近窗口高度，超出后可滚动。放回按钮改用更简洁柔和的箭头。
- 设置 › 关于中的致谢不再单独显示链接按钮，Droppy Code 署名仍保留其网址；较小的致谢拆分为代码、素材和参考三组。

### Thanks

- No outside contributors.

## [2.2.0] - 2026-10-28

### English

### New features

- Hydra 2.0 leaves Labs and is now simply Hydra, for every chat with Hydra on. The lead decides at every message what goes to heads, set by Settings › Hydra › Delegation (Restrained, Proactive or Aggressive); heads get your request and the team's file split, end their reports with deviations, unfinished work and doubts, and can be sent back to rework their part; another vendor's model reviews the job's changes before it settles. The old design is removed, and with it the switches Send queued follow-ups to heads, Prefer heads for messages and Ask the lead to review heads' changes: queued messages wait for the lead, which always checks the heads' work. A quiet 2.0 tag next to the title in Settings › Hydra marks the version.
- Projects you are not working on can be shelved. Right-click a project, or open its ⋯ menu, and choose Shelve project: it moves into a Shelved group at the end of the project list, which opens and closes in place. Shelved projects keep their threads and their place; the button on a shelved project, or Unshelve project in its menus, puts it back where it was. Working in a shelved project brings it back on its own: sending a message, starting a thread in it, adding the same folder again or moving a thread into it. Opening an old thread or searching leaves it shelved, and a dot on the Shelved row marks unread threads inside. The Shelved row's icon can be changed like a project's.
- Settings › General › Conversation can shelve idle projects automatically after 3, 7 or 14 days without activity in their latest thread. It is off by default. A project with a running, unread or open thread stays put, and one you unshelve by hand starts its idle time again.
- Codex realtime voice leaves Alpha: it is now a regular feature in Settings › General › Realtime voice, off by default and no longer tied to the Alpha switch. If you already had it on in Alpha, it stays on.
- Alpha › Hydra can run a decision model as a shadow test. Turn on Decision model (Jev) and add a TypeSafe API key: TypeSafe Jev then judges each head's report, each job before its review, and how the lead answered the review, and keeps those judgments on this Mac beside what actually happened next. Hydra itself behaves exactly as before. The request, head reports, the lead's replies, review findings and changed file paths with line counts go to TypeSafe; diffs and file contents do not.

### Bug fixes

- Stop now cancels requests still preparing a model or images. Failed question delivery keeps your draft for retry, and reopening a question preserves your choices, text and page.
- File completion refreshes as project files change, reopened image previews pick up replacements, failed previews offer Retry, and streaming Markdown keeps updating during long replies.
- Hydra merges preserve later edits and unrelated staged changes; conflicting checkout synchronization leaves working files unchanged. Dirty head copies and unreadable histories retain their recovery data, while successful merges clean up temporary recovery records. Hydra review and voice connection/teardown also block updates while active.
- The license and notices in Settings › About read as paragraphs again, instead of breaking at every line of the source files.

### Refinements

- The Credits in Settings › About are one card with clearer weight: Droppy Code leads, Zeron, SwiftTerm and the thinking-orbs engine follow with what each brought, and smaller code, assets and references are grouped below. Links are quieter until hovered, and the Git logo by Jason Long and Simple Icons are now credited in the notices.
- Large-image preparation runs in the background with resized payloads. Long-thread saves reuse one directory listing instead of checking every historical turn file separately, and completed Hydra landings no longer prevent idle runtime cleanup.

### 简体中文

### 新功能

- Hydra 2.0 结束实验阶段，成为唯一的 Hydra，所有开启 Hydra 的对话都使用它。主智能体在每条消息时决定哪些工作交给 heads，程度由设置 › Hydra › 委派（克制、积极、激进）决定；heads 会收到你的原始请求和团队的文件分工，回报末尾写明偏离、未完成和不确定之处，也可以被送回返工；任务收尾前由另一家厂商的模型审查改动。旧设计已移除，「把排队的后续消息交给 heads」「消息优先交给 heads」「让主智能体审查 heads 的改动」这几个开关也随之移除：排队消息等待主智能体处理，主智能体总会检查 heads 的工作。设置 › Hydra 标题旁新增一个低调的 2.0 标记，用来表明版本。
- 暂时不看的项目可以搁置。右键项目或打开它的「⋯」菜单，选择「搁置项目」，项目会收进项目列表末尾的「已搁置」分组，点击即可原地展开或收起。搁置的项目保留全部对话和原来的位置；点搁置项目上的按钮，或在菜单里选「放回项目列表」，它会回到原处。在搁置的项目里开始工作会自动放回：发消息、新建对话、再次添加同一文件夹，或把对话移进去。打开旧对话或搜索不会改变搁置，「已搁置」行上的圆点提示其中有未读对话。「已搁置」行的图标可以像项目一样更换。
- 设置 › 通用 › 对话可以在项目最近的对话闲置 3、7 或 14 天后自动搁置项目，默认关闭。有对话正在运行、未读或正打开的项目不会被搁置，手动放回的项目会重新计算闲置时间。
- Codex 实时语音结束 Alpha 阶段，成为正式功能，位于设置 › 通用 › 实时语音，默认关闭，不再受 Alpha 总开关控制。已在 Alpha 中开启的用户会保持开启。
- Alpha › Hydra 新增决策模型影子测试。打开「决策模型（Jev）」并填入 TypeSafe API key，TypeSafe Jev 会评判每个 head 的回报、每个任务进入审查前的风险，以及 lead 对审查意见的处置，并把这些判断和之后的实际结果一起保存在这台 Mac 上。Hydra 本身的行为不变。发送给 TypeSafe 的内容包括用户请求、head 回报、lead 的回复、审查意见，以及改动文件的路径和增删行数，不包括 diff 和文件内容。

### 问题修复

- Stop 可以取消仍在准备模型或图片的请求。问答投递失败会保留草稿供重试，重新打开问答也会恢复选择、文字和页码。
- 文件补全会随项目文件变化刷新，重新打开图片预览能读取替换后的内容，预览失败可以重试，长回复中的 Markdown 持续更新。
- Hydra 合并保留后续编辑和无关暂存修改；checkout 同步遇到冲突时不改写工作文件。有修改的 head 副本和不可读历史保留恢复资料，成功合并则清理临时恢复记录。Hydra 评审及语音连接、收尾期间也会阻止更新。
- 设置 › 关于中的许可证与第三方声明恢复按段落显示，不再在原文件的每一行处断开。

### 优化改进

- 设置 › 关于中的致谢合为一张层次分明的卡片：Droppy Code 居首，Zeron、SwiftTerm 与 thinking-orbs 动画引擎随后并注明各自贡献，较小的代码、素材与参考分组列在下方。链接平时更低调，悬停时才突出；第三方声明补充了 Jason Long 的 Git Logo 与 Simple Icons。
- 大图在后台处理并缩小发送载荷。长对话保存复用一次目录枚举，不再逐个查询历史回合文件；Hydra 落地完成后，对话运行时可以正常闲置回收。

### Thanks

- No outside contributors.

## [2.1.20] - 2026-10-28

### English

### New features

- ZCode joins the agent CLIs. Tivano drives the CLI bundled inside the ZCode app, with your ZCode plugins, skills and hooks, and signs it in with the GLM Coding Plan key from Settings › Providers › Z.ai. Its GLM models and Low / High / Max reasoning, streamed replies and reasoning, tool rows with file diffs, subagents as agent rows, approvals and questions, interrupt, resume and usage all work in Tivano; a subagent's own tool calls stay with it instead of landing as untitled rows between the reply's paragraphs. Images are not supported yet.

### Bug fixes

- Clicking the Hydra mark in a chat with Hydra switched off opens its switch, instead of a note saying Hydra is on.

### Refinements

- Hydra 2.0 has a third delegation choice, Aggressive, and each choice now says what it trades. With all three the lead decides at the start of every message, follow-ups included, which parts go to heads, and audits and reviews you ask for can go to heads that only read and report.
- Chat text has more room to breathe: lines and paragraphs are spaced more generously and the same way everywhere, whether a reply is streaming or finished. A head named in a reply no longer makes its line taller, the replies of a finished turn sit a paragraph apart, and a finished turn no longer leaves an extra gap above what follows it.
- Provider icons share one optical size everywhere they appear: each mark is centred and sized by its outline and ink weight, so small marks such as omp, Z.ai and MiniMax no longer look shrunken and solid ones such as ZCode, Command Code and OpenCode no longer look oversized.

### 简体中文

### 新功能

- 新增 ZCode。Tivano 直接驱动 ZCode 应用内置的 CLI，沿用你在 ZCode 中的插件、skills 和 hooks，并使用 设置 › Providers › Z.ai 中的 GLM Coding Plan key 登录。支持 GLM 模型与 Low / High / Max 思考档位、流式回复和思考过程、带文件 diff 的工具记录、子智能体（各占一行显示）、审批与提问、中断、恢复会话和用量统计；子智能体自己的工具调用归在它名下，不再以无标题的行插在回复段落之间。暂不支持图片。

### 问题修复

- 在关闭了 Hydra 的对话中点击 Hydra 标记，会直接打开开关，不再弹出“Hydra 已开启”的说明。

### 优化改进

- Hydra 2.0 新增第三档委派倾向“激进”，每一档都会说明各自的取舍。三档下，主智能体都会在每条消息（包括“继续”这类追问）开始时决定哪些部分交给 heads；你要求的审计和审查也可以交给只读不改的 heads。
- 对话正文更舒展：行距和段距加大，并且无论回复正在输出还是已完成都保持一致。回复中提到的 head 不再把所在行撑高，已完成轮次的多条回复之间按段距排列，已完成轮次下方也不再多出一段空白。
- 服务商图标在所有出现的位置统一了视觉大小：每个图标按轮廓和笔画分量居中、定尺寸，omp、Z.ai、MiniMax 等小图标不再显得过小，ZCode、Command Code、OpenCode 等实心图标也不再显得过大。

### Thanks

- No outside contributors.

## [2.1.15] - 2026-10-27

### English

### Refinements

- With Hydra 2.0 on, Settings › Hydra no longer shows Ask the lead to review heads' changes: the lead always checks the heads' work and another vendor's model may review it. The automatic merge switch is now Commit and merge automatically when done, and says what happens with it off and on.

- Hydra 2.0 holds together across a whole job. A message you send while heads are out joins the same job, heads that wait for a free slot stay with the job that sent them, and a job that ends in a failed or stopped turn, a relaunch or Hydra switched off is closed and its copies released, keeping any work that did not land. Voice calls run Hydra 2.0 too.
- Hydra 2.0's review now covers what the job itself changed in every checkout it worked in, including heads that worked in the shared checkout, and leaves out edits that were there before. While it runs, the timeline shows Independent review by …, and its findings appear on their own.
- Head reports show their deviations, unfinished work and uncertainties, and say when a head reported open points or did not follow the report format. A head of a job still under way is sent back through the lead rather than from its own composer.
- Hydra 2.0's instructions to the lead are about half as long: merge, review and report rules come with the turns that need them, other projects are listed by name, sessions that already get the whole policy with each message no longer get a second reminder, and heads lose pacing rules written for slower models.
- Hydra's descriptions in Settings match Hydra 2.0 when it is on, and Hydra no longer routes heads by a pair's head profiles, which had no editor: saved profiles stay in the pair but no longer change a head's model.

### Bug fixes

- Remote MCP no longer fetches a client's metadata from a host name that resolves into this Mac's private network: every address the name resolves to must be public.
- With Hydra 2.0, two heads can no longer be given the same file under different path spellings, a mistyped head name in a rework request no longer uses up a round of heads, reworked heads count against the heads-at-once limit and return to the panel, and clearing finished heads no longer deletes copies a rework still needs.

### 简体中文

### 优化改进

- 开启 Hydra 2.0 后，设置 › Hydra 不再显示“要求主智能体审查子智能体的改动”：主智能体总会检查 heads 的工作，另一家服务商的模型也可能审查。自动合并开关改名为“完成后自动提交并合并”，并说明关闭和开启时分别会发生什么。

- Hydra 2.0 在整个任务中保持一致：heads 工作期间你发的消息会并入同一任务；等待名额的 head 仍归属派出它的任务；任务因回合失败或被停止、应用重启、关闭 Hydra 而结束时会被收尾并释放副本，未落地的工作会保留。语音通话也使用 Hydra 2.0。
- Hydra 2.0 的审查现在覆盖本任务在每个工作区中的实际改动，包括在共享工作区工作的 heads，并排除任务开始前已有的改动。审查进行时，时间线会显示“Independent review by …”，审查结果单独显示。
- head 的回报会显示偏差、未完成的工作和不确定项，并标出报告了待处理问题或未按格式回报的 head。仍在进行中的任务里的 head，需通过主智能体让它返工，而不是在它自己的输入框里发消息。
- Hydra 2.0 给主智能体的指令缩短了约一半：合并、审查和回报的规则只在需要的回合出现，其他项目只列名称；每条消息都已附带完整规则的会话不再重复提醒；heads 也去掉了为较慢模型写的节奏规则。
- 开启 Hydra 2.0 时，设置中 Hydra 的说明文字随之更新；Hydra 不再按组合中没有编辑入口的 head profiles 分派 heads：已保存的配置仍保留在组合中，但不再改变 head 使用的模型。

### 问题修复

- 远程 MCP 不再从解析到本机私有网络的主机名获取客户端元数据：该名称解析出的每个地址都必须是公网地址。
- 在 Hydra 2.0 中，同一文件换一种路径写法也不会再分给两个 head；返工请求写错 head 名称不再消耗派发轮数；返工的 head 计入同时运行上限并回到面板；清除已完成的 heads 不再删除返工仍需要的副本。

### Thanks

- No outside contributors.

## [2.1.8] - 2026-10-26

### English

### New features

- Settings › Storage (formerly Archive) shows how much space Tivano uses on this Mac, split into chats, archived chats and worktrees. Each worktree lists who uses it and how much is dependencies and build output; Free up space deletes just the build files, or an unused worktree whose branch and commits stay. Archived chats are managed on the same page, and deleting one can take its worktree with it.
- Alpha › Remote MCP lets cloud agents such as Muse or Grok Bot control Tivano over MCP through a tunnel you run. Tivano listens on this Mac only, each agent signs in with OAuth and needs your approval in Tivano once, and connected agents can be disconnected at any time. Agents can list and read chats, create chats and send messages; approvals and questions inside chats still wait for you unless you turn on Run remote threads without approval. Off by default.

### Refinements

- With Hydra 2.0 on, Settings › Hydra replaces the two message switches with one choice of how much heads take on: Restrained gives heads parallel pieces, heavy reading and larger self-contained pieces as the job calls for them; Proactive prefers to hand them whatever the lead can brief on its own, single edits included, while the lead keeps small or delicate pieces. Every message now goes to the lead, which decides what the heads take.

### Bug fixes

- Hydra 2.0's review is no longer lost when the lead is busy as it finishes: its findings reach the lead at the end of the lead's next turn. The job record now also keeps how many findings the lead accepted, whether the lead ran a build, and the edits it made after the heads' reports.

- A pinned DeepSeek Harness model no longer switches between "V4.1 Flash" and "V4.1 Flash · DeepSeek account" depending on what the last model listing held: the route is named only where the same model also appears on another route.

### 简体中文

### 新功能

- 设置中的“归档”改为“存储空间”：显示 Tivano 在此 Mac 上的占用，分为聊天、已归档的聊天和 worktree。每个 worktree 会注明谁在使用、其中多少是依赖和构建产物；“释放空间”可只删除构建文件，或删除无人使用的 worktree（分支和提交保留）。已归档的聊天也在同一页管理，删除时可一并删除它的 worktree。
- Alpha › 远程 MCP：Muse、Grok Bot 等云端代理可通过你自己运行的隧道，以 MCP 控制 Tivano。Tivano 只在本机监听，每个代理通过 OAuth 登录，并需先在 Tivano 中获得你的一次批准；已连接的代理可随时断开。代理可以列出和读取对话、新建对话和发送消息；对话中的审批和问题仍需你处理，除非开启“远程对话免审批运行”。默认关闭。

### 优化改进

- 开启 Hydra 2.0 后，设置 › Hydra 里的两个消息开关换成一个选项：heads 承担多少工作。“克制”按需把可并行的部分、大量阅读和较大的独立部分交给 heads；“积极”会优先把能单独写清任务的部分交给 heads，单项修改也包括在内，细小或要求精细的部分仍由主智能体处理。所有消息都先交给主智能体，由它决定哪些交给 heads。

### 问题修复

- Hydra 2.0 的审查结果不再因审查完成时主智能体正忙而丢失：它会在主智能体下一轮结束时送达。任务记录现在也会保存主智能体采纳了几条意见、是否运行过构建，以及在 heads 回报后做了多少修改。

- 已固定的 DeepSeek Harness 模型不再因最近一次模型列表的内容，在“V4.1 Flash”和“V4.1 Flash · DeepSeek 账号”之间来回切换：只有同一处也出现该模型的另一条线路时，才会注明线路。

### Thanks

- No outside contributors.

## [2.1.1] - 2026-10-26

### English

### Bug fixes

- DeepSeek Harness no longer turns desktop profiles off and warns in every chat each time the DeepSeek Harness app updates: Tivano checks each new version once and keeps loading the profile whenever it fits. Only a version that really changed what Tivano reads runs without the profile, with one notice for that version.

### 简体中文

### 问题修复

- DeepSeek Harness 应用每次更新后，不再在每个对话中关闭桌面配置并提示版本不一致：Tivano 会对每个新版本检测一次，兼容时照常加载桌面配置；只有确实改变了 Tivano 所依赖内部结构的版本才会不加载桌面配置，且该版本只提示一次。

### Thanks

- No outside contributors.

## [2.1.0] - 2026-10-26

### English

### New features

- Settings › Alpha has Hydra 2.0. With it on, every new request in a Hydra chat runs a new team design: the lead keeps judgement and does tightly coupled work itself, each head gets your request verbatim and the team's file split, reports its deviations and open points, and can be sent back to rework its part, and a model from another vendor reviews the changes before they merge. A Hydra pair can say what its heads are good at. Turning it off returns new requests to the current Hydra.

### Refinements

- Settings › Alpha gives each feature a section of its own: Realtime voice, and Local control with the CLI command beside it.

- The middle of a head's Hydra panel, its task and progress bar, now moves the panel too, so there is a large area to drag it by while the name keeps opening the chat.

- When DeepSeek Harness has both a signed-in DeepSeek account and an API key, Settings › Models lists each route's models under its own heading, account first as the DeepSeek Harness app does, instead of suffixing every model name; the picker and menus name the route beside the model.

- A head's name at the top of its Hydra panel opens that head's chat with a click, showing a small chevron under the pointer, and dragging it still moves the panel. Right-clicking the panel offers opening the chat, stopping the head, popping it out or back, and dismissing the panel.

### 简体中文

### 新功能

- 设置 › 实验室新增 Hydra 2.0。开启后，Hydra 对话里的每条新请求都使用新的团队设计：主智能体负责判断，亲自处理相互耦合的工作；每个 head 会收到你的原话和团队的文件分工，汇报偏差和待决问题，也可以被要求返工自己负责的部分；改动合入前由另一家服务商的模型审查。Hydra 组合可以注明 heads 擅长什么。关闭后，新请求恢复为当前的 Hydra 工作方式。

### 优化改进

- 设置 › 实验室按功能分区：实时语音，以及本地控制（CLI 命令放在同一分区）。

- Hydra 卡片中间显示任务和进度条的区域现在也可以拖动卡片，拖动区域更大；点击名称仍会打开对话。

- DeepSeek Harness 同时登录 DeepSeek 账号并配置 API 密钥时，设置 › 模型按线路分组列出模型，账号线路在前，与 DeepSeek Harness 应用一致，不再在每个模型名后加后缀；模型选择器和菜单在模型旁注明所走线路。

- 单击 Hydra 卡片顶部的子智能体名称即可打开它的对话，悬停时会显示一个小箭头；拖动名称仍可移动卡片。在卡片上右键可打开对话、停止子智能体、弹出或放回卡片，以及收起面板。

### Thanks

- No outside contributors.

## [2.0.23] - 2026-10-25

### English

### Bug fixes

- Update & restart no longer stays greyed out after every chat has finished: a chat whose session was still starting, or a finished local-control request, could leave it waiting for good.

### Refinements

- When an update has to wait, Settings › About lists the chats it waits for and why (running, starting, landing Hydra work, background tasks, helpers at work, a usage-limit wait), each with a button to open it, and the dimmed button now shows a tooltip.

### 简体中文

### 问题修复

- 所有对话都结束后，“更新并重启”不再一直置灰：之前若某个对话的会话正在启动，或一次本地控制请求刚完成，按钮可能一直保持等待状态。

### 优化改进

- 更新需要等待时，设置 › 关于会列出正在等待的对话及原因（运行中、启动中、合入 Hydra 工作、后台任务、子智能体工作中、等待额度重置），每条都可直接打开；变暗的按钮也会显示提示。

### Thanks

- No outside contributors.

## [2.0.22] - 2026-10-25

### English

### New features

- The global "Continue after a usage limit" setting is gone. When Claude, Codex, OMP or Command Code stops because its usage limit is spent, a tab on that chat's composer shows when the limit resets and offers to continue automatically then. You can take back that choice, and the chat never waits unless you ask it to.
- A Hydra pair whose lead or heads run on DeepSeek Harness shows an Agent mode picker for them in its editor: a chat that joins the pair takes the lead's mode, which you can still change in the chat afterwards, the way a pair's effort works, and heads on DeepSeek Harness start in the mode you pick instead of always Standard.

### Bug fixes

- In performance mode, the Hydra team panel and a popped-out head keep a solid surface and a thin edge, instead of losing their outline and blending into the chat behind them.

- Hydra no longer tells the lead a provider is broken when a head hits a rate limit, a dropped connection or another passing error, or when other heads on that provider succeeded in the same batch.
- DeepSeek Harness chats start even when the DeepSeek Harness app is a version Tivano does not support: desktop profiles are off for that chat, and a notice says so.
- With Hide outdated models on, searching the composer's model picker finds every model again, as Settings already did.
- DeepSeek Harness sessions and Hydra heads use the CLI bundled with the DeepSeek Harness app when it is installed, instead of an older npm `dsh` that happens to be first on PATH; when the CLI in use cannot load the desktop profile, the error names its path.
- DeepSeek Harness no longer fails to start after you change the theme or dismiss the welcome notice in the DeepSeek Harness app; desktop-only settings in its profile are skipped, and a plugin file that no longer exists is reported by name.
- MCP servers reach ACP agents such as DeepSeek Harness with their command's full path, so a bare `npx` no longer rejects the whole session; a server whose command is not found is skipped with one notice instead.

### Refinements

- Switching to a chat with Hydra or helper panels lays them and the conversation out in place instead of sliding them there, and a head's own panel keeps its corner when other heads arrive or leave.

- Settings › Providers finds new versions of more agent CLIs and updates more of them in place: Antigravity installed with its official installer (with `agy update`), Cursor, OpenCode's new `@opencode/cli` package, Codex and Pi installed with their official installers, Grok's `agent` launcher and its npm package, and the DeepSeek Harness desktop app's own update channel, which Tivano reports but leaves to the app.

- In Today focus, thread titles run up to the project or task name beside them instead of stopping where the longest name would end, so short names leave the titles nearly as long as in the full list.

- Settings › General no longer shows the Token activity heatmap.
- Images that agents send are decoded and saved off the main thread, so a large screenshot no longer stalls the window.
- The model picker keeps its trimmed list between renders instead of rebuilding it on every keystroke.
- Full access is marked with a checked shield instead of a key, and the permission, attach and voice buttons under the composer share one round hover and highlight instead of an oval attach button.

- When Hydra heads fail before doing any work, the lead hears one cause per provider instead of a separate failure for each head, and is told that sending heads to that provider again would fail the same way, so it takes over their parts and tells you what to fix instead of retrying.
- Removing a model group in Settings › Models is now called Ungroup, since it keeps the models and only takes the group away, and a new group you leave unnamed is called Group.
- In the model picker, Recent, Pairs, Models and the Other models fold now read bolder and slightly larger than your group titles, so the sections and the groups inside them are easier to tell apart.
- Opening and closing Settings stutters far less: frames over 50 ms during the slide dropped by about two thirds, and closing settles about 25 ms sooner.
- Switching threads settles about 10 ms sooner, threads under the pointer and beside the selection load their history first, and scrolling a very long thread no longer gets slower the further back you go.
- Opening a long thread for the first time freezes far less: frames over 100 ms while it opens are about halved and it costs about a quarter less work, because mentions are found with a byte search, the Hydra block check no longer rebuilds its pattern for every reply, and the history above the screen lands 12 turns at a time instead of 24.

### 简体中文

### 新功能

- 全局的“额度恢复后继续”设置已移除。Claude、Codex、OMP 或 Command Code 因额度用完而停止时，该对话输入框上的标签页会显示恢复时间，并提供恢复后自动继续的选项。你可以撤销这个选择，对话只会在你要求时等待。
- Hydra 组合的领队或子代理使用 DeepSeek Harness 时，编辑器会为其显示“代理模式”选择器：对话进入组合时采用领队的模式，之后仍可在对话中手动修改，与组合的推理强度一致；DeepSeek Harness 上的子代理按所选模式启动，不再固定为标准模式。

### 问题修复

- 性能模式下，Hydra 团队面板和弹出的子智能体卡片保留实色底和细边框，不再失去外框、与后方对话融为一体。

- Hydra 子代理遇到限流、连接中断等临时错误，或同一批里同一服务商的其他子代理已经成功时，不再告诉主代理该服务商已损坏。
- DeepSeek Harness 应用的版本与 Tivano 支持的版本不一致时，对话仍能启动：本次对话不启用桌面配置，并会给出提示。
- 开启“隐藏过时模型”后，在输入框的模型选择器中搜索也能找到全部模型，与设置页一致。
- 已安装 DeepSeek Harness 应用时，DeepSeek Harness 会话和 Hydra 子代理改用应用自带的 CLI，不再误用 PATH 上靠前的旧版 npm `dsh`；当前 CLI 无法加载桌面配置时，报错会写明它的路径。
- 在 DeepSeek Harness 应用中切换主题或关闭欢迎提示后，DeepSeek Harness 不再启动失败：配置中仅属于桌面端的设置会被跳过，已不存在的插件文件会按名称报错。
- MCP 服务器以命令的完整路径传给 DeepSeek Harness 等 ACP 代理，裸 `npx` 不再导致整个会话被拒绝；找不到命令的服务器会被跳过并提示一次。

### 优化改进

- 切换到带有 Hydra 或子智能体卡片的对话时，卡片和对话内容直接出现在最终位置，不再滑动过去；其他子智能体加入或离开时，已弹出的卡片保持在原来的角落。

- 设置 › 服务商能发现更多智能体 CLI 的新版本，并在应用内更新其中更多 CLI：官方安装器安装的 Antigravity（通过 `agy update`）、Cursor、OpenCode 的新包 `@opencode/cli`、官方安装器安装的 Codex 和 Pi、Grok 的 `agent` 启动器及其 npm 包；DeepSeek Harness 桌面版按其自身的更新频道提示新版本，更新仍交给桌面应用。

- “今日聚焦”中，会话标题延伸到右侧项目或任务名之前，不再按最长名称预留空间；名称较短时，标题长度接近普通列表。

- 设置 › 通用中不再显示 Token 活动热力图。
- 代理发来的图片改在后台解码和保存，大截图不再让窗口卡住。
- 模型选择器会保留裁剪后的列表，不再每敲一个字就重新计算。
- “完全访问”的图标由钥匙改为带勾的盾牌；输入框下方的权限、附件和语音按钮统一为相同的圆形悬停与高亮，附件按钮不再是椭圆形。

- Hydra 子代理在开始工作前就失败时，主代理会按服务商收到一条合并的原因，不再逐个子代理报失败，并被告知再派给同一服务商也会以同样方式失败；它会自己接手这部分工作并告诉你需要修复什么，而不是反复重试。
- 设置 › 模型中的“移除分组标题”改称“解散分组”，因为它只移除分组、保留其中的模型；新建分组不填名称时，名称为“分组”。
- 模型选择器中，“最近”“组合”“模型”和“其他模型”标题比你的分组标题更粗、字号略大，分区与其中的分组更容易分辨。
- 打开和关闭设置时的卡顿明显减少：滑动过程中超过 50 毫秒的卡帧减少约三分之二，关闭后约快 25 毫秒恢复。
- 切换会话约快 10 毫秒恢复；鼠标悬停的会话和当前会话两侧的会话会优先预加载历史；在很长的会话里往回翻得越远，滚动也不再越慢。
- 第一次打开长会话时的卡顿明显减少：打开过程中超过 100 毫秒的卡帧约减半，工作量约少四分之一。原因是提及名字改用字节查找，检查 Hydra 委派块时不再为每条回复重新编译正则，屏幕上方的历史一次装载 12 轮而不是 24 轮。

### Thanks

- No outside contributors.

## [2.0.6] - 2026-10-23

### English

### New features

- Hide outdated models, on by default in Settings › Models, keeps model pickers short: each vendor shows its three newest versions across all your providers, models listed once per effort or Fast become one row, and Devin's Fusion pairings fold their efforts into one row each, keep only the newest leads and sidekicks, and sit in their own group. Chosen, default, recent, Hydra and in-use models always show, and search still finds everything.
- Pi's models from several accounts of one service appear once.

### Bug fixes

- Codex signed in with an API key stays recognised as signed in after Codex 0.164 changes its login status wording.

### Refinements

- Antigravity, Pi and MiniMax Code use their official colour logos, matching the other branded providers in menus and settings.
- The default model picker in Settings › New chat offers two clearly separated choices, Last selection and Custom model, with a checkmark on the one in use and all labels aligned.

### 简体中文

### 新功能

- 设置 › 模型新增“隐藏过时模型”，默认开启，让模型选择器更简洁：参照你所有服务商的模型，每个厂商只显示最新的三个版本；按推理强度或 Fast 分列的同一模型合为一行；Devin 的 Fusion 组合按推理强度合并，只保留最新的主模型和副模型，并单独成组。已选择、默认、最近使用、Hydra 引用和正在使用的模型始终显示，搜索仍可找到全部模型。
- Pi 中同一服务多个账号的模型只显示一次。

### 问题修复

- Codex 0.164 更改登录状态文案后，使用 API key 登录的 Codex 仍能被正确识别为已登录。

### 优化改进

- Antigravity、Pi 和 MiniMax Code 改用官方彩色标志，在菜单和设置中与其他品牌服务商保持一致。
- 设置 › 新对话的默认模型选择器分为“上一次选择”和“指定模型”两项，当前使用的一项带勾，标签统一左对齐。

### Thanks

- No outside contributors.

## [2.0.0] - 2026-10-22

### English

### New features

- New chats can follow the recent model or use a fixed provider and model, and either follow the latest chat's location or start in Tasks. Explicit project creation and project Hydra presets keep their priority.
- MiniMax Code is available as a CLI provider, using its existing Token Plan login or configured API key. Choose the model's advertised reasoning levels, with the official MCODE vector logo in settings and the composer.
- Keepsakes in Settings preserves an Early Supporter keepsake on this Mac. Open it to see its line drawing up close, then tap the drop of light hanging above the card: it falls along the ribbon onto the ring and the colour spreads from there across the card, which turns over once to show its back. Open it again any time to read its story and earned date, and click to flip it. The earned timestamp is stored in the edition's app data and Keychain; recovery keeps the earlier timestamp. No account or email binding is required.
- Cursor Origin repositories can open and merge pull requests with the origin CLI. Source control settings show its sign-in status.
- Archive search and chat-type and project filters make archived chats easier to find. Chats are grouped by project, and Delete all applies to the filtered selection.
- Control Tivano from the CLI with Local control in Alpha, off by default. Manually install the command-line entry to browse projects, chats and history, create regular chats, send or continue tasks in idle chats, interrupt active tasks, and read or change a limited set of settings. You can also call it over SSH using the same macOS account; Tivano must already be running with local control enabled.
- Skylight brings a weather doll to the sidebar, reflecting running, waiting, completed and failed chats. It is drawn as an engraved specimen plate: corner brackets and digit-free ruler ticks frame the doll, a fine crescent shades its head, and a small engraved tag beside it names the weather (Still, Breeze, Overcast, Fair, Drizzle). While awaiting input, a hairline thought cloud drifts in; wind sways the doll and its tag downwind and makes the skirt billow like cloth, and in rain the cloth wilts. The plate's title starts a new chat, and the whole plate highlights on hover and responds to a click. The Thread list title row is gone: focus and search move next to the sidebar button. Turn it off in Appearance > Main Interface to keep a compact new-chat button. Animation pauses when hidden. Skylight hides itself in Performance Mode, and its setting shows it is unavailable there.
- Today focus: the today-ring button to the left of search at the top of the sidebar shows only threads active since midnight today in your time zone, newest first, each labeled with its project or Task in place of the time (the time stays in the tooltip). Click again to return to Projects and Tasks.
- The sidebar separates Projects and Tasks. Start a task without choosing a project, with its own persistent workspace, or choose the project for a new chat before sending its first message. New chats remember the current project or task context.
- The default model in Settings › New chat can also set a reasoning effort, which new chats start with.
- Name a worktree's branch when you create it from the branch menu, prefilled from the chat title, and rename it later with Rename branch…. Names may use letters (Chinese included), digits and - _ . / up to 60 characters; renaming a pushed branch asks first, since the remote branch and any pull request keep the old name.

### Bug fixes

- MCP secrets no longer appear in process arguments, generated MCP config files are readable only by you, and the local MCP proxy rejects requests from web pages.
- Copilot requests time out, stopping a reply has a forced-close backstop on every ACP provider and Copilot, and approval cards left by an exited provider are cleared.
- A library missing its core lists stays read-only instead of being overwritten, recovery saves once, damaged turn files are set aside instead of failing every save, and changes made while MCP shuts down are written on quit.
- The MCP guide panel no longer swallows Escape from other windows, Push is disabled on a detached checkout, icon-only buttons have VoiceOver labels, and duplicate entries no longer crash the Models page.
- Chats with damaged workspace records remain in the library, with the affected workspace blocked from running. Recovery preserves the original file and damaged records before saving; repaired chats are not counted as skipped.
- Project counts in the sidebar only count the chats it shows, no longer helpers or Hydra heads. DeepSeek Harness and other ACP providers no longer report that models could not load when they did.
- Tool titles, context-compaction notices and agent-process errors from Codex, Command Code, ACP and OpenAI-compatible providers now appear in Chinese when the app language is Chinese.
- While chats are running, About's install-update button is disabled with a tooltip and becomes available when they finish. A provider that does not start within 90 seconds now fails the turn with a message so it can be sent again.
- The local MCP proxy limits concurrent connections and request read time, ends upstream forwarding when the local client disconnects, and no longer reports a failed stream as a clean end.
- MiniMax Code no longer leaves Tivano's permission mode in mcode's global config: Tivano records your own mode before changing it and restores it when its last MiniMax session ends, also after a crash. Model probes no longer touch it, and one failing model no longer fails the whole MiniMax catalog.
- Deleting an unfinished or unlanded Hydra head now keeps its work as a patch and removes its worktree instead of leaving an orphaned copy.
- Deleting a chat while a CLI task starts in it releases that task, so quitting and updating are no longer blocked; finished external turns no longer recreate a deleted chat's file.
- A model picked while the catalog loads is no longer replaced by the default, and reverting a chat with duplicate entries no longer crashes.
- Expanded work groups in the tree activity view stay open when new replies arrive and keep their page when scrolled back.
- Skylight stops animating while the sidebar is collapsed or covered by Settings, and count changes no longer restart its loop. An expanded keepsake no longer drifts when the Settings page scrolls.
- Keepsakes are not granted or overwritten while Keychain cannot be read; damaged copies are backed up before repair. A ready CLI worktree whose checkout is missing fails instead of running in the project folder.
- The default-model picker opens one provider's models at a time, keeps cached models usable when refresh fails, and shows complete errors with a retry action.
- Claude and Copilot stop before sending when permission changes cannot be confirmed; Pi stops when its permission gate cannot be saved. Copilot actions that need approval now reach the approval UI instead of sending a null decision.
- Add to reply now quotes the text selected when its menu opens, falling back to the full message only when no valid selection belongs to that message. Different fragments can be quoted separately, while duplicate fragments are ignored.
- MiniMax Code 0.6.12 Token Plan sessions avoid invalid empty model variants. Model changes clear unavailable reasoning levels, and startup failures appear once with actionable guidance.
- Recognize OpenCode's newer credential table, clarify Z.ai's GLM Coding Plan key requirements, and preserve Command Code's credit-error details.
- The built-in terminal selects a genuinely monospaced font, keeping Latin characters, Chinese text and the cursor aligned.
- Offline source-directory migration preserves file permissions and empty directories when run by a private background task, including when restoring local changes or rolling back.
- An interrupted checkout migration can restore local edits before its recovery worktree exists, and briefly waits for transient repository access to finish before checking the frozen snapshot again.
- Migration verification leaves Git's index unchanged, avoiding false alarms from its own file-stat refreshes.
- API keys are no longer saved unencrypted when the Keychain refuses them. Settings shows the failure, keys an earlier version left unencrypted move into the Keychain, and a key read from your shell environment is labeled as such.
- A library file with a few unreadable entries loads everything else, keeping the original and the unreadable entries in separate files; a damaged file falls back to the copy saved at the last launch.
- Fixed queued follow-ups churning while a local-control task waited, headings and lists keeping old formatting when only their structure changed, stopped API replies being recorded as complete, multi-line events in OpenAI-compatible streams, and conflict file names with unusual characters after a Hydra landing.
- Performance Mode no longer turns Clearer glass off permanently.
- DeepSeek Harness no longer fails to load models or start chats with “Internal error” when its desktop profile includes the Inspector plugin; Tivano drops plugins that need desktop-only services. Its errors now include the underlying reason.
- Collapsing or opening the sidebar no longer flashes a second sidebar button at the window's left edge.
- Locally packaged Release builds no longer carry Xcode's debugger entitlement, and keep microphone access for voice input through explicit Release entitlements.

### Refinements

- Skylight skips its status scan while hidden, and status, activity-tree and working-indicator summaries now use a single pass, reducing main-thread work.
- After downgrading from 2.0 to 1.x, standalone tasks disappear from the sidebar; their data stays on disk and returns after upgrading again.
- Settings pages breathe more: sections sit further apart, each provider and model group reads as its own unit, and headers stay close to what they title. About gains a Version information heading, and a new release's card pushes the rest down instead of leaving a gap. Popovers keep their compact spacing.
- Theme names always show their English names, and provider cards show version and update notes as plain secondary text without orange or bold.
- Project icons now offer 155 curated emoji in eight categories, with Chinese and English keyword search, search examples and a clear no-results message.
- Text generation settings now sit in General above Power. GitHub repository cloning and its entry points have been removed; GitHub sign-in remains available.
- Local packages, install backups and product captures now stay outside source checkouts. Each capture uses a fresh output directory without clearing earlier runs; design candidates and historical deliveries are archived separately from maintained assets.
- Projects and Tasks each collapse from their headers and remember their state. Sidebar section headers share one type style and aligned left and right edges, with tighter spacing between sections. Use the + beside Projects to add a project; the bottom Add project row is removed. Tasks are no longer grouped by day. The sidebar toggle is smaller inside the sidebar and keeps its round tray in the toolbar when the sidebar is hidden.
- Project names in new chats use the theme color to make switching clearer. Edit project icons from the sidebar context menu; existing icons are preserved, and the old project activation and marks settings are removed.

- Cached chats keep their layout while hidden, avoiding repeated message measurement when the sidebar opens or closes. Hidden composers pause change-stat refreshes, and hidden Hydra progress bars pause their animation and release animation slots.
- Hydra settings now put model pairs before head options and clarify when the default reasoning-effort limit applies. Codex history keeps its archive choice on the page, with restrictions in help; static run-location cards have been removed.
- Finished Hydra heads now leave their panels automatically, and their sidebar cards and folded counts disappear when the whole team finishes. Reports remain in the chat’s completion cards; the two display settings have been removed.
- Local development and releases can share one long-lived source checkout. Offline consolidation preserves local work and project bindings with backups and a rollback path.
- Long replies finish without parsing their text again on the main thread, and the newest replies are prepared first when a long chat opens. Idle chats save in the background before they are released.
- Keepsakes stops animating once still and respects Performance Mode. Finished network transfers and MCP proxy connections close promptly, with limits on oversized requests and responses.
- Settings search understands Chinese page names, and the Hydra, model, CLI update, archive, shortcut and Alpha descriptions say more precisely what they do. Today no longer lists helper and panel chats.
- The sidebar always opens at launch; the Open the sidebar at launch setting is removed. Closing it lasts for the session.
- The sidebar header's today ring, search and sidebar buttons share one optical size and line weight, and the sidebar button gets the same hover circle. Every glyph in the sidebar and chat toolbars uses the same ink color. Projects without a custom icon use a lighter two-tone folder.
- Clickable parts of Keepsakes show the pointing-hand cursor, and Skylight's hover wash has square corners matching its corner brackets.
- A keepsake now opens from and returns to the branch smoothly, without a jump on landing. The branch sways for a few seconds after you open Keepsakes, then rests and stops redrawing until you hover the keepsake.

### 简体中文

### 新功能

- 新对话可沿用最近选择或固定使用指定服务商和模型，并选择跟随最近会话的位置或创建独立任务；明确从项目新建及项目 Hydra 预设仍优先。
- 新增 MiniMax Code CLI 服务商，沿用现有 Token Plan 登录态或已配置的 API key。可选择模型实际提供的推理档位，设置与输入框使用官方 MCODE 矢量 Logo。
- 设置新增“信物”，在本机保存早期支持者信物。打开后可先细看线稿，再点卡片上方悬着的那滴光：它沿飘带落到挂环上，颜色从那里在卡片上晕开，随后卡片自动翻面一次展示背面。之后随时打开可查看描述与获得日期，点击即可翻面。获得时间同时保存在当前版本的应用数据和钥匙串中，恢复时保留较早的时间戳，无需账号或绑定邮箱。
- Cursor Origin 仓库可通过 origin CLI 创建和合并拉取请求，源代码管理设置中可查看登录状态。
- 归档页新增搜索、对话类型和项目筛选，并按项目分组；“全部删除”仅作用于筛选后显示的对话。
- 实验室新增 CLI 本机外部控制，默认关闭。手动安装命令入口后，可查看项目、会话与历史，创建普通会话，向空闲会话发送或继续任务，中断活动任务，以及读取或修改少量配置。也可通过 SSH 使用同一 macOS 账户调用；Tivano 必须已运行且开启本机外部控制。
- 侧栏新增“晴天窗”，晴天娃娃用天气提示对话的运行、待处理、完成和出错状态。画面是一张铜版雕刻风格的标本板：四角括线与无数字刻度框住娃娃，头部以一弯细月牙表现明暗，旁边的手刻小吊牌写着当前天气（Still、Breeze、Overcast、Fair、Drizzle）。等待输入时，细线思绪云缓缓飘入；风吹时娃娃和吊牌顺风摇摆，裙摆像布料一样鼓起，下雨时布料湿垂。左上角的“新对话”可开启新对话，悬停时整块标本板高亮，点击任意位置均可。原“对话列表”标题行已移除，聚焦和搜索移到侧栏按钮旁。可在“外观 > 主界面”关闭，关闭后保留新对话图标。不可见时暂停动画；性能模式下自动隐藏，设置中也会提示此时不可用。
- 今日聚焦：侧栏顶部搜索左侧的今日环按钮只显示系统时区今天 0 点以来活跃的对话，按最新排序，右侧以项目名或“任务”标签代替时间（悬停可查看时间）；再点一次回到项目和任务。
- 侧边栏分为“项目”和“任务”。无需选择项目即可创建任务，并拥有持久保留的独立工作目录；新会话可在发送第一条消息前选择项目或独立任务，后续新建会话沿用当前归属。
- 设置 › 新对话的默认模型可同时设置推理强度，新对话将以该强度开始。
- 从分支菜单新建 worktree 时可为分支命名（默认取自对话标题），之后也可通过“重命名分支…”修改。名称可包含字母（含中文）、数字和 - _ . /，最多 60 个字符；重命名已推送的分支前会先确认，因为远端分支和拉取请求仍保留旧名称。

### 问题修复

- MCP 密钥不再出现在进程参数里，生成的 MCP 配置文件只对当前用户可读；本地 MCP 代理拒绝来自网页的请求。
- Copilot 请求增加超时，停止回复在所有 ACP provider 和 Copilot 上都有强制关闭兜底；provider 退出后残留的确认卡片会被收起。
- 资料库缺失关键字段时保持只读而不是被覆盖，恢复后只保存一次；损坏的轮次文件会被移到一旁，不再让对话一直保存失败；退出时 MCP 关闭期间的改动也会写入。
- MCP 引导面板不再吞掉其他窗口的 Escape；detached 状态下禁用推送；图标按钮补齐读屏标签；模型设置页遇到重复数据不再崩溃。
- workspace 记录损坏时保留会话，并阻止异常 workspace 执行。恢复前保留原文件及损坏记录，已恢复的会话不再计入跳过数量。
- 项目旁的数字只统计侧栏里可见的对话，不再把子智能体和 Hydra head 算进去。DeepSeek Harness 等 ACP provider 在模型已加载时不再误报“无法加载模型”。
- 补齐了 Codex、Command Code、ACP 和 OpenAI 兼容接口里的工具标题、上下文压缩提示与 Agent 进程错误等文案的中文。
- 有对话在进行时，关于页的安装更新按钮置灰并提示原因，对话结束后可用。Provider 启动超过 90 秒没响应时，这一轮会报错结束，可以直接重发。
- 本地 MCP 代理限制同时连接数和请求读取时间，本地连接断开时一并结束上游转发；上游中途出错时不再假装正常结束。
- MiniMax Code 不再把 Tivano 的权限模式留在 mcode 全局配置里：修改前先记下你原来的模式，最后一个 MiniMax 会话结束时写回，崩溃后也会补写。探测模型不再改动它；单个模型探测失败也不再让整个模型列表加载失败。
- 删除未完成或未落地的 Hydra head 时，会先把改动存为补丁再删除其 worktree，不再留下孤立副本。
- CLI 任务启动途中删除对话会释放该任务，退出和更新不再被一直挡住；外部回合结束也不会再重建已删除对话的文件。
- 模型列表加载期间手动选的模型不再被默认模型覆盖；回退含重复记录的对话不再崩溃。
- 树状活动视图里手动展开的工作组，收到新回复时保持展开，滚动回来时保留已加载的步骤。
- 侧栏收起或被设置页遮住时 Skylight 停止动画，数量变化不再让动画从头开始。设置页滚动时，放大的纪念物不再错位。
- 钥匙串无法读取时不会发放或覆盖纪念物，损坏的副本会先备份再修复。CLI 创建的 worktree 显示已就绪但目录丢失时，会报错而不是在项目目录里执行。
- 默认模型选择器按服务商分步加载；刷新失败时仍可选择已载入模型，错误提示完整换行，并提供重试。
- Claude、Copilot 权限切换未获确认时停止发送，Pi 权限门禁保存失败时也不再继续发送；同时修复 Copilot 未正确进入人工审批的问题。
- “添加到回复”现在引用打开菜单时选中的文字；没有属于当前消息的有效选区时才引用全文。同一消息的不同片段可以分别引用，重复片段不会再次添加。
- MiniMax Code 0.6.12 的 Token Plan 会话会避开无效的空模型变体；切换模型时清除已不可用的推理档位，启动失败仅提示一次，并给出处理建议。
- 兼容 OpenCode 新版凭据表格，明确 Z.ai 的 GLM Coding Plan 密钥要求，并保留 Command Code 返回的额度错误详情。
- 内置终端选择真正的等宽字体，让英文字符、中文和光标保持对齐。
- 离线源码目录迁移通过后台任务运行时，会保留文件权限和空目录；恢复本地改动和回退时也会精确保留这些信息。
- 源码目录迁移即使在恢复工作树创建前中断，也能还原本地改动；短暂的仓库访问结束后，会重新核对冻结快照再继续。
- 迁移校验不会改写 Git 索引，避免因自身刷新文件状态而误判有外部改动。
- 钥匙串拒绝保存时，API 密钥不再以明文保存；设置中会提示失败，旧版本留下的明文密钥会迁入钥匙串，来自 shell 环境的密钥也会注明来源。
- 资料库文件中个别条目无法读取时，其余内容照常加载，原文件和无法读取的条目分别另存；文件整体损坏时，改用上次启动时保存的副本。
- 修复：本地控制任务等待时排队追加消息反复空转；仅结构变化的标题和列表保留旧格式；已停止的 API 回复被记为完成；OpenAI 兼容流式接口的多行事件；Hydra 落地后含特殊字符的冲突文件名。
- 性能模式不再永久关闭“更通透的玻璃”。
- DeepSeek Harness 的桌面配置包含 Inspector 插件时，不再出现模型加载失败或对话报“Internal error”；Tivano 会跳过依赖桌面端服务的插件，错误信息也会附带具体原因。
- 收起或展开侧栏时，窗口左侧不再闪现第二个侧栏按钮。
- 本地打包的 Release 版本不再带有 Xcode 的调试器授权，并通过显式 Release 授权文件保留语音输入所需的麦克风权限。

### 优化改进

- 侧栏 Skylight 在隐藏时不再计算状态，状态汇总与活动树、进行中指示器改为一次遍历，减少主线程开销。
- 从 2.0 降级回 1.x 后，独立任务会从侧栏消失；数据仍保留在磁盘上，可重新升级找回。
- 设置页更有呼吸感：板块之间间距加大，每个服务商和模型分组自成一组，标题紧贴所属内容。“关于”新增“版本信息”标题，有新版本时更新卡片会把下方内容推下去，不再留下空白。弹出层保持原有的紧凑间距。
- 主题名称始终显示英文原名；provider 卡片里的版本与更新说明改为普通灰色文字，不再橙色高亮或加粗。
- 项目图标精选扩充至 155 个 emoji，按八类用途分组，支持中英文关键词搜索，并提供搜索示例和明确的无结果提示。
- 文本生成设置移到“通用”的“电源”上方。移除 GitHub 仓库克隆功能及所有入口，保留 GitHub 登录。
- 本地安装包、安装备份和产品截图改存源码目录外。每次截图使用全新目录，不再清空历史记录；设计候选稿和历史交付资料与维护中的正式资源分开归档。
- “项目”和“任务”均可点击标题折叠，并记住展开状态。侧栏各分区标题统一字样、左右边缘对齐，分区间距更紧凑。添加项目统一使用“项目”旁的 +，移除底部“添加项目”行；任务不再按日期分组。侧栏内的收起按钮更小，侧栏隐藏时，工具栏中的按钮仍保留圆形底托。
- 新会话中的项目名使用主题色，切换入口更明显。项目图标改从侧栏右键菜单编辑，保留已有图标，并移除原项目启停和标记设置。

- 缓存会话隐藏时保留布局，减少侧边栏展开、收起时的消息重复测量。隐藏输入框暂停改动统计刷新，隐藏 Hydra 进度条暂停动画并释放动画名额。
- Hydra 设置将“组合”移到子智能体选项前，并说明默认推理强度限制的生效条件。Codex 历史仅保留归档选项，限制说明移入帮助弹窗，移除了常驻的运行位置说明卡片。
- Hydra 子智能体完成后自动收起面板，团队全部结束后，侧边栏卡片和折叠数量摘要也会隐藏。工作报告仍可从聊天中的完成卡片查看，并移除了对应的两个显示设置。
- 本地开发与发版可共用一个长期源码目录。离线迁移会备份并保留本地工作和项目绑定，同时提供回退入口。
- 长回复结束时不再在主线程重新解析全文，打开长对话时优先准备最新回复；闲置对话在后台保存后再释放。
- 信物页静止后停止动画并遵循性能模式；网络传输和 MCP 代理连接结束后及时关闭，并限制过大的请求和响应。
- 设置搜索支持中文页面名称，Hydra、模型、CLI 更新、归档、快捷键和实验室的说明更准确；今日聚焦不再列出辅助对话和面板对话。
- 侧栏每次启动都会展开，移除“启动时展开侧栏”设置；手动收起只在本次运行内有效。
- 侧栏顶部的今日环、搜索和侧栏按钮统一视觉尺寸与线重，侧栏按钮也有相同的悬停圆底；侧栏与对话顶栏的所有图标颜色一致。未设置图标的项目改用更轻的双色文件夹。
- 信物页可点击处显示手形光标；晴天窗的悬停底色改为直角，与四角刻线对齐。
- 信物展开和收回时从枝条上平滑起落，落回时不再跳动。进入信物页后枝条只摆动几秒便静止并停止重绘，鼠标移到信物上会再次轻摆。

### Thanks

- No outside contributors.

## [1.4.0] - 2026-10-18

### English

### New features

- Add Alpha, a settings page for early features behind one master switch, off by default.
- Talk with Codex out loud with Codex realtime voice, an Alpha feature off by default. Start a call from Start voice in the sidebar, or from the waveform button in any Codex chat to continue that chat by voice; Codex listens, answers and does the work in the chat. Needs Codex 0.159 or later signed in with ChatGPT.
- DeepSeek Harness joins the providers, run through its `dsh` command line. It signs in with the DeepSeek account of your DeepSeek Harness app or uses the DeepSeek API key set in Settings, and each chat picks Standard, PTC, Minimal agent or Creator mode and keeps the plugins and default model of your DeepSeek Harness app. Without a sign-in, Sign in opens the DeepSeek Harness app. With Hydra on, its own sub-agent tools are switched off so heads go out through Hydra.

### Bug fixes

- A Pi chat keeps its running indicator when Pi retries after a provider error, and gets it back when Pi picks the work up again by itself. The retry notice now names the error Pi hit.

### Refinements

- The app stays responsive while agents stream long replies: hovering, clicking and switching Settings pages no longer wait behind the reply being written. The paragraph still being written becomes selectable as soon as it finishes appearing; finished messages are selectable right away as before.
- Building rich text for a streaming reply does less work per update, especially for long paragraphs.
- While Settings or the voice stage covers a chat, its shimmer, effort-slider and call-timer animations pause, and other chats are no longer prepared in the background.
- Settings pages, the sidebar, the command palette and shared controls redraw less when you hover or switch, and collapsed provider cards are no longer built until you open them.
- Attachment previews and file icons stop re-reading the disk on every redraw.
- Settings › Power now has a dropdown instead of a switch: Off, Keep Mac awake, or Keep Mac and screen awake. The last one also keeps the display lit while tasks run, so agents can run front-end tests. Your earlier on or off choice carries over.
- Copy in a message's right-click menu now copies what you selected, and the whole message only when nothing is selected. The markdown option is renamed Copy message as markdown, since it always copies the whole message.

### 简体中文

### 新功能

- 新增「实验室」设置页，集中放置早期功能，由一个总开关控制，默认关闭。
- 新增 Codex 实时语音（实验室功能，默认关闭），可直接用语音和 Codex 对话。从侧边栏的「开始语音」发起通话，或在任意 Codex 会话中点击波形按钮，用语音继续该会话；Codex 会倾听、回答，并在会话中完成工作。需要 Codex 0.159 或更高版本，并使用 ChatGPT 登录。
- 新增 DeepSeek Harness 服务商，通过其 `dsh` 命令行运行。直接使用 DeepSeek Harness 应用里已登录的 DeepSeek 账号，或设置里的 DeepSeek API 密钥，每个会话可选标准、PTC、极简或创意模式，并沿用你在 DeepSeek Harness 桌面版里装的插件和默认模型。开启 Hydra 时会关闭它自带的子代理工具，由 Hydra 统一派发。未登录时，“登录”会打开 DeepSeek Harness 桌面版。

### 问题修复

- Pi 遇到服务商错误后自动重试时，对话的运行图标不再熄灭；Pi 自行继续工作时图标也会恢复。重试提示现在会写出 Pi 遇到的具体错误。

### 优化改进

- Agent 流式输出长回复时，应用保持流畅：悬停、点击和切换设置页不再被正在写入的回复卡住。正在写入的段落在淡入完成后即可选中文字；已完成的消息与以前一样可立即选中。
- 流式回复生成富文本时每次更新的计算量更小，长段落尤其明显。
- 设置页或语音界面遮住对话时，对话里的闪光、强度滑条和通话计时动画会暂停，也不再在后台预先准备其他对话。
- 设置页、侧边栏、命令面板和通用控件在悬停与切换时重绘更少；折叠的服务商卡片在展开前不再构建。
- 附件预览和文件图标不再在每次重绘时重复读取磁盘。
- 设置 › 电源 的开关改为下拉选项：关闭、保持唤醒、保持唤醒并亮屏。最后一项会在任务运行时让屏幕也一直亮着，方便 agent 做前端测试。之前的开关选择会沿用。
- 消息右键菜单里的「复制」现在复制你选中的文字，没有选中时才复制整条消息。Markdown 选项改名为「将消息复制为 Markdown」，因为它始终复制整条消息。

### Thanks

- No outside contributors.

## [1.3.14] - 2026-10-17

### English

### New features

- Drag a project folder in the sidebar to reorder it. While you drag, every folder folds to a single row so a folder with many chats stays easy to move, and each goes back to its own open or closed state when you drop it.
- Images an agent sends back now show in the chat: pictures Codex generates, pictures tools return such as browser screenshots, and Markdown image lines that point to a local file. Each appears as a medium tile you click to open large, and a step that produced an image stays above the reply after its turn folds.
- Each provider now shows which agent runs it and which account it uses, such as `Codex CLI · ChatGPT plan or API key` or `Tivano Code · API key`. It appears on the provider's header in Settings › Providers, in the welcome checklist and in the tooltip of the model button.
- Settings › Providers has a Show remaining usage switch that hides plan limits and balances from that page. The usage ring in a chat still shows them.

### Refinements

- Providers are grouped as Agent CLIs and Tivano Code and listed A–Z in Settings and in Choose providers, and a signed-in provider no longer jumps to the top. Model lists are A–Z too, while the models you pinned keep your own order.
- Pi and omp no longer show plan usage.
- OpenCode Zen and OpenCode Go are now one OpenCode provider. The opencode CLI decides which plan or API it uses, and your chats, pinned models and settings from either keep working.
- Reduce repeated work when adding to long chat histories and preparing them for saving by processing only new rows and reusing valid save positions.
- Reuse the existing text layout when streaming text with links grows without changing its earlier content or styling, preserving text selection as it appends.
- Skip scroll-wheel hit tests for hidden chats and reduce repeated character processing when updating text fade-in state.

### 简体中文

### 新功能

- 可在侧边栏拖动项目文件夹来调整顺序。拖动时所有文件夹会临时收起为单行，会话再多的文件夹也好拖；松手后各自恢复原来的展开状态。
- Agent 发回的图片现在会显示在对话里：Codex 生成的图片、工具返回的图片（如浏览器截图），以及回复中指向本地文件的 Markdown 图片行。图片以中等尺寸的方块展示，点击可放大查看；回合折叠后，产出图片的步骤仍会留在回复上方。
- 每个服务商现在会标明由哪个 agent 运行、用哪种账号，例如 `Codex CLI · ChatGPT 套餐或 API 密钥`、`Tivano Code · API 密钥`。显示在设置 › 服务商的标题行、欢迎页的服务商清单和模型按钮的悬停提示里。
- 设置 › 服务商新增“显示剩余额度”开关，可在该页隐藏套餐额度和余额；聊天里的用量圆环仍会显示。

### 优化改进

- 服务商分为“智能体 CLI”和 Tivano Code 两组，设置页与“选择服务商”弹窗都按 A–Z 排列，已登录的服务商不再被提到最前。模型列表同样按 A–Z，你固定的模型保持原顺序。
- Pi 和 omp 不再显示套餐用量。
- OpenCode Zen 与 OpenCode Go 合并为一个 OpenCode 服务商。用哪个套餐或 API 由 opencode CLI 决定，原有的对话、固定的模型和设置继续可用。
- 向长对话历史追加内容时只处理新增行，准备保存时复用仍有效的保存位置，减少重复计算。
- 含链接的流式文本追加时，若已有内容和样式未变，会复用已有文本布局，并保留文字选择。
- 跳过隐藏对话的滚轮命中测试，并减少更新文字淡入状态时的重复字符处理。

### Thanks

- No outside contributors.

## [1.3.8] - 2026-10-16

### English

### New features

- Choose a Z.ai region in Settings, Global or China. China talks to open.bigmodel.cn instead of api.z.ai; existing setups stay on Global.

### Bug fixes

- Show the attachment's flight into the composer, which was drawn outside its window and never appeared.
- Stop a long reply from stalling for a moment when it finishes streaming; the parse made while it streamed is reused.
- Keep link-heavy messages scrolling smoothly while their site icons load.
- Release a closed composer's memory after it has shown slash or @ suggestions.
- Stop a finished turn's steps, a work group or a tool's output from blanking the conversation for a moment when expanded or collapsed.
- Keep a reader who scrolled up from being pulled back to the end when content above them shrinks.
- Keep Tivano responsive while an update's signature is checked.
- Let Tivano quit even when its library never finishes loading.
- Let Escape close the file picker opened from the message editor instead of the editor.
- Focus a new composer reliably when it first appears.
- Stop quick picks in a question card from skipping a page, and keep the MCP setup panel open when the connection drops right after connecting.
- Show the Chinese text for context menus, sidebar actions, confirmations, tooltips, search fields and file counts that still appeared in English.
- Show when each banked Codex reset expires. Codex sometimes lists the count without the resets, so Tivano asks once more and keeps the last known dates.
- Show the real reason a usage read failed instead of asking to log in again, refresh usage after logging in through Tivano, and word a timed-out read plainly.
- Recognize Cursor, Kimi and native Grok installs for CLI updates, and point a Devin CLI bundled with the desktop app to that app for updates.

### Refinements

- List the settings pages in one run without group gaps, with Hydra after Models.
- Show release notes in the app's active language, with English as the fallback when Chinese notes are unavailable.
- Add a Refresh button for Codex usage alone, and fold each CLI's update details into a version line and a status line.

### 简体中文

### 新功能

- 可在设置中为 Z.ai 选择区域：国际站或中国区。中国区使用 open.bigmodel.cn 而非 api.z.ai；已有配置保持国际站不变。

### 问题修复

- 修复附件飞入输入框的动画因绘制在窗口外而无法显示的问题。
- 复用流式输出期间已完成的解析，避免长回复结束流式输出时短暂卡顿。
- 在网站图标加载期间，保持包含大量链接的消息滚动流畅。
- 关闭输入框后，释放因显示斜杠命令或 @ 建议菜单而占用的内存。
- 修复展开或收起已完成轮次的步骤、工作组或工具输出时，对话短暂空白的问题。
- 向上阅读时，上方内容收起不再将阅读位置拉回对话末尾。
- 检查更新包签名时，保持 Tivano 正常响应。
- 即使资料库始终未能完成加载，也能退出 Tivano。
- 从消息编辑器打开文件选择器后，按 Escape 关闭文件选择器，不再关闭编辑器。
- 新输入框首次出现时可靠地获得焦点。
- 修复问题卡片中的快捷选项跳过一页的问题，并在连接刚建立就断开时保持 MCP 设置面板打开。
- 补齐上下文菜单、侧栏操作、确认提示、工具提示、搜索框和文件数量中仍显示为英文的中文文案。
- 显示每个 Codex 储备重置的到期时间。Codex 有时只返回数量而不列出明细，Tivano 会再查询一次，并保留上次获取的日期。
- 用量查询失败时显示真实原因，不再一律提示重新登录；通过 Tivano 登录后会刷新用量，查询超时也改为易懂的提示。
- CLI 更新可识别 Cursor、Kimi 和原生安装的 Grok；随桌面应用安装的 Devin CLI 会提示通过该应用更新。

### 优化改进

- 设置页列表不再分组留空，Hydra 移至模型之后。
- 按应用当前生效的语言显示更新日志；没有可用的中文日志时回退到英文。
- 新增仅刷新 Codex 用量的按钮；每个 CLI 的更新信息合并为版本和状态两行。

### Thanks

- No outside contributors.

## [1.3.1] - 2026-10-14

### Bug fixes

- Bring back the composer's and floating controls' Liquid Glass look, now pinned to its active appearance so it no longer whitens when switching back to Tivano.

### Thanks

- No outside contributors.

## [1.3.0] - 2026-10-13

### New features

- The model picker holds up to 30 models. Settings › Models can sort them into named groups: drag models within and between groups, drag a group by its handle to reorder it, and fold groups in Settings and the picker alike.
- The composer's model picker opens with a search field (Return picks the first match), and folds other providers' models in an ongoing chat under one row. In a new chat, Recent offers the last pair and the last model new chats started on.
- A new chat can run on a temporary Hydra pair made right in the model picker: it uses Settings › Hydra's pair editor, belongs to that chat alone and is never saved as a pair, but stays in Recent for the next new chat.

### Bug fixes

- Keep the composer and floating controls from whitening when switching back to Tivano, with stable translucent surfaces, clearer contrast and subtle edge highlights.
- Keep a text selection in a chat from breaking mid-drag when another app's overlay, such as a notch drop zone, appears on screen.
- Keep the newest tick of a long conversation's minimap above the composer, so it can be clicked again.
- Stop the activity tree view from blanking the conversation for a moment when a work group is expanded or collapsed.

- Keep the message editor steady by preventing outdated row visibility updates from repeatedly rebuilding the conversation timeline.

### Refinements

- A turn's steps now show as an activity tree by default: a count summary, then a thin branch per step that draws in as it arrives.
- Remove Settle; previously settled threads return to the regular list. Use Archive to organize finished threads.
- Remove the floating usage panel; click the circle to view usage.
- Pause text fade rendering in fully hidden chat columns and resume at the current animation progress when shown, preserving Settings transitions and visible chats.

### Thanks

- No outside contributors.

## [1.2.7] - 2026-10-13

### Bug fixes

- Stop hidden chat columns from repeatedly attempting blank-viewport repairs; resume layout checks when the conversation is shown again.
- Cancel obsolete viewport refreshes and pause elapsed-time updates in hidden chats.

### Refinements

- Update row-height estimates incrementally to reduce repeated history scans during streaming replies.

### Thanks

- No outside contributors.

## [1.2.6] - 2026-10-12

### Bug fixes

- Confirm project removal, include linked chats across projects, and preserve unfinished or modified worktrees.
- Reject invalid usage-limit reset times without crashing, while retaining valid multi-day waits.
- Keep stopped turns' end checkpoints and bound command-diff waits; track observed child processes after their parent exits.
- Cancel obsolete MCP requests, validate tool results, and limit response and search-line sizes.
- Preserve timeline windows and expanded rows during layout changes, and reopen Review after its close animation.
- Approve OMP device calls once, apply the configured Default model, and block hidden chat actions while full-window Settings is open.

### Refinements

- Keep CLI installation environments separate from account credentials and require manual updates after version errors.
- Remove private infrastructure and account details from public documentation and acceptance fixtures, and include OMP icon attribution.
- Resume matching release publications safely and provide a tracked, explicitly installed push guard.
- Settings now opens in the main window, with its pages in the sidebar and the chat kept as it was behind it. The composer, its tabs and approval cards share one floating glass with a theme wash and a thin rim.
- Add a Clearer glass switch to Appearance, on by default. Turning it off swaps the window's Liquid Glass for a lighter system blur that uses less GPU. Performance Mode turns it off, and it is unavailable while a wallpaper is set.
- Preview an activity tree for a turn's steps behind a hidden `workGroupStyle` switch (`tree`; `list` stays the default): a count summary, a thin branch per step that draws in as it arrives, and older steps paged past 60.

### Thanks

- No outside contributors.

## [1.2.2] - 2026-10-12

### New features

- Add the OMP provider with model and effort selection, App permission approvals and Auto fallback, App-run Hydra with independent heads, session fork and resume, todo updates, conversation titles and usage limits.

### Bug fixes

- Show declined OMP permissions as declined, preserve MCP error states, and reject invalid model or effort selections before starting or sending a turn.
- Clear unread result dots immediately when opening or reselecting a conversation, including Hydra panels. Retry visibility checks after initial layout, preserve unread results while the window is hidden or minimized, and keep older acknowledgments from clearing newer results.

### Refinements

- Use OMP's official full-color vector logo and restore Kimi's original icon colors, keeping light and dark mode assets.
- Simplify the About page by removing the repeated introduction and license summary above Credits.
- Add hidden preview switches for comparing upstream styles: Settings filling the main window (`settingsPresentation` = `fullWindow`), a behind-window blur backdrop (`windowBackdropStyle` = `blur`) and unified floating glass on the composer, its tabs and approval cards (`floatingGlassStyle` = `upstream`). Defaults keep the current look.

### Thanks

- No outside contributors.

## [1.1.13] - 2026-10-12

### Bug fixes

- Keep conversation text still during viewport refreshes and window reactivation instead of briefly shifting it down and back.
- Clear a finished chat's green dot as soon as you open it, instead of waiting for its history to finish loading.

### Refinements

- Reorder Hydra pairs by dragging them in Settings, and keep the same order in the model picker. Simplify each pair's model, effort and head limit summary, and rename the cookbook to Pair presets (搭配方案).
- Brighten the Breeze themes' accent to the app icon's own green, the same on dark and light grounds.

### Thanks

- No outside contributors.

## [1.1.7] - 2026-10-11

### Bug fixes

- Keep Hydra tasks in linked worktrees under an existing repository's sidebar project, while preserving their execution and merge checkout. Stop invalid project routes instead of starting in another folder.
- Keep built-in file reads, writes, edits and searches inside the project after resolving symbolic links, and avoid following directory links while searching.
- Ask for approval in Pi Auto mode when a shell command uses redirection, command substitution or unrecognized arguments that may change files.
- Reject out-of-range JSON numbers without crashing the app, including request IDs and numeric tool arguments.
- Share MCP startup between concurrent requests and route server requests separately from replies, discarding duplicate and late replies after cancellation or timeout.
- Preserve unreadable or damaged MCP configuration files, pause changes and offer Retry after the file is repaired.
- Restore only the selected Git paths, including filenames containing wildcard characters, quotes or newlines.
- Keep an old turn's completion from ending a newer turn, and save its final checkpoint in the checkout where it ran.
- Let Diff panels close cleanly through AppKit, and keep a delayed close from clearing a newly opened panel.
- Resume interrupted release preparation and reuse matching release refs and pull requests. Stop publishing when contributor queries fail, read every PR page and match acknowledgements exactly.

### Refinements

- Fade only the main conversation timeline beneath the top controls, keeping the composer glass outside the timeline mask.
- Increase the font size of the conversation title at the top of the chat by 1 pt.
- Show the files a command changes after it moves into another checkout first (`cd ~/other-worktree && …`) on that command's row, with full paths, without counting them toward this chat's revert or Hydra merge. Edits other running chats made there are left out.
- Allow Interface, Content and Code font sizes up to 18, 18 and 17 pt (2 pt higher), and set their defaults to 14, 15 and 13 pt.
- Remove the README statement that rules out remote access, mobile apps, cloud sync, telemetry and a web client.

### Thanks

- No outside contributors.

## [1.1.0] - 2026-10-11

### New features

- Show each provider CLI's installed and latest version in each provider's settings, with Check again and Update buttons and a per-provider switch for update checks. Update through the channel that installed the CLI (Homebrew, npm, bun, pnpm or Claude's own updater), wait for that provider's running tasks to finish first, and hold new sessions until the update completes.

### Bug fixes

- End the whole process tree when Tivano stops an agent session, so MCP servers and commands the agent started no longer keep running after their session is gone.
- Stop a turn whose agent stays alive but goes silent, such as a stalled model stream or a suspended process, instead of showing it as running forever. After five minutes without a word the working line says how long it has had no response; after ten, Tivano stops the turn and ends a session that ignores the stop. Waiting on an approval, a question, a usage limit, a merge or working Hydra heads does not count, and a running tool gets thirty minutes.
- Keep Pi's tool gate in each edition's own library, so Tivano Dev can no longer overwrite the gate Tivano loads into its Pi sessions.
- Read the wait a usage-limit message names, such as "try again in ~158 min", "retry-after-ms" or "reset after 18h31m10s", so auto-continue knows when the limit resets; recognize more spend, quota and credit limit messages, without treating ordinary rate limiting as a spent limit.
- Preserve an unreadable library's original file and save new chats to a separate recovery index. Retry failed saves, keep unsaved chats in memory, and persist library changes before deleting chat documents.
- Keep the existing conversation when an ACP agent rejects a model or mode selection. Let Kimi's model discovery proceed without applying that selection, and fall back to approval controls when a question has no usable answer choices.
- Retain orphaned Hydra worktree copies instead of deleting them at startup, and allow quiet heads to keep running while a tool is active.
- Let mouse-wheel scrolling over code blocks and tables browse earlier messages without snapping back to the bottom. Prevent idle system sleep during usage-limit waits and background tasks.
- Read GitHub's installer digest and wait for Hydra merges and successful chat saves before installing an update. Lock shared external MCP configuration during cleanup and retain failed cleanup requests for retry.

### Refinements

- Build only the messages around the viewport in long conversations, standing measured spacers in for the rest, so scrolling stays smooth however long the chat. Jump straight to the newest messages from far up, hide the jump-to-bottom button reliably while following the reply, pause hover and clicks on rows while the content scrolls or glides, and stream short replies in smaller, more frequent steps.
- Run every Hydra head as a thread of its own, including heads on the lead's provider, which used to run as the CLI's own sub-agents inside the lead's session. Each head now shows its progress, can be stopped on its own and works in its own copy; the lead's own sub-agent tool is switched off while Hydra is on, and turning Hydra on or off or switching pairs restarts the lead's session. Heads left running by an older version settle as stopped.
- Stop updating Claude and Codex silently in the background every twelve hours; version checks are now read-only. A model that needs a newer CLI still updates it and resends the message, and a failed update names the install command to run.
- Keep full patches for only the first 60 files a single command changes, and line counts for the rest, so a codemod or generator touching hundreds of files no longer puts megabytes into the timeline and the thread file. Every file still counts toward the turn and Hydra merges, and count-only files show their path and line counts in the timeline and the diff panel.

### Thanks

- No outside contributors.

## [1.0.10] - 2026-10-11

### New features

- Add Kimi Code through its official CLI and ACP, with native sessions, model and thinking selection, permission modes, image prompts, MCP forwarding and interactive questions. Use Kimi's official icon.
- Add a Power section above Languages in General settings. Prevent idle system sleep while chat or Hydra tasks run, enabled by default; release the assertion when all tasks finish or the option is disabled, while allowing display sleep, manual sleep and lid-close sleep.

### Bug fixes

- Read Claude's context occupancy from its official context report instead of cumulative turn usage. Clear stale readings while the context changes, omit unavailable readings, and show percentages above 100% without overflowing the meter.

### Refinements

- Style bold, italic, strikethrough and inline code in streaming replies from their first word, instead of showing raw markers that restyle and reflow the line once they close. Text that never closes settles as written when the reply finishes, and finished paragraphs no longer keep a per-character map.

### Thanks

- No outside contributors.

## [1.0.6] - 2026-10-10

### Bug fixes

- Let composer text use the full width above a separate bottom control row, so narrow layouts wrap naturally without leaving an empty right-hand column. Keep the send button at the bottom right and collapse the model chip when space is tight.
- Keep replies following the conversation's end as text streams and the layout changes. Restore following when scrolling back to the bottom, while preserving the reading position when browsing earlier messages.
- Compare mirror and GitHub update feeds concurrently within a bounded response window, so a stale mirror cannot mask a newer responding source; preserve known versions and checksums and reject conflicting release metadata.
- Cancel update downloads when their caller is cancelled, settle callbacks once and remove temporary files; never bypass verification when retrying a failed transport.

### Refinements

- Prefer the earliest responding feed for the same version and retry the other trusted installer origin on transport failure, in either direction. Report what the update check found without claiming unreachable sources are current.
- Sync verified installers and update metadata to the restricted domestic mirror after publishing each release.

### Thanks

- No outside contributors.

## [1.0.3] - 2026-10-10

### Bug fixes

- Check public static update feeds before the GitHub Releases API, so normal updates no longer depend on GitHub sign-in or a shared IP's anonymous API quota. Keep the original release endpoint and DMG naming for 1.0.2 and earlier clients.
- Verify the static feed's installer checksum before mounting, alongside the existing Developer ID, bundle-ID, version and Gatekeeper checks.

### Refinements

- Publish update metadata after the notarized DMG is available, with Pages and raw-content fallback sources; reuse local GitHub credentials only for the final API fallback and explain rate-limit failures.

### Thanks

- No outside contributors.

## [1.0.2] - 2026-10-10

### Refinements

- Fill the update progress bar with the current theme's accent instead of a fixed blue.

### Thanks

- No outside contributors.

## [1.0.1] - 2026-10-10

### Bug fixes

- Clear a conversation's completed, failed or interrupted mark once its result has been read, so read history no longer shows a dot; approvals and questions stay marked until they are answered.
- Hold the result mark while a queued message, background task, merge or usage-limit wait is still working, and mark work cut off by a restart as interrupted.

### Refinements

- Redesign the installer window in the brand's light paper and sage, with a hand-drawn arrow toward Applications, and size it so macOS 27 Finder shows it without a scrollbar.

### Thanks

- No outside contributors since the start of this repository's retained history.

## [1.0.0] - 2026-10-10

### New features

- The first stable Tivano release, with provider selection, grouped model lists, sidebar conversation search, and separate Release and Dev libraries.

### Bug fixes

- Restore the Hydra watchdog and serialize automatic merges across editions using the repository lock.
- Apply content font-size settings to sent messages and retry provider CLI discovery after startup.
- Preserve notarization submission IDs and retry temporary status-check failures instead of losing the release workflow after a network timeout.

### Refinements

- Use the Breeze theme, updated conversation and permission icons, and adjustable Interface, Content, and Code font sizes.
- Dissolve scrolling content beneath the title bar and show muted conversation status marks in the sidebar.
- Remove the welcome tour, obsolete shared-library polling, and capture tooling from Release builds.
- Set Release and Dev to version 1.0.0, with isolated data and Developer ID signing.

### Thanks

- No outside contributors since the start of this repository's retained history.

## [0.2.9] - 2026-10-09

### New features

- Show a muted, persistent status mark beside each conversation in the sidebar.

### Bug fixes

- Restart the Hydra watchdog at launch, so a stalled head is stopped again and a quiet one shows how long it has been thinking.
- Automatic Hydra merges in Release and Dev serialize on the same repository lock again.

### Refinements

- Content scrolling under the title bar dissolves into the window instead of being covered by a tinted band.
- With each edition owning its library, saves go straight to disk in the background again: no per-second polling, no cross-process merge on the main thread, and no full reload after every save.
- Clear leftover head copies and day-old unreferenced attachments at launch, and remove the lock files and per-launch MCP folders the shared-library builds left behind.
- Release builds no longer include the screenshot capture tooling.
- Bring Release up to the current Dev features at version 0.2.9.

### Thanks

- No outside contributors since the start of this repository's retained history.

## [0.2.7] - 2026-10-09

### New features

- Group long model lists by family and series to make model selection easier.

### Bug fixes

- Keep Release and Dev libraries, preferences, captures, and Keychain credentials separate from each other and Droppy Code.

### Refinements

- Remove the welcome tour and its settings and menu entries.
- Use plus and minus buttons for font-size settings, with content defaulting to 14 pt.
- Refresh the new-conversation and full-access icons, and match the permission icon to the attachment control.
- Place Models before MCP in settings and soften the Breeze accent.
- Bring Release up to the current Dev features at version 0.2.7.

### Thanks

- No outside contributors since the start of this repository's retained history.

## [0.2.0] - 2026-10-09

### New features

- Search conversations from the sidebar toolbar in a floating search panel.
- Choose which providers appear in settings and model pickers without losing their saved credentials or configuration.
- Optionally hide the top conversation controls until needed.

### Bug fixes

- Decode GitHub release assets correctly so the Release edition can check for updates.
- Apply the content font-size setting to sent messages.

### Refinements

- Release and Dev share version 0.2.0, with stable Developer ID signing for both editions and a notarized Release disk image.
- Simplify sidebar rows and options, expand the toolbar hover region, and organize appearance settings.


- A new default theme, Breeze, takes the avocado green of the app icon as its accent, with Breeze Light and Breeze Dark variants; anyone who has already picked a theme keeps it.
- Compatible Release and Dev editions can run together on the same library, with conflict-safe metadata updates.
- Three font-size settings (Interface, Content, Code; one pixel smaller to three larger) replace Zoom.
- The app icon is Tivano's v1.4 artwork, masked by the system like any other Mac app icon, and Tivano Dev wears an orange DEV corner badge on the same icon.
- Load the library after launch, preserve unreadable chat files for recovery, and release excess idle runtimes.
- Compute timeline viewport frames on demand and debounce active-block resolution.
- Dev packages are built with `-O` and whole-module optimization, for performance testing.

### Thanks

- No outside contributors since the start of this repository's retained history.

## [1.7.4] - 2026-10-07

### Bug fixes
- When Claude picks the work back up by itself after a background command it started finishes, the chat shows as working: the sidebar spinner and the working indicator run, a note says why the turn started, Stop works, and the turn ends like any other. Before, that turn ran with no sign of it.

### Refinements
- While a command Claude left running in the background is still going after a turn ends, the sidebar row shows a spinner and the timeline says "Waiting on a background task" until it finishes.

## [1.7.3] - 2026-10-07

### Bug fixes
- With the activity list set to Project name, every thread shows its project's folder line: threads in a project with a picked icon wore the icon instead and sat on a shorter row.
- Performance mode keeps the window's rounded corners and shadow and paints a solid background in your theme, so the Settings window no longer blends into the main window or shows a seam beside its sidebar.

### Refinements
- When everything a Hydra chat changed is already on main, its note says so ("Already on main: nothing to merge") instead of the unclear "no files left to merge".

## [1.7.2] - 2026-10-07

### Bug fixes
- Droppy Code no longer freezes when Hydra sends out several heads while files in the project are changing: a head waiting on the working-tree snapshot another head had started could spin on the main thread forever.

## [1.7.1] - 2026-10-07

### New features
- Connect GitHub in Settings › Source control, by signing in with GitHub in your browser, through the GitHub CLI login you already have, or with a personal access token, then clone any of your repositories from the sidebar's Add project menu, the welcome screen, the command palette or File › Clone from GitHub. The repository opens as a project with a new thread, and agents can push and open pull requests with the connected account.
- Hydra can archive a finished Codex head's session from Codex's own history so delegated work stops crowding it, with the head's Droppy transcript kept and a follow-up restoring the same session. Off by default, in Settings › Hydra.
- A forwarded chat's first screen names the chat it continues, says whether the carried context was shortened, and offers a way back to the original.

### Bug fixes
- Edits made by one chat no longer show up on another chat's command rows or go out in its merge when several chats work in the same checkout.
- A running turn's card keeps its size when you open its steps: they appear as plain rows under the card instead of growing it.
- Antigravity's usage and default-model reads are skipped while the Mac is offline, so agy no longer opens a sign-in page.
- A working folder with non-ASCII characters in its path no longer crashes the file watcher, launching no longer creates an empty chat, Hydra heads stay out of the standalone chat lists, wide Markdown tables scroll sideways, and the window controls sit where they belong in full screen.

### Refinements
- The app icon, the Droppy logo in Settings and the website's icons wear Droppy's new ultramarine blue.
- Performance mode drops blurs, shadows and continuous animations for less idle GPU work, and holds its own setting during capture runs.
- Hovering the timeline minimap or a progress bar gives a soft, strong or no haptic tick, set in Settings.
- Threads and helpers sit indented under their project folder in the sidebar.
- Model settings build far fewer rows with large catalogues, the hang watchdog also catches livelocks, and the MCP cards lay out eagerly.
- Hydra's progress bars animate in Core Animation layers, so a working head's bar costs the app next to nothing and holds still while you scroll.

### Thanks
- Nikita Tsyganov (@nik1tsyganov): livelocks in the hang watchdog (!408); eager MCP cards (!410); no chat on launch (!413); Hydra heads out of chat lists (!414); scrollable Markdown tables (!415); Codex head history archiving (!416).
- Jason Kneen (@jasonkneen): lighter model settings (!405).
- minier liu (@miniers): capture-aware performance mode (!411); the non-ASCII path crash (!412).
- Dinanath Dash (@DinanathDash): timeline hover haptics (!418); window controls in full screen (!420); sidebar indentation (!422).
- Meric (@realmeric1): Antigravity reads skipped offline (!423).

## [1.7.0] - 2026-09-25

### New features
- Claude Opus 5.5 is available, and OpenAI's newest models (GPT-6 Astra, GPT-5.6 Sol, Terra and Luna) show in the model list as soon as Codex offers them; Hydra's cookbook gains teams built on them.
- Droppy Code keeps Claude Code and Codex up to date by itself: both only update inside their own interactive sessions, so a Mac that used them through Droppy Code alone stayed on an old version and a new model refused to run. The app runs each CLI's own updater twice a day, and a message a model refuses for an outdated CLI is sent again by itself once the update is in.
- Hydra's panel shows recorded lead and head tokens by provider and model, with queue, startup, execution and landing timings where available.
- Custom MCP servers can be added in Settings using a local command or a remote HTTP address, with secret fields stored in the Keychain.

### Bug fixes
- A finished Hydra chat now merges by itself every time and never says it is waiting for, or busy in, another chat: a job that finishes while another merges goes right after it, its merge request is built on the remote as it is now so a checkout that fell behind no longer opens a conflicting one, and each chat keeps one merge request that a retry updates instead of opening a new one every five minutes. A failure that clears by itself is retried quietly within a minute.
- Settings cards and the chat timeline lay out eagerly, so a row at the edge of the window can no longer freeze the app.
- Droppy Code writes far less to disk: the library is saved at most every four seconds instead of after every status change, long chats save less often while a turn runs, and web responses are no longer cached on disk. A busy team had written over two gigabytes in an hour and a quarter.
- Local file links in chat open again, Codex token spend is labelled with the turn's model, and the Codex lead no longer shows up among Hydra's worker events.
- The Hydra sidebar auto-hide setting persists and defaults to off.
- Token activity separates what it measured from what it inherited: daily totals recorded before spend kept its source are still counted, and the line under the grid names how much of the year's total those are instead of presenting them as measured.

### Refinements
- Restored the previous Droppy Code design and removed the judgment service integration.
- Hydra parses streamed delegations incrementally, reuses incremental checkout snapshots and avoids repeated timeline scans while waiting to land edits.
- Native API providers run up to four independent automatic read tools concurrently and load bounded root project guidelines.
- A dedicated Appearance pane with app-wide zoom, sharper text and the terminal's font; OpenCode Zen and OpenCode Go are separate providers; model and provider settings collapse.

### Thanks
- Nikita Tsyganov (@nik1tsyganov): the Hydra auto-hide setting (!358); Antigravity no longer gets Claude's MCP flag (!373); typed Hydra judgments (!374); a held-back delegation block is never silent (!375); local file links (!397); the Codex lead out of worker events (!398); Codex token spend per model (!400); eager layout against the edge-row freeze (!402).
- Bryan Galdámez (@JosueGalRe): custom MCP server definitions and settings (!305); collapsible model and provider settings (!376); main build fixes (!377).
- René (@diazdesandi): shared helpers and the AGPL string (!378); OpenCode Zen and Go split (!379); the Appearance pane, app-wide zoom and the terminal's font (!380); the timeline's lazy window anchor (!381); audit cleanups with five bug fixes (!401).

## [1.6.1] - 2026-09-18

### New features
- Concise AI replies are now an option in Settings, General: built-in guidance keeps replies, code comments and Hydra head work focused, and takes effect on the next message. A thread can also be forwarded to a new thread, carrying its request and context so the work can continue with another model.

### Bug fixes
- A framework's own raise while a notification is posted no longer ends the app: on macOS 27 a popover's window coming on screen can make the framework's remote view throw from inside the notification that announces it, and because that happens during a SwiftUI layout pass AppKit catches the exception and stops the app, which is how both reports of September 18 read, both from the release-notes cards on Settings › About. The app's notification posts now catch such a raise, log it with the raising observer's frames, and carry on, so the popover's window ordering and the popover itself still finish.
- The New features, Bug fixes and Refinements cards on Settings › About open their section in a card under the row instead of in a popover: the notes read in the page and scroll with it, and tapping the card again, or the card's close button, folds them away.
- The Codex usage panel names the ChatGPT plan the way OpenAI sells it: the `pro` account type is the $200 Pro tier and now reads "Pro 20x" where the panel showed "Pro", and `prolite` reads "Pro 5x" where it showed "Prolite"; plan types only Codex spells get its own CLI wording, so the self-serve business Pro Lite entitlement reads "Business Premium" instead of "self_serve_business_prolite".
- CommandCode plan names now match commandcode.ai's tiers, including Go, GOAT, Pro, Provider, Max 10×, Max 20× and Teams Pro; an unfamiliar plan ID is still shown in readable words instead of disappearing.

### Refinements
- Favicon lookup now prefers the site's DuckDuckGo icon with Google's service as a fallback, and removes solid white backgrounds so icons sit cleanly on the chat surface.
- Moving a thread to another project now follows the same project-move path everywhere and automatically expands and reveals the moved thread in the sidebar.

## [1.6.0] - 2026-09-18

Droppy Code 1.6.0 folds a finished turn into its "Worked for …" line with the turn's steps behind the chevron, keeps a running turn's steps, and the agent's thinking, in the card below its bar, hands a chat stopped by its provider's usage limit a New thread that carries the work on, lets the heads leave the sidebar on their own, and puts a mark of your choosing in front of a project's name; Netlify joins the MCP catalog. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- Netlify joins the MCP catalog: sign in with your Netlify account and a thread can create projects, deploy sites and manage environment variables.
- Projects wear a mark: each project can be given an emoji or an SF Symbol in Settings, General, Projects, and the activity list can draw that mark in front of a thread's name in place of the line that named the project, one line per thread, while what the thread is doing still reads at the end of the row. The choice of list sits on the General page and on the welcome screen, and a new install starts on the compact one.
- A chat that stops on its provider's usage limit now leaves a notice with two ways out beside it: Cancel stops the automatic continue and leaves the chat to you, and New thread stops the wait and opens a new chat of the same project holding a hand-off of the request and of what the stopped turn had already done, so another model can be picked there and sent it.
- Heads can leave the sidebar by themselves: with Auto-hide heads in the sidebar on (Settings, Hydra, Heads), a chat's head card shows while one of them runs and goes once every head of that chat has finished, coming back on its own when one starts again. Off by default, so heads stay where they are.

### Bug fixes
- The GitLab MCP server no longer looks like a hiccup on GitLab's side: a top-level group that hasn't allowed MCP client access is answered by GitLab 19.4 and earlier with 404 instead of "MCP server disabled", so connecting ended in "gitlab.com didn't answer its MCP address (404), try again in a few minutes". That answer now opens the steps to turn MCP on for the group, and the app's own MCP proxy answers a path it has no route for with 502 rather than a 404 that reads as the server's reply.
- Scrolling through the chat and its panels no longer fights the reader: the timeline reads wheel ticks and a viewport that changes height as the reader's own movement rather than as content arriving, so rows landing or the composer growing never tugs anyone who is still scrolling, and the Settings pages settle a scroll burst without re-evaluating the page on every frame.
- The diff panel builds a file's rows once per change and drops a scroll request a newer one has replaced, the model list keeps its measured row heights without re-evaluating the page for every measurement, a pre-measured popover lays its content out once instead of on every parent update, the update notes on the About page scroll with the page instead of inside a scroller of their own, and the shortcuts page lays out whole so its scroller knows its content height.

### Refinements
- A finished turn reads folded: it shows its final reply with the turn's plans and any warning, and the steps it took, its heads and its changed-files card wait behind the "Worked for …" line, which opens them in a card of their own.
- A running turn keeps its work on the working line: the progress card stays the card it is, and the steps the turn is taking, with the agent's thinking and what it says between them, open under it once its chevron is clicked; the reply that concludes the turn lands in the chat once the turn ends.
- The Chronological order switch is gone from Settings › Conversation: a turn reads folded until its line is clicked, which is what the app always does now, so the switch had nothing left to change.

### Thanks
- René (@diazdesandi): confined `search_text` to the project root with a `--` guard against flag smuggling, kept plan mode blocking edits after approve-for-turn, cleared the save timer handle before `saveNow` bails and stopped `WorkingTreeWatch` tearing down the registered watch when a second caller lost the race (!307); one OpenAI-compatible session and one Keychain behind the DeepSeek, Meta and Z.ai providers (!308).
- Bryan Galdámez (@JosueGalRe): finished turns open chronologically and a head wears its profile (!283); native heads routed to head profiles on Claude, Codex and Copilot (!285); the pair editor keeps its effort row for a model whose catalog entry declares no efforts yet (!304); a model catalog probe that came back empty is tried again on the next ask instead of closing the provider's list for the rest of the run (!306).
- Nikita Tsyganov (@nik1tsyganov): named the parts of the Pi usage sum so it type-checks (!293).

## [1.5.6] - 2026-09-17

Droppy Code 1.5.6 stops a new chat from being told its agent had lost a conversation that never was, and draws the uncapped Heads at once choice as an infinity sign. Apple silicon, macOS 26 or later. Signed and notarized.

### Bug fixes
- A first message no longer opens with "Claude no longer has this conversation. It starts a new one here": the session started while the message was being typed was resumed as a conversation the CLI had never written whenever a setting changed the launch in between (effort, fast mode, the heads' provider coming online, a heads cap). A session's ID now reaches the chat with its first message, and a session replaced before then is followed by one that starts fresh, with no resume attempt and no warning.

### Refinements
- The Heads at once row on the Hydra page shows the uncapped choice as an infinity sign instead of the word Off; it reads as "No cap" to VoiceOver, the wording a pair's own editor uses.

## [1.5.5] - 2026-09-17

Droppy Code 1.5.5 gives a Hydra pair more to work with: named head profiles that route each task to a purpose-built configuration, a global cap on how many heads work at once, custom pair names with fused icons, and a running turn that can stay in the order it arrived. It also fixes resumed Claude Code chats the CLI no longer remembers, token totals for resumed chats and cross-project heads, and merges that a head's build output had swamped. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- A pair can carry head profiles: purpose-named configurations ("quick", "deep", "visual" or any word) with their own provider, model or effort, edited in the pair's Head profiles section in Settings. The lead hears which profiles exist and routes each task to one by name in its delegation block; a task without a profile, or with a name the pair does not have, runs on the heads' shared model as before.
- Chronological order, a switch in Settings › Conversation: a running turn's replies and tool runs stay in the order they arrived instead of the steps before the last tool call gathering into the working line. Off by default; finished turns keep their fold either way.
- Heads at once, a row of buttons on the Hydra page: cap how many heads work at a time for every chat, Off or 1 to 8, without setting up a pair. Off by default; a pair with a lower cap of its own keeps it.
- A pair can carry a name of its own, typed on the Hydra page in Settings, and shows as a fused icon of its lead's and heads' provider marks in the composer's model picker and model chip.

### Bug fixes
- Opening the working line while scrolled up now follows the stream: the timeline pins to the end and keeps up with the reasoning as it arrives, instead of leaving the expanded thinking fixed while the text streams out of view below.
- OpenCode models show their reasoning levels before a chat starts: the effort slider no longer says "This model has one reasoning level" for a model that has several until the first message is sent, and starting a chat no longer forgets the levels of every other OpenCode model. OpenCode reports the levels of the model a session is on, so the catalog now asks it for each model in turn, the way it already did for Cursor.
- Resuming a Claude Code chat whose conversation the CLI no longer has ("No conversation found with session ID") starts the session over instead of leaving the chat stuck: a CLI that exits before answering the first request is treated as a lost session and a new one begins.
- Token totals are right again for resumed chats: a resumed Codex chat no longer adds the whole conversation's total on every turn, Claude Code usage is counted per turn, and heads working in another project count toward their chat.
- A merge no longer carries a head's build output: files under build folders that a head's command touched are left out of the merge and its command rows, so a merge that succeeded is no longer reported as one that did not.
- Heads sent to another project now form that project's merge: their landed files were reported as outside every project because the paths were never anchored to that checkout.
- The Hydra reports popover no longer jumps when a head's report is opened: expanding a report no longer animates the toggle the way the popover's height is measured, and the report lays out eagerly instead of lazily, so the popover takes its height once rather than resizing a second time after the rows appear.
- Settling a chat with the Settled section folded no longer leaves its row fading out in the empty space below the header: the row's ghost follows the header as the list closes up and is absorbed into it, and a ghost leaving past the list's edge slips out without fading on the way.

### Refinements
- The disk image opens to a styled drag-to-Applications window, with its own background and the app icon as the volume icon, the same installer window Droppy has.
- The merge card in the timeline now walks a track of dots, one per stage, that fills as the merge moves through its stages, with the head hopping along above it and giving a small bounce once every dot lights; finished heads and the merge pill settle into place with a glide transition.
- Head popovers now open on the head itself when a head's name or mention is clicked in the timeline: a finished head's pill opens its report under a header with the head's glyph, name, status and task, and a brief's pill opens the brief the same way, while the delegation card names each head it summons with its glyph and the project it goes to.

## [1.5.4] - 2026-09-17

Droppy Code 1.5.4 gets a Hydra team moving sooner: heads start the moment their brief is written rather than when the lead's whole reply is done, a lead can send heads to any project in the sidebar, and an older Claude Code no longer fails to launch when Hydra is on. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- Heads start while the lead is still writing: each one goes out the moment its entry in the delegation block is complete, so the first head is working before the last brief is typed.
- A lead can send a head to another project in the sidebar, or to any git repository on the Mac by path, which then joins the sidebar. Each project's work lands and merges on its own.

### Bug fixes
- With Hydra on, a Claude Code older than the flags Droppy Code passes it no longer fails at once with "unknown option": the app checks what the installed CLI understands and passes only that.
- The app no longer aborts when a window's chrome is redrawn in the middle of macOS laying out the title bar.
- A merge whose files were already on the default branch, taken along by another chat or by hand, no longer posts a card about it: the merging pill simply goes.
- Hydra's merge summary no longer lists the build output, ignored paths and a sibling chat's files it left out, which read as if something had gone wrong.

### Refinements
- The picture tiles in Settings (sidebar layout, heads' panels, working line, checkouts) are redrawn as crisp little windows that fill their tile, and the part each option changes lights up in accent on the chosen one.
- The source is arranged in four layers, Core, Services, UI and App, so a change to a model, a provider or a view has one home.


## [1.5.3] - 2026-09-17

Droppy Code 1.5.3 puts the keyboard in charge: Escape stops a turn and takes it back, ⌘B hides the sidebar, ⌘1 to ⌘9 switch threads, a drag selects text across a whole reply, and a large Hydra team no longer freezes the app. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- A drag selects text across a finished reply the way it does in any Mac text view: headings, paragraphs and lists are one run of native text, so the selection runs from one paragraph into the next and ⌘C copies it. Code blocks and tables keep their own views between the runs, and links still open on a click.
- Escape on a running turn stops it and takes it back: the conversation and the provider's context rewind to before it, and the message returns to the chat box to be changed and sent again. Files stay as the turn left them.
- Escape dismisses whatever is in front: a popover, a panel, a sheet, the terminal's search. A field being typed in keeps its Escape.
- ⌘B shows and hides the sidebar.
- ⌘1 to ⌘9 switch to the first nine threads, before the menu bar sees the chord.
- ⌘W archives the thread, and the question names it: Return archives, Escape keeps it, and Delete sits beside Archive.

### Bug fixes
- Twenty heads out at once no longer freeze the app: heads pace their flushes by how many are streaming, at most eight run at a time with the rest queued, and the progress bar, the Hydra button and the delegation card stopped doing work on every frame.
- Streamed text no longer gets stuck fading in when a reply is rewritten shorter, or when a character spans two segments of the veil.
- Dragging a floating panel with several open no longer stutters.
- A scroll requested while the timeline lays out no longer loops until macOS kills the app.
- A terminal that just opened takes the keyboard, so typing goes to the shell rather than the chat box.
- The usage popover no longer ends on a divider when a plan has no resets to bank.
- The heads' report popover, a head's steps popover and the plan popover open as tall as what they hold, up to a cap, instead of collapsing to a few rows with a scrollbar.

### Refinements
- The Sidebar and Heads' panels pickers in Settings show what each choice looks like: a tiny window with its column or floating panel, and one team panel against a panel for every head. The Hydra picker's options are now "One panel" and "A panel each".
- A thread opens on its last three blocks, so switching to a long chat paints at once.
- The chat columns either side of the selected thread stay built, so the arrow keys and the next click open them without a rebuild.
- Landing a head's work skips the build output when it makes its patch, so large teams merge faster.


## [1.5.2] - 2026-09-17

Droppy Code 1.5.2 fixes a crash the moment a lead's heads went out, and makes switching between chats with and without floating panels land in one step instead of gliding and jumping. Apple silicon, macOS 26 or later. Signed and notarized.

### Bug fixes
- The app no longer dies when a reply is rewritten shorter while its newest text is still fading in, which happened the moment a lead's heads went out and the delegation block left its reply.
- Switching to a chat with a different set of floating panels no longer glides the conversation, fades the panels and shifts the chat box all at once: the column snaps to the new chat's layout in one step, and a team panel held over from the previous chat no longer lingers on the new one.


## [1.5.1] - 2026-09-17

Droppy Code 1.5.1 fixes Hydra merges from a shared checkout so each chat merges only what its own team changed and says so when there is nothing left to merge, lets you drag a chosen model all the way to the top of the list, and turns rows of toggles in Settings into picker tiles. Apple silicon, macOS 26 or later. Signed and notarized.

### Bug fixes
- Hydra's automatic merge no longer takes along files another chat's team landed in the same checkout: each chat's merge carries only its own team's work, and the other chat's merge then still has its files to land.
- When a chat's work already sits on main (an earlier merge took it along, or it was committed by hand), Hydra says so in the chat and marks the heads merged, instead of ending without a word.
- When the team's files lie outside the chat's project, Hydra names the project they belong to and asks you to open the chat there, instead of merging nothing silently.
- Reordering your chosen models in Settings: a row no longer loses its drag or changes height mid-reorder, so it can be dragged all the way to the top of the list.

### Refinements
- Rows of related toggles in Settings became picker tiles with a small preview each: workspace, window and sidebar choices in General, the sidebar mode, and the Hydra head rows.
- Every head named anywhere in a reply gets its dragon and colour, not only the one that opens the sentence, links included; the heads' reports popover shows each head on its own card with a green done mark.
- Every badge and card in the conversation uses one pill style, with the same metrics throughout.
- The card that lists what each head is being sent out to do stays on screen a moment once the heads are out, wearing the same wave the heads panel shows for a finished head, and then fades away, instead of vanishing the instant the briefs are written.
- The lead is told that heads and the merge only see the chat's own project, so it says so and asks you to open the chat there rather than working in another repository unmerged.


## [1.5.0] - 2026-09-16

Droppy Code 1.5.0 fades streamed text in as it arrives, keeps a running turn's steps inside its working card, starts a project's new chats on the pair you choose, and finds OpenCode's newest models without a relaunch. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- Right-click a project in the sidebar to choose the Hydra pair each of its new chats starts on; "The chat's last pair" removes the rule, and a pair removed from Settings takes its project rules with it. Contributed by nik1tsyganov.

### Bug fixes
- The app no longer dies when a layout pass asks for one redraw too many while macOS works out the window's drag region; the request is taken again a moment later, whichever view made it. 1.4.1 guarded one view, and the crash moved to the scroll view beneath it.
- The Providers page refresh reloads the model lists of OpenCode, Cursor, Grok and Devin too, so a model OpenCode gained after launch, such as Union Alpha, is findable in Settings without relaunching the app.

### Refinements
- Text streaming into a reply fades in where it lands instead of popping in whole, the fade keeping pace with the stream; nothing moves or resizes while you read.
- A running turn keeps every step, and what the agent says between steps, in its working card until the turn ends, so earlier steps no longer sit above the card as a collapsed line and the timeline reads the same while running and once folded.
- File attachments fill their chip with the file's icon, the way photos do, instead of a small icon over a truncated name.


## [1.4.1] - 2026-09-16

Droppy Code 1.4.1 folds every finished turn into its summary, keeps the app up through a layout crash, and makes Hydra heads on Z.ai think at the working effort they were promised. Apple silicon, macOS 26 or later. Signed and notarized.

### Bug fixes
- A turn the app quit under folds into its "Worked for" summary when the chat is reopened, like every other finished turn; it stayed open with every step spilled into the chat.
- The app no longer dies when macOS works out the window's drag region in the middle of a layout pass; the refused redraw is taken again a moment later.
- With "Heads work at a working effort" on, a lead at Max on a model whose scale has no medium (Z.ai's GLM) sends its heads out at the scale's middle rung; they went out at Max.
- Head pills in the chat share one left edge: the narrower pill hung off the widest one's right edge, and each head that finished shifted the others.
- The turn's diff counts only the files the chat itself changed, from the tool edits and the provider's own patch together; a file edited elsewhere in the repository meanwhile no longer lands in the turn's summary.
- A command that wrote files counts as an edit on a head's progress bar, the way its row already counts it.

### Refinements
- The head progress bars cache their staves between frames instead of walking every step of the timeline thirty times a second; three hangs of six seconds each came from that walk.
- A question from the agent, or the chat box growing under the last message, brings the conversation's end back into view; a new row while you are reading further up leaves you there.
- Banked resets sit on one line, "Banked resets · 2 available", with the outcome of a spend on a line below it.
- The diff view keeps its line numbers in fixed columns, so wrapped code stays in its own column instead of running back under the numbers.
- The clear button in the search field keeps its room when the field is empty, so the text no longer shifts when you start typing.
- Text in a reply is selected within a paragraph again; the whole-reply drag mode from 1.4.0 is gone.


## [1.4.0] - 2026-09-16

Droppy Code 1.4.0 brings Z.ai's reset cards into the usage popover and lets a drag select across a whole reply. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- Banked resets for Z.ai: the usage popover and Settings, Providers show the reset cards a Coding Plan account holds, for the 5-hour and the weekly limit, each with its expiry; spend one, after a confirm step, and its limit goes back to zero.

### Refinements
- Selecting text in a reply just works: drag anywhere on a finished reply and the selection runs across the whole of it, paragraphs, lists, code and links alike; links still open on a click. The right-click Select text item is gone, since the drag does its job.


## [1.3.1] - 2026-09-16

Droppy Code 1.3.1 puts the head card in the merge popover where it belongs, shows reply quotes on a sent message as the chips they were in the chat box, and gives the Z.ai mark its colour. Apple silicon, macOS 26 or later. Signed and notarized.

### Bug fixes
- Hovering a head in the merge popover opens its card from that head's face: the card hung from the middle of the row, between the faces and the count, whichever head was under the cursor.
- A message sent with reply quotes shows them above the bubble as the chips the chat box showed them in, and the bubble keeps only the typed words; the quotes came through as raw quote lines.
- The Z.ai mark takes the label colour like the other provider marks; it drew black on a dark card.


## [1.3.0] - 2026-09-16

Droppy Code 1.3.0 brings Hydra its cookbook: ready-made lead-and-heads pairs in Settings, an intro the first time Hydra is switched on, and popovers that show each merge and report as it lands, alongside Pi and Z.ai joining the providers, banked resets for Codex, slash commands and reply quotes in the composer, and follow-ups that bundle into one message while a turn runs. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- Pi joins the providers, with supervised, auto-accept and full-access approval levels.
- Slash commands in the composer: type / to lead a message with a command.
- Reply quotes: quote part of a reply to answer it in place.
- Hydra pair recipes and the cookbook page in Settings: ready-made lead-and-heads pairs with an effort for each side, and providers fall back to what is signed in.
- A Hydra intro popover the first time Hydra is switched on.
- The Hydra merge and report popovers: merge request notes with their files and status, and report digests with each head's outcome and landed files.
- Follow-ups sent while a turn runs are bundled into one message.
- Finished heads pop into panels on their own.
- The last Hydra pair is remembered and applied to new chats.
- A Discord invite button.
- Z.ai joins the providers, with the GLM Coding Plan, GLM models and plan limits in the usage popover.
- Banked resets for Codex: the usage popover and Settings, Providers show the resets a Codex account has banked; spend one, after a confirm step, to clear its active windows, and the bars spring back down.
- Command-W asks to archive the thread, Command-S settles it.
- Questions with several to answer come one per page, with navigation between them.

### Bug fixes
- A running chat no longer shows nothing until it is reopened: the timeline could take content growing under it for a scroll still coasting and stop following, and a Hydra note landing mid-turn split the turn into two blocks under one name, leaving the running tail undrawn.
- A thread reopened at its top: when its first rows fit the pane, the history landing above left the view on the oldest rows; it is put back on the end.
- A thread stopped mid-turn (settled, archived, its pair switched) closes its turn instead of showing the working line for good; deleting a running head tells its lead; Stop no longer waits on git for its diffs.
- Escape in Settings or a file picker no longer closes a chat popover underneath it.
- Hydra on every provider: heads run with full access in their own copy, so none waits on a permission prompt nobody can answer; Codex heads are recognised however the app-server announces them; a Claude head's stream survives the lead's turn ending; a block anywhere in a reply sends its heads, a block on a stopped turn says so, and a pair whose heads' provider is off says where the heads run instead; an Antigravity head starved of permissions reports a failure rather than a clean finish.
- The effort slider runs from low to high on Grok: its levels arrived from extra high down, and the knob sat at Low for the highest.
- The freeze after typing caused by the key view loop is gone, AppKit owns the loop now.
- The merging row's stage words no longer tear mid-transition.
- The working badge's time no longer jumps out of the badge when the steps open.
- Sidebar hover tracking and file card spacing are fixed.
- Nested links in Hydra report rows no longer steal the button's click.
- A link inside a merge note opens the merge request.
- Selectable text no longer overflows the row below it: it is framed to its measured height.
- Opening a work group, step or tool scrolls it into view, and copying a link confirms with a checkmark.
- Heads announced only through activity notes still join the team, and spawning notes read more clearly without the lead repeating each head's status.
- The merge pill no longer shows a stale elapsed time once the merge has landed.
- A thread keeps its model as the live catalogue changes: the built-in list holds the reference while the live list refines the details.
- An interrupted turn settles instead of hanging, and the Hydra chevron only shows where there is something to open.

### Refinements
- Floating panels dock on both sides of the chat only when both fit beside it; dragging and edge-resizing a panel no longer re-lays out the chat every frame, and sidebar and terminal drags step and settle like a window resize.
- The merge popover shows the heads whose work went into the merge; hovering a head names its task and the files of its that landed.
- Head reports open in a plain popover with a pinned header and a compact body; a head's provider mark always shows in its panel; the team's rows sit on the agent's side of the chat; a head going out is announced with its own face rather than a spinner.
- The welcome tour has eight pages of new captures over the desktop, with the floating thread list and Hydra's cookbook among them.
- Chat zoom lives in Settings with a live preview.
- History loads asynchronously so switching chats is instant.
- The app launches straight into the chat.
- The model chip and thread rows use right-click popovers.
- While a turn runs, the working line is the head panel's progress card: the task breathing, the stave bar filling with the turn's steps, the time in its pill, and the chevron opening the steps; Settings › Conversation › Show activity while working turns it back into the plain line.
- The question popover opens on its badge at one size and stays put while you answer; it is plain and native now.
- The checklist card hugs its steps like the other badges.
- Hydra recipes name current models with flexible effort levels.
- The license is GNU AGPL v3 with attribution.
- Cursor's reasoning levels come through a parameterized model picker.
- A Debug build runs as Droppy Code Dev beside the release app, with its own library and settings.
- Chat switching stays instant on long threads: a turn is finished once, a thread is written once, and snapshots and change lists cost less per turn.
- Commands stop with their turn, provider sessions stop cleanly, and the composer and message editor render more cheaply.
- The changelog page on the site is redesigned, its picture tiles take a top-copy, bottom-picture layout, and the composer tour gains scenes for notifications, commands and quotes.


## [1.2.0] - 2026-09-15

Droppy Code 1.2.0 turns one chat into a team: switch Hydra on and the agent leads helper heads on big jobs, each in a copy of your project, their work landing back in your checkout as one merge. Command Code joins the providers, threads settle instead of archiving, a welcome tour opens on first launch, and the usage popover shows every limit you are paying for. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- Hydra: one chat, many heads. The lead writes the briefs, sends heads out in parallel, hears each report back in the chat, and lands the team's work in your checkout as one merge; a switch in the model chip's right-click popover and a Hydra page in Settings.
- Pairs in the model picker: a pair sets the lead's model and the heads' model, and can cross providers, a Claude lead over Gemini or OpenCode heads; the effort slider fuses the two colours for a pair.
- The team's panel and any head popped out of it float over the chat, dock in any corner, stack when they share one, and can be dragged to size; a finished head wears its outcome on its glyph, and every head has its own progress bar with its task and time.
- Command Code joins the providers, with approvals, plan limits and remaining credits.
- Settle a thread: it drops to the bottom of the sidebar, small and grey, until you reopen it.
- A welcome tour on first launch, six pages of real captures; Help › Welcome tour and About open it again.
- A floating usage panel beside the chat, switched on in General settings, with the plan's limits and credits for the model in use or a pair's two; the usage popover's expand button opens it any time.
- The usage popover stacks the lead's provider over the heads' when a pair crosses providers.
- A Threads button brings the hidden sidebar's list up in a popover, on hover.
- A zoom slider in the chrome row scales the conversation alone.
- Continue after a usage limit: when the provider's limit is spent, the chat waits for the reset and tells the agent to carry on.
- Deleting a thread asks in a popover on its row.

### Bug fixes
- The chat no longer shows empty space after idling, a quick thread switch or a turn folding; the timeline repairs itself when it finds nothing on screen.
- The window no longer freezes after typing, a loop in the queue tab's chevron.
- The working line moves as one piece, and the traffic lights take their clicks with the sidebar hidden.
- API keys live in the Keychain alone: the copy the defaults held in plain text is gone, and old copies are cleared at launch.
- Attachment files no thread refers to any more are swept from disk a day after they were written.

### Refinements
- Long threads run at 120 fps: rows are laid out as they come into view, blocks are cached, and streamed chunks are coalesced off the main thread.
- The effort slider's knob is a Liquid Glass lens, and popover buttons are the window's native capsules.
- The model picker keeps its glass inside a popover, with one checkmark for the choice.
- Heads have a budget on every provider, a watchdog stops the ones that stall, and finished heads can clear themselves from the panel.
- The sidebar's traffic lights move to it only once it can hold them, and the rail only answers over its ticks.


## [1.1.1] - 2026-09-14

A small release on the heels of 1.1.0: the chat never opens onto empty space, the working line arrives like every other row, and every copy of the app carries its licenses. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- Settings › About › Licenses shows the app's license, the third-party notices and the trademark policy, shipped inside the app.

### Bug fixes
- The chat could show nothing at all after a turn finished or a quick thread switch, until the thread was opened again; the timeline now snaps back to the conversation's end whenever it finds itself past it or off its place.
- The working line appeared with a buggy slide; it is a row of the timeline now and arrives like the message you just sent.
- With the sidebar hidden, the window buttons sat too high beside the chat's chrome; they drop to its centre line as they move over.

### Refinements
- About no longer repeats the version above the release cards.


## [1.1.0] - 2026-09-14

Droppy Code 1.1.0 updates itself from here on: Settings › About checks for new versions and installs them with Update & restart. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- Droppy Code updates itself: About checks GitLab for new versions, shows what changed, and Update & restart installs it in place.
- GitHub Copilot CLI joins the providers, with its models, efforts and monthly quotas.
- Antigravity joins the providers, with its plan limits.
- DeepSeek and Meta (Muse Spark) are native API providers, keys kept in your Keychain, with DeepSeek's remaining credits in the usage popover.
- 26 tinted-glass themes, from System to Catppuccin, Claude and Codex, and a window transparency setting.
- A follow-up queue above the chat box: steer a running turn, reorder what is queued, or send a queued prompt now.
- The agent's questions take a tab on the chat box, so nothing waits unseen.
- Right-click a merge or pull request link for Merge, which lands it in a helper thread.
- A minimap rail beside long threads, large previews for photos and the files the agent read, recent downloads from the attach button, and a soft chime when a turn finishes.
- Token activity heatmap at the top of General settings, and every signed-in account's usage limits on the Providers page.

### Bug fixes
- The working line appears in place instead of sliding up from under the chat box.
- Native providers' turns no longer stop after twelve tool rounds, and DeepSeek tool-call chains survive trims, compaction and interrupts.
- The changes popover opens on the file a tapped tool row edited, even when the turn's diff does not list it.
- Tool rows no longer read "Edited Edit file".
- Every attachment photo opens its own preview, not only the latest one.
- Link paragraphs no longer come out blank, and sending no longer freezes the window.
- The scroll veil at the top of a pane draws correctly in dark mode.

### Refinements
- Long threads scroll smoothly: rows are built as they come into view, hover rests while you scroll, and expanded rows stay put.
- Finished turns show only their final answer, with the tool run folded behind a chevron.
- Your messages sit in iMessage's bubble.
- Right-clicking a link opens the app's own popover instead of the system's text menu.
- Remaining credits is a settings row, and an empty archive is one symbol in the middle of the pane.
- Spinners and links wear the theme's accent; provider logos share one optical size, with Meta and DeepSeek in their brand colours.
- Popover buttons are the window's capsules, the chat box grows smoothly to five lines, and suggestions anchor to the caret.


## [1.0.0] - 2026-09-13

The coding app by Droppy (https://getdroppy.app): a native Mac app for your coding agents. Apple silicon, macOS 26 or later. Signed and notarized.

### New features
- Codex, Claude, Cursor, OpenCode, Grok, DeepSeek, Meta, Devin and Antigravity, each in its own thread, in one native window.
- The agent's questions and approvals take a tab on the chat box, so nothing waits unseen.
- Follow-ups queue above the chat box while a turn runs and send themselves when it ends.
- A diff for every turn, behind the changes tab, with a review popover.
- The command palette: every thread, project and action one keystroke away.
- The reasoning-effort slider and the model switcher, right in the composer.
- Projects and threads in the sidebar, with an Activity view that keeps the running ones at hand.
- Plans and to-dos as the agent writes them, and a notification when a turn finishes.
- Themes for the whole window, in light and dark: Catppuccin, Dracula, Tokyo Night, Nord, Gruvbox, Solarized, GitHub, Matrix and more.
- A worktree per thread, so parallel agents never touch the same checkout.
- A terminal under every thread.
