import AppKit
import CoreGraphics

/// Context handed to the C event-tap callback; retained while the tap exists, `owner` read on main only.
private final class TapContext: @unchecked Sendable {
    weak var owner: HidDetector?
    init(owner: HidDetector) { self.owner = owner }
}

private func hidEventTapCallback(
    _ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let context = Unmanaged<TapContext>.fromOpaque(refcon).takeUnretainedValue()
    let rawType = type.rawValue
    let isPointer = type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged
    let dx = isPointer ? Double(event.getIntegerValueField(.mouseEventDeltaX)) : 0
    let dy = isPointer ? Double(event.getIntegerValueField(.mouseEventDeltaY)) : 0
    let sourcePID = pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID))
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            context.owner?.observeTap(rawType: rawType, deltaX: dx, deltaY: dy, sourcePID: sourcePID)
        }
    } else {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                context.owner?.observeTap(rawType: rawType, deltaX: dx, deltaY: dy, sourcePID: sourcePID)
            }
        }
    }
    return Unmanaged.passUnretained(event)
}

/// Physical-activity stop signal for the guardian.
///
/// Production (`--arm`) requires Input Monitoring and a live listen-only session event tap; NSEvent monitors are
/// layered on top as defense in depth. Tap disablement (timeout or user input) is itself treated as activity:
/// a stop signal that may have gone deaf must fail closed. The interactive test mode may fall back to NSEvent
/// monitors plus HID idle-time polling, and ignores sub-3 px pointer jitter during the first 150 ms.
///
/// None of these sources can certify a human; they only provide a best-effort trigger to stop and relock.
@MainActor
final class HidDetector {
    enum Mode: Equatable {
        case production
        case interactiveTest
    }

    enum Backend: String, Codable, Sendable {
        case eventTap = "event-tap"
        case eventMonitors = "nsevent-monitors"
    }

    enum ArmResult: Equatable {
        case armed(Backend)
        case permissionDenied
        case tapUnavailable
    }

    static let jitterGrace: Duration = .milliseconds(150)
    static let jitterThreshold: Double = 3

    private static let watchedTypes: [CGEventType] = [
        .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved, .scrollWheel,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
    ]
    private static let monitorMask: NSEvent.EventTypeMask = [
        .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved, .scrollWheel,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
    ]

    let mode: Mode
    /// Synthetic input posted by exactly this (verified parent broker) process is not treated as activity.
    /// `nil` (the default) means every observed event trips.
    let ignoredSourcePID: pid_t?
    private let onActivity: (String) -> Void
    private(set) var backend: Backend?
    /// Backend that was armed most recently (kept after `stop()` for reporting).
    private(set) var lastBackend: Backend?
    private(set) var fired = false
    private var armedAt: ContinuousClock.Instant?
    private var armedUptime: TimeInterval = 0
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var tapContext: Unmanaged<TapContext>?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var idlePoll: Timer?
    private var tapHealthTimer: Timer?

    init(mode: Mode, ignoredSourcePID: pid_t? = nil, onActivity: @escaping (String) -> Void) {
        self.mode = mode
        self.ignoredSourcePID = ignoredSourcePID
        self.onActivity = onActivity
    }

    var isActive: Bool { backend != nil && !fired }

    static var inputMonitoringGranted: Bool { CGPreflightListenEventAccess() }

    func arm() -> ArmResult {
        if let backend { return .armed(backend) }
        let permitted = Self.inputMonitoringGranted
        if mode == .production && !permitted { return .permissionDenied }
        armedAt = .now
        armedUptime = ProcessInfo.processInfo.systemUptime

        var selected: Backend?
        if permitted, installTap() { selected = .eventTap }
        if selected == nil && mode == .production {
            armedAt = nil
            return .tapUnavailable
        }
        installMonitors()
        if selected == nil {
            // Interactive fallback only: keyboard monitors may be deaf without Input Monitoring, so also poll the
            // aggregate HID idle time for key presses (no event identity, no permission prompt).
            startIdlePolling()
            selected = .eventMonitors
        }
        let armed = selected ?? .eventMonitors
        backend = armed
        lastBackend = armed
        return .armed(armed)
    }

    func stop() {
        idlePoll?.invalidate()
        idlePoll = nil
        tapHealthTimer?.invalidate()
        tapHealthTimer = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil
        tapSource = nil
        if let tapContext {
            tapContext.takeUnretainedValue().owner = nil
            tapContext.release()
            self.tapContext = nil
        }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        backend = nil
    }

    // MARK: - Sources

    private func installTap() -> Bool {
        let mask = Self.watchedTypes.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        let context = Unmanaged.passRetained(TapContext(owner: self))
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: hidEventTapCallback, userInfo: context.toOpaque()),
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        else {
            context.release()
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        guard CGEvent.tapIsEnabled(tap: tap) else {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(tap)
            context.release()
            return false
        }
        self.tap = tap
        tapSource = source
        tapContext = context
        // Disablement is normally reported through the callback; this also catches a silently invalidated port.
        tapHealthTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkTapHealth() }
        }
        return true
    }

    private func installMonitors() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.monitorMask) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.monitorMask) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
            return event
        }
    }

    private func startIdlePolling() {
        idlePoll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollIdleTime() }
        }
    }

    // MARK: - Observation

    fileprivate func observeTap(rawType: UInt32, deltaX: Double, deltaY: Double, sourcePID: pid_t) {
        guard isActive else { return }
        if rawType == CGEventType.tapDisabledByTimeout.rawValue {
            trip("event tap disabled by timeout")
            return
        }
        if rawType == CGEventType.tapDisabledByUserInput.rawValue {
            trip("event tap disabled by user input")
            return
        }
        guard let type = CGEventType(rawValue: rawType) else { return }
        consider(name: Self.name(for: type), isPointerMove: Self.isPointerMove(type), deltaX: deltaX, deltaY: deltaY,
                 sourcePID: sourcePID)
    }

    private func observe(_ event: NSEvent) {
        guard isActive else { return }
        let isMove = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(event.type)
        let sourcePID = event.cgEvent.map { pid_t(truncatingIfNeeded: $0.getIntegerValueField(.eventSourceUnixProcessID)) } ?? 0
        consider(name: Self.name(for: event.type), isPointerMove: isMove,
                 deltaX: isMove ? Double(event.deltaX) : 0, deltaY: isMove ? Double(event.deltaY) : 0, sourcePID: sourcePID)
    }

    private func consider(name: String, isPointerMove: Bool, deltaX: Double, deltaY: Double, sourcePID: pid_t) {
        if let ignoredSourcePID, sourcePID != 0, sourcePID == ignoredSourcePID { return }
        if mode == .interactiveTest, isPointerMove, let armedAt, ContinuousClock.now - armedAt < Self.jitterGrace,
            max(abs(deltaX), abs(deltaY)) < Self.jitterThreshold {
            return
        }
        trip(name)
    }

    private func checkTapHealth() {
        guard isActive, let tap else { return }
        if !CFMachPortIsValid(tap) {
            trip("event tap invalidated")
        } else if !CGEvent.tapIsEnabled(tap: tap) {
            trip("event tap disabled")
        }
    }

    private func pollIdleTime() {
        guard isActive else { return }
        let sinceArm = ProcessInfo.processInfo.systemUptime - armedUptime
        let sinceKey = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        if sinceKey + 0.02 < sinceArm { trip("keyDown") }
    }

    private func trip(_ reason: String) {
        guard !fired else { return }
        fired = true
        onActivity(reason)
    }

    // MARK: - Names (event classes only; key codes and characters are never recorded)

    private static func isPointerMove(_ type: CGEventType) -> Bool {
        type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged
    }

    private static func name(for type: CGEventType) -> String {
        switch type {
        case .keyDown: "keyDown"
        case .flagsChanged: "flagsChanged"
        case .leftMouseDown: "leftMouseDown"
        case .rightMouseDown: "rightMouseDown"
        case .otherMouseDown: "otherMouseDown"
        case .mouseMoved: "mouseMoved"
        case .scrollWheel: "scrollWheel"
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: "mouseDragged"
        default: "input(\(type.rawValue))"
        }
    }

    private static func name(for type: NSEvent.EventType) -> String {
        switch type {
        case .keyDown: "keyDown"
        case .flagsChanged: "flagsChanged"
        case .leftMouseDown: "leftMouseDown"
        case .rightMouseDown: "rightMouseDown"
        case .otherMouseDown: "otherMouseDown"
        case .mouseMoved: "mouseMoved"
        case .scrollWheel: "scrollWheel"
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: "mouseDragged"
        default: "input(\(type.rawValue))"
        }
    }
}
