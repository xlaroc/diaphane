import SwiftUI

struct WidgetPlaceholder: View {
    @Environment(WidgetCoordinator.self) private var widgets
    @Environment(\.metrics) private var metrics
    let kind: LauncherWidget
    let status: WidgetStatus
    var help: String?

    var body: some View {
        let side = metrics.scaled(14)
        HStack(spacing: metrics.spacing.lg) {
            if status.icon == .play {
                SymbolImage(
                    name: "play.circle.fill", size: metrics.scaled(21), monochrome: true, fitsBounds: true
                )
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                Text(status.title)
                    .fontWeight(.regular)
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.trailing, status.icon == .corner ? side + metrics.spacing.xs : 0)
                Text(status.detail)
            }
            .font(metrics.typography.sectionHeader)
            .minimumScaleFactor(0.85)
            .allowsTightening(true)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) {
            if status.icon == .corner {
                IconTile(symbol: kind.symbol, tint: kind.tint)
                    .frame(width: side, height: side)
                    .offset(x: metrics.spacing.xs)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { widgets.activate(kind) }
        .accessibilityElement(children: .combine)
        .help(help ?? status.title + " · " + status.detail)
    }
}
