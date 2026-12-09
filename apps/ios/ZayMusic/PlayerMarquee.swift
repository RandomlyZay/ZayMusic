import SwiftUI

struct PlayerMarquee: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    let value: String
    let font: Font

    var body: some View {
        Group {
            if reduceMotion || typeSize.isAccessibilitySize {
                Text(value)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(value)
                    .lineLimit(1)
                    .hidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay {
                        GeometryReader { proxy in
                            ScrollingPlayerText(value: value, availableWidth: proxy.size.width)
                                .id(value)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(value))
            }
        }
        .font(font)
    }
}

private struct ScrollingPlayerText: View {
    let value: String
    let availableWidth: CGFloat
    @State private var textWidth: CGFloat = 0
    @State private var start = Date()

    private let gap: CGFloat = 28

    var body: some View {
        let overflows = textWidth > availableWidth
        TimelineView(.animation(paused: !overflows)) { context in
            HStack(spacing: gap) {
                text.onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { textWidth = $0 }
                if overflows { text }
            }
            .offset(x: overflows ? offset(at: context.date) : 0)
        }
        .frame(width: availableWidth, alignment: .leading)
        .clipped()
        .accessibilityHidden(true)
        .onChange(of: overflows) { _, _ in start = .now }
    }

    private var text: some View {
        Text(value).lineLimit(1).fixedSize(horizontal: true, vertical: true)
    }

    private func offset(at date: Date) -> CGFloat {
        let distance = textWidth + gap
        let pointsPerSecond = 30.0
        let delay = 1.5
        let cycle = delay + distance / pointsPerSecond
        let elapsed = max(0, date.timeIntervalSince(start)).truncatingRemainder(dividingBy: cycle)
        return -max(0, elapsed - delay) * pointsPerSecond
    }
}
