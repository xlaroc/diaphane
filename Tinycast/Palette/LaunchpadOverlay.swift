import AppKit
import CoreGraphics
import CoreImage
import SwiftUI

enum LaunchpadItem: Codable, Identifiable, Equatable, Sendable {
    case app(key: String)
    case folder(LaunchpadFolder)

    var id: String {
        switch self {
        case .app(let key): "app:\(key)"
        case .folder(let folder): "folder:\(folder.id.uuidString)"
        }
    }
}

struct LaunchpadFolder: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var appKeys: [String]
}

private struct LaunchpadLayout: Codable, Sendable {
    var items: [LaunchpadItem]
}

enum LaunchpadGridEntry: Identifiable, Equatable {
    case app(AppEntry)
    case folder(id: UUID, name: String, apps: [AppEntry])

    var id: String {
        switch self {
        case .app(let app): "app:\(app.url.path)"
        case .folder(let id, _, _): "folder:\(id.uuidString)"
        }
    }
}

struct LaunchpadActiveDrag {
    var entry: LaunchpadGridEntry
    var fromFolderID: UUID?
    var location: CGPoint
    var grabOffset: CGSize
    var mergeTargetID: String?
    var dwellTargetID: String?
    var dwellStart: TimeInterval = 0
    var reorderTargetID: String?
    var reorderStart: TimeInterval = 0
    var lastReorderTime: TimeInterval = 0
    var edgeDirection: Int = 0
    var edgeHoldStart: TimeInterval = 0
    var isSettling: Bool = false
}

private struct LaunchpadFramePreferenceKey: PreferenceKey {
    nonisolated static let defaultValue: [String: CGRect] = [:]
    nonisolated static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, rhs in rhs })
    }
}

@MainActor
final class LaunchpadLayoutStore {
    private static let storageKey = "launchpadCustomLayoutV1"
    private(set) var items: [LaunchpadItem] = []
    private var loaded = false

    func ensureLoaded(appIndex: AppIndex) {
        if !loaded {
            loaded = true
            if let data = UserDefaults.standard.data(forKey: Self.storageKey),
                let decoded = try? JSONDecoder().decode(LaunchpadLayout.self, from: data)
            {
                items = decoded.items
            } else {
                items = sortedApps(in: appIndex).map { .app(key: $0.url.path) }
            }
        }
        reconcile(appIndex: appIndex)
    }

    func seedAlphabetical(appIndex: AppIndex) {
        loaded = true
        items = sortedApps(in: appIndex).map { .app(key: $0.url.path) }
        save()
    }

    func sortedApps(in appIndex: AppIndex) -> [AppEntry] {
        appIndex.apps
            .filter { $0.kind == .application && $0.isPrimaryInstallation }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func entries(appIndex: AppIndex, query: String, sortOrder: LaunchpadSortOrder) -> [LaunchpadGridEntry] {
        let allApps = sortedApps(in: appIndex)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let needle = trimmed.lowercased()
            return allApps
                .filter { entry in
                    entry.name.lowercased().contains(needle)
                        || entry.keywords.contains { $0.lowercased().contains(needle) }
                }
                .map { .app($0) }
        }

        if sortOrder == .alphabetical {
            return allApps.map { .app($0) }
        }

        ensureLoaded(appIndex: appIndex)
        let byKey = Dictionary(uniqueKeysWithValues: allApps.map { ($0.url.path, $0) })
        var result: [LaunchpadGridEntry] = []
        result.reserveCapacity(items.count)
        for item in items {
            switch item {
            case .app(let key):
                if let app = byKey[key] {
                    result.append(.app(app))
                }
            case .folder(let folder):
                let apps = folder.appKeys.compactMap { byKey[$0] }
                if apps.count >= 2 {
                    result.append(.folder(id: folder.id, name: folder.name, apps: apps))
                } else if let only = apps.first {
                    result.append(.app(only))
                }
            }
        }
        return result
    }

    func moveTopLevelItem(id sourceID: String, toIndex targetIndex: Int) {
        guard let from = items.firstIndex(where: { $0.id == sourceID }) else { return }
        let clampedTarget = min(max(targetIndex, 0), items.count - 1)
        guard from != clampedTarget else { return }
        let item = items.remove(at: from)
        items.insert(item, at: clampedTarget)
        save()
    }

    @discardableResult
    func mergeApp(key appKey: String, onto targetID: String) -> UUID? {
        guard let sourceIdx = items.firstIndex(where: { $0.id == "app:\(appKey)" }),
            sourceIdx < items.count,
            let targetIdx = items.firstIndex(where: { $0.id == targetID }),
            sourceIdx != targetIdx
        else { return nil }

        switch items[targetIdx] {
        case .app(let targetKey):
            let folderID = UUID()
            let folder = LaunchpadFolder(id: folderID, name: "Folder", appKeys: [targetKey, appKey])
            items[targetIdx] = .folder(folder)
            items.remove(at: sourceIdx)
            save()
            return folderID
        case .folder(var folder):
            if !folder.appKeys.contains(appKey) {
                folder.appKeys.append(appKey)
            }
            items[targetIdx] = .folder(folder)
            items.remove(at: sourceIdx)
            save()
            return folder.id
        }
    }

    func renameFolder(id: UUID, name: String) {
        guard let idx = items.firstIndex(where: { $0.id == "folder:\(id.uuidString)" }),
            case .folder(var folder) = items[idx]
        else { return }
        folder.name = name
        items[idx] = .folder(folder)
        save()
    }

    func moveAppInsideFolder(folderID: UUID, appKey: String, toIndex targetIndex: Int) {
        guard let idx = items.firstIndex(where: { $0.id == "folder:\(folderID.uuidString)" }),
            case .folder(var folder) = items[idx],
            let from = folder.appKeys.firstIndex(of: appKey)
        else { return }
        let clamped = min(max(targetIndex, 0), folder.appKeys.count - 1)
        guard from != clamped else { return }
        let moved = folder.appKeys.remove(at: from)
        folder.appKeys.insert(moved, at: clamped)
        items[idx] = .folder(folder)
        save()
    }

    /// Removes an app from a folder, auto-dissolving the folder in place if only 1 app remains,
    /// and inserts the extracted app into the top-level grid.
    func extractAppFromFolder(folderID: UUID, appKey: String, insertNearFolder: Bool = true) {
        guard let folderIdx = items.firstIndex(where: { $0.id == "folder:\(folderID.uuidString)" }),
            case .folder(var folder) = items[folderIdx],
            let keyIdx = folder.appKeys.firstIndex(of: appKey)
        else { return }
        folder.appKeys.remove(at: keyIdx)
        items[folderIdx] = .folder(folder)
        normalizeFolder(at: folderIdx)

        let insertIdx = min(insertIdxAfterNormalize(base: folderIdx, in: items, insertAfter: insertNearFolder), items.count)
        items.insert(.app(key: appKey), at: insertIdx)
        save()
    }

    private func insertIdxAfterNormalize(base: Int, in items: [LaunchpadItem], insertAfter: Bool) -> Int {
        guard insertAfter else { return base }
        return min(base + 1, items.count)
    }

    private func normalizeFolder(at index: Int) {
        guard index >= 0, index < items.count, case .folder(let folder) = items[index] else { return }
        if folder.appKeys.count == 1 {
            items[index] = .app(key: folder.appKeys[0])
        } else if folder.appKeys.isEmpty {
            items.remove(at: index)
        }
    }

    private func reconcile(appIndex: AppIndex) {
        let allApps = sortedApps(in: appIndex)
        let validKeys = Set(allApps.map { $0.url.path })
        var seen = Set<String>()
        var next: [LaunchpadItem] = []
        var changed = false

        for item in items {
            switch item {
            case .app(let key):
                if validKeys.contains(key), seen.insert(key).inserted {
                    next.append(.app(key: key))
                } else {
                    changed = true
                }
            case .folder(var folder):
                let filtered = folder.appKeys.filter { validKeys.contains($0) && seen.insert($0).inserted }
                if filtered.count != folder.appKeys.count { changed = true }
                folder.appKeys = filtered
                if folder.appKeys.count >= 2 {
                    next.append(.folder(folder))
                } else if let lone = folder.appKeys.first {
                    next.append(.app(key: lone))
                    changed = true
                } else {
                    changed = true
                }
            }
        }

        for app in allApps where !seen.contains(app.url.path) {
            next.append(.app(key: app.url.path))
            changed = true
        }

        if changed {
            items = next
            save()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(LaunchpadLayout(items: items)) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

@MainActor
@Observable
final class LaunchpadState {
    var currentPage = 0
    var iconsRevealed = false
    var backdropOpacity: Double = 0
    /// Non-nil during open timeline (0 = closed, 1 = open).
    var gestureProgress: Double? = nil
    /// Non-nil during interactive trackpad close (0 = open, 1 = closed).
    var closeProgress: Double? = nil
    var isScrubbing = false
    var wallpaper: NSImage?
    var hoverEdge: Edge?
    var isHiding = false
    var searchBarBottomInset: CGFloat = 116

    /// The exact grid entries visible on screen; frozen during dismissal so no query wipe can swap them.
    var visibleEntries: [LaunchpadGridEntry] = []
    /// Full entry list used in vertical scroll mode.
    var allEntries: [LaunchpadGridEntry] = []
    /// All pages pre-sliced so adjacent pages slide smoothly with zero swap hitch.
    var pages: [[LaunchpadGridEntry]] = []
    var totalPageCount = 1
    /// Continuous horizontal drag offset in points (+ = pulling right toward previous page).
    var pageOffset: CGFloat = 0
    var isDraggingPages = false
    /// Screen width used for page offsets, rubber-banding, and snap threshold.
    var pageWidth: CGFloat = 1180

    /// Open folder ID and drag/reorder state.
    var openFolderID: UUID? = nil
    var isClosingFolder = false
    var folderVisuallyHiddenForDrag = false
    var activeDrag: LaunchpadActiveDrag? = nil
    var tileFrames: [String: CGRect] = [:]
    var folderTileFrames: [String: CGRect] = [:]
    var folderCardFrame: CGRect = .zero

    enum Edge { case leading, trailing }

    static let columns = 6
    static let rows = 4
    static let pageSize = columns * rows

    func updateVisible(
        appIndex: AppIndex,
        query: String,
        columns: Int,
        rows: Int,
        sortOrder: LaunchpadSortOrder,
        layoutStore: LaunchpadLayoutStore
    ) {
        guard !isHiding else { return }
        let pageSize = max(columns * rows, 1)
        let entries = layoutStore.entries(appIndex: appIndex, query: query, sortOrder: sortOrder)
        allEntries = entries
        var sliced: [[LaunchpadGridEntry]] = []
        if !entries.isEmpty {
            var idx = 0
            while idx < entries.count {
                let end = min(idx + pageSize, entries.count)
                sliced.append(Array(entries[idx..<end]))
                idx = end
            }
        }
        pages = sliced
        totalPageCount = max(1, sliced.count)
        let safePage = query.isEmpty ? min(max(currentPage, 0), totalPageCount - 1) : 0
        visibleEntries = safePage < sliced.count ? sliced[safePage] : []

        if let openID = openFolderID {
            let stillOpen = entries.contains {
                if case .folder(let id, _, _) = $0 { return id == openID }
                return false
            }
            if !stillOpen {
                openFolderID = nil
                folderVisuallyHiddenForDrag = false
            }
        }
    }

    func filteredApps(in appIndex: AppIndex, query: String) -> [AppEntry] {
        let apps = appIndex.apps
            .filter { $0.kind == .application && $0.isPrimaryInstallation }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return apps }
        let needle = trimmed.lowercased()
        return apps.filter { entry in
            entry.name.lowercased().contains(needle)
                || entry.keywords.contains { $0.lowercased().contains(needle) }
        }
    }
}

private final class LaunchpadBackdropPanel: NSPanel {
    var allowsKeyWindow = false
    var onResignKey: (() -> Void)?
    override var canBecomeKey: Bool { allowsKeyWindow }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

@MainActor
final class LaunchpadOverlayController {
    private unowned let core: AppCore
    private let state = LaunchpadState()
    private let layoutStore = LaunchpadLayoutStore()
    private let contextMenu = LaunchpadContextMenuController()
    private var panel: LaunchpadBackdropPanel?
    private var folderKeyMonitor: Any?
    private var rightClickMonitor: Any?
    private weak var palettePanel: NSPanel?
    private var isShowing = false
    private var hideGeneration = 0
    private var pendingInteractiveStart = false
    private var skipNextHideAnimation = false
    private var paletteAlphaAnimated = false
    private var interactiveOpening = true
    private var displayedOpenProgress: Double = 0
    private var lastOpenProgressTime: TimeInterval = 0
    private var lastOpenBeginTime: TimeInterval = 0
    private var displayedCloseProgress: Double = 0
    private var lastCloseProgressTime: TimeInterval = 0
    private var orderedBelowPalette = false
    private var interactiveActive = false

    private func setPaletteAlpha(_ alpha: CGFloat, duration: TimeInterval = 0, easeIn: Bool = false) {
        guard let palette = palettePanel else { return }
        if duration <= 0.001 {
            if paletteAlphaAnimated {
                // Cancel in-flight NSWindow fade directly to `alpha` (never call cancelFade(), which flashes to 1).
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    palette.animator().alphaValue = alpha
                }
                paletteAlphaAnimated = false
            }
            palette.alphaValue = alpha
        } else {
            paletteAlphaAnimated = true
            let generation = hideGeneration
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: easeIn ? .easeIn : .easeOut)
                palette.animator().alphaValue = alpha
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.hideGeneration == generation else { return }
                    self.paletteAlphaAnimated = false
                    if alpha >= 1, self.isShowing, !self.state.isHiding {
                        palette.alphaValue = 1
                    } else if alpha <= 0 {
                        palette.alphaValue = 0
                    }
                }
            })
        }
    }
    private var scrollMonitor: Any?
    private var scrollAccumulator: CGFloat = 0
    private var lastPageTurnTime: TimeInterval = 0
    private var pageScrollVelocity: CGFloat = 0
    private var lastPageScrollTime: TimeInterval = 0
    private var isTrackingPageScroll = false
    private var pageScrollAxisLocked = false
    private var cachedWallpaperURL: URL?
    private var cachedWallpaperImage: NSImage?
    private var spaceObserver: NSObjectProtocol?

    init(core: AppCore) {
        self.core = core
    }

    var ownsFocus: Bool {
        contextMenu.isPresenting || (isShowing && panel?.allowsKeyWindow == true)
    }

    func hideImmediate() {
        isShowing = false
        interactiveActive = false
        orderedBelowPalette = false
        pendingInteractiveStart = false
        hideGeneration += 1
        removeScrollMonitor()
        removeSpaceObserver()
        removeFolderKeyMonitor()
        removeRightClickMonitor()
        contextMenu.hide()
        panel?.allowsKeyWindow = false
        panel?.orderOut(nil)
        palettePanel?.ignoresMouseEvents = false
        if NSApp.modalWindow == nil {
            palettePanel?.level = .palette
        }
        palettePanel?.collectionBehavior.remove(.stationary)
        palettePanel?.collectionBehavior.remove(.ignoresCycle)
        setPaletteAlpha(1)
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            state.isScrubbing = false
            state.isHiding = false
            state.iconsRevealed = false
            state.backdropOpacity = 0
            state.gestureProgress = nil
            state.closeProgress = nil
            state.openFolderID = nil
            state.isClosingFolder = false
            state.folderVisuallyHiddenForDrag = false
            state.activeDrag = nil
        }
    }

    func show(on screen: NSScreen, below palettePanel: NSPanel, searchBarBottomInset: CGFloat) {
        state.searchBarBottomInset = searchBarBottomInset
        state.pageWidth = screen.frame.width
        let panel = ensurePanel()
        self.palettePanel = palettePanel
        // One seamless fullscreen panel covering both Menu Bar and Dock (zero seams).
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        panel.setFrame(screen.frame, display: true)

        let interactive = pendingInteractiveStart
        pendingInteractiveStart = false
        let columns = core.settings.launchpadColumns
        let rows = core.settings.launchpadRows
        if isShowing {
            if interactive || state.isScrubbing {
                if let p = state.gestureProgress {
                    state.isScrubbing = true
                    palettePanel.ignoresMouseEvents = false
                    let barAlpha = LaunchpadTimeline.backdropOpacity(progress: p, columns: columns, rows: rows)
                    setPaletteAlpha(CGFloat(max(barAlpha, 0.01)))
                } else if let c = state.closeProgress {
                    state.isScrubbing = true
                    palettePanel.ignoresMouseEvents = false
                    let barAlpha = LaunchpadTimeline.closeBackdropOpacity(progress: c)
                    setPaletteAlpha(CGFloat(max(barAlpha, 0.01)))
                }
                if !palettePanel.isVisible {
                    palettePanel.orderFrontRegardless()
                }
            } else {
                setPaletteAlpha(1)
            }
            if palettePanel.isVisible {
                panel.order(.below, relativeTo: palettePanel.windowNumber)
                orderedBelowPalette = true
            } else {
                orderedBelowPalette = false
                panel.orderFrontRegardless()
            }
            return
        }

        hideGeneration += 1
        state.wallpaper =
            core.settings.launchpadBackdropStyle == .wallpaper
            ? loadBlurredWallpaper(for: screen)
            : nil
        isShowing = true
        state.isHiding = false
        state.closeProgress = nil
        state.currentPage = 0
        state.pageOffset = 0
        state.isDraggingPages = false
        state.openFolderID = nil
        state.folderVisuallyHiddenForDrag = false
        state.activeDrag = nil
        state.updateVisible(
            appIndex: core.appIndex, query: core.palette.query,
            columns: columns, rows: rows,
            sortOrder: core.settings.launchpadSortOrder,
            layoutStore: layoutStore)
        if interactive {
            let p = state.gestureProgress ?? 0
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                state.isScrubbing = true
                state.closeProgress = nil
                state.gestureProgress = p
                state.iconsRevealed = false
                state.backdropOpacity = 1
            }
            palettePanel.ignoresMouseEvents = false
            let barAlpha = LaunchpadTimeline.backdropOpacity(progress: p, columns: columns, rows: rows)
            setPaletteAlpha(CGFloat(max(barAlpha, 0.01)))
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                state.isScrubbing = false
                state.closeProgress = nil
                state.gestureProgress = Motion.isEnabled ? 0 : nil
                state.iconsRevealed = !Motion.isEnabled
                state.backdropOpacity = Motion.isEnabled ? 0 : 1
            }
            setPaletteAlpha(1)
        }

        palettePanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
        if palettePanel.isVisible {
            panel.order(.below, relativeTo: palettePanel.windowNumber)
            orderedBelowPalette = true
        } else {
            orderedBelowPalette = false
            panel.orderFrontRegardless()
        }
        installSpaceObserver()
        installScrollMonitor()
        installRightClickMonitor()

        if Motion.isEnabled && !interactive {
            let total = LaunchpadTimeline.totalDuration(columns: columns, rows: rows)
            let generation = hideGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isShowing, !self.state.isHiding, self.hideGeneration == generation else { return }
                withAnimation(.linear(duration: total), completionCriteria: .logicallyComplete) {
                    self.state.gestureProgress = 1
                } completion: { [weak self] in
                    guard let self, self.isShowing, !self.state.isHiding, self.hideGeneration == generation, !self.state.isScrubbing else { return }
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        self.state.iconsRevealed = true
                        self.state.backdropOpacity = 1
                        self.state.gestureProgress = nil
                    }
                }
            }
        }
    }

    func beginInteractive(opening: Bool) {
        hideGeneration += 1
        state.isHiding = false
        interactiveOpening = opening
        if opening {
            interactiveActive = true
            let now = CACurrentMediaTime()
            displayedOpenProgress = 0
            lastOpenProgressTime = now
            lastOpenBeginTime = now
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                state.isScrubbing = true
                state.closeProgress = nil
                state.gestureProgress = 0
                state.iconsRevealed = false
                state.backdropOpacity = 1
            }
            pendingInteractiveStart = true
            core.paletteCoordinator.showPalette(mode: .launchpad)
        } else {
            guard isShowing, !state.isHiding else {
                interactiveActive = false
                return
            }
            interactiveActive = true
            // Scrub the real Launchpad close animation (0 = open, 1 = closed).
            pendingInteractiveStart = false
            state.isScrubbing = true
            displayedCloseProgress = 0
            lastCloseProgressTime = CACurrentMediaTime()
            contextMenu.hide()
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                state.gestureProgress = nil
                state.closeProgress = 0
                state.iconsRevealed = true
                state.backdropOpacity = 1
            }
            if state.openFolderID == nil {
                setPaletteAlpha(1)
            } else {
                setPaletteAlpha(0)
            }
        }
    }

    func updateInteractive(progress: Double) {
        guard interactiveActive else { return }
        let now = CACurrentMediaTime()
        if !interactiveOpening {
            let target = min(max(1.0 - progress, 0), 1)
            let dt = max(now - lastCloseProgressTime, 0)
            lastCloseProgressTime = now

            // Never close faster than the normal close animation; allow pausing, slowing, and reversing.
            let next: Double
            if target > displayedCloseProgress {
                next = min(target, displayedCloseProgress + dt / LaunchpadTimeline.closeDuration)
            } else {
                next = target
            }
            displayedCloseProgress = next

            state.isScrubbing = true
            state.closeProgress = next
            guard isShowing, !state.isHiding, palettePanel != nil else { return }
            if state.openFolderID == nil {
                let barAlpha = LaunchpadTimeline.closeBackdropOpacity(progress: next)
                setPaletteAlpha(CGFloat(max(barAlpha, 0.01)))
            }
            return
        }

        let target = min(max(progress, 0), 1)
        let columns = core.settings.launchpadColumns
        let rows = core.settings.launchpadRows
        let total = LaunchpadTimeline.totalDuration(columns: columns, rows: rows)
        let dt = max(now - lastOpenProgressTime, 0)
        lastOpenProgressTime = now

        // Never advance faster than the Launchpad button animation; allow slower scrubbing & 1:1 reverse.
        let next: Double
        if target > displayedOpenProgress {
            next = min(target, displayedOpenProgress + dt / max(total, 0.01))
        } else {
            next = target
        }
        displayedOpenProgress = next

        state.isScrubbing = true
        state.gestureProgress = next
        guard isShowing, !state.isHiding, let palettePanel else { return }
        if !palettePanel.isVisible {
            palettePanel.ignoresMouseEvents = false
            palettePanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
            palettePanel.orderFrontRegardless()
            orderedBelowPalette = false
        }
        let paletteLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
        if palettePanel.level != paletteLevel {
            palettePanel.level = paletteLevel
            orderedBelowPalette = false
        }
        if !orderedBelowPalette, palettePanel.isVisible, let panel {
            panel.order(.below, relativeTo: palettePanel.windowNumber)
            orderedBelowPalette = true
        }
        let barAlpha = LaunchpadTimeline.backdropOpacity(
            progress: next,
            columns: columns,
            rows: rows)
        setPaletteAlpha(CGFloat(max(barAlpha, 0.01)))
    }

    func endInteractive(shouldOpen: Bool) {
        guard interactiveActive else { return }
        interactiveActive = false
        let wasOpening = interactiveOpening
        interactiveOpening = true
        state.isScrubbing = false
        pendingInteractiveStart = false
        let generation = hideGeneration

        if !wasOpening {
            let currentClose = min(max(displayedCloseProgress, 0), 1)
            if shouldOpen {
                guard isShowing, !state.isHiding else { return }
                if Motion.isEnabled && currentClose > 0.01 {
                    let duration = max(0.08, LaunchpadTimeline.closeDuration * currentClose)
                    if state.openFolderID == nil {
                        setPaletteAlpha(1, duration: duration)
                    }
                    var didFinish = false
                    let finish: @MainActor () -> Void = { [weak self] in
                        guard !didFinish else { return }
                        didFinish = true
                        guard let self, self.isShowing, !self.state.isHiding, self.hideGeneration == generation, !self.state.isScrubbing else { return }
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            self.state.closeProgress = nil
                            self.state.iconsRevealed = true
                            self.state.backdropOpacity = 1
                        }
                        if self.state.openFolderID == nil {
                            self.setPaletteAlpha(1)
                        }
                    }
                    withAnimation(.easeOut(duration: duration), completionCriteria: .logicallyComplete) {
                        state.closeProgress = 0
                    } completion: {
                        finish()
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.08, execute: finish)
                } else {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        state.closeProgress = nil
                        state.iconsRevealed = true
                        state.backdropOpacity = 1
                    }
                    if state.openFolderID == nil {
                        setPaletteAlpha(1)
                    }
                }
            } else {
                if Motion.isEnabled {
                    let duration = max(LaunchpadTimeline.closeDuration * (1.0 - currentClose), 0)
                    if duration > 0.01 {
                        setPaletteAlpha(0, duration: duration, easeIn: true)
                        var didFinish = false
                        let finish: @MainActor () -> Void = { [weak self] in
                            guard !didFinish else { return }
                            didFinish = true
                            guard let self, self.hideGeneration == generation, !self.state.isScrubbing else { return }
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                self.state.iconsRevealed = false
                                self.state.backdropOpacity = 0
                            }
                            if self.isShowing {
                                self.setPaletteAlpha(0)
                                self.skipNextHideAnimation = true
                                self.core.paletteCoordinator.hidePalette(restoreFocus: true)
                            } else {
                                self.state.closeProgress = nil
                            }
                        }
                        withAnimation(.linear(duration: duration), completionCriteria: .logicallyComplete) {
                            state.closeProgress = 1
                        } completion: {
                            finish()
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.08, execute: finish)
                    } else {
                        setPaletteAlpha(0)
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            state.iconsRevealed = false
                            state.backdropOpacity = 0
                        }
                        if isShowing {
                            skipNextHideAnimation = true
                            core.paletteCoordinator.hidePalette(restoreFocus: true)
                        } else {
                            state.closeProgress = nil
                        }
                    }
                } else {
                    setPaletteAlpha(0)
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        state.iconsRevealed = false
                        state.backdropOpacity = 0
                        state.closeProgress = nil
                    }
                    if isShowing {
                        skipNextHideAnimation = true
                        core.paletteCoordinator.hidePalette(restoreFocus: true)
                    }
                }
            }
            return
        }

        let current = min(max(displayedOpenProgress, 0), 1)
        let columns = core.settings.launchpadColumns
        let rows = core.settings.launchpadRows
        let total = LaunchpadTimeline.totalDuration(columns: columns, rows: rows)

        if shouldOpen {
            guard isShowing, !state.isHiding else { return }
            if let palette = palettePanel {
                palette.ignoresMouseEvents = false
                palette.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
                palette.orderFrontRegardless()
                palette.makeKeyAndOrderFront(nil)
                if let backdrop = panel {
                    backdrop.order(.below, relativeTo: palette.windowNumber)
                }
            }
            if Motion.isEnabled {
                let elapsed = current * total
                let barRemaining = max(LaunchpadTimeline.backdropFadeDuration - elapsed, 0)
                setPaletteAlpha(1, duration: barRemaining)

                let duration = max(total * (1.0 - current), 0)
                if duration > 0.01 {
                    let startOpenCompletion: @MainActor @Sendable () -> Void = { [weak self] in
                        guard let self, self.isShowing, !self.state.isHiding, self.hideGeneration == generation, !self.state.isScrubbing else { return }
                        var didFinish = false
                        let finish: @MainActor () -> Void = { [weak self] in
                            guard !didFinish else { return }
                            didFinish = true
                            guard let self, self.isShowing, !self.state.isHiding, self.hideGeneration == generation, !self.state.isScrubbing else { return }
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                self.state.iconsRevealed = true
                                self.state.backdropOpacity = 1
                                self.state.gestureProgress = nil
                            }
                            self.setPaletteAlpha(1)
                        }
                        withAnimation(.linear(duration: duration), completionCriteria: .logicallyComplete) {
                            self.state.gestureProgress = 1
                        } completion: {
                            finish()
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.08, execute: finish)
                    }
                    if CACurrentMediaTime() - lastOpenBeginTime < 0.03 {
                        DispatchQueue.main.async(execute: startOpenCompletion)
                    } else {
                        startOpenCompletion()
                    }
                } else {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        state.iconsRevealed = true
                        state.backdropOpacity = 1
                        state.gestureProgress = nil
                    }
                    setPaletteAlpha(1)
                }
            } else {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    state.iconsRevealed = true
                    state.backdropOpacity = 1
                    state.gestureProgress = nil
                }
                setPaletteAlpha(1)
            }
        } else {
            if Motion.isEnabled {
                let duration = min(0.24, max(0.08, 0.24 * max(current, 0.25)))
                setPaletteAlpha(0, duration: duration, easeIn: true)
                var didFinish = false
                let finish: @MainActor () -> Void = { [weak self] in
                    guard !didFinish else { return }
                    didFinish = true
                    guard let self, self.hideGeneration == generation, !self.state.isScrubbing else { return }
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        self.state.iconsRevealed = false
                        self.state.backdropOpacity = 0
                    }
                    if self.isShowing {
                        self.setPaletteAlpha(0)
                        self.skipNextHideAnimation = true
                        self.core.paletteCoordinator.hidePalette(restoreFocus: true)
                    } else {
                        self.state.gestureProgress = nil
                    }
                }
                withAnimation(.easeIn(duration: duration)) {
                    state.gestureProgress = 0
                } completion: {
                    finish()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.08, execute: finish)
            } else {
                setPaletteAlpha(0)
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    state.iconsRevealed = false
                    state.backdropOpacity = 0
                    state.gestureProgress = nil
                }
                if isShowing {
                    skipNextHideAnimation = true
                    core.paletteCoordinator.hidePalette(restoreFocus: true)
                }
            }
        }
    }

    func hide() {
        guard isShowing else { return }
        isShowing = false
        interactiveActive = false
        orderedBelowPalette = false
        pendingInteractiveStart = false
        state.isScrubbing = false
        state.isDraggingPages = false
        isTrackingPageScroll = false
        pageScrollAxisLocked = false
        pageScrollVelocity = 0
        state.isHiding = true
        removeScrollMonitor()
        removeSpaceObserver()
        removeFolderKeyMonitor()
        removeRightClickMonitor()
        contextMenu.hide()
        panel?.allowsKeyWindow = false
        palettePanel?.ignoresMouseEvents = false
        state.activeDrag = nil
        hideGeneration += 1
        let generation = hideGeneration

        let instant = !Motion.isEnabled || skipNextHideAnimation
        skipNextHideAnimation = false

        guard !instant else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                state.iconsRevealed = false
                state.backdropOpacity = 0
                state.gestureProgress = nil
                state.closeProgress = nil
                state.openFolderID = nil
                state.isClosingFolder = false
                state.folderVisuallyHiddenForDrag = false
            }
            state.isHiding = false
            panel?.orderOut(nil)
            return
        }

        let finishDelay: TimeInterval
        if let openP = state.gestureProgress {
            if openP <= 0.01 {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    state.iconsRevealed = false
                    state.backdropOpacity = 0
                    state.gestureProgress = nil
                    state.closeProgress = nil
                }
                state.isHiding = false
                panel?.orderOut(nil)
                return
            } else if openP < 0.85 {
                let duration = max(0.12, 0.20 * openP)
                withAnimation(.easeIn(duration: duration)) {
                    state.gestureProgress = 0
                }
                finishDelay = duration + 0.04
            } else {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    state.gestureProgress = nil
                    state.closeProgress = 0
                    state.iconsRevealed = true
                    state.backdropOpacity = 1
                }
                withAnimation(.easeIn(duration: LaunchpadTimeline.closeDuration)) {
                    state.closeProgress = 1
                }
                finishDelay = LaunchpadTimeline.closeDuration + 0.04
            }
        } else if let closeP = state.closeProgress {
            let duration = max(0.08, LaunchpadTimeline.closeDuration * (1.0 - min(max(closeP, 0), 1)))
            withAnimation(.easeIn(duration: duration)) {
                state.closeProgress = 1
            }
            finishDelay = duration + 0.04
        } else {
            state.iconsRevealed = false
            withAnimation(.easeIn(duration: 0.20)) {
                state.backdropOpacity = 0
            }
            finishDelay = 0.24
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + finishDelay) { [weak self] in
            guard let self, !self.isShowing, self.hideGeneration == generation else { return }
            self.panel?.orderOut(nil)
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                self.state.gestureProgress = nil
                self.state.closeProgress = nil
                self.state.backdropOpacity = 0
                self.state.iconsRevealed = false
                self.state.openFolderID = nil
                self.state.isClosingFolder = false
                self.state.folderVisuallyHiddenForDrag = false
            }
            self.state.isHiding = false
        }
    }

    private func loadBlurredWallpaper(for screen: NSScreen) -> NSImage? {
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        if url == cachedWallpaperURL, let cachedWallpaperImage {
            return cachedWallpaperImage
        }
        guard let ciImage = CIImage(contentsOf: url) else { return nil }
        let targetWidth: CGFloat = 720
        let scale = targetWidth / max(ciImage.extent.width, 1)
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = scaled
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 26])
            .cropped(to: scaled.extent)
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(blurred, from: blurred.extent) else { return nil }
        let image = NSImage(cgImage: cgImage, size: screen.frame.size)
        cachedWallpaperURL = url
        cachedWallpaperImage = image
        return image
    }

    private func ensurePanel() -> LaunchpadBackdropPanel {
        if let panel { return panel }
        let panel = LaunchpadBackdropPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.onResignKey = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.isShowing, !self.state.isHiding,
                    self.panel?.allowsKeyWindow == true,
                    !self.contextMenu.isPresenting
                else { return }
                let key = NSApp.keyWindow
                if key !== self.panel && key !== self.palettePanel {
                    self.core.paletteCoordinator.hidePalette(restoreFocus: false)
                }
            }
        }
        let view = LaunchpadOverlayView(
            state: state,
            appIndex: core.appIndex,
            palette: core.palette,
            settings: core.settings,
            layoutStore: layoutStore,
            onLaunch: { [weak self] entry in
                self?.launch(entry)
            },
            onDismiss: { [weak self] in
                self?.core.paletteCoordinator.hidePalette(restoreFocus: true)
            },
            onSelectPage: { [weak self] page in
                self?.turnToPage(page)
            },
            onOpenFolder: { [weak self] folderID in
                self?.openFolder(folderID)
            },
            onCloseFolder: { [weak self] in
                self?.closeFolder()
            },
            onDragChanged: { [weak self] entry, fromFolderID, location, grabOffset in
                self?.handleDragChanged(
                    entry: entry, fromFolderID: fromFolderID,
                    location: location, grabOffset: grabOffset)
            },
            onDragEnded: { [weak self] in
                self?.handleDragEnded()
            })
        panel.contentView = NSHostingView(rootView: view)
        self.panel = panel
        return panel
    }

    private func refreshEntries() {
        state.updateVisible(
            appIndex: core.appIndex,
            query: core.palette.query,
            columns: core.settings.launchpadColumns,
            rows: core.settings.launchpadRows,
            sortOrder: core.settings.launchpadSortOrder,
            layoutStore: layoutStore)
    }

    private func openFolder(_ folderID: UUID) {
        contextMenu.hide()
        state.isClosingFolder = false
        state.folderVisuallyHiddenForDrag = false
        palettePanel?.ignoresMouseEvents = true
        setPaletteAlpha(0, duration: 0.20, easeIn: true)
        panel?.allowsKeyWindow = true
        panel?.makeKey()
        withAnimation(.spring(response: 0.40, dampingFraction: 0.86)) {
            state.openFolderID = folderID
        }
        installFolderKeyMonitor()
    }

    private func closeFolder() {
        guard state.openFolderID != nil, !state.isClosingFolder else { return }
        contextMenu.hide()
        removeFolderKeyMonitor()
        panel?.allowsKeyWindow = false
        palettePanel?.ignoresMouseEvents = false
        palettePanel?.makeKey()
        setPaletteAlpha(1, duration: 0.24)
        let generation = hideGeneration
        withAnimation(.spring(response: 0.30, dampingFraction: 0.90)) {
            state.isClosingFolder = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            guard let self, self.hideGeneration == generation, self.state.isClosingFolder else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                self.state.openFolderID = nil
                self.state.isClosingFolder = false
                self.state.folderVisuallyHiddenForDrag = false
            }
        }
    }

    private func installRightClickMonitor() {
        guard rightClickMonitor == nil else { return }
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            guard let self, self.isShowing, !self.state.isHiding,
                self.state.activeDrag == nil,
                self.state.gestureProgress == nil,
                self.state.closeProgress == nil,
                let backdrop = self.panel,
                event.window === backdrop
            else { return event }

            let winPt = event.locationInWindow
            let swiftPt = CGPoint(x: winPt.x, y: backdrop.frame.height - winPt.y)

            if let openID = self.state.openFolderID, !self.state.isClosingFolder {
                if let hit = self.hitTestAppTile(at: swiftPt, in: self.state.folderTileFrames),
                    let folder = self.state.allEntries.first(where: {
                        if case .folder(let id, _, _) = $0 { return id == openID }
                        return false
                    }),
                    case .folder(_, _, let apps) = folder,
                    let app = apps.first(where: { "app:\($0.url.path)" == hit.id })
                {
                    let cursor = NSEvent.mouseLocation
                    DispatchQueue.main.async { [weak self] in
                        self?.presentContextMenu(for: app, at: cursor)
                    }
                    return nil
                }
                self.contextMenu.hide()
                return nil
            }

            if let hit = self.hitTestAppTile(at: swiftPt, in: self.state.tileFrames),
                let entry = self.state.visibleEntries.first(where: { $0.id == hit.id }),
                case .app(let app) = entry
            {
                let cursor = NSEvent.mouseLocation
                DispatchQueue.main.async { [weak self] in
                    self?.presentContextMenu(for: app, at: cursor)
                }
                return nil
            }
            self.contextMenu.hide()
            return event
        }
    }

    private func removeRightClickMonitor() {
        if let rightClickMonitor {
            NSEvent.removeMonitor(rightClickMonitor)
            self.rightClickMonitor = nil
        }
    }

    private func presentContextMenu(for app: AppEntry, at cursor: NSPoint) {
        guard isShowing, !state.isHiding else { return }
        contextMenu.show(for: app, at: cursor, core: core) { [weak self] item in
            guard let self else { return }
            let isUninstall = item.title == String(localized: "Uninstall Application")
            let isOpen = item.title == app.kind.descriptor.openVerb.resolved()
            if isUninstall {
                self.hideImmediate()
                item.action()
                if self.core.palette.mode == .launchpad {
                    self.core.paletteCoordinator.hidePalette(restoreFocus: false)
                } else {
                    self.palettePanel?.makeKeyAndOrderFront(nil)
                    self.palettePanel?.orderFrontRegardless()
                }
            } else {
                item.action()
                if isOpen || self.core.palette.mode != .launchpad {
                    self.hideImmediate()
                    if self.core.palette.mode == .launchpad {
                        self.core.paletteCoordinator.hidePalette(restoreFocus: false)
                    }
                }
            }
        }
    }

    private func hitTestAppTile(at point: CGPoint, in frames: [String: CGRect]) -> (id: String, rect: CGRect)? {
        for (id, rect) in frames where id.hasPrefix("app:") {
            if rect.contains(point) { return (id, rect) }
        }
        return nil
    }

    private func installFolderKeyMonitor() {
        guard folderKeyMonitor == nil else { return }
        folderKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isShowing, self.state.openFolderID != nil else { return event }
            if event.keyCode == 53 {
                self.closeFolder()
                return nil
            }
            return event
        }
    }

    private func removeFolderKeyMonitor() {
        if let folderKeyMonitor {
            NSEvent.removeMonitor(folderKeyMonitor)
            self.folderKeyMonitor = nil
        }
    }

    private func handleDragChanged(
        entry: LaunchpadGridEntry,
        fromFolderID: UUID?,
        location: CGPoint,
        grabOffset: CGSize
    ) {
        guard isShowing, !state.isHiding else { return }
        contextMenu.hide()
        let query = core.palette.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty else { return }

        if core.settings.launchpadSortOrder == .alphabetical {
            layoutStore.seedAlphabetical(appIndex: core.appIndex)
            core.settings.launchpadSortOrder = .custom
        } else {
            layoutStore.ensureLoaded(appIndex: core.appIndex)
        }

        let now = CACurrentMediaTime()
        if state.activeDrag?.isSettling == true {
            state.activeDrag = nil
        }
        var drag = state.activeDrag ?? LaunchpadActiveDrag(
            entry: entry,
            fromFolderID: fromFolderID,
            location: location,
            grabOffset: grabOffset)
        drag.location = location

        // Dragging inside or out of an open folder
        if let folderID = drag.fromFolderID {
            let escapeBounds = state.folderCardFrame.insetBy(dx: -18, dy: -18)
            if state.folderCardFrame != .zero && !escapeBounds.contains(location) {
                // Dragged out of folder: dissolve/remove immediately and continue dragging on main grid!
                if case .app(let app) = drag.entry {
                    layoutStore.extractAppFromFolder(folderID: folderID, appKey: app.url.path)
                }
                drag.fromFolderID = nil
                drag.mergeTargetID = nil
                drag.dwellTargetID = nil
                panel?.allowsKeyWindow = false
                palettePanel?.ignoresMouseEvents = false
                palettePanel?.makeKey()
                setPaletteAlpha(1, duration: 0.20)
                withAnimation(.spring(response: 0.24, dampingFraction: 0.90)) {
                    state.folderVisuallyHiddenForDrag = true
                }
                refreshEntries()
                state.activeDrag = drag
                return
            }

            // Reorder inside the open folder
            if case .app(let app) = drag.entry,
                let hoveredID = closestTileID(to: location, in: state.folderTileFrames, excluding: drag.entry.id),
                let folderEntry = state.allEntries.first(where: {
                    if case .folder(let id, _, _) = $0 { return id == folderID }
                    return false
                }),
                case .folder(_, _, let folderApps) = folderEntry,
                let targetIdx = folderApps.firstIndex(where: { "app:\($0.url.path)" == hoveredID })
            {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                    layoutStore.moveAppInsideFolder(folderID: folderID, appKey: app.url.path, toIndex: targetIdx)
                    refreshEntries()
                }
            }
            state.activeDrag = drag
            return
        }

        // Cross-page dwell in horizontal mode
        if core.settings.launchpadScrollDirection == .horizontal, state.totalPageCount > 1 {
            let edgeMargin: CGFloat = 72
            let dir = location.x < edgeMargin ? -1 : (location.x > state.pageWidth - edgeMargin ? 1 : 0)
            if dir != 0 {
                if drag.edgeDirection != dir {
                    drag.edgeDirection = dir
                    drag.edgeHoldStart = now
                } else if now - drag.edgeHoldStart > 0.45 {
                    drag.edgeHoldStart = now
                    let nextPage = min(max(state.currentPage + dir, 0), state.totalPageCount - 1)
                    if nextPage != state.currentPage {
                        let pageSize = max(core.settings.launchpadColumns * core.settings.launchpadRows, 1)
                        let destIdx = dir > 0
                            ? min(nextPage * pageSize, max(layoutStore.items.count - 1, 0))
                            : min((nextPage + 1) * pageSize - 1, max(layoutStore.items.count - 1, 0))
                        layoutStore.moveTopLevelItem(id: drag.entry.id, toIndex: destIdx)
                        refreshEntries()
                        turnToPage(nextPage)
                        drag.lastReorderTime = now
                    }
                }
            } else {
                drag.edgeDirection = 0
            }
        }

        // Hit-test main grid tiles (merge over icon center vs reorder in outer gap)
        if let hit = hitTestTile(at: location, in: state.tileFrames, excluding: drag.entry.id) {
            if case .app = drag.entry, hit.inCenter {
                // Inside icon center: never reorder/slip away; dwell briefly to highlight folder merge.
                drag.reorderTargetID = nil
                if drag.dwellTargetID != hit.id {
                    drag.dwellTargetID = hit.id
                    drag.dwellStart = now
                    drag.mergeTargetID = nil
                } else if now - drag.dwellStart > (hit.isFolder ? 0.10 : 0.18) {
                    drag.mergeTargetID = hit.id
                }
            } else {
                drag.mergeTargetID = nil
                drag.dwellTargetID = nil
                if drag.reorderTargetID != hit.id {
                    drag.reorderTargetID = hit.id
                    drag.reorderStart = now
                } else if now - drag.reorderStart > 0.07, now - drag.lastReorderTime > 0.18 {
                    if let targetIdx = layoutStore.items.firstIndex(where: { $0.id == hit.id }) {
                        drag.lastReorderTime = now
                        drag.reorderTargetID = nil
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                            layoutStore.moveTopLevelItem(id: drag.entry.id, toIndex: targetIdx)
                            refreshEntries()
                        }
                    }
                }
            }
        } else {
            drag.mergeTargetID = nil
            drag.dwellTargetID = nil
            drag.reorderTargetID = nil
        }

        state.activeDrag = drag
    }

    private func handleDragEnded() {
        guard var drag = state.activeDrag, !drag.isSettling else { return }
        var settlePoint: CGPoint? = nil

        if drag.fromFolderID == nil,
            let targetID = drag.mergeTargetID,
            case .app(let app) = drag.entry
        {
            if let rect = state.tileFrames[targetID] {
                settlePoint = CGPoint(x: rect.midX, y: rect.midY)
            }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                _ = layoutStore.mergeApp(key: app.url.path, onto: targetID)
                refreshEntries()
            }
        } else if let folderID = drag.fromFolderID, !state.folderVisuallyHiddenForDrag {
            if let rect = state.folderTileFrames[drag.entry.id] {
                settlePoint = CGPoint(x: rect.midX, y: rect.midY)
            } else {
                _ = folderID
            }
        } else if let rect = state.tileFrames[drag.entry.id] {
            settlePoint = CGPoint(x: rect.midX, y: rect.midY)
        }

        if state.folderVisuallyHiddenForDrag {
            removeFolderKeyMonitor()
            state.openFolderID = nil
            state.isClosingFolder = false
            state.folderVisuallyHiddenForDrag = false
        }

        guard let destination = settlePoint else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                state.activeDrag = nil
            }
            return
        }

        drag.isSettling = true
        drag.mergeTargetID = nil
        state.activeDrag = drag
        let generation = hideGeneration
        let dragID = drag.entry.id

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isShowing, self.hideGeneration == generation,
                self.state.activeDrag?.entry.id == dragID, self.state.activeDrag?.isSettling == true
            else { return }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                self.state.activeDrag?.location = destination
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            guard let self, self.hideGeneration == generation,
                self.state.activeDrag?.entry.id == dragID, self.state.activeDrag?.isSettling == true
            else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                self.state.activeDrag = nil
            }
        }
    }

    private func closestTileID(to point: CGPoint, in frames: [String: CGRect], excluding excludedID: String) -> String? {
        var bestID: String?
        var bestDist: CGFloat = 95
        for (id, rect) in frames where id != excludedID {
            let d = hypot(point.x - rect.midX, point.y - rect.midY)
            if d < bestDist {
                bestDist = d
                bestID = id
            }
        }
        return bestID
    }

    private func hitTestTile(
        at point: CGPoint,
        in frames: [String: CGRect],
        excluding excludedID: String
    ) -> (id: String, inCenter: Bool, isFolder: Bool)? {
        for (id, rect) in frames where id != excludedID {
            let expanded = rect.insetBy(dx: -24, dy: -16)
            guard expanded.contains(point) else { continue }
            // Icon sits in the upper ~80% of the tile above the label.
            let iconCenter = CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.42)
            let d = hypot(point.x - iconCenter.x, point.y - iconCenter.y)
            let centerRadius = min(rect.width, rect.height) * 0.42
            return (id, d <= centerRadius, id.hasPrefix("folder:"))
        }
        return nil
    }

    private func launch(_ entry: AppEntry) {
        core.paletteCoordinator.hidePalette(restoreFocus: false)
        AppLauncher.launch(entry.url)
    }

    private func turnToPage(_ target: Int) {
        let pageCount = max(state.totalPageCount, 1)
        let clamped = min(max(target, 0), pageCount - 1)
        let oldPage = min(max(state.currentPage, 0), pageCount - 1)
        guard clamped != oldPage else {
            state.isDraggingPages = false
            withAnimation(.spring(response: 0.40, dampingFraction: 0.88)) {
                state.pageOffset = 0
            }
            return
        }
        let width = max(state.pageWidth, 1)
        let shift: CGFloat = clamped > oldPage ? width : -width
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            state.isDraggingPages = false
            state.currentPage = clamped
            state.pageOffset += shift
        }
        let generation = hideGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isShowing, !self.state.isHiding, self.hideGeneration == generation else { return }
            withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                self.state.pageOffset = 0
            }
        }
    }

    private func rubberBandOffset(for delta: CGFloat, current: CGFloat, pageWidth: CGFloat, atStart: Bool, atEnd: Bool) -> CGFloat {
        let proposed = current + delta
        let pullingPastStart = atStart && proposed > 0 && delta > 0
        let pullingPastEnd = atEnd && proposed < 0 && delta < 0
        if pullingPastStart || pullingPastEnd {
            let over = abs(proposed)
            let resistance = max(0.28 / (1.0 + over / max(pageWidth * 0.35, 1)), 0.06)
            return current + delta * resistance
        }
        return proposed
    }

    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, self.isShowing, !self.state.isHiding else { return event }
            guard self.state.openFolderID == nil, self.state.activeDrag == nil else { return event }
            guard self.core.settings.launchpadScrollDirection == .horizontal else { return event }
            let query = self.core.palette.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard query.isEmpty else { return event }

            let pageCount = max(self.state.totalPageCount, 1)
            guard pageCount > 1 else { return event }

            // Ignore macOS momentum so inertia never flings across multiple pages.
            if !event.momentumPhase.isEmpty {
                return nil
            }

            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            let width = max(self.state.pageWidth, 1)
            let currentPage = min(max(self.state.currentPage, 0), pageCount - 1)

            // Discrete mouse wheel (no trackpad phases)
            if event.phase.isEmpty {
                guard abs(dx) > abs(dy), abs(dx) > 0.5 else { return event }
                self.scrollAccumulator += dx
                let now = CACurrentMediaTime()
                if now - self.lastPageTurnTime > 0.28, abs(self.scrollAccumulator) > 45 {
                    let next = self.scrollAccumulator < 0 ? currentPage + 1 : currentPage - 1
                    self.scrollAccumulator = 0
                    self.lastPageTurnTime = now
                    self.turnToPage(next)
                }
                return nil
            }

            switch event.phase {
            case .began:
                self.isTrackingPageScroll = false
                self.pageScrollAxisLocked = false
                self.pageScrollVelocity = 0
                self.lastPageScrollTime = event.timestamp
                return event

            case .changed:
                if !self.pageScrollAxisLocked {
                    if abs(dy) > abs(dx) && abs(dy) > 2 {
                        // Vertical scroll — leave alone.
                        return event
                    }
                    guard abs(dx) > 0.5 else { return event }
                    self.pageScrollAxisLocked = true
                    self.isTrackingPageScroll = true
                }
                guard self.isTrackingPageScroll else { return event }

                let dt = event.timestamp - self.lastPageScrollTime
                if dt > 0.002 {
                    let instVel = min(max(dx / CGFloat(dt), -4000), 4000)
                    self.pageScrollVelocity = self.pageScrollVelocity * 0.45 + instVel * 0.55
                    self.lastPageScrollTime = event.timestamp
                }

                let nextOffset = self.rubberBandOffset(
                    for: dx,
                    current: self.state.pageOffset,
                    pageWidth: width,
                    atStart: currentPage == 0,
                    atEnd: currentPage >= pageCount - 1)
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    self.state.isDraggingPages = true
                    self.state.pageOffset = nextOffset
                }
                return nil

            case .ended, .cancelled:
                guard self.isTrackingPageScroll else { return event }
                self.isTrackingPageScroll = false
                self.pageScrollAxisLocked = false
                let vel = self.pageScrollVelocity
                self.pageScrollVelocity = 0

                let projected = self.state.pageOffset + vel * 0.16
                let threshold = min(width * 0.24, 240)
                if projected < -threshold, currentPage < pageCount - 1 {
                    self.turnToPage(currentPage + 1)
                } else if projected > threshold, currentPage > 0 {
                    self.turnToPage(currentPage - 1)
                } else {
                    self.state.isDraggingPages = false
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                        self.state.pageOffset = 0
                    }
                }
                return nil

            default:
                return event
            }
        }
    }

    private func removeScrollMonitor() {
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        scrollAccumulator = 0
        isTrackingPageScroll = false
        pageScrollAxisLocked = false
        pageScrollVelocity = 0
    }

    private func installSpaceObserver() {
        guard spaceObserver == nil else { return }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isShowing else { return }
                self.core.paletteCoordinator.hidePalette(restoreFocus: false)
            }
        }
    }

    private func removeSpaceObserver() {
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
    }
}

private struct LaunchpadVisualEffectBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .fullScreenUI
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct LaunchpadOverlayView: View {
    let state: LaunchpadState
    let appIndex: AppIndex
    let palette: PaletteState
    let settings: AppSettings
    let layoutStore: LaunchpadLayoutStore
    let onLaunch: (AppEntry) -> Void
    let onDismiss: () -> Void
    let onSelectPage: (Int) -> Void
    let onOpenFolder: (UUID) -> Void
    let onCloseFolder: () -> Void
    let onDragChanged: (LaunchpadGridEntry, UUID?, CGPoint, CGSize) -> Void
    let onDragEnded: () -> Void

    var body: some View {
        GeometryReader { geo in
            let query = palette.query.trimmingCharacters(in: .whitespacesAndNewlines)
            let pageCount = state.totalPageCount
            let safePage = min(max(state.currentPage, 0), pageCount - 1)
            let pageEntries = state.visibleEntries
            let canDrag = query.isEmpty && state.gestureProgress == nil && state.closeProgress == nil
            let columns = min(max(settings.launchpadColumns, 4), 8)
            let rows = min(max(settings.launchpadRows, 3), 6)
            let topInset = state.searchBarBottomInset
            let baseIconSize = min(max(geo.size.height * 0.104, 78), 88)
            let baseRowSpacing = max(geo.size.height * 0.062, 56)
            let availableForGrid = max(geo.size.height - topInset - 80, 260)
            let maxCellHeight = availableForGrid / CGFloat(max(rows, 1))
            let rowSpacing =
                rows == 4 && columns == 6
                ? baseRowSpacing
                : min(baseRowSpacing, max(16, maxCellHeight * 0.24))
            let iconSize =
                rows == 4 && columns == 6
                ? baseIconSize
                : min(
                    baseIconSize,
                    max(44, maxCellHeight - rowSpacing * CGFloat(rows - 1) / CGFloat(rows) - 31))
            let columnSpacing: CGFloat =
                columns == 6 ? 64 : min(64, max(20, 64 * 6 / CGFloat(max(columns, 1))))

            ZStack {
                Group {
                    if settings.launchpadBackdropStyle == .wallpaper, let wallpaper = state.wallpaper {
                        Image(nsImage: wallpaper)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .saturation(1.22)
                            .brightness(-0.04)
                            .clipped()
                            .overlay(Color.black.opacity(0.10))
                    } else {
                        LaunchpadVisualEffectBackdrop()
                            .overlay(Color.black.opacity(0.20))
                    }
                }
                .ignoresSafeArea()
                .modifier(LaunchpadBackdropOpacityModifier(
                    openProgress: state.gestureProgress,
                    closeProgress: state.closeProgress,
                    fallback: state.backdropOpacity,
                    columns: columns,
                    rows: rows))
                .transaction { if state.isScrubbing { $0.animation = nil } }
                .onTapGesture {
                    if state.activeDrag == nil && state.openFolderID == nil {
                        onDismiss()
                    }
                }

                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: topInset)

                    let isVertical = settings.launchpadScrollDirection == .vertical
                    if (isVertical ? state.allEntries : pageEntries).isEmpty {
                        Text("No matching apps")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(state.iconsRevealed ? 1 : 0)
                    } else if isVertical {
                        ScrollView(.vertical, showsIndicators: false) {
                            pageGrid(
                                entries: state.allEntries, columns: columns, rows: rows,
                                columnSpacing: columnSpacing, rowSpacing: rowSpacing,
                                iconSize: iconSize, maxWidth: min(geo.size.width * 0.84, 1180),
                                isCurrent: true, canDrag: canDrag)
                                .padding(.top, 28)
                                .padding(.bottom, 64)
                                .frame(maxWidth: .infinity)
                        }
                        .scrollDisabled(state.gestureProgress != nil || state.closeProgress != nil || state.activeDrag != nil)
                    } else {
                        Spacer(minLength: 0)
                        let pageWidth = max(geo.size.width, 1)
                        let estimatedRowHeight = iconSize + 30
                        let fullGridHeight = CGFloat(rows) * estimatedRowHeight
                            + CGFloat(max(rows - 1, 0)) * rowSpacing
                        let prevEntries = (query.isEmpty && safePage > 0 && safePage - 1 < state.pages.count)
                            ? state.pages[safePage - 1] : nil
                        let nextEntries = (query.isEmpty && safePage + 1 < state.pages.count)
                            ? state.pages[safePage + 1] : nil
                        ZStack {
                            if let prevEntries {
                                pageGrid(
                                    entries: prevEntries, columns: columns, rows: rows,
                                    columnSpacing: columnSpacing, rowSpacing: rowSpacing,
                                    iconSize: iconSize, maxWidth: min(geo.size.width * 0.84, 1180),
                                    isCurrent: false, canDrag: false)
                                    .frame(width: pageWidth, height: fullGridHeight, alignment: .top)
                                    .offset(x: -pageWidth + state.pageOffset)
                                    .allowsHitTesting(false)
                            }
                            pageGrid(
                                entries: pageEntries, columns: columns, rows: rows,
                                columnSpacing: columnSpacing, rowSpacing: rowSpacing,
                                iconSize: iconSize, maxWidth: min(geo.size.width * 0.84, 1180),
                                isCurrent: true, canDrag: canDrag)
                                .frame(width: pageWidth, height: fullGridHeight, alignment: .top)
                                .offset(x: state.pageOffset)
                            if let nextEntries {
                                pageGrid(
                                    entries: nextEntries, columns: columns, rows: rows,
                                    columnSpacing: columnSpacing, rowSpacing: rowSpacing,
                                    iconSize: iconSize, maxWidth: min(geo.size.width * 0.84, 1180),
                                    isCurrent: false, canDrag: false)
                                    .frame(width: pageWidth, height: fullGridHeight, alignment: .top)
                                    .offset(x: pageWidth + state.pageOffset)
                                    .allowsHitTesting(false)
                            }
                        }
                        .transaction { if state.isDraggingPages { $0.animation = nil } }
                        Spacer(minLength: 0)
                    }

                    if settings.launchpadScrollDirection == .horizontal && query.isEmpty && pageCount > 1 {
                        HStack(spacing: 8) {
                            ForEach(0..<pageCount, id: \.self) { page in
                                Circle()
                                    .fill(page == safePage ? Color.white : Color.white.opacity(0.38))
                                    .frame(width: 7, height: 7)
                                    .contentShape(Circle().inset(by: -6))
                                    .onTapGesture {
                                        onSelectPage(page)
                                    }
                            }
                        }
                        .modifier(LaunchpadBackdropOpacityModifier(
                            openProgress: state.gestureProgress,
                            closeProgress: state.closeProgress,
                            fallback: state.backdropOpacity,
                            columns: columns,
                            rows: rows))
                        .transaction { if state.isScrubbing { $0.animation = nil } }
                        Spacer(minLength: 0)
                    } else if !pageEntries.isEmpty {
                        Color.clear
                            .frame(height: 7)
                        Spacer(minLength: 0)
                    }
                }
                .opacity((state.openFolderID != nil && !state.isClosingFolder && !state.folderVisuallyHiddenForDrag) ? 0 : 1)
                .animation(.easeOut(duration: 0.22), value: state.openFolderID != nil && !state.isClosingFolder && !state.folderVisuallyHiddenForDrag)
                .overlay(alignment: .leading) {
                    if settings.launchpadScrollDirection == .horizontal && query.isEmpty && safePage > 0 {
                        Color.clear
                            .frame(width: 84)
                            .contentShape(Rectangle())
                            .overlay {
                                LaunchpadPageButton(symbol: "chevron.left", visible: state.hoverEdge == .leading) {
                                    onSelectPage(max(0, safePage - 1))
                                }
                            }
                            .onHover { hovering in
                                state.hoverEdge = hovering ? .leading : (state.hoverEdge == .leading ? nil : state.hoverEdge)
                            }
                    }
                }
                .overlay(alignment: .trailing) {
                    if settings.launchpadScrollDirection == .horizontal && query.isEmpty && safePage < pageCount - 1 {
                        Color.clear
                            .frame(width: 84)
                            .contentShape(Rectangle())
                            .overlay {
                                LaunchpadPageButton(symbol: "chevron.right", visible: state.hoverEdge == .trailing) {
                                    onSelectPage(min(pageCount - 1, safePage + 1))
                                }
                            }
                            .onHover { hovering in
                                state.hoverEdge = hovering ? .trailing : (state.hoverEdge == .trailing ? nil : state.hoverEdge)
                            }
                    }
                }
                if let openID = state.openFolderID,
                    let openFolder = state.allEntries.first(where: {
                        if case .folder(let id, _, _) = $0 { return id == openID }
                        return false
                    }),
                    case .folder(let folderID, let folderName, let folderApps) = openFolder
                {
                    LaunchpadOpenFolderOverlay(
                        folderID: folderID,
                        initialName: folderName,
                        apps: folderApps,
                        iconSize: iconSize,
                        maxWidth: min(geo.size.width * 0.80, 980),
                        sourceRect: state.tileFrames["folder:\(folderID.uuidString)"],
                        containerCenter: CGPoint(x: geo.size.width / 2, y: geo.size.height / 2),
                        isClosing: state.isClosingFolder,
                        closeProgress: state.closeProgress,
                        isScrubbing: state.isScrubbing,
                        hiddenForDrag: state.folderVisuallyHiddenForDrag,
                        draggedID: state.activeDrag?.entry.id,
                        onRename: { newName in
                            layoutStore.renameFolder(id: folderID, name: newName)
                            state.updateVisible(
                                appIndex: appIndex, query: query,
                                columns: columns, rows: rows,
                                sortOrder: settings.launchpadSortOrder,
                                layoutStore: layoutStore)
                        },
                        onLaunch: onLaunch,
                        onClose: onCloseFolder,
                        onDragChanged: { app, loc, grab in
                            onDragChanged(.app(app), folderID, loc, grab)
                        },
                        onDragEnded: onDragEnded)
                        .zIndex(20)
                }

                if let drag = state.activeDrag {
                    LaunchpadFloatingDraggedTile(
                        entry: drag.entry,
                        iconSize: iconSize,
                        scale: drag.isSettling ? 1.0 : 1.10)
                        .position(drag.location)
                        .allowsHitTesting(false)
                        .zIndex(50)
                }
            }
            .coordinateSpace(name: "launchpad")
            .onPreferenceChange(LaunchpadFramePreferenceKey.self) { frames in
                var mainFrames: [String: CGRect] = [:]
                var folderFrames: [String: CGRect] = [:]
                for (key, rect) in frames {
                    if key == "__folderCard__" {
                        state.folderCardFrame = rect
                    } else if key.hasPrefix("folderTile:") {
                        folderFrames[String(key.dropFirst("folderTile:".count))] = rect
                    } else {
                        mainFrames[key] = rect
                    }
                }
                state.tileFrames = mainFrames
                state.folderTileFrames = folderFrames
            }
            .onAppear {
                guard palette.mode == .launchpad, !state.isHiding else { return }
                state.updateVisible(
                    appIndex: appIndex, query: query, columns: columns, rows: rows,
                    sortOrder: settings.launchpadSortOrder, layoutStore: layoutStore)
            }
            .onChange(of: query) { _, newQuery in
                guard palette.mode == .launchpad, !state.isHiding, state.openFolderID == nil else { return }
                state.currentPage = 0
                state.updateVisible(
                    appIndex: appIndex, query: newQuery, columns: columns, rows: rows,
                    sortOrder: settings.launchpadSortOrder, layoutStore: layoutStore)
            }
            .onChange(of: state.currentPage) { _, _ in
                guard palette.mode == .launchpad, !state.isHiding else { return }
                state.updateVisible(
                    appIndex: appIndex, query: query, columns: columns, rows: rows,
                    sortOrder: settings.launchpadSortOrder, layoutStore: layoutStore)
            }
            .onChange(of: columns) { _, newColumns in
                guard palette.mode == .launchpad, !state.isHiding else { return }
                state.currentPage = 0
                state.updateVisible(
                    appIndex: appIndex, query: query, columns: newColumns, rows: rows,
                    sortOrder: settings.launchpadSortOrder, layoutStore: layoutStore)
            }
            .onChange(of: rows) { _, newRows in
                guard palette.mode == .launchpad, !state.isHiding else { return }
                state.currentPage = 0
                state.updateVisible(
                    appIndex: appIndex, query: query, columns: columns, rows: newRows,
                    sortOrder: settings.launchpadSortOrder, layoutStore: layoutStore)
            }
            .onChange(of: settings.launchpadSortOrder) { _, newOrder in
                guard palette.mode == .launchpad, !state.isHiding else { return }
                state.currentPage = 0
                state.updateVisible(
                    appIndex: appIndex, query: query, columns: columns, rows: rows,
                    sortOrder: newOrder, layoutStore: layoutStore)
            }
        }
    }

    @ViewBuilder
    private func pageGrid(
        entries: [LaunchpadGridEntry],
        columns: Int,
        rows: Int,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        iconSize: CGFloat,
        maxWidth: CGFloat,
        isCurrent: Bool,
        canDrag: Bool
    ) -> some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(.flexible(), spacing: columnSpacing),
                count: columns),
            spacing: rowSpacing
        ) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                let isDragged = isCurrent && state.activeDrag?.entry.id == entry.id
                let isMergeTarget = isCurrent && state.activeDrag?.mergeTargetID == entry.id
                LaunchpadGridTile(
                    entry: entry,
                    index: index,
                    columns: columns,
                    rows: rows,
                    iconSize: iconSize,
                    revealed: isCurrent ? state.iconsRevealed : true,
                    gestureProgress: isCurrent ? state.gestureProgress : nil,
                    closeProgress: isCurrent ? state.closeProgress : nil,
                    isScrubbing: isCurrent ? state.isScrubbing : false,
                    isHiddenForDrag: isDragged,
                    isMergeTarget: isMergeTarget,
                    canDrag: canDrag,
                    onTap: {
                        guard isCurrent else { return }
                        switch entry {
                        case .app(let app): onLaunch(app)
                        case .folder(let id, _, _): onOpenFolder(id)
                        }
                    },
                    onDragChanged: { loc, grab in
                        guard canDrag else { return }
                        onDragChanged(entry, nil, loc, grab)
                    },
                    onDragEnded: {
                        onDragEnded()
                    })
                    .background {
                        if isCurrent {
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: LaunchpadFramePreferenceKey.self,
                                    value: [entry.id: proxy.frame(in: .named("launchpad"))])
                            }
                        }
                    }
            }
        }
        .frame(maxWidth: maxWidth)
        .padding(.horizontal, 32)
    }
}

private struct LaunchpadPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

/// Single source of truth for both button-open and trackpad-pinch animations (including bounce).
private enum LaunchpadTimeline {
    static let springResponse: Double = 0.45
    static let dampingFraction: Double = 0.72
    static let springSettleDuration: Double = 0.62
    static let backdropFadeDuration: Double = 0.22
    static let iconOpacityDuration: Double = 0.18
    static let closeDuration: Double = 0.20
    static let closeIconScaleDuration: Double = 0.18
    static let closeIconOpacityDuration: Double = 0.15

    static func maxEnterDelay(columns: Int, rows: Int) -> Double {
        let halfW = CGFloat(max(columns - 1, 0)) / 2.0
        let halfH = CGFloat(max(rows - 1, 0)) / 2.0
        let maxDist = hypot(halfW, halfH)
        return max(0, Double(maxDist - 0.7) * 0.065)
    }

    static func totalDuration(columns: Int, rows: Int) -> Double {
        springSettleDuration + maxEnterDelay(columns: columns, rows: rows)
    }

    /// Exact analytical step response of SwiftUI's .spring(response: 0.45, dampingFraction: 0.72).
    static func springValue(tau: Double) -> Double {
        guard tau > 0 else { return 0 }
        let omega0 = (2.0 * .pi) / springResponse
        let zeta = dampingFraction
        let sq = sqrt(max(1.0 - zeta * zeta, 0.0001))
        let omegaD = omega0 * sq
        let decay = exp(-zeta * omega0 * tau)
        return 1.0 - decay * (cos(omegaD * tau) + (zeta / sq) * sin(omegaD * tau))
    }

    static func backdropOpacity(progress: Double, columns: Int, rows: Int) -> Double {
        let t = max(progress, 0) * totalDuration(columns: columns, rows: rows)
        let u = min(max(t / backdropFadeDuration, 0), 1)
        return 1.0 - pow(1.0 - u, 2.0)
    }

    static func closeBackdropOpacity(progress: Double) -> Double {
        let u = min(max(progress, 0), 1)
        return 1.0 - u * u
    }
}

private struct LaunchpadBackdropOpacityModifier: ViewModifier, Animatable {
    nonisolated var openProgress: Double?
    nonisolated var closeProgress: Double?
    nonisolated let fallback: Double
    let columns: Int
    let rows: Int

    nonisolated var animatableData: Double {
        get { openProgress ?? closeProgress ?? fallback }
        set {
            if openProgress != nil {
                openProgress = newValue
            } else if closeProgress != nil {
                closeProgress = newValue
            }
        }
    }

    func body(content: Content) -> some View {
        let alpha: Double
        if let p = openProgress {
            alpha = LaunchpadTimeline.backdropOpacity(progress: p, columns: columns, rows: rows)
        } else if let c = closeProgress {
            alpha = LaunchpadTimeline.closeBackdropOpacity(progress: c)
        } else {
            alpha = fallback
        }
        return content.opacity(min(max(alpha, 0), 1))
    }
}

private struct LaunchpadTileProgressModifier: ViewModifier, Animatable {
    nonisolated var globalProgress: Double
    let columns: Int
    let rows: Int
    let enterDelay: Double
    let gridOffset: CGPoint
    let hiddenScale: CGFloat

    nonisolated var animatableData: Double {
        get { globalProgress }
        set { globalProgress = newValue }
    }

    func body(content: Content) -> some View {
        let total = LaunchpadTimeline.totalDuration(columns: columns, rows: rows)
        let tau = globalProgress * total - enterDelay
        let s = LaunchpadTimeline.springValue(tau: tau)
        let opacityU = min(max(tau / LaunchpadTimeline.iconOpacityDuration, 0), 1)
        let opacity = 1.0 - pow(1.0 - opacityU, 2.0)
        return content
            .scaleEffect(hiddenScale + (1.0 - hiddenScale) * s)
            .offset(
                x: gridOffset.x * 52 * (1.0 - s),
                y: gridOffset.y * 42 * (1.0 - s))
            .opacity(opacity)
    }
}

private struct LaunchpadTileCloseModifier: ViewModifier, Animatable {
    nonisolated var closeProgress: Double
    let gridOffset: CGPoint
    let hiddenScale: CGFloat

    nonisolated var animatableData: Double {
        get { closeProgress }
        set { closeProgress = newValue }
    }

    func body(content: Content) -> some View {
        let t = min(max(closeProgress, 0), 1) * LaunchpadTimeline.closeDuration
        let scaleU = min(max(t / LaunchpadTimeline.closeIconScaleDuration, 0), 1)
        let eScale = scaleU * scaleU
        let opacityU = min(max(t / LaunchpadTimeline.closeIconOpacityDuration, 0), 1)
        let eOpacity = opacityU * opacityU
        return content
            .scaleEffect(1.0 + (hiddenScale - 1.0) * eScale)
            .offset(
                x: gridOffset.x * 52 * eScale,
                y: gridOffset.y * 42 * eScale)
            .opacity(1.0 - eOpacity)
    }
}

private struct LaunchpadFolderPreviewIcon: View {
    let apps: [AppEntry]
    let iconSize: CGFloat

    var body: some View {
        let visualSize = iconSize * 0.83
        let corner = visualSize * 0.225
        let pad = visualSize * 0.115
        let gap = max(visualSize * 0.055, 2.5)
        let innerSize = visualSize - pad * 2
        let miniSize = max((innerSize - gap * 2) / 3.0, 7)
        let preview = Array(apps.prefix(9))

        RoundedRectangle(cornerRadius: corner, style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(Color.white.opacity(0.14)))
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
            .overlay {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(miniSize), spacing: gap), count: 3),
                    alignment: .leading,
                    spacing: gap
                ) {
                    ForEach(preview, id: \.url) { app in
                        Image(nsImage: IconCache.icon(forFile: app.url.path))
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(width: miniSize, height: miniSize)
                    }
                }
                .frame(width: innerSize, height: innerSize, alignment: .topLeading)
            }
            .frame(width: visualSize, height: visualSize)
            .frame(width: iconSize, height: iconSize)
            .shadow(color: .black.opacity(0.26), radius: 8, y: 4)
    }
}

private struct LaunchpadGridTile: View {
    let entry: LaunchpadGridEntry
    let index: Int
    let columns: Int
    let rows: Int
    let iconSize: CGFloat
    let revealed: Bool
    let gestureProgress: Double?
    let closeProgress: Double?
    let isScrubbing: Bool
    let isHiddenForDrag: Bool
    let isMergeTarget: Bool
    let canDrag: Bool
    let onTap: () -> Void
    let onDragChanged: (CGPoint, CGSize) -> Void
    let onDragEnded: () -> Void
    @State private var hovered = false

    private var gridOffset: CGPoint {
        let row = index / max(columns, 1)
        let col = index % max(columns, 1)
        return CGPoint(
            x: CGFloat(col) - CGFloat(columns - 1) / 2.0,
            y: CGFloat(row) - CGFloat(rows - 1) / 2.0)
    }

    private var radialDistance: CGFloat {
        hypot(gridOffset.x, gridOffset.y)
    }

    private var hiddenScale: CGFloat {
        1.22 + radialDistance * 0.15
    }

    private var enterDelay: Double {
        max(0, Double(radialDistance - 0.7) * 0.065)
    }

    private var title: String {
        switch entry {
        case .app(let app): app.name
        case .folder(_, let name, _): name
        }
    }

    var body: some View {
        let tile = VStack(spacing: 7) {
            Group {
                switch entry {
                case .app(let app):
                    Image(nsImage: IconCache.icon(forFile: app.url.path))
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: iconSize, height: iconSize)
                        .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
                case .folder(_, _, let apps):
                    LaunchpadFolderPreviewIcon(apps: apps, iconSize: iconSize)
                }
            }
            .overlay {
                if isMergeTarget {
                    RoundedRectangle(cornerRadius: iconSize * 0.24, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.85), lineWidth: 2)
                        .padding(-6)
                }
            }
            .scaleEffect(isMergeTarget ? 1.12 : (hovered ? 1.07 : 1.0))
            .animation(.easeOut(duration: 0.14), value: hovered)
            .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isMergeTarget)

            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 1.5, y: 1)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .opacity(isHiddenForDrag ? 0.001 : 1)
        .onTapGesture {
            onTap()
        }
        .highPriorityGesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .named("launchpad"))
                .onChanged { value in
                    guard canDrag else { return }
                    onDragChanged(value.location, value.translation)
                }
                .onEnded { _ in
                    onDragEnded()
                })

        if let progress = gestureProgress {
            tile
                .modifier(LaunchpadTileProgressModifier(
                    globalProgress: progress,
                    columns: columns,
                    rows: rows,
                    enterDelay: enterDelay,
                    gridOffset: gridOffset,
                    hiddenScale: hiddenScale))
                .transaction { if isScrubbing { $0.animation = nil } }
        } else if let close = closeProgress {
            tile
                .modifier(LaunchpadTileCloseModifier(
                    closeProgress: close,
                    gridOffset: gridOffset,
                    hiddenScale: hiddenScale))
                .transaction { if isScrubbing { $0.animation = nil } }
        } else {
            tile
                .scaleEffect(revealed ? 1.0 : hiddenScale)
                .offset(
                    x: revealed ? 0 : gridOffset.x * 52,
                    y: revealed ? 0 : gridOffset.y * 42)
                .opacity(revealed ? 1.0 : 0.0)
                .animation(
                    !Motion.isEnabled
                        ? nil
                        : (revealed
                            ? .spring(response: 0.45, dampingFraction: 0.72).delay(enterDelay)
                            : .easeIn(duration: 0.18)),
                    value: revealed)
                .animation(
                    !Motion.isEnabled
                        ? nil
                        : (revealed
                            ? .easeOut(duration: 0.18).delay(enterDelay)
                            : .easeIn(duration: 0.15)),
                    value: revealed)
        }
    }
}

private struct LaunchpadFloatingDraggedTile: View {
    let entry: LaunchpadGridEntry
    let iconSize: CGFloat
    var scale: CGFloat = 1.10

    private var title: String {
        switch entry {
        case .app(let app): app.name
        case .folder(_, let name, _): name
        }
    }

    var body: some View {
        VStack(spacing: 7) {
            switch entry {
            case .app(let app):
                Image(nsImage: IconCache.icon(forFile: app.url.path))
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .shadow(color: .black.opacity(0.42), radius: 14, y: 8)
            case .folder(_, _, let apps):
                LaunchpadFolderPreviewIcon(apps: apps, iconSize: iconSize)
            }
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                .lineLimit(1)
                .frame(maxWidth: iconSize + 40)
        }
        .scaleEffect(scale)
    }
}

private struct LaunchpadFolderCloseModifier: ViewModifier, Animatable {
    nonisolated var closeProgress: Double?
    let active: Bool
    let startScale: CGFloat
    let startOffset: CGSize
    let hiddenForDrag: Bool

    nonisolated var animatableData: Double {
        get { closeProgress ?? 0 }
        set {
            if closeProgress != nil {
                closeProgress = newValue
            }
        }
    }

    func body(content: Content) -> some View {
        if let close = closeProgress {
            let t = min(max(close, 0), 1) * LaunchpadTimeline.closeDuration
            let scaleU = min(max(t / LaunchpadTimeline.closeIconScaleDuration, 0), 1)
            let eScale = scaleU * scaleU
            let opacityU = min(max(t / LaunchpadTimeline.closeIconOpacityDuration, 0), 1)
            let eOpacity = opacityU * opacityU
            return AnyView(
                content
                    .scaleEffect(1.0 + 0.16 * eScale)
                    .opacity(hiddenForDrag ? 0.001 : (1.0 - eOpacity))
            )
        }
        return AnyView(
            content
                .scaleEffect(active ? 1.0 : startScale)
                .offset(
                    x: active ? 0 : startOffset.width,
                    y: active ? 0 : startOffset.height)
                .opacity(hiddenForDrag ? 0.001 : (active ? 1 : 0))
        )
    }
}

private struct LaunchpadOpenFolderOverlay: View {
    let folderID: UUID
    let initialName: String
    let apps: [AppEntry]
    let iconSize: CGFloat
    let maxWidth: CGFloat
    let sourceRect: CGRect?
    let containerCenter: CGPoint
    let isClosing: Bool
    let closeProgress: Double?
    let isScrubbing: Bool
    let hiddenForDrag: Bool
    let draggedID: String?
    let onRename: (String) -> Void
    let onLaunch: (AppEntry) -> Void
    let onClose: () -> Void
    let onDragChanged: (AppEntry, CGPoint, CGSize) -> Void
    let onDragEnded: () -> Void

    @State private var draftName: String
    @State private var appeared = false
    @FocusState private var titleFocused: Bool

    init(
        folderID: UUID,
        initialName: String,
        apps: [AppEntry],
        iconSize: CGFloat,
        maxWidth: CGFloat,
        sourceRect: CGRect?,
        containerCenter: CGPoint,
        isClosing: Bool,
        closeProgress: Double?,
        isScrubbing: Bool,
        hiddenForDrag: Bool,
        draggedID: String?,
        onRename: @escaping (String) -> Void,
        onLaunch: @escaping (AppEntry) -> Void,
        onClose: @escaping () -> Void,
        onDragChanged: @escaping (AppEntry, CGPoint, CGSize) -> Void,
        onDragEnded: @escaping () -> Void
    ) {
        self.folderID = folderID
        self.initialName = initialName
        self.apps = apps
        self.iconSize = iconSize
        self.maxWidth = maxWidth
        self.sourceRect = sourceRect
        self.containerCenter = containerCenter
        self.isClosing = isClosing
        self.closeProgress = closeProgress
        self.isScrubbing = isScrubbing
        self.hiddenForDrag = hiddenForDrag
        self.draggedID = draggedID
        self.onRename = onRename
        self.onLaunch = onLaunch
        self.onClose = onClose
        self.onDragChanged = onDragChanged
        self.onDragEnded = onDragEnded
        _draftName = State(initialValue: initialName)
    }

    private func commitName() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        let final = trimmed.isEmpty ? "Folder" : trimmed
        if draftName != final { draftName = final }
        onRename(final)
    }

    var body: some View {
        let folderColumns = 8
        let columnSpacing: CGFloat = 26
        let cardPaddingH: CGFloat = 38
        let idealCardWidth = min(
            max(maxWidth, 640),
            CGFloat(folderColumns) * (iconSize + 18)
                + CGFloat(folderColumns - 1) * columnSpacing
                + cardPaddingH * 2)
        let cardCorner: CGFloat = 34
        let active = appeared && !isClosing
        let startOffset = sourceRect.map {
            CGSize(
                width: $0.midX - containerCenter.x,
                height: ($0.minY + $0.height * 0.42) - containerCenter.y)
        } ?? .zero
        let startScale = sourceRect == nil ? 0.85 : max(iconSize / max(idealCardWidth, 1), 0.14)

        ZStack {
            // Subtle wallpaper-preserving scrim (no opaque charcoal layer)
            Color.black.opacity(active ? 0.16 : 0)
                .ignoresSafeArea()
                .opacity(hiddenForDrag ? 0 : 1)
                .animation(.easeOut(duration: 0.24), value: active)
                .onTapGesture {
                    commitName()
                    onClose()
                }

            VStack(spacing: 14) {
                TextField("Folder", text: $draftName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .focused($titleFocused)
                    .frame(maxWidth: 380)
                    .shadow(color: .black.opacity(0.30), radius: 5, y: 1.5)
                    .opacity(active ? 1 : 0)
                    .onSubmit {
                        commitName()
                        titleFocused = false
                    }
                    .onChange(of: titleFocused) { _, focused in
                        if !focused { commitName() }
                    }

                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: columnSpacing),
                        count: folderColumns),
                    spacing: 28
                ) {
                    ForEach(apps, id: \.url) { app in
                        let entryID = "app:\(app.url.path)"
                        let isDragged = draggedID == entryID
                        VStack(spacing: 7) {
                            Image(nsImage: IconCache.icon(forFile: app.url.path))
                                .resizable()
                                .interpolation(.high)
                                .scaledToFit()
                                .frame(width: iconSize, height: iconSize)
                                .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
                            Text(app.name)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.45), radius: 1.5, y: 1)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .opacity(isDragged ? 0.001 : 1)
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: LaunchpadFramePreferenceKey.self,
                                    value: ["folderTile:\(entryID)": proxy.frame(in: .named("launchpad"))])
                            }
                        }
                        .onTapGesture {
                            onLaunch(app)
                        }
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 6, coordinateSpace: .named("launchpad"))
                                .onChanged { value in
                                    onDragChanged(app, value.location, value.translation)
                                }
                                .onEnded { _ in
                                    onDragEnded()
                                })
                    }
                }
                .padding(.horizontal, cardPaddingH)
                .padding(.vertical, 30)
                .frame(width: idealCardWidth)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cardCorner, style: .continuous))
                .shadow(color: .black.opacity(0.24), radius: 24, y: 10)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: LaunchpadFramePreferenceKey.self,
                            value: ["__folderCard__": proxy.frame(in: .named("launchpad"))])
                    }
                }
            }
            .modifier(LaunchpadFolderCloseModifier(
                closeProgress: closeProgress,
                active: active,
                startScale: startScale,
                startOffset: startOffset,
                hiddenForDrag: hiddenForDrag))
            .transaction { if isScrubbing { $0.animation = nil } }
            .animation(
                closeProgress != nil || isScrubbing
                    ? nil
                    : (active
                        ? .spring(response: 0.40, dampingFraction: 0.86)
                        : .spring(response: 0.30, dampingFraction: 0.90)),
                value: active)
            .padding(.horizontal, 36)
        }
        .onAppear {
            appeared = true
        }
        .onChange(of: initialName) { _, newName in
            if !titleFocused { draftName = newName }
        }
    }
}

@MainActor
private final class LaunchpadContextMenuController {
    private(set) var isPresenting = false
    private var activeMenu: NSMenu?
    private var targets: [MenuActionTarget] = []

    @MainActor
    private final class MenuActionTarget: NSObject {
        private let handler: () -> Void
        init(_ handler: @escaping () -> Void) { self.handler = handler }
        @objc func invoke(_ sender: NSMenuItem) { handler() }
    }

    func show(
        for app: AppEntry,
        at cursor: NSPoint,
        core: AppCore,
        onPerform: @escaping (PopoverMenuItem) -> Void
    ) {
        hide()
        let running = core.runningApps.isRunning(app)
        let content = AppActionsMenu.content(
            app: app,
            searchQuery: "",
            core: core,
            running: running,
            favorites: FavoriteActions(isFavorite: false, toggle: {}),
            includeFavorites: false,
            onResetRanking: {
                core.launcherCoordinator.resetRanking(for: app)
            },
            onHideFromSearch: {})

        targets.removeAll()
        let menu = buildNSMenu(from: content, onPerform: onPerform)
        activeMenu = menu
        isPresenting = true
        menu.popUp(positioning: nil, at: cursor, in: nil)
        isPresenting = false
        activeMenu = nil
        targets.removeAll()
    }

    func hide() {
        activeMenu?.cancelTracking()
        activeMenu = nil
        isPresenting = false
        targets.removeAll()
    }

    private func buildNSMenu(
        from content: PopoverMenuContent,
        onPerform: @escaping (PopoverMenuItem) -> Void
    ) -> NSMenu {
        let menu = NSMenu(title: content.header ?? "")
        menu.autoenablesItems = false
        for item in content.items {
            if item.startsSection && !menu.items.isEmpty {
                menu.addItem(.separator())
            }
            if let section = item.sectionTitle, !section.isEmpty {
                menu.addItem(.sectionHeader(title: section))
            }
            let nsItem = NSMenuItem(
                title: item.title,
                action: item.submenu == nil ? #selector(MenuActionTarget.invoke(_:)) : nil,
                keyEquivalent: "")
            nsItem.isEnabled = item.isSelectable
            nsItem.image = menuImage(for: item.icon)
            if item.isCurrent { nsItem.state = .on }
            if let sub = item.submenu {
                nsItem.submenu = buildNSMenu(from: sub.content, onPerform: onPerform)
            } else {
                let target = MenuActionTarget {
                    onPerform(item)
                }
                targets.append(target)
                nsItem.target = target
            }
            menu.addItem(nsItem)
        }
        return menu
    }

    private func menuImage(for icon: PopoverMenuIcon) -> NSImage? {
        switch icon {
        case .symbol(let name):
            let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            img?.size = NSSize(width: 15, height: 15)
            return img
        case .asset(let name):
            let img = NSImage(named: name)
            img?.size = NSSize(width: 15, height: 15)
            return img
        case .file(let path), .image(let path, _):
            let img = IconCache.icon(forFile: path)
            img.size = NSSize(width: 15, height: 15)
            return img
        case .thumbnail, .custom, .blank:
            return nil
        }
    }
}

/// iPadOS SpringBoard-style radial fly-in: inner icons land first while outer icons sweep in from edges.
private struct LaunchpadAppTile: View {
    let entry: AppEntry
    let index: Int
    let columns: Int
    let rows: Int
    let iconSize: CGFloat
    let revealed: Bool
    let gestureProgress: Double?
    let closeProgress: Double?
    let isScrubbing: Bool
    let action: () -> Void
    @State private var hovered = false

    private var gridOffset: CGPoint {
        let row = index / max(columns, 1)
        let col = index % max(columns, 1)
        return CGPoint(
            x: CGFloat(col) - CGFloat(columns - 1) / 2.0,
            y: CGFloat(row) - CGFloat(rows - 1) / 2.0)
    }

    private var radialDistance: CGFloat {
        hypot(gridOffset.x, gridOffset.y)
    }

    /// Outer icons start larger & further out, matching iOS SpringBoard unlock physics.
    private var hiddenScale: CGFloat {
        1.22 + radialDistance * 0.15
    }

    private var enterDelay: Double {
        max(0, Double(radialDistance - 0.7) * 0.065)
    }

    var body: some View {
        let button = Button(action: action) {
            VStack(spacing: 7) {
                Image(nsImage: IconCache.icon(forFile: entry.url.path))
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
                    .scaleEffect(hovered ? 1.07 : 1.0)
                    .animation(.easeOut(duration: 0.14), value: hovered)
                Text(entry.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 1.5, y: 1)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(LaunchpadPressButtonStyle())
        .onHover { hovered = $0 }

        if let progress = gestureProgress {
            button
                .modifier(LaunchpadTileProgressModifier(
                    globalProgress: progress,
                    columns: columns,
                    rows: rows,
                    enterDelay: enterDelay,
                    gridOffset: gridOffset,
                    hiddenScale: hiddenScale))
                .transaction { if isScrubbing { $0.animation = nil } }
        } else if let close = closeProgress {
            button
                .modifier(LaunchpadTileCloseModifier(
                    closeProgress: close,
                    gridOffset: gridOffset,
                    hiddenScale: hiddenScale))
                .transaction { if isScrubbing { $0.animation = nil } }
        } else {
            button
                .scaleEffect(revealed ? 1.0 : hiddenScale)
                .offset(
                    x: revealed ? 0 : gridOffset.x * 52,
                    y: revealed ? 0 : gridOffset.y * 42)
                .opacity(revealed ? 1.0 : 0.0)
                .animation(
                    !Motion.isEnabled
                        ? nil
                        : (revealed
                            ? .spring(response: 0.45, dampingFraction: 0.72).delay(enterDelay)
                            : .easeIn(duration: 0.18)),
                    value: revealed)
                .animation(
                    !Motion.isEnabled
                        ? nil
                        : (revealed
                            ? .easeOut(duration: 0.18).delay(enterDelay)
                            : .easeIn(duration: 0.15)),
                    value: revealed)
        }
    }
}

private struct LaunchpadPageButton: View {
    let symbol: String
    let visible: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 42, height: 42)
                .background(Circle().fill(Color.white.opacity(0.16)))
        }
        .buttonStyle(.plain)
        .opacity(visible ? 1 : 0)
        .animation(.easeOut(duration: 0.15), value: visible)
    }
}

/// Search-bar-only palette screen; the fullscreen 6×4 grid lives in `LaunchpadOverlayController`.
@MainActor
struct LaunchpadScreen: PaletteScreen {
    let appIndex: AppIndex
    let core: AppCore
    let vm: PaletteState

    var rows: [AppEntry] {
        let apps = appIndex.apps
            .filter { $0.kind == .application && $0.isPrimaryInstallation }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let trimmed = vm.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return apps }
        let needle = trimmed.lowercased()
        return apps.filter {
            $0.name.lowercased().contains(needle)
                || $0.keywords.contains { $0.lowercased().contains(needle) }
        }
    }

    var primaryActionTitle: String { String(localized: "Open") }

    func hasPrimaryAction(at selection: Int) -> Bool { !rows.isEmpty }

    func activate(at selection: Int) {
        guard !rows.isEmpty else { return }
        let index = min(max(selection, 0), rows.count - 1)
        let entry = rows[index]
        core.paletteCoordinator.hidePalette(restoreFocus: false)
        AppLauncher.launch(entry.url)
    }

    func secondary(at selection: Int) -> Bool { false }

    func body(selection: Int, scroll: ScrollIntent) -> AnyView {
        AnyView(Color.clear)
    }
}
