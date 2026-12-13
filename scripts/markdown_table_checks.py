#!/usr/bin/env python3
"""Offline check for markdown table parsing, density-based column layout, shrink-to-fit, overflow, unbroken code token caps, streaming anti-jitter, and TableBlock wiring."""
from __future__ import annotations

from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

RECENT_CACHE = ROOT / 'Tivano/Core/Support/RecentCache.swift'
TYPE_SCALE = ROOT / 'Tivano/UI/Theme/TypeScale.swift'
MARKDOWN_PARSER = ROOT / 'Tivano/UI/Markdown/MarkdownParser.swift'
MARKDOWN_TABLE_LAYOUT = ROOT / 'Tivano/UI/Markdown/MarkdownTableLayout.swift'
MARKDOWN_VIEW = ROOT / 'Tivano/UI/Markdown/MarkdownView.swift'


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def require_contains(source: str, needle: str, label: str) -> None:
    if needle not in source:
        fail(f'expected {needle!r} in {label}')


def require_not_contains(source: str, needle: str, label: str) -> None:
    if needle in source:
        fail(f'unexpected {needle!r} in {label}')


def mask_comments_and_strings(source: str) -> str:
    pattern = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
    return pattern.sub(lambda match: re.sub(r'[^\n]', ' ', match.group(0)), source)


def extract_unique_decl(source: str, pattern: str, label: str) -> str:
    masked = mask_comments_and_strings(source)
    matches = list(re.finditer(pattern, masked))
    if not matches:
        fail(f'missing declaration {pattern!r} in {label}')
    if len(matches) > 1:
        fail(f'ambiguous declaration {pattern!r} in {label} ({len(matches)} matches)')
    match = matches[0]
    brace_start = masked.find('{', match.start())
    if brace_start < 0:
        fail(f'missing opening brace for {pattern!r} in {label}')
    depth = 0
    for pos in range(brace_start, len(masked)):
        ch = masked[pos]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return source[match.start():pos + 1]
    fail(f'unbalanced braces for {pattern!r} in {label}')
    return ''


def extract_table_case_labels(parser_src: str) -> list[str]:
    masked = mask_comments_and_strings(parser_src)
    matches = list(re.finditer(r'(?m)^[ \t]*case\s+table\s*\(([^)]*)\)', masked))
    if len(matches) != 1:
        fail(f'expected unique case table(...) in MarkdownParser.swift, found {len(matches)}')
    params_text = matches[0].group(1)
    labels: list[str] = []
    for part in params_text.split(','):
        part = part.strip()
        if not part:
            continue
        match = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)\s*:', part)
        if not match:
            fail(f'unexpected unnamed parameter {part!r} in MarkdownBlock.table')
        labels.append(match.group(1))
    if set(labels) != {'header', 'rows', 'alignments'}:
        fail(f'expected MarkdownBlock.table labels header/rows/alignments, got {labels!r}')
    return labels


SWIFT_HARNESS_TEMPLATE = r'''import AppKit
import Foundation
import SwiftUI

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

@MainActor
private final class TableLayoutProbe {
    var availableWidth: CGFloat = 0
    var stateAvailableWidth: CGFloat = 0
    var cardWidth: CGFloat = 0
}

private struct SimulatedTableBlock: View {
    let header: [String]
    let rows: [[String]]
    let alignments: [MarkdownTableAlignment]
    let minimums: [CGFloat]
    let maximums: [CGFloat]
    let totals: [CGFloat]
    let columnSpacing: CGFloat
    let horizontalPadding: CGFloat
    let probe: TableLayoutProbe

    @State private var availableWidth: CGFloat

    init(
        header: [String],
        rows: [[String]],
        alignments: [MarkdownTableAlignment],
        minimums: [CGFloat],
        maximums: [CGFloat],
        totals: [CGFloat],
        columnSpacing: CGFloat = 16,
        horizontalPadding: CGFloat = 14,
        initialContainerWidth: CGFloat = 0,
        probe: TableLayoutProbe
    ) {
        self.header = header
        self.rows = rows
        self.alignments = alignments
        self.minimums = minimums
        self.maximums = maximums
        self.totals = totals
        self.columnSpacing = columnSpacing
        self.horizontalPadding = horizontalPadding
        self.probe = probe
        _availableWidth = State(initialValue: initialContainerWidth)
    }

    var body: some View {
        let innerAvailable: CGFloat = availableWidth > 0 ? max(1, availableWidth - horizontalPadding * 2) : 0
        let plan = MarkdownTableSolver.solveColumns(
            minimums: minimums,
            maximums: maximums,
            totals: totals,
            availableWidth: innerAvailable,
            columnSpacing: columnSpacing
        )
        let cardWidth: CGFloat? = availableWidth > 0 ? min(availableWidth, plan.tableWidth + horizontalPadding * 2) : nil

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView(.horizontal) {
                    MarkdownTableGridLayout(
                        columnWidths: plan.columnWidths,
                        alignments: alignments,
                        hasBodyRows: !rows.isEmpty,
                        horizontalSpacing: columnSpacing,
                        verticalSpacing: 9
                    ) {
                        ForEach(header.indices, id: \.self) { column in
                            Text(header[column])
                                .fontWeight(.semibold)
                        }
                        if !rows.isEmpty {
                            Divider()
                                .opacity(0.45)
                        }
                        ForEach(rows.indices, id: \.self) { row in
                            ForEach(header.indices, id: \.self) { column in
                                Text(column < rows[row].count ? rows[row][column] : "")
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: plan.tableWidth, alignment: .leading)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, 12)
                }
            }
            .frame(minWidth: 0, maxWidth: cardWidth, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
                probe.cardWidth = width
            }
            .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 12))
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onChange(of: availableWidth, initial: true) { _, newValue in
            probe.stateAvailableWidth = newValue
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
            probe.availableWidth = width
            if width != availableWidth {
                availableWidth = width
            }
        }
    }
}

private struct SimulatedTimelineColumnContainer<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .frame(minWidth: 0, maxWidth: 820, alignment: .leading)
            .padding(.horizontal, 20)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .top)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
private final class PaneLayoutProbe {
    var paneSize: CGSize = .zero
    var chromeFrame: CGRect = .zero
    var sidebarButtonFrame: CGRect = .zero
}

private struct SimulatedChatPaneView: View {
    let hostWidth: CGFloat
    let hostHeight: CGFloat
    let sidebarVisible: Bool
    let probe: PaneLayoutProbe

    private let trailingReserve: CGFloat = 412
    private let chromeHorizontalPadding: CGFloat = 14
    private let collapsedTrafficLightClearance: CGFloat = 84

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear
                            .frame(width: 860, height: 120)
                    }
                    .frame(minWidth: 0, maxWidth: 820, alignment: .leading)
                    .padding(.horizontal, 20)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 500, alignment: .top)
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .padding(.trailing, trailingReserve)
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        RoundedRectangle(cornerRadius: 12)
                            .frame(height: 56)
                    }
                    .frame(minWidth: 0, maxWidth: 820)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .padding(.trailing, trailingReserve)
                    .frame(minWidth: 0, maxWidth: .infinity)
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    HStack(alignment: .center, spacing: 10) {
                        if !sidebarVisible {
                            Color.clear
                                .frame(width: 28, height: 28)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("paneHost")) } action: {
                                    probe.sidebarButtonFrame = $0
                                }
                        }
                        HStack(alignment: .center, spacing: 8) {
                            Text("Thread title")
                                .lineLimit(1)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 8) {
                            Color.clear.frame(width: 28, height: 28)
                            Color.clear.frame(width: 28, height: 28)
                        }
                        .fixedSize()
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, sidebarVisible ? 0 : collapsedTrafficLightClearance - chromeHorizontalPadding)
                    .padding(.horizontal, chromeHorizontalPadding)
                    .padding(.top, 12)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("paneHost")) } action: {
                        probe.chromeFrame = $0
                    }
                }
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                    probe.paneSize = size
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: hostWidth, height: hostHeight, alignment: .topLeading)
        .coordinateSpace(name: "paneHost")
    }
}

@MainActor
@main
struct MarkdownTableChecks {
    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    private static func settleHost(_ host: NSView, passes: Int = 6, until ready: (() -> Bool)? = nil) {
        var stablePasses = 0
        let maxPasses = max(passes, 12)
        for pass in 0..<maxPasses {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
            host.layoutSubtreeIfNeeded()
            if let ready {
                if ready() {
                    stablePasses += 1
                    if stablePasses >= 2 { break }
                } else {
                    stablePasses = 0
                }
            } else if pass + 1 >= passes {
                break
            }
        }
    }

    private static func runOffscreenLayoutChecks() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        // (g) Offscreen NSHostingView TableBlock shrink, narrow fit, and cold-mount convergence.
        let wideHeader = ["Column A", "Column B", "Column C", "Column D"]
        let wideRows = [["alpha-content", "beta-content", "gamma-content", "delta-content"]]
        let wideAlignments: [MarkdownTableAlignment] = [.leading, .leading, .leading, .leading]
        let wideMinimums: [CGFloat] = [180, 180, 180, 180]
        let wideMaximums: [CGFloat] = [260, 260, 260, 260]
        let wideTotals: [CGFloat] = [260, 260, 260, 260]

        do {
            let probe = TableLayoutProbe()
            let host = NSHostingView(
                rootView: SimulatedTimelineColumnContainer {
                    SimulatedTableBlock(
                        header: wideHeader,
                        rows: wideRows,
                        alignments: wideAlignments,
                        minimums: wideMinimums,
                        maximums: wideMaximums,
                        totals: wideTotals,
                        probe: probe
                    )
                }
            )
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 860, height: 420)
            settleHost(host) {
                probe.availableWidth == 820 && probe.stateAvailableWidth == 820 && probe.cardWidth == 820
            }
            expect(
                probe.availableWidth == 820 && probe.stateAvailableWidth == 820 && probe.cardWidth == 820,
                "wide TableBlock in 860pt container must start at 820pt (available=\(probe.availableWidth), state=\(probe.stateAvailableWidth), card=\(probe.cardWidth))"
            )

            host.frame = NSRect(x: 0, y: 0, width: 510, height: 420)
            settleHost(host) {
                probe.availableWidth == 470 && probe.stateAvailableWidth == 470 && probe.cardWidth == 470
            }
            expect(
                probe.availableWidth == 470,
                "wide TableBlock shrunk to 510pt container must report availableWidth == 470, got \(probe.availableWidth)"
            )
            expect(
                probe.stateAvailableWidth == 470,
                "wide TableBlock shrunk to 510pt container must converge @State availableWidth to 470, got \(probe.stateAvailableWidth)"
            )
            expect(
                probe.cardWidth == 470,
                "wide TableBlock shrunk to 510pt container must converge cardWidth to 470, got \(probe.cardWidth)"
            )
        }

        do {
            let probe = TableLayoutProbe()
            let narrowHeader = ["Key", "Value"]
            let narrowRows = [["ok", "12ms"]]
            let narrowAlignments: [MarkdownTableAlignment] = [.leading, .trailing]
            // 98 + 16 + 98 = 212pt table width + 2 * 14pt horizontal padding = 240pt natural card width.
            let narrowWidths: [CGFloat] = [98, 98]
            let host = NSHostingView(
                rootView: SimulatedTimelineColumnContainer {
                    SimulatedTableBlock(
                        header: narrowHeader,
                        rows: narrowRows,
                        alignments: narrowAlignments,
                        minimums: narrowWidths,
                        maximums: narrowWidths,
                        totals: narrowWidths,
                        probe: probe
                    )
                }
            )
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 860, height: 420)
            settleHost(host) {
                probe.availableWidth == 820 && probe.stateAvailableWidth == 820 && probe.cardWidth == 240
            }
            expect(
                probe.availableWidth == 820 && probe.cardWidth == 240,
                "narrow 240pt TableBlock in 860pt container must hug 240pt (available=\(probe.availableWidth), card=\(probe.cardWidth))"
            )

            host.frame = NSRect(x: 0, y: 0, width: 220, height: 420)
            settleHost(host) {
                probe.availableWidth == 180 && probe.stateAvailableWidth == 180 && probe.cardWidth == 180
            }
            expect(
                probe.availableWidth == 180 && probe.stateAvailableWidth == 180 && probe.cardWidth == 180,
                "narrow 240pt TableBlock in 220pt container must converge to 180pt (available=\(probe.availableWidth), state=\(probe.stateAvailableWidth), card=\(probe.cardWidth))"
            )
        }

        do {
            let probe = TableLayoutProbe()
            let host = NSHostingView(
                rootView: SimulatedTimelineColumnContainer {
                    SimulatedTableBlock(
                        header: wideHeader,
                        rows: wideRows,
                        alignments: wideAlignments,
                        minimums: wideMinimums,
                        maximums: wideMaximums,
                        totals: wideTotals,
                        initialContainerWidth: 820,
                        probe: probe
                    )
                }
            )
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 510, height: 420)
            settleHost(host) {
                probe.availableWidth == 470 && probe.stateAvailableWidth == 470 && probe.cardWidth == 470
            }
            expect(
                probe.availableWidth == 470 && probe.stateAvailableWidth == 470 && probe.cardWidth == 470,
                "cold-mounted TableBlock seeded with lastContainerWidth=820 in 510pt container must converge to 470pt (available=\(probe.availableWidth), state=\(probe.stateAvailableWidth), card=\(probe.cardWidth))"
            )
        }

        // (h) Offscreen NSHostingView ChatView pane horizontal containment.
        do {
            let probe = PaneLayoutProbe()
            let host = NSHostingView(
                rootView: SimulatedChatPaneView(
                    hostWidth: 922,
                    hostHeight: 700,
                    sidebarVisible: true,
                    probe: probe
                )
            )
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 922, height: 700)
            settleHost(host) {
                probe.paneSize.width == 922 && probe.chromeFrame.minX == 0 && probe.chromeFrame.width == 922
            }
            expect(
                probe.paneSize.width == 922,
                "expanded 922pt pane must keep paneSize.width == 922, got \(probe.paneSize.width)"
            )
            expect(
                probe.chromeFrame.minX == 0 && probe.chromeFrame.width == 922,
                "expanded 922pt pane top chrome bar must have minX == 0 and width == 922, got \(probe.chromeFrame)"
            )
        }

        do {
            let probe = PaneLayoutProbe()
            let host = NSHostingView(
                rootView: SimulatedChatPaneView(
                    hostWidth: 1218,
                    hostHeight: 700,
                    sidebarVisible: false,
                    probe: probe
                )
            )
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 1218, height: 700)
            settleHost(host) {
                probe.paneSize.width == 1218
                    && probe.chromeFrame.minX == 0
                    && probe.chromeFrame.width == 1218
                    && probe.sidebarButtonFrame.minX == 84
            }
            expect(
                probe.paneSize.width == 1218,
                "collapsed 1218pt window must keep paneSize.width == 1218, got \(probe.paneSize.width)"
            )
            expect(
                probe.chromeFrame.minX == 0 && probe.chromeFrame.width == 1218,
                "collapsed 1218pt window top chrome bar must have minX == 0 and width == 1218, got \(probe.chromeFrame)"
            )
            expect(
                probe.sidebarButtonFrame.minX == 84 && probe.sidebarButtonFrame.minX > 74,
                "collapsed 1218pt window sidebar toggle button must sit at minX == 84 (> 74pt traffic lights right edge), got \(probe.sidebarButtonFrame.minX)"
            )
        }
    }

    static func main() {
        TypeScale.shared.serif = false

        // (a) Screenshot density regression: 4-column Chinese/mixed table where col 3 carries
        // 3 <br>-separated dense items (~290+ chars with inline code spans).
        let denseHeader = [
            "层级",
            "承载位置",
            "解决什么问题",
            "具体放哪些东西（从 Tivano / Turna 择优合流）",
        ]
        let denseRows = [
            [
                "L1 协议契约层<br>（统一规范源）",
                "核心仓库 `contracts/` 目录",
                "统一字段定义与版本号，避免双端漂移",
                "1. 发布与版本清单：将 Tivano 的 `project.yml` 构建设置与 Turna 的 `Cargo.toml`、`release.toml` 渠道配置收口到同一份权威声明，发布脚本与本地打包流程只读这一源头，杜绝版本漂移与渠道参数不一致；<br>2. 跨端协议测试向量：将流式分帧、会话恢复、工具权限审批、错误归类与 Markdown 表格边界样例统一沉淀到 `test-vectors.json`，两端离线回归门禁共享同一套夹具，任何解析分歧都能在合并前暴露；<br>3. 兼容与迁移守卫：明确保留向后只升级契约、敏感字段脱敏规则与默认安全边界，让 Tivano 与 Turna 并行演进时始终维持一致的数据格式与验证基线。",
            ],
            [
                "L2 运行桥接层<br>（进程与通道）",
                "本地网关 `runtime/` 适配器",
                "收敛超时回收与事件队列背压策略",
                "1. 会话驱动收敛：将 CLI 启动参数、环境变量脱敏与异常退出归类抽成共享规范，复用 `release.toml` 里的通道开关与默认超时配置；<br>2. 协议帧与背压校验：围绕 `test-vectors.json` 校验分片 JSON、超大输出截断与重连恢复路径，避免单端出现队列无限增长；<br>3. 工程构建接线：在 `project.yml` 与 `Cargo.toml` 中保留一致的只读验证入口，确保离线检查随时可复现。",
            ],
        ]
        let denseBounds = MarkdownTableSolver.measureColumns(
            header: denseHeader,
            rows: denseRows,
            pointSize: 15,
            codePointSize: 13
        )
        let densePlan = MarkdownTableSolver.resolvePlan(
            header: denseHeader,
            rows: denseRows,
            availableWidth: 684,
            pointSize: 15,
            codePointSize: 13,
            streaming: false
        )
        expect(densePlan.columnWidths.count == 4, "density table must have 4 columns, got \(densePlan.columnWidths.count)")
        expect(!densePlan.overflows, "density table must fit within availableWidth = 684 without overflow")
        let denseColSum = densePlan.columnWidths.reduce(0, +)
        expect(
            abs(denseColSum + 3 * 17 - 684) <= 2,
            "density table total width (\(denseColSum) + 51 = \(denseColSum + 51)) must match 684 within 2pt"
        )
        expect(
            densePlan.columnWidths[3] >= CGFloat(denseColSum) * 0.45,
            "dense col 3 (\(densePlan.columnWidths[3])) must receive >= 45% of column sum (\(denseColSum))"
        )
        expect(
            densePlan.columnWidths[3] >= densePlan.columnWidths[0] * 2.2,
            "dense col 3 (\(densePlan.columnWidths[3])) must be >= 2.2x col 0 (\(densePlan.columnWidths[0]))"
        )
        let floors: [CGFloat] = [55, 80, 90]
        for i in 0..<3 {
            expect(
                densePlan.columnWidths[i] >= floors[i],
                "density table col \(i) width (\(densePlan.columnWidths[i])) fell below readable floor \(floors[i])"
            )
            expect(
                densePlan.columnWidths[i] <= denseBounds.maximums[i],
                "density table col \(i) width (\(densePlan.columnWidths[i])) exceeded maximums[\(i)] (\(denseBounds.maximums[i]))"
            )
        }

        // Multi-row cumulative density: a column that is dense on every row receives more width
        // than a column with a single slightly longer outlier row and sparse dashes elsewhere.
        let outlierVsSteadyHeader = ["偶发备注", "每行说明"]
        var outlierVsSteadyRows: [[String]] = [
            [
                "这一行单独带有一条稍微长一点的补充备注说明文字用于测试单行峰值与多行累计密度的关系",
                "每一行都稳定承载一段中等偏长的功能职责与边界说明文字内容",
            ]
        ]
        for _ in 0..<7 {
            outlierVsSteadyRows.append([
                "—",
                "每一行都稳定承载一段中等偏长的功能职责与边界说明文字内容",
            ])
        }
        let multiRowPlan = MarkdownTableSolver.resolvePlan(
            header: outlierVsSteadyHeader,
            rows: outlierVsSteadyRows,
            availableWidth: 460,
            pointSize: 15,
            codePointSize: 13,
            streaming: false
        )
        expect(
            multiRowPlan.columnWidths[1] > multiRowPlan.columnWidths[0],
            "consistently dense col 1 (\(multiRowPlan.columnWidths[1])) must get more width than single-outlier col 0 (\(multiRowPlan.columnWidths[0]))"
        )

        // (b) Compact narrow table shrink-to-fit.
        let compactHeader = ["状态", "耗时"]
        let compactRows = [["成功", "12 ms"]]
        let compactPlan = MarkdownTableSolver.resolvePlan(
            header: compactHeader,
            rows: compactRows,
            availableWidth: 680,
            pointSize: 15,
            codePointSize: 13,
            streaming: false
        )
        expect(compactPlan.columnWidths.count == 2, "compact table must have 2 columns, got \(compactPlan.columnWidths.count)")
        expect(!compactPlan.overflows, "compact table must not overflow at availableWidth = 680")
        expect(
            compactPlan.tableWidth < 260,
            "compact table must shrink-to-fit (< 260pt), got \(compactPlan.tableWidth)"
        )

        // (c) Wide 8-column table overflow.
        let wideHeader = [
            "Environment",
            "Configuration",
            "Throughput",
            "LatencyP99",
            "Checkpoint",
            "Concurrency",
            "MemoryBudget",
            "RecoveryMode",
        ]
        let wideRows = [
            [
                "production",
                "strict-mode",
                "14200req/s",
                "18.4ms",
                "snapshot-v4",
                "workers=16",
                "2048MB",
                "automatic",
            ],
            [
                "staging",
                "canary-flag",
                "8450req/s",
                "24.1ms",
                "snapshot-v3",
                "workers=8",
                "1024MB",
                "manual-gate",
            ],
        ]
        let wideSpacing: CGFloat = 17
        let wideBounds = MarkdownTableSolver.measureColumns(
            header: wideHeader,
            rows: wideRows,
            pointSize: 15,
            codePointSize: 13
        )
        let wideMinSum = wideBounds.minimums.reduce(0, +) + CGFloat(wideHeader.count - 1) * wideSpacing
        expect(
            wideMinSum > 520,
            "wide 8-column fixture must satisfy sum(minimums) + spacing > 520, got \(wideMinSum)"
        )
        let widePlan = MarkdownTableSolver.resolvePlan(
            header: wideHeader,
            rows: wideRows,
            availableWidth: 520,
            pointSize: 15,
            codePointSize: 13,
            streaming: false
        )
        expect(widePlan.columnWidths.count == 8, "wide table must have 8 columns, got \(widePlan.columnWidths.count)")
        expect(widePlan.overflows, "wide 8-column table must overflow at availableWidth = 520")
        expect(widePlan.tableWidth > 520, "wide 8-column tableWidth must exceed 520, got \(widePlan.tableWidth)")
        for i in 0..<8 {
            let expected = ceil(wideBounds.minimums[i])
            expect(
                widePlan.columnWidths[i] == expected,
                "wide table col \(i) width (\(widePlan.columnWidths[i])) must equal ceil(minimums[\(i)]) (\(expected))"
            )
        }

        // (d) Long unbroken inline code token cap.
        let longCodeCell = "`packages/streamdown/lib/components/very_long_identifier_name_without_spaces.tsx`"
        let longCodeMetrics = MarkdownTableSolver.measureCell(
            longCodeCell,
            pointSize: 15,
            codePointSize: 13,
            isHeader: false
        )
        expect(
            longCodeMetrics.minWidth <= 220,
            "long unbroken inline code token minWidth (\(longCodeMetrics.minWidth)) must be <= 220pt"
        )
        expect(
            longCodeMetrics.minWidth > 0 && longCodeMetrics.maxWidth > longCodeMetrics.minWidth,
            "long unbroken inline code token must have 0 < minWidth < maxWidth (min=\(longCodeMetrics.minWidth), max=\(longCodeMetrics.maxWidth))"
        )

        // (e) Parser checks on MarkdownParser.parse and MarkdownParser.normalizeTableCell.
        let parserMarkdown = #"""
| Left | Center | Right |
| :--- | :---: | ---: |
| a \| b | `x | y` | first <br> second <BR /> `keep <br>` |
"""#
        let parsedBlocks = MarkdownParser.parse(parserMarkdown)
        expect(parsedBlocks.count == 1, "expected 1 block from table markdown, got \(parsedBlocks.count)")
        guard case let .table(__TABLE_CASE_BINDINGS__) = parsedBlocks[0] else {
            fputs("FAIL: expected .table block from parser check, got \(parsedBlocks[0])\n", stderr)
            exit(1)
        }
        expect(header == ["Left", "Center", "Right"], "unexpected parsed table header: \(header)")
        expect(
            alignments == [.leading, .center, .trailing],
            "expected alignments [.leading, .center, .trailing], got \(alignments)"
        )
        expect(rows.count == 1 && rows[0].count == 3, "expected 1 row with 3 cells, got \(rows)")
        expect(rows[0][0] == "a | b", "expected escaped pipe cell 'a | b', got '\(rows[0][0])'")
        expect(rows[0][1] == "`x | y`", "expected inline-code pipe cell '`x | y`', got '\(rows[0][1])'")
        let normalizedCell = MarkdownParser.normalizeTableCell(rows[0][2])
        let expectedNormalized = "first\nsecond\n`keep <br>`"
        expect(
            normalizedCell == expectedNormalized,
            "expected normalizeTableCell to return \(expectedNormalized.debugDescription), got \(normalizedCell.debugDescription)"
        )
        expect(
            MarkdownParser.normalizeTableCell(#"literal \<br> tag"#) == #"literal \<br> tag"#,
            "escaped \\<br> must not be converted into a newline"
        )
        expect(
            MarkdownParser.normalizeTableCell(#"escaped slash \\<br> next"#) == "escaped slash \\\\\nnext",
            "even-backslash \\\\<br> must still convert <br> into a newline"
        )

        // (f) Streaming anti-jitter check: starting a new sparse row or adding tiny sub-threshold
        // tokens never causes column widths to bounce/shrink from prior completed rows, and
        // streaming: false settles to exact solveColumns(...).
        let streamHeader = ["模块", "职责", "实现说明"]
        let establishedRow = [
            "状态同步调度器",
            "负责在主线程合并流式增量并缓存测量结果",
            "这里是一段在流式输出末尾持续增长的详细说明，包含 `MarkdownTableSolver` 宽度分配与多行折行测试内容，长度足以迫使三列共同竞争可用宽度。",
        ]
        let streamAvailableWidth: CGFloat = 640
        let streamSpacing: CGFloat = 17

        let row1Plan = MarkdownTableSolver.resolvePlan(
            scopeKey: "stream-check",
            header: streamHeader,
            rows: [establishedRow],
            availableWidth: streamAvailableWidth,
            pointSize: 15,
            codePointSize: 13,
            columnSpacing: streamSpacing,
            streaming: true
        )
        expect(row1Plan.columnWidths.count == 3, "streaming row 1 must have 3 columns")

        // Tiny tail addition inside row 1 should be absorbed by the <6pt hysteresis latch.
        let microTailRow = [
            establishedRow[0],
            establishedRow[1],
            establishedRow[2] + "。",
        ]
        let microPlan = MarkdownTableSolver.resolvePlan(
            scopeKey: "stream-check",
            header: streamHeader,
            rows: [microTailRow],
            availableWidth: streamAvailableWidth,
            pointSize: 15,
            codePointSize: 13,
            columnSpacing: streamSpacing,
            streaming: true
        )
        expect(
            microPlan.columnWidths == row1Plan.columnWidths,
            "micro-token addition should keep latched columnWidths (\(row1Plan.columnWidths)), got \(microPlan.columnWidths)"
        )

        // Starting row 2 with empty/short partial cells must not collapse or bounce column widths.
        let newRowStartPlan = MarkdownTableSolver.resolvePlan(
            scopeKey: "stream-check",
            header: streamHeader,
            rows: [microTailRow, ["渲染", "", ""]],
            availableWidth: streamAvailableWidth,
            pointSize: 15,
            codePointSize: 13,
            columnSpacing: streamSpacing,
            streaming: true
        )
        expect(
            newRowStartPlan.columnWidths == row1Plan.columnWidths,
            "starting sparse row 2 must preserve latched columnWidths (\(row1Plan.columnWidths)), got \(newRowStartPlan.columnWidths)"
        )

        let finalRows = [
            microTailRow,
            [
                "渲染层",
                "顶部对齐与收紧布局",
                "使用自定义布局按列宽精确测量每个单元格并统一顶部对齐，同时支持紧凑表格收紧与超宽表格横向滚动。",
            ],
        ]
        let finalBounds = MarkdownTableSolver.measureColumns(
            header: streamHeader,
            rows: finalRows,
            pointSize: 15,
            codePointSize: 13
        )
        let exactSolved = MarkdownTableSolver.solveColumns(
            minimums: finalBounds.minimums,
            maximums: finalBounds.maximums,
            totals: finalBounds.totals,
            availableWidth: streamAvailableWidth,
            columnSpacing: streamSpacing
        )
        let settledPlan = MarkdownTableSolver.resolvePlan(
            scopeKey: "stream-check",
            header: streamHeader,
            rows: finalRows,
            availableWidth: streamAvailableWidth,
            pointSize: 15,
            codePointSize: 13,
            columnSpacing: streamSpacing,
            streaming: false
        )
        expect(
            settledPlan.columnWidths == exactSolved.columnWidths,
            "post-stream columnWidths (\(settledPlan.columnWidths)) must match exact solveColumns (\(exactSolved.columnWidths))"
        )
        expect(
            settledPlan.tableWidth == exactSolved.tableWidth,
            "post-stream tableWidth (\(settledPlan.tableWidth)) must match exact solveColumns (\(exactSolved.tableWidth))"
        )
        expect(
            settledPlan.overflows == exactSolved.overflows,
            "post-stream overflows (\(settledPlan.overflows)) must match exact solveColumns (\(exactSolved.overflows))"
        )

        runOffscreenLayoutChecks()
    }
}
'''


def render_template(template: str, replacements: dict[str, str]) -> str:
    rendered = template
    for token, value in replacements.items():
        if rendered.count(token) != 1:
            fail(f'internal harness template token mismatch for {token!r}')
        rendered = rendered.replace(token, value, 1)
    return rendered


def main() -> None:
    required = (
        RECENT_CACHE,
        TYPE_SCALE,
        MARKDOWN_PARSER,
        MARKDOWN_TABLE_LAYOUT,
        MARKDOWN_VIEW,
    )
    for path in required:
        if not path.is_file():
            fail(f'missing source file: {path.relative_to(ROOT)}')

    markdown_view_src = MARKDOWN_VIEW.read_text(encoding='utf-8')
    table_block_decl = extract_unique_decl(
        markdown_view_src,
        r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*struct\s+TableBlock\b',
        'MarkdownView.swift',
    )
    masked_table_block = mask_comments_and_strings(table_block_decl)
    require_contains(masked_table_block, 'MarkdownTableGridLayout', 'MarkdownView.swift (TableBlock)')
    require_contains(masked_table_block, 'MarkdownTableSolver.resolvePlan', 'MarkdownView.swift (TableBlock)')
    require_not_contains(masked_table_block, 'Grid(alignment: .leading', 'MarkdownView.swift (TableBlock)')
    require_contains(
        masked_table_block,
        '.frame(minWidth: 0, maxWidth: cardWidth, alignment: .leading)',
        'MarkdownView.swift (TableBlock)',
    )
    require_contains(
        masked_table_block,
        '.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)',
        'MarkdownView.swift (TableBlock)',
    )
    require_not_contains(
        masked_table_block,
        '.frame(width: cardWidth',
        'MarkdownView.swift (TableBlock)',
    )

    markdown_parser_src = MARKDOWN_PARSER.read_text(encoding='utf-8')
    table_labels = extract_table_case_labels(markdown_parser_src)
    table_bindings = ', '.join(f'{label}: {label}' for label in table_labels)

    harness_source = render_template(
        SWIFT_HARNESS_TEMPLATE,
        {
            '__TABLE_CASE_BINDINGS__': table_bindings,
        },
    )

    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    if not sdk:
        fail('xcrun returned an empty macosx SDK path')

    machine = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
    with tempfile.TemporaryDirectory(prefix='tivano-markdown-table-') as temp:
        temp_dir = Path(temp)
        harness_path = temp_dir / 'checks.swift'
        binary_path = temp_dir / 'markdown-table-checks'
        module_cache = temp_dir / 'ModuleCache'
        harness_path.write_text(harness_source, encoding='utf-8')

        compile_cmd = [
            'xcrun', 'swiftc', '-O', '-parse-as-library', '-swift-version', '6',
            '-target', f'{machine}-apple-macosx26.0',
            '-sdk', sdk,
            '-module-cache-path', str(module_cache),
            '-framework', 'AppKit',
            '-framework', 'SwiftUI',
            str(RECENT_CACHE),
            str(TYPE_SCALE),
            str(MARKDOWN_PARSER),
            str(MARKDOWN_TABLE_LAYOUT),
            str(harness_path),
            '-o', str(binary_path),
        ]
        compiled = subprocess.run(compile_cmd, capture_output=True, text=True, timeout=90)
        if compiled.returncode != 0:
            fail(f'swiftc failed:\n{compiled.stdout}\n{compiled.stderr}')

        executed = subprocess.run([str(binary_path)], capture_output=True, text=True, timeout=30)
        if executed.returncode != 0:
            fail(f'check binary failed:\n{executed.stdout}\n{executed.stderr}')

    print(
        'PASS: markdown_table_checks '
        '(TableBlock markers, density allocation, shrink-to-fit, 8-column overflow, '
        'unbroken code cap, parser alignment/pipe/<br>, streaming anti-jitter, '
        'offscreen TableBlock shrink/cold-mount, offscreen ChatView pane containment)'
    )


if __name__ == '__main__':
    main()
