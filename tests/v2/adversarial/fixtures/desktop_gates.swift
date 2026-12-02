import Foundation
import MCLContracts

struct FixtureRouter: AppRouterProtocol {
    func route(bundleID: String, intent: DesktopIntent) -> AppRouteDecision {
        .init(bundleID: bundleID, intent: intent, preferredTiers: [.accessibility, .controlledForeground])
    }

    func isProtectedSurface(bundleID: String, role: String?, subrole: String?, windowTitle: String?) -> Bool { false }
    func supportedBundleIDs() -> [String] { ["invalid.example.Fixture"] }
}

@MainActor final class FixtureDriver: DesktopInputDriverProtocol {
    let target = InputTarget(handle: "synthetic-window", generation: 1,
                             process: .init(pid: -1, startTimeMicros: 1, bundleID: "invalid.example.Fixture"), windowID: 1)
    var session = GUISessionState.active
    var receipt = "current-receipt"
    var ref = "current-ref"
    var hasBackgroundRoute = true
    var writeFailsAfterDispatch = false
    private(set) var resolutions = 0
    private(set) var preparations = [DispatchTier]()
    private(set) var writes = 0

    func sessionCheck(context: SessionContext) throws {
        if session == .locked { throw MCLError(code: .sessionLocked, message: "Synthetic lock") }
    }

    func resolve(receipt: String, context: SessionContext) throws -> InputBinding {
        resolutions += 1
        guard receipt == self.receipt else { throw MCLError(code: .staleRef, message: "Synthetic expired receipt") }
        return .init(target: target, receipt: receipt)
    }

    func validate(_ action: InputAction, binding: InputBinding, context: SessionContext) throws {
        guard action.fields["ref"] == .string(ref) else { throw MCLError(code: .staleRef, message: "Synthetic expired ref") }
    }

    func prepare(_ action: InputAction, tier: DispatchTier, binding: InputBinding, context: SessionContext) throws -> PreparedInput? {
        preparations.append(tier)
        if tier == .accessibility && !hasBackgroundRoute { return nil }
        return PreparedInput(check: {}, write: { [self] _ in
            writes += 1
            if writeFailsAfterDispatch { throw MCLError(code: .timeout, message: "Lost synthetic acknowledgement") }
            return InputEffect(true, interference: .noneObserved)
        })
    }

    func manageTarget(_ args: InputArguments, context: SessionContext) throws -> InputTarget { fatalError("Unexpected management") }
    func readManagement(_ args: InputArguments, context: SessionContext) throws -> JSONValue { fatalError("Unexpected management") }
    func prepareManagement(_ args: InputArguments, target: InputTarget, context: SessionContext) throws -> PreparedInput { fatalError("Unexpected management") }
    func sample(window: String, expect: InputArguments, context: SessionContext) -> VerificationSample { .unknown }
    func signal(until: InputArguments, context: SessionContext) -> Bool? { nil }
}

@main struct DesktopGatesProbe {
    @MainActor static func main() async throws {
        let scenario = CommandLine.arguments[1]
        let driver = FixtureDriver()
        let activity: @Sendable () -> ActivitySample = { ActivitySample(idle: 30, lastHardwareInput: 10) }
        let leases = ForegroundLeaseManager(probe: activity)
        let service = DesktopInputService(driver: driver, router: FixtureRouter(), ledger: RequestLedger(),
                                          leases: leases, clock: InputClock(now: { 40 }, activity: activity))
        let strict = SessionContext(clientID: "synthetic-client", laneID: "desktop", laneKind: .desktop, allowForeground: false)
        let permitted = SessionContext(clientID: "synthetic-client", laneID: "desktop", laneKind: .desktop, allowForeground: true)
        let step = JSONValue.object(["op": .string("type"), "text": .string("synthetic"), "ref": .string(driver.ref)])
        let arguments: InputArguments = ["receipt": .string(driver.receipt), "steps": .array([step])]

        switch scenario {
        case "strict-foreground":
            driver.hasBackgroundRoute = false
            let needFallback = await service.executeAct(arguments: arguments, context: strict)
            assertRefusal(needFallback, .foregroundDisallowed)
            let digest = try InputDigest.intent(tool: "act", arguments: arguments)
            let token = try await leases.issueGrant(context: permitted, target: driver.target, intentDigest: digest)
            let withGrant = await service.executeAct(arguments: arguments.merging(["foregroundGrant": .string(token)]) { _, new in new },
                                                     context: strict)
            assertRefusal(withGrant, .foregroundDisallowed)
            precondition(driver.preparations == [.accessibility] && driver.writes == 0)
        case "locked":
            driver.session = .locked
            let reply = await service.executeAct(arguments: arguments, context: permitted)
            assertRefusal(reply, .sessionLocked)
            precondition(driver.resolutions == 0 && driver.preparations.isEmpty && driver.writes == 0)
        case "stale":
            driver.receipt = "replacement-receipt"
            let expired = await service.executeAct(arguments: arguments, context: strict)
            assertRefusal(expired, .staleRef)
            driver.ref = "replacement-ref"
            let staleRef = await service.executeAct(arguments: arguments.merging(["receipt": .string(driver.receipt)]) { _, new in new },
                                                    context: strict)
            assertRefusal(staleRef, .staleRef)
            precondition(driver.resolutions == 2 && driver.preparations.isEmpty && driver.writes == 0)
            let current = await service.executeAct(arguments: [
                "receipt": .string(driver.receipt),
                "steps": .array([.object(["op": .string("type"), "text": .string("synthetic"), "ref": .string(driver.ref)])]),
            ], context: strict)
            precondition(current.structuredContent?["overallOutcome"] == .string("verified_effect") && driver.writes == 1)
        case "uncertain":
            driver.writeFailsAfterDispatch = true
            let batch = arguments.merging(["steps": .array([step, step]), "requestID": .string("stable-request")]) { _, new in new }
            let first = await service.executeAct(arguments: batch, context: permitted)
            precondition(first.structuredContent?["overallOutcome"] == .string("dispatched_unverified"))
            precondition(first.structuredContent?["skippedCount"] == .int(1))
            let replay = await service.executeAct(arguments: batch, context: permitted)
            precondition(first.structuredContent == replay.structuredContent)
            precondition(driver.preparations == [.accessibility] && driver.writes == 1, "Retried an uncertain write or dispatched a later step")

            let journal = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!).appendingPathComponent("journal.json")
            let ledger = try RequestLedger(journal: journal)
            let key = RequestLedger.Key(clientID: "synthetic-client", requestID: "lost-process")
            _ = try await ledger.admit(key, digest: "synthetic-intent")
            try await ledger.markPossible(key)
            let restarted = try RequestLedger(journal: journal)
            do {
                _ = try await restarted.admit(key, digest: "synthetic-intent")
                fatalError("Recovered a possibly-dispatched request as executable")
            } catch let error as MCLError {
                precondition(error.code == .outcomeUnknown && !error.retryable)
            }
        default: fatalError("Unknown scenario")
        }
        print("pass \(scenario)")
    }

    static func assertRefusal(_ result: MCPCallResult, _ code: MCLErrorCode) {
        let receipt = result.structuredContent
        let first = receipt?["steps"]?.arrayValue?.first
        precondition(result.isError && receipt?["overallOutcome"] == .string("refused_before_dispatch"))
        precondition(first?["reason"] == .string(code.rawValue), "Wrong desktop gate: \(String(describing: receipt))")
    }
}
