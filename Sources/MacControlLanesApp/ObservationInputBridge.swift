#if MCL_INTEGRATED_TRANSPORTS
import ApplicationServices
import Foundation
import MCLContracts
import MCLDesktopInput
import MCLDesktopObserve

@MainActor final class ObservationInputBridge: DesktopInputDriverProtocol {
    private let router: any AppRouterProtocol, live: LiveMacOSInputDriver
    private struct Target {
        let evidence: ObservationEvidence, window: AXUIElement, responder: AXUIElement, focusedRef: String?
    }
    private var target: Target?
    private var actionDriver: (ref: String, driver: LiveMacOSInputDriver)?
    private var stale: MCLError { MCLError(code: .staleRef, message: "No current, exact input evidence.") }

    init(router: any AppRouterProtocol) { self.router = router; live = LiveMacOSInputDriver(router: router) }

    func register(_ evidence: ObservationEvidence, context: SessionContext) throws {
        target = nil; actionDriver = nil
        guard evidence.surface == .window, let root = evidence.nodes.first(where: { $0.parentRef == nil && !$0.secure }) else { throw stale }
        let window = try evidence.resolveLiveAXElement(receipt: evidence.receipt, ref: root.ref, context: context)
        let app = AXUIElementCreateApplication(evidence.window.process.pid)
        var raw: CFTypeRef?
        guard AXUIElementSetMessagingTimeout(app, 0.25) == .success,
              AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw stale }
        let responder = raw as! AXUIElement
        let focused = evidence.nodes.filter { $0.focused && !$0.secure && $0.enabled }
        let focusedRef: String?
        if focused.count == 1, let ref = focused.first?.ref,
           let element = try? evidence.resolveLiveAXElement(receipt: evidence.receipt, ref: ref, context: context), CFEqual(element, responder) {
            focusedRef = ref
        } else { focusedRef = nil }
        let bound = Target(evidence: evidence, window: window, responder: responder, focusedRef: focusedRef)
        try install(bound, ref: nil, context: context, on: live)
        target = bound
    }

    private func install(_ target: Target, ref: String?, context: SessionContext, on driver: LiveMacOSInputDriver) throws {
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

    private func driver(for action: InputAction, binding: InputBinding, context: SessionContext) throws -> LiveMacOSInputDriver {
        guard let target, target.evidence.receipt == binding.receipt, target.evidence.isCurrent(context: context) else { throw stale }
        let ref = (action.fields["ref"] ?? action.fields["at"])?.stringValue ?? (action.intent == .type ? target.focusedRef : nil)
        guard let ref else { return live }
        if let actionDriver, actionDriver.ref == ref { return actionDriver.driver }
        let driver = LiveMacOSInputDriver(router: router)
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
