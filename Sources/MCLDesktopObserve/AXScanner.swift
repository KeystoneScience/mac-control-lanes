import ApplicationServices
import Foundation
import MCLContracts
import MCLRouting

public enum DesktopSurface: String, Sendable { case window, dialog, menu }

enum AXReadFailure: Error { case deadline, unavailable }

struct AXQuery {
    let deadline: ContinuousClock.Instant
    init(deadline: ContinuousClock.Instant = .now.advanced(by: .milliseconds(750))) { self.deadline = deadline }

    static func shouldIgnoreBatchError(_ error: AXError, attribute name: String, verifyNulls: Set<String>) -> Bool {
        if error == .noValue || error == .attributeUnsupported || error == .notImplemented { return true }
        let optionalDisplay = !verifyNulls.contains(name) && name != "AXRole" && name != "AXSubrole"
        return optionalDisplay && error == .failure
    }

    func prepare(_ element: AXUIElement) throws {
        let timeout = try Self.timeout(remaining: ContinuousClock.now.duration(to: deadline))
        guard AXUIElementSetMessagingTimeout(element, timeout) == .success else { throw AXReadFailure.unavailable }
    }

    static func timeout(remaining duration: Duration) throws -> Float {
        let left = duration.components
        let remaining = Double(left.seconds) + Double(left.attoseconds) * 1e-18
        guard remaining > 0.0001 else { throw AXReadFailure.deadline }
        return Float(min(0.25, remaining))
    }

    func requireOwner(_ element: AXUIElement, _ pid: pid_t) throws {
        try prepare(element)
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { throw AXReadFailure.unavailable }
    }

    func related(_ element: AXUIElement, _ name: String, pid: pid_t) throws -> AXUIElement? {
        try requireOwner(element, pid)
        guard let raw = try attributes(element, [name])[0] else { return nil }
        guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw AXReadFailure.unavailable }
        let related = raw as! AXUIElement
        try requireOwner(related, pid)
        return related
    }

    func attributes(_ element: AXUIElement, _ names: [String], verifyNulls: Set<String> = []) throws -> [AnyObject?] {
        try prepare(element)
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &result) == .success,
              let values = result as? [AnyObject], values.count == names.count else { throw AXReadFailure.unavailable }
        return try zip(names, values).map { name, value in
            if CFGetTypeID(value) == CFNullGetTypeID() {
                guard verifyNulls.contains(name) else { return nil }
                try prepare(element)
                var individual: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(element, name as CFString, &individual)
                if status == .attributeUnsupported || status == .noValue || status == .notImplemented { return nil }
                if status == .success {
                    guard let individual, CFGetTypeID(individual) != CFNullGetTypeID() else { return nil }
                    return individual
                }
                throw AXReadFailure.unavailable
            }
            if CFGetTypeID(value) == AXValueGetTypeID() {
                let ax = value as! AXValue
                if AXValueGetType(ax) == .axError {
                    var error = AXError.failure
                    guard AXValueGetValue(ax, .axError, &error) else { throw AXReadFailure.unavailable }
                    if Self.shouldIgnoreBatchError(error, attribute: name, verifyNulls: verifyNulls) {
                        return nil
                    }
                    throw AXReadFailure.unavailable
                }
            }
            return value
        }
    }

    func count(_ element: AXUIElement, _ name: String) throws -> Int {
        try prepare(element)
        var total = 0
        let status = AXUIElementGetAttributeValueCount(element, name as CFString, &total)
        if status == .attributeUnsupported || status == .noValue { return 0 }
        guard status == .success, total >= 0 else { throw AXReadFailure.unavailable }
        return total
    }

    func page(_ element: AXUIElement, _ name: String, _ offset: Int, _ limit: Int) throws -> [AXUIElement] {
        try prepare(element)
        var result: CFArray?
        let status = AXUIElementCopyAttributeValues(element, name as CFString, offset, limit, &result)
        if status == .noValue || status == .attributeUnsupported || status == .notImplemented { return [] }
        guard status == .success,
              let objects = result as? [AnyObject], objects.count <= limit,
              objects.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else { throw AXReadFailure.unavailable }
        return objects.map { $0 as! AXUIElement }
    }
}

func axSize(_ raw: AnyObject?) -> CGSize? {
    guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(raw as! AXValue, .cgSize, &size) ? size : nil
}

private func axPoint(_ raw: AnyObject?) -> CGPoint? {
    guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(raw as! AXValue, .cgPoint, &point) ? point : nil
}

struct AXKind {
    let role: String
    let subrole: String?
    var isDialog: Bool { role == "AXSheet" || role == "AXDialog" || subrole == "AXDialog" || subrole == "AXSystemDialog" }
    var isPanel: Bool { isDialog || ["AXPanel", "AXAlert", "AXPopover"].contains(role) || subrole == "AXFloatingWindow" }
    var isSecure: Bool {
        ["AXSecureTextField", "AXSecureTextArea", "AXPasswordField", "AXProtectedTextField", "AXPasswordDialog",
         "AXAuthenticationDialog", "AXAuthorizationDialog", "AXTCCDialog"].contains(role)
            || ["AXSecureTextField", "AXSecureTextArea", "AXPasswordDialog", "AXAuthenticationDialog", "AXAuthorizationDialog", "AXTCCDialog"].contains(subrole)
    }

    var scanPriority: Int {
        switch role {
        case "AXTextArea", "AXTextField", "AXComboBox", "AXSearchField": 0
        case "AXSplitGroup", "AXScrollArea", "AXWebArea": 1
        case "AXTable", "AXOutline", "AXList", "AXBrowser", "AXToolbar": 3
        default: 2
        }
    }
}

struct AXDetails {
    var label: String?
    var value: String?
    var identifier: String?
    var focused = false
    var selected = false
    var enabled = true
    var checked: Bool?
    var bounds: RectValue?
    var actions: [String] = []
}

protocol AXTreeReader {
    associatedtype Element: Hashable
    func kind(_ element: Element) throws -> AXKind
    func panelTitle(_ element: Element) throws -> String?
    func details(_ element: Element, kind: AXKind) throws -> AXDetails
    func count(_ element: Element) throws -> Int
    func children(_ element: Element, offset: Int, limit: Int) throws -> [Element]
    func parent(_ element: Element) throws -> Element?
}

struct NativeAXTree: AXTreeReader {
    let query: AXQuery
    let pid: pid_t

    func kind(_ element: AXUIElement) throws -> AXKind {
        try query.requireOwner(element, pid)
        let values = try query.attributes(element, ["AXRole", "AXSubrole"], verifyNulls: ["AXSubrole"])
        guard let role = values[0] as? String, !role.isEmpty,
              values[1] == nil || values[1] is String else { throw AXReadFailure.unavailable }
        return AXKind(role: role, subrole: values[1] as? String)
    }

    func panelTitle(_ element: AXUIElement) throws -> String? {
        guard let raw = try query.attributes(element, ["AXTitle"], verifyNulls: ["AXTitle"])[0] else { return nil }
        guard let title = raw as? String else { throw AXReadFailure.unavailable }
        return title
    }
    func count(_ element: AXUIElement) throws -> Int { try query.count(element, "AXChildren") }
    func parent(_ element: AXUIElement) throws -> AXUIElement? { try query.related(element, "AXParent", pid: pid) }
    func children(_ element: AXUIElement, offset: Int, limit: Int) throws -> [AXUIElement] {
        try query.page(element, "AXChildren", offset, limit)
    }

    func details(_ element: AXUIElement, kind: AXKind) throws -> AXDetails {
        let values = try query.attributes(element, ["AXTitle", "AXDescription", "AXIdentifier", "AXFocused", "AXSelected", "AXEnabled", "AXPosition", "AXSize"])
        var info = AXDetails()
        info.label = (values[0] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? values[1] as? String
        info.identifier = values[2] as? String
        info.focused = values[3] as? Bool ?? false
        info.selected = values[4] as? Bool ?? false
        info.enabled = values[5] as? Bool ?? true
        if let origin = axPoint(values[6]), let size = axSize(values[7]) { info.bounds = RectValue(CGRect(origin: origin, size: size)) }
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(kind.role) {
            let length = (try? query.attributes(element, ["AXNumberOfCharacters"])[0] as? NSNumber)?.intValue
            if let length, length > 0 {
                var range = CFRange(location: 0, length: min(120, length))
                if let input = AXValueCreate(.cfRange, &range) {
                    try query.prepare(element)
                    var value: CFTypeRef?
                    let status = AXUIElementCopyParameterizedAttributeValue(element, "AXStringForRange" as CFString, input, &value)
                    if status == .success { info.value = value as? String }
                    else if status != .parameterizedAttributeUnsupported && status != .attributeUnsupported && status != .noValue && status != .notImplemented {
                        throw AXReadFailure.unavailable
                    }
                }
            }
            if info.value == nil, let rawValue = try? query.attributes(element, ["AXValue"])[0] as? String {
                info.value = String(rawValue.prefix(120))
            }
        } else if ["AXCheckBox", "AXRadioButton", "AXSlider", "AXStaticText"].contains(kind.role) {
            let value = try query.attributes(element, ["AXValue"])[0]
            info.value = value as? String ?? (value as? NSNumber)?.stringValue
            if ["AXCheckBox", "AXRadioButton"].contains(kind.role) { info.checked = (value as? NSNumber)?.boolValue }
        }
        try query.prepare(element)
        var names: CFArray?
        let status = AXUIElementCopyActionNames(element, &names)
        if status == .success { info.actions = Array(((names as? [String]) ?? []).prefix(16)) }
        else if status != .actionUnsupported && status != .attributeUnsupported && status != .noValue && status != .notImplemented { throw AXReadFailure.unavailable }
        return info
    }
}

struct AXScanner {
    var maxDepth = 24
    var maxVisited = 256
    var maxReturned = 64

    func directDialog<Tree: AXTreeReader>(_ tree: Tree, of window: Tree.Element) throws -> (root: Tree.Element, inspected: Int) {
        let count = try tree.count(window)
        guard count < maxVisited else { throw MCLError(code: .windowTargetUnverified, message: "Cannot verify all dialog candidates within the query budget.") }
        var dialog: Tree.Element?
        for offset in stride(from: 0, to: count, by: 32) {
            for child in try tree.children(window, offset: offset, limit: min(32, count - offset)) where try tree.kind(child).isDialog {
                guard dialog == nil || dialog == child else { throw MCLError(code: .ambiguousTarget, message: "Multiple attached dialogs.") }
                dialog = child
            }
        }
        guard let dialog else { throw MCLError(code: .notApplicable, message: "No attached sheet or dialog.") }
        return (dialog, count + 1)
    }

    func scan<Tree: AXTreeReader>(_ tree: Tree, root: Tree.Element, window: WindowDescriptor, lane: String,
                                  expired: () -> Bool, focus: () throws -> Tree.Element? = { nil },
                                  reference: (Tree.Element) -> String) -> SemanticSnapshot {
        var seen = Set<Tree.Element>()
        var visited = 0
        var nodes: [SemanticNode] = []
        var reason: String?
        var preferred: [Tree.Element: Tree.Element] = [:]
        var remainingLookahead = min(24, maxVisited / 8)
        func partial(_ why: String) { if reason == nil { reason = why } }
        func room() -> Bool {
            if expired() { partial("deadline"); return false }
            if visited >= maxVisited { partial("max_visited"); return false }
            if nodes.count >= maxReturned { partial("max_returned"); return false }
            return true
        }
        func prepareFocusPath() {
            guard var child = try? focus() else { return }
            var path: [Tree.Element: Tree.Element] = [:]
            while child != root, path.count < maxDepth, room() {
                visited += 1
                guard let parent = try? tree.parent(child), path[parent] == nil else { return }
                path[parent] = child
                child = parent
            }
            if child == root { preferred = path }
        }
        func containsChild(_ child: Tree.Element, in parent: Tree.Element, count: Int) throws -> Bool {
            var offset = 0
            while offset < count, room(), maxVisited - visited > 1 {
                let limit = min(32, count - offset, maxVisited - visited - 1)
                let page = try tree.children(parent, offset: offset, limit: limit)
                visited += page.count
                guard page.count == limit else { partial("children_changed"); return false }
                if page.contains(child) { return true }
                offset += limit
            }
            return false
        }
        func visit(_ element: Tree.Element, parent: String?, depth: Int) {
            guard room() else { return }
            visited += 1
            guard seen.insert(element).inserted else { return }
            do {
                let kind = try tree.kind(element)
                let protected = AppRoutingRegistry().isProtectedSurface(
                    bundleID: window.process.bundleID, role: kind.role, subrole: kind.subrole,
                    windowTitle: kind.isPanel ? try tree.panelTitle(element) : window.title)
                let secure = kind.isSecure || protected
                let ref = reference(element)
                if secure {
                    nodes.append(SemanticNode(ref: ref, parentRef: parent, role: kind.role, subrole: kind.subrole, secure: true))
                    return
                }
                let info = try tree.details(element, kind: kind)
                let count = try tree.count(element)
                nodes.append(SemanticNode(ref: ref, parentRef: parent, role: kind.role, subrole: kind.subrole,
                                          label: info.label.map { String($0.prefix(256)) }, value: info.value.map { String($0.prefix(120)) },
                                          identifier: info.identifier.map { String($0.prefix(256)) }, focused: info.focused, selected: info.selected,
                                          enabled: info.enabled, checked: info.checked, actions: info.actions.map { String($0.prefix(80)) },
                                          bounds: info.bounds, childCount: count))
                guard count > 0 else { return }
                guard depth < maxDepth else { partial("max_depth"); return }
                if depth == 0, room() { prepareFocusPath() }
                var prioritized: Tree.Element?
                if count > 1, let child = preferred[element], room(), try containsChild(child, in: element, count: count) {
                    prioritized = child
                    visit(child, parent: ref, depth: depth + 1)
                }
                var offset = 0
                while offset < count && room() {
                    let limit = min(32, count - offset, maxVisited - visited, maxReturned - nodes.count)
                    var page = try tree.children(element, offset: offset, limit: limit)
                    guard page.count == limit else { partial("children_changed"); return }
                    if preferred.isEmpty, depth < 6, count > 1, count <= 12, limit == count,
                       remainingLookahead >= count, maxVisited - visited >= 2 * count {
                        var ranked: [(index: Int, priority: Int, child: Tree.Element)] = []
                        for (index, child) in page.enumerated() {
                            guard room() else { return }
                            visited += 1; remainingLookahead -= 1
                            ranked.append((index, (try? tree.kind(child).scanPriority) ?? 2, child))
                        }
                        page = ranked.sorted { ($0.priority, $0.index) < ($1.priority, $1.index) }.map(\.child)
                    }
                    for child in page {
                        if child == prioritized { prioritized = nil; continue }
                        guard room() else { return }; visit(child, parent: ref, depth: depth + 1)
                    }
                    offset += page.count
                }
                if offset == count, prioritized != nil { partial("children_changed") }
            } catch AXReadFailure.deadline { partial("deadline") }
            catch { partial(expired() ? "deadline" : "ax_unavailable") }
        }
        visit(root, parent: nil, depth: 0)
        if expired() { partial("deadline") }
        return SemanticSnapshot(laneAlias: lane, targetHandle: window.handle, revision: UUID().uuidString,
                                generation: window.generation, complete: reason == nil, truncatedBy: reason, nodes: nodes)
    }

    func privacy(window: WindowDescriptor) throws -> (secure: Bool, complete: Bool) {
        let query = AXQuery(deadline: .now.advanced(by: .milliseconds(750)))
        let tree = NativeAXTree(query: query, pid: window.process.pid)
        guard let root = try ExactAX.windows(window.process.pid, query: query)[window.windowID] else { return (false, false) }
        let count = try query.count(root, "AXSheets")
        guard count <= 32 else { return (false, false) }
        let sheets = count == 0 ? [] : try query.page(root, "AXSheets", 0, count)
        return try privacy(tree, roots: [root] + sheets, window: window, expired: { .now >= query.deadline })
    }

    func privacy<Tree: AXTreeReader>(_ tree: Tree, roots: [Tree.Element], window: WindowDescriptor,
                                     expired: () -> Bool) throws -> (secure: Bool, complete: Bool) {
        var stack = roots
        var seen = Set<Tree.Element>()
        var visited = 0
        let rootSet = Set(roots)
        while let element = stack.popLast() {
            if expired() || visited >= 4096 { return (false, false) }
            guard seen.insert(element).inserted else { continue }
            visited += 1
            let kind: AXKind
            do { kind = try tree.kind(element) }
            catch AXReadFailure.deadline { return (false, false) }
            catch {
                if rootSet.contains(element) { throw error }
                continue
            }
            let title: String?
            if kind.isPanel {
                do { title = try tree.panelTitle(element) }
                catch AXReadFailure.deadline { return (false, false) }
                catch { title = nil }
            } else {
                title = window.title
            }
            let protected = AppRoutingRegistry().isProtectedSurface(
                bundleID: window.process.bundleID, role: kind.role, subrole: kind.subrole,
                windowTitle: title)
            if kind.isSecure || protected {
                return (true, true)
            }
            let count: Int
            do { count = try tree.count(element) }
            catch AXReadFailure.deadline { return (false, false) }
            catch {
                if rootSet.contains(element) { throw error }
                continue
            }
            guard count <= 4096 - stack.count else { return (false, false) }
            if count == 0 { continue }
            for offset in stride(from: 0, to: count, by: 32) {
                let want = min(32, count - offset)
                let page: [Tree.Element]
                do { page = try tree.children(element, offset: offset, limit: want) }
                catch AXReadFailure.deadline { return (false, false) }
                catch {
                    if rootSet.contains(element) { throw error }
                    break
                }
                if page.isEmpty { break }
                stack.append(contentsOf: page)
                if page.count < want { break }
            }
        }
        return (false, true)
    }

    func dialogTarget(_ descriptor: WindowDescriptor) throws -> UInt32? {
        let query = AXQuery(), tree = NativeAXTree(query: query, pid: descriptor.process.pid)
        let windows = try ExactAX.windows(descriptor.process.pid, query: query)
        guard let exact = windows[descriptor.windowID] else { throw staleEvidence() }
        func dialog(_ element: AXUIElement) throws -> Bool {
            let kind = try tree.kind(element)
            return try kind.isDialog || (kind.role == "AXWindow" && kind.subrole != "AXFloatingWindow" && query.attributes(element, ["AXModal"])[0] as? Bool == true)
        }
        if try dialog(exact) { return descriptor.windowID }
        if try query.count(exact, "AXSheets") > 0 { return nil }
        do { _ = try directDialog(tree, of: exact); return nil }
        catch let error as MCLError where error.code == .notApplicable {
            let candidates = try windows.filter { _, candidate in
                guard try dialog(candidate) else { return false }
                if let owner = try query.related(candidate, "AXWindow", pid: descriptor.process.pid), owner != candidate { return false }
                if let parent = try tree.parent(candidate), try tree.kind(parent).role != "AXApplication" { return false }
                return true
            }
            guard let first = candidates.first else { throw error }
            guard candidates.count == 1 else { throw MCLError(code: .ambiguousTarget, message: "Multiple standalone dialogs.") }
            return first.key
        }
    }

    func native(window: WindowDescriptor, surface: DesktopSurface, lane: String,
                exactWindow: (AXUIElement) -> Void = { _ in },
                reference: (AXUIElement) -> String) throws -> SemanticSnapshot? {
        let query = AXQuery()
        let tree = NativeAXTree(query: query, pid: window.process.pid)
        guard let exact = try ExactAX.windows(window.process.pid, query: query)[window.windowID] else { return nil }
        exactWindow(exact)
        var root = exact
        var traversal = self
        if surface != .window {
            let kind = try tree.kind(exact)
            guard !kind.isSecure && !AppRoutingRegistry().isProtectedSurface(
                bundleID: window.process.bundleID, role: kind.role, subrole: kind.subrole, windowTitle: window.title) else {
                throw MCLError(code: .protectedSurface, message: "Protected window.")
            }
            switch surface {
            case .dialog where !kind.isDialog:
                if try kind.role == "AXWindow" && kind.subrole != "AXFloatingWindow" && query.attributes(exact, ["AXModal"])[0] as? Bool == true { break }
                let count = try query.count(exact, "AXSheets")
                guard count <= 1 else { throw MCLError(code: .ambiguousTarget, message: "Multiple attached sheets.") }
                if count == 1 { root = try query.page(exact, "AXSheets", 0, 1)[0] }
                else {
                    let selected = try directDialog(tree, of: exact)
                    root = selected.root
                    traversal.maxVisited -= selected.inspected
                }
                guard try tree.kind(root).isDialog else { throw MCLError(code: .windowTargetUnverified, message: "Unverified sheet.") }
            case .menu:
                let app = AXUIElementCreateApplication(window.process.pid)
                guard let raw = try query.attributes(app, ["AXMenuBar"])[0], CFGetTypeID(raw) == AXUIElementGetTypeID() else {
                    throw MCLError(code: .notApplicable, message: "Application has no readable menu bar.")
                }
                root = raw as! AXUIElement
                guard try tree.kind(root).role == "AXMenuBar" else { throw MCLError(code: .windowTargetUnverified, message: "Unverified menu bar.") }
            default: break
            }
        }
        return traversal.scan(tree, root: root, window: window, lane: lane, expired: { .now >= query.deadline }, focus: {
            guard surface != .menu, let focused = try query.related(AXUIElementCreateApplication(window.process.pid), "AXFocusedUIElement", pid: window.process.pid),
                  try query.related(focused, "AXWindow", pid: window.process.pid) == exact else { return nil }
            return focused
        }, reference: reference)
    }
}
