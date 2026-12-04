import SwiftUI

struct DiffInspector: View {
    let runtime: ThreadRuntime

    @State private var files: [DiffFile] = []
    @State private var summary = FileChangeSummary(files: [])
    @State private var isLoading = false
    @State private var collapsed: Set<String> = []
    @State private var changedTurns: [TurnRecord] = []
    /// The file to bring into view, set when a tapped tool row focused its edits.
    @State private var scrollTarget: String?
    /// Bumped with every focus load: state can survive across opens, so the
    /// scroll is driven by a counter that always changes, never by the target alone.
    @State private var scrollRequest = 0

    init(runtime: ThreadRuntime) {
        self.runtime = runtime
    }

    private var loadKey: String {
        "\(runtime.diffRevision)-\(runtime.diffSelection?.uuidString ?? "all")-\(runtime.diffFocusRevision)"
    }

    var body: some View {
        VStack(spacing: 0) {
            // Keep one unconditional path so Creation switches preserve top-controls identity.
            ChromeGlassEffectContainer(spacing: 2) {
                topControls
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)

            if files.isEmpty {
                Group {
                    if isLoading {
                        ProgressView("Reading the diff…")
                            .font(.ui(.callout))
                            .foregroundStyle(Chrome.secondaryText)
                    } else {
                        ContentUnavailableView(
                            "No changes yet",
                            systemImage: "doc.text.magnifyingglass",
                            description: Text("Files the agent changes appear here after each turn.")
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(files) { file in
                                DiffFileCard(file: file, isCollapsed: collapsed.contains(file.id), selectionKey: loadKey) {
                                    if collapsed.contains(file.id) { collapsed.remove(file.id) } else { collapsed.insert(file.id) }
                                }
                                .equatable()
                                .id(file.id)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: scrollRequest) {
                        guard let target = scrollTarget else { return }
                        // After layout, so the card is there to scroll to.
                        DispatchQueue.main.async {
                            withAnimation(.smooth(duration: 0.25)) { proxy.scrollTo(target, anchor: .top) }
                        }
                    }
                }
            }
        }
        .task(id: loadKey) {
            // Let the panel appear first. Kicking off git + parse + a big view build
            // in the same transaction is what made opening feel laggy: the empty
            // pane appears cheaply, content fills in right after.
            // A diff the runtime already parsed skips the wait and fills in at once.
            if !runtime.hasCachedDiff(selection: runtime.diffSelection) {
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
            }
            await load()
        }
    }

    private var topControls: some View {
        HStack(spacing: 10) {
            ChromeTextMenu(
                symbol: "plusminus",
                title: runtime.diffSelection
                    .flatMap { id in runtime.turns.first { $0.id == id } }
                    .map { String(format: Chrome.localized("Turn %lld"), $0.index + 1) } ?? "All changes",
                help: "Choose which changes to show"
            ) {
                PopoverItem("All changes", isChecked: runtime.diffSelection == nil) {
                    runtime.clearDiffFocus()
                    runtime.diffSelection = nil
                }
                ForEach(changedTurns) { turn in
                    PopoverItem(String(format: Chrome.localized("Turn %lld"), turn.index + 1), isChecked: runtime.diffSelection == turn.id) {
                        runtime.clearDiffFocus()
                        runtime.diffSelection = turn.id
                    }
                }
            }
            Spacer(minLength: 8)
            if !files.isEmpty {
                Text(verbatim: summary.files.count == 1 ? Chrome.localized("1 file") : String(format: Chrome.localized("%lld files"), summary.files.count))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                DiffStatLabel(
                    additions: summary.additions,
                    deletions: summary.deletions
                )
            }
            ChromeCapsule {
                ChromeMenuButton(symbol: "ellipsis", help: "More") {
                    PopoverItem("Expand all", symbol: "arrow.down.right.and.arrow.up.left") { collapsed.removeAll() }
                    PopoverItem("Collapse all", symbol: "arrow.up.left.and.arrow.down.right") { collapsed = Set(files.map(\.id)) }
                }
            }
        }
    }

    private func load() async {
        let selection = runtime.diffSelection
        changedTurns = runtime.turnsWithChanges()
        isLoading = true
        defer { isLoading = false }
        let parsed = await runtime.parsedDiff(selection: selection)
        guard !Task.isCancelled else { return }
        // The tapped row's own patches carry any file the turn's diff cannot show:
        // a running turn has no end checkpoint yet, and work that was reverted or
        // moved into a worktree leaves its checkpoint diff empty.
        // Off the main thread: a tapped row's patches can run to thousands of lines,
        // and parsing them here held the popover's first frame.
        let focusEdits = runtime.diffFocusEdits
        let missing = await Task.detached(priority: .userInitiated) { focusedFiles(focusEdits, missingFrom: parsed) }.value
        guard !Task.isCancelled else { return }
        files = missing.isEmpty ? parsed : missing + parsed
        summary = FileChangeSummary(files: files)
        // The files a tapped tool row asked to see open on arrival, and the view
        // scrolls to the first of them. Everything else keeps the "first file open,
        // the rest collapsed" rule, so opening with a hundred files stays cheap.
        let focus = Set(runtime.diffFocusEdits.map(\.path))
        let focused = focus.isEmpty ? [] : files.filter { TouchedPaths.matches($0, touched: focus) }.map(\.id)
        if !focused.isEmpty {
            collapsed = Set(files.map(\.id)).subtracting(focused)
            scrollTarget = focused.first
            scrollRequest += 1
        } else if files.count > 6, collapsed.isEmpty {
            collapsed = Set(files.dropFirst().map(\.id))
        } else {
            collapsed = collapsed.intersection(files.map(\.id))
        }
    }
}

/// The patches of the edits a tapped tool row asked for, for every path the selection's
/// diff does not already cover. The row's own patch is the only copy of the change while
/// its turn runs, and it is what a turn's checkpoint diff no longer has when the agent
/// reverted the work or moved it into a worktree, so tapping a row that reports an edit
/// always opens that edit instead of "No changes yet". An edit past a command's per-file
/// patch limit has no patch left, only counts: it still opens a card that carries them.
private func focusedFiles(_ edits: [FileEdit], missingFrom files: [DiffFile]) -> [DiffFile] {
    var missing: [DiffFile] = []
    for edit in edits {
        guard !edit.path.isEmpty else { continue }
        let touched: Set<String> = [edit.path]
        guard !files.contains(where: { TouchedPaths.matches($0, touched: touched) }),
              !missing.contains(where: { TouchedPaths.matches($0, touched: touched) }) else { continue }
        if let patch = edit.diff, !patch.isEmpty {
            let file = DiffParser.parseHunks(patch, path: edit.path)
            if file.isDeferred || !file.hunks.isEmpty { missing.append(file) }
            continue
        }
        missing.append(DiffFile(
            path: edit.path,
            change: .modified,
            isBinary: false,
            hunks: [],
            reportedAdditions: edit.additions,
            reportedDeletions: edit.deletions
        ))
    }
    return missing
}

private struct DiffFileCard: View, Equatable {
    let file: DiffFile
    let isCollapsed: Bool
    let selectionKey: String
    let toggle: () -> Void
    @Environment(\.solidSurfaces) private var solid

    // Skip re-renders when another card's collapse state changes: the closure
    // and hunk arrays defeat SwiftUI's default diffing, so compare cheap fields.
    nonisolated static func == (lhs: DiffFileCard, rhs: DiffFileCard) -> Bool {
        lhs.file.id == rhs.file.id
            && lhs.file.revision == rhs.file.revision
            && lhs.selectionKey == rhs.selectionKey
            && lhs.file.additions == rhs.file.additions
            && lhs.file.deletions == rhs.file.deletions
            && lhs.file.hunks.count == rhs.file.hunks.count
            && lhs.file.change == rhs.file.change
            && lhs.file.isBinary == rhs.file.isBinary
            && lhs.isCollapsed == rhs.isCollapsed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.ui(.caption2, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    Image(systemName: symbol)
                        .font(.ui(.callout))
                        .foregroundStyle(color)
                    Text("\(Text(file.directory).foregroundStyle(Chrome.secondaryText))\(file.name)")
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer(minLength: 8)
                    DiffStatLabel(additions: file.additions, deletions: file.deletions)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if !isCollapsed {
                if file.isDeferred {
                    DeferredDiffLinesView(file: file)
                        .id("\(selectionKey)|\(file.id)|\(file.revision)")
                } else if file.isBinary || file.hunks.isEmpty {
                    Text(verbatim: Chrome.localized(file.isBinary ? "Binary file" : "Diff details unavailable"))
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                } else {
                    DiffLinesView(file: file)
                        .equatable()
                        .padding(.bottom, 6)
                }
            }
        }
        .background(solid?.card ?? Chrome.overlay(0.03), in: .rect(cornerRadius: 12, style: .continuous))
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
    }

    private var symbol: String {
        switch file.change {
        case .added: "plus.circle.fill"
        case .deleted: "minus.circle.fill"
        case .renamed: "arrow.right.circle.fill"
        case .modified: "pencil.circle.fill"
        }
    }

    private var color: Color {
        switch file.change {
        case .added: Chrome.diffAddition
        case .deleted: Chrome.diffDeletion
        case .renamed: Chrome.secondaryText
        case .modified: Chrome.warning
        }
    }
}

private struct DeferredDiffLinesView: View {
    let file: DiffFile

    @State private var requested = false
    @State private var parsed: DiffFile?

    var body: some View {
        Group {
            if let parsed {
                DiffLinesView(file: parsed)
                    .equatable()
                    .padding(.bottom, 6)
            } else if requested {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading diff…")
                        .foregroundStyle(Chrome.secondaryText)
                }
                .font(.ui(.caption))
                .padding(10)
            } else {
                Button("Large diff, \(file.deferredLineCount) lines. Show it") {
                    requested = true
                }
                .buttonStyle(.plain)
                .font(.ui(.caption))
                .foregroundStyle(Chrome.secondaryText)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .task(id: requested) {
            guard requested, let patch = file.deferredPatch else { return }
            let revision = file.revision
            let snapshot = file
            let task = Task.detached(priority: .userInitiated) {
                guard let expanded = DiffParser.parse(patch, limitsSize: false).first else { return Optional<DiffFile>.none }
                var result = snapshot
                result.hunks = expanded.hunks
                result.deferredPatch = nil
                return Optional(result)
            }
            let result = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            guard !Task.isCancelled, file.revision == revision else { return }
            parsed = result
            if result == nil { requested = false }
        }
        .onDisappear {
            parsed = nil
            requested = false
        }
    }
}

struct DiffLinesView: View, Equatable {
    let file: DiffFile
    var showsLineNumbers = true

    // Skip re-renders when a sibling card changes using the content revision.
    nonisolated static func == (lhs: DiffLinesView, rhs: DiffLinesView) -> Bool {
        lhs.sectionsKey == rhs.sectionsKey && lhs.showsLineNumbers == rhs.showsLineNumbers
    }

    /// Content revisions invalidate rows even when an edit preserves the line counts.
    private nonisolated var sectionsKey: String {
        "\(file.id)|\(file.revision)|\(file.hunks.count)|\(file.additions)|\(file.deletions)|\(totalLines)"
    }

    @Environment(\.revealTimelineEnd) private var revealBox
    @Environment(\.timelineBlockID) private var blockID
    @State private var fallbackShowsAll = false
    private var disclosureID: String { blockID + "/diff/\(file.id)" }
    private var showsAll: Bool {
        get { revealBox?.presentation.disclosures[disclosureID] ?? fallbackShowsAll }
        nonmutating set {
            if let revealBox { revealBox.presentation.disclosures[disclosureID] = newValue }
            else { fallbackShowsAll = newValue }
        }
    }
    // Sections are built once per state change, not on every body pass.
    @State private var sections: [Section] = []
    @State private var preparedKey: String?

    private var preparationKey: String { "\(sectionsKey)|\(showsAll)|\(showsLineNumbers)" }

    /// Large files render collapsed: materializing thousands of rows at once is what
    /// makes opening a diff feel laggy. The full diff is one instant tap away.
    private nonisolated static let collapsedLineLimit = 200
    private nonisolated static let tintedChunk = 40

    private nonisolated var totalLines: Int {
        file.hunks.reduce(0) { $0 + $1.lines.count }
    }

    /// One visual row group: a hunk header, a joined tinted block, or plain lines.
    /// Tinted runs merge across hunk boundaries (edits often arrive as many
    /// single-line hunks), so only the block's top and bottom lines get corners.
    /// A header that would land inside a merged run is redundant, so it is dropped.
    enum Section: Identifiable, Equatable, Sendable {
        case header(String, Int)
        case tinted(lines: [DiffLine], offset: Int, count: Int)
        case plain([DiffLine])

        var id: String {
            switch self {
            case .header(let text, let index): "h\(index)-\(text)"
            case .tinted(let lines, _, _): "t\(lines.first?.id ?? 0)"
            case .plain(let lines): "p\(lines.first?.id ?? 0)"
            }
        }
    }

    /// Builds the row groups once per state change instead of on every body pass.
    nonisolated static func makeSections(file: DiffFile, showsLineNumbers: Bool, limit: Int) -> [Section] {
        var sections: [Section] = []
        var pending: [DiffLine] = []
        var remaining = limit
        func flush() {
            if !pending.isEmpty {
                for start in stride(from: 0, to: pending.count, by: Self.tintedChunk) {
                    let end = min(start + Self.tintedChunk, pending.count)
                    sections.append(.tinted(lines: Array(pending[start..<end]), offset: start, count: pending.count))
                }
                pending = []
            }
        }
        for (hunkIndex, hunk) in file.hunks.enumerated() {
            if Task.isCancelled { return [] }
            guard !hunk.lines.isEmpty, remaining > 0 else { continue }
            // Only the lines the budget can show are grouped: a huge hunk behind a
            // collapsed card costs its first 200 lines, not all of them.
            let runs = lineBlocks(hunk.lines.prefix(remaining))
            // Continuing means the previous hunk ended mid-run; anything else
            // flushes and starts fresh below a new header.
            let continues = (runs.first?.isTinted == true) && !pending.isEmpty
            if !continues {
                flush()
                if showsLineNumbers {
                    sections.append(.header(hunk.header, hunkIndex))
                }
            }
            for run in runs {
                guard remaining > 0 else { break }
                if run.isTinted {
                    let take = Array(run.lines.prefix(remaining))
                    remaining -= take.count
                    pending += take
                } else {
                    flush()
                    let take = Array(run.lines.prefix(remaining))
                    remaining -= take.count
                    sections.append(.plain(take))
                }
            }
        }
        flush()
        return sections
    }

    @ViewBuilder private func rowList(_ rows: [Section]) -> some View {
        ForEach(rows) { section in
            switch section {
            case .header(let text, _):
                Text(text)
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Chrome.accent.opacity(0.06))
            case .tinted(let lines, let offset, let count):
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        DiffLineRow(
                            line: line,
                            showsLineNumbers: showsLineNumbers,
                            rounding: DiffLineRow.blockRounding(index: offset + index, count: count)
                        )
                    }
                }
            case .plain(let lines):
                ForEach(lines) { line in
                    DiffLineRow(line: line, showsLineNumbers: showsLineNumbers)
                }
            }
        }
        if showsAll, totalLines > Self.collapsedLineLimit, preparedKey != preparationKey {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Loading remaining lines…").foregroundStyle(Chrome.secondaryText)
            }
            .font(.ui(.caption))
            .padding(10)
        }
        if !showsAll, totalLines > Self.collapsedLineLimit {
            Button {
                showsAll.toggle()
            } label: {
                Text("Show all \(totalLines) lines")
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Chrome.overlay(0.06), in: Capsule(style: .continuous))
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    var body: some View {
        let rows = preparedKey == preparationKey ? sections : Self.makeSections(
            file: file, showsLineNumbers: showsLineNumbers, limit: Self.collapsedLineLimit
        )
        Group {
            if showsAll, totalLines > Self.collapsedLineLimit {
                // Only a diff the reader asked to see in full stays lazy: the collapsed
                // view is built at once so the panel's outer lazy stack gets the exact
                // height of every card and no row goes missing while scrolling.
                LazyVStack(alignment: .leading, spacing: 0) { rowList(rows) }
            } else {
                VStack(alignment: .leading, spacing: 0) { rowList(rows) }
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.code(size: 11.5))
        .task(id: preparationKey) {
            let key = preparationKey
            let snapshot = file
            let numbers = showsLineNumbers
            if showsAll, totalLines > Self.collapsedLineLimit {
                let task = Task.detached(priority: .userInitiated) {
                    Self.makeSections(file: snapshot, showsLineNumbers: numbers, limit: Int.max)
                }
                let result = await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    task.cancel()
                }
                guard !Task.isCancelled, preparationKey == key else { return }
                sections = result
            } else {
                sections = Self.makeSections(file: snapshot, showsLineNumbers: numbers, limit: Self.collapsedLineLimit)
            }
            preparedKey = key
        }
    }
}

/// A maximal run of lines that share tinting, so a contiguous addition/deletion
/// block draws as one shape: corners only on its top and bottom lines.
private struct DiffLineBlock: Identifiable {
    var lines: [DiffLine]
    var isTinted: Bool

    var id: Int { lines.first?.id ?? 0 }
}

private func lineBlocks(_ lines: ArraySlice<DiffLine>) -> [DiffLineBlock] {
    var blocks: [DiffLineBlock] = []
    for line in lines {
        let tinted = line.kind == .addition || line.kind == .deletion
        if blocks.last?.isTinted == tinted {
            blocks[blocks.count - 1].lines.append(line)
        } else {
            blocks.append(DiffLineBlock(lines: [line], isTinted: tinted))
        }
    }
    return blocks
}

private struct DiffLineRow: View {
    let line: DiffLine
    let showsLineNumbers: Bool
    var rounding = UnevenRoundedRectangle(
        topLeadingRadius: 0, bottomLeadingRadius: 0,
        bottomTrailingRadius: 0, topTrailingRadius: 0, style: .continuous
    )

    var body: some View {
        // Fixed-width columns instead of one concatenated Text: numbers share
        // a right edge across all row kinds, and wrapped code stays in its own
        // column instead of flowing back under the number gutters.
        HStack(alignment: .top, spacing: 0) {
            if showsLineNumbers {
                Text(line.oldNumber.map(String.init) ?? "")
                    .frame(width: Self.numberColumnWidth, alignment: .trailing)
                    .foregroundStyle(Chrome.secondaryText)
                Text(line.newNumber.map(String.init) ?? "")
                    .frame(width: Self.numberColumnWidth, alignment: .trailing)
                    .foregroundStyle(Chrome.secondaryText)
            }
            Text(marker)
                .frame(width: Self.markerColumnWidth, alignment: .center)
                .foregroundStyle(markerColor)
            Text(line.text.isEmpty ? " " : line.text)
                .foregroundStyle(line.kind == .note ? Chrome.secondaryText : Chrome.primaryText)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 1)
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background, in: rounding)
    }

    /// Room for a four-digit line number in the monospaced font, and for the +/- mark.
    private static var numberColumnWidth: CGFloat { 30 * TypeScale.shared.code(11.5) / 11.5 }
    private static var markerColumnWidth: CGFloat { 14 * TypeScale.shared.code(11.5) / 11.5 }

    /// Positional corners for a row inside its tinted block: only the block's
    /// top and bottom rows get corners, everything between is straight.
    static func blockRounding(index: Int, count: Int) -> UnevenRoundedRectangle {
        let radius: CGFloat = 8
        let top = index == 0
        let bottom = index == count - 1
        return UnevenRoundedRectangle(
            topLeadingRadius: top ? radius : 0,
            bottomLeadingRadius: bottom ? radius : 0,
            bottomTrailingRadius: bottom ? radius : 0,
            topTrailingRadius: top ? radius : 0,
            style: .continuous
        )
    }

    private var marker: String {
        switch line.kind {
        case .addition: "+"
        case .deletion: "−"
        case .context, .note: ""
        }
    }

    private var markerColor: Color {
        switch line.kind {
        case .addition: Chrome.diffAddition
        case .deletion: Chrome.diffDeletion
        default: Chrome.secondaryText
        }
    }

    private var background: Color {
        switch line.kind {
        case .addition: Chrome.diffAdditionFill
        case .deletion: Chrome.diffDeletionFill
        default: .clear
        }
    }
}
