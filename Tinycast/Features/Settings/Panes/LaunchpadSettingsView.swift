import SwiftUI

struct LaunchpadSettingsView: View {
    @Environment(AppSettings.self) private var settings

    private static let columnChoices = [4, 5, 6, 7, 8]
    private static let rowChoices = [3, 4, 5, 6]

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                Picker(selection: $settings.launchpadColumns) {
                    ForEach(Self.columnChoices, id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                } label: {
                    SettingsRowTitle(.launchpadGrid, "Columns")
                }

                Picker(selection: $settings.launchpadRows) {
                    ForEach(Self.rowChoices, id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                } label: {
                    SettingsRowTitle(.launchpadGrid, "Rows")
                }
                .disabled(settings.launchpadScrollDirection == .vertical)

                Picker(selection: $settings.launchpadSortOrder) {
                    ForEach(LaunchpadSortOrder.allCases) { order in
                        Text(order.title).tag(order)
                    }
                } label: {
                    SettingsRowTitle(.launchpadGrid, "Order")
                }

                Picker(selection: $settings.launchpadScrollDirection) {
                    ForEach(LaunchpadScrollDirection.allCases) { direction in
                        Text(direction.title).tag(direction)
                    }
                } label: {
                    SettingsRowTitle(.launchpadGrid, "Scroll direction")
                }

                Picker(selection: $settings.launchpadBackdropStyle) {
                    ForEach(LaunchpadBackdropStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                } label: {
                    SettingsRowTitle(.launchpadGrid, "Backdrop")
                }
            } header: {
                SettingsSectionHeader(.launchpadGrid)
            } footer: {
                if settings.launchpadScrollDirection == .vertical {
                    Text("Scrolls vertically in \(settings.launchpadColumns) columns.")
                } else {
                    Text("\(settings.launchpadColumns * settings.launchpadRows) icons per page.")
                }
            }

            Section {
                Toggle(isOn: $settings.launchpadTrackpadPinchEnabled) {
                    SettingsRowTitle(.launchpadNavigation, "Open with trackpad pinch")
                    Text("Pinch with your thumb and three fingers to open Launchpad, and spread to close it.")
                }
            } header: {
                SettingsSectionHeader(.launchpadNavigation)
            } footer: {
                Text("If macOS also triggers its built-in gesture, turn off Launchpad in System Settings › Trackpad › More Gestures.")
            }

            Section {
                Picker(selection: $settings.launchpadHotCorner) {
                    ForEach(LaunchpadHotCorner.allCases) { corner in
                        Text(corner.title).tag(corner)
                    }
                } label: {
                    SettingsRowTitle(.launchpadHotCorner, "Hot corner")
                    Text("Move the cursor into the selected screen corner to toggle Launchpad.")
                }

                Toggle(isOn: $settings.launchpadHotCornerRequiresOption) {
                    SettingsRowTitle(.launchpadHotCorner, "Require Option (⌥)")
                    Text("Hold Option while moving the cursor into the selected corner.")
                }
                .disabled(settings.launchpadHotCorner == .none)
            } header: {
                SettingsSectionHeader(.launchpadHotCorner)
            }
        }
        .formStyle(.grouped)
        .settingsScrollTarget(.launchpad)
    }
}
