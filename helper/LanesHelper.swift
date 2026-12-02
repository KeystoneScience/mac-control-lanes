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
    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    static let dryRun: Bool = ProcessInfo.processInfo.environment["MCL_HELPER_TEST_DRY_RUN"] == "1"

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

    private static let axGetWindowFn: AXUIElementGetWindowFn? = {
        if let appServices, let sym = dlsym(appServices, "_AXUIElementGetWindow") {
            return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
        }
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") {
            return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
        }
        return nil
    }()

    static func post(_ event: CGEvent, to pid: pid_t) {
        if dryRun { return }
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
        if dryRun { return false }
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

    static func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = axGetWindowFn else { return nil }
        var wid: CGWindowID = 0
        if fn(element, &wid) == .success, wid > 0 {
            return wid
        }
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &winRef) == .success,
           let rawWin = winRef,
           CFGetTypeID(rawWin) == AXUIElementGetTypeID()
        {
            let winElem = rawWin as! AXUIElement
            wid = 0
            if fn(winElem, &wid) == .success, wid > 0 {
                return wid
            }
        }
        return nil
    }
}

// MARK: - Core Operations

private struct AXCacheEntry {
    let startSec: Int64
    let startUsec: Int64
    let manual: Bool
    let enhanced: Bool
}

private final class HelperEngine {
    private let lock = NSLock()
    private var axEnabledPids: [pid_t: AXCacheEntry] = [:]
    private let dryRun: Bool = SkyLightBridge.dryRun

    private func hasEventPermission() -> Bool {
        dryRun || AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    private func sessionState() -> (state: String, reason: String?) {
        if dryRun && ProcessInfo.processInfo.environment["MCL_HELPER_TEST_FORCE_LOCKED"] == "1" { return ("locked", "macOS session is locked (forced test)") }
        if dryRun && ProcessInfo.processInfo.environment["MCL_HELPER_TEST_FORCE_SESSION_UNKNOWN"] == "1" { return ("unknown", "macOS session state unknown (forced test)") }
        if dryRun { return ("active", nil) }
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return ("unknown", "CGSessionCopyCurrentDictionary returned nil; refusing input outside verified GUI session")
        }
        if let value = dict["CGSSessionScreenIsLocked"] {
            guard let locked = value as? NSNumber else { return ("unknown", "Invalid screen lock state") }
            if locked.boolValue { return ("locked", "macOS screen is locked") }
        }
        guard let onConsole = dict[kCGSessionOnConsoleKey as String] as? NSNumber else {
            return ("unknown", "Invalid console session state")
        }
        guard onConsole.boolValue else {
            return ("locked", "GUI session is not on active console")
        }
        guard let loginDone = dict[kCGSessionLoginDoneKey as String] as? NSNumber else {
            return ("unknown", "Invalid GUI session login state")
        }
        if !loginDone.boolValue { return ("locked", "GUI session login not complete") }
        return ("active", nil)
    }

    func isProcessAlive(_ pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    private func processStartTime(_ pid: pid_t) -> (Int64, Int64)? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let rc = sysctl(&mib, UInt32(mib.count), &kp, &size, nil, 0)
        guard rc == 0, size > 0, kp.kp_proc.p_pid == pid else { return nil }
        let tv = kp.kp_proc.p_starttime
        return (Int64(tv.tv_sec), Int64(tv.tv_usec))
    }

    private func parseStrictInteger(_ raw: Any) -> (signed: Int64?, unsigned: UInt64?)? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        if CFNumberIsFloatType(num) { return nil }
        if num.objCType.pointee == CChar(UInt8(ascii: "Q")) {
            return (nil, num.uint64Value)
        }
        return (num.int64Value, nil)
    }

    private func parsePid(_ raw: Any) -> pid_t? {
        guard let parsed = parseStrictInteger(raw) else { return nil }
        if let u = parsed.unsigned {
            guard u >= 1 && u <= UInt64(Int32.max) else { return nil }
            return pid_t(u)
        }
        if let s = parsed.signed {
            guard s >= 1 && s <= Int64(Int32.max) else { return nil }
            return pid_t(s)
        }
        return nil
    }

    private func parseWindowID(_ raw: Any) -> CGWindowID? {
        guard let parsed = parseStrictInteger(raw) else { return nil }
        if let u = parsed.unsigned {
            guard u >= 1 && u <= UInt64(UInt32.max) else { return nil }
            return CGWindowID(u)
        }
        if let s = parsed.signed {
            guard s >= 1 && s <= Int64(UInt32.max) else { return nil }
            return CGWindowID(s)
        }
        return nil
    }

    private func parseFiniteDouble(_ raw: Any) -> Double? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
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

        // No explicit windowId: require at least one eligible on-stage layer-0 window.
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [
                "ok": false,
                "error": "window_unknown",
                "pid": Int(pid),
                "reason": "Unable to query window inventory for target process.",
            ]
        }
        var layer0Count = 0
        var eligibleCount = 0
        for info in list {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32, ownerPid == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let b = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else { continue }
            layer0Count += 1
            let onScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
            if b.width >= 50 && b.height >= 50 && onScreen && intersectsAnyDisplay(b) {
                eligibleCount += 1
            }
        }
        if eligibleCount == 0 {
            if layer0Count > 0 {
                return [
                    "ok": false,
                    "error": "window_shelved",
                    "pid": Int(pid),
                    "onScreen": false,
                    "stageManager": isStageManagerEnabled(),
                    "reason": "All windows for target process are thumbnail-sized, off-stage, or shelved (Stage Manager, minimized, or on another Space); background input would be dropped.",
                ]
            }
            if !dryRun {
                return [
                    "ok": false,
                    "error": "window_not_found",
                    "pid": Int(pid),
                    "onScreen": false,
                    "reason": "Target process has no eligible on-stage window.",
                ]
            }
        }
        return nil
    }

    func handle(_ req: [String: Any]) -> [String: Any] {
        guard let op = req["op"] as? String else {
            return ["ok": false, "error": "missing op"]
        }
        var noActivate = false
        if ["click", "type", "key"].contains(op) {
            let (state, reason) = sessionState()
            guard state == "active" else {
                return ["ok": false, "error": state == "locked" ? "screen_locked" : "session_state_unknown",
                        "sessionState": state, "reason": reason ?? state]
            }
            if let value = req["noActivate"] {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                    return ["ok": false, "error": "invalid_argument"]
                }
                noActivate = flag.boolValue
            }
        }
        switch op {
        case "status":
            lock.lock()
            let cached = Array(axEnabledPids.keys).sorted()
            lock.unlock()
            let (state, reason) = sessionState()
            var response: [String: Any] = [
                "sessionState": state,
                "supportsNoActivate": true,
                "ok": true,
                "trusted": AXIsProcessTrusted(),
                "postEvent": CGPreflightPostEventAccess(),
                "pid": Int(getpid()),
                "cachedPids": cached.map { Int($0) },
            ]

            response["sessionReason"] = reason
            return response

        case "enable-ax":
            guard let rawPid = req["pid"], let pid = parsePid(rawPid) else {
                return ["ok": false, "error": "invalid_argument"]
            }
            return enableAX(pid: pid)

        case "click":
            guard let rawPid = req["pid"],
                  let rawWid = req["windowId"],
                  let rawX = req["x"],
                  let rawY = req["y"]
            else {
                return ["ok": false, "error": "click requires pid, windowId, x, y"]
            }
            guard let pid = parsePid(rawPid),
                  let wid = parseWindowID(rawWid),
                  let x = parseFiniteDouble(rawX),
                  let y = parseFiniteDouble(rawY)
            else {
                return ["ok": false, "error": "invalid_argument"]
            }
            let button = (req["button"] as? String) ?? "left"
            var count = 1
            if let rawCount = req["count"], !(rawCount is NSNull) {
                guard let parsed = parseStrictInteger(rawCount) else {
                    return ["ok": false, "error": "invalid_argument"]
                }
                if let s = parsed.signed {
                    count = max(1, min(3, Int(clamping: s)))
                } else if let u = parsed.unsigned {
                    count = u >= 3 ? 3 : max(1, Int(u))
                }
            }
            return backgroundClick(
                pid: pid,
                windowID: wid,
                point: CGPoint(x: x, y: y),
                button: button,
                count: count, noActivate: noActivate)

        case "type":
            guard let rawPid = req["pid"],
                  let text = req["text"] as? String
            else {
                return ["ok": false, "error": "type requires pid and text"]
            }
            guard let pid = parsePid(rawPid) else {
                return ["ok": false, "error": "invalid_argument"]
            }
            var wid: CGWindowID? = nil
            if let rawWid = req["windowId"], !(rawWid is NSNull) {
                guard let parsedWid = parseWindowID(rawWid) else {
                    return ["ok": false, "error": "invalid_argument"]
                }
                wid = parsedWid
            }
            let method = (req["method"] as? String)?.lowercased()
            return observeFrontmost(pid: pid) {
                backgroundType(pid: pid, windowID: wid, text: text, preferredMethod: method, noActivate: noActivate)
            }

        case "key":
            guard let rawPid = req["pid"],
                  let chord = req["chord"] as? String, !chord.isEmpty
            else {
                return ["ok": false, "error": "key requires pid and chord"]
            }
            guard let pid = parsePid(rawPid) else {
                return ["ok": false, "error": "invalid_argument"]
            }
            var wid: CGWindowID? = nil
            if let rawWid = req["windowId"], !(rawWid is NSNull) {
                guard let parsedWid = parseWindowID(rawWid) else {
                    return ["ok": false, "error": "invalid_argument"]
                }
                wid = parsedWid
            }
            return observeFrontmost(pid: pid) {
                backgroundKey(pid: pid, windowID: wid, chord: chord, noActivate: noActivate)
            }

        default:
            return ["ok": false, "error": "unknown op: \(op)"]
        }
    }

    private func observeFrontmost(pid: pid_t, action: () -> [String: Any]) -> [String: Any] {
        let before = dryRun ? 0 : frontmostPid()
        var result = action()
        guard result["ok"] as? Bool == true || result["error"] as? String == "outcome_unknown" else { return result }
        let after = dryRun ? 0 : frontmostPid()
        result["frontmostUnchanged"] = before == after
        result["activated"] = after == pid && before != pid
        return result
    }

    private func enableAX(pid: pid_t) -> [String: Any] {
        guard dryRun || AXIsProcessTrusted() else {
            return ["ok": false, "error": "accessibility_not_granted"]
        }
        guard isProcessAlive(pid), let start = processStartTime(pid) else {
            lock.lock()
            axEnabledPids.removeValue(forKey: pid)
            lock.unlock()
            return ["ok": false, "error": "process_not_running"]
        }
        if dryRun {
            return [
                "ok": true,
                "cached": false,
                "dryRun": true,
                "pid": Int(pid),
                "manual": false,
                "enhanced": false,
                "manualError": 0,
                "enhancedError": 0,
            ]
        }

        lock.lock()
        let cachedEntry = axEnabledPids[pid]
        lock.unlock()
        if let entry = cachedEntry, entry.startSec == start.0, entry.startUsec == start.1 {
            return [
                "ok": true,
                "cached": true,
                "pid": Int(pid),
                "manual": entry.manual,
                "enhanced": entry.enhanced,
            ]
        }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let manualErr = AXUIElementSetAttributeValue(
            app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let enhancedErr = AXUIElementSetAttributeValue(
            app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        let manualOk = (manualErr == .success)
        let enhancedOk = (enhancedErr == .success)

        if manualOk || enhancedOk {
            lock.lock()
            axEnabledPids[pid] = AXCacheEntry(
                startSec: start.0,
                startUsec: start.1,
                manual: manualOk,
                enhanced: enhancedOk)
            if axEnabledPids.count > 256 {
                axEnabledPids = axEnabledPids.filter { p, e in
                    guard let cur = processStartTime(p) else { return false }
                    return cur.0 == e.startSec && cur.1 == e.startUsec
                }
            }
            lock.unlock()

            return [
                "ok": true,
                "cached": false,
                "pid": Int(pid),
                "manual": manualOk,
                "enhanced": enhancedOk,
                "manualError": Int(manualErr.rawValue),
                "enhancedError": Int(enhancedErr.rawValue),
            ]
        }

        lock.lock()
        axEnabledPids.removeValue(forKey: pid)
        lock.unlock()
        return [
            "ok": false,
            "error": "ax_enable_failed",
            "pid": Int(pid),
            "manual": false,
            "enhanced": false,
            "manualError": Int(manualErr.rawValue),
            "enhancedError": Int(enhancedErr.rawValue),
        ]
    }

    private func backgroundClick(
        pid: pid_t,
        windowID: CGWindowID,
        point: CGPoint,
        button: String,
        count: Int, noActivate: Bool) -> [String: Any]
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

        if dryRun {
            return [
                "ok": true,
                "dryRun": true,
                "pid": Int(pid),
                "windowId": Int(windowID),
                "activated": false,
                "frontmostUnchanged": true,
                "targetFocused": false,
                "count": count,
            ]
        }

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
        let targetFocused = !noActivate && SkyLightBridge.activateWindowTargetOnly(pid: pid, windowID: windowID)
        if !noActivate { usleep(12_000) }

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

    private func withVerifiedFocus(pid: pid_t, windowID: CGWindowID?,
                                   action: (AXUIElement, String) -> [String: Any]?) -> [String: Any]? {
        guard AXIsProcessTrusted() else { return ["ok": false, "error": "ax_field_unverified"] }
        _ = enableAX(pid: pid)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)

        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let rawFocused = focusedRef,
              CFGetTypeID(rawFocused) == AXUIElementGetTypeID()
        else { return ["ok": false, "error": windowID == nil ? "ax_field_unverified" : "window_target_unverified"] }
        let focused = rawFocused as! AXUIElement
        AXUIElementSetMessagingTimeout(focused, 0.25)

        if let targetWid = windowID {
            guard let focusedWid = SkyLightBridge.windowID(for: focused) else {
                return ["ok": false, "error": "window_target_unverified"]
            }
            guard focusedWid == targetWid else {
                return ["ok": false, "error": "wrong_window_focused", "pid": Int(pid),
                                 "windowId": Int(targetWid), "focusedWindowId": Int(focusedWid)]
            }
        }

        var roleRef: CFTypeRef?
        let role: String = (AXUIElementCopyAttributeValue(focused, kAXRoleAttribute as CFString, &roleRef) == .success)
            ? ((roleRef as? String) ?? "")
            : ""
        var subroleRef: CFTypeRef?
        let subroleStatus = AXUIElementCopyAttributeValue(focused, kAXSubroleAttribute as CFString, &subroleRef)
        let subrole = subroleRef as? String
        let secureRole = kAXSecureTextFieldSubrole as String
        if role == secureRole || subrole == secureRole {
            return ["ok": false, "error": "secure_text_field"]
        }
        guard !role.isEmpty, subroleStatus == .attributeUnsupported || subroleStatus == .noValue ||
                (subroleStatus == .success && subrole != nil) else {
            return ["ok": false, "error": "ax_field_unverified"]
        }
        return action(focused, role)
    }

    private func tryAXType(pid: pid_t, focused: AXUIElement, role: String, text: String) -> [String: Any]? {
        let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField", "AXWebArea"]

        // Path A: AXSelectedText replaces selection / inserts at caret instantaneously.
        var selSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute as CFString, &selSettable) == .success,
           selSettable.boolValue,
           textRoles.contains(role)
        {
            let setErr = AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, text as CFString)
            if setErr == .success {
                return ["ok": true, "pid": Int(pid), "typed": text.count, "method": "ax_selected_text"]
            }
            if setErr == .cannotComplete {
                return ["ok": false, "error": "outcome_unknown", "reason": "AXSelectedText write timed out or could not complete"]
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
            guard AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &curRef) == .success,
                  let rawCur = curRef, CFGetTypeID(rawCur) == CFStringGetTypeID(), let curStr = rawCur as? NSString else {
                return ["ok": false, "error": "ax_field_unverified"]
            }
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
               selRange.location <= curStr.length, selRange.length <= curStr.length - selRange.location
            {
                let updated = curStr.replacingCharacters(
                    in: NSRange(location: selRange.location, length: selRange.length),
                    with: text)
                let setErr = AXUIElementSetAttributeValue(focused, kAXValueAttribute as CFString, updated as CFString)
                if setErr == .success {
                    var newSel = CFRange(location: selRange.location + (text as NSString).length, length: 0)
                    if let axRange = AXValueCreate(.cfRange, &newSel) {
                        _ = AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, axRange)
                    }
                    return ["ok": true, "pid": Int(pid), "typed": text.count, "method": "ax_value"]
                }
                if setErr == .cannotComplete {
                    return ["ok": false, "error": "outcome_unknown", "reason": "AXValue splice timed out or could not complete"]
                }
            } else if curStr.length == 0 {
                let setErr = AXUIElementSetAttributeValue(focused, kAXValueAttribute as CFString, text as CFString)
                if setErr == .success {
                    return ["ok": true, "pid": Int(pid), "typed": text.count, "method": "ax_value"]
                }
                if setErr == .cannotComplete {
                    return ["ok": false, "error": "outcome_unknown", "reason": "AXValue write timed out or could not complete"]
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

    private func backgroundType(pid: pid_t, windowID: CGWindowID?, text: String, preferredMethod: String?, noActivate: Bool) -> [String: Any] {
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
        if !dryRun, let result = withVerifiedFocus(pid: pid, windowID: windowID, action: { focused, role in
            preferredMethod == "cgevent" ? nil : tryAXType(pid: pid, focused: focused, role: role, text: text)
        }) {
            return result
        }

        if let windowID, !dryRun && !noActivate {
            if !SkyLightBridge.activateWindowTargetOnly(pid: pid, windowID: windowID) {
                return ["ok": false, "error": "window_not_targeted", "pid": Int(pid), "windowId": Int(windowID)]
            }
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
        var resp: [String: Any] = ["ok": true, "pid": Int(pid), "typed": totalChars, "method": "cgevent_chunked"]
        if dryRun { resp["dryRun"] = true }
        return resp
    }

    private func backgroundKey(pid: pid_t, windowID: CGWindowID?, chord: String, noActivate: Bool) -> [String: Any] {
        guard hasEventPermission() else {
            return ["ok": false, "error": "accessibility_not_granted"]
        }
        guard isProcessAlive(pid) else {
            return ["ok": false, "error": "process_not_running"]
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
        if let visErr = checkWindowVisibility(pid: pid, windowID: windowID) {
            return visErr
        }
        if dryRun {
            return ["ok": true, "dryRun": true, "pid": Int(pid), "chord": chord]
        }
        if noActivate, let refusal = withVerifiedFocus(pid: pid, windowID: windowID, action: { _, _ in nil }) {
            return refusal
        }
        if let windowID, !noActivate {
            if !SkyLightBridge.activateWindowTargetOnly(pid: pid, windowID: windowID) {
                return ["ok": false, "error": "window_not_targeted", "pid": Int(pid), "windowId": Int(windowID)]
            }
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

private enum SocketStartOutcome {
    case started
    case alreadyRunning
}

private final class SocketServer {
    private let socketPath: String
    private let engine = HelperEngine()
    private let acceptQueue = DispatchQueue(label: "com.mac-control-lanes.helper.accept", qos: .userInteractive)
    private let ioQueue = DispatchQueue(label: "com.mac-control-lanes.helper.io", qos: .userInteractive, attributes: .concurrent)
    private let engineQueue = DispatchQueue(label: "com.mac-control-lanes.helper.engine", qos: .userInteractive)
    private let activeClients = DispatchSemaphore(value: 32)
    private var listenFD: Int32 = -1

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    private func makeUnixAddr() throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard bytes.count <= maxLen else {
            throw NSError(domain: "LanesHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: "socket path too long"])
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
                for i in 0..<bytes.count { dst[i] = CChar(bitPattern: bytes[i]) }
                dst[bytes.count] = 0
            }
        }
        return addr
    }

    func start() throws -> SocketStartOutcome {
        var addr = try makeUnixAddr()
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)

        // Create parent dir with mode 0700 ONLY if it doesn't exist; never chmod an existing parent.
        let dir = (socketPath as NSString).deletingLastPathComponent
        var dirStat = stat()
        if stat(dir, &dirStat) != 0 {
            if errno == ENOENT {
                try FileManager.default.createDirectory(
                    atPath: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                chmod(dir, 0o700)
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } else if (dirStat.st_mode & S_IFMT) != S_IFDIR {
            throw NSError(domain: "LanesHelper", code: 2, userInfo: [NSLocalizedDescriptionKey: "parent path is not a directory"])
        }

        // Inspect existing path at socketPath before unlinking.
        var pathStat = stat()
        if lstat(socketPath, &pathStat) == 0 {
            if (pathStat.st_mode & S_IFMT) != S_IFSOCK {
                throw NSError(
                    domain: "LanesHelper",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "refusing to overwrite non-socket at \(socketPath)"])
            }
            // Probe whether another helper is actively listening on this socket.
            let probeFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard probeFD >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let connRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(probeFD, sockPtr, addrLen)
                }
            }
            let connErr = errno
            close(probeFD)
            if connRes == 0 || connErr == EAGAIN || connErr == EWOULDBLOCK || connErr == EINPROGRESS {
                return .alreadyRunning
            }
            if connErr == ECONNREFUSED {
                if unlink(socketPath) != 0 && errno != ENOENT {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(connErr))
            }
        } else if errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, addrLen)
            }
        }
        guard bound == 0 else {
            let bindErr = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(bindErr))
        }
        chmod(socketPath, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            let listenErr = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(listenErr))
        }
        listenFD = fd

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
        return .started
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
            activeClients.wait()
            ioQueue.async { [weak self] in
                defer {
                    close(clientFD)
                    self?.activeClients.signal()
                }
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0 else { return }

        let deadlineNs: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) &+ 2_000_000_000
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var timedOut = false

        while buffer.count < 131_072 {
            let nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
            if nowNs >= deadlineNs {
                timedOut = true
                break
            }
            let remMs = min(UInt64(2000), (deadlineNs - nowNs + 999_999) / 1_000_000)
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = poll(&pfd, 1, Int32(remMs))
            if pr == 0 {
                timedOut = true
                break
            }
            if pr < 0 {
                if errno == EINTR { continue }
                break
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.contains(0x0A) { break }
        }

        if timedOut || buffer.isEmpty {
            return
        }

        let lineData = buffer.split(separator: 0x0A, maxSplits: 1).first ?? buffer
        let response: [String: Any]
        if let obj = try? JSONSerialization.jsonObject(with: Data(lineData)) as? [String: Any] {
            response = engineQueue.sync { engine.handle(obj) }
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
        if env["MCL_HELPER_NO_PROMPT"] != "1" && !SkyLightBridge.dryRun && !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        let configDir = env["MCL_CONFIG_DIR"]
            ?? (NSHomeDirectory() + "/.config/mac-control-lanes")
        let socketPath = env["MCL_HELPER_SOCKET"]
            ?? (configDir + "/helper.sock")

        let srv = SocketServer(socketPath: socketPath)
        do {
            let outcome = try srv.start()
            if outcome == .alreadyRunning {
                fputs("LanesHelper already running at \(socketPath)\n", stderr)
                exit(0)
            }
            server = srv
        } catch {
            fputs("LanesHelper failed to bind \(socketPath): \(error)\n", stderr)
            exit(1)
        }
        app.run()
    }
}
