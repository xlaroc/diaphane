import AppKit
import SwiftUI

struct AboutView: View {
    @Environment(MainAppLink.self) private var mainApp

    private static var versionNumber: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
    }

    private static let iconSize: CGFloat = 80

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    hero
                        .frame(maxWidth: .infinity)
                        .padding(.top, Theme.Spacing.xs)
                        .padding(.bottom, Theme.Spacing.sm)
                        .listRowBackground(Color.clear)
                }

                infoSection
                    .settingsAnchor(.aboutAbout)

                updatesSection
            }
            .formStyle(.grouped)
            .settingsScrollTarget(.about)

            footer
                .padding(.bottom, Theme.Spacing.lg)
        }
    }

    private var hero: some View {
        VStack(spacing: Theme.Spacing.md) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: Self.iconSize, height: Self.iconSize)
                .shadow(color: .black.opacity(0.3), radius: 10, y: 5)

            VStack(spacing: Theme.Spacing.xs) {
                Text(Bundle.main.appDisplayName)
                    .font(.title.weight(.bold))
                Text("A tinycast fork focusing on stripping down UI and adding Spotlight-inspired animations")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
            }
        }
    }

    private var infoSection: some View {
        Section {
            LabeledContent("Name") {
                Text(Bundle.main.appDisplayName)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Version") {
                Text(Self.versionNumber)
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent("Website") {
                Text("—")
                    .foregroundStyle(.tertiary)
            }
            GitHubLinkRow()
                .settingsAnchor(.aboutLinks)
        }
    }

    private var updatesSection: some View {
        let updates = mainApp.status.updates
        return Section {
            HStack(spacing: Theme.Spacing.lg) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 20, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    Text("Updates")
                        .font(.body)
                    updateStatus(updates)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Spacing.lg)
                Button("Check Now") { mainApp.send(.checkForUpdates) }
                    .disabled(updates.isChecking)
            }
            .padding(.vertical, Theme.Spacing.xxs)
        } header: {
            Text("Software")
        }
    }

    private func updateStatus(_ updates: MainAppStatus.Updates) -> Text {
        guard updates.updatesItself else {
            return Text("This is a local build — rebuild it to move it forward.")
        }
        if updates.isChecking {
            return Text("Checking for updates…")
        }
        if let version = updates.availableVersion {
            return Text("Version \(version) is available")
        }
        guard let lastCheckedAt = updates.lastCheckedAt else {
            return Text("Not checked yet")
        }
        return Text("Last checked \(.currentDate, format: Self.elapsed(since: lastCheckedAt))")
    }

    private static func elapsed(since date: Date) -> SystemFormatStyle.DateReference {
        .reference(to: date, allowedFields: [.day, .hour, .minute], maxFieldCount: 1)
    }

    private var footer: some View {
        Text("© cabbageified • forked from [abue-ammar/tinycast](https://github.com/abue-ammar/tinycast)")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .tint(.secondary)
    }
}

private struct GitHubLinkRow: View {
    private static let url = URL(string: "https://github.com/cabbageified/diaphane")!
    @State private var hovered = false

    var body: some View {
        Button {
            NSWorkspace.shared.open(Self.url)
        } label: {
            LabeledContent("GitHub") {
                HStack(spacing: Theme.Spacing.sm) {
                    Text("github.com/cabbageified/diaphane")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(hovered ? .secondary : .tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
