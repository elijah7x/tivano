import SwiftUI

/// A local comparison only. Moving the slider never changes the user's settings.
struct SubagentModesIntroCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.solidSurfaces) private var solid
    @State private var isExpanded = false
    @State private var isHovering = false
    @State private var mode = Mode.same

    private enum Mode: Int, CaseIterable {
        case same, combos, adaptive

        var title: String {
            switch self {
            case .same: Chrome.localized("Same model")
            case .combos: Chrome.localized("Model combos")
            case .adaptive: Chrome.localized("Adaptive roles")
            }
        }

        var explanation: String {
            switch self {
            case .same:
                Chrome.localized("The lead and sub-agents share the same model in parallel with zero setup, lowering sub-agent reasoning by one step by default to save quota.")
            case .combos:
                Chrome.localized("Pairs two different models—often across providers—so the lead plans and verifies while a second model handles execution.")
            case .adaptive:
                Chrome.localized("Assigns specialized models—often mixing multiple providers—to roles like exploration, coding, and review.")
            }
        }
    }

    private var title: String { Chrome.localized("How the three sub-agent modes differ") }
    private var motion: Animation? {
        reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86)
    }

    var body: some View {
        ChromeCard {
            header
            if isExpanded {
                VStack(alignment: .leading, spacing: 14) {
                    slider
                    comparison
                    Text(verbatim: mode.explanation)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, Chrome.contentHorizontalPadding)
                .padding(.bottom, 16)
                .transition(.opacity)
            }
        }
        .animation(motion, value: isExpanded)
        .animation(motion, value: mode)
    }

    private var header: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.ui(size: 14, weight: .medium))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 20, height: 20)
                Text(verbatim: title)
                    .font(.ui(.body, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(Chrome.chevronFont)
                    .foregroundStyle(Chrome.secondaryText)
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    .opacity(isExpanded && !isHovering ? 0 : 1)
            }
            .padding(.horizontal, Chrome.contentHorizontalPadding)
            .frame(height: 46)
            .background(Chrome.overlay(isHovering ? 0.04 : 0), in: RoundedRectangle(cornerRadius: Chrome.cardCornerRadius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityRepresentation {
            DisclosureGroup(isExpanded: $isExpanded) { EmptyView() } label: { Text(verbatim: title) }
        }
    }

    private var slider: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let step = proxy.size.width / 3
                let progress = step * CGFloat(mode.rawValue)
                ZStack(alignment: .leading) {
                    Capsule().fill(Chrome.overlay(0.1)).frame(width: step * 2, height: 3)
                    Capsule().fill(Chrome.blue).frame(width: progress, height: 3)
                    ForEach(Mode.allCases, id: \.self) { stop in
                        Circle()
                            .fill(stop.rawValue <= mode.rawValue ? Chrome.blue : Chrome.overlay(0.2))
                            .frame(width: 6, height: 6)
                            .offset(x: step * CGFloat(stop.rawValue) - 3)
                    }
                    Circle()
                        .fill(Chrome.blue)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 4))
                        .frame(width: 20, height: 20)
                        .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
                        .offset(x: progress - 10)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    guard step > 0 else { return }
                    let index = ((value.location.x - step / 2) / step).rounded()
                    if let next = Mode(rawValue: Int(min(2, max(0, index)))) {
                        mode = next
                    }
                })
            }
            .frame(height: 30)
            .accessibilityHidden(true)

            HStack(spacing: 0) {
                ForEach(Mode.allCases, id: \.self) { stop in
                    Button {
                        mode = stop
                    } label: {
                        Text(verbatim: stop.title)
                            .font(.ui(.body, weight: mode == stop ? .semibold : .medium))
                            .foregroundStyle(mode == stop ? Chrome.primaryText : Chrome.secondaryText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(mode == stop ? .isSelected : [])
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: mode.title))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: mode = Mode(rawValue: mode.rawValue + 1) ?? mode
            case .decrement: mode = Mode(rawValue: mode.rawValue - 1) ?? mode
            @unknown default: break
            }
        }
    }

    private var comparison: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 20) {
                stage
                    .frame(minWidth: 260, maxWidth: 300)
                    .layoutPriority(1)
                meters.frame(minWidth: 100, maxWidth: .infinity)
            }
            VStack(spacing: 16) {
                stage.frame(maxWidth: 300)
                meters
            }
        }
        .padding(14)
        .background(Chrome.overlay(solid == nil ? 0.025 : 0.035), in: RoundedRectangle(cornerRadius: 14))
    }

    private var meters: some View {
        VStack(spacing: 10) {
            meter(Chrome.localized("Ease of setup"), levels: [5, 3, 2])
            meter(Chrome.localized("Lead quota savings"), levels: [2, 5, 4])
            meter(Chrome.localized("Multi-model strengths"), levels: [1, 3, 5])
            meter(Chrome.localized("Output consistency"), levels: [5, 4, 2])
        }
    }

    private func meter(_ label: String, levels: [Int]) -> some View {
        let level = levels[mode.rawValue]
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: label)
                .font(.ui(size: 12, weight: .medium))
                .foregroundStyle(Chrome.primaryText)
                .lineLimit(1)
            HStack(spacing: 3) {
                ForEach(0..<5) { index in
                    Capsule()
                        .fill(index < level ? Chrome.blue : Chrome.overlay(0.09))
                        .frame(height: 5)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22).delay(Double(index) * 0.04), value: level)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: "\(level)/5"))
    }

    private var stage: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let leadX = width * 0.14
            let childX = width * 0.44
            let midY = proxy.size.height / 2
            let bendX = (leadX + childX) / 2

            Path { path in
                for row in -1...1 {
                    let y = midY + CGFloat(row) * 44
                    path.move(to: CGPoint(x: leadX, y: midY))
                    path.addCurve(to: CGPoint(x: childX, y: y),
                                  control1: CGPoint(x: bendX, y: midY),
                                  control2: CGPoint(x: bendX, y: y))
                }
            }
            .stroke(Chrome.overlay(0.14), lineWidth: 1)

            RoundedRectangle(cornerRadius: 17)
                .fill(mode == .same ? Ink.blue.gradient : Ink.slate.gradient)
                .frame(width: 58, height: 58)
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .stroke(.white.opacity(mode == .same ? 0 : 0.6), lineWidth: 1.3)
                        .padding(13)
                }
                .shadow(color: (mode == .same ? Ink.blue.end : Ink.slate.end).opacity(0.22), radius: 6, y: 4)
                .position(x: leadX, y: midY)

            VStack(spacing: 1) {
                Text(verbatim: "Opus")
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                Text(verbatim: Chrome.localized("Lead model"))
                    .font(.ui(size: 10))
            }
            .position(x: leadX, y: midY + 49)

            ForEach(0..<3) { row in
                let y = midY + CGFloat(row - 1) * 44
                child(row)
                    .position(x: childX, y: y)
                if mode != .combos {
                    VStack(alignment: .leading, spacing: 1) {
                        if mode == .same {
                            Text(verbatim: "Opus")
                                .font(.ui(size: 11.5, weight: .medium))
                                .foregroundStyle(Chrome.primaryText)
                        } else {
                            Text(verbatim: roleTitle(row))
                                .font(.ui(size: 11.5, weight: .semibold))
                                .foregroundStyle(Chrome.primaryText)
                            Text(verbatim: roleModel(row))
                                .font(.ui(size: 10.5))
                        }
                    }
                    .frame(width: max(0, width - childX - 28), alignment: .leading)
                    .position(x: (width + childX + 28) / 2, y: y)
                    .transition(.opacity)
                }
            }
            if mode == .combos {
                HStack(spacing: 7) {
                    Path { path in
                        path.move(to: .zero)
                        path.addQuadCurve(to: CGPoint(x: 5, y: 5), control: CGPoint(x: 5, y: 0))
                        path.addLine(to: CGPoint(x: 5, y: 101))
                        path.addQuadCurve(to: CGPoint(x: 0, y: 106), control: CGPoint(x: 5, y: 106))
                    }
                    .stroke(Chrome.overlay(0.24), lineWidth: 1)
                    .frame(width: 5, height: 106)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Gemini Flash")
                            .font(.ui(size: 11.5, weight: .semibold))
                            .foregroundStyle(Chrome.primaryText)
                        Text(verbatim: Chrome.localized("1 lead + 1 executor"))
                            .font(.ui(size: 10.5))
                    }
                }
                .frame(width: max(0, width - childX - 24), alignment: .leading)
                .position(x: (width + childX + 24) / 2, y: midY)
                .transition(.opacity)
            }
        }
        .frame(height: 146)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .foregroundStyle(Chrome.secondaryText)
        .accessibilityElement(children: .combine)
    }

    private func roleTitle(_ row: Int) -> String {
        switch row {
        case 0: Chrome.localized("Explore")
        case 1: Chrome.localized("Implement")
        default: Chrome.localized("Review")
        }
    }

    private func roleModel(_ row: Int) -> String {
        switch row {
        case 0: "Gemini Flash"
        case 1: "Sonnet"
        default: "Codex"
        }
    }

    private func child(_ row: Int) -> some View {
        let adaptive = mode == .adaptive
        let ink: Ink = switch mode {
        case .same: .blue
        case .combos: .teal
        case .adaptive: [Ink.sky, Ink.coral, Ink.violet][row]
        }
        let size: CGFloat = adaptive && row == 2 ? 27 : 32
        let radius: CGFloat = adaptive ? [16, 5, 8][row] : 10
        let opposite: CGFloat = adaptive && row == 1 ? 16 : radius
        return UnevenRoundedRectangle(
            topLeadingRadius: radius, bottomLeadingRadius: opposite,
            bottomTrailingRadius: radius, topTrailingRadius: opposite
        )
        .fill(ink.gradient)
        .frame(width: size, height: size)
        .rotationEffect(.degrees(adaptive && row == 2 ? 45 : 0))
        .shadow(color: ink.end.opacity(0.22), radius: 4, y: 3)
    }

    private struct Ink {
        let start: Color
        let end: Color

        var gradient: LinearGradient {
            LinearGradient(colors: [start, end], startPoint: .topLeading, endPoint: .bottomTrailing)
        }

        static let blue = Ink(start: Color(red: 0.38, green: 0.72, blue: 1), end: Color(red: 0.08, green: 0.45, blue: 0.93))
        static let slate = Ink(start: Color(red: 0.41, green: 0.49, blue: 0.64), end: Color(red: 0.16, green: 0.24, blue: 0.39))
        static let teal = Ink(start: Color(red: 0.45, green: 0.86, blue: 0.77), end: Color(red: 0.11, green: 0.62, blue: 0.54))
        static let sky = Ink(start: Color(red: 0.56, green: 0.81, blue: 1), end: Color(red: 0.23, green: 0.56, blue: 0.95))
        static let coral = Ink(start: Color(red: 1, green: 0.73, blue: 0.58), end: Color(red: 0.91, green: 0.44, blue: 0.29))
        static let violet = Ink(start: Color(red: 0.78, green: 0.73, blue: 1), end: Color(red: 0.52, green: 0.4, blue: 0.93))
    }
}
