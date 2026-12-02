import AppKit
import Carbon
import MCLContracts

/// A trusted app adapter may propose a literal edit to a specific document property.
/// The caller cannot provide a script, Apple Event class/command, target PID or application URL.
@MainActor public struct ScopedDocumentEdit {
    let documentID: String, objectClass: OSType, property: OSType, text: String
    let precondition: PreparedInput.Check
    public init(
        documentID: String, objectClass: OSType, property: OSType, text: String,
        precondition: @escaping PreparedInput.Check
    ) {
        self.documentID = documentID
        self.objectClass = objectClass
        self.property = property
        self.text = text
        self.precondition = precondition
    }
    private func selector(_ kind: OSType, container: NSAppleEventDescriptor, form: OSType, key: NSAppleEventDescriptor)
        throws -> NSAppleEventDescriptor
    {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(.init(typeCode: kind), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        record.setDescriptor(.init(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(key, forKeyword: AEKeyword(keyAEKeyData))
        guard let specifier = record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) else {
            throw failure(.unsupported)
        }
        return specifier
    }
    func plan(observed: NativeInputObservation, action: InputAction, check: @escaping PreparedInput.Check) throws
        -> PreparedInput
    {
        guard [.type, .setValue].contains(action.intent), !documentID.isEmpty,
            documentID == observed.descriptor.documentID
        else { throw failure(.staleRef) }
        let target = NSAppleEventDescriptor(processIdentifier: observed.descriptor.process.pid)
        let document = try selector(
            objectClass, container: .null(), form: OSType(formUniqueID), key: .init(string: documentID))
        let field = try selector(
            OSType(cProperty), container: document, form: OSType(formPropertyID), key: .init(typeCode: property))
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAESetData), targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(field, forKeyword: AEKeyword(keyDirectObject))
        event.setParam(.init(string: text), forKeyword: AEKeyword(keyAEData))
        let gate: PreparedInput.Check = {
            try check()
            try precondition()
            guard let desc = target.aeDesc,
                AEDeterminePermissionToAutomateTarget(desc, AEEventClass(kAECoreSuite), AEEventID(kAESetData), false)
                    == noErr
            else { throw failure(.permissionDenied) }
        }
        try gate()
        return PreparedInput(check: gate) { _ in
            let reply = try event.sendEvent(options: [.neverInteract, .waitForReply, .dontRecord], timeout: 1)
            guard (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0 else {
                throw failure(.outcomeUnknown)
            }
            try check()
            return InputEffect(observed.witness(action))
        }
    }
}
