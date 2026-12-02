import Foundation
import MCLContracts
import Synchronization

struct RecordedCommand: Equatable, Sendable {
    let method: String
    let parameters: CDPFields
    let session: String?
}

actor RecordingTransport: CDPTransportProtocol {
    nonisolated let events = AsyncStream<CDPEvent> { $0.finish() }
    private(set) var commands = [RecordedCommand]()

    func send(_ method: String, params: CDPFields, sessionId: String?) async throws -> CDPFields {
        commands.append(RecordedCommand(method: method, parameters: params, session: sessionId))
        switch method {
        case "Page.getLayoutMetrics": return ["syntheticWitness": .bool(true)]
        case "Runtime.runIfWaitingForDebugger", "Target.detachFromTarget": return [:]
        default: throw MCLError(code: .internalError, message: "Unexpected CDP command \(method)")
        }
    }

    func shutdown() async {}
}

final class EventRecorder: Sendable {
    private let events = Mutex<[String]>([])
    func append(_ event: ScopedCDPEvent) { events.withLock { $0.append(event.event.method) } }
    var methods: [String] { events.withLock { $0 } }
}

@main struct BrowserGatesProbe {
    static func main() async throws {
        let scenario = CommandLine.arguments[1]
        let recorder = EventRecorder()
        let transport = RecordingTransport()
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!)
        let ledger = TabLedger(root: root, transport: transport, initialTargetIDs: ["shared-page"], deliver: recorder.append)
        let owner = try await ledger.openSession(profileBinding: "synthetic-profile", browserContextID: "fixture-context")
        let other = try await ledger.openSession(profileBinding: "synthetic-profile", browserContextID: "fixture-context")
        let borrowed = scenario == "borrowed-close"
        let page = CDPTargetInfo(targetID: borrowed ? "shared-page" : "owned-page", type: "page",
                                 url: "https://fixture.invalid/", browserContextID: "fixture-context")
        let key = try await ledger.record(page, attachment: "parent-session", as: borrowed ? .borrowed : .created, clientID: owner)

        switch scenario {
        case "session-isolation":
            try await expect(.unauthorized) {
                _ = try await ledger.send(clientID: other, tabHandle: key.tabHandle, method: "Page.getLayoutMetrics")
            }
            try await expect(.unauthorized) {
                _ = try await ledger.send(clientID: owner, tabHandle: key.tabHandle + "-forged", method: "Page.getLayoutMetrics")
            }
            try await expect(.foreignContextDenied) {
                _ = try await ledger.send(clientID: owner, tabHandle: key.tabHandle, method: "Page.getLayoutMetrics",
                                          params: ["browserContextId": .string("foreign-context")])
            }
            let foreignTabs = await ledger.tabs(clientID: other)
            let deniedCommands = await transport.commands
            precondition(foreignTabs.isEmpty && deniedCommands.isEmpty)
            try await proveParent(ledger, owner, key)
            _ = await ledger.detachSession(clientID: owner)
            let countAfterDetach = await transport.commands.count
            try await expect(.staleRef) {
                _ = try await ledger.send(clientID: owner, tabHandle: key.tabHandle, method: "Page.getLayoutMetrics")
            }
            let countAfterReuse = await transport.commands.count
            precondition(countAfterDetach == countAfterReuse)
        case "borrowed-close":
            try await expect(.borrowedTabCloseDenied) {
                try await ledger.closeTab(clientID: owner, tabHandle: key.tabHandle)
            }
            try await expect(.borrowedTabCloseDenied) {
                _ = try await ledger.send(clientID: owner, tabHandle: key.tabHandle, method: "Page.close")
            }
            let beforeCleanup = await transport.commands
            precondition(beforeCleanup.isEmpty)
            let report = await ledger.closeSession(clientID: owner)
            precondition(report.sharedReleased == 1 && report.attempted == 0 && report.closed == 0)
            let commands = await transport.commands
            precondition(commands == [RecordedCommand(method: "Target.detachFromTarget",
                                                       parameters: ["sessionId": .string("parent-session")], session: nil)])
        case "privileged-oopif":
            let quarantine = await ledger.route(attach(session: "privileged-child",
                url: "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/prompt.html"))
            guard let quarantine else { fatalError("Paused privileged OOPIF was not quarantined") }
            await quarantine.value
            _ = await ledger.route(CDPEvent("Page.loadEventFired", ["name": .string("protected-fixture")], sessionId: "privileged-child"))
            precondition(recorder.methods.isEmpty, "Privileged child event escaped quarantine")
            _ = await ledger.route(attach(session: "ordinary-child", url: "https://child.fixture.invalid/", paused: false))
            _ = await ledger.route(CDPEvent("Page.loadEventFired", [:], sessionId: "ordinary-child"))
            precondition(recorder.methods == ["Page.loadEventFired"], "Ordinary owned OOPIF was suppressed too")
            try await proveParent(ledger, owner, key)
            let commands = await transport.commands
            precondition(commands == [
                RecordedCommand(method: "Runtime.runIfWaitingForDebugger", parameters: [:], session: "privileged-child"),
                RecordedCommand(method: "Target.detachFromTarget", parameters: ["sessionId": .string("privileged-child")], session: "parent-session"),
                RecordedCommand(method: "Page.getLayoutMetrics", parameters: [:], session: "parent-session"),
            ], "Incorrect resume/detach order or wrong target: \(commands)")
        case "service-worker":
            for method in ["ServiceWorker.enable", "ServiceWorker.stopAllWorkers"] {
                try await expect(.permissionDenied) {
                    _ = try await ledger.send(clientID: owner, tabHandle: key.tabHandle, method: method)
                }
            }
            let deniedCommands = await transport.commands
            precondition(deniedCommands.isEmpty)
            try await proveParent(ledger, owner, key)
        default: fatalError("Unknown scenario")
        }
        print("pass \(scenario)")
    }

    static func expect(_ code: MCLErrorCode, _ operation: @Sendable () async throws -> Void) async throws {
        do {
            try await operation()
            fatalError("Expected \(code.rawValue) before CDP dispatch")
        } catch let error as MCLError {
            precondition(error.code == code, "Expected \(code.rawValue), got \(error.code.rawValue)")
        }
    }

    static func proveParent(_ ledger: TabLedger, _ owner: UUID, _ key: TabLedgerKey) async throws {
        let result = try await ledger.send(clientID: owner, tabHandle: key.tabHandle, method: "Page.getLayoutMetrics")
        precondition(result["syntheticWitness"] == .bool(true))
    }

    static func attach(session: String, url: String, paused: Bool = true) -> CDPEvent {
        CDPEvent("Target.attachedToTarget", [
            "sessionId": .string(session), "waitingForDebugger": .bool(paused),
            "targetInfo": .object([
                "targetId": .string("target-" + session), "type": .string("iframe"),
                "url": .string(url), "browserContextId": .string("fixture-context"),
            ]),
        ], sessionId: "parent-session")
    }
}
