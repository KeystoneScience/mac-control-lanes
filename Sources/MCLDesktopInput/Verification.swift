import AppKit
import ApplicationServices
import MCLContracts

private func boundedRead<Value: Sendable>(_ remaining: Double, _ operation: @escaping @Sendable () async -> Value) async
    -> Value?
{
    guard remaining > 0, !Task.isCancelled else { return nil }
    let (stream, output) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let read = Task {
        if !Task.isCancelled {
            let value = await operation()
            if !Task.isCancelled { output.yield(value) }
        }
        output.finish()
    }
    let timer = Task {
        do {
            try await Task.sleep(for: .seconds(remaining))
            output.finish()
        } catch {}
    }
    defer {
        read.cancel()
        timer.cancel()
        output.finish()
    }
    var iterator = stream.makeAsyncIterator()
    return await iterator.next()
}

extension DesktopInputService {
    func predicates(_ value: JSONValue?) throws -> InputArguments {
        guard let expect = value?.objectValue, !expect.isEmpty else { throw failure(.invalidRequest) }
        try expect.keysOnly("windowExists", "bounds", "elements")
        if let exists = expect["windowExists"] {
            guard let flag = exists.boolValue, flag || expect.count == 1 else { throw failure(.invalidRequest) }
        }
        if let raw = expect["bounds"] {
            guard let box = raw.arrayValue, box.count == 4,
                box.enumerated().allSatisfy({ index, item in
                    guard case .int(let number) = item else { return false }
                    return index < 2 || number > 0
                })
            else { throw failure(.invalidRequest) }
        }
        if let raw = expect["elements"] {
            guard let elements = raw.arrayValue, (1...6).contains(elements.count) else {
                throw failure(.invalidRequest)
            }
            for item in elements {
                guard let pred = item.objectValue, pred.count >= 2, let match = pred["match"]?.objectValue,
                    !match.isEmpty
                else { throw failure(.invalidRequest) }
                try pred.keysOnly("match", "exists", "enabled", "selected", "value")
                try match.keysOnly("id", "role", "label")
                for key in match.keys { _ = try match.string(key) }
                for key in ["exists", "enabled", "selected"] where pred[key] != nil && pred[key]?.boolValue == nil {
                    throw failure(.invalidRequest)
                }
                if pred["exists"]?.boolValue == false && pred.count != 2 { throw failure(.invalidRequest) }
                if let value = pred["value"], !value.isScalar { throw failure(.invalidRequest) }
            }
        }
        return expect
    }
    public func executeVerifyState(arguments args: InputArguments, context: SessionContext) async -> MCPCallResult {
        do {
            try args.keysOnly("window", "expect", "timeoutMs")
            let window = try args.string("window")
            let expect = try predicates(args["expect"])
            let timeout = try args.integer("timeoutMs", range: 100...10000, default: 5000)
            let key = EvidenceKey(scope: InputScope(context), window: window)
            let predicate = try InputDigest.hash(.object(expect))
            let result: (String, String?) -> MCPCallResult = { state, reason in
                var obj: InputArguments = ["state": .string(state)]
                if let reason { obj["reason"] = .string(reason) }
                if state == "satisfied" { obj["receipt"] = .string("verify_" + UUID().uuidString) }
                return .text(state, structured: .object(obj))
            }
            let end = clock.now() + Double(timeout) / 1000
            guard
                let admission = await boundedRead(
                    end - clock.now(),
                    { [driver] in
                        do {
                            try await driver.sessionCheck(context: context)
                            return nil as MCLError?
                        } catch { return error as? MCLError ?? failure(.sessionUnknown) }
                    })
            else {
                try Task.checkCancellation()
                return result("unknown", "deadline")
            }
            if let admission { throw admission }
            try Task.checkCancellation()
            if var debt = debts[key], debt.predicate == nil {
                debt.predicate = predicate
                debts[key] = debt
                return result("unknown", "repeat_exact_predicates")
            }
            let debt = debts[key]
            if let debt, debt.predicate != predicate { return result("unknown", "predicate_mismatch") }
            var last: VerificationSample?
            var state = "unknown"
            let interval = min(0.1, Double(timeout) / 2000)
            repeat {
                try Task.checkCancellation()
                guard
                    let sample = await boundedRead(
                        end - clock.now(),
                        { [driver] in
                            let sample = await driver.sample(window: window, expect: expect, context: context)
                            do {
                                try await driver.sessionCheck(context: context)
                                return sample
                            } catch { return .unknown }
                        })
                else {
                    try Task.checkCancellation()
                    return result("unknown", "deadline")
                }
                try Task.checkCancellation()
                guard debts[key] == debt else { return result("unknown", "evidence_changed") }
                guard clock.now() <= end else { return result("unknown", "deadline") }
                switch sample {
                case .satisfied where last == sample:
                    debts.removeValue(forKey: key)
                    return result("satisfied", nil)
                case .unsatisfied: state = "unsatisfied"
                default: state = "unknown"
                }
                last = sample
                if clock.now() + interval >= end { break }
                try await clock.sleep(interval)
            } while clock.now() <= end
            return result(state, "deadline")
        } catch { return errorResult(error) }
    }
    public func executeWaitForUser(arguments args: InputArguments, context: SessionContext) async -> MCPCallResult {
        do {
            try Task.checkCancellation()
            guard [.desktop, .unified].contains(context.laneKind) else { throw failure(.unauthorized) }
            try args.keysOnly("until", "timeoutSec", "resume")
            let scope = InputScope(context)
            let now = clock.now()
            var wait: Wait
            if args["resume"] != nil {
                let token = try args.string("resume")
                guard args.count == 1, let saved = waits[token], saved.scope == scope else { throw failure(.staleRef) }
                waits.removeValue(forKey: token)
                wait = saved
            } else {
                let total = try args.integer("timeoutSec", range: 1...3600, default: 600)
                let until: InputArguments
                if let raw = args["until"] {
                    guard let objects = raw.objectValue else { throw failure(.invalidRequest) }
                    until = objects
                } else {
                    until = ["kind": .string("idle")]
                }
                switch try until.string("kind") {
                case "idle":
                    try until.keysOnly("kind", "idleSec")
                    _ = try until.integer("idleSec", range: 1...60, default: 8)
                case "window_closed":
                    try until.keysOnly("kind", "window")
                    _ = try until.string("window")
                case "app_frontmost":
                    try until.keysOnly("kind", "bundleId")
                    _ = try until.string("bundleId")
                case "permission_granted":
                    try until.keysOnly("kind", "permission")
                    _ = try until.choice("permission", ["accessibility", "screenRecording", "eventSynthesis"])
                default: throw failure(.invalidRequest)
                }
                wait = Wait(scope: scope, until: until, start: now, deadline: now + Double(total), interacted: false)
            }
            let end = min(now + 300, wait.deadline)
            var met = false
            while clock.now() < end {
                try Task.checkCancellation()
                if wait.until["kind"]?.stringValue == "idle" {
                    let sample = clock.activity()
                    if sample.lastHardwareInput.isFinite, sample.lastHardwareInput > wait.start {
                        wait.interacted = true
                    }
                    met =
                        wait.interacted && sample.lastHardwareInput.isFinite && sample.idle.isFinite
                        && sample.idle >= Double(wait.until["idleSec"]?.intValue ?? 8)
                } else {
                    let until = wait.until
                    met =
                        await boundedRead(
                            end - clock.now(),
                            { [driver] in await driver.signal(until: until, context: context) == true }) == true
                    try Task.checkCancellation()
                }
                if met {
                    met = clock.now() <= end
                    break
                }
                try await clock.sleep(max(0, min(1, end - clock.now())))
            }
            try Task.checkCancellation()
            let status = met ? "completed" : clock.now() >= wait.deadline ? "timeout" : "still_waiting"
            var obj: InputArguments = [
                "status": .string(status), "conditionMet": .bool(met),
                "elapsedSec": .int(Int64(max(0, clock.now() - wait.start))),
            ]
            if status == "still_waiting" {
                waits = waits.filter { $0.value.deadline + 3600 > clock.now() }
                let token = UUID().uuidString
                waits[token] = wait
                obj["resume"] = .string(token)
            }
            return .text(status, structured: .object(obj))
        } catch { return errorResult(error) }
    }
}

extension LiveMacOSInputDriver {
    func windowEvidence(_ handle: String, context: SessionContext) throws -> (Window, [String: Any]?) {
        try sessionCheck(context: context)
        guard var win = windows[InputScope(context)]?[handle], let proc = win.target.process else {
            throw failure(.staleRef)
        }
        if win.ax == nil, let refreshed = currentAXWindow(pid: proc.pid, windowID: win.target.windowID ?? 0) {
            win.ax = refreshed
            windows[InputScope(context)]?[handle] = win
        }
        let matches = try rows().filter { $0[kCGWindowNumber as String] as? UInt32 == win.target.windowID }
        guard !matches.isEmpty else { return (win, nil) }
        guard matches.count == 1, matches.first?[kCGWindowOwnerPID as String] as? Int32 == proc.pid,
            identity(proc.pid) == proc,
            win.ax == nil || Self.windowID(win.ax!) == win.target.windowID
        else { throw failure(.staleRef) }
        return (win, matches.first)
    }
    public func signal(until: InputArguments, context: SessionContext) -> Bool? {
        switch until["kind"]?.stringValue {
        case "permission_granted":
            switch until["permission"]?.stringValue {
            case "accessibility": return AXIsProcessTrusted()
            case "screenRecording": return CGPreflightScreenCaptureAccess()
            case "eventSynthesis": return CGPreflightPostEventAccess()
            default: return nil
            }
        case "app_frontmost":
            guard (try? sessionCheck(context: context)) != nil else { return nil }
            return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == until["bundleId"]?.stringValue
        case "window_closed":
            guard let key = until["window"]?.stringValue, let evidence = try? windowEvidence(key, context: context)
            else { return nil }
            return evidence.1 == nil
        default: return nil
        }
    }
    public func sample(window: String, expect: InputArguments, context: SessionContext) -> VerificationSample {
        do {
            let (win, row) = try windowEvidence(window, context: context)
            guard let row else {
                return expect["windowExists"]?.boolValue == false ? .satisfied("absent:" + window) : .unsatisfied
            }
            if expect["windowExists"]?.boolValue == false { return .unsatisfied }
            var evidence: [JSONValue] = [.string(window)]
            if let box = expect["bounds"]?.arrayValue {
                guard let bounds = bounds(row) else { return .unknown }
                let coords = [bounds.minX, bounds.minY, bounds.width, bounds.height]
                guard zip(coords, box).allSatisfy({ abs($0 - ($1.doubleValue ?? .infinity)) <= 1 }) else {
                    return .unsatisfied
                }
                evidence += coords.map { .double(Double($0)) }
            }
            if let predicates = expect["elements"]?.arrayValue {
                try checkWindow(win, context: context)
                guard let ax = win.ax else { return .unknown }
                let title = read(ax, kAXTitleAttribute) as? String
                var nodes: [AXUIElement] = [ax]
                var seen = Set<AXUIElement>()
                var index = 0
                let deadline = ContinuousClock.now + .milliseconds(250)
                while index < nodes.count {
                    guard index < 256, ContinuousClock.now < deadline else { return .unknown }
                    let node = nodes[index]
                    index += 1
                    guard seen.insert(node).inserted else { continue }
                    var count: CFIndex = 0
                    let status = AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &count)
                    if status == .attributeUnsupported || status == .noValue { continue }
                    guard status == .success, count >= 0, count <= 256 - nodes.count else { return .unknown }
                    if count == 0 { continue }
                    var values: CFArray?
                    guard
                        AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, count, &values)
                            == .success,
                        let children = values as? [AXUIElement], children.count == count
                    else { return .unknown }
                    nodes += children
                }
                for pred in predicates {
                    guard let match = pred["match"]?.objectValue else { return .unknown }
                    var hits: [AXUIElement] = []
                    for node in seen {
                        var matched = true
                        for (field, key) in [
                            ("id", kAXIdentifierAttribute), ("role", kAXRoleAttribute), ("label", kAXTitleAttribute),
                        ] {
                            guard let expected = match[field]?.stringValue else { continue }
                            var raw: CFTypeRef?
                            let status = AXUIElementCopyAttributeValue(node, key as CFString, &raw)
                            guard [.success, .attributeUnsupported, .noValue].contains(status),
                                ContinuousClock.now < deadline
                            else { return .unknown }
                            if expected != raw as? String {
                                matched = false
                                break
                            }
                        }
                        if matched { hits.append(node) }
                    }
                    if hits.count > 1 { return .unknown }
                    if pred["exists"]?.boolValue == false {
                        if !hits.isEmpty { return .unsatisfied }
                        continue
                    }
                    guard let hit = hits.first else { return .unsatisfied }
                    try secureCheck(hit, bundle: win.target.process!.bundleID, title: title)
                    evidence.append(.string(String(CFHash(hit))))
                    for (field, attr) in [
                        ("value", kAXValueAttribute), ("enabled", kAXEnabledAttribute),
                        ("selected", kAXSelectedAttribute),
                    ] {
                        guard let desired = pred[field] else { continue }
                        guard let found = scalar(read(hit, attr)) else { return .unknown }
                        if !desired.matchesInputScalar(found) { return .unsatisfied }
                        evidence.append(found)
                    }
                }
            }
            guard try windowEvidence(window, context: context).1 != nil else { return .unknown }
            return .satisfied(try InputDigest.hash(.array(evidence)))
        } catch { return .unknown }
    }
}
