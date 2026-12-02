import AppKit
import Foundation
import MCLContracts
import MCLDesktopInput

enum AgentCursorAction: Equatable {
    case viewing
    case click
    case typing
    case press(String)
    case scroll
    case drag
    case hover
    case menu
    case ax
    case setValue
    case selectText
    case manage(String)

    var suffix: String {
        switch self {
        case .viewing: return "Viewing"
        case .click: return "Click"
        case .typing: return "Typing"
        case .press(let chord): return chord.isEmpty ? "Press" : chord
        case .scroll: return "Scroll"
        case .drag: return "Drag"
        case .hover: return "Hover"
        case .menu: return "Menu"
        case .ax: return "AX"
        case .setValue: return "Set Value"
        case .selectText: return "Select Text"
        case .manage(let label): return label
        }
    }

    var hasRipple: Bool {
        switch self {
        case .click, .drag, .press, .scroll, .ax: return true
        case .viewing, .typing, .hover, .menu, .setValue, .selectText, .manage: return false
        }
    }
}
struct AgentCursorEvent {
    let context: SessionContext
    let action: AgentCursorAction
    let point: CGPoint?
    let secondaryPoint: CGPoint?

    init(context: SessionContext, action: AgentCursorAction, point: CGPoint?, secondaryPoint: CGPoint? = nil) {
        self.context = context
        self.action = action
        self.point = point
        self.secondaryPoint = secondaryPoint
    }
}

@MainActor protocol AgentCursorOverlaySink: AnyObject {
    func display(_ event: AgentCursorEvent)
    func retire(_ context: SessionContext)
}

@MainActor
final class AgentCursorPalette {
    struct Assignment {
        let slot: Int
        let color: NSColor
    }

    static let hexValues = [
        "#2563EB", "#7C3AED", "#0891B2", "#16A34A",
        "#DB2777", "#EA580C", "#D97706", "#E11D48",
    ]

    private var assignments: [InputScope: Int] = [:]

    var activeCount: Int { assignments.count }

    func assignment(for scope: InputScope) -> Assignment {
        let slot = assignments[scope] ?? allocate(scope)
        return Assignment(slot: slot, color: Self.color(for: slot))
    }

    func slot(for scope: InputScope) -> Int? { assignments[scope] }

    func retire(_ scope: InputScope) {
        assignments.removeValue(forKey: scope)
    }

    private func allocate(_ scope: InputScope) -> Int {
        let used = Set(assignments.values)
        var slot = 0
        while used.contains(slot) { slot += 1 }
        assignments[scope] = slot
        return slot
    }

    private static func color(for slot: Int) -> NSColor {
        if slot < hexValues.count { return color(hex: hexValues[slot]) }
        let hue = CGFloat((slot * 47) % 360) / 360
        return NSColor(calibratedHue: hue, saturation: 0.78, brightness: 0.88, alpha: 1)
    }

    static func color(hex: String) -> NSColor {
        let value = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard value.count == 6, let raw = UInt32(value, radix: 16) else { return .systemBlue }
        return NSColor(
            calibratedRed: CGFloat((raw >> 16) & 0xff) / 255,
            green: CGFloat((raw >> 8) & 0xff) / 255,
            blue: CGFloat(raw & 0xff) / 255,
            alpha: 1)
    }
}

enum AgentCursorCoordinates {
    static func appKitPoint(fromQuartz point: CGPoint, primaryDisplayHeight: CGFloat) -> CGPoint {
        let x = point.x.isFinite ? point.x : 0
        let y = point.y.isFinite && primaryDisplayHeight.isFinite ? primaryDisplayHeight - point.y : 0
        return CGPoint(x: x, y: y)
    }
}

@MainActor protocol AgentCursorOverlayWindow: AnyObject {
    func show(atQuartz point: CGPoint, primaryDisplayHeight: CGFloat, color: NSColor, label: String, ripple: Bool)
    func hide(animated: Bool)
}

final class AgentCursorView: NSView {
    static let pointerTip = CGPoint(x: 9, y: 59)
    static let pointerCornerRadius: CGFloat = 3
    static let borderWidth: CGFloat = 1.5
    static let badgeCornerRadius: CGFloat = 10
    static let badgeHeight: CGFloat = 24

    private var color: NSColor = .systemBlue
    private var label = "Agent 1"
    private var rippleLayer: CAShapeLayer?

    override var isFlipped: Bool { true }

    func update(color: NSColor, label: String, ripple: Bool) {
        self.color = color
        self.label = label
        needsDisplay = true
        if ripple { animateRipple() }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let arrow = pointerPath()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 5
        shadow.shadowOffset = NSSize(width: 1, height: 2)
        shadow.set()
        color.withAlphaComponent(0.96).setFill()
        arrow.fill()
        NSShadow().set()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        arrow.lineWidth = Self.borderWidth
        arrow.stroke()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (label as NSString).size(withAttributes: attributes)
        let badgeRect = NSRect(
            x: Self.pointerTip.x + 16,
            y: Self.pointerTip.y + 4,
            width: max(70, textSize.width + 18),
            height: Self.badgeHeight)
        let badge = NSBezierPath(roundedRect: badgeRect, xRadius: Self.badgeCornerRadius, yRadius: Self.badgeCornerRadius)
        color.withAlphaComponent(0.88).setFill()
        badge.fill()
        NSColor.white.withAlphaComponent(0.48).setStroke()
        badge.lineWidth = 0.75
        badge.stroke()
        (label as NSString).draw(
            at: NSPoint(x: badgeRect.minX + 9, y: badgeRect.minY + (badgeRect.height - textSize.height) / 2),
            withAttributes: attributes)
    }

    private func pointerPath() -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: Self.pointerTip)
        path.curve(to: NSPoint(x: 15, y: 53), controlPoint1: NSPoint(x: 9.4, y: 58.8), controlPoint2: NSPoint(x: 11.8, y: 56.2))
        path.line(to: NSPoint(x: 27, y: 42))
        path.curve(to: NSPoint(x: 31, y: 42), controlPoint1: NSPoint(x: 28.5, y: 42), controlPoint2: NSPoint(x: 29.8, y: 42.1))
        path.line(to: NSPoint(x: 39, y: 40))
        path.curve(to: NSPoint(x: 42, y: 38), controlPoint1: NSPoint(x: 40.5, y: 39.7), controlPoint2: NSPoint(x: 41.2, y: 38.7))
        path.curve(to: NSPoint(x: 40, y: 34), controlPoint1: NSPoint(x: 42.1, y: 37.1), controlPoint2: NSPoint(x: 41.5, y: 35.2))
        path.line(to: NSPoint(x: 28, y: 25))
        path.curve(to: NSPoint(x: 25, y: 26), controlPoint1: NSPoint(x: 27.1, y: 24.8), controlPoint2: NSPoint(x: 25.8, y: 25.2))
        path.line(to: NSPoint(x: 18, y: 42))
        path.curve(to: NSPoint(x: 15, y: 43), controlPoint1: NSPoint(x: 16.9, y: 42.3), controlPoint2: NSPoint(x: 15.8, y: 42.6))
        path.close()
        return path
    }

    private func animateRipple() {
        wantsLayer = true
        let layer = rippleLayer ?? CAShapeLayer()
        rippleLayer = layer
        layer.frame = bounds
        layer.path = CGPath(ellipseIn: NSRect(x: Self.pointerTip.x - 8, y: Self.pointerTip.y - 8, width: 16, height: 16), transform: nil)
        layer.fillColor = NSColor.clear.cgColor
        layer.strokeColor = NSColor.white.withAlphaComponent(0.82).cgColor
        layer.lineWidth = 2
        if layer.superlayer == nil { self.layer?.addSublayer(layer) }

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.45
        scale.toValue = 2.15
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.45
        opacity.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = 0.32
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(group, forKey: "agentCursorRipple")
    }
}

final class AgentCursorPanel: NSPanel, AgentCursorOverlayWindow {
    private static let size = NSSize(width: 230, height: 92)
    private static let tipOffset = NSPoint(x: AgentCursorView.pointerTip.x, y: AgentCursorView.pointerTip.y)
    private let cursorView = AgentCursorView(frame: NSRect(origin: .zero, size: AgentCursorPanel.size))

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        sharingType = .none
        alphaValue = AgentCursorOverlayManager.defaultOpacity
        contentView = cursorView
    }

    func show(atQuartz point: CGPoint, primaryDisplayHeight: CGFloat, color: NSColor, label: String, ripple: Bool) {
        let appKitPoint = AgentCursorCoordinates.appKitPoint(fromQuartz: point, primaryDisplayHeight: primaryDisplayHeight)
        let origin = NSPoint(x: appKitPoint.x - Self.tipOffset.x, y: appKitPoint.y - Self.tipOffset.y)
        cursorView.update(color: color, label: label, ripple: ripple)
        if isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().setFrameOrigin(origin)
            }
        } else {
            setFrameOrigin(origin)
            alphaValue = AgentCursorOverlayManager.defaultOpacity
            orderFrontRegardless()
        }
    }

    func hide(animated: Bool) {
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                animator().alphaValue = 0
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled else { return }
                self?.orderOut(nil)
                self?.alphaValue = AgentCursorOverlayManager.defaultOpacity
            }
        } else {
            orderOut(nil)
            alphaValue = AgentCursorOverlayManager.defaultOpacity
        }
    }
}

@MainActor
final class AgentCursorOverlayManager: AgentCursorOverlaySink {
    static let defaultOpacity: CGFloat = 0.78
    static let inactivityTimeout: TimeInterval = 5.0
    static let shared = AgentCursorOverlayManager()
    static var defaultSink: (any AgentCursorOverlaySink)? { shared }

    private static let persistenceKey = "MCLShowAgentCursors"
    private struct CursorState {
        let assignment: AgentCursorPalette.Assignment
        var window: (any AgentCursorOverlayWindow)?
    }

    private let defaults: UserDefaults
    private let windowFactory: @MainActor () -> (any AgentCursorOverlayWindow)?
    private let primaryDisplayHeight: CGFloat
    private let inactivityTimeout: TimeInterval
    private let palette: AgentCursorPalette
    private var states: [InputScope: CursorState] = [:]
    private var fadeTasks: [InputScope: Task<Void, Never>] = [:]
    private var enabledObservers: [UUID: (Bool) -> Void] = [:]

    var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            defaults.set(isEnabled, forKey: Self.persistenceKey)
            if !isEnabled { dismissAll() }
            for observer in enabledObservers.values { observer(isEnabled) }
        }
    }

    var activeSessionCount: Int { states.count }
    var visibleSessionCount: Int { states.values.filter { $0.window != nil }.count }
    var assignedSlotCount: Int { palette.activeCount }

    convenience init(
        defaults: UserDefaults = .standard,
        windowFactory: @escaping @MainActor () -> (any AgentCursorOverlayWindow)? = AgentCursorOverlayManager.defaultWindow,
        primaryDisplayHeight: CGFloat = AgentCursorOverlayManager.defaultPrimaryDisplayHeight,
        inactivityTimeout: TimeInterval = AgentCursorOverlayManager.inactivityTimeout)
    {
        self.init(
            defaults: defaults,
            windowFactory: windowFactory,
            primaryDisplayHeight: primaryDisplayHeight,
            inactivityTimeout: inactivityTimeout,
            palette: AgentCursorPalette())
    }

    init(
        defaults: UserDefaults,
        windowFactory: @escaping @MainActor () -> (any AgentCursorOverlayWindow)?,
        primaryDisplayHeight: CGFloat,
        inactivityTimeout: TimeInterval,
        palette: AgentCursorPalette)
    {
        self.defaults = defaults
        defaults.register(defaults: [Self.persistenceKey: true])
        self.windowFactory = windowFactory
        self.primaryDisplayHeight = primaryDisplayHeight
        self.inactivityTimeout = inactivityTimeout
        self.palette = palette
        isEnabled = defaults.object(forKey: Self.persistenceKey) as? Bool ?? true
    }

    var enabled: Bool {
        get { isEnabled }
        set { isEnabled = newValue }
    }

    func setEnabled(_ value: Bool) { isEnabled = value }

    @discardableResult
    func observeEnabled(_ callback: @escaping (Bool) -> Void) -> UUID {
        let id = UUID()
        enabledObservers[id] = callback
        callback(isEnabled)
        return id
    }

    func removeEnabledObserver(_ id: UUID) { enabledObservers.removeValue(forKey: id) }

    func slot(for context: SessionContext) -> Int? { palette.slot(for: InputScope(context)) }

    func display(_ event: AgentCursorEvent) {
        guard isEnabled, let point = event.point else { return }
        let scope = InputScope(event.context)
        let assignment: AgentCursorPalette.Assignment
        if let state = states[scope] {
            assignment = state.assignment
        } else {
            assignment = palette.assignment(for: scope)
            states[scope] = CursorState(assignment: assignment, window: nil)
        }
        let window = states[scope]?.window ?? windowFactory()
        states[scope]?.window = window
        let label = "Agent \(assignment.slot + 1) · \(event.action.suffix)"
        window?.show(
            atQuartz: point,
            primaryDisplayHeight: primaryDisplayHeight,
            color: assignment.color,
            label: label,
            ripple: event.action.hasRipple)
        if let secondaryPoint = event.secondaryPoint, let window {
            Task { @MainActor [weak self, weak window] in
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, self.isEnabled, self.states[scope]?.window != nil, !Task.isCancelled else { return }
                window?.show(
                    atQuartz: secondaryPoint,
                    primaryDisplayHeight: self.primaryDisplayHeight,
                    color: assignment.color,
                    label: label,
                    ripple: false)
            }
        }
        scheduleFade(for: scope)
    }

    func retire(_ context: SessionContext) {
        let scope = InputScope(context)
        fadeTasks.removeValue(forKey: scope)?.cancel()
        states.removeValue(forKey: scope)?.window?.hide(animated: false)
        palette.retire(scope)
    }

    private func dismissAll() {
        let scopes = Array(states.keys)
        for scope in scopes {
            fadeTasks.removeValue(forKey: scope)?.cancel()
            states[scope]?.window?.hide(animated: false)
            palette.retire(scope)
        }
        states.removeAll()
    }

    private func scheduleFade(for scope: InputScope) {
        fadeTasks.removeValue(forKey: scope)?.cancel()
        let timeout = max(0, inactivityTimeout)
        fadeTasks[scope] = Task { @MainActor [weak self] in
            if timeout > 0 { try? await Task.sleep(for: .seconds(timeout)) }
            guard !Task.isCancelled else { return }
            self?.fade(scope)
        }
    }

    private func fade(_ scope: InputScope) {
        states[scope]?.window?.hide(animated: true)
        states[scope]?.window = nil
        fadeTasks.removeValue(forKey: scope)
    }

    private static var defaultPrimaryDisplayHeight: CGFloat {
        CGFloat(CGDisplayBounds(CGMainDisplayID()).height)
    }

    private static func defaultWindow() -> (any AgentCursorOverlayWindow)? {
        guard !isTestEnvironment else { return nil }
        return AgentCursorPanel()
    }

    private static var isTestEnvironment: Bool {
        ProcessInfo.processInfo.environment["MCL_STATE_DIR"] != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSApp == nil
            || CommandLine.arguments.contains("--self-test")
    }
}
