import AppKit

/// Opens or toggles Launchpad when the pointer enters a configured screen corner.
@MainActor
final class LaunchpadHotCornerMonitor {
    private let settings: AppSettings
    private let onTrigger: @MainActor () -> Void
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var isInHotZone = false
    private var lastTriggerTime: TimeInterval = 0

    init(settings: AppSettings, onTrigger: @escaping @MainActor () -> Void) {
        self.settings = settings
        self.onTrigger = onTrigger
    }

    func apply() {
        isInHotZone = false
        guard settings.launchpadHotCorner != .none else {
            stop()
            return
        }
        guard globalMonitor == nil, localMonitor == nil else { return }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            Task { @MainActor in
                self?.evaluatePointer()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            MainActor.assumeIsolated {
                self?.evaluatePointer()
            }
            return event
        }
    }

    func stop() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        isInHotZone = false
    }

    private func evaluatePointer() {
        let corner = settings.launchpadHotCorner
        guard corner != .none else { return }

        let inCorner = isCursorInCorner(corner)
        guard inCorner else {
            isInHotZone = false
            return
        }

        let requiresOption = settings.launchpadHotCornerRequiresOption
        guard !requiresOption || NSEvent.modifierFlags.contains(.option) else {
            isInHotZone = true
            return
        }

        let now = CACurrentMediaTime()
        if !isInHotZone, now - lastTriggerTime > 0.6 {
            lastTriggerTime = now
            onTrigger()
        }
        isInHotZone = true
    }

    private func isCursorInCorner(_ corner: LaunchpadHotCorner) -> Bool {
        let point = NSEvent.mouseLocation
        let threshold: CGFloat = 6
        return NSScreen.screens.contains { screen in
            let f = screen.frame
            guard point.x >= f.minX - 2, point.x <= f.maxX + 2,
                  point.y >= f.minY - 2, point.y <= f.maxY + 2
            else { return false }
            switch corner {
            case .none: return false
            case .topLeft: return point.x <= f.minX + threshold && point.y >= f.maxY - threshold
            case .topRight: return point.x >= f.maxX - threshold && point.y >= f.maxY - threshold
            case .bottomLeft: return point.x <= f.minX + threshold && point.y <= f.minY + threshold
            case .bottomRight: return point.x >= f.maxX - threshold && point.y <= f.minY + threshold
            }
        }
    }
}
