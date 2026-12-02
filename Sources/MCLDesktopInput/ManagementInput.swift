import AppKit
import ApplicationServices
import MCLContracts

@MainActor public protocol InputSpaceAdapter {
    func list(context: SessionContext) throws -> JSONValue
    func prepareNonFollowingPlacement(window: InputTarget, space: String, context: SessionContext) throws
        -> PreparedInput
}

struct WindowGeometryEdit {
    let old: CGRect, desired: CGRect
    init(_ fields: InputArguments, old: CGRect) throws {
        try fields.keysOnly("x", "y", "width", "height")
        guard !fields.isEmpty, [old.origin.x, old.origin.y, old.size.width, old.size.height].allSatisfy(\.isFinite),
            old.size.width > 0, old.size.height > 0
        else { throw failure(.invalidRequest) }
        for key in fields.keys {
            _ = try fields.integer(
                key, range: (["width", "height"].contains(key) ? 1 : Int(Int32.min))...Int(Int32.max), default: 0)
        }
        self.old = old
        desired = CGRect(
            x: fields["x"]?.doubleValue ?? old.origin.x, y: fields["y"]?.doubleValue ?? old.origin.y,
            width: fields["width"]?.doubleValue ?? old.width, height: fields["height"]?.doubleValue ?? old.height)
    }

    @MainActor func plan(
        check: @escaping PreparedInput.Check, bounds: @escaping @MainActor @Sendable () throws -> CGRect?,
        move: @escaping @MainActor @Sendable (CGPoint) throws -> Void,
        resize: @escaping @MainActor @Sendable (CGSize) throws -> Void
    ) -> PreparedInput {
        let gate: PreparedInput.Check = {
            try check()
            guard try bounds() == old else { throw failure(.staleRef) }
        }
        return PreparedInput(check: gate) { fence in
            if desired.origin != old.origin { try move(desired.origin) }
            if desired.size != old.size {
                if desired.origin != old.origin {
                    guard
                        try await settledInput(
                            fence,
                            matches: {
                                try check()
                                guard let current = try bounds(), current.size == old.size else {
                                    throw failure(.staleRef)
                                }
                                return current.origin == desired.origin
                            })
                    else { return InputEffect(false) }
                }
                try check()
                guard try bounds() == CGRect(origin: desired.origin, size: old.size) else { throw failure(.staleRef) }
                try fence.check()
                try resize(desired.size)
            }
            return try await InputEffect(
                settledInput(fence) {
                    try check(); return try bounds() == desired
                })
        }
    }
}

@MainActor func clipboardWritePlan(
    text: String, check: @escaping PreparedInput.Check,
    changeCount: @escaping @MainActor @Sendable () -> Int, clear: @escaping @MainActor @Sendable () -> Int,
    set: @escaping @MainActor @Sendable (String) -> Bool, read: @escaping @MainActor @Sendable () -> String?
) -> PreparedInput {
    let original = changeCount()
    return PreparedInput(check: {
        try check()
        guard changeCount() == original else { throw failure(.busy, "human_intervention") }
    }) { fence in
        let version = clear()
        try check()
        try fence.check()
        guard changeCount() == version else { throw failure(.busy, "human_intervention") }
        guard set(text) else { return InputEffect(false) }
        let written = changeCount()
        try check()
        try fence.check()
        let matches = read()?.utf16.elementsEqual(text.utf16) == true
        return InputEffect(matches && changeCount() == written)
    }
}

extension LiveMacOSInputDriver {
    static func closeWitnessSettled(
        matchPIDs: [Int32?], expectedPID: pid_t, processStillMatches: Bool,
        currentAXWindowID: UInt32?, expectedWindowID: UInt32
    ) throws -> Bool {
        if matchPIDs.isEmpty { return true }
        guard matchPIDs.count == 1, matchPIDs[0] == expectedPID, processStillMatches else {
            throw failure(.staleRef)
        }
        // AppKit tears down the NSWindow AXUIElement ~10-30ms before WindowServer removes the CGWindowID.
        // Keep polling while the same process's dying window is still fading out; fail closed if AX points elsewhere.
        if currentAXWindowID == nil || currentAXWindowID == expectedWindowID { return false }
        throw failure(.staleRef)
    }

    func protected(_ bundle: String) throws {
        if router.isProtectedSurface(bundleID: bundle, role: nil, subrole: nil, windowTitle: nil) {
            throw failure(.protectedSurface)
        }
    }
    func appToken(_ process: ProcessIdentity, scope: InputScope) -> String {
        if let key = apps[scope]?.first(where: { $0.value == process })?.key { return key }
        let key = "app_" + UUID().uuidString
        apps[scope, default: [:]][key] = process
        return key
    }
    func listWindows(_ scope: InputScope, process: ProcessIdentity?, generation: UInt64) throws -> JSONValue {
        guard AXIsProcessTrusted() else { throw failure(.permissionDenied) }
        var results: [JSONValue] = []
        var byPID: [pid_t: [AXUIElement]] = [:]
        for row in try rows() {
            guard let id = row[kCGWindowNumber as String] as? UInt32,
                let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                row[kCGWindowLayer as String] as? Int == 0, process == nil || process?.pid == pid,
                let owner = identity(pid), process == nil || process == owner
            else { continue }
            if byPID[pid] == nil {
                byPID[pid] = read(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
            }
            guard let ax = byPID[pid]?.first(where: { Self.windowID($0) == id }) else { continue }
            let prior = windows[scope]?.values.first {
                $0.target.windowID == id && $0.target.process == owner && CFEqual($0.ax, ax)
            }
            let target =
                prior?.target
                ?? InputTarget(handle: "win_" + UUID().uuidString, generation: generation, process: owner, windowID: id)
            windows[scope, default: [:]][target.handle] = Window(target: target, ax: ax)
            results.append(
                .object([
                    "window": .string(target.handle), "app": .string(appToken(owner, scope: scope)),
                    "bundleId": .string(owner.bundleID),
                ]))
        }
        return .array(results)
    }
    public func readManagement(_ args: InputArguments, context: SessionContext) throws -> JSONValue {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        switch try args.string("op") {
        case "app.list":
            return .array(
                NSWorkspace.shared.runningApplications.compactMap { app in
                    guard let proc = identity(app.processIdentifier) else { return nil }
                    return .object(["app": .string(appToken(proc, scope: scope)), "bundleId": .string(proc.bundleID)])
                })
        case "window.list":
            let proc = args["app"]?.stringValue.flatMap { apps[scope]?[$0] }
            if args["app"] != nil, proc == nil || proc != proc.flatMap({ identity($0.pid) }) {
                throw failure(.staleRef)
            }
            return try listWindows(scope, process: proc, generation: context.generation)
        case "space.list":
            if let spaces { return try spaces.list(context: context) }
            throw failure(.unsupported, "no qualified Space inventory adapter")
        case "clipboard.read":
            guard context.allowForeground, context.allowClipboard else { throw failure(.permissionDenied) }
            guard #available(macOS 15.4, *), NSPasteboard.general.accessBehavior == .alwaysAllow else {
                throw failure(.permissionDenied)
            }
            return NSPasteboard.general.string(forType: .string).map(JSONValue.string) ?? .null
        default: throw failure(.invalidRequest)
        }
    }
    public func manageTarget(_ args: InputArguments, context: SessionContext) throws -> InputTarget {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        if let key = args["window"]?.stringValue {
            guard let win = windows[scope]?[key], let proc = win.target.process, identity(proc.pid) == proc,
                Self.windowID(win.ax) == win.target.windowID
            else { throw failure(.staleRef) }
            try protected(proc.bundleID)
            return win.target
        }
        switch try args.string("op") {
        case "app.quit":
            let key = try args.string("app")
            guard let proc = apps[scope]?[key], identity(proc.pid) == proc else { throw failure(.staleRef) }
            try protected(proc.bundleID)
            return InputTarget(handle: key, generation: context.generation, process: proc)
        case "app.launch":
            let bundle = try args.string("app")
            try protected(bundle)
            return InputTarget(handle: "launch:" + bundle, generation: context.generation)
        case "clipboard.write": return InputTarget(handle: "clipboard", generation: context.generation)
        default: throw failure(.invalidRequest)
        }
    }
    func checkWindow(_ win: Window, context: SessionContext) throws {
        try sessionCheck(context: context)
        guard AXIsProcessTrusted() else { throw failure(.permissionDenied) }
        guard let proc = win.target.process, identity(proc.pid) == proc, Self.windowID(win.ax) == win.target.windowID,
            try row(win.target) != nil
        else { throw failure(.staleRef) }
        try secureCheck(win.ax, bundle: proc.bundleID, title: read(win.ax, kAXTitleAttribute) as? String)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(win.ax, "AXSheets" as CFString, &value)
        if status == .attributeUnsupported || status == .noValue { return }
        guard status == .success, let sheets = value as? [AXUIElement], sheets.isEmpty else {
            throw failure(.protectedSurface)
        }
    }
    public func prepareManagement(_ args: InputArguments, target: InputTarget, context: SessionContext) throws
        -> PreparedInput
    {
        let plan = try managementPlan(args, target: target, context: context)
        return args["op"]?.stringValue == "window.focus" ? plan : backgroundMonitor(plan, context: context)
    }
    private func managementPlan(_ args: InputArguments, target: InputTarget, context: SessionContext) throws
        -> PreparedInput
    {
        let operation = try args.string("op")
        let check: PreparedInput.Check = {
            guard try self.manageTarget(args, context: context) == target else { throw failure(.staleRef) }
        }
        switch operation {
        case "clipboard.write":
            guard context.allowClipboard, context.allowForeground else { throw failure(.permissionDenied) }
            let text = try args.string("text", empty: true, max: 16384)
            let board = NSPasteboard.general
            return clipboardWritePlan(
                text: text, check: check, changeCount: { board.changeCount },
                clear: { board.clearContents() }, set: { board.setString($0, forType: .string) }
            ) {
                guard #available(macOS 15.4, *), board.accessBehavior == .alwaysAllow else { return nil }
                return board.string(forType: .string)
            }
        case "app.launch":
            let bundle = try args.string("app")
            let running = {
                NSRunningApplication.runningApplications(withBundleIdentifier: bundle).contains { !$0.isTerminated }
            }
            if running() {
                return .init(check: {
                    try check()
                    guard running() else { throw failure(.staleRef) }
                }) { _ in InputEffect(true, reason: "already_running") }
            }
            guard launchQualified(bundle), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle),
                Bundle(url: url)?.bundleIdentifier == bundle
            else { throw failure(.unsupported, "requires_user_launch") }
            return .init(check: {
                try check()
                guard self.launchQualified(bundle), !running() else { throw failure(.staleRef) }
            }) { _ in
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.createsNewApplicationInstance = false
                config.promptsUserIfNeeded = false
                let launched = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
                try self.sessionCheck(context: context)
                return InputEffect(
                    launched.bundleIdentifier == bundle && !launched.isTerminated, reason: "process_only")
            }
        case "app.quit":
            guard let proc = target.process, let app = NSRunningApplication(processIdentifier: proc.pid) else {
                throw failure(.staleRef)
            }
            return .init(check: check) { fence in
                guard app.terminate() else { return InputEffect(false) }
                return try await InputEffect(
                    settledInput(fence, timeout: 1.5, maxAttempts: 75) {
                        try self.sessionCheck(context: context); return app.isTerminated
                    })
            }
        default: break
        }
        guard let win = windows[InputScope(context)]?[target.handle], let proc = target.process else {
            throw failure(.staleRef)
        }
        let gate: PreparedInput.Check = {
            try check()
            try self.checkWindow(win, context: context)
        }
        try gate()
        switch operation {
        case "window.place":
            guard let spaces else { throw failure(.unsupported, "no qualified non-following Space adapter") }
            let plan = try spaces.prepareNonFollowingPlacement(
                window: target, space: args.string("space"), context: context)
            return .init(
                check: {
                    try gate()
                    try plan.check()
                }, write: plan.write)
        case "window.focus":
            let app = AXUIElementCreateApplication(proc.pid)
            guard let responder = element(app, kAXFocusedUIElementAttribute) else {
                throw failure(.wrongElementFocused)
            }
            let focused: PreparedInput.Check = {
                try gate()
                guard let focus = self.element(app, kAXFocusedWindowAttribute), CFEqual(focus, win.ax) else {
                    throw failure(.wrongWindowFocused)
                }
                guard let node = self.element(app, kAXFocusedUIElementAttribute), CFEqual(node, responder),
                    let owner = self.element(node, kAXWindowAttribute), CFEqual(owner, win.ax)
                else { throw failure(.wrongElementFocused) }
                try self.secureCheck(node, bundle: proc.bundleID, title: nil)
            }
            return .init(check: focused) { fence in
                guard NSRunningApplication(processIdentifier: proc.pid)?.activate(options: []) == true else {
                    throw failure(.outcomeUnknown)
                }
                return try await InputEffect(
                    settledInput(fence) {
                        try focused()
                        return NSWorkspace.shared.frontmostApplication?.processIdentifier == proc.pid
                    }, interference: .expectedForeground)
            }
        case "window.minimize", "window.restore":
            let desired = operation == "window.minimize"
            guard try canSet(win.ax, kAXMinimizedAttribute) else { throw failure(.unsupported) }
            return .init(check: gate) { fence in
                try self.write(win.ax, kAXMinimizedAttribute, NSNumber(value: desired))
                return try await InputEffect(
                    settledInput(fence) {
                        try gate()
                        return self.read(win.ax, kAXMinimizedAttribute) as? Bool == desired
                    })
            }
        case "window.close", "window.zoom":
            let attr = operation == "window.close" ? kAXCloseButtonAttribute : kAXZoomButtonAttribute
            guard let button = element(win.ax, attr) else { throw failure(.unsupported) }
            let original = try row(target).flatMap(bounds)
            guard
                let plan = try advertisedAction(
                    check: {
                try gate()
                        guard let current = self.element(win.ax, attr), CFEqual(current, button) else {
                            throw failure(.staleRef)
                        }
                    }, enabled: { self.read(button, kAXEnabledAttribute) as? Bool == true },
                    advertised: { try self.advertises(button, kAXPressAction) },
                    perform: {
                guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
                    throw failure(.outcomeUnknown)
                }
                    },
                    settleTimeout: operation == "window.close" ? 1.5 : 0.10,
                    settleAttempts: operation == "window.close" ? 75 : 5,
                    witness: {
                        if operation == "window.close" {
                            try self.sessionCheck(context: context)
                            guard let expectedID = win.target.windowID else { throw failure(.staleRef) }
                            let matches = try self.rows().filter { $0[kCGWindowNumber as String] as? UInt32 == expectedID }
                            return try Self.closeWitnessSettled(
                                matchPIDs: matches.map { $0[kCGWindowOwnerPID as String] as? Int32 },
                                expectedPID: proc.pid,
                                processStillMatches: self.identity(proc.pid) == proc,
                                currentAXWindowID: Self.windowID(win.ax),
                                expectedWindowID: expectedID)
                        }
                        let row = try self.windowEvidence(target.handle, context: context).1
                        try gate()
                        guard let original, let current = row.flatMap(self.bounds) else { return false }
                        return original != current
                    })
            else { throw failure(.unsupported) }
            return plan
        case "window.geometry":
            guard let geometry = args["geometry"]?.objectValue, let old = try row(target).flatMap(bounds) else {
                throw failure(.visibilityUnverified)
            }
            let edit = try WindowGeometryEdit(geometry, old: old)
            if edit.desired.origin != old.origin, try !canSet(win.ax, kAXPositionAttribute) {
                throw failure(.unsupported)
            }
            if edit.desired.size != old.size, try !canSet(win.ax, kAXSizeAttribute) { throw failure(.unsupported) }
            return edit.plan(
                check: gate, bounds: { try self.row(target).flatMap(self.bounds) },
                move: { point in
                    var origin = point
                    guard let value = AXValueCreate(.cgPoint, &origin) else { throw failure(.internalError) }
                    try self.write(win.ax, kAXPositionAttribute, value)
                },
                resize: { dimensions in
                    var size = dimensions
                    guard let value = AXValueCreate(.cgSize, &size) else { throw failure(.internalError) }
                    try self.write(win.ax, kAXSizeAttribute, value)
                })
        default: throw failure(.unsupported)
        }
    }
}
