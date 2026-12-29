import Observation

/// Not on `AppCore`: one window's session, released in `windowWillClose` so history never survives.
@MainActor
@Observable
final class SettingsNavigationState {
    private var history: SettingsHistory
    private var requests = 0
    var importReport: BackupReport?
    /// Non-nil when browsing a section's System Preferences icon grid.
    var browsedSection: SettingsSection?

    @ObservationIgnored
    var onSectionSync: ((SettingsSection) -> Void)?

    func finishedImport(_ report: BackupReport) {
        importReport = report
        guard tab == .backup else { return }
        select(.backup, revealing: .section(.backupReport))
    }

    init(tab: SettingsTab) {
        history = SettingsHistory(current: tab)
    }

    var tab: SettingsTab { history.current }
    var section: SettingsSection { SettingsSection.containing(tab) }
    var activeSection: SettingsSection { browsedSection ?? section }
    var canGoBack: Bool { history.canGoBack }
    var canGoForward: Bool { history.canGoForward }

    /// Set by a search result, consumed by the pane that scrolls to it.
    private(set) var scrollRequest: SettingsScrollRequest?
    /// The section lit right now. One source for the whole window, so a pane swap can't lose it.
    private(set) var flashing: SettingsTarget?

    func select(_ tab: SettingsTab, revealing target: SettingsTarget? = nil) {
        browsedSection = nil
        history.select(tab)
        onSectionSync?(activeSection)
        flashing = nil
        guard let target else { return }
        requests += 1
        scrollRequest = SettingsScrollRequest(target: target, token: requests)
    }

    func openSectionFromToolbar(_ targetSection: SettingsSection) {
        flashing = nil
        if targetSection.tabs.count <= 3 {
            browsedSection = nil
            if section != targetSection, let first = targetSection.tabs.first {
                history.select(first)
            }
        } else {
            browsedSection = targetSection
        }
        onSectionSync?(activeSection)
    }

    func showSectionGrid(_ targetSection: SettingsSection? = nil) {
        flashing = nil
        browsedSection = targetSection ?? section
        onSectionSync?(activeSection)
    }

    func beginFlash(_ target: SettingsTarget) {
        flashing = target
    }

    func endFlash(_ target: SettingsTarget) {
        guard flashing == target else { return }
        flashing = nil
    }

    func clear(_ request: SettingsScrollRequest) {
        guard scrollRequest == request else { return }
        scrollRequest = nil
    }

    func goBack() {
        browsedSection = nil
        history.goBack()
        onSectionSync?(activeSection)
    }

    func goForward() {
        browsedSection = nil
        history.goForward()
        onSectionSync?(activeSection)
    }
}
