import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Darwin
import Foundation

// MARK: - SkyLight / Private SPI (dynamic dlsym, graceful fallback)

private enum SkyLightBridge {
    private typealias ResolvePSNFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    private typealias ResolvePIDFn = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<pid_t>) -> Int32
    private typealias PostEventRecordFn = @convention(c) (UnsafeRawPointer, UnsafeRawPointer) -> Int32
    private typealias PostToPidFn = @convention(c) (pid_t, CGEvent) -> Void
    private typealias SetWindowLocFn = @convention(c) (CGEvent, CGPoint) -> Void

    private static let skyLight = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let appServices = dlopen(
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)

    private static let postToPidFn: PostToPidFn? = {
        guard let skyLight, let sym = dlsym(skyLight, "SLEventPostToPid") else { return nil }
        return unsafeBitCast(sym, to: PostToPidFn.self)
    }()

    private static let setWindowLocationFn: SetWindowLocFn? = {
        guard let skyLight else { return nil }
        for name in ["SLEventSetWindowLocation", "CGEventSetWindowLocation"] {
            if let sym = dlsym(skyLight, name) {
                return unsafeBitCast(sym, to: SetWindowLocFn.self)
            }
        }
        return nil
    }()

    private static let postRecordFn: PostEventRecordFn? = {
        guard let skyLight, let sym = dlsym(skyLight, "SLPSPostEventRecordTo") else { return nil }
        return unsafeBitCast(sym, to: PostEventRecordFn.self)
    }()

    private static let resolvePSNFn: ResolvePSNFn? = {
        guard let appServices, let sym = dlsym(appServices, "GetProcessForPID") else { return nil }
        return unsafeBitCast(sym, to: ResolvePSNFn.self)
    }()

    private static let resolvePIDFn: ResolvePIDFn? = {
        guard let appServices, let sym = dlsym(appServices, "GetProcessPID") else { return nil }
        return unsafeBitCast(sym, to: ResolvePIDFn.self)
    }()

    static func post(_ event: CGEvent, to pid: pid_t) {
        if let fn = postToPidFn {
            fn(pid, event)
        } else {
            event.postToPid(pid)
        }
    }

    static func setWindowLocation(_ event: CGEvent, point: CGPoint) {
        if let fn = setWindowLocationFn {
            fn(event, point)
        }
    }

    /// Sends a target-only activation event record to one PID/window without
    /// changing the frontmost application or window z-order.
    @discardableResult
    static func activateWindowTargetOnly(pid: pid_t, windowID: CGWindowID) -> Bool {
        guard let resolvePSN = resolvePSNFn,
              let resolvePID = resolvePIDFn,
              let postRecord = postRecordFn
        else {
            return false
        }
        var psn: [UInt32] = [0, 0]
        let r1 = psn.withUnsafeMutableBytes { resolvePSN(pid, $0.baseAddress!) }
        var revPid: pid_t = 0
        let r2 = psn.withUnsafeBytes { resolvePID($0.baseAddress!, &revPid) }
        guard r1 == 0, r2 == 0, revPid == pid else { return false }

        var record = [UInt8](repeating: 0, count: 0xF8)
        record[0x04] = 0xF8
        record[0x08] = 0x0D
        record[0x8A] = 0x01
        for byte in 0..<4 {
            record[0x3C + byte] = UInt8(truncatingIfNeeded: windowID >> (byte * 8))
        }
        let status = psn.withUnsafeBytes { recipient in
            record.withUnsafeBytes { event in
                postRecord(recipient.baseAddress!, event.baseAddress!)
            }
        }
        return status == 0
    }
}

// MARK: - Core Operations

private final class HelperEngine {
    private let lock = NSLock()
    private var axEnabledPids: Set<pid_t> = []
    private let dryRun: Bool = ProcessInfo.processInfo.environment["MCL_HELPER_TEST_DRY_RUN"] == "1"

    private func hasEventPermission() -> Bool {
        dryRun || AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    func isProcessAlive(_ pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    func frontmostPid() -> pid_t {
        NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    }

    func isStageManagerEnabled() -> Bool {
        guard let val = CFPreferencesCopyAppValue(
            "GloballyEnabled" as CFString,
            "com.apple.WindowManager" as CFString)
        else { return false }
        if let num = val as? NSNumber {
            return num.boolValue
        }
        return false
    }

    func intersectsAnyDisplay(_ rect: CGRect) -> Bool {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success, count > 0 else {
            return true
        }
        for i in 0..<Int(count) {
            if CGDisplayBounds(displays[i]).intersects(rect) {
                return true
            }
        }
        return false
    }

    func windowInfo(pid: pid_t, windowID: CGWindowID) -> (bounds: CGRect, onScreen: Bool)? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = list.first,
              let ownerPid = info[kCGWindowOwnerPID as String] as? Int32,
              ownerPid == pid,
              let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
        else {
            return nil
        }
        let onScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
        return (bounds, onScreen)
    }

    /// Detects missing, tiny/thumbnail, off-screen, or Stage Manager-shelved windows.
    /// Returns nil if the target is visible on-stage, or an error payload otherwise.
    func checkWindowVisibility(pid: pid_t, windowID: CGWindowID?) -> [String: Any]? {
        if let wid = windowID {
            guard let info = windowInfo(pid: pid, windowID: wid) else {
                return ["ok": false, "error": "window_not_found"]
            }
            let b = info.bounds
            let onDisplay = intersectsAnyDisplay(b)
            if b.width < 50 || b.height < 50 || !info.onScreen || !onDisplay {
                return [
                    "ok": false,
                    "error": "window_shelved",
                    "pid": Int(pid),
                    "windowId": Int(wid),
                    "onScreen": info.onScreen,
                    "stageManager": isStageManagerEnabled(),
                    "bounds": ["x": b.minX, "y": b.minY, "width": b.width, "height": b.height],
                    "reason": "Target window is off-stage or shelved (Stage Manager, minimized, or on another Space); background input would be dropped.",
                ]
            }
            return nil
        }

        // No explicit windowId: check if the process has normal windows and all are off-stage/shelved.
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var normalCount = 0
        var onScreenCount = 0
        for info in list {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32, ownerPid == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let b = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  b.width >= 50, b.height >= 50
            else { continue }
            normalCount += 1
            let onScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
            if onScreen && intersectsAnyDisplay(b) {
                onScreenCount += 1
            }
        }
        if normalCount > 0 && onScreenCount == 0 {
            return [
                "ok": false,
                "error": "window_shelved",
                "pid": Int(pid),
                "onScreen": false,
                "stageManager": isStageManagerEnabled(),
                "reason": "All windows for target process are off-stage or shelved (Stage Manager, minimized, or on another Space); background input would be dropped.",
            ]
        }
        return nil
    }

    func handle(_ req: [String: Any]) -> [String: Any] {
        guard let op = req["op"] as? String else {
            return ["ok": false, "error": "missing op"]
        }
        switch op {
        case "status":
            lock.lock()
            let cached = Array(axEnabledPids).sorted()
            lock.unlock()
            return [
                "ok": true,
                "trusted": AXIsProcessTrusted(),
                "postEvent": CGPreflightPostEventAccess(),
                "pid": Int(getpid()),
                "cachedPids": cached.map { Int($0) },
            ]

        case "enable-ax":
            guard let rawPid = req["pid"] as? Int, rawPid > 0 else {
                return ["ok": false, "error": "invalid pid"]
            }
            return enableAX(pid: pid_t(rawPid))

        case "click":
            guard let rawPid = req["pid"] as? Int, rawPid > 0,
                  let rawWid = req["windowId"] as? Int, rawWid > 0,
                  let x = (req["x"] as? Double) ?? (req["x"] as? Int).map(Double.init),
                  let y = (req["y"] as? Double) ?? (req["y"] as? Int).map(Double.init)
            else {
                return ["ok": false, "error": "click requires pid, windowId, x, y"]
            }
            let button = (req["button"] as? String) ?? "left"
            let count = max(1, min(3, (req["count"] as? Int) ?? 1))
            return backgroundClick(
                pid: pid_t(rawPid),
                windowID: CGWindowID(rawWid),
                point: CGPoint(x: x, y: y),
                button: button,
                count: count)

        case "type":
            guard let rawPid = req["pid"] as? Int, rawPid > 0,
                  let text = req["text"] as? String
            else {
                return ["ok": false, "error": "type requires pid and text"]
            }
            let wid = (req["windowId"] as? Int).flatMap { $0 > 0 ? CGWindowID($0) : nil }
            let method = (req["method"] as? String)?.lowercased()
            return backgroundType(pid: pid_t(rawPid), windowID: wid, text: text, preferredMethod: method)

        case "key":
            guard let rawPid = req["pid"] as? Int, rawPid > 0,
                  let chord = req["chord"] as? String, !chord.isEmpty
            else {
                return ["ok": false, "error": "key requires pid and chord"]
            }
            let wid = (req["windowId"] as? Int).flatMap { $0 > 0 ? CGWindowID($0) : nil }
            return backgroundKey(pid: pid_t(rawPid), windowID: wid, chord: chord)

        default:
            return ["ok": false, "error": "unknown op: \(op)"]
        }
    }

    private func enableAX(pid: pid_t) -> [String: Any] {
        guard AXIsProcessTrusted() else {
            return ["ok": false, "error": "accessibility_not_granted"]
        }
        guard isProcessAlive(pid) else {
            lock.lock()
            axEnabledPids.remove(pid)
            lock.unlock()
            return ["ok": false, "error": "process_not_running"]
        }

        lock.lock()
        let already = axEnabledPids.contains(pid)
        lock.unlock()
        if already {
            return ["ok": true, "cached": true, "pid": Int(pid)]
        }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let manualErr = AXUIElementSetAttributeValue(
            app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let enhancedErr = AXUIElementSetAttributeValue(
            app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        lock.lock()
        axEnabledPids.insert(pid)
        if axEnabledPids.count > 256 {
            axEnabledPids = axEnabledPids.filter { isProcessAlive($0) }
        }
        lock.unlock()

        return [
            "ok": true,
            "cached": false,
            "pid": Int(pid),
            "manualError": Int(manualErr.rawValue),
            "enhancedError": Int(enhancedErr.rawValue),
        ]
    }

    private func backgroundClick(
        pid: pid_t,
        windowID: CGWindowID,
        point: CGPoint,
        button: String,
        count: Int) -> [String: Any]
    {
        guard hasEventPermission() else {
            return ["ok": false, "error": "accessibility_not_granted"]
        }
        guard isProcessAlive(pid) else {
            return ["ok": false, "error": "process_not_running"]
        }
        if let visErr = checkWindowVisibility(pid: pid, windowID: windowID) {
            return visErr
        }
        guard let info = windowInfo(pid: pid, windowID: windowID) else {
            return ["ok": false, "error": "window_not_found"]
        }
        let bounds = info.bounds

        let (downType, upType, cgButton, buttonNum): (CGEventType, CGEventType, CGMouseButton, Int64)
        switch button.lowercased() {
        case "right":
            (downType, upType, cgButton, buttonNum) = (.rightMouseDown, .rightMouseUp, .right, 1)
        case "middle":
            (downType, upType, cgButton, buttonNum) = (.otherMouseDown, .otherMouseUp, .center, 2)
        default:
            (downType, upType, cgButton, buttonNum) = (.leftMouseDown, .leftMouseUp, .left, 0)
        }

        let beforeFront = frontmostPid()
        let windowPoint = CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
        let targetFocused = SkyLightBridge.activateWindowTargetOnly(pid: pid, windowID: windowID)
        usleep(12_000)

        func stampAndPost(_ type: CGEventType, clickState: Int64) {
            guard let ev = CGEvent(
                mouseEventSource: nil,
                mouseType: type,
                mouseCursorPosition: point,
                mouseButton: cgButton)
            else { return }
            ev.setIntegerValueField(.mouseEventButtonNumber, value: buttonNum)
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
            // Stamp target window ID (field 91) and window-local coordinates.
            if let winField = CGEventField(rawValue: 91) {
                ev.setIntegerValueField(winField, value: Int64(windowID))
            }
            SkyLightBridge.setWindowLocation(ev, point: windowPoint)
            SkyLightBridge.post(ev, to: pid)
        }

        stampAndPost(.mouseMoved, clickState: 0)
        usleep(10_000)
        for i in 1...count {
            stampAndPost(downType, clickState: Int64(i))
            usleep(12_000)
            stampAndPost(upType, clickState: Int64(i))
            if i < count { usleep(25_000) }
        }
        let afterFront = frontmostPid()
        let activated = (afterFront == pid && beforeFront != pid)
        let frontmostUnchanged = (afterFront == beforeFront)
        return [
            "ok": true,
            "pid": Int(pid),
            "windowId": Int(windowID),
            "activated": activated,
            "frontmostUnchanged": frontmostUnchanged,
            "targetFocused": targetFocused,
            "count": count,
        ]
    }

    /// Fastest typing path: insert text directly into the focused AX text element
    /// via AXSelectedText or AXValue + AXSelectedTextRange splice.
    private func tryAXType(pid: pid_t, text: String) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        _ = enableAX(pid: pid)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)

        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let rawFocused = focusedRef,
              CFGetTypeID(rawFocused) == AXUIElementGetTypeID()
        else { return nil }
        let focused = rawFocused as! AXUIElement
        AXUIElementSetMessagingTimeout(focused, 0.25)

        var roleRef: CFTypeRef?
        let role: String = (AXUIElementCopyAttributeValue(focused, kAXRoleAttribute as CFString, &roleRef) == .success)
            ? ((roleRef as? String) ?? "")
            : ""
        let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField", "AXWebArea"]

        // Path A: AXSelectedText replaces selection / inserts at caret instantaneously.
        var selSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute as CFString, &selSettable) == .success,
           selSettable.boolValue,
           (role.isEmpty || textRoles.contains(role))
        {
            if AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
                return "ax_selected_text"
            }
        }

        // Path B: AXValue splice at AXSelectedTextRange (for native text controls where AXSelectedText is read-only).
        let strictTextRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]
        var valSettable: DarwinBoolean = false
        if strictTextRoles.contains(role),
           AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &valSettable) == .success,
           valSettable.boolValue
        {
            var curRef: CFTypeRef?
            let curStr: NSString = (AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &curRef) == .success)
                ? ((curRef as? NSString) ?? "")
                : ""
            var rangeRef: CFTypeRef?
            var selRange = CFRange(location: 0, length: 0)
            var hasRange = false
            if AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
               let rawRange = rangeRef,
               CFGetTypeID(rawRange) == AXValueGetTypeID()
            {
                let axVal = rawRange as! AXValue
                if AXValueGetType(axVal) == .cfRange, AXValueGetValue(axVal, .cfRange, &selRange) {
                    hasRange = true
                }
            }
            if hasRange, selRange.location >= 0, selRange.length >= 0,
               selRange.location + selRange.length <= curStr.length
            {
                let updated = curStr.replacingCharacters(
                    in: NSRange(location: selRange.location, length: selRange.length),
                    with: text)
                if AXUIElementSetAttributeValue(focused, kAXValueAttribute as CFString, updated as CFString) == .success {
                    var newSel = CFRange(location: selRange.location + (text as NSString).length, length: 0)
                    if let axRange = AXValueCreate(.cfRange, &newSel) {
                        _ = AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, axRange)
                    }
                    return "ax_value"
                }
            } else if curStr.length == 0 {
                if AXUIElementSetAttributeValue(focused, kAXValueAttribute as CFString, text as CFString) == .success {
                    return "ax_value"
                }
            }
        }
        return nil
    }

    private func postUnicodeChunk(pid: pid_t, units: [UniChar]) {
        guard !units.isEmpty else { return }
        if dryRun { return }
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            SkyLightBridge.post(down, to: pid)
        }
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            SkyLightBridge.post(up, to: pid)
        }
    }

    private func backgroundType(pid: pid_t, windowID: CGWindowID?, text: String, preferredMethod: String? = nil) -> [String: Any] {
        guard hasEventPermission() else {
            return ["ok": false, "error": "accessibility_not_granted"]
        }
        guard isProcessAlive(pid) else {
            return ["ok": false, "error": "process_not_running"]
        }
        if let visErr = checkWindowVisibility(pid: pid, windowID: windowID) {
            return visErr
        }

        let totalChars = text.count
        if preferredMethod != "cgevent", let axMethod = tryAXType(pid: pid, text: text) {
            return ["ok": true, "pid": Int(pid), "typed": totalChars, "method": axMethod]
        }

        if let windowID {
            _ = SkyLightBridge.activateWindowTargetOnly(pid: pid, windowID: windowID)
            usleep(10_000)
        }

        // Fallback: chunk into <= 20 UTF-16 code units per CGEvent with no per-character delay.
        let maxChunk = 20
        var buf: [UniChar] = []
        buf.reserveCapacity(maxChunk)

        func flush() {
            if !buf.isEmpty {
                postUnicodeChunk(pid: pid, units: buf)
                buf.removeAll(keepingCapacity: true)
            }
        }

        for ch in text {
            if ch == "\n" || ch == "\r" {
                flush()
                postKeyStroke(pid: pid, keyCode: CGKeyCode(kVK_Return), flags: [], delayUs: 0)
            } else if ch == "\t" {
                flush()
                postKeyStroke(pid: pid, keyCode: CGKeyCode(kVK_Tab), flags: [], delayUs: 0)
            } else {
                let units = Array(String(ch).utf16)
                if !buf.isEmpty && buf.count + units.count > maxChunk {
                    flush()
                }
                if units.count <= maxChunk {
                    buf.append(contentsOf: units)
                    if buf.count == maxChunk {
                        flush()
                    }
                } else {
                    // Unusually long grapheme cluster: slice safely without splitting surrogate pairs.
                    var idx = 0
                    while idx < units.count {
                        var take = min(maxChunk, units.count - idx)
                        if take > 1 && (0xD800...0xDBFF).contains(units[idx + take - 1]) {
                            take -= 1
                        }
                        postUnicodeChunk(pid: pid, units: Array(units[idx..<(idx + take)]))
                        idx += take
                    }
                }
            }
        }
        flush()
        return ["ok": true, "pid": Int(pid), "typed": totalChars, "method": "cgevent_chunked"]
    }

    private func backgroundKey(pid: pid_t, windowID: CGWindowID?, chord: String) -> [String: Any] {
        guard hasEventPermission() else {
            return ["ok": false, "error": "accessibility_not_granted"]
        }
        guard isProcessAlive(pid) else {
            return ["ok": false, "error": "process_not_running"]
        }
        if let visErr = checkWindowVisibility(pid: pid, windowID: windowID) {
            return visErr
        }
        let parts = chord.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let keyName = parts.last, let keyCode = Self.keyCodeMap[keyName] else {
            return ["ok": false, "error": "unknown key chord: \(chord)"]
        }
        var flags: CGEventFlags = []
        var modCodes: [(CGKeyCode, CGEventFlags)] = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
                modCodes.append((CGKeyCode(kVK_Command), .maskCommand))
            case "shift":
                flags.insert(.maskShift)
                modCodes.append((CGKeyCode(kVK_Shift), .maskShift))
            case "alt", "opt", "option":
                flags.insert(.maskAlternate)
                modCodes.append((CGKeyCode(kVK_Option), .maskAlternate))
            case "ctrl", "control":
                flags.insert(.maskControl)
                modCodes.append((CGKeyCode(kVK_Control), .maskControl))
            default:
                return ["ok": false, "error": "unknown modifier: \(mod)"]
            }
        }
        if let windowID {
            _ = SkyLightBridge.activateWindowTargetOnly(pid: pid, windowID: windowID)
            usleep(12_000)
        }
        var activeFlags: CGEventFlags = []
        for (code, flag) in modCodes {
            activeFlags.insert(flag)
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
                ev.flags = activeFlags
                SkyLightBridge.post(ev, to: pid)
            }
        }
        postKeyStroke(pid: pid, keyCode: keyCode, flags: flags)
        for (code, flag) in modCodes.reversed() {
            activeFlags.remove(flag)
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                ev.flags = activeFlags
                SkyLightBridge.post(ev, to: pid)
            }
        }
        return ["ok": true, "pid": Int(pid), "chord": chord]
    }

    private func postKeyStroke(pid: pid_t, keyCode: CGKeyCode, flags: CGEventFlags, delayUs: useconds_t = 2_000) {
        if dryRun { return }
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true) {
            down.flags = flags
            SkyLightBridge.post(down, to: pid)
        }
        if delayUs > 0 { usleep(delayUs) }
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            up.flags = flags
            SkyLightBridge.post(up, to: pid)
        }
    }

    private static let keyCodeMap: [String: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
        "return": CGKeyCode(kVK_Return), "enter": CGKeyCode(kVK_Return),
        "tab": CGKeyCode(kVK_Tab), "space": CGKeyCode(kVK_Space),
        "delete": CGKeyCode(kVK_Delete), "backspace": CGKeyCode(kVK_Delete),
        "forwarddelete": CGKeyCode(kVK_ForwardDelete),
        "escape": CGKeyCode(kVK_Escape), "esc": CGKeyCode(kVK_Escape),
        "left": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow),
        "up": CGKeyCode(kVK_UpArrow), "down": CGKeyCode(kVK_DownArrow),
        "home": CGKeyCode(kVK_Home), "end": CGKeyCode(kVK_End),
        "pageup": CGKeyCode(kVK_PageUp), "pagedown": CGKeyCode(kVK_PageDown),
    ]
}

// MARK: - Unix Domain Socket Server

private final class SocketServer {
    private let socketPath: String
    private let engine = HelperEngine()
    private let queue = DispatchQueue(label: "com.mac-control-lanes.helper.socket", qos: .userInteractive)
    private var listenFD: Int32 = -1

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    func start() throws {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        chmod(dir, 0o700)
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard bytes.count <= maxLen else {
            close(fd)
            throw NSError(domain: "LanesHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: "socket path too long"])
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
                for i in 0..<bytes.count { dst[i] = CChar(bitPattern: bytes[i]) }
                dst[bytes.count] = 0
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, addrLen)
            }
        }
        guard bound == 0 else {
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        chmod(socketPath, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        listenFD = fd

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    private func acceptLoop() {
        let myUID = getuid()
        while listenFD >= 0 {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            if getpeereid(clientFD, &peerUID, &peerGID) != 0 || peerUID != myUID {
                close(clientFD)
                continue
            }
            handleClient(clientFD)
            close(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < 131_072 {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.contains(0x0A) { break }
        }
        let lineData = buffer.split(separator: 0x0A, maxSplits: 1).first ?? buffer
        let response: [String: Any]
        if let obj = try? JSONSerialization.jsonObject(with: Data(lineData)) as? [String: Any] {
            response = engine.handle(obj)
        } else {
            response = ["ok": false, "error": "invalid json"]
        }
        if var out = try? JSONSerialization.data(withJSONObject: response) {
            out.append(0x0A)
            out.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < out.count {
                    let n = Darwin.write(fd, base.advanced(by: written), out.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
        }
    }
}

@main
struct LanesHelperMain {
    private static var server: SocketServer?

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let env = ProcessInfo.processInfo.environment
        if env["MCL_HELPER_NO_PROMPT"] != "1" && !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        let configDir = env["MCL_CONFIG_DIR"]
            ?? (NSHomeDirectory() + "/.config/mac-control-lanes")
        let socketPath = env["MCL_HELPER_SOCKET"]
            ?? (configDir + "/helper.sock")

        let srv = SocketServer(socketPath: socketPath)
        do {
            try srv.start()
            server = srv
        } catch {
            fputs("LanesHelper failed to bind \(socketPath): \(error)\n", stderr)
            exit(1)
        }
        app.run()
    }
}
