import SwiftUI

struct ModalActionButtonStyle: ButtonStyle {
    enum Role { case standard, primary, cancel, destructive }

    let role: Role
    var fillsWidth = true

    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, role: role, fillsWidth: fillsWidth)
    }

    private struct ButtonBody: View {
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.metrics) private var metrics
        @Environment(\.colorScheme) private var colorScheme
        let configuration: ButtonStyleConfiguration
        let role: Role
        let fillsWidth: Bool
        @State private var hovered = false

        var body: some View {
            let shape = Capsule(style: .continuous)
            configuration.label
                .font(.system(size: metrics.scaled(13.5), weight: role == .primary ? .semibold : .medium))
                .foregroundStyle(labelColor)
                .padding(.horizontal, metrics.spacing.lg)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
                .frame(height: CGFloat(34))
                .contentShape(shape)
                .background(shape.fill(fill))
                .overlay(shape.strokeBorder(borderColor, lineWidth: 0.75))
                .brightness(brightnessAdjust)
                .animation(.easeOut(duration: Theme.Duration.hover), value: hovered)
                .opacity(isEnabled ? 1 : 0.45)
                .onHover { hovered = $0 }
        }

        private var brightnessAdjust: Double {
            guard role == .primary || role == .destructive else { return 0 }
            if configuration.isPressed { return -0.08 }
            if hovered { return 0.06 }
            return 0
        }

        private var fill: Color {
            switch role {
            case .primary:
                return Color.accentColor
            case .destructive:
                return Theme.Colors.destructive
            case .standard:
                if configuration.isPressed {
                    return Color.primary.opacity(0.18)
                } else if hovered {
                    return Color.primary.opacity(0.13)
                } else {
                    return Color.primary.opacity(0.08)
                }
            case .cancel:
                if configuration.isPressed {
                    return Color.primary.opacity(0.14)
                } else if hovered {
                    return Color.primary.opacity(0.10)
                } else {
                    return Color.primary.opacity(0.06)
                }
            }
        }

        private var borderColor: Color {
            switch role {
            case .primary, .destructive:
                return Color.white.opacity(0.22)
            case .standard, .cancel:
                return colorScheme == .dark
                    ? Color.white.opacity(0.10)
                    : Color.black.opacity(0.07)
            }
        }

        private var labelColor: Color {
            switch role {
            case .primary, .destructive:
                return .white
            case .standard:
                return .primary
            case .cancel:
                return .primary.opacity(0.85)
            }
        }
    }
}

extension ButtonStyle where Self == ModalActionButtonStyle {
    static func modalAction(
        _ role: ModalActionButtonStyle.Role, fillsWidth: Bool = true
    ) -> ModalActionButtonStyle {
        ModalActionButtonStyle(role: role, fillsWidth: fillsWidth)
    }
}
