import AppKit
import ApplicationServices
import MCLContracts

@MainActor public protocol InputSpaceAdapter {
    func list(context: SessionContext) throws -> JSONValue
    func prepareNonFollowingPlacement(window: InputTarget, space: String, context: SessionContext) throws
        -> PreparedInput
}

extension LiveMacOSInputDriver {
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
            return .init(check: check) { fence in
                let board = NSPasteboard.general
                board.clearContents()
                try fence.check()
                try check()
                let accepted = board.setString(text, forType: .string)
                guard accepted, #available(macOS 15.4, *), board.accessBehavior == .alwaysAllow else {
                    return InputEffect(false)
                }
                try fence.check()
                try check()
                return InputEffect(board.string(forType: .string)?.utf16.elementsEqual(text.utf16) == true)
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
            return .init(check: check) { _ in
                _ = app.terminate()
                return InputEffect(app.isTerminated)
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
                try fence.check()
                try focused()
                return InputEffect(
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == proc.pid,
                    interference: .expectedForeground)
            }
        case "window.minimize", "window.restore":
            let desired = operation == "window.minimize"
            guard try canSet(win.ax, kAXMinimizedAttribute) else { throw failure(.unsupported) }
            return .init(check: gate) { _ in
                try self.write(win.ax, kAXMinimizedAttribute, NSNumber(value: desired))
                try gate()
                return InputEffect(self.read(win.ax, kAXMinimizedAttribute) as? Bool == desired)
            }
        case "window.close", "window.zoom":
            let attr = operation == "window.close" ? kAXCloseButtonAttribute : kAXZoomButtonAttribute
            guard let button = element(win.ax, attr), try advertises(button, kAXPressAction) else {
                throw failure(.unsupported)
            }
            let original = try row(target).flatMap(bounds)
            return .init(check: {
                try gate()
                guard let current = self.element(win.ax, attr), CFEqual(current, button),
                    self.read(button, kAXEnabledAttribute) as? Bool == true
                else { throw failure(.staleRef) }
            }) { _ in
                guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
                    throw failure(.outcomeUnknown)
                }
                try self.sessionCheck(context: context)
                let row = try self.row(target)
                if operation == "window.close" { return InputEffect(row == nil) }
                try gate()
                return InputEffect(
                    original != nil && row.flatMap(self.bounds) != nil && original != row.flatMap(self.bounds))
            }
        case "window.geometry":
            guard let geometry = args["geometry"]?.objectValue, let old = try row(target).flatMap(bounds) else {
                throw failure(.visibilityUnverified)
            }
            let position = geometry["x"] != nil || geometry["y"] != nil
            let resize = geometry["width"] != nil || geometry["height"] != nil
            if position, try !canSet(win.ax, kAXPositionAttribute) { throw failure(.unsupported) }
            if resize, try !canSet(win.ax, kAXSizeAttribute) { throw failure(.unsupported) }
            let desired = CGRect(
                x: geometry["x"]?.doubleValue ?? old.minX, y: geometry["y"]?.doubleValue ?? old.minY,
                width: geometry["width"]?.doubleValue ?? old.width,
                height: geometry["height"]?.doubleValue ?? old.height)
            return .init(check: {
                try gate()
                guard try self.row(target).flatMap(self.bounds) == old else { throw failure(.staleRef) }
            }) { fence in
                if position {
                    var origin = desired.origin
                    guard let value = AXValueCreate(.cgPoint, &origin) else { throw failure(.internalError) }
                    try self.write(win.ax, kAXPositionAttribute, value)
                }
                if resize {
                    try fence.check()
                    try gate()
                    var size = desired.size
                    guard let value = AXValueCreate(.cgSize, &size) else { throw failure(.internalError) }
                    try self.write(win.ax, kAXSizeAttribute, value)
                }
                try gate()
                return InputEffect(try self.row(target).flatMap(self.bounds) == desired)
            }
        default: throw failure(.unsupported)
        }
    }
}
