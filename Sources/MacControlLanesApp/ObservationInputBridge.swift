#if MCL_INTEGRATED_TRANSPORTS
import ApplicationServices
import Foundation
import MCLContracts
import MCLDesktopInput
import MCLDesktopObserve

@MainActor protocol ObservationRegisteringDriver: DesktopInputDriverProtocol {
    func registerObservation(receipt: String, observation: NativeInputObservation, context: SessionContext) throws
}
extension LiveMacOSInputDriver: ObservationRegisteringDriver {}

@MainActor final class ObservationInputBridge: DesktopInputDriverProtocol {
    private let makeDriver: () -> any ObservationRegisteringDriver, live: any ObservationRegisteringDriver
    private let focusedElement: (Int32, AXUIElement) throws -> AXUIElement
    private struct Target {
        let evidence: ObservationEvidence, window: AXUIElement, responder: AXUIElement, focusedRef: String?
    }
    private var target: Target?
    private var actionDriver: (ref: String, driver: any ObservationRegisteringDriver)?
    private var stale: MCLError { MCLError(code: .staleRef, message: "No current, exact input evidence.") }

    convenience init(router: any AppRouterProtocol) {
        self.init(makeDriver: { LiveMacOSInputDriver(router: router) }, focusedElement: Self.focusedResponder)
    }

    init(makeDriver: @escaping () -> any ObservationRegisteringDriver, focusedElement: @escaping (Int32, AXUIElement) throws -> AXUIElement) {
        self.makeDriver = makeDriver; live = makeDriver(); self.focusedElement = focusedElement
    }

    private static func focusedResponder(pid: Int32, window: AXUIElement) throws -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        func element(_ owner: AXUIElement, _ attribute: String) throws -> AXUIElement {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(owner, attribute as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw MCLError(code: .wrongElementFocused, message: "No verified focused responder.") }
            return raw as! AXUIElement
        }
        guard AXUIElementSetMessagingTimeout(app, 0.25) == .success,
              try CFEqual(element(app, kAXFocusedWindowAttribute), window) else { throw MCLError(code: .wrongWindowFocused, message: "Observed window is not the app's focused window.") }
        let responder = try element(app, kAXFocusedUIElementAttribute)
        guard CFEqual(responder, window) || (try? element(responder, kAXWindowAttribute)) == window else { throw MCLError(code: .wrongElementFocused, message: "Focused responder belongs to another window.") }
        return responder
    }

    func register(_ evidence: ObservationEvidence, context: SessionContext) throws {
        target = nil; actionDriver = nil
        guard evidence.surface == .window, let root = evidence.nodes.first(where: { $0.parentRef == nil && !$0.secure }) else { throw stale }
        let window = try evidence.resolveLiveAXElement(receipt: evidence.receipt, ref: root.ref, context: context)
        let responder = try focusedElement(evidence.window.process.pid, window)
        let editable = evidence.nodes.filter { !$0.secure && $0.enabled && ["AXTextArea", "AXTextField", "AXComboBox"].contains($0.role) }
        let candidates = editable.count == 1 ? editable : editable.filter(\.focused)
        let focusedRef = candidates.first { node in
            guard let element = try? evidence.resolveLiveAXElement(receipt: evidence.receipt, ref: node.ref, context: context) else { return false }
            return CFEqual(element, responder)
        }?.ref
        let bound = Target(evidence: evidence, window: window, responder: responder, focusedRef: focusedRef)
        try install(bound, ref: nil, context: context, on: live)
        target = bound
    }

    private func install(_ target: Target, ref: String?, context: SessionContext, on driver: any ObservationRegisteringDriver) throws {
        let evidence = target.evidence
        let elements = try ref.map { [$0: try evidence.resolveLiveAXElement(receipt: evidence.receipt, ref: $0, context: context)] } ?? [:]
        let observation = NativeInputObservation(descriptor: evidence.window, window: target.window, responder: target.responder, elements: elements,
            expires: evidence.expires, complete: evidence.complete, fresh: { evidence.isCurrent(context: context) }, qualified: { action, tier in
                guard tier == .accessibility, let ref, let element = elements[ref],
                      let current = try? evidence.resolveLiveAXElement(receipt: evidence.receipt, ref: ref, context: context) else { return false }
                return CFEqual(element, current)
            })
        try driver.registerObservation(receipt: evidence.receipt, observation: observation, context: context)
    }

    private func driver(for action: InputAction, binding: InputBinding, context: SessionContext) throws -> any ObservationRegisteringDriver {
        guard let target, target.evidence.receipt == binding.receipt, target.evidence.isCurrent(context: context) else { throw stale }
        let ref = (action.fields["ref"] ?? action.fields["at"])?.stringValue ?? (action.intent == .type ? target.focusedRef : nil)
        guard let ref else { return live }
        if let actionDriver, actionDriver.ref == ref { return actionDriver.driver }
        let driver = makeDriver()
        try install(target, ref: ref, context: context, on: driver)
        actionDriver = (ref, driver)
        return driver
    }

    func sessionCheck(context: SessionContext) throws { try live.sessionCheck(context: context) }
    func resolve(receipt: String, context: SessionContext) throws -> InputBinding { try live.resolve(receipt: receipt, context: context) }
    func validate(_ action: InputAction, binding: InputBinding, context: SessionContext) throws {
        try driver(for: action, binding: binding, context: context).validate(action, binding: binding, context: context)
    }
    func prepare(_ action: InputAction, tier: DispatchTier, binding: InputBinding, context: SessionContext) throws -> PreparedInput? {
        try driver(for: action, binding: binding, context: context).prepare(action, tier: tier, binding: binding, context: context)
    }
    func manageTarget(_ args: InputArguments, context: SessionContext) throws -> InputTarget { try live.manageTarget(args, context: context) }
    func readManagement(_ args: InputArguments, context: SessionContext) throws -> JSONValue { try live.readManagement(args, context: context) }
    func prepareManagement(_ args: InputArguments, target: InputTarget, context: SessionContext) throws -> PreparedInput {
        try live.prepareManagement(args, target: target, context: context)
    }
    func sample(window: String, expect: InputArguments, context: SessionContext) -> VerificationSample { live.sample(window: window, expect: expect, context: context) }
    func signal(until: InputArguments, context: SessionContext) -> Bool? { live.signal(until: until, context: context) }
}
#endif
