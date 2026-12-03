import Foundation
import MCLContracts

enum CompactNotation {
    private static let roles = [
        "button": "btn", "pushbutton": "btn", "checkbox": "chk", "switch": "switch",
        "textarea": "edit", "textfield": "edit", "securetextfield": "edit", "textbox": "edit",
        "searchfield": "edit", "searchbox": "edit", "row": "row", "listitem": "row", "treeitem": "row",
        "outline": "list", "table": "list", "grid": "list", "treegrid": "list", "tree": "list",
        "listbox": "list", "statictext": "txt", "text": "txt", "inlinetextbox": "txt",
        "paragraph": "txt", "heading": "h", "alertdialog": "alert", "sheet": "dialog",
        "menuitem": "item", "option": "item", "radiobutton": "radio", "window": "win",
        "scrollarea": "scroll", "splitgroup": "group", "toolbar": "toolbar", "combobox": "combo",
        "popupbutton": "combo", "webarea": "web", "rootwebarea": "web", "tablerow": "row"
    ]

    static func role(_ raw: String) -> String {
        let lower = raw.lowercased()
        let name = lower.hasPrefix("ax") ? String(lower.dropFirst(2)) : lower
        return roles[name] ?? (name.isEmpty ? "unknown" : name)
    }

    static func quote(_ value: String) -> String {
        var output = "\""
        output.reserveCapacity(value.utf8.count + 2)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: output += "\\\""
            case 0x5C: output += "\\\\"
            case 0x0A: output += "\\n"
            case 0x0D: output += "\\r"
            case 0x09: output += "\\t"
            default:
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator:
                    output += "\\u{" + String(scalar.value, radix: 16) + "}"
                default: output.unicodeScalars.append(scalar)
                }
            }
        }
        output.append("\"")
        return output
    }

    static func atom(_ value: String) -> String {
        guard let first = value.utf8.first, isAlphanumeric(first), value != "null",
              value.utf8.allSatisfy({ isAlphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 })
        else { return quote(value) }
        return value
    }

    private static let flags: Set<String> = ["focused", "unfocused", "selected", "unselected", "enabled", "disabled",
                                             "onscreen", "offscreen", "checked", "unchecked", "empty", "in"]

    static func label(_ value: String) -> String { flags.contains(value) ? quote(value) : atom(value) }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
    }

    static func estimate(_ text: String) -> Int { (text.utf8.count + 2) / 3 }

    private static let alphabet = Array("0123456789abcdef".utf8)

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        var result: [UInt8] = []
        result.reserveCapacity(64)
        for byte in bytes { result.append(alphabet[Int(byte >> 4)]); result.append(alphabet[Int(byte & 15)]) }
        return String(decoding: result, as: UTF8.self)
    }

    static func equal(_ left: String?, _ right: String?) -> Bool {
        if let left, let right { return left.utf8.elementsEqual(right.utf8) }
        return left == nil && right == nil
    }

    static func excerpt(_ value: String, limit: Int) -> (text: String, more: Bool) {
        let end = value.index(value.startIndex, offsetBy: max(0, limit), limitedBy: value.endIndex) ?? value.endIndex
        guard end != value.endIndex else { return (value, false) }
        var cut = end
        if value.utf8[..<end].contains(0xe2) {
            var open: [String.Index] = [], isolates: [Int] = []
            let scalars = value.unicodeScalars[..<end]
            scan: for position in scalars.indices {
                switch scalars[position].value {
                case 0x2066...0x2068: isolates.append(open.count); open.append(position)
                case 0x202a, 0x202b, 0x202d, 0x202e: open.append(position)
                case 0x202c:
                    guard open.count > (isolates.last.map { $0 + 1 } ?? 0) else { cut = position; break scan }
                    open.removeLast()
                case 0x2069:
                    guard let isolate = isolates.popLast() else { cut = position; break scan }
                    open.removeSubrange(isolate...)
                default: break
                }
            }
            cut = open.first ?? cut
        }
        return (String(value[..<cut]) + "…", true)
    }

    static func node(_ source: SemanticNode, parent: String?, value: String?, bounds: Bool, counts: Bool = true) -> SemanticNode {
        var label = source.label
        if source.secure, let secret = source.value, !secret.isEmpty, label?.contains(secret) == true {
            label = label?.replacingOccurrences(of: secret, with: "<redacted>")
        }
        return SemanticNode(ref: source.ref, parentRef: parent, role: source.role, subrole: source.subrole,
                     label: label, value: source.secure ? "<redacted>" : value, identifier: source.secure ? nil : source.identifier, focused: source.focused,
                     selected: source.selected, enabled: source.enabled, checked: source.checked,
                     secure: source.secure, visible: source.visible, actions: source.actions,
                     bounds: bounds ? source.bounds.flatMap { [$0.x, $0.y, $0.width, $0.height].allSatisfy(\.isFinite) ? $0 : nil } : nil, childCount: counts ? source.childCount : nil,
                     extraState: source.secure ? nil : source.extraState)
    }

    static func fields(_ node: SemanticNode, more: Bool, desktop: Bool = false) -> [String: String] {
        var fields = ["role": atom(role(node.role))]
        if let text = node.label, !text.isEmpty { fields["label"] = label(text) }
        if node.focused { fields["focused"] = "true" }
        if node.selected { fields["selected"] = "true" }
        if !node.enabled { fields["enabled"] = "false" }
        if !node.visible { fields["visible"] = "false" }
        if let checked = node.checked { fields["checked"] = String(checked) }
        if node.secure { fields["value"] = "<redacted>" }
        else if let value = node.value { fields["value"] = atom(value) }
        if more { fields["more"] = "text" }
        if let subrole = desktop ? displaySubrole(node) : node.subrole, !subrole.isEmpty { fields["kind"] = atom(subrole) }
        if let identifier = desktop ? displayIdentifier(node.identifier) : node.identifier { fields["id"] = atom(identifier) }
        let actions = desktop ? displayActions(node) : node.actions
        if !actions.isEmpty { fields["actions"] = actions.sorted().map(atom).joined(separator: ",") }
        if let state = node.extraState, !state.isEmpty {
            fields["state"] = state.keys.sorted().map { quote($0) + ":" + quote(state[$0]!) }.joined(separator: ",")
        }
        if let box = node.bounds {
            fields["box"] = [box.x, box.y, box.width, box.height].map {
                let number = String($0)
                return number.hasSuffix(".0") ? number.dropLast(2) : number[...]
            }.joined(separator: ",")
        }
        return fields
    }

    private static func displayIdentifier(_ identifier: String?) -> String? {
        guard let identifier, !identifier.isEmpty else { return nil }
        if identifier.hasPrefix("_NS:"), identifier.utf8.count > 4, identifier.utf8.dropFirst(4).allSatisfy({ (48...57).contains($0) }) { return nil }
        if identifier.utf8.count == 36, UUID(uuidString: identifier) != nil { return nil }
        return identifier
    }

    private static func displaySubrole(_ node: SemanticNode) -> String? {
        guard let subrole = node.subrole else { return nil }
        let role = role(node.role)
        if (role == "win" && subrole == "AXStandardWindow") || (role == "row" && subrole == "AXTableRow") { return nil }
        return subrole
    }

    private static func displayActions(_ node: SemanticNode) -> [String] {
        let role = role(node.role)
        return node.actions.filter { action in
            if action == "AXPress" && ["btn", "chk", "radio", "item", "switch", "tab"].contains(role) { return false }
            if action == "AXRaise" && role == "win" { return false }
            if role == "scroll", ["AXScrollDownByPage", "AXScrollUpByPage", "AXScrollLeftByPage", "AXScrollRightByPage"].contains(action) { return false }
            return true
        }
    }

    static let fieldOrder = ["role", "label", "rows", "items", "seen", "total", "shown", "focused", "selected",
                             "enabled", "visible", "checked", "value", "more", "kind", "id", "actions", "state", "box"]

    static func field(_ key: String, _ value: String?) -> String {
        switch key {
        case "focused": return value == nil ? "unfocused" : "focused"
        case "selected": return value == nil ? "unselected" : "selected"
        case "enabled": return value == nil ? "enabled" : "disabled"
        case "visible": return value == nil ? "onscreen" : "offscreen"
        case "checked" where value != nil: return value == "true" ? "checked" : "unchecked"
        case "value" where value == "\"\"": return "empty"
        case "value": return "=" + (value ?? "null")
        case "actions": return value.map { "!" + $0 } ?? "actions=null"
        default: return key + "=" + (value ?? "null")
        }
    }

    static func appendedValue(from previous: String, to current: String) -> String? {
        guard previous != "<redacted>", current != "<redacted>" else { return nil }
        func escapedBytes(_ token: String) -> Substring.UTF8View {
            let bytes = token[...].utf8
            return bytes.first == 0x22 ? bytes.dropFirst().dropLast() : bytes
        }
        let prefix = escapedBytes(previous), next = escapedBytes(current)
        guard prefix.count >= 8, next.count > prefix.count, next.starts(with: prefix) else { return nil }
        let suffix = next.dropFirst(prefix.count)
        guard let last = prefix.last, last < 128, last != 0x7d, let first = suffix.first, first < 128,
              !suffix.starts(with: "\\u".utf8), !(previous.hasSuffix("\\r\"") && suffix.starts(with: "\\n".utf8)) else { return nil }
        return "+=\"" + String(decoding: suffix, as: UTF8.self) + "\""
    }

    static func outlineFields(_ fields: [String: String]) -> [String] {
        fieldOrder.compactMap { key in
            guard let value = fields[key] else { return nil }
            switch key {
            case "role", "label": return value
            case "rows", "items": return key + "=" + (fields["shown"].map { $0 + "/" } ?? "") + value
            case "shown" where fields["rows"] != nil || fields["items"] != nil: return nil
            default: return field(key, value)
            }
        }
    }
}

struct OutlineRecord: Equatable {
    let ref: String
    let parent: String?
    let depth: Int
    var fields: [String: String]

    static func == (left: Self, right: Self) -> Bool {
        left.depth == right.depth && CompactNotation.equal(left.ref, right.ref) && CompactNotation.equal(left.parent, right.parent) &&
        left.fields.count == right.fields.count && left.fields.allSatisfy { CompactNotation.equal($0.value, right.fields[$0.key]) }
    }

    var body: String {
        ([CompactNotation.atom(ref)] + CompactNotation.outlineFields(fields)).joined(separator: " ")
    }
}
