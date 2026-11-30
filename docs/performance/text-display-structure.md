# 文字显示结构改造：LinkTextView 布局主权与测量解耦（11-24，3.0.19-dev）

## 症状

回复段落“文字完整但显示为等高空白”反复出现。此前五次修复不断叠加定时自愈（`height heal` 0.25 / 1 / 3 秒、`paint heal`），治标不治本，既引入多余重排，也没有消除空白的根因。

## 根因

代码与独立复现审计定位到两处结构性冲突：

1. **测量污染显示容器。** `height(forWidth:)` 在任意探测宽度上直接改写显示用 `textContainer.containerSize`，且缓存命中路径不会将其还原，导致显示排版停留在错误宽度。
2. **帧尺寸主权冲突。** `isVerticallyResizable = true` 允许 `NSTextView` 在排版过程中自行改写 `frame`，与 SwiftUI 的布局主权打架。实测宽度探测后 `frame` 从 `600×51` 自行变为 `(0, -136, 600, 187)`；微基准中外框高度从 `500` 被撑到 `6400`。

## 方案

涉及文件：`Tivano/UI/Markdown/LinkParagraphView.swift`、`Tivano/UI/Markdown/TextDisplayAudit.swift`。

1. **Frame 主权收归 SwiftUI。** `LinkTextView.init()` 设置 `isVerticallyResizable = false`、`isHorizontallyResizable = false`，不设 `autoresizingMask`；显示用 `NSTextContainer` 关闭 `widthTracksTextView` 与 `heightTracksTextView`（均设 `false`），`lineFragmentPadding = 0`。显示容器宽度只在 `setContainerWidth(_:)` 一处写入，惰性失效而不触发同步整段重排。
2. **有限宽在显示栈测量、无限宽走每视图测量器。** `height(forWidth:)` 保留 4 槽 FIFO 宽度缓存（命中直接返回，不触碰容器）。有限宽度仍在显示栈上测量——SwiftUI 几乎总是紧接着把 `frame` 设为刚询问的宽度，换宽只需排一次版；若探测宽度与当前 `bounds.width` 不同，则在 `viewWillDraw()`、`hitTest(_:)`、`setFrameSize(_:)`（仅真实宽度变化时）或下一拍 `reconcileDisplay` 前经 `matchContainerToBounds()` 还原为 `bounds.width`。仅无限宽（`!width.isFinite`，如内容贴合气泡的自然宽度探测）走每视图惰性创建的 `TextHeightMeasurer`，在同一 `NSTextStorage` 上挂独立 `NSLayoutManager`（不复制文本，随流式追加同步更新，内存压力时经 `TextHeightMeasurer.clear()` 释放）。显示与测量两套 `NSLayoutManager` 均关闭 `backgroundLayoutEnabled`。
3. **事件驱动核对替代定时自愈。** 删除原 `height heal`（0.25 / 1 / 3 秒）与 `paint heal` 定时自愈，改为由文本更新（`invalidateMeasuredText`）、异宽探测（`height(forWidth:)`）、尺寸变化（`setFrameSize`）、窗口挂载（`viewDidMoveToWindow`）、遮挡恢复（`windowDidChangeOcclusionState`）及取消隐藏（`viewDidUnhide`）触发、合并到下一拍主队列执行的 `reconcileDisplay`。高度偏差超过 `0.5 pt` 时请求 `invalidateIntrinsicContentSize()` 与 `superview?.needsLayout = true`，最多安排两次复核（延迟 `0.5 s`，若仍不一致再隔 `2.0 s` 复核一次），超时记录错误日志后停止。
4. **Release 内置轻量审计。** 新增 `TextDisplayAudit`，在 `reconcileDisplay` 末尾运行（流式期间 `streamVeil.isDissolving` 为真时跳过）。只检查可见、非隐藏、非空视图，仅对 `visibleRect` 局部排版，核查 `container_width`、`height_mismatch`、`no_glyphs_in_view`、`outside_host`、`ancestor_hidden`、`transparent_text` 六类异常。无定时器、不持有视图、不记录文本内容，仅检测到异常时写 `.fault` 日志（单进程限流 40 条，按视图与问题组合去重，上限 256 键）。

## 测量方法

- **线束与构建**：独立 `-O` 编译的 A/B 线束（仓库外 `private-artifacts/blank-hunt/bench/text_display_bench.py`），直接从真实源码提取被测实现——基线为 3.0.15 提交 `6a696b4f5`，候选为本分支最终提交（round 10）。
- **负载场景**（每场景 1 轮热身 + 5 轮取中位数）：
  - **S1（拖动改宽）**：30 个混合长度视图，宽度 `760 → 420 → 760` 逐 `1 pt` 步进，并逐次核对容器与高度一致性（共 20,430 次核对）。
  - **S2（流式追加）**：单视图 300 块流式追加至约 12,000 字符。
  - **S3（整栈重测）**：整栈多宽度重测。
- **定位方法**：先将单步拆为 `height / frame / layout / display / pump` 分段计时，配合 `sample` 确认热点后再做单点消融，避免凭猜测修改。

## 结果

最终版本（round 10）与 3.0.15 基线（`6a696b4f5`）对比，S2 含每次追加后的核对与审计：

| 场景 / 指标 | 基线（`6a696b4f5`） | 新结构 | 变化 |
| --- | --- | --- | --- |
| S1 拖动宽度（p50） | 41.72 ms/步 | 41.86 ms/步 | −0.1%（总时长） |
| S1 核对不一致次数 | 0 / 20,430 | 0 / 20,430 | 无 |
| S2 流式追加（p50） | 5.36 ms/块 | 5.37 ms/块 | −1.0%（总时长） |
| S3 整栈多宽度重测 | 173.6 ms | 167.4 ms | −3.5% |

中间版本曾有 S2 +10% → +6.5% → +5%：关审计对照（+5.2%）与关核对对照都排除了核对和审计本身，最后定位到“外框变化后整段重绘”（见教训 4）。

### 正确性与回归验证

- `scripts/text_height_heal_checks.py`：静态源码不变量检查（确认 `containerSize` 仅在 `setContainerWidth` 写入、禁用 `widthTracksTextView` / `isVerticallyResizable` / `autoresizingMask`、定时自愈已删、`TextDisplayAudit` 无定时器且不读 `.string` 等）+ 独立 AppKit 运行时线束（含可见窗口下的 `TextDisplayAudit` 测试），全部通过。
- `FoldReplyRepro`：9 个场景各 3 轮全通过；注入 0 高度 27 轮全部恢复；注入 0 高度并关闭核对（`debugHeightHealDisabled`）的负对照中，`front` 场景 3/3 失败（停留在 0 高度），确认恢复依赖本核对机制。

## 失败尝试与教训

1. **共享离屏测量器与每视图独立测量排版器（用于有限宽）。** 把所有宽度测量移到共享离屏测量器后，S1 拖动宽度耗时 +214%（41 → 131 ms/步）；换成共享同一 `NSTextStorage` 的每视图测量排版器后仍 +204%。原因不在复制文本，而是 SwiftUI 紧接着就会把 `frame` 设为刚测过的宽度，离屏测量后显示栈仍要再排一次版，等价于每个宽度排两遍。最终只把不会用于绘制的无限宽探测留给 `TextHeightMeasurer`。
2. **`widthTracksTextView = true`。** 开启后 AppKit 在每次宽度变化时都会同步排完整段文字，屏外视图也不例外。微基准 340 次改宽耗时 2,634 ms；改为 `widthTracksTextView = false` 并在 `setFrameSize` 里手动更新容器宽度（惰性失效，延迟到绘制或测量时排版）后降为 0.8 ms。
3. **`setFrameSize` 无条件还原容器宽度。** 在显示栈上测量时，修改容器宽度会让 `NSTextView` 以**相同尺寸**回调 `setFrameSize`。若在 `setFrameSize` 里无条件把容器拉回 `bounds.width`，会把正在进行的测量中途撤销：高度大面积出错（20,430 次核对中 1,021 次不一致），且排队任务里的重排暴涨（累计 343 s）。修正为仅在 `newSize.width != oldSize.width`（真实宽度变化）时对齐。
4. **整段重绘。** 核对里对文字变化、测量和外框变化都做了 `needsDisplay = true`，流式回复每追加一块高度就变一次，于是每块整段重画（S2 多出约 0.34 ms/块，全在 Core Animation 提交的绘制里）。布局管理器与 AppKit 本来只重画改动或新露出的区域；整段重绘只保留给进窗口、取消隐藏、窗口重新可见与复核。
5. **分段计时与 `sample` 定位法。** 先拆出 `height / frame / layout / display / pump` 各段耗时再配合 `sample` 消融，才排除了“复制文本导致变慢”等错误直觉，直接定位到双倍排版与 `setFrameSize` 重入。

## 遗留与监测

- **真机验证**：构建机上 FoldReplyRepro 每轮全场景通过、0 高度注入全部恢复、关核对负对照稳定失败；BlankWatch 真实 Antigravity 派子代理 11 个有效场景（切走、隐藏、遮挡、最小化、切换对话，1000/1600 宽）1000 次扫描零空白。真实故障从未在构建机上复现，最终确认依赖线上审计。
- **线上监测**：`TextDisplayAudit` 已随 Release 构建生效，正常无日志输出，仅在可见段落出现异常时写入持久化 `.fault` 日志。收集现场异常记录使用：

```bash
log show --predicate 'category == "TextDisplayAudit"' --last 1d
```

---

## 补充改造：Representable 同步测量与 SwiftUI 布局失效闭环（11-27，基于 3.0.28-dev）

### 线上复发与现场证据

3.0.19 上线后，Release 3.0.26（线程 `BB7370A6`）再次出现首轮折叠回复空白：存储中回复正文完整（134 UTF-16 字符），截图像素测量显示 `已工作 1分钟49秒 >` 与 `Divider()` 正常绘制（证明 `derived.hasResponse == true`），但 `FoldedAnswerView` 占高 `0.0 pt`（分割线与下一轮胶囊间距恰好等于时间线 `rowSpacing` `24 pt`）。

同时收集最近两天的 `TextDisplayAudit` 持久化日志（共 125 条 `.fault`）暴露了另外三处盲区与真实故障：

- **16 条 `height_mismatch`**：例如 `actual=18.0 expected=119.0..176.0`，多行回复停在上一轮单行高度 `18 pt` 未撑开。
- **109 条过渡态与滚出视口误报**：`ancestor_hidden(alpha=0.00/0.87)` 在 `.softAppear` 淡入尚未完成或视图已滚出 `NSScrollView` 视口（`visY = -1243`）时即触发，迅速耗尽单进程 40 条日志配额。
- **`0 pt` 高度完全漏报**：原审计开头 `guard bounds.width > 0, bounds.height > 0` 直接跳过了高为 `0` 的空白段落。

### 残余根因

1. **首次挂载与更新时 `sizeThatFits` 先于 `updateNSView` 读取旧文本。** `LinkParagraphView`、`ProseRunRepresentable`、`StreamingProseRunRepresentable` 的 `makeNSView` 创建空 `LinkTextView`（`textStorage.length == 0`），而 SwiftUI 先调 `sizeThatFits` 再调 `updateNSView`。首次挂载测得 `0 pt`（尤其在折叠切换或隐藏列宿主 `sizingOptions = []` 下不再重问）；文本增长时测得旧单行高度 `18 pt`。
2. **AppKit `invalidateIntrinsicContentSize()` 打不穿自定义 `sizeThatFits` 与 `.equatable()` 缓存，且 `reconcileDisplay` 跳过 0 宽视图。** `bounds` 为 `0×0` 时 `reconcileDisplay` 因 `bounds.width <= 0` 直接退出；即便进入核对，仅调用 AppKit 侧失效在 `ProseRunView.equatable()` 与隐藏列 `FrameHostingView` 下不会促使 SwiftUI 重新调用 `sizeThatFits`。
3. **隐藏或离屏期间的 `LinkTextVeil` 透明残留与时间线尾部前缀防御缺口。** `LinkTextVeil` 在 `window == nil` 或隐藏祖先下仍可能写入 `alpha = 0` 临时属性并保持 `CADisplayLink`；`TimelineBlockCache.buildTail` 未校验稳定前缀是否混入 `.headsWorking` 或未完成 `.turn`。

### 结构修复

涉及文件：`Tivano/UI/Markdown/LinkParagraphView.swift`、`Tivano/UI/Markdown/ProseRunView.swift`、`Tivano/UI/Markdown/MarkdownView.swift`、`Tivano/UI/Markdown/StreamVeil.swift`、`Tivano/UI/Markdown/TextDisplayAudit.swift`、`Tivano/App/Views/Chat/ThreadTimeline.swift`。

1. **三处 Representable 抽出幂等 `syncContent`，保证 `sizeThatFits` 永远测最新文本。** 在 `makeNSView`、`sizeThatFits`、`updateNSView` 三处统一先执行基于协调器键去重的 `syncContent` 再测量高度，消除空视图 `0 pt` 与跨轮旧高度 `18 pt`；同一次提交中 `updateNSView` 命中去重零重复渲染。无建议宽度时回退 `bounds.width` 或宿主 `superview.bounds.width`。
2. **`@State layoutRevision` 闭环失效与 0 宽宿主回退。** 三个外层包装视图持有 `@State private var layoutRevision = 0`，在 `sizeThatFits` / `updateNSView` 中显式读取，并通过 `LinkTextView.onInvalidateLayout` 在 `reconcileDisplay` 检测到高度偏差时递增，强制 SwiftUI 重新执行 `sizeThatFits`。`reconcileDisplay` 与 `intrinsicContentSize` 在 `bounds.width <= 0` 时回退宿主宽度，解救 `0×0` 视图。
3. **`LinkTextVeil` 显隐守卫。** `window == nil || isHiddenOrHasHiddenAncestor` 时不挂 `alpha = 0` 临时属性、立即停掉 `CADisplayLink` 并清理残留透明属性；`viewDidMoveToWindow` 与 `viewDidUnhide` 同步回收残留淡入态。
4. **`TextDisplayAudit` 补齐 `zero_height`、视口裁剪与瞬态延迟上报。** 用 `visibleRect.intersection(bounds)` 排除滚出视口的视图；非空文本在有效宽度下 `bounds.height <= 0.5` 记为 `zero_height`；将 `zero_height`、`height_mismatch`、`ancestor_hidden` 推迟到 `reconcileDisplay` 的 `[0.5 s, 2.0 s]` 两次有界复核仍未恢复后再写 `.fault`，避免过渡动画烧穿日志配额。
5. **`TimelineBlockCache.buildTail` 防御校验。** 若稳定前缀 `blocks[..<stableCount]` 出现 `.headsWorking` 或 `isFinished == false` 的 `.turn`，直接回退全量重建。

### A/B 性能与回归验证（Thor `-O -wmo`）

使用 `text_display_bench_v2.py`（1 轮热身 + 5 轮取中位数，含真实的 Representable `syncContent` 协调器路径、核对与审计）分别对比当前基线 `3.0.28-dev`（`92c354d20`）与 `3.0.15`（`6a696b4f5`）：

| 场景 / 指标 | `3.0.15`（`6a696b4f5`） | `3.0.28-dev`（`92c354d20`） | 本次修复 | 相对 `3.0.28-dev` | 相对 `3.0.15` |
| --- | --- | --- | --- | --- | --- |
| S1 拖动改宽总中位数 | 28,793.17 ms（p50 41.91 ms） | 28,498.88 ms（p50 41.37 ms） | 28,731.42 / 28,745.80 ms | +0.8%（噪声内） | −0.2%（噪声内） |
| S1 核对不一致次数 | 0 / 20,430 | 0 / 20,430 | 0 / 20,430 | 无 | 无 |
| S2 流式追加总中位数 | 1,657.67 ms（p50 5.41 ms） | 1,643.23 ms（p50 5.34 ms） | 1,651.27 / 1,657.77 ms（p50 5.38 / 5.39 ms） | +0.5%（噪声内） | +0.0%（噪声内） |
| S3 整栈重测总中位数 | 172.75 ms | 165.98 ms | 87.56 / 88.33 ms | **−47.2%** | **−48.9%** |

- `scripts/text_height_heal_checks.py`：扩展至 53 项静态源码不变量 + 86 项 AppKit / `NSHostingView` 运行时检查（含 `300×0` 宿主内 `0×0` 恢复、瞬态与持久 `alpha = 0` 祖先区分、`zero_height` 检出、滚出视口不误报、`NSHostingView` 首帧挂载 / 流式长高 / 隐藏列折叠恢复），全部通过。
- `scripts/timeline_performance_checks.py`、`scripts/selection_redraw_checks.py`、`scripts/ui_audit_checks.py`：全部通过。
- `FoldReplyRepro`（Thor 真屏 ScreenCaptureKit 像素采集）：全 9 个场景（含 `hydraLead` 与 `hydraLeadReal`）常规 18/18 全部通过（0 空白采样）；全 9 场景注入 0 高度（`--fold-repro-inject-zero`）18/18 全部自动恢复通过；注入 0 高度并关闭核对（`--fold-repro-no-heal`）负对照 2/2 稳定停在 `bounds=0.0, measured=530.0` 失败，证明 `onInvalidateLayout` 闭环恢复对 0 高度卡死确实承重。

---

## 补充改造：消除渲染期嵌套宿主布局、穿透 0×0 嵌套宿主盲区与零重入门禁（11-28）

### 现场调查与 Thor 调用栈探针证据

在 11-27 改造合入后的进一步现场排查中，Thor 调用栈探针在渲染期间抓到两条真实的嵌套/重入宿主布局栈，同时定位到两处宿主几何盲区：

1. **渲染期嵌套布局栈 1：`ThreadColumns.show -> layoutSubtreeIfNeeded`。** 外层根 `FrameHostingView.layout()` 执行 SwiftUI `updateNSView` 时，`ThreadColumns.Coordinator` 在 `show`（及同源路径 `cover`、`recycle`、`prebuild`）内同步调用内层列 `FrameHostingView.layoutSubtreeIfNeeded()`，造成外层 `NSHostingView.layout()` 尚未退出便重入内层 `NSHostingView.layout()`；同类同步 `layoutSubtreeIfNeeded()` 亦出现在 `WindowChrome.resetTrafficLights`。
2. **渲染期嵌套布局栈 2：`AppKitPlatformViewHost -> _setDefaultKeyViewLoop`。** 渲染期 `FrameHostingView` 与 `LinkTextView` 参与键视图链重算，经 `AppKitPlatformViewHost` 触发 `_setDefaultKeyViewLoop` 进而引发嵌套布局。
3. **`0×0` `AppKitPlatformViewHost` 一级 `superview` 盲区与显示容器宽度污染。** 原先 `reconcileDisplay`、`intrinsicContentSize` 与 `TextDisplayAudit` 回退宽度仅向上看一级 `superview?.bounds.width`。当 `0×0` 的 `LinkTextView` 被包裹在同样为 `0×0` 的 `AppKitPlatformViewHost` 内（再外层才是 `860×1000` 的 `documentView` / `860×600` 的 `NSScrollView`）时，一级回退仍得到 `0`，导致核对与审计双双提前退出、视图卡死在 `0×0`；同时若在 `bounds.width == 0` 期间直接走显示栈测量，会把显示用 `textContainer.containerSize.width` 污染为探测宽（如 `820`）。
4. **宿主 `0` 高裁剪盲区。** 当 `820×0` 的宿主视图裁剪内部 `820×60` 的 `LinkTextView` 时，`view.visibleRect` 为空，原 `TextDisplayAudit` 在 `guard !clippedVisibleRect.isEmpty` 处提前返回 `false`，漏报 `outside_host`。

### 修复结构

涉及文件：`Tivano/App/Views/RootView.swift`、`Tivano/UI/Chrome/WindowChrome.swift`、`Tivano/App/Views/Chat/ChatView.swift`、`Tivano/App/Views/Chat/ThreadTimeline.swift`、`Tivano/UI/Markdown/TextDisplayAudit.swift`、`Tivano/UI/Markdown/LinkParagraphView.swift`、`Tivano/UI/Markdown/ProseRunView.swift`、`Tivano/App/Window/WindowManager.swift`、`Tivano/App/Captures/FoldReplyRepro.swift`、`Tivano/App/Captures/CursorRepro.swift`、`scripts/text_height_heal_checks.py`、`scripts/verify.py`。

1. **移除切列同步强制布局并隔离未布局宿主键视图链重算。** 移除 `ThreadColumns.Coordinator` 中 `cover` / `show` / `recycle` 以及 `WindowChrome.resetTrafficLights` 的同步 `layoutSubtreeIfNeeded()`（`RootView.swift` 全文件仅 `prebuild` 的 `DispatchQueue.main.async` 闭包内允许保留最多 1 处）；保持 `window.autorecalculatesKeyViewLoop = true`；在 `FrameHostingView` 中设 `override var canBecomeKeyView: Bool { false }`，并在 `LinkTextView` 中仅对已布局非空段落（`bounds.width > 0 && bounds.height > 0 && textStorage.length > 0`）继承 `super.canBecomeKeyView`，既避免挂载期 `0×0` 视图介入键视图链重算，又完整保留键盘 `Tab` 聚焦段落选择与复制路径。
2. **首帧列宽兜底。** 在 `ChatView` 与 `ThreadTimeline` 补齐首帧列宽兜底，避免切列首帧在几何尚未稳定前按 `0` 宽排版。
3. **穿透 `0×0` 嵌套宿主查宽与零高裁剪审计。** `TextDisplayAudit` 新增 `firstSizedAncestor(of:)` 与 `resolveAuditWidth(for:)` 穿透 `0×0` `AppKitPlatformViewHost` 找到有效尺寸祖先；`reconcileDisplay` 通过 `resolveAuditWidth` 触发 `onInvalidateLayout` 恢复，并在 `bounds.width == 0` 期间不污染显示 `textContainer.containerSize.width`；`TextDisplayAudit` 对视口内（`y=40`）的 `0×0` in `0×0` 检出 `zero_height`、对视口外（`y=2400`）返回 `false` 不误报，并对 `820×0` 宿主裁剪 `820×60` `LinkTextView` 检出 `outside_host`。
4. **宿主零重入计数器与自动化回归门禁。**
   - `FrameHostingView` 在 `#if DEBUG` 下新增轻量级同宿主重入布局计数器 `debugNestedOrReentrantLayoutCount`（Release 零开销），监控同一 `FrameHostingView` 实例的 `selfLayoutDepth > 0` 重入，前 5 次通过 `os.Logger(category: "layout-reentry")` 记录深度。
   - `FoldReplyRepro` 在每次 `runRepetition` 窗口就绪后、开始 `rehearseTurn` 前重置计数器并快照当前进程 `OSLogStore(scope: .currentProcessIdentifier)` 起点，结算时合并同宿主重入计数与系统 `NSHostingView` `"reentrantly"` 跳过布局日志（同时检查 `AttributeGraph` `"Cycle detected"`），任一大于 0 即直接判失败。
   - `scripts/text_height_heal_checks.py` 新增静态门禁（校验 `cover`/`show`/`recycle` 与 `resetTrafficLights` 无同步 `layoutSubtreeIfNeeded()`、`autorecalculatesKeyViewLoop = true` 及 `canBecomeKeyView`）与运行时用例 `(5c)`（`0×0` 嵌套宿主恢复且不污染显示容器宽）、`(9h)`（视口内外 `0×0` 审计与 `820×0` 裁剪 `820×60` 检出 `outside_host`）、`(11)`（嵌套 `NSHostingView` 列切换高度精确恢复且零重入）；`scripts/verify.py` 为 `text_height_heal_checks` 补入 `RootView.swift`、`WindowManager.swift`、`WindowChrome.swift`、`MarkdownView.swift` 触发路径。

### 验证与性能基准（Thor `v3-verify-20261128-112104`）

- **零重入、焦点、拖选与切列验证（`CursorRepro` + `cursor_driver`）**：`composer-type`（输入框聚焦打字与清理）、`click-switch`（真实鼠标点侧栏切列）、`programmatic-switch`（编程切回流式缓存列）、`select-switch`（鼠标拖选回复文字后切列）4/4 场景 `verdict PASS`；Unified Log 全程 `reentrantly = 0`、`AttributeGraph: Cycle detected = 0`、`Reentrant FrameHostingView.layout() = 0`（修复前单轮触发 5 次嵌套布局并伴随 `reentrantly` 与 `Cycle detected`）。
- **`FoldReplyRepro` 真屏像素矩阵**：
  - 常规全 9 场景（`front`、`covered`、`miniaturized`、`inactive`、`otherThread`、`scrolledUp`、`settings`、`hydraLead`、`hydraLeadReal`）`18/18` 通过，`blankSamples = 0`，`maxReentrant = 0`。
  - 真实 `.zero`（`0×0` `AppKitPlatformViewHost` 死锁）注入全 9 场景 `18/18` 首拍自愈通过，`unrecovered = 0`，`maxReentrant = 0`。
  - 关闭核对负对照（`--fold-repro-inject-zero --fold-repro-no-heal`）`2/2` 预期失败（停在 `bounds = 0.0`），`reentrant = 0`。
- **独立 GUI 检查**：`text_height_heal_checks.py`（65 项静态 + 103 项运行时）、`selection_redraw_checks.py`（17 项）、`ui_audit_checks.py`（44 项）全部通过。
- **`-O -wmo` A/B 性能基准（对比 `3.0.31-dev` `1621faa96` / `3.0.15` `6a696b4f5`）**：
  - S1 拖动改宽：`28,722.57 ms` vs `28,731.72 ms`（`−0.0%`）/ `28,763.62 ms` vs `28,867.42 ms`（`−0.4%`），核对不一致均为 `0 / 20,430`。
  - S2 流式追加：`1,653.07 ms` vs `1,648.07 ms`（`+0.3%`）/ `1,652.69 ms` vs `1,657.69 ms`（`−0.3%`）。
  - S3 整栈重测：`87.74 ms` vs `88.68 ms`（`−1.1%`）/ `88.02 ms` vs `172.46 ms`（`−49.0%`）。

---

## 补充改造（第二阶段）：ProseTextLayout 纯 SwiftUI 行高主权、异步尺寸失效与跨层零高裁剪审计（11-28）

### 线上复发与残余根因（D9497334 双轮子代理路径）

第一阶段合入后，在新会话（`D9497334`）首轮派发 2 位子代理、委派块淡出移除、子代理回报触发 2.2 s 延后自动关面板（二次 `ReserveSlide` + `bumpStackGeneration()`）并与第 2 轮折叠交错的复合路径中，仍出现首轮折叠回复空白。进一步排查定位到四处残余根因：

1. **非有限宽探测返回非有限尺寸，行高主权仍受制于 `NSViewRepresentable`。** `ProseRunRepresentable`、`StreamingProseRunRepresentable` 与 `LinkParagraphView` 的 `sizeThatFits` 在 `proposal.width` 为 `.infinity` 时直接返回非有限宽的 `CGSize(width: width, height: nsView.cachedHeightHint)`；在面板展开/收起引发的二次 `ReserveSlide` 与 `stackGeneration` 重建窗口内，`NSViewRepresentable` 外层的 SwiftUI 布局仍可能把整段高度塌陷为 `0`。
2. **残余宿主布局重入源与几何抖动。** `WorkingIndicators.swift` 中的 `SpinnerLayerView` 在 `configure` 内同步调用 `invalidateIntrinsicContentSize()` 且未覆写 `canBecomeKeyView` 返回 `false`；`WindowChrome.placeTrafficLights` 的非动画分支仍残留同步 `layoutSubtreeIfNeeded()`；折叠回复与附属弹窗/进度条路径也缺少零高守卫。
3. **跨层零高裁剪盲区。** 当 `820×0` 的裁剪祖父视图（`clipsToBounds = true`）包裹 `820×60` 直接父视图再包裹 `820×60` `LinkTextView` 时，仅检查直接 `superview.bounds.height` 无法识别跨层零高裁剪，`TextDisplayAudit` 与 `reconcileDisplay` 双双漏检。
4. **回归矩阵缺少双轮子代理自动收起场景。** 原 `FoldReplyRepro` 的 `hydraLead` / `hydraLeadReal` 只覆盖单轮展开面板与委派块移除，尚未覆盖“子代理完成 → 2.2 s 延后 `isInPanel = false` 自动关面板 → 二次 `ReserveSlide` + `bumpStackGeneration()` 与第 2 轮折叠交错”的真实双轮时序。

### 修复结构

涉及文件：`Tivano/UI/Markdown/ProseRunView.swift`、`Tivano/UI/Markdown/LinkParagraphView.swift`、`Tivano/UI/Markdown/TextDisplayAudit.swift`、`Tivano/UI/Common/WorkingIndicators.swift`、`Tivano/UI/Chrome/WindowChrome.swift`、`Tivano/App/Views/Chat/TimelineRows.swift`、`Tivano/App/Views/Chat/MessagePopoverMenu.swift`、`Tivano/UI/Common/AttachmentPreviewPanel.swift`、`Tivano/App/Views/Chat/HydraProgressBar.swift`、`Tivano/App/Views/Chat/ActivityTree.swift`、`Tivano/App/Captures/FoldReplyRepro.swift`、`scripts/text_height_heal_checks.py`、`scripts/verify.py`。

1. **`ProseTextLayout` 纯 SwiftUI 行高主权与有限宽约束。** 在 `ProseRunView.swift` 新增 `struct ProseTextLayout: Layout` 并由 `ProseRunView.body` 直接包裹使用，将静态段落行高主权收归纯 SwiftUI `Layout` 层，确保对非空富文本在 `.zero`、`.unspecified`、`(width: .infinity, height: nil)` 与有限宽度（如 `300 pt`）提案下均返回有限非负宽度与真实行高（与显示测量误差 `<= 0.5 pt`）；同时从 `ProseRunView.swift` 与 `LinkParagraphView.swift` 的 `sizeThatFits` 中彻底移除返回非有限宽的 `CGSize(width: width, height: nsView.cachedHeightHint)`。
2. **消除残余宿主布局重入源与增加折叠回复零高守卫。** `WorkingIndicators.swift` 的 `SpinnerLayerView` 覆写 `canBecomeKeyView` 返回 `false` 并仅在 `DispatchQueue.main.async` 闭包内调用 `invalidateIntrinsicContentSize()`；`WindowChrome.swift` 的 `placeTrafficLights` 非动画分支移除同步 `layoutSubtreeIfNeeded()`；在 `TimelineRows.swift`、弹窗/附件面板及子代理进度条与活动树处收敛残余几何抖动并补齐折叠回复零高守卫。
3. **跨层零高裁剪审计与自愈。** `TextDisplayAudit.swift` 新增 `firstZeroHeightAncestor`，向上穿透直接父视图定位裁剪零高祖先（如 `820×0` 裁剪祖父包裹 `820×60` 直接父视图与 `820×60` `LinkTextView`），使 `TextDisplayAudit.audit` 稳定检出 `outside_host` 且 `reconcileDisplay` 触发 `onInvalidateLayout` 驱动 SwiftUI 侧重新协商高度。
4. **双轮面板收起回归场景与离线/GUI 门禁。**
   - `FoldReplyRepro.swift` 新增 `hydraTwoTurn` 场景（归属 `isHydraLead`，支持 `--fold-repro-scenario all|hydraTwoTurn`，并动态扩充 `estimatedSecondsPerRepetition` 预算）：在 `freshThread` + `.acp` 路径下第 1 轮输出含列表与 `FOLDMARK` 的正文及 2 子代理委派块并打开面板，等待 3.8 s 完整走完 `holdSentDelegationBlock`（3.2 s `hydra-leaving` 与 3.65 s 移除），随后让 2 位子代理写入简短模拟回报并触发完成态与 2.2 s 延后关面板（`isInPanel` 归 `false`、`reserve.trailing` 归零触发二次 `ReserveSlide` + `bumpStackGeneration()`），同时在主 `runtime` 以 `rehearseTurn` + `rehearse` 跨收起窗口完成含 `TURN2MARK` 的简短第 2 轮折叠（全程绝不拉起外部 CLI 进程）；结算时对第 1 轮 `FOLDMARK` 做像素与高度核查（支持 `--fold-repro-inject-zero`），并额外核查第 2 轮 `TURN2MARK` 存在且 `bounds.height > 20`、面板终态已收起（`hydraPanelOpen == false`）、`reentrantHostLayouts == 0` 与 `attribute_graph_cycle == 0`。
   - `scripts/text_height_heal_checks.py` 新增 5 组静态不变量（`ProseTextLayout` 定义与 `ProseRunView.body` 使用、移除非有限宽 `cachedHeightHint`、`firstZeroHeightAncestor`、`placeTrafficLights` 非动画分支无 `layoutSubtreeIfNeeded(`、`SpinnerLayerView` 的 `canBecomeKeyView == false` 与异步 `invalidateIntrinsicContentSize(`）以及运行时用例 `(9i)`（`820×0` 裁剪祖父包裹 `820×60` 父视图与 `Probe` 检出 `outside_host` 并触发 `onInvalidateLayout`）与 `(12)`（提取 `ProseTextLayout` 验证 4 种 `ProposedViewSize` 下的行高与有限宽度不变量）；`scripts/verify.py` 的 `text_height_heal_checks` 触发列表补入 `WorkingIndicators.swift` 与 `TimelineRows.swift`。

### 验证与性能基准（Thor `v4-verify-20261128-152629`）

- **`FoldReplyRepro` 真屏像素矩阵（收紧 `visibleRect.intersection(bounds)` 逐段像素裁剪）**：
  - 双轮面板自动收起专项（`hydraTwoTurn`：奇数轮覆盖 `D9497334` 单段折叠、偶数轮覆盖 `154659E0` 第 16 轮 `parts.count == 2` 多段折叠）：常规 `2/2` 通过、零高注入 `2/2` 通过，`turn2Found = [1, 1]`，`hydraPanelOpenFinal = [false, false]`，`reentrant = 0`，`cycle = 0`。
  - 常规全 10 场景（含 `hydraLead`、`hydraLeadReal`、`hydraTwoTurn`）`20/20` 通过，`blankSamples = 0`，`maxReentrant = 0`。
  - 零高注入全 10 场景（`--fold-repro-inject-zero`）`20/20` 通过，8 处首拍 `0.3 s` 注入全部自动恢复（`unrecovered = 0`），`maxReentrant = 0`。
  - 关闭核对负对照（`--fold-repro-inject-zero --fold-repro-no-heal`）`2/2` 预期失败（停在 `bounds = 0.0`），`reentrant = 0`。
- **交互焦点、拖选与切列验证（`CursorRepro` + `cursor_driver`）**：`composer-type`、`click-switch`、`programmatic-switch`、`select-switch` 4/4 `verdict PASS`，Unified Log 全程 `reentrantly = 0`、`Cycle detected = 0`。
- **独立检查**：`text_height_heal_checks.py`（77 项静态 + 120 项运行时，零编译警告）、`selection_redraw_checks.py`（17 项）、`ui_audit_checks.py`（44 项）、`markdown_typography_checks.py`、`floating_panel_checks.py` 全部通过。
- **`-O -wmo` A/B 性能基准（对比 `3.0.32-dev` `26b77650a` / `3.0.15` `6a696b4f5`）**：
  - S1 拖动改宽：`28,843.11 ms` vs `28,665.18 ms`（`+0.6%` 噪声内）/ `29,113.77 ms` vs `28,988.59 ms`（`+0.4%` 噪声内），核对不一致均为 `0 / 20,430`。
  - S2 流式追加：`1,657.15 ms` vs `1,660.87 ms`（`−0.2%`）/ `1,661.84 ms` vs `1,666.55 ms`（`−0.3%`）。
  - S3 整栈重测：`88.50 ms` vs `87.81 ms`（`+0.8%` 噪声内）/ `88.40 ms` vs `173.26 ms`（`−49.0%`）。

---

## 补充改造（第三阶段）：聊天列窗格自报尺寸，切断窗口布局对渲染中聊天列的重入（11-28，基于 3.0.34-dev）

### 线上复发与现场证据

1. **复发表现。** 第二阶段合入并手动安装后，Artemis 上仍出现回复整段空白，切到别的会话再切回才恢复，多发生在子代理派发与回报前后。
2. **Unified Log 基线。** 约 3 小时内 2 个 Tivano 进程共记录 51 条 SwiftUI `NSHostingView is being laid out reentrantly` 故障（约每进程每天 50 条）；绝大多数为同一签名（见下），其余来自 `AnchoredPopover` 自身宿主（另案，本轮不处理）。
3. **按回溯签名拆分（12:00–20:00）。** 最近 8 小时 3 个 Tivano 进程共 74 条：72 条（97%）是本节的聊天列路径（`AppKitPlatformViewHost.coreLayoutTraits()` → `-[NSView updateConstraintsForSubtreeIfNeeded]` → 聊天列 `_willUpdateConstraintsForSubtree`）；2 条是 `AnchoredPopover` 路径（`AnchoredPopoverCoordinator.wrapped` 的几何回调在弹出窗口宿主渲染中调用 `-[NSPopover _setContentView:size:canAnimate:]`，经 `-[NSWindow updateConstraintsIfNeeded]` 重入弹出窗口自己的宿主）。同期 `AttributeGraph` `Cycle detected` 302 条；`TextDisplayAudit` 故障 0 条：现有审计从未捕获过这些空白，不能当现场症状的代理指标。
4. **前后时序。** 每条该签名故障前 55–110 ms 有一次用户点击（`sendAction:`）；故障后 2–25 ms 内跟随 `AttributeGraph` `Cycle detected through attribute`；100–250 ms 后出现 `TUINSCursorUIController activate`（文本光标 UI 激活）。
5. **故障回溯（日志截断在 59 帧，由内到外）。** 聊天列宿主 C 的 `checkForReentrantLayout()` ← C 的 `_willUpdateConstraintsForSubtree` ← 窗格 `-[NSView updateConstraintsForSubtreeIfNeeded]` ← `AppKitPlatformViewHost.coreLayoutTraits()` ← `layoutTraits()` ← `ViewLeafView.sizeThatFits` ← 布局引擎 ← `RootGeometry` ← `GraphHost.flushTransactions()` ← `ViewGraphRootValueUpdater.render` ← 窗口根宿主 R 的 `NSHostingView.layout()`；此时 C 自己正处于渲染中。

### 根因：窗口布局经布局特征下探到渲染中的聊天列

1. **宿主嵌套结构。** 窗口根 `FrameHostingView`（R）→ `ThreadColumns`（`NSViewRepresentable`，普通 `NSView` 窗格）→ 每个会话一个聊天列 `FrameHostingView`（C）。
2. **未实现 `sizeThatFits` 导致子树约束遍历。** `ThreadColumns` 原先没有实现 `sizeThatFits`，SwiftUI 只能用布局特征（layout traits）给它定尺寸；取布局特征会对窗格整棵子树跑一遍 AppKit 约束更新，C 也在其中。
3. **SwiftUI 按宿主判定重入。** 反汇编确认，SwiftUI 的重入检查按宿主计：`isPerformingLayout = renderingPhase == .rendering || 嵌套计数 > 0`，在 `layout()`、`intrinsicContentSize`、`_layoutSizeThatFits`、`_willUpdateConstraintsForSubtree` 中调用。
4. **重入跳过与半更新视图图致空。** C 渲染期间有操作迫使窗口布局 → R 的布局给 `ThreadColumns` 取布局特征 → 约束更新进到 C → C 判定重入，记故障并跳过本次（`cancelAsyncRendering`、`advanceTime(with:)`、尺寸约束更新均未执行）；而 AppKit 的约束遍历仍继续进入 C 的子视图，嵌在 C 里的宿主对着 C 更新到一半的视图图做更新，随后出现 `AttributeGraph` 环；一段回复就此停在空白，直到该列下次被重建（与切走再切回就恢复吻合）。
5. **迫使窗口布局的确切调用者仍未找到。** App 代码（除 Captures 外）没有直接调用窗口级 `layoutIfNeeded` 或 `updateConstraintsIfNeeded`。在不可见复现与 AppKit 反汇编中，已排除为直接触发者的有：普通 `@Observable` 写入、`withAnimation` 写入、`NSClipView` 滚动、非 key 不可见窗口中的 `makeFirstResponder`、对子孙视图 `layoutSubtreeIfNeeded`、`fittingSize`、`invalidateCursorRects`、不可见窗口的 `displayIfNeeded`、改 `title`、新建 `NSHostingView` 取 `fittingSize`、坐标 `convert`，以及 `NSPopover show`（只布局自己的弹出窗口）、`NSTextInsertionIndicator` 与光标智能的 `layoutIfNeeded`（发给 `CALayer`）。

### 为什么前几轮没抓住

1. **嵌套方向相反。** 第一阶段修的是反方向的嵌套：R 更新时同步布局 C（`show` / `cover` / `recycle` 等处的 `layoutSubtreeIfNeeded`）。本轮是 R 的布局在 C 渲染中途被拉起，方向相反，之前的静态门禁与运行时用例都覆盖不到。
2. **复现负对照未覆盖重入签名。** 前两阶段的复现（`CursorRepro`、`FoldReplyRepro`）全程报告 `reentrantly = 0`，但它们的负对照只针对 0 高注入，负对照里重入同样是 `0`，从未证明这些复现能产生现场的重入签名，因此那个 `0` 不能作为现场已修复的证据。
3. **未切断布局特征下探路径。** 之前每轮都是去掉一个具体触发点或加自愈兜底；只要 `ThreadColumns` 仍由布局特征定尺寸，任何一个新的窗口级布局触发点都会重新走到同一条路径。

### 修复结构

涉及文件：`Tivano/App/Views/RootView.swift`、`Tivano/App/Window/WindowManager.swift`、`scripts/host_nesting_checks.py`、`scripts/host_nesting_harness_checks.py`、`scripts/verify.py`。

1. **`ThreadColumns` 自报尺寸切断下探。** `ThreadColumns.sizeThatFits` 直接返回 `proposal.replacingUnspecifiedDimensions(by: .zero)`：窗格本来就由 `.frame(minWidth: 0, maxWidth: .infinity)` 撑满详情区，尺寸不变，但 SwiftUI 不再为它取布局特征，窗口布局因此不再下探到各聊天列宿主。
2. **Release 现场哨兵 `HostNestingSentinel`。** 位于 `WindowManager.swift`，Release 同样开启。`ThreadColumns.Coordinator.make` 把聊天列标为 `isChatColumn = true`，`FrameHostingView` 记录聊天列 `layout()` 的嵌套深度 `columnLayoutDepth` 与最外层布局周期计数 `columnPass`。挂点在 `ThreadColumns.sizeThatFits`：有聊天列正在自己的 `layout()` 里（`columnLayoutDepth > 0`）时调用 `HostNestingSentinel.notePaneSizedInsideColumn()`。这正是原先出故障的那一步，即窗口在聊天列布局中途给窗格求尺寸；不论这次窗口布局经哪条路拉起（窗口根 `layout()`、窗口级约束更新、取 `fittingSize`），都会经过这里。每个聊天列布局周期只记一次（SwiftUI 一个周期里可能多次求窗格尺寸），以 `fault` 级写入 `host-nesting` 分类，文案为 `chat pane sized inside a chat column's layout #N`：每进程前 3 次附完整调用栈（`镜像名+0x偏移`，每行 24 帧，行尾为 `stack i/n`），每进程最多记录 40 次。`Thread.callStackReturnAddresses` 返回完整调用栈（实测 1000 层递归得到 1003 帧），不像 Unified Log 的故障回溯截断在 59 帧；现场回溯恰好截断在 `GraphHost.flushTransactions()`，看不到是谁拉起的窗口布局，哨兵记录会一直延伸到触发者。
3. **静态检查 `host_nesting_checks`（`fast`，只读）。** 扫描全部 `NSViewRepresentable` / `NSViewControllerRepresentable`，并沿 `makeNSView` 返回类型追到其声明；凡把 SwiftUI 宿主（`FrameHostingView` / `NSHostingView`）作为子视图加入的，必须实现 `sizeThatFits`；若不再识别出已知的 `ThreadColumns`、`BreathingTitle` 则显式失败，防止解析漂移静默通过。
4. **机制检查 `host_nesting_harness_checks`（`gui` 级，但全程不可见）。** 窗口从不上屏，激活策略 `.prohibited`。按主窗口形状搭独立 AppKit 夹具，聊天列在自己的布局中途迫使一次窗口布局：对照组（不实现 `sizeThatFits`）必须复现现场签名，生产组使用从 `RootView.swift` 按标记提取的 `ThreadColumns.sizeThatFits` 原文，并编入从 `WindowManager.swift` 按标记提取的生产版 `HostNestingSentinel`；触发方在一次聊天列布局里连做两次窗口布局；故障数与哨兵记录都用 `OSLogStore(scope: .currentProcessIdentifier)` 读回本进程日志，再用 `atos` 符号化哨兵记录的夹具帧。

### 验证（本地不可见夹具）

1. **`host_nesting_checks` 静态检查。** 识别出 2 个嵌套宿主的 Representable（`BreathingTitle`、`ThreadColumns`），共扫描 31 个，全部通过；负对照（在临时副本中删去 `ThreadColumns.sizeThatFits`）失败，退出码 `1`。
2. **`host_nesting_harness_checks` 机制夹具。** 对照组 8 条 `laid out reentrantly` 故障、8 次对窗格的约束遍历；生产组 `0` 条、`0` 次；两组窗格与列框架一致（`548×368`）。生产组 8 条哨兵记录（17 行日志），对应 9 次迫使窗口布局的聊天列周期；前 3 条带完整调用栈，第 1 条 96 帧、4 行；`atos` 把记录里的夹具帧解析回触发调用 `forceWindowPass`，现场记录可按同样方法符号化到触发者；对照组无哨兵记录。符号化后的夹具记录与现场故障回溯结构一致（`ViewLeafView.sizeThatFits` ← `_FlexFrameLayout` ← `_ZStackLayout` ← `StackLayout` ← `RootGeometry` ← `GraphHost.flushTransactions()` ← `NSHostingView.layout()`），并继续向下延伸到触发调用。负对照均失败、退出码 `1`：函数体换成 `nil`（重入故障 8 条、无哨兵记录）；去掉哨兵去重（16 条记录）；`stackLimit` 改为 0（无调用栈）。
3. **触发形态变体与边界（临时探针，未纳入检查）。** 窗口 `layoutIfNeeded`、触发时标脏聊天列、触发时改聊天列观察的状态、标脏窗格、窗口 `displayIfNeeded`、根视图 `layoutSubtreeIfNeeded` 六种形态下，对照组各 8 条故障，生产组均为 `0`。边界：触发方显式让窗口跑约束更新（根视图 `needsUpdateConstraints = true` 后调用 `window.updateConstraintsIfNeeded()`）时，AppKit 自己的窗口级约束遍历仍会进到聊天列，生产组仍有 9 条故障；现场回溯走的是 `coreLayoutTraits` 而不是这条路，但它是剩下的入口；`AnchoredPopover` 那 2 条走的正是显式窗口级约束更新这条路，只是发生在弹出窗口自己身上。

### 未验证与后续监测

1. **现场效果待验证。** 现场效果尚未验证，需安装含本修复的构建，正常使用（包括子代理派发与回报）后再统计。
2. **线上统计命令与基线。** 统计命令为 `/usr/bin/log show --predicate 'process == "Tivano" AND eventMessage CONTAINS "laid out reentrantly"'`（`zsh` 有同名内建 `log`，要写全路径）；基线约每进程每天 50 条；同时看 `AttributeGraph` `Cycle detected` 是否随之下降，以及 `host-nesting` 分类有无记录。
3. **哨兵偏移的符号化。** App 二进制用 `atos -o <二进制> -arch arm64 -l 0x100000000 <0x100000000+偏移>`，系统镜像用 `-arch arm64e`。
4. **跨机差异未证实。** Thor 上同类故障明显更少，此前归因于系统版本（Thor `27.2.1`、Artemis `27.0.1`），但 Thor 不做日常交互，差异也可能来自使用方式，未证实。
5. **另案遗留路径。** `AnchoredPopover` 自身宿主的重入故障（在其渲染中设置 `contentSize` 时重入弹出窗口宿主）是另一条路径，本轮未处理。

---

## 补充改造（第四阶段）：新建文字视图不再在渲染中同步输入法（11-28，基于 3.0.36-dev）

### 安装 3.0.36 后的现场证据

1. **重入故障归零。** 新构建 20:44 启动，到 21:13，SwiftUI `laid out reentrantly` 故障 0 条（此前活跃使用约每小时 9 条）。
2. **仍有哨兵记录与 `AttributeGraph` 环同秒出现。** 哨兵 `host-nesting` 记录 7 次，`AttributeGraph` `Cycle detected` 12 条，且每条都与某次哨兵记录在同一秒。
3. **切入流式会话仍现空白。** owner 在回复流式输出时切进会话，仍看到回复区空白，切走再切回后恢复。

### 根因：输入法同步在渲染中途转出嵌套事件循环

1. **完整调用栈（由外到内）。** 哨兵第 1–3 条记录的完整调用栈（约 400 帧）一致，由外到内为：窗口显示周期 `-[NSWindow _layoutViewTree]` → 聊天列 `FrameHostingView.layout()` → SwiftUI 渲染 → `ProseTextLayout.placeSubviews` → `ProseRunRepresentable.makeNSView` → `LinkTextView.init()` → `-[NSTextView setEditable:]` → `+[NSTextInputContext updateInputContexts]` → `currentInputContext_withFirstResponderSync:` → `-[NSTextInputContext deactivate]` → `IMKInputSession_Modern deactivate` → `invocationAwaitXPCReply` 在等待输入法进程回复时运行嵌套 `CFRunLoopRun` → `__CFRunLoopDoObservers` → `NSHostingView.beginTransaction` 的观察者 → 视图图更新 → 窗口根布局 → `ThreadColumns.sizeThatFits`（哨兵记录点）。
2. **渲染中途嵌套事件循环致视图图重入。** 焦点变化后输入法上下文尚未同步，此时聊天列渲染中新建的段落视图关闭编辑，触发同步并在等待输入法回复期间跑嵌套事件循环，SwiftUI 的事务观察者在聊天列自己的渲染中途运行，窗口重新布局、聊天列的视图图被重入（`Cycle detected`），回复停在空白直到该列重建。
3. **串联既往线索。** 这一条把以前的线索串起来：故障前 55–110 ms 有点击（焦点变化），故障后出现 `TUINSCursorUIController activate`（文本光标 UI），Thor 很少出现（不在上面用中文输入法交互）。

### 为什么第三阶段没修干净

1. **嵌套事件循环仍在聊天列渲染中途运行。** 第三阶段让窗口布局不再经布局特征下探聊天列，消除了 SwiftUI 跳过聊天列一轮更新的故障（现场归零），但嵌套事件循环本身仍在聊天列渲染中途运行事务观察者，视图图重入仍会发生；第三阶段去掉的是一个后果，本轮去掉原因。
2. **哨兵补齐日志截断外的触发者。** 哨兵正是为这种情况留的：它记录到了第三阶段时日志截断在 59 帧看不到的触发者。
3. **另记一条观察（不下结论）。** 调用栈显示段落视图是在 `ProseTextLayout.placeSubviews`（第二阶段引入）放置子视图期间创建的。

### 修复结构

涉及文件：`Tivano/UI/Markdown/LinkParagraphView.swift`、`scripts/host_nesting_checks.py`。

1. **`LinkTextView.init()` 延后关闭编辑。** `LinkTextView.init()` 不再同步设 `isEditable = false`，改在 `DispatchQueue.main.async` 中设置，新视图在下一次主队列轮次前不会收到键盘或鼠标事件。
2. **关闭编辑前暂存选择开关。** 对仍可编辑的文字视图设 `isSelectable = false` 会连带关闭编辑，同样触发输入法同步；流式段落在 `StreamingProseRunRepresentable.makeNSView` / `updateNSView` 中正是以 `isSelectable = false` 新建（流式期间关闭选择）。`LinkTextView` 覆写 `isSelectable` / `isEditable`：可编辑期间的选择设置先存入 `pendingSelectable`、读取时返回该值，延后的 `isEditable = false` 执行后再应用。（子代理只读排查提出此疑点，探针证实。）
3. **`host_nesting_checks` 新增延后规则。** `Tivano/` 下每处 `isEditable = false` 都必须位于 `DispatchQueue.main.async` 闭包内，找不到任何一处则显式失败；`LinkTextView` 必须保留 `isSelectable` / `isEditable` 覆写与 `pendingSelectable`。

### 验证

1. **独立探针（替换 `+[NSTextInputContext updateInputContexts]` 计数）。** 新建 `NSTextView` 0 次、其它设置项（`isSelectable`、`drawsBackground`、`importsGraphics`、`allowsUndo`）0 次、加入窗口 0 次，只有把 `isEditable` 从 `true` 改为 `false` 时 1 次（无窗口与有窗口相同），重复设置 0 次；`isSelectable` 改为 `false` 在可编辑视图上 1 次、不可编辑视图上 0 次，改为 `true` 均 0 次。按修复后语义复刻的探针视图模拟流式 `makeNSView`（`isSelectable = false`）、常规 `makeNSView`（`isSelectable = true`）与同轮 `updateNSView`：同步阶段 0 次，延后轮次 2 次，终态分别为不可编辑不可选、不可编辑可选，之后切换选择 0 次。
2. **`host_nesting_checks` 静态检查与负对照。** `host_nesting_checks` 通过（1 处 `isEditable = false` 已延后）；负对照（把赋值移回 `init` 同步执行；或去掉 `pendingSelectable`）均失败，退出码 `1`。
3. **现场效果待验证。** 安装后正常使用，目标是 `host-nesting` 哨兵记录与 `AttributeGraph` `Cycle detected` 都归零。

---

## 补充改造（第五阶段）：文字视图在渲染中不持有输入上下文（11-28，基于 3.0.37-dev）

### 安装 3.0.37 后的现场证据

1. **哨兵抓到首次文本写入触发的同源嵌套循环。** 安装 3.0.37 后现场记录到 3 条 `host-nesting` 哨兵记录（`22:00:42`、`22:04:33`、`22:04:38`），完整调用栈完全一致：`ProseTextLayout.placeSubviews` → `ProseRunRepresentable.makeNSView` → `syncContent` → `LinkTextView.render` → `NSTextStorage` 编辑（`UIFoundation`）→ `LinkTextView.setSelectedRanges` → `-[NSTextInputContext invalidateCharacterCoordinates]` → `+[NSTextInputContext currentInputContext_withFirstResponderSync:]` → 中文输入法（IMK）`deactivate` → `invocationAwaitXPCReply` 嵌套 `CFRunLoopRun` → `NSHostingView.beginTransaction` → `ThreadColumns.sizeThatFits`。
2. **`AttributeGraph` 环紧随哨兵出现。** 每条哨兵记录后 `15 ms` 内跟随 `AttributeGraph` `"Cycle detected"`（期间共 `5` 条），回复随之变空白。
3. **宿主布局特征重入保持为零。** 同期 SwiftUI `"laid out reentrantly"` 为 `0` 条。

### 根因：延后关闭编辑让首次渲染落在可编辑状态

1. **延后窗口内的可编辑视图仍持有输入上下文。** AppKit 默认不给只读 `NSTextView` 分配输入上下文（`inputContext == nil`），但第四阶段把 `LinkTextView` 的 `isEditable = false` 推迟到了下一轮 `DispatchQueue.main.async`。在该轮执行前，新建的 `LinkTextView` 仍处于可编辑状态、持有非空 `NSTextInputContext`，而可编辑文字视图的输入上下文在每次文本或选区变化时都会经 `invalidateCharacterCoordinates` 调 `+[NSTextInputContext currentInputContext_withFirstResponderSync:]` 与当前第一响应者同步输入法。
2. **`render` 首段写入仍在聊天列布局内触发同步。** `makeNSView` 与 `sizeThatFits` 中的 `syncContent` → `LinkTextView.render` 正是在该窗口内、聊天列自身的布局中途写入新回复的首段文字；当焦点变化后中文输入法需要停用时，同步调用在 `invocationAwaitXPCReply` 中等待 XPC 回复并转动嵌套 `CFRunLoopRun`，SwiftUI 事务观察者在聊天列布局周期内运行，重入列视图图并产生 `"Cycle detected"`。
3. **未聚焦输入框具有同源风险。** `ComposerNSTextView` 是可编辑文字视图，其在 `makeNSView` 中写入草稿及在 `updateNSView` 中同步模型文本与选区同样运行在聊天列布局期间；未成为窗口第一响应者时根本不需要输入上下文。工程依赖包（`SwiftTerm`、`swift-argument-parser`）均不触碰 `inputContext`，仓库内仅有的 `NSTextView` 子类为 `LinkTextView` 与 `ComposerNSTextView`。

### 探针矩阵

在离屏窗口（应用全程不激活）中替换类方法 `+[NSTextInputContext currentInputContext_withFirstResponderSync:]` 统计同步次数：

| 探针对象 / 形态 | 操作与状态 | 输入法同步次数 / 观察 |
| --- | --- | --- |
| 普通可编辑 `NSTextView` | `setAttributedString` / `append` / `setSelectedRange` / `isEditable = false`（经 `+[NSTextInputContext updateInputContexts]`） | `1` / `1` / `1` / `1` |
| 普通只读 `NSTextView` | 文本写入 / 选区变化 | `0` / `0`（其 `inputContext` 本身即为 `nil`） |
| 覆写 `inputContext` 为 `nil` 的可编辑 `NSTextView` | 文本写入 / 选区变化 / `isEditable = false` | `0` / `0` / `1`（关编辑仍走 `+updateInputContexts`） |
| 输入框守卫（仅第一响应者时返回 `super.inputContext`） | 无窗口初始化并设字符串 / 在窗口内但非第一响应者时编辑与改选区 / 作为第一响应者 | `0` / `0` / `inputContext` 非 `nil` 且 `insertText` 正常输入 |
| `makeFirstResponder` 本身 | 非 key 窗口中调用 | `0`（key 窗口离线未验证） |

### 为什么第四阶段没修干净

1. **只探测了属性设置器，漏测了仍可编辑状态下的文本写入。** 第四阶段的探针只覆盖了 `init` 与 `isEditable` / `isSelectable` 等 setter，确认推迟 `isEditable = false` 后初始化与设置器为 `0` 次同步，却没有在同一对象接下来于聊天列布局里执行 `render` 写入文本与更新选区时继续计数，因而只是把同步触发点从 `init` 挪到了紧随其后的 `render`。
2. **排查教训。** 探测渲染路径上的副作用时，必须覆盖渲染路径创建或修改的每个对象的完整生命周期（初始化、属性配置、写入内容、选区变化、挂入窗口与延后回调），不能只测当次调用栈里命中的那一行。

### 修复结构

涉及文件：`Tivano/UI/Markdown/LinkParagraphView.swift`、`Tivano/App/Views/Composer/ComposerTextView.swift`、`scripts/host_nesting_checks.py`、`scripts/input_context_sync_checks.py`、`scripts/verify.py`。

1. **`LinkTextView` 始终不持有输入上下文。** 在 `LinkTextView` 中覆写 `override var inputContext: NSTextInputContext? { nil }`：该视图从不接收文本输入，无输入上下文后延后轮次前由 `render` 执行的文本写入与选区调整均不再同步输入法；同时保留延后的 `isEditable = false`、`pendingSelectable` 及 `isSelectable` / `isEditable` 覆写不变（即使 `inputContext` 为 `nil`，关闭编辑仍会经 `+updateInputContexts` 同步 1 次）。
2. **`ComposerNSTextView` 仅在成为第一响应者时持有输入上下文。** 覆写 `override var inputContext: NSTextInputContext? { window?.firstResponder === self ? super.inputContext : nil }`：未聚焦时 `makeNSView` 写入草稿与 `updateNSView` 设置模型文本及选区均无输入上下文、零次同步；聚焦成为窗口第一响应者后返回 `super.inputContext`，正常接收输入法输入。
3. **`host_nesting_checks` 静态门禁。** 新增两条规则：(a) `Tivano/` 下每个声明继承自 `NSTextView` 的子类（含带额外协议遵循及任意访问修饰符 / `final`）都必须在自身类体中声明 `override var inputContext`，缺失时指明类名失败，检出 0 个子类亦显式失败；(b) `LinkTextView` 的 `override var inputContext: NSTextInputContext? {` 实现体空白归一化后必须严格为 `nil`，`ComposerNSTextView` 的实现体必须包含 `window?.firstResponder === self` 与 `super.inputContext`。
4. **离屏运行时检查 `input_context_sync_checks`。** 将生产源码中的 `inputContext`、`isSelectable`、`isEditable`、`pendingSelectable` 声明提取编入离屏且不激活应用的夹具：先要求普通可编辑对照组复现输入法同步，再要求渲染期文本写入、选区变化、选择开关切换与挂入窗口均为 `0` 次同步，且输入框仅在成为第一响应者时持有输入上下文。

### 验证

- `host_nesting_checks` 静态检查：通过，检出 2 个 `NSTextView` 子类均声明 `inputContext`；负对照（`LinkTextView` 改回 `super.inputContext`、删除输入框覆写）分别失败并指明类名，退出码 1。
- `input_context_sync_checks` 运行时检查：14/14 通过；对照组可编辑视图写入与关编辑各同步 1 次，生产实现渲染期 0 次同步、0 次 `updateInputContexts`，延后轮次内关编辑同步 1 次（布局外），输入框聚焦时可正常输入。负对照（两处改回 3.0.37 行为）5 项失败：渲染期同步 3 次，与现场调用栈同源；退出码 1。
- `scripts/verify.py`：构建与 47 项快速检查全部通过；`gui` 层检查交由构建机 CI。

### 未验证与后续监测

1. **Key 窗口 `makeFirstResponder` 离线未验证。** 离屏非 key 窗口中 `makeFirstResponder` 为 `0` 次同步，key 窗口下的 `makeFirstResponder` 同步行为未在离线夹具中验证。
2. **SwiftUI `TextField` 字段编辑器。** SwiftUI `TextField` 的窗口字段编辑器仅在进入编辑态时才会获得输入上下文，不在聊天列常规渲染路径中持有。
3. **Release 现场哨兵继续保留。** `HostNestingSentinel` 在 Release 中继续开启；安装后若再出现任何新记录，其完整调用栈即为下一条线索。（11-29 更新：已在 3.0.41 owner 主机真实 key 窗口日常使用中完成现场验证，见下节。）

---

## 现场结论（11-29，3.0.41）

3.0.41 在 owner 主机连续日常使用约 9 小时、切换会话 99 次（多数时候后台有 1–4 个对话在跑），`HostNestingSentinel`（`host-nesting`）、`AttributeGraph` `Cycle detected`、SwiftUI `reentrantly` 与 `TextDisplayAudit` fault 全部为 `0`，未再出现回复空白，视为修复。

后续修改时间线、文字视图、嵌入式 SwiftUI 宿主、`NSTextView` 子类或窗口布局前，先读 [render-path-invariants.md](render-path-invariants.md)。
