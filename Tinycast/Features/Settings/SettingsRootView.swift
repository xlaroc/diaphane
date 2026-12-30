import SwiftUI

struct SettingsRootView: View {
    @Environment(SettingsNavigationState.self) private var navigation
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool

    private var results: [SettingsSearchEntry] { SettingsSearchCatalog.results(for: query) }

    var body: some View {
        VStack(spacing: 0) {
            if searching {
                searchBar
                Divider()
            } else if navigation.browsedSection == nil {
                paneHeader
                Divider()
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(String(localized: "diaphane Settings"))
        .onChange(of: navigation.activeSection) { _, section in
            navigation.onSectionSync?(section)
        }
        .onExitCommand {
            if searching || !query.isEmpty {
                closeSearch()
            } else if navigation.browsedSection == nil, navigation.section.tabs.count > 3 {
                navigation.showSectionGrid()
            }
        }
        .background(searchShortcut)
    }

    private var searchBar: some View {
        HStack(spacing: Theme.Spacing.sm) {
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search settings…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit {
                        if let first = results.first {
                            openResult(first)
                        }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(Theme.Colors.controlSurface)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
            )

            Button("Done") {
                closeSearch()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.sm)
    }

    private var paneHeader: some View {
        HStack(spacing: Theme.Spacing.md) {
            if navigation.section.tabs.count == 1 {
                HStack(spacing: Theme.Spacing.xs) {
                    SettingsTabIcon(tab: navigation.tab, size: 18)
                    Text(navigation.tab.title)
                        .font(.headline)
                }

                Spacer()

                searchButton
            } else if navigation.section.tabs.count <= 3 {
                Spacer()
                Picker("", selection: Binding(
                    get: { navigation.tab },
                    set: { navigation.select($0) }
                )) {
                    ForEach(navigation.section.tabs) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                Spacer()
            } else {
                Button {
                    navigation.showSectionGrid()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.backward")
                            .font(.system(size: 11, weight: .semibold))
                        Text(navigation.section.title)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                HStack(spacing: Theme.Spacing.xs) {
                    SettingsTabIcon(tab: navigation.tab, size: 18)
                    Text(navigation.tab.title)
                        .font(.headline)
                }

                Spacer()

                searchButton
            }
        }
        .overlay(alignment: .trailing) {
            if (2...3).contains(navigation.section.tabs.count) {
                searchButton
                    .padding(.trailing, Theme.Spacing.lg)
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.sm)
    }

    private var searchButton: some View {
        Button {
            openSearch()
        } label: {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .help("Search Settings (⌘F)")
    }

    @ViewBuilder private var content: some View {
        if searching {
            searchView
        } else if let section = navigation.browsedSection {
            sectionGridView(section)
                .overlay(alignment: .topTrailing) {
                    searchButton
                        .padding(.top, 10)
                        .padding(.trailing, 14)
                }
        } else {
            SettingsDetailView()
        }
    }

    private func sectionGridView(_ section: SettingsSection) -> some View {
        ScrollView {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4),
                spacing: 18
            ) {
                ForEach(section.tabs) { tab in
                    PreferenceGridTile(tab: tab) {
                        navigation.select(tab)
                    }
                }
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var searchView: some View {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView(
                "Search Settings",
                systemImage: "magnifyingglass",
                description: Text("Search for panes, toggles, and shortcuts."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if results.isEmpty {
            ContentUnavailableView.search(text: query)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(results) { entry in
                SearchResultRow(entry: entry) {
                    openResult(entry)
                }
            }
            .listStyle(.inset)
        }
    }

    private func openSearch() {
        searching = true
        searchFocused = true
    }

    private func closeSearch() {
        query = ""
        searching = false
    }

    private func openResult(_ entry: SettingsSearchEntry) {
        query = ""
        searching = false
        navigation.select(entry.tab, revealing: entry.target)
    }

    private var searchShortcut: some View {
        Button("Search Settings") {
            openSearch()
        }
        .keyboardShortcut("f", modifiers: .command)
        .buttonStyle(.plain)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }
}

private struct SearchResultRow: View {
    let entry: SettingsSearchEntry
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.md) {
                SettingsTabIcon(tab: entry.tab, size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .foregroundStyle(.primary)
                    Text(entry.breadcrumb)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovered ? Theme.Colors.controlSurface : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct PreferenceGridTile: View {
    let tab: SettingsTab
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                SettingsTabIcon(tab: tab, size: 42)
                Text(tab.title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 88, alignment: .top)
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(hovered ? Theme.Colors.controlSurface : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
