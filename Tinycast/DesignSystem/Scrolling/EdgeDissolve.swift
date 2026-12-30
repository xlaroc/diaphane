import SwiftUI

/// Scroll-driven edge mask for a list underlapping the palette's floating bars. See `docs/ui.md`.
struct EdgeDissolveMask: ViewModifier {
    /// Band lengths: the bar's height plus its overshoot into the list — 32px top, 28px bottom.
    private var topFade: CGFloat {
        metrics.size.headerHeight + metrics.size.headerPadding + metrics.scaled(32)
    }
    private var bottomFade: CGFloat { metrics.size.bottomBarHeight + metrics.scaled(28) }
    private static let topMinAlpha: CGFloat = 0.15
    private static let bottomMinAlpha: CGFloat = 0.25
    @Environment(\.metrics) private var metrics

    /// How much content is hidden beyond each edge, 0 when the list rests against it.
    @State private var topDistance: CGFloat = 0
    @State private var bottomDistance: CGFloat = 0
    @State private var canScroll = false

    private struct ScrollState: Equatable {
        var top: CGFloat
        var bottom: CGFloat
        var canScroll: Bool
    }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: ScrollState.self) { geo in
                let visible =
                    geo.containerSize.height - geo.contentInsets.top
                    - geo.contentInsets.bottom
                return ScrollState(
                    top: geo.contentOffset.y + geo.contentInsets.top,
                    bottom: geo.contentSize.height + geo.contentInsets.bottom
                        - geo.containerSize.height - geo.contentOffset.y,
                    canScroll: geo.contentSize.height > visible
                )
            } action: { _, new in
                topDistance = max(0, new.top)
                bottomDistance = max(0, new.bottom)
                canScroll = new.canScroll
            }
            .mask(
                // Must span the scroll view's *full* frame — the bars' safe-area insets would otherwise shift the gradient inward, clipping the underlap regions to black.
                GeometryReader { geo in
                    LinearGradient(
                        stops: stops(height: geo.size.height),
                        startPoint: .top, endPoint: .bottom
                    )
                }
                .ignoresSafeArea()
            )
    }

    private func stops(height: CGFloat) -> [Gradient.Stop] {
        guard canScroll, height > 0 else { return [.init(color: .black, location: 0)] }
        let topAlpha = 1 - (1 - Self.topMinAlpha) * min(topDistance / topFade, 1)
        let bottomAlpha = 1 - (1 - Self.bottomMinAlpha) * min(bottomDistance / bottomFade, 1)
        let h = max(height, 1)
        let t1 = min(max((topFade / 2) / h, 0), 1)
        let t2 = min(max(topFade / h, t1), 1)
        let b2 = min(max(1.0 - (bottomFade / h), t2), 1)
        let b1 = min(max(1.0 - (bottomFade / 2) / h, b2), 1)
        return [
            .init(color: .black.opacity(0), location: 0),
            .init(color: .black.opacity(topAlpha), location: t1),
            .init(color: .black, location: t2),
            .init(color: .black, location: b2),
            .init(color: .black.opacity(bottomAlpha), location: b1),
            .init(color: .black.opacity(0), location: 1)
        ]
    }
}

extension View {
    /// Attach to a `ScrollView` that underlaps the palette's floating bars (before `thinScrollbar`, so the scrollbar overlay stays unmasked).
    func edgeDissolve() -> some View {
        modifier(EdgeDissolveMask())
    }
}
