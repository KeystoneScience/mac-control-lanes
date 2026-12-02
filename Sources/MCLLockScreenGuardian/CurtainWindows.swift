import AppKit
import CoreGraphics

/// Borderless, opaque, non-activating privacy panel. It can never become key or main, so raising it
/// does not steal keyboard focus or activate the guardian, yet it still swallows clicks so they never
/// reach the apps underneath (`ignoresMouseEvents == false`).
final class CurtainPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Borderless windows must cover the menu bar, notch and Dock: never let AppKit pull the frame
    /// into `visibleFrame`.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Content view that keeps an always-active mouse-moved tracking area, so pointer movement over the
/// curtain is delivered to the (never key, never active) guardian and reaches its local event monitor.
final class CurtainContentView: NSView {
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    // Swallow pointer input: the curtain must never forward a click to an underlying control.
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func mouseMoved(with event: NSEvent) {}
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
    }
}

/// Context handed to `CGDisplayRegisterReconfigurationCallback`. It is retained for exactly as long as the
/// callback is registered; `owner` is only read on the main thread.
private final class ReconfigurationContext: @unchecked Sendable {
    weak var owner: CurtainWindows?
    init(owner: CurtainWindows) { self.owner = owner }
}

private func curtainDisplayReconfigured(
    _ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags, _ userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo else { return }
    let context = Unmanaged<ReconfigurationContext>.fromOpaque(userInfo).takeUnretainedValue()
    let raw = flags.rawValue
    if Thread.isMainThread {
        MainActor.assumeIsolated { context.owner?.handleDisplayReconfiguration(flagsRaw: raw) }
    } else {
        DispatchQueue.main.async { MainActor.assumeIsolated { context.owner?.handleDisplayReconfiguration(flagsRaw: raw) } }
    }
}

/// One opaque curtain per current display, reconciled across hot-plug, mirroring, resolution and wake changes.
///
/// `displaysVerified` is `true` only after every active display was confirmed covered by an on-screen curtain
/// of the right geometry. Any reconfiguration invalidates it *immediately* (before the new layout exists) and
/// it is re-established only by a fresh reconciliation + verification pass.
@MainActor
final class CurtainWindows {
    enum RaiseError: Error, CustomStringConvertible {
        case reconfigurationCallbackFailed(CGError)
        case noDisplays

        var description: String {
            switch self {
            case let .reconfigurationCallbackFailed(error): "display reconfiguration callback registration failed (\(error.rawValue))"
            case .noDisplays: "no displays are available to curtain"
            }
        }
    }

    static let title = "Mac Control Lanes — Automated Session Active"
    static let defaultSubtitle = "Press any key or move the mouse to lock immediately"
    static let background = NSColor(calibratedWhite: 0.06, alpha: 1.0)

    private static let verifyRetryInterval: TimeInterval = 0.1
    private static let maximumVerifyAttempts = 30
    private static let reconcileDebounce: TimeInterval = 0.1

    private(set) var displaysVerified = false
    private(set) var isRaised = false
    /// Called on every verified ↔ unverified transition.
    var onCoverageChange: ((Bool) -> Void)?

    private var panels: [CGDirectDisplayID: CurtainPanel] = [:]
    private var subtitleLabels: [CGDirectDisplayID: NSTextField] = [:]
    private var subtitle: String
    private var screenObserver: (any NSObjectProtocol)?
    private var context: Unmanaged<ReconfigurationContext>?
    private var reconfigurationInFlight = false
    private var reconcileScheduled = false
    private var verifyGeneration = 0

    init(subtitle: String = CurtainWindows.defaultSubtitle) {
        self.subtitle = subtitle
    }

    /// Number of displays currently curtained (one panel per `NSScreen`).
    var coveredDisplayCount: Int { panels.count }

    func raise() throws {
        guard !isRaised else { return }
        guard !NSScreen.screens.isEmpty else { throw RaiseError.noDisplays }
        let retained = Unmanaged.passRetained(ReconfigurationContext(owner: self))
        let status = CGDisplayRegisterReconfigurationCallback(curtainDisplayReconfigured, retained.toOpaque())
        guard status == .success else {
            retained.release()
            throw RaiseError.reconfigurationCallbackFailed(status)
        }
        context = retained
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReconcile() }
        }
        isRaised = true
        reconcile()
    }

    func setStatus(_ text: String) {
        subtitle = text
        for label in subtitleLabels.values { label.stringValue = text }
    }

    /// Unregisters callbacks (before releasing their context), then closes every curtain. Idempotent.
    func teardown() {
        guard isRaised else { return }
        isRaised = false
        onCoverageChange = nil
        displaysVerified = false
        verifyGeneration += 1
        if let context {
            CGDisplayRemoveReconfigurationCallback(curtainDisplayReconfigured, context.toOpaque())
            context.takeUnretainedValue().owner = nil
            context.release()
            self.context = nil
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        for panel in panels.values {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        subtitleLabels.removeAll()
    }

    // MARK: - Reconfiguration

    fileprivate func handleDisplayReconfiguration(flagsRaw: UInt32) {
        guard isRaised else { return }
        let flags = CGDisplayChangeSummaryFlags(rawValue: flagsRaw)
        if flags.contains(.beginConfigurationFlag) {
            // The begin callback is not a usable layout: invalidate now, reconcile only after the end callback.
            reconfigurationInFlight = true
            verifyGeneration += 1
            setVerified(false)
        } else {
            scheduleReconcile()
        }
    }

    private func scheduleReconcile() {
        guard isRaised, !reconcileScheduled else { return }
        reconcileScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reconcileDebounce) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reconcileScheduled = false
                self.reconfigurationInFlight = false
                self.reconcile()
            }
        }
    }

    private func reconcile() {
        guard isRaised else { return }
        var seen = Set<CGDirectDisplayID>()
        var changed = false
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            seen.insert(id)
            if let panel = panels[id] {
                if panel.frame != screen.frame {
                    panel.setFrame(screen.frame, display: true)
                    changed = true
                }
                if !panel.isVisible { changed = true }
                panel.orderFrontRegardless()
            } else {
                let panel = makePanel(for: screen, id: id)
                panels[id] = panel
                panel.orderFrontRegardless()
                changed = true
            }
        }
        for (id, panel) in panels where !seen.contains(id) {
            panel.orderOut(nil)
            panel.close()
            panels[id] = nil
            subtitleLabels[id] = nil
            changed = true
        }
        if changed { setVerified(false) }
        verifyGeneration += 1
        verify(generation: verifyGeneration, attempt: 0)
    }

    private func verify(generation: Int, attempt: Int) {
        guard isRaised, generation == verifyGeneration, !reconfigurationInFlight else { return }
        if coverageIsComplete() {
            setVerified(true)
            return
        }
        setVerified(false)
        guard attempt + 1 < Self.maximumVerifyAttempts else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.verifyRetryInterval) { [weak self] in
            MainActor.assumeIsolated { self?.verify(generation: generation, attempt: attempt + 1) }
        }
    }

    /// Every active display must be covered by a visible, correctly sized curtain that the window server
    /// reports on screen — directly, or through the master of its mirror set.
    private func coverageIsComplete() -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var active = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &active, &count) == .success else { return false }
        active = Array(active.prefix(Int(count)))
        guard !panels.isEmpty else { return false }

        var screenFrames: [CGDirectDisplayID: NSRect] = [:]
        for screen in NSScreen.screens {
            if let id = screen.displayID { screenFrames[id] = screen.frame }
        }
        let onScreen = onScreenWindowNumbers()
        func covered(_ id: CGDirectDisplayID) -> Bool {
            guard let panel = panels[id], let frame = screenFrames[id] else { return false }
            return panel.isVisible && panel.frame == frame && panel.level == .screenSaver
                && onScreen.contains(panel.windowNumber)
        }
        for id in active {
            if covered(id) { continue }
            let master = CGDisplayMirrorsDisplay(id)
            if master != kCGNullDirectDisplay, covered(master) { continue }
            return false
        }
        return true
    }

    private func onScreenWindowNumbers() -> Set<Int> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let pid = Int(getpid())
        var numbers = Set<Int>()
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.intValue == pid,
                let number = (info[kCGWindowNumber as String] as? NSNumber)?.intValue
            else { continue }
            numbers.insert(number)
        }
        return numbers
    }

    private func setVerified(_ verified: Bool) {
        guard verified != displaysVerified else { return }
        displaysVerified = verified
        onCoverageChange?(verified)
    }

    // MARK: - Panel construction

    private func makePanel(for screen: NSScreen, id: CGDirectDisplayID) -> CurtainPanel {
        let panel = CurtainPanel(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = true
        panel.hasShadow = false
        panel.alphaValue = 1.0
        panel.backgroundColor = Self.background
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.canHide = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .none
        panel.setFrame(screen.frame, display: false)

        let content = CurtainContentView(frame: NSRect(origin: .zero, size: screen.frame.size))
        content.wantsLayer = true
        content.layer?.backgroundColor = Self.background.cgColor
        content.autoresizingMask = [.width, .height]

        let icon = NSImageView()
        if let symbol = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 30, weight: .regular)) {
            icon.image = symbol
        }
        icon.contentTintColor = NSColor(calibratedWhite: 0.42, alpha: 1.0)

        let title = NSTextField(labelWithString: Self.title)
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        title.textColor = NSColor(calibratedWhite: 0.9, alpha: 1.0)
        title.alignment = .center

        let status = NSTextField(labelWithString: subtitle)
        status.font = .systemFont(ofSize: 14, weight: .regular)
        status.textColor = NSColor(calibratedWhite: 0.58, alpha: 1.0)
        status.alignment = .center
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 3

        let stack = NSStackView(views: [icon, title, status])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.setCustomSpacing(18, after: icon)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
        ])
        panel.contentView = content
        subtitleLabels[id] = status
        return panel
    }
}
