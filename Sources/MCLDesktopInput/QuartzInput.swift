import AppKit
import MCLContracts

enum QuartzChord {
    static let keys: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20,
        "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30,
        "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
        "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        "left": 123, "right": 124, "down": 125, "up": 126, "return": 36, "enter": 36, "keypadenter": 76,
        "esc": 53, "escape": 53, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "forwarddelete": 117,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "f1": 122, "f2": 120, "f3": 99, "f4": 118,
        "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]
    static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "meta": .maskCommand, "ctrl": .maskControl,
        "control": .maskControl, "opt": .maskAlternate, "option": .maskAlternate, "alt": .maskAlternate,
        "shift": .maskShift,
    ]
    static let shifted = Dictionary(uniqueKeysWithValues: zip("~!@#$%^&*()_+{}|:\"<>?", "`1234567890-=[]\\;',./"))

    static func parse(_ chord: String) -> (CGKeyCode, CGEventFlags)? {
        var parts = chord.lowercased().components(separatedBy: "+")
        if chord == "+" || chord.hasSuffix("++") { parts.removeLast(); parts[parts.count - 1] = "+" }
        guard let last = parts.popLast() else { return nil }
        var flags = CGEventFlags()
        for part in parts {
            guard let flag = modifiers[part], !flags.contains(flag) else { return nil }
            flags.insert(flag)
        }
        if let code = keys[last] { return (code, flags) }
        guard last.count == 1, let character = last.first, let base = shifted[character], let code = keys[String(base)]
        else { return nil }
        flags.insert(.maskShift)
        return (code, flags)
    }

    static func events<Event>(_ chord: String, make: (CGKeyCode, Bool, CGEventFlags) -> Event?) -> [Event]? {
        guard let (code, flags) = parse(chord),
            let down = make(code, true, flags), let up = make(code, false, flags)
        else { return nil }
        return [down, up]
    }

    @MainActor static func post<Event>(
        _ events: [Event], keyPair: Bool, gate: () throws -> Void,
        send: (Event) -> Void
    ) throws {
        if keyPair && events.count != 2 { throw failure(.internalError) }
        for event in events { try gate(); send(event) }
    }
}

extension LiveMacOSInputDriver {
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
            guard let chord = action.fields["chord"]?.stringValue,
                let pair = QuartzChord.events(
                    chord,
                    make: { code, down, flags in
                        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                        event?.flags = flags
                        return event
                    })
            else { return nil }
            events = pair
        case .type where foreground:
            guard action.fields["mode"]?.stringValue != "replace", let text = action.fields["text"]?.stringValue,
                (1...20).contains(text.utf16.count),
                !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            let units = Array(text.utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { return nil }
                event.flags = []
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
            if let originalPoint, let at = action.fields["at"] {
                guard observed.point(at) == originalPoint else { throw failure(.staleRef) }
                try self.checkHit(
                    originalPoint, observed: observed, expected: action.ref.flatMap { observed.elements[$0] })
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
            try QuartzChord.post(
                eventList, keyPair: action.intent == .press || action.intent == .type,
                gate: {
                try fence.check()
                try gate()
                if foreground && NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                    throw failure(.busy, "human_intervention")
                }
                try fence.check()
                }, send: { $0.postToPid(pid) })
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
