import AppKit
import MCLContracts

extension LiveMacOSInputDriver {
    func key(_ chord: String) -> (CGKeyCode, CGEventFlags)? {
        let keys: [String: CGKeyCode] = [
            "left": 123, "right": 124, "down": 125, "up": 126, "return": 36, "enter": 36, "escape": 53,
            "tab": 48, "space": 49, "backspace": 51, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        ]
        var parts = chord.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.popLast(), let code = keys[last], parts.isEmpty || parts == ["shift"] else { return nil }
        return (code, parts.isEmpty ? [] : .maskShift)
    }

    func eventPlan(
        _ action: InputAction, observed: NativeInputObservation, tier: DispatchTier,
        check: @escaping PreparedInput.Check
    ) throws -> PreparedInput? {
        let desc = observed.descriptor
        let pid = desc.process.pid
        let foreground = tier == .controlledForeground
        guard CGPreflightPostEventAccess() else { throw failure(.permissionDenied) }
        var events: [CGEvent] = []
        var point: CGPoint?
        switch action.intent {
        case .press:
            guard let chord = action.fields["chord"]?.stringValue, let (code, flags) = key(chord) else { return nil }
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return nil }
                event.flags = flags
                events.append(event)
            }
        case .type where foreground:
            guard action.fields["mode"]?.stringValue != "replace", let text = action.fields["text"]?.stringValue,
                (1...20).contains(text.utf16.count),
                !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            let units = Array(text.utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { return nil }
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                events.append(event)
            }
        case .click, .scroll:
            guard let at = action.fields["at"], let location = observed.point(at) else { return nil }
            point = location
            if action.intent == .scroll {
                let dir = action.fields["dir"]?.stringValue
                let ticks = Int32(action.fields["ticks"]?.intValue ?? 3)
                let vertical = dir == "up" ? ticks : dir == "down" ? -ticks : 0
                let horizontal = dir == "left" ? ticks : dir == "right" ? -ticks : 0
                guard
                    let event = CGEvent(
                        scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal,
                        wheel3: 0)
                else { return nil }
                event.location = location
                events = [event]
            } else {
                let button: CGMouseButton
                let types: [CGEventType]
                switch action.fields["button"]?.stringValue {
                case "right":
                    button = .right
                    types = [.rightMouseDown, .rightMouseUp]
                case "middle":
                    button = .center
                    types = [.otherMouseDown, .otherMouseUp]
                default:
                    button = .left
                    types = [.leftMouseDown, .leftMouseUp]
                }
                for count in 1...(action.fields["count"]?.intValue ?? 1) {
                    for type in types {
                        guard
                            let event = CGEvent(
                                mouseEventSource: nil, mouseType: type, mouseCursorPosition: location,
                                mouseButton: button)
                        else { return nil }
                        event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                        events.append(event)
                    }
                }
            }
            for event in events {
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(desc.windowID))
                event.setIntegerValueField(
                    .mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(desc.windowID))
            }
        default: return nil
        }
        let eventList = events
        let originalPoint = point
        let gate: PreparedInput.Check = {
            try check()
            guard CGPreflightPostEventAccess() else { throw failure(.permissionDenied) }
            if let originalPoint, let at = action.fields["at"], observed.point(at) != originalPoint {
                throw failure(.staleRef)
            }
        }
        return PreparedInput(check: gate) { fence in
            let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if foreground {
                guard NSRunningApplication(processIdentifier: pid)?.activate(options: []) == true else {
                    throw failure(.outcomeUnknown)
                }
                try fence.check()
                try gate()
            }
            for event in eventList {
                try fence.check()
                try gate()
                if foreground && NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                    throw failure(.busy, "human_intervention")
                }
                try fence.check()
                event.postToPid(pid)
            }
            try fence.check()
            try gate()
            let after = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if after != (foreground ? pid : before) {
                return InputEffect(false, reason: "focus_changed", interference: .interferenceDetected)
            }
            return InputEffect(observed.witness(action), interference: foreground ? .expectedForeground : .noneObserved)
        }
    }
}
