import SwiftUI

/// Going into a sub-agent's own chat: an arrow walking through an open doorway. Drawn
/// rather than taken from SF Symbols, whose boxed diagonal arrow reads as the panel's
/// pop-out button.
struct EnterChatMark: View {
    var size: CGFloat = 12
    var lineWidth: CGFloat = 1.7

    var body: some View {
        EnterChatShape()
            .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct EnterChatShape: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        let corner = 0.24 * rect.width
        var path = Path()
        path.move(to: point(0.56, 0.06))
        path.addArc(tangent1End: point(0.96, 0.06), tangent2End: point(0.96, 0.5), radius: corner)
        path.addArc(tangent1End: point(0.96, 0.94), tangent2End: point(0.56, 0.94), radius: corner)
        path.addLine(to: point(0.56, 0.94))
        path.move(to: point(0.02, 0.5))
        path.addLine(to: point(0.63, 0.5))
        path.move(to: point(0.4, 0.27))
        path.addLine(to: point(0.63, 0.5))
        path.addLine(to: point(0.4, 0.73))
        return path
    }
}
