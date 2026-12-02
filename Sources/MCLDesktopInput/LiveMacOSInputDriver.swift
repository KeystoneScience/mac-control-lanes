import AppKit
import ApplicationServices
import Darwin
import MCLContracts

public struct InputImageGeometry: Sendable {
    let width: Int, height: Int, crop: RectValue?

    public init(width: Int, height: Int, crop: RectValue? = nil) {
        self.width = width
        self.height = height
        self.crop = crop
    }

    public func point(_ token: JSONValue, window: RectValue) -> CGPoint? {
        guard let pair = token.arrayValue, pair.count == 2, let x = pair[0].intValue, let y = pair[1].intValue,
            (0..<max(0, width)).contains(x), (0..<max(0, height)).contains(y)
        else { return nil }
        let region = crop ?? RectValue(x: 0, y: 0, width: window.width, height: window.height)
        guard
            [window.x, window.y, window.width, window.height, region.x, region.y, region.width, region.height]
                .allSatisfy(\.isFinite),
            region.x >= 0, region.y >= 0, region.width > 0, region.height > 0,
            region.x + region.width <= window.width, region.y + region.height <= window.height
        else { return nil }
        let result = CGPoint(
            x: window.x + region.x + (Double(x) + 0.5) / Double(width) * region.width,
            y: window.y + region.y + (Double(y) + 0.5) / Double(height) * region.height)
        return result.x.isFinite && result.y.isFinite ? result : nil
    }
}

/// Issued by a trusted observation adapter, never decoded from MCP arguments.
@MainActor public final class NativeInputObservation {
    public let descriptor: WindowDescriptor
    let window: AXUIElement, responder: AXUIElement
    let elements: [String: AXUIElement], plainTextRefs: Set<String>, expires: ContinuousClock.Instant
    let fresh: @MainActor () -> Bool
    let point: @MainActor (JSONValue) -> CGPoint?
    let qualified: @MainActor (InputAction, DispatchTier) -> Bool
    let witness: @MainActor (InputAction) -> Bool
    let menuPaths: Set<[String]>
    let complete: Bool, isMenu: Bool

    /// `fresh` independently checks the document/editor and geometry epochs, not the window title.
    /// `point` maps a verified current image point or element ref to global Quartz points.
    public init(
        descriptor: WindowDescriptor, window: AXUIElement, responder: AXUIElement, elements: [String: AXUIElement],
        expires: ContinuousClock.Instant, complete: Bool, plainTextRefs: Set<String> = [],
        menuPaths: Set<[String]> = [], imageGeometry: InputImageGeometry? = nil,
        isMenu: Bool = false,
        fresh: @escaping @MainActor () -> Bool, point: @escaping @MainActor (JSONValue) -> CGPoint? = { _ in nil },
        qualified: @escaping @MainActor (InputAction, DispatchTier) -> Bool,
        witness: @escaping @MainActor (InputAction) -> Bool = { _ in false }
    ) {
        self.descriptor = descriptor
        self.window = window
        self.responder = responder
        self.elements = elements
        self.expires = expires
        self.complete = complete
        self.plainTextRefs = plainTextRefs
        self.menuPaths = menuPaths
        self.isMenu = isMenu
        self.fresh = fresh
        self.point = { token in
            if token.arrayValue != nil, let imageGeometry {
                return imageGeometry.point(token, window: descriptor.bounds)
            }
            return point(token)
        }
        self.qualified = qualified
        self.witness = witness
    }

    @MainActor public func point(for token: JSONValue) -> CGPoint? { point(token) }
}

@MainActor public final class LiveMacOSInputDriver: DesktopInputDriverProtocol {
    public typealias DocumentHook = @MainActor (InputAction, NativeInputObservation) throws -> ScopedDocumentEdit?
    let router: any AppRouterProtocol
    let document: DocumentHook?
    let launchQualified: @MainActor (String) -> Bool
    let approval: @MainActor (InputAction, InputBinding, SessionContext) -> Bool
    let spaces: (any InputSpaceAdapter)?
    struct Window {
        let target: InputTarget
        var ax: AXUIElement?
    }
    var receipts: [InputScope: [String: NativeInputObservation]] = [:]
    var windows: [InputScope: [String: Window]] = [:]
    var apps: [InputScope: [String: ProcessIdentity]] = [:]

    static func matches(_ target: InputTarget, descriptor: WindowDescriptor) -> Bool {
        target.handle == descriptor.handle && target.generation == descriptor.generation
            && target.process == descriptor.process
            && target.windowID == descriptor.windowID
    }

    static func sessionError(_ info: [String: Any]?) -> MCLErrorCode? {
        guard let info else { return .sessionUnknown }
        func flag(_ key: String) -> Bool? {
            guard let value = info[key] as? NSNumber, value == 0 || value == 1 else { return nil }
            return value.boolValue
        }
        let lock = "CGSSessionScreenIsLocked"
        if info[lock] != nil {
            guard let locked = flag(lock) else { return .sessionUnknown }
            if locked { return .sessionLocked }
        }
        let console = flag(kCGSessionOnConsoleKey as String), loggedIn = flag(kCGSessionLoginDoneKey as String)
        if console == false || loggedIn == false { return .sessionInactive }
        return console == true && loggedIn == true ? nil : .sessionUnknown
    }

    public init(
        router: any AppRouterProtocol, document: DocumentHook? = nil,
        launchQualified: (@MainActor (String) -> Bool)? = nil, spaces: (any InputSpaceAdapter)? = nil,
        approval: @escaping @MainActor (InputAction, InputBinding, SessionContext) -> Bool = { _, _, _ in false }
    ) {
        self.router = router
        self.document = document
        self.launchQualified = launchQualified ?? { [router] bundle in
            !router.isProtectedSurface(bundleID: bundle, role: nil, subrole: nil, windowTitle: nil)
        }
        self.spaces = spaces ?? NativeSpaceInventory()
        self.approval = approval
    }

    public func registerObservation(receipt: String, observation: NativeInputObservation, context: SessionContext)
        throws
    {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        let desc = observation.descriptor
        guard !receipt.isEmpty, observation.expires > .now, receipts[scope]?[receipt] == nil,
            (observation.isMenu || Self.windowID(observation.window) == desc.windowID), identity(desc.process.pid) == desc.process
        else { throw failure(.staleRef) }
        let target = InputTarget(
            handle: desc.handle, generation: desc.generation, process: desc.process, windowID: desc.windowID)
        windows[scope, default: [:]][desc.handle] = Window(target: target, ax: observation.window)
        receipts[scope, default: [:]] = (receipts[scope] ?? [:]).filter { $0.value.expires > .now }
        receipts[scope, default: [:]][receipt] = observation
    }

    public func registerListedWindows(_ descriptors: [WindowDescriptor], context: SessionContext) throws {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        var axByID: [UInt32: AXUIElement] = [:]
        for descriptor in descriptors {
            guard identity(descriptor.process.pid) == descriptor.process else { throw failure(.staleRef) }
            if axByID[descriptor.windowID] == nil, let ax = currentAXWindow(pid: descriptor.process.pid, windowID: descriptor.windowID) {
                axByID[descriptor.windowID] = ax
            }
            let target = InputTarget(
                handle: descriptor.handle, generation: descriptor.generation, process: descriptor.process, windowID: descriptor.windowID)
            windows[scope, default: [:]][descriptor.handle] = Window(target: target, ax: axByID[descriptor.windowID])
        }
    }

    public func sessionCheck(context: SessionContext) throws {
        guard [.desktop, .unified].contains(context.laneKind) else { throw failure(.unauthorized) }
        func fence(_ code: MCLErrorCode) -> MCLError {
            receipts.removeAll()
            windows.removeAll()
            apps.removeAll()
            return failure(code)
        }
        if let code = Self.sessionError(CGSessionCopyCurrentDictionary() as? [String: Any]) { throw fence(code) }
    }

    func identity(_ pid: pid_t) -> ProcessIdentity? {
        guard pid > 0, let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var proc = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &proc, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride,
            proc.kp_proc.p_pid == pid
        else { return nil }
        let start = proc.kp_proc.p_starttime
        guard start.tv_sec > 0, (0..<1_000_000).contains(start.tv_usec) else { return nil }
        return ProcessIdentity(
            pid: pid, startTimeMicros: UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec), bundleID: bundle)
    }

    func currentAXWindow(pid: pid_t, windowID: UInt32) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        guard let raw = read(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        return raw.first { Self.windowID($0) == windowID }
    }

    typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError
    static let windowFunction: GetWindow? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map
    { unsafeBitCast($0, to: GetWindow.self) }
    static func windowID(_ element: AXUIElement) -> UInt32? {
        var id: UInt32 = 0
        guard windowFunction?(element, &id) == .success, id > 0 else { return nil }
        return id
    }
    func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }
    func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let raw = read(element, name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }
    func canSet(_ element: AXUIElement, _ name: String) throws -> Bool {
        var settable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(element, name as CFString, &settable)
        if status == .attributeUnsupported { return false }
        guard status == .success else { throw failure(.securityUnverified) }
        return settable.boolValue
    }
    func write(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) throws {
        guard AXUIElementSetAttributeValue(element, name as CFString, value) == .success else {
            throw failure(.outcomeUnknown)
        }
    }
    func advertises(_ element: AXUIElement, _ action: String) throws -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { throw failure(.securityUnverified) }
        return (names as? [String])?.contains(action) == true
    }
    func rows() throws -> [[String: Any]] {
        guard let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { throw failure(.visibilityUnverified) }
        return rows
    }
    func row(_ target: InputTarget) throws -> [String: Any]? {
        try rows().first {
            $0[kCGWindowNumber as String] as? UInt32 == target.windowID
                && $0[kCGWindowOwnerPID as String] as? Int32 == target.process?.pid
        }
    }
    func bounds(_ row: [String: Any]) -> CGRect? {
        guard let dict = row[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: dict as CFDictionary)
    }
    func secureCheck(_ element: AXUIElement, bundle: String, title: String?) throws {
        guard let role = read(element, kAXRoleAttribute) as? String else { throw failure(.securityUnverified) }
        var sub: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &sub)
        guard [.success, .noValue, .attributeUnsupported].contains(status) else { throw failure(.securityUnverified) }
        let subrole = sub as? String
        if subrole == "AXSecureTextField" || role == "AXSecureTextField" { throw failure(.secureTextField) }
        guard !router.isProtectedSurface(bundleID: bundle, role: role, subrole: subrole, windowTitle: title) else {
            throw failure(.protectedSurface)
        }
    }

    func checkHit(_ point: CGPoint, observed: NativeInputObservation, expected: AXUIElement? = nil) throws {
        let descriptor = observed.descriptor, box = descriptor.bounds
        guard point.x.isFinite, point.y.isFinite, point.x >= box.x, point.y >= box.y,
            point.x < box.x + box.width, point.y < box.y + box.height
        else { throw failure(.staleRef) }
        var hit: AXUIElement?
        let app = AXUIElementCreateApplication(descriptor.process.pid)
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit,
            let owner = element(hit, kAXWindowAttribute), CFEqual(owner, observed.window),
            expected.map({ CFEqual($0, hit) }) != false
        else { throw failure(.windowTargetUnverified) }
        try secureCheck(hit, bundle: descriptor.process.bundleID, title: read(owner, kAXTitleAttribute) as? String)
    }
    public func resolve(receipt: String, context: SessionContext) throws -> InputBinding {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        guard let observed = receipts[scope]?[receipt], observed.expires > .now,
            let window = windows[scope]?[observed.descriptor.handle],
            Self.matches(window.target, descriptor: observed.descriptor), (window.ax.map { CFEqual($0, observed.window) } ?? false),
            observed.fresh()
        else { throw failure(.staleRef) }
        return InputBinding(target: window.target, receipt: receipt, complete: observed.complete)
    }
    public func validate(_ action: InputAction, binding: InputBinding, context: SessionContext) throws {
        let rebound = try resolve(receipt: binding.receipt, context: context)
        guard AXIsProcessTrusted() else { throw failure(.permissionDenied) }
        guard rebound.target == binding.target, let observed = receipts[InputScope(context)]?[binding.receipt],
            let proc = binding.target.process,
            identity(proc.pid) == proc, observed.isMenu || Self.windowID(observed.window) == binding.target.windowID
        else { throw failure(.staleRef) }
        if observed.isMenu {
            guard action.intent == .menu else { throw failure(.notApplicable) }
        } else {
            try checkWindow(Window(target: binding.target, ax: observed.window), context: context)
        }
        guard let info = try row(binding.target), let box = bounds(info), box.width >= 50, box.height >= 50 else {
            throw failure(.windowShelved)
        }
        let route = router.route(bundleID: proc.bundleID, intent: action.intent)
        let foregroundCapable = route.preferredTiers.contains(.controlledForeground)
        let strictBackgroundKeyboard = !context.allowForeground && action.intent == .type
        if !foregroundCapable || strictBackgroundKeyboard {
            guard info[kCGWindowIsOnscreen as String] as? Bool == true,
                read(observed.window, kAXMinimizedAttribute) as? Bool == false, !observed.descriptor.isShelved
            else { throw failure(.windowShelved) }
        }
        let original = observed.descriptor.bounds
        guard box == CGRect(x: original.x, y: original.y, width: original.width, height: original.height) else {
            throw failure(.staleRef)
        }
        let app = AXUIElementCreateApplication(proc.pid)
        let key = element(app, kAXFocusedWindowAttribute)
        let responder = element(app, kAXFocusedUIElementAttribute)
        let requiresFocusedResponder = !context.allowForeground && action.intent == .type
        if requiresFocusedResponder {
            guard let key, CFEqual(key, observed.window) else { throw failure(.wrongWindowFocused) }
            guard let responder, CFEqual(responder, observed.responder),
                let owner = element(responder, kAXWindowAttribute), CFEqual(owner, key)
            else { throw failure(.wrongElementFocused) }
        }
        let title = read(key ?? observed.window, kAXTitleAttribute) as? String
        try secureCheck(observed.window, bundle: proc.bundleID, title: title)
        if let responder { try secureCheck(responder, bundle: proc.bundleID, title: title) }
        if let ref = action.ref {
            guard let node = observed.elements[ref] else { throw failure(.staleRef) }
            if action.intent == .menu {
                var pid: pid_t = 0
                guard AXUIElementGetPid(node, &pid) == .success, pid == proc.pid,
                    observed.menuPaths.contains(action.fields["path"]?.arrayValue?.compactMap(\.stringValue) ?? [])
                else { throw failure(.staleRef) }
            } else {
                guard let nodeWindow = element(node, kAXWindowAttribute), CFEqual(nodeWindow, observed.window) else {
                    throw failure(.windowTargetUnverified)
                }
            }
            try secureCheck(node, bundle: proc.bundleID, title: title)
            if action.intent == .type && !context.allowForeground && !CFEqual(node, responder) {
                throw failure(.wrongElementFocused)
            }
        }
        for field in ["at", "from", "to"] where action.fields[field]?.arrayValue != nil {
            guard let token = action.fields[field], let point = observed.point(token), box.contains(point) else {
                throw failure(.staleRef)
            }
            if !context.allowForeground || NSWorkspace.shared.frontmostApplication?.processIdentifier == proc.pid {
                try checkHit(point, observed: observed)
            }
        }
    }
    public func approvedSensitiveAction(_ action: InputAction, binding: InputBinding, context: SessionContext) -> Bool {
        approval(action, binding, context)
    }

    public func prepare(_ action: InputAction, tier: DispatchTier, binding: InputBinding, context: SessionContext)
        throws -> PreparedInput?
    {
        try validate(action, binding: binding, context: context)
        guard let observed = receipts[InputScope(context)]?[binding.receipt],
            let bundle = binding.target.process?.bundleID,
            router.route(bundleID: bundle, intent: action.intent).preferredTiers.contains(tier),
            observed.qualified(action, tier)
        else { return nil }
        let check: PreparedInput.Check = {
            try self.validate(action, binding: binding, context: context)
            guard observed.qualified(action, tier) else { throw failure(.unauthorized) }
        }
        let plan: PreparedInput?
        switch tier {
        case .documentCommand:
            guard let edit = try document?(action, observed) else { return nil }
            plan = try edit.plan(observed: observed, action: action, check: check)
        case .accessibility: plan = try axPlan(action, observed: observed, check: check)
        case .pidQuartz, .controlledForeground:
            plan = try eventPlan(action, observed: observed, tier: tier, context: context, check: check)
        }
        guard let plan, tier != .controlledForeground else { return plan }
        return backgroundMonitor(plan, context: context)
    }
    func backgroundMonitor(_ plan: PreparedInput, context: SessionContext) -> PreparedInput {
        Self.backgroundMonitor(plan, check: { try self.sessionCheck(context: context) }, frontmost: {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        })
    }

    static func backgroundMonitor(_ plan: PreparedInput, check: @escaping PreparedInput.Check,
        frontmost: @escaping @MainActor @Sendable () -> pid_t?) -> PreparedInput {
        PreparedInput(check: plan.check) { fence in
            let before = frontmost()
            let effect: InputEffect
            do {
                try fence.check()
                effect = try await plan.write(fence)
            } catch {
                let reason = inputReason(error)
                effect = InputEffect(false, reason: reason, interference: reason == "human_intervention" ? .interferenceDetected : .unknown)
            }
            try check()
            let after = frontmost()
            if effect.interference != .expectedForeground, let before, let after, before != after {
                return InputEffect(false, reason: "focus_changed", interference: .interferenceDetected)
            }
            return InputEffect(
                effect.verified, reason: effect.reason,
                interference: effect.interference != .unknown
                    ? effect.interference : before != nil && after != nil ? .noneObserved : .unknown)
        }
    }
}
