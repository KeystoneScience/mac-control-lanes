import ApplicationServices
import Foundation
import MCLContracts

struct TextSplice {
    let expected: String, caret: NSRange
    init(source: String, range: NSRange, insertion: String) throws {
        guard source.utf16.count <= 262144, range.location >= 0, range.length >= 0,
            range.location <= source.utf16.count, range.length <= source.utf16.count - range.location,
            Range(range, in: source) != nil
        else { throw failure(.staleRef) }
        let utf16 = source as NSString
        for offset in [range.location, NSMaxRange(range)] where offset < utf16.length {
            guard utf16.rangeOfComposedCharacterSequence(at: offset).location == offset else {
                throw failure(.staleRef)
            }
        }
        expected = utf16.replacingCharacters(in: range, with: insertion)
        caret = NSRange(location: range.location + insertion.utf16.count, length: 0)
    }

    static func selection(source: String, fields: InputArguments) throws -> NSRange {
        let text = source as NSString
        let needle = try fields.string("text", max: 16384)
        let prefix = fields["prefix"]?.stringValue ?? ""
        let suffix = fields["suffix"]?.stringValue ?? ""
        var hit: NSRange?
        var start = 0
        while start < text.length {
            let found = text.range(
                of: needle, options: .literal, range: NSRange(location: start, length: text.length - start))
            if found.location == NSNotFound { break }
            let end = NSMaxRange(found)
            let before = prefix.utf16.count
            let after = suffix.utf16.count
            if found.location >= before, end <= text.length - after,
                text.substring(with: NSRange(location: found.location - before, length: before)).utf16.elementsEqual(
                    prefix.utf16),
                text.substring(with: NSRange(location: end, length: after)).utf16.elementsEqual(suffix.utf16)
            {
                guard hit == nil else { throw failure(.ambiguousTarget) }
                hit = found
            }
            start = found.location + 1
        }
        guard let hit else { throw failure(.staleRef) }
        switch fields["edge"]?.stringValue {
        case "before": return .init(location: hit.location, length: 0)
        case "after": return .init(location: NSMaxRange(hit), length: 0)
        default: return hit
        }
    }
}

enum TextWriteRoute {
    case selectedText, plainValue

    static func choose(
        selectedSettable: Bool, wholeSelection: Bool, replaceAll: Bool, plainValueAvailable: Bool, notes: Bool
    ) -> Self? {
        if selectedSettable { return !replaceAll || wholeSelection ? .selectedText : nil }
        return plainValueAvailable && !notes ? .plainValue : nil
    }

    func plan(
        check: @escaping PreparedInput.Check, splice: TextSplice, insertion: String,
        write: @escaping @MainActor @Sendable (TextWriteRoute, String) throws -> Void,
        readback: @escaping @MainActor @Sendable () throws -> (String, NSRange?)
    ) -> PreparedInput {
        PreparedInput(check: check) { _ in
            try write(self, self == .selectedText ? insertion : splice.expected)
            let (observed, caret) = try readback()
            return InputEffect(observed.utf16.elementsEqual(splice.expected.utf16) && caret == splice.caret)
        }
    }
}

extension LiveMacOSInputDriver {
    func selectedRange(_ node: AXUIElement) -> NSRange? {
        guard let raw = read(node, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else {
            return nil
        }
        var range = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }
    func boundedText(_ node: AXUIElement) throws -> String {
        guard let count = read(node, kAXNumberOfCharactersAttribute) as? Int, (0...262144).contains(count),
            let text = read(node, kAXValueAttribute) as? String, text.utf16.count == count
        else { throw failure(.windowTargetUnverified) }
        return text
    }
    func scalar(_ raw: CFTypeRef?) -> JSONValue? {
        if let string = raw as? String { return .string(string) }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return CFNumberIsFloatType(number) ? .double(number.doubleValue) : .int(number.int64Value)
        }
        return nil
    }
    func native(_ value: JSONValue) throws -> CFTypeRef {
        switch value {
        case .string(let text): return text as CFString
        case .int(let num): return NSNumber(value: num)
        case .double(let num): return NSNumber(value: num)
        case .bool(let flag): return NSNumber(value: flag)
        default: throw failure(.invalidRequest)
        }
    }
    func axPlan(_ action: InputAction, observed: NativeInputObservation, check: @escaping PreparedInput.Check) throws
        -> PreparedInput?
    {
        let node = action.ref.flatMap { observed.elements[$0] } ?? observed.responder
        switch action.intent {
        case .type, .selectText:
            guard ["AXTextArea", "AXTextField", "AXComboBox"].contains(read(node, kAXRoleAttribute) as? String ?? "")
            else { return nil }
            let source = try boundedText(node)
            let sameText: PreparedInput.Check = {
                try check()
                guard try self.boundedText(node).utf16.elementsEqual(source.utf16) else { throw failure(.staleRef) }
            }
            if action.intent == .selectText {
                guard try canSet(node, kAXSelectedTextRangeAttribute) else { return nil }
                let range = try TextSplice.selection(source: source, fields: action.fields)
                return PreparedInput(check: sameText) { _ in
                    var nativeRange = CFRange(location: range.location, length: range.length)
                    guard let value = AXValueCreate(.cfRange, &nativeRange) else { throw failure(.internalError) }
                    try self.write(node, kAXSelectedTextRangeAttribute, value)
                    try sameText()
                    return InputEffect(self.selectedRange(node) == range)
                }
            }
            guard let selected = selectedRange(node) else { throw failure(.staleRef) }
            let replacement = try action.fields.string("text", empty: true, max: 16384)
            let replaceAll = action.fields["mode"]?.stringValue == "replace"
            let affected = replaceAll ? NSRange(location: 0, length: source.utf16.count) : selected
            let splice = try TextSplice(source: source, range: affected, insertion: replacement)
            let useSelection = try canSet(node, kAXSelectedTextAttribute)
            let pre: PreparedInput.Check = {
                try sameText()
                guard self.selectedRange(node) == selected else { throw failure(.staleRef) }
            }
            if !replaceAll && replacement.isEmpty {
                return PreparedInput(check: pre) { _ in InputEffect(true, reason: "no_change") }
            }
            let notes = observed.descriptor.process.bundleID == "com.apple.Notes"
            var plain = false
            if !useSelection, !notes, let ref = action.ref, observed.plainTextRefs.contains(ref) {
                plain = try canSet(node, kAXValueAttribute)
            }
            guard
                let route = TextWriteRoute.choose(
                    selectedSettable: useSelection, wholeSelection: selected == affected, replaceAll: replaceAll,
                    plainValueAvailable: plain, notes: notes)
            else { return nil }
            return route.plan(check: pre, splice: splice, insertion: replacement) { route, text in
                try self.write(
                    node, route == .selectedText ? kAXSelectedTextAttribute : kAXValueAttribute, text as CFString)
            } readback: {
                try check()
                let result = (try self.boundedText(node), self.selectedRange(node))
                try check()
                return result
            }
        case .setValue:
            guard observed.descriptor.process.bundleID != "com.apple.Notes", let value = action.fields["value"],
                try canSet(node, kAXValueAttribute)
            else { return nil }
            return PreparedInput(check: check) { _ in
                try self.write(node, kAXValueAttribute, self.native(value))
                try check()
                return InputEffect(self.scalar(self.read(node, kAXValueAttribute)) == value)
            }
        case .click, .menu, .ax:
            guard action.ref != nil else { return nil }
            if action.intent == .click,
                (action.fields["button"]?.stringValue ?? "left") != "left"
                    || (action.fields["count"]?.intValue ?? 1) != 1
            {
                return nil
            }
            if action.intent == .menu, read(node, kAXRoleAttribute) as? String != "AXMenuItem" {
                throw failure(.staleRef)
            }
            let name = action.fields["name"]?.stringValue ?? kAXPressAction
            guard try advertises(node, name) else { return nil }
            return PreparedInput(check: {
                try check()
                guard self.read(node, kAXEnabledAttribute) as? Bool == true, try self.advertises(node, name) else {
                    throw failure(.staleRef)
                }
            }) { _ in
                guard AXUIElementPerformAction(node, name as CFString) == .success else {
                    throw failure(.outcomeUnknown)
                }
                try check()
                return InputEffect(observed.witness(action))
            }
        default: return nil
        }
    }
}
