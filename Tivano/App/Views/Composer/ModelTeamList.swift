import AppKit
import SwiftUI

/// The models one side of the team can run on, inside that side's card: the user's list
/// in the user's groups, with the provider beside every name because two providers can
/// offer a model of the same name. Searching looks through everything those providers have.
struct ModelTeamList: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    let selected: ModelPin
    /// Why a provider's models cannot be chosen now, or nil when they can.
    let blocker: (ProviderKind) -> String?
    /// Chooses a model with sub-agents off; nil where that is not on offer.
    let useAlone: ((ModelCatalog.Entry) -> Void)?
    let choose: (ModelCatalog.Entry) -> Void

    @State private var query = ""
    @State private var highlightedID: String?
    @FocusState private var searchIsFocused: Bool

    private static let maxHeight: CGFloat = 244
    private static var rowHeight: CGFloat { max(34, TypeScale.shared.ui(34)) }
    private static var headerHeight: CGFloat { max(26, TypeScale.shared.ui(26)) }

    private struct Block: Identifiable {
        let id: String
        var title: String?
        var entries: [ModelCatalog.Entry]
    }

    /// The provider beside a model's name, with the route when the provider names one.
    static func source(of option: ModelOption?, on provider: ProviderKind) -> String {
        [provider.displayName, option?.group?.trimmed.nilIfEmpty].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        // Fixed row heights let the popover size itself in one pass; the groups are worked
        // out once here and everything below reads the result.
        let blocks = blocks()
        let entries = blocks.flatMap(\.entries)
        let height = blocks.reduce(CGFloat.zero) {
            $0 + ($1.title == nil ? 0 : Self.headerHeight) + CGFloat($1.entries.count) * (Self.rowHeight + 1)
        }

        VStack(spacing: 0) {
            searchField(entries)
            if entries.isEmpty {
                Text(verbatim: Chrome.localized(query.trimmed.isEmpty ? "Loading models…" : "No models match"))
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(blocks) { block in
                                if let title = block.title {
                                    Text(verbatim: title)
                                        .font(.ui(.subheadline))
                                        .foregroundStyle(Chrome.secondaryText)
                                        .lineLimit(1)
                                        .padding(.horizontal, 10)
                                        .frame(height: Self.headerHeight - 1, alignment: .bottomLeading)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                ForEach(block.entries) { entry in
                                    row(entry)
                                        .id(entry.id)
                                }
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.never)
                    .frame(height: min(height, Self.maxHeight))
                    .onAppear { proxy.scrollTo(selectedID, anchor: .center) }
                    .onChange(of: highlightedID) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
        }
        .background {
            ModelListKeyMonitor(
                onMoveRow: { move(by: $0, in: entries) },
                onSubmit: { submit(entries) }
            )
        }
        .onAppear {
            highlightedID = selectedID
            searchIsFocused = true
        }
        .onChange(of: query) { _, _ in
            highlightedID = query.trimmed.isEmpty ? selectedID : entries.first { blocker($0.provider) == nil }?.id
        }
    }

    private var selectedID: String { "\(selected.provider.rawValue)/\(selected.modelID)" }

    private func searchField(_ entries: [ModelCatalog.Entry]) -> some View {
        HStack(spacing: 10) {
            Image.themed("magnifyingglass")
                .font(.ui(.callout, weight: .semibold))
                .foregroundStyle(Chrome.secondaryText)
                .frame(width: 16)
                .accessibilityHidden(true)
            TextField("Search all models", text: $query)
                .textFieldStyle(.plain)
                .focusEffectDisabled()
                .font(.ui(size: 13))
                .foregroundStyle(Chrome.primaryText)
                .focused($searchIsFocused)
                .onSubmit { _ = submit(entries) }
            if !query.isEmpty {
                Button {
                    query = ""
                    searchIsFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.secondaryText.opacity(0.75))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityLabel(Text("Clear search"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
    }

    private func row(_ entry: ModelCatalog.Entry) -> some View {
        let blocker = blocker(entry.provider)
        let isSelected = entry.id == selectedID
        return ModelTeamListRow(
            entry: entry,
            isSelected: isSelected,
            isHighlighted: entry.id == highlightedID && blocker == nil,
            blocker: blocker,
            rowHeight: Self.rowHeight,
            useAlone: isSelected ? nil : useAlone.map { action in { action(entry) } },
            action: { choose(entry) }
        )
    }

    // MARK: - Rows

    private func blocks() -> [Block] {
        var entries = ModelCatalog.entries(model, including: thread)
        if !entries.contains(where: { $0.id == selectedID }), let option = model.providers.model(selected.modelID, for: selected.provider) {
            entries.append(ModelCatalog.Entry(provider: selected.provider, option: option))
        }
        let search = query.trimmed
        if !search.isEmpty {
            let matches = ModelCatalog.fullCatalogueEntries(model, forProvidersIn: entries).filter {
                ModelsSettingsPage.matches($0.option, id: $0.option.id, provider: $0.provider, query: search)
            }
            // What can be chosen comes first.
            let ordered = matches.filter { blocker($0.provider) == nil } + matches.filter { blocker($0.provider) != nil }
            return ordered.isEmpty ? [] : [Block(id: "search", entries: ordered)]
        }
        guard !model.settings.modelList.isEmpty else { return [Block(id: "all", entries: entries)] }

        var placed: Set<String> = []
        var blocks = [Block(id: "ungrouped", entries: [])]
        for item in model.settings.modelListItems {
            switch item {
            case .section(let section):
                blocks.append(Block(id: section.id.uuidString, title: section.name, entries: []))
            case .pin(let pin):
                let id = model.providers.model(pin.modelID, for: pin.provider)?.id ?? pin.modelID
                guard let entry = entries.first(where: { $0.provider == pin.provider && $0.option.id == id }),
                      placed.insert(entry.id).inserted else { continue }
                blocks[blocks.count - 1].entries.append(entry)
            }
        }
        // A model in use that the user's list leaves out.
        blocks.append(Block(id: "unlisted", title: Chrome.localized("Not in your list"), entries: entries.filter { !placed.contains($0.id) }))
        return blocks.filter { !$0.entries.isEmpty }
    }

    // MARK: - Keyboard

    private func move(by offset: Int, in entries: [ModelCatalog.Entry]) {
        let open = entries.filter { blocker($0.provider) == nil }
        guard !open.isEmpty else { return }
        let next = open.firstIndex { $0.id == highlightedID }.map { min(max(0, $0 + offset), open.count - 1) } ?? 0
        highlightedID = open[next].id
    }

    private func submit(_ entries: [ModelCatalog.Entry]) -> Bool {
        guard let entry = entries.first(where: { $0.id == highlightedID }), blocker(entry.provider) == nil else { return false }
        choose(entry)
        return true
    }
}

private struct ModelTeamListRow: View {
    let entry: ModelCatalog.Entry
    let isSelected: Bool
    let isHighlighted: Bool
    let blocker: String?
    let rowHeight: CGFloat
    let useAlone: (() -> Void)?
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        let source = ModelTeamList.source(of: entry.option, on: entry.provider)
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 10) {
                    ProviderIcon(provider: entry.provider, size: 14)
                        .frame(width: 16)
                    Text(verbatim: entry.option.shortName)
                        .font(.ui(size: 13, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                        .layoutPriority(1)
                    Text(verbatim: source)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.ui(.callout, weight: .semibold))
                            .foregroundStyle(Chrome.accent)
                    }
                }
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: rowHeight)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .disabled(blocker != nil)
            .accessibilityLabel(Text(verbatim: "\(entry.option.shortName), \(source)"))
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if let useAlone, blocker == nil, isHovering {
                Button(action: useAlone) {
                    Text("Use alone")
                }
                .chromePillButton(.compact)
                .help(Text("Switch to this model with sub-agents off."))
                .padding(.trailing, 5)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? Chrome.accent.opacity(0.14) : Chrome.overlay(isHighlighted ? 0.09 : (isHovering && blocker == nil ? 0.06 : 0)))
        }
        .opacity(blocker == nil ? 1 : 0.45)
        .onHover { isHovering = $0 }
        .help(Text(verbatim: blocker ?? ""))
        .accessibilityActions {
            if let useAlone, blocker == nil { Button("Use alone", action: useAlone) }
        }
    }
}

/// Arrow keys and Return for the list while the caret stays in its search field.
private struct ModelListKeyMonitor: NSViewRepresentable {
    var onMoveRow: (Int) -> Void
    var onSubmit: () -> Bool

    func makeNSView(context: Context) -> ModelListKeyMonitorHost {
        let view = ModelListKeyMonitorHost()
        view.onMoveRow = onMoveRow
        view.onSubmit = onSubmit
        return view
    }

    func updateNSView(_ nsView: ModelListKeyMonitorHost, context: Context) {
        nsView.onMoveRow = onMoveRow
        nsView.onSubmit = onSubmit
    }
}

private final class ModelListKeyMonitorHost: NSView {
    var onMoveRow: (Int) -> Void = { _ in }
    var onSubmit: () -> Bool = { false }
    private var monitor: Any?

    deinit { MainActor.assumeIsolated { removeMonitor() } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { removeMonitor() } else { installMonitor() }
    }

    private func installMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handle(event) else { return event }
            return nil
        }
    }

    private func removeMonitor() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, !isHiddenOrHasHiddenAncestor else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty else { return false }
        if let textView = window.firstResponder as? NSTextView, textView.hasMarkedText() {
            return false
        }
        switch event.keyCode {
        case 126: // Up arrow
            onMoveRow(-1)
            return true
        case 125: // Down arrow
            onMoveRow(1)
            return true
        case 36, 76: // Return, keypad Enter
            return onSubmit()
        default:
            return false
        }
    }
}
