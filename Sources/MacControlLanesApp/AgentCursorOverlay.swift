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
    static let pointerTip = CGPoint(x: 14, y: 14)
    static let pointerCornerRadius: CGFloat = 1.6
    static let borderWidth: CGFloat = 1.5
    static let badgeCornerRadius: CGFloat = 10
    static let badgeHeight: CGFloat = 22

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
        let arrow = Self.pointerPath()

        // Outer crisp white halo + drop shadow (classic macOS pointer silhouette)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        shadow.shadowBlurRadius = 4.5
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.set()

        arrow.lineJoinStyle = .round
        arrow.lineCapStyle = .round
        arrow.lineWidth = Self.borderWidth * 2
        NSColor.white.setStroke()
        arrow.stroke()
        NSGraphicsContext.restoreGraphicsState()

        // Solid color fill on top of outer stroke so the white outline stays crisp and exact-width
        color.setFill()
        arrow.fill()

        // Subtle inner highlight along the leading edge
        NSColor.white.withAlphaComponent(0.22).setStroke()
        arrow.lineWidth = 0.6
        arrow.stroke()

        // Compact rounded pill badge tucked neatly below-right of the pointer tail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (label as NSString).size(withAttributes: attributes)
        let badgeRect = NSRect(
            x: Self.pointerTip.x + 18,
            y: Self.pointerTip.y + 20,
            width: max(64, ceil(textSize.width) + 18),
            height: Self.badgeHeight)
        let badge = NSBezierPath(roundedRect: badgeRect, xRadius: Self.badgeCornerRadius, yRadius: Self.badgeCornerRadius)

        NSGraphicsContext.saveGraphicsState()
        let badgeShadow = NSShadow()
        badgeShadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
        badgeShadow.shadowBlurRadius = 4
        badgeShadow.shadowOffset = NSSize(width: 0, height: -1.5)
        badgeShadow.set()
        color.setFill()
        badge.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.75).setStroke()
        badge.lineWidth = 1.0
        badge.stroke()

        (label as NSString).draw(
            at: NSPoint(x: badgeRect.minX + 9, y: badgeRect.minY + (badgeRect.height - textSize.height) / 2 - 0.5),
            withAttributes: attributes)
    }

    /// Classic macOS pointer arrow pointing top-left at `pointerTip`, with subtly rounded corners.
    static func pointerPath() -> NSBezierPath {
        let s: CGFloat = 1.15
        let ox = pointerTip.x
        let oy = pointerTip.y
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * s, y: oy + y * s)
        }
        // Standard macOS arrow cursor vertices (clockwise from tip, flipped Y-down)
        let vertices: [(point: CGPoint, radius: CGFloat)] = [
            (pt(0.0, 0.0), 0.8),     // Tip (top-left hotspot)
            (pt(13.2, 13.0), 1.6),   // Right wing tip
            (pt(7.6, 13.2), 1.0),    // Inner right notch
            (pt(10.6, 19.4), 1.4),   // Tail bottom-right
            (pt(7.8, 20.7), 1.4),    // Tail bottom-left
            (pt(4.8, 14.5), 1.0),    // Inner left notch
            (pt(0.0, 18.6), 1.6),    // Left bottom wing
        ]
        return roundedPolygonPath(vertices)
    }

    private static func roundedPolygonPath(_ vertices: [(point: CGPoint, radius: CGFloat)]) -> NSBezierPath {
        let count = vertices.count
        guard count >= 3 else { return NSBezierPath() }
        let path = NSBezierPath()
        for i in 0..<count {
            let prev = vertices[(i - 1 + count) % count].point
            let curr = vertices[i].point
            let next = vertices[(i + 1) % count].point
            let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
            let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
            let len1 = hypot(v1.x, v1.y)
            let len2 = hypot(v2.x, v2.y)
            let r = min(vertices[i].radius, len1 * 0.35, len2 * 0.35)
            let start = CGPoint(x: curr.x + (v1.x / len1) * r, y: curr.y + (v1.y / len1) * r)
            let end = CGPoint(x: curr.x + (v2.x / len2) * r, y: curr.y + (v2.y / len2) * r)
            if i == 0 {
                path.move(to: start)
            } else {
                path.line(to: start)
            }
            path.curve(to: end, controlPoint1: curr, controlPoint2: curr)
        }
        path.close()
        return path
    }

    private func animateRipple() {
        wantsLayer = true
        let layer = rippleLayer ?? CAShapeLayer()
        rippleLayer = layer
        let radius: CGFloat = 10
        layer.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
        layer.position = Self.pointerTip
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.path = CGPath(ellipseIn: layer.bounds, transform: nil)
        layer.fillColor = color.withAlphaComponent(0.18).cgColor
        layer.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        layer.lineWidth = 1.75
        layer.opacity = 0
        if layer.superlayer == nil { self.layer?.addSublayer(layer) }

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.35
        scale.toValue = 1.9
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.75
        opacity.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = 0.30
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.removeAnimation(forKey: "agentCursorRipple")
        layer.add(group, forKey: "agentCursorRipple")
    }
}

final class AgentCursorPanel: NSPanel, AgentCursorOverlayWindow {
    static let panelSize = NSSize(width: 240, height: 68)
    private let cursorView = AgentCursorView(frame: NSRect(origin: .zero, size: AgentCursorPanel.panelSize))

    static func frameOrigin(forAppKitPoint appKitPoint: CGPoint) -> NSPoint {
        // cursorView is flipped (origin top-left), while NSPanel frame origin is bottom-left in AppKit coords.
        NSPoint(
            x: appKitPoint.x - AgentCursorView.pointerTip.x,
            y: appKitPoint.y - (panelSize.height - AgentCursorView.pointerTip.y))
    }

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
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
        let origin = Self.frameOrigin(forAppKitPoint: appKitPoint)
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
