# Tivano 性能手册

这是一本查阅手册，不是操作规程。它汇总了 2026-09 到 2026-11 之间四十多次性能修复、实验和审计：哪些方向做过，哪些有效，哪些撤回，哪些地方反复打补丁，哪些方向还没碰过。它的用途是在十几万行代码里先缩小范围，而不是替代现场测量。

本目录其余文件是单次调查的原始记录，数字和方法以那些文件为准；本文只做索引和归纳。

## 0. 怎么用

| 你遇到的情况 | 先看 |
| --- | --- |
| 又加了一批功能，想做一轮性能 | §2 热区地图 → §6 例行检查清单 → 实测后再选 §3 的手法 |
| 回归踩过的坑：有没有再犯、哪些修法不优雅 | §5 补丁叠补丁的区域 → §4 撤回与不如不修 → §6 |
| 想找没做过的新方向 | §7 欠账与空白 |
| 要测量或证明效果 | §1 测量教训 → §8 工具箱 |
| 查某次历史修复的来龙去脉 | §9 案例索引 |
| 改时间线、文字视图、嵌入宿主或窗口布局 | [render-path-invariants.md](render-path-invariants.md) |

使用时的几条约束：

- **历史方向只是候选，不是结论。** 每一轮都先在现场测到热点，再回来看历史上是否有同类机制。症状相同不代表根因相同，同一个手法在一个症状上无效，换个症状可能有效（见 §4 “移出窗口”的两次结果）。
- **代码在变。** 3.0 瘦身删了大量代码和探针，引用的符号、行号和探针可能已不存在；动手前先确认机制还在。
- **数字是当时那台机器、那个负载下的观测，不是阈值。** 不要把本文数字写成检查门槛，除非 owner 另行批准。
- **不为性能牺牲外观、交互语义或数据安全。** 历史上几次 no-go 都是因为这个（§4）。

## 1. 先记住的测量教训

这些是历史上代价最高的错误，每一条都导致过结论撤回或白做。

1. **先确认指标口径。** Instruments 的 `hitches-renders` / `hitches-gpu` 统计全屏合成帧，不分进程，空闲的计算器也报 61 帧/秒；只有 `hitches-updates` 按进程统计。2026-10-24 的“空闲 60fps 重绘”就是这样误读后撤回的。主线程心跳间隔是排队延迟，不是 FPS；组件微基准的百分比不是整机收益；进程 CPU 不包含 WindowServer/GPU 合成。
2. **同一二进制交替 A/B/A，噪声内就写噪声内。** 用 `-O` 构建，改前改后交替至少两轮。10-24 的滚动预加载被静态审计评为“高影响”，A/B 后落在噪声内；10-28 侧栏搁置 A/B 也在噪声内；#51（链接长段落反复测量）的修复有 `sample` 依据，但 A/B 没复现原问题，效果至今未证实。
3. **确认两边负载真的一样。** 11-15 perf-squeeze 的 `scroll_and_load_earlier` 场景，前后两版滚到的文档范围不同（docStart 2989 vs 5857），这一项的前后对比不可直接比较。探针要核对动作确实发生（10-16 渲染探针直写 `NSClipView` 被底部跟随覆盖，161/220 次回调错位，整轮作废），也要核对最终文本和增量条数。
4. **`sample` 里全是 SwiftUI 布局，不代表根因是 SwiftUI。** 2.2.6 主线程 98% 的采样里 Tivano 自己的代码只有 4 个样本，真因是 follow-up 入队后立即出队、再放回的死循环在不停改被观察状态。看到布局占满时，先找是谁在改状态。
5. **环境干扰会让整轮数据作废。** 已知的有：锁屏（`CGSSessionScreenIsLocked`）、Stage Manager 把窗口挪走导致点击落到 Release、测量期间有 `xcodebuild` 在跑、App Nap、`sample` 自身扰动计时。Instruments `--launch` 下部分探针参数不生效，要直接启动后 `--attach`。
6. **静态审计会高估，也会错判。** 10-11 大审计经复核撤回了多条缺陷判断；10-18 的“后台 delta 扇出到侧栏”假说查下来不成立（高频 delta 不触发 `threadsRevision`）。审计结论要么实测，要么标明未验证。
7. **整机性能开关不能当实验变量。** 旧 Performance Mode 一次改动背景、玻璃和多处动画，还会持久改写 `clearerBackdrop`，用它做 A/B 无法归因。
8. **复现里的 0 只有在对照组先复现出现场签名时才算证据。** 11-28 前两阶段 `CursorRepro` / `FoldReplyRepro` 全程 `reentrantly = 0`，负对照里重入也是 0，同期现场仍约每进程每天 50 条；第三阶段的夹具先让对照组产生 8 条同签名故障，再看修复后归零。
9. **CPU 不满不代表不卡，压测复现不了的代价要回现场看。** 12-14 Thor 切换剖析里约 18% 的主线程忙碌时间是同步等待输入法进程的 XPC（嵌套 run loop），不计入任何进程的 CPU；活动监视器按秒平均，单次 100–600 ms 的阻塞几乎不动 CPU 列。同一轮的整段重建修复在压测里测不出耗时差（压测 lead 时间线只有 3 行，重建本就便宜），只能靠 owner 主机 `SwitchLatency` 的长时间线数据确认。
10. **`VStack` 里子项上的 `.id()` 是整个列表项的身份。** 12-14 时间线的 `.id(runtime.threadID)` 之后挂的 `safeAreaInset`（输入框）与 `overlay`（标题行、面板）在回收列换线程时随之整体重建，离线 SwiftUI 测试可复现，包进 `ZStack` 则不会。重建时 SwiftUI 还会先把新输入交给将被移除的旧视图，所以按线程判断“是不是旧视图”不可靠，要按实例判断。

## 2. 热区地图

“投入”是历史上相关修复的大致轮数（CHANGELOG 与提交合计），反映的是哪里反复出事，不代表现在一定还有问题。

| 区域 | 投入 | 主要文件 | 反复出问题的机制 | 现有守护 | 状态 |
| --- | --- | --- | --- | --- | --- |
| 时间线滚动与跟随 | 极高（约 20 轮） | `App/Views/Chat/ThreadTimeline.swift`（约 21 个性能提交） | 从 SwiftUI 几何回调推断读者意图；re-pin 阈值反复调整 | `timeline_performance_checks`，`--timeline-stress`，`--held-drag` | 近期刚调过，动之前先读守护检查 |
| 历史上翻加载 | 高（11-11 至 11-16 四个提交） | `ThreadTimeline.swift`（`loadEarlier`、`HistoryAnchorMath`、`ScrollViewProbe`） | 新页增高与滚动补偿不在同一拍 | `timeline_performance_checks`，`--history-scroll`，`--history-flick` | 已收敛到同拍同步补位 |
| 流式渲染（Markdown、淡入、选择） | 高（约 10 轮） | `UI/Markdown/MarkdownView.swift`、`StreamVeil.swift`、`LinkParagraphView.swift`、`ProseRunView.swift` | 每个 token 对整段做全量工作；Representable 测量与更新时序错位 | `ui_audit_checks`，`markdown_typography_checks`，`selection_redraw_checks`，`text_height_heal_checks` | 主要热点已修；新增渲染路径要重新检查 |
| 切会话与冷打开 | 中高 | `RootView.swift`、`ThreadTimeline.swift`（`TimelineWindow`）、`AppModel.swift` | 首帧构建块数、焦点链遍历、整段重建 | `first_send_checks`、`switch_latency_checks`；`SwitchLatency` 打点（全版本） | 没有自动化延迟回归检查 |
| 隐藏/遮盖列与后台空转 | 高（打地鼠式） | `RootView.swift`、`ChatView.swift`、各动画视图、`RenderBudget.swift` | 每个新动画或轮询功能都带来一份空转成本 | `weather_window_checks`（仅 Weather） | 新功能最容易在这里回归（§6） |
| 设置页 | 中高 | `App/Views/Settings/*` | 大页面整体构建、窗口级动画、长列表、每次打开重新加载目录 | `settings_performance_checks`（`SettingsInteractionProbe` 已退役） | 页面构建 30–130 ms 未解决 |
| 侧栏 | 中 | `App/Views/Sidebar/SidebarView.swift` | 悬停与未读重建整列表、O(N) 扫描；子代理头像卡片随任一 head 变化整行重算 | `sidebar_performance_checks` | 12-14 头像卡片改为 `Equatable` 叶子；数百会话规模从未测过 |
| 主题、玻璃、Creation | 中 | `UI/Chrome/Chrome.swift`、`ChromeMaterial.swift`、`AppTheme.swift`、`AppIconManager.swift` | 切换主题时视图身份改变；全局通知 × 保留的列 | `weather_window_checks`（部分） | 玻璃的 GPU 成本只测过一次 |
| 存储与持久化 | 中高 | `Services/Store/Storage.swift`、`ThreadRuntime.swift`（`snapshotForSave`）、`TokenLedger.swift` | 主线程同步写、整库编码、O(N) 扫描 | `data_safety_audit_checks`（slow），`runtime_storage_checks`（slow） | 有欠账（§7） |
| Provider 子进程与网络 | 中 | `Services/Providers/*`、`Services/MCP/*` | 每条消息拉起 CLI、无界缓冲、取消后不清理 | `codex_one_shot_checks`，`runtime_audit_checks` | 新接入的 Provider 需要逐个检查 |
| Hydra 运行时 | 高 | `AppModel+Hydra*.swift`、`HydraProgressBar.swift`、`ThreadRuntime.swift` | 队列死循环、逐帧工作、主线程保存 | `hydra_idle_checks` | 新的 Hydra 机制容易引入新循环 |
| Watchdog 与诊断 | 中 | `Core/Support/HangWatchdog.swift` | 诊断自身的开销被算成卡顿 | `runtime_storage_checks` | 稳定 |
| 输入框 | 中低 | `App/Views/Composer/*` | 每次按键重建列表、同步读盘 | `ui_audit_checks`（FileIndex 合并） | 按键延迟从未测过 |
| 启动 | 极低（1 次） | `TivanoApp.swift`、`AppModel.bootstrap` | — | 无 | 空白 |
| 内存增长 | 低 | `Core/Support/MemoryPressure.swift`、`RecentCache.swift` | 缓存无上限、闲置运行时不释放 | 无 | 空白 |

## 3. 行之有效的手法

按手法分类。每类给出适用信号、代表案例和已知的坑。

### A. 收窄观察和失效范围

**信号：** 某个高频字段一变，大范围视图跟着重算。
**案例：**
- `TimelineEntry.hasImages` 独立成标志位，`ThreadTimeline.body` 不再因每次工具输出 flush 重算（`4fc87d1ee`）。
- `controlThreadMembershipRevision` 从 `threadsRevision` 拆出（`2448c7ab4`）；`sidebarPlacementRevision`、未读状态从侧栏列表重建中隔离（`a715d85d8`、`1f7c17492`）。
- `ProviderRegistry` 丢弃无变化的通知并批量更新；悬停只重画背景（10-18 夜间专项）。
- `.equatable()` 边界：`ThreadTimeline`、`ProseRunView`、`SidebarThreadRow`。

**坑：** 收窄后要确认真正需要的更新还能到达（10-21 审计修过 Today 视图来回切换后的重建）。

### B. 看不见就停

**信号：** 被遮盖、隐藏或在后台的界面仍在占 CPU。
**案例：**
- 隐藏的聊天列停掉淡入时钟、计时器、空白修复循环、闪光动画（1.2.7、1.3.0、1.4.0、2.0.0 多轮）。
- 滚轮监视器先检查 `isHiddenOrHasHiddenAncestor`：1 个可见列加 8 个隐藏列时，每个滚轮事件的命中测试从 9 次降到 1 次。
- 后台流式会话的 flush 节流到 1 Hz，打开时追平（2.5.12，`offscreenFlushMilliseconds`）。
- Weather 窗口空闲时整个卸载，模糊从 12 次降到 4 次（`fd81168b5`）。
- Hydra 进度条：逐帧遍历 → 缓存 → 停止逐帧工作 → 改用 Core Animation 图层 → 隐藏时释放 CA 槽位，最终主线程几乎零成本。

**坑：** `isHidden` 不等于被别的窗口遮挡，也不覆盖设为隐藏之前那 0–450 ms 的过渡。把视图移出窗口并不能阻止 SwiftUI 继续计算（§4）。现成的工具有 `RenderBudget` / `ScrollActivity`、`FrontMonitor.isVisible`、`ChatColumnVisibility`（环境里每列一个不变的对象，只读 `isShown` 的视图随显隐重算；不要改回翻转环境值，那会让整列失效）。

### C. 增量代替全量

**信号：** 每次追加都扫描全部历史，代价随会话长度增长。
**案例（数字为组件基准，不是整机收益）：**
- `ThreadRuntime.entries.didSet` 全量比对改为显式 `bindEntry` / `removeEntries`：2 万行时每次追加 61.5 ms → 0.002 ms。
- `snapshotForSave` 缓存位置：2 万行时 27 ms → 5.4 ms。
- `StreamVeil` 只重新切分最后一个字素和新增尾部：CPU 降 72–79%。
- `LinkParagraphView` 前缀与属性都不变时只追加后缀：同一二进制 A/B/A，进程 CPU 降约 20%，选择不丢。
- `DiskWriter` 每次保存只列一次目录：1 万轮时 157 ms → 39 ms。
- `TimelineMeasurements` 用增量均值、前缀和加二分查找替代 O(N) 高度遍历。

**坑：** 增量路径必须有退回全量的严格条件。字体回退（尤其 emoji）会让属性前缀不匹配，此时必须退回全量，不能为跑分放宽。改算法前，先在独立的 `-O` 测试里证明新旧等价（历史上做过 17 万次 Unicode 状态比对、2038 例 TextKit 比对、250 次保存快照比对）。

### D. 缓存和预编译

**信号：** 同样的输入被反复解析、编译或测量。
**案例：**
- 正则字面量放进 `static let`：`hasSentDelegationBlock` 每次约省 13 ms，因为正则字面量每次调用都会重新解析。
- 用 `memmem` 做字节查找：MentionScanner 正文构建 52 ms → 2.5 ms。
- `LinkTextView` 按 4 个宽度缓存高度，文本不变时命中直接返回不碰容器（#51；3.0.19-dev 改由显示栈测有限宽、每视图 `TextHeightMeasurer` 测无限宽）。
- 模型选择器保留裁剪后的列表；`PreparedProseRun`；Dock 图标渲染缓存；Markdown `blockCache` 复用流式解析结果，结束时不再重新解析。

**坑：** 失效条件比命中率重要。工具图片路径缓存改成 2 秒 TTL 加负缓存后反而更慢，还把新生成的图片藏了起来，已撤回。缓存命中时不能有副作用：11-14 一版缓存在命中时改了文本容器宽度，排好的布局因此丢失，lead 当场改掉。缓存要有上限，并接入 `MemoryPressure`。另外，TextKit 复用显示栈时有两处隐蔽开销：`NSTextContainer` 开启 `widthTracksTextView = true` 会让 AppKit 在每次改宽时同步排完整段文字（屏外视图也一样，微基准 340 次改宽 2634 ms，改为在 `setFrameSize` 手动设容器宽仅 0.8 ms）；在显示栈测量时改容器宽会触发 `NSTextView` 以相同尺寸回调 `setFrameSize`，若此处无条件把容器拉回 `bounds.width` 会撤销测量并引发排队重排暴涨（20430 次核对 1021 次不一致、累计 343 s），只在真实宽度变化时对齐即可（`text-display-structure.md`）。核对或自愈里不要对文字变化和外框变化整段 `needsDisplay`：流式回复每块都会长高，整段重画让每块多约 0.34 ms（11-24）。

### E. 移出主线程

**信号：** 主线程上有同步 I/O、编码或解码，或者 Keychain、签名校验这类可能阻塞的调用。
**案例：**
- Token 用量后台写盘，消除约 2 秒一次、随历史变长的周期卡顿（2.2.12）。
- 每个 Hydra head 的首次整库保存改为后台（`997b2a0ac`）。
- 大图缩略与编码移出主线程：主线程阻塞 103 ms → 0.02 ms，载荷 57 MB → 7 MB。
- Keychain 读取 `offMain`，带 5 秒超时；`claude auth status` 缓存 5 分钟；更新签名校验、favicon 处理、`DiffParser` 都已后台化。

**坑：** `@MainActor` 里的非结构化 `Task {}` 会继承主线程。移出主线程可能让总耗时变长（大图案例总时间 103 → 197 ms），只能说主线程不再卡，不能说“更快”。保存顺序与失败回滚要保住（首条消息先显示，保存失败时回滚）。

### F. 合并与节流

**案例：** 流式 `flushDelay` 16/45/90 ms；`StreamLoad` 按并发 head 数调整节奏；整库保存至少间隔 4 秒；`ThemeManager.didChange` 每次切换只发一次；perf-squeeze 后 Hydra 10 head 的面板 flush 间隔中位数 290 → 80 ms。

### G. 窗口化挂载

**案例：** 按身份标识的 `MountedWindow` 加高度占位；`TimelineWindow.initial` 从 24 改为 12（冷打开时第二次约 200 ms 的卡顿基本消失）；`firstPaint = 3`，先画一屏；12 轮分页。

**坑：** 时间线目前用 eager `VStack` 配合自己的窗口化挂载。当时（1.7.0）`LazyVStack` 在某行处于窗口边缘时把整个应用冻住，所以才改成 eager；后来的 1 pt 推挤问题也是旧的 lazy 栈留下的补丁（`timeline-jitter.md`）。如果以后要换别的布局（新的 SwiftUI lazy 容器、AppKit 列表等），可以试，但要用 `--timeline-stress` 和历史上翻探针重新验证三件事：窗口边缘不冻结、没有重排或空白帧、滚动跟随和历史补位行为不变。“分批装载”在 eager 栈上会造成重排，CPU 反而上升，当时已放弃。

### H. 直接删掉工作

**案例：** 跨版本共享库轮询（加上一天后删除）、Token 热力图、Jev 影子测试、`URLCache` 磁盘缓存（75 分钟写入超过 2 GB）、Codex 一次性调用下载插件目录（每次 34–65 MB → 0.72 MB）、会让时间线空白的折叠动画、整窗动画。

**判断：** 删功能的收益通常最确定。先问这项工作是否必要，再问怎么让它变快。

### I. 补偿放进同一拍，必要时下沉到 AppKit

**信号：** SwiftUI 的几何回调晚一拍，补偿总是慢一帧，在补偿上继续叠补偿。
**案例：** 历史加载由 `HistoryAnchorMath.syncShift` 在 documentView 增高的同一次布局中同步补位，滚轮累计量和 clip 基线一起重置；读者意图改由 `ScrollViewProbe` 的滚轮事件和手势阶段判断，不再从几何变化去猜。

## 4. 没用的、撤回的、修了不如不修的

| 尝试 | 结果 | 原因 | 来源 |
| --- | --- | --- | --- |
| SwiftUI `TextRenderer` 绘制透明度做淡入 | CPU 反而 +12.5%，已删 | 绘制路径比重建文本更贵 | `incremental-veil-state.md` |
| 无链接的纯文本改走原生 `LinkParagraphView` | CPU −47%，但 no-go | 48 个排版用例里只有 8 个一致：粗斜体、删除线、emoji 高度都不对 | `native-text-layout-investigation.md` |
| 设置页遮盖时把聊天列移出窗口（10-18） | CPU 1.94 s vs 1.94 s，已撤回 | 视图移出窗口后 SwiftUI 仍在计算 | `overnight-2026-10-18.md` |
| ↳ 同一手法用于切换主题（11-16） | 有效：502 → 123 ms | 症状不同：主题通知让 9 个保留列同步失效 | `8e4a6e86c` |
| 工具图片路径缓存加 TTL 和负缓存 | 更慢，新图片看不到，已撤回 | 原来永久正向缓存的失效条件是对的 | `overnight-2026-10-18.md` |
| 设置页常驻不销毁 | no-go | 约 30 处生命周期依赖、60 处改动，收益只有约 60 ms | 10-24 记录 |
| 时间线分批装载 | 放弃 | eager 栈重排，CPU 上升 | 10-24 记录 |
| 用不透明背景替代玻璃 | 滚动回调 p95 −13% 至 −24%，但 no-go | 改变外观 | `render-cost-probe-review.md` |
| Performance Mode 去掉所有阴影 | 当天恢复了窗口阴影和圆角 | 设置窗口和主窗口糊在一起 | CHANGELOG 1.7.1 → 1.7.3 |
| Performance Mode 关闭 Clearer glass | 后来修正 | 关掉后永久改写了用户设置 | CHANGELOG 1.2.6 → 2.0.0 |
| 跨版本共享库：每秒轮询加主线程三方合并 | 一天后整体删除 | 后来版本库分离，这套机制不再需要 | `8312cb913` → `172225aeb` |
| Claude/Codex CLI 每 12 小时后台静默更新 | 撤回，只读检查版本 | 后台开销和不可控的副作用 | CHANGELOG 1.1.0 |
| 滚动预加载被评为“高影响” | A/B 落在噪声内，评分已下调 | 静态判断高估 | 10-24 记录 |
| `AnchoredPopover.show()` 改用 `host.view.fittingSize` 省临时 `NSHostingView` | 单次省约 0.3 ms，已撤回 | `host.sizingOptions = []` 关闭固有尺寸桥接，`fittingSize` 返回 `0×0` 并回退到 `300×200` 截断固定弹窗 | `regression-audit-2026-11-28.md` |
| 聊天浮动面板统一注入 `isOnGlassPanel = true` | no-go | 把面板内胶囊与按钮的毛玻璃降级为平面半透明填充，改变外观 | `regression-audit-2026-11-28.md` |
| 启动时归档库 `library-cold.json` 与热索引并行读取解码（带文件指纹校验） | 6 轮 A/B/A 比值 0.72–1.34、均值约 1.0，已撤回 | 本机常驻负载下第二线程不能稳定重叠；串行基线 134–177 ms，本就低于 300 ms 阈值（早先 307 ms 测于编译并发期间，作废） | [composer-and-library-startup-2026-12-05.md](composer-and-library-startup-2026-12-05.md) |

**Performance Mode 已按 owner 决定移除（3.0）。** 老设置在启动时迁移为 Texture 主题；不要把它当作性能手段恢复，性能改动应作用于默认外观本身。旧键只剩 `AppSettings` 的迁移读取；侧栏放大和设置图标栏阴影的遗留读取已在 11-17 清除。

## 5. 补丁叠补丁的区域

回归时重点看这几处。共同的气味：**同一个症状第三次修，修法还是加阈值、加定时器、加兜底**。这时应该停下来，怀疑信号源或模型本身选错了。

1. **滚动跟随与 re-pin。** 两个产品阶段加起来修了 8 次以上，阈值来回改：48 → ≤1 → 8 → ≤1 pt（`6723c7182`、`95564b207`、`067c1a15b`、`504ae4a41`）。根子在于从 SwiftUI 的异步几何回调推断“读者是不是在滚”。转折点是改用 AppKit 的滚轮事件和手势阶段，加上按住触控板保持拖动状态。现状：向上任意位移立即停止跟随，只有距底部 1 pt 以内才重新贴底。由 `timeline_performance_checks` 守护。
2. **历史上翻加载。** 2.0.22 → 2.5.26（提前一屏预加载）→ 2.5.31（停止一路连锁加载到最早的消息）→ 3.0.0-preview.6（同拍补位）。11-11 的修复 5 分钟后又补了一次：读者一滚动就必须取消待执行的位置校正。现状是同步补位、滚轮累计量和 clip 基线一起重置、一次只加载一页，加上异步兜底。
3. **隐藏列：保留还是释放。** 为了切换快一直保留更多列，代价陆续出现：主题切换时 N 列同步失效（502 ms）、焦点链遍历隐藏列、内存占用。现状：列移出窗口、显示时追平，内存压力时释放。**今后任何全局变化（主题、字体、语言、设置）都要乘上保留列数来评估。**
4. **后台空转打地鼠。** 计时器、淡入、闪光、Skylight、Keepsakes、Weather、Hydra 进度条，几乎每个动画或轮询功能上线后都要补一轮“隐藏时暂停”。这不是修法本身有问题，而是新功能缺一道检查，见 §6 第 2 条。
5. **布局过程中重绘导致中止。** 先给单个视图加保护，崩溃挪到下面的滚动视图；最后泛化成 `DCDisplayCycleGuardedWindow`，捕获后推迟到下一轮执行。它能挡住崩溃，也可能掩盖布局循环。排查卡顿时要看它的 `os_log`（`dev.tivano.Tivano` / `window`）有没有风暴。
6. **Watchdog 干扰自己。** `/usr/bin/sample` 自身的开销被算进下一次卡顿，后来限制为每分钟最多一份报告并重置 CPU 基线。各类超时被反复收窄（Hydra 等待用户、agy 30 分钟），每加一种新的长任务，都要检查 watchdog 的豁免条件。
7. **Hydra 队列与自旋。** 1.7.2 快照自旋、2.2.6 放回队列死循环、2.2.12 泄漏的 0.1 秒检查。共同形态是“入队 → 立即同步出队 → 启动 → 条件不满足再入队”。新增队列或重试逻辑时，确认不满足条件时出队一侧会停下来等，而不是马上重试。
8. **空白回复与嵌套宿主重入。** 自 2.x 起修了约 10 轮，前几轮多在补 0 高自愈和审计；真因是聊天列宿主渲染中途发生窗口布局下探（`ThreadColumns` 未自报尺寸）或输入法同步转动嵌套事件循环，导致 SwiftUI 跳过布局或重入视图图。切断这两条路径后（嵌套宿主的 Representable 实现 `sizeThatFits`、渲染期不进嵌套事件循环并收口 `NSTextView.inputContext`），3.0.41 在 owner 主机连续约 9 小时、99 次切换中哨兵、`Cycle detected`、`reentrantly` 全归零。改相关路径前先读 [render-path-invariants.md](render-path-invariants.md)。

## 6. 例行检查清单

适合在“加了很多新功能，做一轮性能”时扫一遍，也适合时不时瞥一眼。每条都对应历史上真实出过的问题。grep 提示只用来缩小范围，不代表命中就是问题。

| # | 看什么 | 快速定位 | 历史例 |
| --- | --- | --- | --- |
| 1 | 视图 `body` 是否读了流式或高频字段 | 新视图里读 `entry.item.content`、`runtime.` 的流式字段 | `hasImages` 回归（`4fc87d1ee`） |
| 2 | 新动画、计时器、轮询在隐藏、遮盖、滚动、最小化时是否暂停 | `TimelineView(.animation`、`Timer`、`CADisplayLink`、`Task.sleep` 循环；看是否接了 `RenderBudget` / `FrontMonitor` / `ChatColumnVisibility` | §5 第 4 条 |
| 3 | 主线程同步 I/O、整库编码、同步保存 | `writeThreadSynchronously`、视图或 `@MainActor` 里的 `JSONEncoder`、`Data(contentsOf:)`、`FileManager` | Token 用量 2 秒卡顿；首条消息等保存 |
| 4 | 每次调用都重新编译的正则或重新解析 | 非 `static` 的 `Regex` / `NSRegularExpression` / 正则字面量位于热函数里 | `hasSentDelegationBlock` 约 13 ms 一次 |
| 5 | 每个 token 对整段做全量工作 | 流式路径里的 `Array(string)`、`String.count`、整段 `NSTextStorage` 替换、整段正则 | StreamVeil、RichLink、`.textSelection` |
| 6 | 入队后立即同步出队的循环 | `enqueue…` 里直接调用 `flush…` / `drain…` | 2.2.6 主线程 98% |
| 7 | 大范围 `withAnimation` 或整窗动画，尤其折叠展开和设置切换 | `withAnimation` 包住影响整列或整窗的状态 | 树折叠导致时间线空白 |
| 8 | 每条消息或每次打开都拉起子进程、发网络请求、读 Keychain | `Process(`、CLI 调用、`security`、`auth status` | Claude 身份缓存；Codex 一次性调用参数 |
| 9 | 新的全局开关乘以保留列数 | 主题、字体、语言等全局通知的订阅者 | Creation 切换 502 ms |
| 10 | `ForEach($array)` 绑定 | `binding_removal_checks` 会拦截 | #51 崩溃 |
| 11 | 缓存是否有上限、能否在内存压力下释放 | 新的 `[Key: Value]` 静态缓存是否用了 `RecentCache` 或订阅了 `.memoryPressure` | — |
| 12 | `@MainActor` 里的非结构化 `Task {}` 做重活 | `Task {` 后接解析、编码、diff | `DiffParser` 改为 `@concurrent` |
| 13 | 取消、超时、清理是否完整：进程、传输、监听器 | 新的 `addObserver` / `NSEvent.addLocalMonitor` 有没有对应移除；`AsyncStream` 取消 | 10-21 服务审计 |

## 7. 欠账与空白

### 列过但没做，或状态未知

动手前先确认现状，下列条目可能已被后续改动覆盖。

- **整库 JSON 编码**：忙碌时约每 4 秒序列化整个库，开销随 Hydra 任务数增长，从未在真实库上测过（`audit-2026-10-28-core-data.md`）。
- **`snapshotForSave`** 仍会遍历全部条目来构建 head 和脏轮列表，只有位置分配做了缓存；`writeThreadSynchronously` 仍在主线程的若干路径上调用（`AppModel.swift`、`ThreadRuntime.swift`）。
- **设置页构建**：切页冷启动 30–130 ms，Providers 页最重。General 页剖析结论是：外观不变的前提下最多再省 10–20 ms（系统开关约 2 ms/个）。
- **文件图标和附件预览**的同步小读盘（`FileIcons.icon`、`AttachmentPreview`）。
- **`WindowChrome.fitTitlebar`** 可能自我重入，只是理论候选，从未证实。

> 注：此前列出的三项已解决并移出——`DetailView` 运行集合 O(N) 扫描（已移除，attention 集合与 `MinuteClock` 亦于 3.0.23-dev 增量/暂停化）、Markdown 96 条预热顺序问题（已于 3.0.23-dev 修正）、每次 shell 命令后全仓库 git 扫描（已于 preview.26 改为 `WorkingTreeWatch` FSEvents 屏障 + 增量 pathspec）。

### 从没系统做过的方向

- **冷启动**：只有一次“启动后再加载库”的改动，从未测过启动时间、库解码耗时、Provider 探测成本。
- **内存**：没有长会话的内存增长或泄漏探针，没有缓存峰值的测量。
- **规模**：数百个会话或项目时的侧栏、搜索、归档。
- **输入框按键延迟**：大草稿、大量附件时。
- **内置终端（SwiftTerm）、搜索、diff 面板、Quick Chat、语音**：几乎没有性能记录。
- **玻璃与 WindowServer/GPU 归因**：只做过一次渲染探针，0–450 ms 过渡期没测过。
- **真实触控板物理**：所有滚动探针都用合成事件。

## 8. 工具箱

### 离线检查（`python3 scripts/verify.py`）

| 检查 | 级别 | 守护内容 |
| --- | --- | --- |
| `timeline_performance_checks` | fast | 滚动跟随、读者意图、历史补位数学、`TimelineMeasurements` 2 万次更新、隐藏列抑制 |
| `first_send_checks` | fast | 首条消息先显示再保存；新会话跳过读历史 |
| `codex_one_shot_checks` | fast | Codex 一次性调用不加载插件、apps、遥测 |
| `hydra_idle_checks` | fast | agy 超时与 Hydra watchdog 的放弃条件 |
| `weather_window_checks` | fast | Weather 在有任务、调整尺寸时暂停，帧率 ≤30，昂贵绘制不回来 |
| `runtime_audit_checks` | fast | 发送、中断竞态，32 MB 载荷，MCP 取消 |
| `background_task_checks` | fast | Claude 后台任务期间不关闭会话 |
| `binding_removal_checks` | fast | 拒绝 `ForEach($...)` |
| `ui_audit_checks` | gui | 解码、解析、FileIndex 的过期结果丢弃与按键合并、`AnchoredPopover` 惰性初始化与理想尺寸测量不变量 |
| `selection_redraw_checks` | gui | 选择重绘的脏区范围 |
| `text_height_heal_checks` | gui | `LinkTextView` 与 `ProseTextLayout` 纯 SwiftUI 行高主权、Representable 同步测量与有限宽约束、`ProseRunView` 免环境宽度击穿与 `fixAttributes` 归一化、`StreamVeil` 显隐、`TextDisplayAudit` 视口/透明度提前退出及跨层零高裁剪不变量、`SpinnerLayerView` 异步失效与非动画标题栏无同步强制布局、嵌套宿主零重入 |
| `host_nesting_checks` | fast | 把 SwiftUI 宿主作为子视图的 Representable 必须实现 `sizeThatFits`；`isEditable = false` 必须延后到主队列，`LinkTextView` 在此之前暂存选择开关；每个 `NSTextView` 子类必须声明 `override var inputContext`（`LinkTextView` 为 `nil`，`ComposerNSTextView` 仅在第一响应者时返回 `super.inputContext`） |
| `switch_latency_checks` | fast | `SwitchLatency.start()` 全版本运行（无 Dev/Preview 门控）；`showsTitles` 仅在 Dev/Preview 打开，`label` 及所有接收标题的函数均声明 `@autoclosure`；调用点 `SwitchLatency.note` 仅传无内容文本、`noteSwitch`/`noteColumn`/`notePrebuilt`/`beginAction` 必须带 `title:` 标签，`.public` 日志插值不含 `title` |
| `python_compat_checks` | fast | 每个 `scripts/*.py` 须能按 Python 3.9 语法解析，且未启用 `from __future__ import annotations` 时签名与模块级注解不得用 `X \| Y`：构建机用系统 Python 3.9 跑检查，新版 Python 下通过的写法会让检查在导入时就失败 |
| `host_nesting_harness_checks` | gui（不可见） | 聊天列渲染中途发生窗口布局时不下探进聊天列：对照组复现重入故障，生产实现零故障且框架不变；生产哨兵记录可符号化到触发调用 |
| `input_context_sync_checks` | gui（不可见） | 离屏且不激活应用，编入生产 `inputContext` / `isSelectable` / `isEditable` / `pendingSelectable` 声明：普通可编辑对照组先复现输入法同步，生产实现在渲染期文本写入、选区调整、选择开关与挂入窗口均零次同步，且输入框仅在第一响应者时持有输入上下文 |
| `sidebar_performance_checks` | fast | 侧栏子代理头像卡片为 `Equatable` 叶子并按侧栏宽度预置宽度、移除 `HelperStubRow`/`model.threadCount` 动画、折叠父行子代理走 `foldedParentsWithHeads` 与 `placementChanged` 豁免 `isInPanel`、仅悬停显示折叠箭头、滚动标志走 `ObservedValue`、呼吸环无变化不开事务、`hasWorkingHelpers` 只走 `childIDs(of:)` |
| `switch_column_checks` | fast | `WindowLiveResize` 按列代理转发与无翻转 `HostedEnvironment`、`HostedChatColumn` 不读 `isShown` 且缓存切列守卫 `paneSize`/`initialFrame`、未访问预建列驱逐防抖动、`RootSelectionReaction` 与 `AppCommands.existingRuntime` 隔离、显示焦点延后一拍且保持归属守卫、隐藏列 `offscreenFlushMilliseconds >= 5000` 及回合结束/面板阶段守卫 |
| `settings_performance_checks` | fast | Codex 语音目录进程内复用并延后首载、子代理模式路由表用卡片级宽度与悬停叶子、仅待滚动的行挂几何探针 |
| `composer_warm_checks` | fast | 按键预热的工作区延后判定 1 秒内复用、`isLocalCheckoutBusy` 只看使用工作区的运行时、`accentNSColor` 缓存随主题与外观失效 |
| `stream_parse_checks` | fast | 缩略图按文本指纹缓存条目、`HydraReportRow` 摘要与结果按全文缓存、`HydraReportNotes` 精确键解析缓存、大报告在主线程外预解析 |
| `column_focus_checks` | fast | 回收列显示时只把键盘交给最新建的输入框：`ChatColumnVisibility` 弱引用、不观察的键盘归属，只在 `ComposerTextView.makeNSView` 认领，显示反应只聚焦归属者 |
| `runtime_storage_checks` | slow | HangWatchdog 报告保留与诊断清理 |
| `data_safety_audit_checks` | slow | 保存规模、缺失轮次拒绝 |

slow 和 gui 检查在构建主机上跑（`docs/operations/build-host-ci.md`）。没有任何检查度量真实的 GUI 延迟、CPU 或内存。

### 仓库内的探针（DEBUG 构建，`--website-captures <新目录>`）

`--timeline-stress`、`--history-scroll`、`--history-flick`（外部 HID 驱动）、`--held-drag`，加上环境变量 `TIVANO_TIMELINE_TRACE=<path>`（时间线 JSONL trace）。启动方式见 `docs/operations/product-captures.md`。

**这些探针都要前台窗口和焦点。** 按全局规则，未获本次许可不要在 Artemis 上跑；放到 Thor 或 H8S 上跑。

### 已退役的探针

- `HeavyLoadProbe`（三会话流式回放）、`SettingsInteractionProbe`（设置页加主线程心跳）、`RenderCostProbe`、`TextParityProbe`（48 个排版用例像素比对）、`HeroSwitchProbe` 等：3.0 瘦身时移出仓库，存放在 `<artifact-root>/private-artifacts/retired-probes-20261115/`，`MANIFEST.md` 写明了来源提交 `b877e03cf`。
- `PerfSqueezeBench`（5 个场景：多流切换、滚动加载、重会话切出与释放、设置进出与切页、Hydra 10 head）加前后结果和对比脚本：`private-artifacts/retired-probes-perf-squeeze-20261116/`。
- 历史探针产物：`private-artifacts/perf-probes/`。

这些 runner 是针对当时的代码写的，需要的话从来源提交恢复后再适配，不能直接拿来跑。

### 运行时自带的仪表

- `HangWatchdog`：主队列 4 秒无响应，或主线程 CPU 持续 ≥90% 达 8 秒（活锁），触发 `sample`，报告写入 `~/Library/Logs/<库名>/hang-*.txt`。用户报卡顿时先要这份报告。
- `SwitchLatency`（全版本，含 Release）：切会话和归档时的 signpost 与阻塞探针；Dev 与 Preview 下 `<label>` 显示标题，Release 下输出 `chat-xxxxxxxx` 标识而不记录会话标题。汇总行格式为 `switch to <label>: blocked N ms, busy M ms in 1 s; column <branch> <ms> ms; target running yes|no; running chats n; stack rebuilds k(reasons, rows max R)`；列准备与后台预建记 `column <label>: cached|recycled|made in <ms> ms`、`prebuilt <label> in <ms> ms`，归档另记 `archive steps:` 各步耗时。用 `log show --last 1d --predicate 'subsystem == "dev.tivano.Tivano" && category == "switch"'` 查看。
- `DCDisplayCycleGuardedWindow` 的 `os_log` 风暴记录。
- `MemoryPressure`：系统内存压力时释放隐藏列、闲置会话和缓存。
- `HostNestingSentinel`：窗口在聊天列布局中途为 `ThreadColumns` 窗格求尺寸时（原故障点），以 fault 级记入 `host-nesting` 分类（每个布局周期一次，前 3 次带完整调用栈，每进程最多记录 40 次），用 `/usr/bin/log show --predicate 'category == "host-nesting"'` 查看。

### 测量协议要点

1. 用优化构建测量。探针只在 DEBUG 构建里，所以要加 `SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule`。`package_local.sh` 打的 Dev 包已经是 `-O`，但不含探针。用同一二进制里的开关切换新旧路径，或者用两个同参数的构建。
2. 固定窗口尺寸、显示器、主题、壁纸；关闭 App Nap（启动参数 `-NSAppSleepDisabled YES`，不写进 defaults）；测量期间不跑 `xcodebuild`。
3. A/B/A 交替，至少两轮；锁屏、被 `sample` 扰动、窗口被挪走的轮次直接剔除。
4. 核对负载一致（增量条数、文档范围、实际发生的动作）。
5. Instruments 用 SwiftUI 模板（Update Groups、Cause & Effect）加 Time Profiler；Animation Hitches 只看 `hitches-updates`。
6. 报告写清楚哪些已证实、哪些在噪声内、哪些未验证。

## 9. 案例索引

按时间排列。版本号：2026-09 为 Droppy Code 时期，2026-10-09 起为 Tivano（从 0.2.0 重新计数），2026-11-08 起有 Preview 版本线。

| 日期 | 版本 / 提交 | 区域 | 做了什么 | 结果 | 来源 |
| --- | --- | --- | --- | --- | --- |
| 09-14 ~ 09-18 | Droppy 1.1–1.6 | 时间线、Hydra、设置 | 视口内才构建、流式分块合并、首帧只画 3 块、并发 head 上限 8、进度条缓存 | 有效，奠定基础 | CHANGELOG |
| 09-25 | Droppy 1.7.0 | 时间线、存储 | 改用 eager 布局防止窗口边缘冻结；保存间隔 ≥4 秒；停用 Web 磁盘缓存 | 有效 | CHANGELOG |
| 10-07 | Droppy 1.7.1–1.7.3 | 主题、Hydra | Performance Mode；进度条改用 CA 图层；活锁检测 | 阴影部分当天回退 | CHANGELOG |
| 10-08 ~ 10-09 | `8312cb913` → `172225aeb` | 存储 | 共享库轮询，加上后一天删除 | 撤回 | git |
| 10-11 | `4d4508c89` | 时间线 | `MountedWindow` 加占位；flush 16/45/90 ms | 有效 | git |
| 10-12 | 1.1.13 | 时间线 | 去掉 1 pt 推挤，31 次推挤 → 0 | 有效 | `docs/operations/timeline-jitter.md` |
| 10-13 | `0b4a8b8e4`、`c3785c113` | 时间线 | 树折叠不加动画（空白帧 153 → 0）；隐藏列跳过修复 | 有效 | `t04-f2-tree-blank.md` |
| 10-14 | `37e6d7e3c`、`95564b207` | 流式、其他 | 结束时不再重新解析；favicon、签名校验后台化；退出最多等 30 秒 | 有效 | git |
| 10-16 | `4fc87d1ee` | 时间线 | `hasImages` 解耦 | 有效 | `continuation-session-regression.md` |
| 10-16 | — | 空转 | 怀疑 `fitTitlebar` 循环 | 未证实 | `continuation-window-trigger.md` |
| 10-17 | `6e789700d` | 流式、存储 | `bindEntry`、保存位置缓存、StreamVeil 增量、后缀追加、滚轮监视器 | 有效；TextRenderer 和纯文本改道被否 | `overnight-results.md` 等 |
| 10-18 | `de4d71f64` | 流式、设置 | 流式和淡入期间关闭 `.textSelection`；设置、侧栏、Provider 收窄失效范围 | 心跳 42–72 → 5.1 ms，CPU −55% | `overnight-2026-10-18.md` |
| 10-19 | `0c779cc56` | 空转 | 隐藏列的调整尺寸、动画、输入框刷新加门控 | 有效 | git |
| 10-21 | `64e57cbb6`、`2448c7ab4` | 运行时、服务、侧栏 | 四组静态审计修复；拆分 revision | 未单独测量 | `audit-2026-10-21-*.md` |
| 10-24 | `7e33fefdd`、`a3c9ca97a` | 切换、冷打开 | 前缀和加二分；切换前清焦点；`memmem`；静态正则；initial 24 → 12 | 卡帧 15 → 8–10，CPU −24%；三次结论撤回 | 记忆库 10-24 |
| 10-25 | `147ef23b2` | 设置 | 删除 Token 热力图 | 有效 | git |
| 10-28 | 2.2.0 / `ba439adf0` | 存储、输入框 | 保存只列一次目录；大图后台处理；缩略图失效；运行时释放 | 有效 | `audit-2026-10-28*.md` |
| 10-28 | — | 侧栏 | 搁置区 A/B | 噪声内 | `private-artifacts/perf-probes/20261028T102653-shelf-ab` |
| 10-29 | `7e0fe768c`、`d5dd527a3`、`997b2a0ac` | Hydra、存储 | 放回队列死循环；watchdog 限频；Token 用量后台写盘；head 首次保存后台化 | 修复 2.2.6 的 98% CPU | git、记忆库 |
| 11-02 | `9f0a1f7a1` | Provider | Keychain 后台读取加超时；auth status 缓存 | 有效 | git |
| 11-08 | `4d2c7b89e` | 切换、流式 | 运行中的列保留；后台 1 Hz | 有效 | git |
| 11-11 ~ 11-16 | `2ec80e9b2` → `fcd4e383e` → `90d559cd2` → `8e37d177d` | 历史加载 | 预加载 → 取消校正 → 同拍补位 → 重置累计量 | 收敛；一帧错位已消除 | git、记忆库 |
| 11-14 | `1dc65677e`（2.5.32） | 空转 | 链接段落高度缓存（#51） | 有 `sample` 依据，A/B 未复现 | 记忆库 |
| 11-14 | `067c1a15b`、`504ae4a41` | 时间线 | 向上即停止跟随；re-pin ≤1 pt | 有效 | git |
| 11-15 | `2d8228a00` | 全局 | 3.0 瘦身：退役探针、删除死代码，砍掉空转、流式、存储上的重复工作 | 死代码占比不到 2%，运行时收益更大 | git、记忆库 |
| 11-15 | `a715d85d8`、`1f7c17492`（preview.6、.11） | 切换、侧栏、内存 | 放大不触发重新布局；原生追加；分两阶段冷切换；内存压力释放；复用列 | perf-squeeze：重会话切换 p95 149 → 88 ms，设置打开 109 → 52 ms | `retired-probes-perf-squeeze-20261116` |
| 11-16 | `6c4572295` | 输入框、存储 | 首条消息先显示，保存在后 | 有效 | git |
| 11-16 | `fd81168b5` | 空转 | Weather 空闲时卸载，模糊 12 → 4 | 有效 | git |
| 11-16 | `8e4a6e86c` | 主题 | 视图身份统一；通知只发一次；列移出窗口；Dock 图标延后设置 | 502 → 123 ms | git |
| 11-16 | `dc5baf79f` | Provider | Codex 一次性调用不下载插件目录 | 34–65 MB → 0.72 MB | git |
| 11-17 | preview.26 | 空转、流式、时间线、运行时 | 后台、最小化和不可见时停动画与定时器；流式段落只追加后缀；大纲按索引查找；命令后快照用 FSEvents 屏障替代 `git add -A` | 前台 bench 交替 A/B 落在噪声内（多流 p95 +~3 ms 未定论）；收益在后台，bench 未覆盖 | `private-artifacts/perf-overnight-20261117` |
| 11-17 | preview.28 | 归档、切换、侧栏 | 归档先标记并移走行，选中邻居推迟一帧且不进 `panelSlide` 动画；本体与 helper 一次批量更新（一次 `synchronizeThreads`） | 合成 1669 线程库：按键到行开始消失前主线程占用 184–728 → 48–60 ms；邻居切换单独计 64–200 ms；`archive()` ~15 → ~12 ms | `private-artifacts/archive-latency-261117` |
| 11-17 | preview.29 | Hydra、流式、Git、侧栏、Provider | Hydra 恢复跳过已结算 lead；SSE/MCP 成块读取；`blobs` 改用 `cat-file -Z`；只改 `updatedAt` 等字段不再全量同步；CLI `--version` 与模型列表探测共享 | Hydra 扫描加载 62 → 2 份、33 → 9 ms；SSE 端到端快 3–4 倍；60k 文件仓库 93 → 21 ms；1500 会话库单次更新 p95 36 → 34 ms（剩余开销在侧栏重排） | `private-artifacts/perf-overnight-20261117/thor-r2` |
| 11-17 | preview.43 | 归档、切换、隐藏列 | 预建列在满员时先腾出最旧的已访问列（原先插到队首又从队首裁掉，刚建好就丢）；归档线程的列释放名额；预建等历史加载完再建；`chatColumnIsShown` 环境值改为每列一个 `ChatColumnVisibility` 对象，大视图 body 不再读显隐；去掉隐藏列的 `.disabled`；从未显示过的预建列在后台稳定首次布局不再标记“显示时整栈重测” | 本机隔离实例、200 会话合成库、⇧⌘⌫ 每轮 12 次交替 A/B：选中邻居后主线程阻塞 182–234 → 49 ms，之后 1 s 忙碌约 300 → 103 ms，命中预建列 2/12 → 12/12；按键到行开始消失 ~18 → ~14 ms。消融：只关环境值翻转 195 → 42 ms，`.disabled` 或 `WindowLiveResize` 单独关几乎无变化 | [archive-switch-hidden-columns.md](archive-switch-hidden-columns.md)；`private-artifacts/archive-latency-thor-1117` |
| 11-24 | 3.0.19-dev | 流式、文字显示 | `LinkTextView` frame 主权收归 SwiftUI（关 `isVerticallyResizable` / `widthTracksTextView` / `backgroundLayoutEnabled`），容器宽只在 `setContainerWidth` 一处写入；有限宽在显示栈测并在绘制/命中/真实改宽/核对前还原，无限宽走每视图 `TextHeightMeasurer`；删定时自愈改为事件驱动 `reconcileDisplay`（最多 2 次复核）加 Release `TextDisplayAudit` | `-O` 独立线束 A/B（基线 `6a696b4f5`）：拖动改宽 −0.1%，核对不一致 0/20430；流式追加 −1.0%；整栈重测 −3.5%；FoldReplyRepro 9 场景与 27 轮 0 高度注入全恢复 | [text-display-structure.md](text-display-structure.md)；`private-artifacts/blank-hunt/bench/text_display_bench.py` |
| 11-25 | `tivano/4062f22c`（基于 3.0.22-dev） | 全局：死代码、启动、流式、主线程 IO、编译 | 删 TokenLedger；启动同步活后移；流式原地追加；Pi/Omp 合并；Git/MCP/账户 IO 移出主线程；时间线、侧栏增量缓存；拆类型检查热点 | Thor `--subagent-panel-loop` A/B：大块流式 CPU −10%，其余 −2~−6%；干净编译慢约 6%（未达成）；冷启动未测 | [audit-2026-11-25-sweep.md](audit-2026-11-25-sweep.md)；`private-artifacts/perf-audit-ab-261125T132145` |
| 11-27 | `fix/blank-reply-root-v2`（基于 3.0.28-dev） | 流式、文字显示、时间线 | 三个 `NSViewRepresentable` 抽出幂等 `syncContent` 在 `makeNSView` / `sizeThatFits` / `updateNSView` 同步最新文本；`@State layoutRevision` 经 `onInvalidateLayout` 闭环失效并支持 0 宽宿主回退；`LinkTextVeil` 显隐守卫；`TextDisplayAudit` 补 `zero_height`、视口裁剪与有界延迟上报；`TimelineBlockCache.buildTail` 稳定前缀防御 | Thor `-O -wmo` A/B（对比 `3.0.28-dev` / `3.0.15`）：拖动改宽 +0.8% / −0.2%（0/20430 不一致），流式追加 +0.5% / +0.0%，整栈重测 −47.2% / −48.9%；FoldReplyRepro 9 场景常规 18/18、注入 0 高度 18/18 全恢复、关核对负对照 2/2 失败 | [text-display-structure.md](text-display-structure.md)；`private-artifacts/blank-hunt/v2-20261127-215721` |
| 11-28 | `fix/reentry-zero-v3`（基于 3.0.31-dev） | 切换、窗口、文字显示 | 针对 Thor 调用栈探针抓到的 `ThreadColumns.show -> layoutSubtreeIfNeeded` 与 `AppKitPlatformViewHost -> _setDefaultKeyViewLoop` 两条渲染期嵌套布局栈及 `0×0` 嵌套宿主/零高裁剪盲区：移除 `cover`/`show`/`recycle` 与 `resetTrafficLights` 同步 `layoutSubtreeIfNeeded()`，为 `FrameHostingView` 设 `canBecomeKeyView = false` 并让 `LinkTextView` 仅在已布局非空时参与 Tab 键视图链，补齐首帧列宽兜底，`TextDisplayAudit` 新增 `firstSizedAncestor`/`resolveAuditWidth` 与零高裁剪 `outside_host` 检出，并增加 DEBUG 同宿主重入计数 + `OSLogStore` `"reentrantly"`/`"Cycle detected"` 门禁与 `text_height_heal_checks` `(5c)/(9h)/(11)` 回归检查 | Thor 验证：`CursorRepro` 4/4 `PASS`（聚焦打字/点击切列/编程切列/拖选切列，`reentrantly=0`、`cycle=0`）；`FoldReplyRepro` 9 场景常规 18/18、真实 `.zero`（`0×0`）注入 18/18 全恢复、负对照 2/2 失败（均 `reentrant=0`）；`-O -wmo` A/B 对比 `1621faa96` / `3.0.15`：S1 `−0.0%` / `−0.4%`（0/20430 不一致），S2 `+0.3%` / `−0.3%`，S3 `−1.1%` / `−49.0%` | [text-display-structure.md](text-display-structure.md)；`private-artifacts/product-captures/v3-verify-20261128-112104` |
| 11-28（第二阶段） | `fix/prose-layout-sovereignty-v4`（基于 3.0.32-dev） | 文字显示、窗口、Hydra 时间线 | `ProseRunView` 新增 `ProseTextLayout: Layout` 接管纯 SwiftUI 行高主权（含单段与 `parts.count == 2` 多段折叠回复）并移除 `sizeThatFits` 非有限宽 `cachedHeightHint`；`SpinnerLayerView` 设 `canBecomeKeyView = false` 且异步失效尺寸；`WindowChrome.placeTrafficLights` 非动画分支移除同步 `layoutSubtreeIfNeeded()` 并加 `FoldedAnswerView` 零高守卫；`TextDisplayAudit` 新增 `firstZeroHeightAncestor` 覆盖跨层零高裁剪自愈；`FoldReplyRepro` 新增 `hydraTwoTurn` 双轮面板自动收起场景并收紧逐段像素裁剪，`text_height_heal_checks` 扩至 77 静态 + 120 运行时检查 | Thor 验证：`CursorRepro` 4/4 `PASS`（`reentrantly=0`、`cycle=0`）；`FoldReplyRepro` 全 10 场景常规 20/20、零高注入 20/20 全恢复、负对照 2/2 失败（均 `reentrant=0`）；`-O -wmo` A/B 对比 `26b77650a` / `3.0.15`：S1 `+0.6%` / `+0.4%`（0/20430 不一致），S2 `−0.2%` / `−0.3%`，S3 `+0.8%` / `−49.0%` | [text-display-structure.md](text-display-structure.md)；`private-artifacts/product-captures/v4-verify-20261128-152629` |
| 11-28（第三阶段） | `perf/regression-3035`（基于 3.0.34-dev） | 正文改宽、弹窗侧栏、输入框、时间线、Kimi/无头代理、工作树监听 | 移除 `ProseRunView` 对实时 `chatColumnInitialTimelineWidth` 的读取，补齐 `prepare` `fixAttributes` 与不可变 `renderedSource` 消除中英/Emoji 改宽双倍排版与双份 `NSTextStorage`；`AnchoredPopover` 惰性建 AppKit 对象（`host.view.fittingSize` 因 `sizingOptions = []` 退回 `300×200` 当场撤回），侧栏按需挂载 `RowActionsButton` 与根坐标几何；`FileIndex` 后台预计算裸 `@` 列表并收紧缓存接入内存压力，`mentionScan` 单遍替代逐字符重扫；新增零拷贝 `ThreadBranch.canSlice` 并隔离 `hydraWaitingTurns`/`reserveSlide` 与隐藏列刷新；`KimiWireTailer` 改 vnode 唤醒 + 空闲 1 Hz 与索引 stat 缓存，`EphemeralAgentRunner` 静态正则 + 内存压力回收 + 同步停进程，修 `WorkingTreeWatch` `realpath` 泄漏与单次超时永久降级 | Thor `-O -wmo` 3 轮交替 A/B（对比 `9e21ea244`，高度误差 `0.000 pt`，弹窗尺寸 `330×586` 一致）：中英/Emoji 320 步实时改宽 `−30.4%`（帧 p50 `33.18 → 22.25 ms`，`−32.9%`），侧栏 120 行挂载 `53.08 → 9.77 ms`（`−81.6%`），6 万文件裸 `@` ×200 `14396.84 → 0.09 ms`（`−100%`），按键词界扫描 `79.69 → 2.63 ms`（`−96.7%`），右键 `canBranch` ×500 `272.83 → 154.23 ms`（`−43.5%`），Kimi 空闲 CPU `−94.0%`/`−81.7%`、`notify` 唤醒 `72.02 → 1.33 ms`（`−98.2%`）；S1–S3 `+0.1%`/`−1.0%`/`+0.9%`（`0/20430` 不一致）；`FoldReplyRepro` `hydraTwoTurn` 零高注入 `2/2 PASS`、`CursorRepro` `4/4 PASS`（`reentrantly=0`、`cycle=0`） | [regression-audit-2026-11-28.md](regression-audit-2026-11-28.md)；`private-artifacts/product-captures/perf-3035-verify-20261128` |
| 11-28（嵌套宿主） | 3.0.36-dev | 窗口、切换、文字显示、Hydra 时间线 | 现场回溯定位到窗口根宿主布局经 `ThreadColumns` 布局特征下探、重入渲染中的聊天列；`ThreadColumns` 实现 `sizeThatFits` 切断下探，加 Release 哨兵 `HostNestingSentinel` 在原故障点（窗格求尺寸）记录完整调用栈，新增 `host_nesting_checks` 与不可见夹具 `host_nesting_harness_checks` | 现场 8 小时 74 条重入中 72 条为本路径；本地夹具对照组 8 条重入故障，修复后 0 条，框架不变，哨兵记录经 `atos` 解析到触发调用；六种触发形态均归零，显式窗口约束更新仍可进入（边界）；现场待验证（基线约每进程每天 50 条） | [text-display-structure.md](text-display-structure.md) |
| 11-28（输入法同步） | 3.0.37-dev | 文字显示、窗口、输入法 | 哨兵现场调用栈定位到 `LinkTextView.init` 的 `setEditable:` 触发输入法同步并在聊天列渲染中跑嵌套事件循环，改为延后到主队列，`host_nesting_checks` 增加延后规则 | 3.0.36 安装后重入故障 0 条但哨兵 7 次、`AttributeGraph` 环 12 条；探针确认只有关闭编辑触发同步；现场待验证 | [text-display-structure.md](text-display-structure.md) |
| 11-28（输入法同步 II） | 3.0.38-dev | 文字显示、输入框、输入法 | 3.0.37 延后关闭编辑后，`LinkTextView.render` 在仍可编辑的视图上写入首段文字并调整选区，继续触发输入法同步；`LinkTextView` 覆写 `inputContext` 恒为 `nil`（保留延后 `isEditable = false` 与 `pendingSelectable`），`ComposerNSTextView` 仅在窗口第一响应者时返回 `super.inputContext`，`host_nesting_checks` 要求所有 `NSTextView` 子类声明 `inputContext` 并校验两处实现，新增离屏运行时检查 `input_context_sync_checks` | 3.0.37 安装后哨兵 3 次（同栈：`ProseTextLayout.placeSubviews` → `LinkTextView.render` → `setSelectedRanges` → `invalidateCharacterCoordinates` → 输入法停用嵌套循环）、15 ms 内跟随 `AttributeGraph` 环（共 5 条）、`laid out reentrantly` 0 条；离屏探针确认可编辑视图写文本/改选区/关编辑各同步 1 次，覆写 `inputContext` 为 `nil` 后写文本与改选区均 0 次（关编辑仍 1 次），输入框守卫在未聚焦写文本与改选区时 0 次、聚焦后正常输入；3.0.41 现场已验证（见 11-29 行） | [text-display-structure.md](text-display-structure.md) |
| 11-29 | 3.0.41 现场验证 | 文字显示、窗口、输入法 | 在 owner 主机日常使用下验收嵌套宿主自报尺寸与输入上下文隔离修复，收拢渲染路径三条不变量与历史兜底清单 | owner 主机约 9 小时、99 次切换，哨兵、`Cycle detected`、`reentrantly` 均为 0，空白回复确认修复 | [render-path-invariants.md](render-path-invariants.md) |
| 12-05 | 工作区（基于 `ec219278b`） | 输入框、启动 | 输入框按键只序列化一次（按文本存储缓存、编辑通知同步失效），附件按属性段计数；归档库并行解码试验撤回 | 每键：10k 字 10 提及 399.5 → 159.7 µs，50k 字 1982.6 → 781.5 µs，10k 纯文本 526.1 → 26.8 µs；启动并行解码 6 轮比值均值约 1.0（见第 4 节） | [composer-and-library-startup-2026-12-05.md](composer-and-library-startup-2026-12-05.md) |
| 12-05 | 工作区（基于 `ec219278b`） | 智能体输出流 | 输出积压上限让每帧多一个计数对象和两次加锁，用 `scripts/perf/stdio_stream_bench.py` 对比改动前后吞吐 | 共 3 次：前两次负载 3–10，结果互相矛盾；安静时段 7 轮 A/B 逐轮比值中位数 1.023（小帧）/ 1.005（大帧），14 轮全部变慢，约每帧 0.2–0.3 µs，按实际输出速率远低于单核 0.1%，保留 | [output-stream-backlog-2026-12-05.md](output-stream-backlog-2026-12-05.md) |
| 12-14 | 工作区（基于 `867501ddb`） | 切换、侧栏、输入框、设置、Hydra 报告 | 现场 owner 主机：缓存列切换 78/215 次触发整段重建（阻塞中位数 192–222 ms，不重建约 90 ms），追到 `15e03374f` 漏掉隐藏列 `outlineIDs` 路径的 `hasBeenShown` 守卫并修复（仅宽度或字体变化才重建）；侧栏头像卡片改 `Equatable` 叶子、按侧栏宽度预置宽度；`hasWorkingHelpers` 只走 `childIDs(of:)`；按键预热的工作区判定 1 秒内复用；设置页语音目录进程内复用、路由表卡片级宽度；Hydra 报告/缩略图/报告笔记解析缓存，大报告主线程外预解析；`FrontMonitor` 按窗口投递；打包保留 dSYM | Thor 窗口化规模压测（12 lead × 10 head，`-O -wmo`，交替 A/B）：重建 6–7 次 → 0；流式期后台 ≥100 ms 卡顿 A 14/14/18 → D 9/8；切换归因卡顿与缓存切换中位数在噪声内（压测时间线过短，重建本就便宜）；切换期主线程约 18% 忙碌时间为同步等待输入法 XPC，诊断构建确认每次焦点转移固有一次激活（现场 cached/made 切换各 1 次，回收列 2 次）。轮后修复回收列双重聚焦：`VStack` 内时间线的 `.id` 让整项（含输入框）随线程重建，且 SwiftUI 先把新线程交给将被移除的旧输入框再移除，改为键盘只交给最新建的输入框；回收列激活 2 → 1 次（56/56），阻塞中位数 192–227 → 135–154 ms | [interaction-regression-2026-12-14.md](interaction-regression-2026-12-14.md) |
| 12-21 | `feat/tivano-code-pi`（基于 `ae5a9cb55`） | Tivano Code Pi 引擎、Hydra | Tivano Code 改用独立辅助进程后的开销对比与修复：流式增量在进程内合并 30 ms 再过管道；上下文用量每条消息只报一次；空闲与已完成的会话按 CLI 会话停止；最后一个会话关闭后主动归还内存；脚本并发上限 2 → 32。压测新增辅助进程物理内存采样（`ps` RSS 会把已释放页算进去）与 `--tivano-code-scripts` | Thor 窗口化 12 lead × 10 head：App 峰值 341.5 → 294.9 MiB，辅助进程峰值 / 结束后 137.2 / 46.5 MiB（全部走脚本时 421.9 / 90.6 MiB），主线程 p99 18.62 → 18.72 ms；≥100 ms 卡顿旧引擎 1 次、新引擎 2 次，门槛两边都未过 | [tivano-code-pi-engine-2026-12-21.md](tivano-code-pi-engine-2026-12-21.md) |
| 12-21（侧栏与切换） | 工作区（基于 `9fee1e9e8`） | 侧栏、切换、隐藏列 | 侧栏移除自动出现的 `HelperStubRow` 指示行并解绑 `parentsWithRunningHeads`（仅父行悬停三角手动展开/收回头像条），去掉 `model.threadCount` 列表动画，`PlacementCache` 折叠父行合并子代理占位、`placementChanged` 豁免子代理 `isInPanel`；切换路径补齐 `WindowLiveResize` 按列代理消除新旧列环境翻转与 `paneSize`/`initialFrame` 无条件写，隔离 `RootSelectionReaction` 与 `AppCommands.existingRuntime`，防未访问重列反复预建，延后显示焦点一拍并收窄隐藏列流式刷新（1 s → 5 s）与回合结束/面板动画 | 本机窗口化 8 lead × 5 head（1.5 s 轮切，`-O -wmo`，A1→B1→A2→B2）：主线程 p99 50.51/50.75 → 44.11/48.48 ms，≥50 ms 卡顿 127/123 → 100/112，≥100 ms 卡顿 36/46 → 29/39（切换归因 ≥100 ms 26/38 → 23/25，−11.5%/−34.2%），缓存切换 1 s 忙碌中位数 293/289 → 271.5/273 ms，活跃阶段总时长 −8.8%；`sample` 确认侧栏 0.6%、`ChatView.body` 0.14%、`HydraPanel.body` 0.2% | [sidebar-subagents-and-switch-churn-2026-12-21.md](sidebar-subagents-and-switch-churn-2026-12-21.md) |
| 12-22 | 工作区（基于 `9fee1e9e8`） | 侧栏、归档、切换、主题、内存 | 侧栏滑动时对话列只排一次最终宽度再平移（`ChatColumnGlide`）；预建补上归档后会打开的对话和未读对话，当前对话输出时改为等待；连续快速切换停手后再建列；主题切换先移出隐藏列；修复已关闭对话被闭包留住的泄漏 | 本机隔离实例 A B B A：侧栏收起/展开最长占用 237/261 → 54/53 ms，归档当前对话 137 → 73 ms，快速切换阻塞 704 → 215 ms，主题切换 262 → 101 ms；打开 24 个对话后存活运行对象 28 → 12；短时内存峰值持平，首次打开对话仍 210–260 ms | [interaction-stalls-and-leak-2026-12-22.md](interaction-stalls-and-leak-2026-12-22.md) |

## 10. 维护

- 每轮性能工作结束：在 §9 加一行；有新的撤回或 no-go 就写进 §4；欠账做掉就从 §7 移走；某个区域状态变了就更新 §2。详细过程照旧另写一个文件放在本目录，本文只做索引和归纳。
- 新增的教训写成“在什么条件下观察到什么”，不要写成“永远这样做”。
- 修过的 bug 如果能离线检查，按 `AGENTS.md` 的约定补检查，并在 §8 登记。
