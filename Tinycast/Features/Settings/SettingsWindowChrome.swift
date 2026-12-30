import AppKit

/// Preference-style top toolbar (like Finder Settings) backed by `SettingsSection`.
@MainActor
final class SettingsWindowChrome: NSObject, WindowChrome, NSToolbarDelegate {
    private unowned let navigation: SettingsNavigationState

    init(navigation: SettingsNavigationState) {
        self.navigation = navigation
    }

    func install(in window: NSWindow) {
        window.styleMask.remove(.fullSizeContentView)
        window.titleVisibility = .visible
        window.toolbarStyle = .preference
        window.titlebarSeparatorStyle = .automatic
        window.titlebarAppearsTransparent = false
        window.isMovableByWindowBackground = false

        let toolbar = NSToolbar(identifier: "SettingsPreferenceToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.selectedItemIdentifier = Self.identifier(for: navigation.activeSection)
        window.toolbar = toolbar

        navigation.onSectionSync = { [weak toolbar] section in
            toolbar?.selectedItemIdentifier = Self.identifier(for: section)
        }
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsSection.allCases.map(Self.identifier(for:))
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsSection.allCases.map(Self.identifier(for:))
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsSection.allCases.map(Self.identifier(for:))
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let section = Self.section(for: itemIdentifier) else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = section.title
        item.image = NSImage(
            systemSymbolName: section.systemImage,
            accessibilityDescription: section.title)
        item.target = self
        item.action = #selector(selectSection(_:))
        return item
    }

    @objc private func selectSection(_ sender: NSToolbarItem) {
        guard let section = Self.section(for: sender.itemIdentifier) else { return }
        navigation.openSectionFromToolbar(section)
    }

    private static func identifier(for section: SettingsSection) -> NSToolbarItem.Identifier {
        let raw: String
        switch section {
        case .general: raw = "settings.section.general"
        case .launchpad: raw = "settings.section.launchpad"
        case .launcher: raw = "settings.section.launcher"
        case .features: raw = "settings.section.features"
        case .advanced: raw = "settings.section.advanced"
        }
        return NSToolbarItem.Identifier(raw)
    }

    private static func section(for identifier: NSToolbarItem.Identifier) -> SettingsSection? {
        SettingsSection.allCases.first { Self.identifier(for: $0) == identifier }
    }
}
