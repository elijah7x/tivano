# 渲染路径不变量：回复空白的教训

修改时间线、文字视图、嵌入式 SwiftUI 宿主、`NSTextView` 子类或窗口布局前先读本文。它约束的是渲染与布局的运行机制，不是具体代码位置或现有结构。

## 机制

SwiftUI 宿主（`NSHostingView` / `FrameHostingView`）在渲染或布局中途，如果主线程被转出到嵌套事件循环（输入法同步、模态窗口、同步 XPC 等待），或外层被同步强制布局并下探到这个宿主，SwiftUI 会跳过这一轮布局（系统日志出现 `NSHostingView is being laid out reentrantly while rendering` 或 `AttributeGraph` `Cycle detected`），嵌在里面的原生文字视图停在旧尺寸（或 `0` 高），看起来就是占着高度的空白，直到该聊天列被重建（切走再切回）才恢复。

## 三条不变量

1. **渲染和布局路径里不调用可能转出嵌套事件循环的 API，也不同步强制外层布局。**
   - **规则**：`body`、`Layout`、`Representable` 与 `NSView.layout()` 内不调用可能转动嵌套 `CFRunLoop` 的同步接口，也不同步调用 `layoutSubtreeIfNeeded()`、整窗约束更新等强制布局方法。
   - **为什么**：11-28 第一阶段抓到切列同步调 `layoutSubtreeIfNeeded()` 直接重入内层宿主；第四阶段哨兵 400 帧调用栈定位到渲染期关编辑触发输入法 XPC 等待并转动嵌套 `CFRunLoopRun`，同秒伴随 12 条 `Cycle detected`。
   - **守护**：`text_height_heal_checks`、`host_nesting_checks`、`HostNestingSentinel`。
   - **怎么判断你的改动碰到了它**：在渲染或布局回调里调了窗口、焦点、输入法、模态或同步 IPC 接口，或手动触发了子树/整窗布局与约束更新。

2. **把 SwiftUI 宿主作为子视图的 Representable 必须实现 `sizeThatFits` 自报尺寸，窗口布局不下探。**
   - **规则**：凡在子视图树中挂载 `NSHostingView` / `FrameHostingView` 的 `NSViewRepresentable` 或 `NSViewControllerRepresentable`，必须实现 `sizeThatFits` 直接报出尺寸（第三阶段的 `ThreadColumns` 是典型例子）。
   - **为什么**：第三阶段现场 8 小时 74 条重入故障中，72 条（97%）是因 `ThreadColumns` 未实现 `sizeThatFits`，窗口根宿主求布局特征（`coreLayoutTraits`）时对窗格子树跑约束更新，下探进正在渲染的聊天列。
   - **守护**：`host_nesting_checks`、`host_nesting_harness_checks`、`HostNestingSentinel`。
   - **怎么判断你的改动碰到了它**：新增或修改了内部持有 `NSHostingView` / `FrameHostingView` 的 Representable，或改动了 `ThreadColumns`、`BreathingTitle` 的尺寸协商逻辑。

3. **只读文字视图不持有输入上下文，可编辑视图仅在第一响应者时持有；关闭编辑与选择延后到主队列。**
   - **规则**：`LinkTextView.inputContext` 恒为 `nil`，`ComposerNSTextView.inputContext` 仅在 `window?.firstResponder === self` 时返回 `super.inputContext`；`isEditable = false` 延后到 `DispatchQueue.main.async`，此前的关闭选择暂存到 `pendingSelectable`。
   - **为什么**：3.0.37 仅延后了 `isEditable = false`，延后前新建的 `LinkTextView` 仍可编辑并持有输入上下文，首次 `render` 写文字改选区仍在布局中途触发输入法停用嵌套循环（3 次哨兵、5 条 `Cycle detected`）；对可编辑视图设 `isSelectable = false` 也会连带关编辑触发同步。
   - **守护**：`host_nesting_checks`、`input_context_sync_checks`。
   - **怎么判断你的改动碰到了它**：新增 `NSTextView` 子类，或在初始化、`makeNSView`、`updateNSView`、`sizeThatFits` 中修改文本、选区、`isEditable`、`isSelectable` 或焦点。

## 可以放心改的

文字视图实现、时间线容器、折叠/展开交互、布局结构都可以重构；检查和规则不是代码冻结。如果新设计从机制上消除了旧路径、让某条检查不再适用，就在同一提交里修改检查，并附上证据：对照组能复现对应的故障签名，新实现下归零。不要为了绕开检查的字面规则而拆改写法。

## 历史兜底：可评估精简的欠账

以下兜底层是在尚未切断重入与输入法根因前逐轮叠加的（详见 [text-display-structure.md](text-display-structure.md)），全部标为**未验证是否可删**：

- 事件驱动 `reconcileDisplay` 高度核对与 `[0.5 s, 2.0 s]` 两次延迟复核（11-24，3.0.19-dev，替代更早 5 轮定时自愈）。
- 三处 Representable（`LinkParagraphView`、`ProseRunRepresentable`、`StreamingProseRunRepresentable`）幂等 `syncContent` 前置同步（11-27，基于 3.0.28-dev）。
- 外层包装视图 `@State layoutRevision` + `onInvalidateLayout` 闭环失效与 `0` 宽宿主回退自愈（11-27，基于 3.0.28-dev）。
- `LinkTextVeil` 离屏/隐藏祖先显隐守卫与残留淡入态清理（11-27，基于 3.0.28-dev）。
- `TimelineBlockCache.buildTail` 稳定前缀混入未完成项时回退全量重建（11-27，基于 3.0.28-dev）。
- `ChatView` 与 `ThreadTimeline` 首帧列宽兜底（11-28 第一阶段，基于 3.0.31-dev）。
- `ProseTextLayout` 纯 SwiftUI `Layout` 行高主权接管（11-28 第二阶段，基于 3.0.32-dev）。
- `FoldedAnswerView` 等折叠回复路径的零高守卫（11-28 第二阶段，基于 3.0.32-dev）。
- `TextDisplayAudit` 历轮补检：初版六类异常（11-24）→ `zero_height` 与延迟上报（11-27）→ `firstSizedAncestor` 穿透 `0×0` 宿主（11-28 第一阶段）→ `firstZeroHeightAncestor` 跨层零高裁剪（11-28 第二阶段）。

这些兜底有运行成本（例如 3.0.34 起每段新建文字在 `makeNSView` 前多排一遍版；32 段冷挂载合计约 45 ms，其中这一遍排版的增量未单独测过），值得以后评估精简。精简条件：现场哨兵持续为 `0`；逐项去掉后做 A/B，用对照组能先复现签名的夹具和现场日志确认不回归（部分层可能仍独立承重，实测决定去留）。

## 怎么验证

- **Thor 基本复现不了；要确认现场修复，得看 owner 主机的现场日志。** 排查期间 Thor 7 天里只有 1 次重入，owner 主机每个进程每天约 50 次；原因很可能是系统版本不同，而且 Thor 上没人用中文输入法（推断，未单独证实）。不要把 Thor 通过当作修好。
- **没有正对照的 `0` 不算证据。** 复现里的 `0` 只有在对照组先复现出现场签名时才算证据（见 [README.md](README.md) §1 第 8 条）。
- **现场验收命令**（`zsh` 里要用 `/usr/bin/log` 的全路径）：

```bash
/usr/bin/log show --start "<启动时间>" --style compact --predicate 'process == "Tivano" AND category == "host-nesting"'
/usr/bin/log show --start "<启动时间>" --style compact --predicate 'process == "Tivano" AND eventMessage CONTAINS "Cycle detected"'
/usr/bin/log show --start "<启动时间>" --style compact --predicate 'process == "Tivano" AND eventMessage CONTAINS "reentrantly"'
```

- **基线数字**：3.0.36 之前活跃使用时约每小时 9 条重入；3.0.37 每 10 分钟约 3 条哨兵记录；3.0.41 在 owner 主机连续约 9 小时、99 次切换（多数时候后台有 1–4 个对话在跑），哨兵、`Cycle detected`、`reentrantly`、`TextDisplayAudit` fault 全为 `0`。

## 回归时先查的版本

owner 明确要求：如果 3.3.0 之后回复空白再次出现（现场日志里哨兵、`Cycle detected` 或 `reentrantly` 重新非零），先把 `v3.2.2..v3.3.0` 当作第一嫌疑范围。这一版在渲染路径上动得较多：

- `09ccd5a9f`（12-14 交互性能轮，[interaction-regression-2026-12-14.md](interaction-regression-2026-12-14.md)）：`ThreadTimeline.invalidateMeasurements` 对只需重测的回显走轻路径，`outlineIDs` 重测改由 `widthLayout.hasBeenShown` 门控；`FrontMonitor` 拆到 `App/Views/Chat/FrontMonitor.swift`，改为经 ProbeView 按窗口订阅；`TimelineRows` 的 `HydraReportRow` 摘要缓存；`TimelineMinimap` 缓存。
- `98e84a3a1`：回收列的键盘归属。`ComposerTextView.makeNSView` 登记 `ChatColumnVisibility.claimKeyboard`，列重新显示时只有最新的输入框调用 `makeFirstResponder`（输入法激活从每次切换 2 次降为 1 次）。若重入签名里出现输入法同步，先查这条路径。
- 其他会话在同一版合入的渲染相关提交：`2c3c7fe3b`（时间线旧宽度溢出、I 形光标）、`ba4a8b6e4`（对话区宽度、`TableBlock` 收缩死锁）、`d54430438`（侧栏行 frame）、`c88211691` / `760c42be6`（子代理报告气泡与 `TimelineRows`）、`92811b257`（流式合并、报告旁路存储）。

排查方式不变：先用上面的 `/usr/bin/log` 命令拿 owner 主机现场签名，再按提交逐个对照 A/B，不凭代码阅读定案。

## 为什么修了 10 轮

1. **修的是下游症状，没切断触发。** 反复补自愈、重绘和审计，没有阻断宿主下探和渲染期嵌套事件循环。
2. **在触发条件不存在的环境（Thor）验证。** Thor 没有日常焦点切换和中文输入法停用，合成场景全绿掩盖了真问题。
3. **只测了对象生命周期的一步。** 第四阶段只测设置只读（`isEditable = false`），漏了同一轮布局里紧随其后的首次文本写入。
4. **系统栈只保留 59 帧，触发者被截掉。** 系统回溯断在 `GraphHost.flushTransactions()`，直到靠 `HostNestingSentinel` 抓完整调用栈才看到输入法同步。
5. **把“看起来对得上”当成根因，没等现场数据。** 凭代码阅读定案，不等 owner 主机日志归零就以为修完。

## 改动前的自检

- 这次改动会不会在渲染或布局中调用 AppKit 的同步 API（输入法、焦点、模态、同步 XPC），或同步强制外层布局？
- 有没有新增嵌入 SwiftUI 宿主的 `Representable`？是否实现了 `sizeThatFits` 自报尺寸？
- 有没有新增 `NSTextView` 子类，或在渲染期改文本、选区、`isEditable`、`isSelectable`？`inputContext` 是否受控？
- 验证方式按风险选：碰到上面三条机制时，用对照组能先复现签名的夹具验证；要确认现场修复，或改动风险较高时，经 owner 同意安装后，再用 `/usr/bin/log` 看哨兵与重入日志。局部重构跑现有检查即可。
