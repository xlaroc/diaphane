import AppKit
import CoreFoundation
import Foundation

enum LaunchpadPinchEvent: Sendable {
    case began(opening: Bool)
    case changed(progress: Double)
    case ended(shouldOpen: Bool)
}

/// Continuously tracks 4- or 5-finger (thumb + 3 or 4 fingers) pinch via MultitouchSupport.
@MainActor
final class LaunchpadPinchGestureMonitor {
    private let settings: AppSettings
    private let onEvent: @MainActor (LaunchpadPinchEvent) -> Void
    private var deviceList: CFArray?
    private var registeredDevices: [UnsafeMutableRawPointer] = []
    private var wakeRestartWorkItem: DispatchWorkItem?
    private var sleepWakeObserverTokens: [NSObjectProtocol] = []

    init(
        settings: AppSettings,
        onEvent: @escaping @MainActor (LaunchpadPinchEvent) -> Void
    ) {
        self.settings = settings
        self.onEvent = onEvent
        setupSleepWakeObservers()
    }

    private func setupSleepWakeObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let sleepEvents: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ]
        for name in sleepEvents {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.wakeRestartWorkItem?.cancel()
                    self.wakeRestartWorkItem = nil
                    pinchBridge.handleLift()
                    self.stopInternal()
                }
            }
            sleepWakeObserverTokens.append(token)
        }

        let wakeEvents: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ]
        for name in wakeEvents {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleWakeRestart()
                }
            }
            sleepWakeObserverTokens.append(token)
        }
    }

    private func scheduleWakeRestart() {
        wakeRestartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.settings.launchpadTrackpadPinchEnabled else { return }
                self.stopInternal()
                self.startDevices()
            }
        }
        wakeRestartWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.60, execute: work)
    }

    func setLaunchpadVisible(_ visible: Bool) {
        pinchBridge.setLaunchpadVisible(visible)
    }

    func apply() {
        guard settings.launchpadTrackpadPinchEnabled else {
            stop()
            return
        }
        guard registeredDevices.isEmpty else { return }
        startDevices()
    }

    private func startDevices() {
        pinchBridge.setHandler { [weak self] event in
            pinchCoalescer.enqueue(event) { event in
                self?.onEvent(event)
            }
        }

        guard let api = MultitouchAPI.shared else { return }
        guard let list = api.createDeviceList()?.takeRetainedValue() else { return }
        deviceList = list

        let count = CFArrayGetCount(list)
        for index in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(list, index) else { continue }
            let device = UnsafeMutableRawPointer(mutating: raw)
            api.registerCallback(device, mtContactCallback)
            api.startDevice(device, 0)
            registeredDevices.append(device)
        }
    }

    private func stopInternal() {
        if let api = MultitouchAPI.shared {
            for device in registeredDevices {
                api.unregisterCallback(device, mtContactCallback)
                api.stopDevice(device)
            }
        }
        registeredDevices.removeAll()
        deviceList = nil
    }

    func stop() {
        wakeRestartWorkItem?.cancel()
        wakeRestartWorkItem = nil
        stopInternal()
        pinchBridge.clear()
    }


}

private typealias MTContactCallback = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32

private final class MultitouchAPI: @unchecked Sendable {
    typealias CreateDeviceListFunc = @convention(c) () -> Unmanaged<CFArray>?
    typealias RegisterCallbackFunc = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
    typealias UnregisterCallbackFunc = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
    typealias StartDeviceFunc = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    typealias StopDeviceFunc = @convention(c) (UnsafeMutableRawPointer) -> Void

    static let shared: MultitouchAPI? = MultitouchAPI()

    let createDeviceList: CreateDeviceListFunc
    let registerCallback: RegisterCallbackFunc
    let unregisterCallback: UnregisterCallbackFunc
    let startDevice: StartDeviceFunc
    let stopDevice: StopDeviceFunc

    private init?() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_LAZY) else { return nil }
        guard
            let sCreate = dlsym(handle, "MTDeviceCreateList"),
            let sRegister = dlsym(handle, "MTRegisterContactFrameCallback"),
            let sUnregister = dlsym(handle, "MTUnregisterContactFrameCallback"),
            let sStart = dlsym(handle, "MTDeviceStart"),
            let sStop = dlsym(handle, "MTDeviceStop")
        else { return nil }

        createDeviceList = unsafeBitCast(sCreate, to: CreateDeviceListFunc.self)
        registerCallback = unsafeBitCast(sRegister, to: RegisterCallbackFunc.self)
        unregisterCallback = unsafeBitCast(sUnregister, to: UnregisterCallbackFunc.self)
        startDevice = unsafeBitCast(sStart, to: StartDeviceFunc.self)
        stopDevice = unsafeBitCast(sStop, to: StopDeviceFunc.self)
    }
}

private final class PinchBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var isLaunchpadOpen = false
    private var startRadius: Float?
    private var prevRadius: Float = 0
    private var prevCx: Float = 0
    private var prevCy: Float = 0
    private var cumulativeDelta: Float = 0
    private var cumulativeDriftX: Float = 0
    private var cumulativeDriftY: Float = 0
    private var lastFingerCount = 0
    private var engaged = false
    private var gestureOpening = true
    private var lastProgress: Double = 0
    private var velocity: Double = 0
    private var lastSampleTime: TimeInterval = 0
    private var lastEndTime: TimeInterval = 0
    private var handler: (@Sendable (LaunchpadPinchEvent) -> Void)?

    func setLaunchpadVisible(_ visible: Bool) {
        lock.lock()
        isLaunchpadOpen = visible
        lock.unlock()
    }

    func setHandler(_ handler: @escaping @Sendable (LaunchpadPinchEvent) -> Void) {
        lock.lock()
        self.handler = handler
        resetLocked()
        lock.unlock()
    }

    func clear() {
        lock.lock()
        handler = nil
        resetLocked()
        lock.unlock()
    }

    private func resetLocked() {
        startRadius = nil
        prevRadius = 0
        prevCx = 0
        prevCy = 0
        cumulativeDelta = 0
        cumulativeDriftX = 0
        cumulativeDriftY = 0
        lastFingerCount = 0
        engaged = false
        velocity = 0
    }

    func handleLift() {
        let events = takeEndEvents()
        for event in events.events {
            events.handler?(event)
        }
    }

    private func takeEndEvents() -> (handler: (@Sendable (LaunchpadPinchEvent) -> Void)?, events: [LaunchpadPinchEvent]) {
        lock.lock()
        defer { lock.unlock() }
        guard engaged else {
            resetLocked()
            return (nil, [])
        }
        let now = ProcessInfo.processInfo.systemUptime
        let effectiveVelocity = (now - lastSampleTime > 0.12) ? 0.0 : velocity
        let projected = lastProgress + effectiveVelocity * 0.14
        let shouldOpen = projected >= 0.45
        let h = handler
        isLaunchpadOpen = shouldOpen
        lastEndTime = now
        resetLocked()
        return (h, [.ended(shouldOpen: shouldOpen)])
    }

    func process(touchesPtr: UnsafeMutableRawPointer, count: Int) {
        let stride = 96
        var points: [(Float, Float)] = []
        points.reserveCapacity(count)
        for i in 0..<count {
            let base = i * stride
            let state = touchesPtr.load(fromByteOffset: base + 20, as: UInt32.self)
            if state == 3 || state == 4 {
                let x = touchesPtr.load(fromByteOffset: base + 32, as: Float.self)
                let y = touchesPtr.load(fromByteOffset: base + 36, as: Float.self)
                points.append((x, y))
            }
        }

        guard points.count >= 4 else {
            handleLift()
            return
        }

        let n = Float(points.count)
        let cx = points.reduce(0) { $0 + $1.0 } / n
        let cy = points.reduce(0) { $0 + $1.1 } / n
        let avgRadius = points.reduce(0) { $0 + hypotf($1.0 - cx, $1.1 - cy) } / n
        let now = ProcessInfo.processInfo.systemUptime

        var emitted: [LaunchpadPinchEvent] = []
        var h: (@Sendable (LaunchpadPinchEvent) -> Void)?

        lock.lock()
        h = handler
        if now - lastEndTime < 0.12 {
            lock.unlock()
            return
        }

        guard let initial = startRadius else {
            if avgRadius > 0.05 {
                startRadius = avgRadius
                prevRadius = avgRadius
                prevCx = cx
                prevCy = cy
                cumulativeDelta = 0
                cumulativeDriftX = 0
                cumulativeDriftY = 0
                lastFingerCount = points.count
                engaged = false
                velocity = 0
                lastSampleTime = now
                lastProgress = isLaunchpadOpen ? 1.0 : 0.0
            }
            lock.unlock()
            return
        }

        if points.count != lastFingerCount {
            prevRadius = avgRadius
            prevCx = cx
            prevCy = cy
            lastFingerCount = points.count
            lastSampleTime = now
            lock.unlock()
            return
        }

        cumulativeDelta += avgRadius - prevRadius
        prevRadius = avgRadius
        cumulativeDriftX += cx - prevCx
        cumulativeDriftY += cy - prevCy
        prevCx = cx
        prevCy = cy

        if !engaged {
            let deadzone: Float = 0.012
            let centroidDrift = hypotf(cumulativeDriftX, cumulativeDriftY)
            let pinchDominates = abs(cumulativeDelta) >= centroidDrift * 0.7
            if pinchDominates, !isLaunchpadOpen, -cumulativeDelta > deadzone {
                engaged = true
                gestureOpening = true
                lastProgress = progressValue(delta: cumulativeDelta, initial: initial, opening: true)
                lastSampleTime = now
                velocity = 0
                emitted = [.began(opening: true), .changed(progress: lastProgress)]
            } else if pinchDominates, isLaunchpadOpen, cumulativeDelta > deadzone {
                engaged = true
                gestureOpening = false
                lastProgress = progressValue(delta: cumulativeDelta, initial: initial, opening: false)
                lastSampleTime = now
                velocity = 0
                emitted = [.began(opening: false), .changed(progress: lastProgress)]
            }
        } else {
            let nextProgress = progressValue(delta: cumulativeDelta, initial: initial, opening: gestureOpening)
            let dt = now - lastSampleTime
            if dt >= 0.012 {
                let instVelocity = min(max((nextProgress - lastProgress) / dt, -6.0), 6.0)
                velocity = velocity * 0.50 + instVelocity * 0.50
                lastSampleTime = now
            }
            lastProgress = nextProgress
            emitted = [.changed(progress: nextProgress)]
        }
        lock.unlock()

        for event in emitted {
            h?(event)
        }
    }

    private func progressValue(delta: Float, initial: Float, opening: Bool) -> Double {
        if opening {
            let fullSpan = max(initial * 0.40, 0.08)
            return min(max(Double(-delta / fullSpan), 0.0), 1.0)
        } else {
            let fullSpan = max(initial * 0.50, 0.08)
            return min(max(1.0 - Double(delta / fullSpan), 0.0), 1.0)
        }
    }
}

private final class PinchEventCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingChanged: Double?
    private var scheduled = false

    func enqueue(_ event: LaunchpadPinchEvent, deliver: @escaping @MainActor @Sendable (LaunchpadPinchEvent) -> Void) {
        switch event {
        case .changed(let progress):
            lock.lock()
            pendingChanged = progress
            let shouldSchedule = !scheduled
            if shouldSchedule { scheduled = true }
            lock.unlock()
            guard shouldSchedule else { return }
            DispatchQueue.main.async {
                self.lock.lock()
                let latest = self.pendingChanged
                self.pendingChanged = nil
                self.scheduled = false
                self.lock.unlock()
                guard let latest else { return }
                MainActor.assumeIsolated {
                    deliver(.changed(progress: latest))
                }
            }
        case .began, .ended:
            lock.lock()
            let flushed = pendingChanged
            pendingChanged = nil
            scheduled = false
            lock.unlock()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let flushed {
                        deliver(.changed(progress: flushed))
                    }
                    deliver(event)
                }
            }
        }
    }
}

private let pinchCoalescer = PinchEventCoalescer()

private let pinchBridge = PinchBridge()

private let mtContactCallback: MTContactCallback = { _, touchesPtr, numFingers, _, _ in
    guard let touchesPtr, numFingers > 0 else {
        pinchBridge.handleLift()
        return 0
    }
    pinchBridge.process(touchesPtr: touchesPtr, count: Int(numFingers))
    return 0
}
