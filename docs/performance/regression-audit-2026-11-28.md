# 2026-11-28 页面渲染与运行时回归专项（基于 3.0.34-dev）

基线：`dev` `9e21ea244`（3.0.34-dev），工作分支 `perf/regression-3035`。

## 背景

`3.0.19-dev` 至 `3.0.34-dev` 连续落地了四轮文字布局主权改造（`ProseTextLayout`、`syncContent`、`TextDisplayAudit`）、`AnchoredPopover` AppKit 锚定弹窗、Toolbox 浮层、`@` 文件夹候选、从任意消息分叉（`Branch from here`）、Kimi `wire.jsonl` 脱离轮桥接以及无头代理协议 v1.1。本轮针对这些新增热路径与历史易回归区（环境值扇出、隐藏列空转、后台轮询、无界缓存）做全量回归排查、修复与 Thor `-O -wmo` A/B/A 实测验收。

## 做了什么

| 区域 | 根因 | 修复 |
| --- | --- | --- |
| 正文改宽与中文/Emoji 排版（`ProseRunView`、`LinkParagraphView`） | `ChatView.body` 每帧把实时宽度写入 `chatColumnInitialTimelineWidth` 环境值，击穿 `ProseRunView.equatable()`；`ProseRunRepresentable.prepare` 未调 `fixAttributes`，中文/Emoji/列表符号经 `NSTextStorage` 字体回退后与 `attributed` 属性不等，导致改宽每帧跑双份 TextKit 排版并常驻第二份 `NSTextStorage` | 移除 `ProseRunView` 对 `chatColumnInitialTimelineWidth` 的读取，非有限宽提案在 `ProseTextLayout` 内按宿主祖先宽度动态回退；`prepare` 与 `LinkParagraphView` 预构建阶段统一执行 `fixAttributes`；`LinkTextView` 持有不可变 `renderedSource` 提供安全 O(1) 引用匹配并在挂载后释放 `ProseTextLayout.Cache` 内的临时 `NSTextStorage` |
| 显示审计与视口外核对（`TextDisplayAudit`、`LinkParagraphView`） | `TextDisplayAudit` 2f 透明度检查未在遇到首个不透明字符段后提前退出；`reconcileDisplay` 对滚动视口外的段落仍执行完整核对 | 2f 扫描检测到 `alpha >= transparentTextAlphaThreshold` 立即 `break`；`reconcileDisplay` 对确属滚动出视口、无待复核项且无零高裁剪祖先的段落标记延迟核对，待滚入视口 `viewWillDraw` 时再执行 |
| 锚定弹窗与侧栏行挂载（`AnchoredPopover`、`SidebarView`、`EffortSlider`、`PromptEditor`） | `AnchoredPopoverCoordinator.init()` 在未打开时即创建 `NSPopover` 与 `NSHostingController`，叠加侧栏每行常驻 `RowActionsButton`；`SidebarThreadInteraction` 在非悬停/非拖拽行上仍每帧追踪根坐标几何 | `NSPopover` 与 `NSHostingController` 改为首次 `show()` 时惰性创建，`closingPress` 改存 `ObjectIdentifier` 避免强引用父弹窗窗口，`.tracksContent` 更新尺寸时临时关闭 `animates`；侧栏 `RowActionsButton` 与根坐标几何追踪改为仅悬停/打开/拖拽时挂载，分组标题悬停下沉为局部 `@State`，缓存未命中改读 `threadsUnobserved`；补齐 `PromptEditorPopover` 监听器析构清理 |
| 输入框 `@` 提及与按键扫描（`ComposerView`、`ComposerTextView`、`FileMentionText`） | 裸 `@` 在主线程线性扫描约 7.5 万条 `FileIndex` 条目；`refreshSuggestions` 在向后逐字符循环内反复从头枚举附件（$O(W \times N)$）；`FileIndex.built` 最多保留 24 份大仓库索引且不响应内存压力 | `FileIndex.build` 后台预计算顶层文件夹与首屏文件列表，裸 `@` 主线程切片降为 O(1)；`FileMentionText.mentionScan(upToModelOffset:in:)` 单次遍历完成词界定位；`FileIndex.built` 收紧至 `limit: 4` + `32 MB` 成本上限并接入 `.memoryPressure` |
| 时间线、分叉检查与隐藏列守卫（`ThreadTimeline`、`ThreadBranch`、`ChatView`、`SubagentPanel`、`HydraPanel`） | 右键消息时 `canBranch` 在主线程复制整份 `entries` 并执行全量 `ThreadBranch.slice`；`hydraWaitingTurns` 读受观察的 `entry.item.date` 且未缓存；`ReserveSlide` 环境值挂在 `ThreadTimeline` 根部；隐藏列仍触发 `git.refresh` 与未读重试链 | 新增零拷贝 `ThreadBranch.canSlice`（2,000 份随机文档等价性验证）；`hydraWaitingTurns` 改读 `unobservedItem.date` 并纳入 `TimelineBlockCache`；`reserveSlide` 环境读取下沉至迷你图容器；Live steps 面板传固定 `columnHeight: 0` 避免纵向改高击穿 `.equatable()`；隐藏列门控 `git.refresh`（显隐恢复时补刷）、未读重试、`FoldedAnswerView` 零高任务与迷你图滚动订阅 |
| Kimi `wire.jsonl` 轮询、无头代理与 `WorkingTreeWatch`（`ACPSession`、`EphemeralAgentRunner`、`WorkingTreeWatch`） | `KimiWireTailer` 在整个空闲保活期保持 80 ms 零容差轮询，未打开 `wire.jsonl` 前每 80 ms 全量重读 `session_index.jsonl`；`EphemeralAgentRunner` 每次工具结束在主线程重编 3 个脱敏正则、无内存压力回收、退出异步拆解可能漏停子进程；`WorkingTreeWatch` `realpath` 漏 `free` 且单次 1 s 超时即永久退回全量 `git add -A` | `KimiWireTailer` 打开文件后挂载 `DispatchSourceFileSystemObject` 即时唤醒，空闲期回退至 `1000 ms`（`250 ms` 容差）保底轮询，并对 `session_index.jsonl` 做 `(mtime, size)` 缓存与目录枚举 1 s 节流；`EphemeralAgentRunner` 预编译静态正则、保留正常 30 分钟 `idleTTL` 生命周期并接入 `.memoryPressure` 回收与退出同步 `stop()`；`WorkingTreeWatch` 修复 `free(resolved)` 并允许最多 2 次瞬时超时淘汰重建 |

## 撤回与不采纳（No-go）

1. **`AnchoredPopover.show()` 复用 `host.view.fittingSize` 替代临时 `NSHostingView`（已当场撤回）**：Thor 首轮实测抓出弹窗尺寸从 `330×586` 变为 `326×226`——原因是 `host.sizingOptions = []` 关闭了 `NSHostingController` 的固有尺寸桥接，`host.view.fittingSize` 返回 `0×0` 后落入 `300×200` 兜底，截断所有固定弹窗；且 40 次打开总耗时仅差约 13 ms（单次 ~0.3 ms，噪声内）。立即恢复 `NSHostingView(rootView: root).fittingSize` 并在 `ui_audit_checks.py` 加静态门禁守护。
2. **浮动面板注入 `.environment(\.isOnGlassPanel, true)`（不采纳）**：会将 `SubagentPanel`、`HydraPanel`、`UtilityChestPanel` 内胶囊与按钮从毛玻璃降级为平面半透明填充，改变视觉质感，按“不为性能牺牲外观”原则放弃。

## Thor `-O -wmo` 实测结果

测试机器：Thor（屏幕解锁在线，测量期间无 `xcodebuild`，`-NSAppSleepDisabled YES`，`1200×900` 窗口，预热 1 轮后 `Base -> New` 交替 3 轮取中位数）。产物目录：`~/Universe/Oort/tivano/private-artifacts/product-captures/perf-3035-verify-20261128`。

### 1. 六场景生产提取线束 A/B/A/B/A/B（基线 `9e21ea244` vs 新实现）

一致性核验：32 段中英混排/Emoji/列表 `ProseRunView` 最大高度偏差 **`0.000 pt`**；弹窗实测尺寸 **`330×586` vs `330×586`** 完全一致；裸 `@` 返回列表、按键词界提取、500 次 `canBranch` 布尔结果与 Kimi `notify` 唤醒行数全部 100% 一致。

| 场景 / 指标 | 基线三轮 (ms) | 新版三轮 (ms) | 基线中位数 | 新版中位数 | 变化 | 结论 |
| --- | --- | --- | ---: | ---: | ---: | --- |
| B1a `ProseRunView` 32 段中英/Emoji 冷挂载 | 44.25 / 44.49 / 45.24 | 45.16 / 45.05 / 44.81 | 44.49 | 45.05 | +1.3% | 噪声内（首拍 `makeNSView` 前仍需首次测量） |
| B1b `ProseRunView` 320 步实时拖拽改宽总耗时 | 10642.12 / 10736.56 / 10652.92 | 7362.08 / 7468.11 / 7412.73 | 10652.92 | 7412.73 | **−30.4%** | **显著改善**（保住 `.equatable()` + 消除 CJK 双倍排版） |
| B1b 实时改宽单帧 p50 | 33.19 / 33.18 / 33.16 | 22.25 / 22.25 / 21.96 | 33.18 | 22.25 | **−32.9%** | **显著改善** |
| B1b 实时改宽单帧 p95 | 36.99 / 37.40 / 37.22 | 28.81 / 30.75 / 30.34 | 37.22 | 30.34 | **−18.5%** | **显著改善** |
| B2 64 段无裁剪容器改宽核对 ×60 | 1731.53 / 1746.96 / 1812.32 | 1792.01 / 1824.85 / 1818.22 | 1746.96 | 1818.22 | +4.1% | 噪声边缘（全可见容器下无跳过收益） |
| B3a 侧栏 120 条会话行首次挂载 | 53.08 / 57.66 / 51.51 | 9.52 / 9.77 / 10.17 | 53.08 | 9.77 | **−81.6%** | **显著改善**（按需挂载 `RowActionsButton` + 惰性 Popover） |
| B3b 120 个常驻 `.anchoredPopover` 修饰器闲置初始化 | 57.27 / 51.58 / 50.99 | 43.76 / 44.15 / 43.95 | 51.58 | 43.95 | **−14.8%** | **有效**（省去闲置 `NSPopover` / `NSHostingController`） |
| B3c `AnchoredPopover` 打开测量 ×40 | 345.81 / 374.80 / 366.87 | 350.01 / 353.80 / 362.10 | 366.87 | 353.80 | −3.6% | 噪声内（保留 `NSHostingView` 保尺寸一致） |
| B4a 输入框裸 `@` 搜索 ×200（6 万文件仓库） | 14450.06 / 14394.72 / 14396.84 | 0.09 / 0.09 / 0.08 | 14396.84 | 0.09 | **−100.0%** | **消除卡顿**（单次从 ~72 ms 降至 <0.001 ms） |
| B4b 输入框含 8 个文件标签按键词界扫描 ×2000 | 78.80 / 79.79 / 79.69 | 2.63 / 3.07 / 2.59 | 79.69 | 2.63 | **−96.7%** | **显著改善**（单遍扫描替代逐字符重扫） |
| B5 右键消息 `canBranch` 检查 ×500（5000 条目会话） | 275.38 / 272.83 / 269.05 | 154.23 / 155.51 / 151.26 | 272.83 | 154.23 | **−43.5%** | **显著改善**（零拷贝 `canSlice`） |
| B6a `KimiWireTailer` ×4 未建 `wire.jsonl` 空闲 1.5 s CPU | 635.12 / 664.68 / 795.27 | 40.16 / 34.22 / 41.42 | 664.68 | 40.16 | **−94.0%** | **消除后台空转**（索引 stat 缓存 + 1 s 节流） |
| B6b `KimiWireTailer` ×4 已打开 `wire.jsonl` 空闲 1.5 s CPU | 3.33 / 3.31 / 3.74 | 0.61 / 0.61 / 0.66 | 3.33 | 0.61 | **−81.7%** | **有效**（空闲 1 Hz 保底 + vnode 事件监听） |
| B6c `KimiWireTailer` 空闲期写入 `notify` 唤醒延迟 | 3.18 / 72.02 / 72.36 | 1.50 / 1.16 / 1.33 | 72.02 | 1.33 | **−98.2%** | **显著改善**（vnode 写入即时触发，不再等轮询周期） |

### 2. 官方 `LinkTextView` S1–S3 基准（`-O -wmo` 对比 `9e21ea244`）

| 场景 | 基线中位数 (ms) | 新版中位数 (ms) | 单步 p50 (ms) | 单步 p95 (ms) | 不一致数 | 变化 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `s1_drag_width`（30 视图拖动改宽） | 28,761.65 | 28,782.34 | 41.78 | 44.47 | `0 / 20,430` | `+0.1%`（噪声内） |
| `s2_streaming_append`（300 块流式追加） | 1,667.75 | 1,650.70 | 5.36 | 9.61 | — | `−1.0%`（单步峰值 `14.84 → 10.14 ms`） |
| `s3_stack_remeasure`（整栈多宽重测） | 88.12 | 88.94 | 0.035 | 4.46 | — | `+0.9%`（噪声内） |

### 3. 真屏视觉、交互与离线门禁验收

- **本机 `verify.py`**：完整应用构建 + 45 项快速离线检查全部通过。
- **Thor GUI 与专项检查**：`text_height_heal_checks.py`（81 项静态 + 120 项运行时）、`selection_redraw_checks.py`（17 项）、`reply_selection_checks.py`（23 项）、`ui_audit_checks.py`（44 项 + `AnchoredPopover` 惰性/测量静态门禁）、`thread_branch_checks.py`（2,000 份随机文档 `canSlice` 与 `slice != nil` 100% 等价）、`ephemeral_agent_checks.py`、`kimi_adapter_stress.py`（全 12 场景含脱离 `notify` 续跑与后台唤醒）全部通过。
- **Thor 真屏 `-O -wmo` `FoldReplyRepro`（`hydraTwoTurn` + `--fold-repro-inject-zero`）**：`2/2` 通过，`blankSampleCount = 0`、`failureReasons = []`、子代理面板打开后自动收起（`hydraPanelOpenFinal = false`）、`reentrantHostLayouts = 0`。
- **Thor 真屏 `-O -wmo` `CursorRepro`（`composer-type`、`click-switch`、`programmatic-switch`、`select-switch`）**：`4/4` `verdict PASS`（首轮受桌面已开 Release 窗口遮挡致第 4 阶段 `INCONCLUSIVE`，隐藏背景窗口复测全通过）；Unified Log 全程 `reentrantly = 0`、`Cycle detected = 0`。

