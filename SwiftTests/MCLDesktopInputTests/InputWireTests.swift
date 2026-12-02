import Foundation
import MCLContracts
import Testing

@testable import MCLDesktopInput

@Suite @MainActor struct MCLDesktopInputWireTests {
    @Test func inputWireBytes() async throws {
        let fixture = Fixture(), service = fixture.service, context = fixture.context()
        let act = await service.executeAct(
            arguments: fixture.args(.array([fixture.press, fixture.press, fixture.press])), context: context)
        let manage = await service.executeManage(
            arguments: ["op": .string("window.minimize"), "window": .string("win"), "requestID": .string("min")], context: context)
        let read = await service.executeManage(arguments: ["op": .string("app.list")], context: context)
        fixture.driver.samples = [.satisfied("witness"), .satisfied("witness")]
        let verify = await service.executeVerifyState(
            arguments: ["window": .string("win"), "expect": .object(["windowExists": .bool(true)])], context: context)
        let wait = await service.executeWaitForUser(
            arguments: ["until": .object(["kind": .string("idle")]), "timeoutSec": .int(1)], context: context)
        let error = await service.executeAct(arguments: [:], context: context)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(try encoder.encode(act).count == 515)
        #expect(try encoder.encode(manage).count == 321)
        #expect(try encoder.encode(read).count == 101)
        #expect(try encoder.encode(verify).count == 162)
        #expect(try encoder.encode(wait).count == 139)
        #expect(try encoder.encode(error).count == 167)

        let decoder = JSONDecoder()
        let actReceipt = try decoder.decode(ActionBatchReceipt.self, from: encoder.encode(#require(act.structuredContent)))
        #expect(actReceipt.requestID == "request" && actReceipt.baseReceipt == "observed" && actReceipt.targetHandle == "win")
        #expect(actReceipt.steps.count == 3 && actReceipt.steps.allSatisfy { $0.interference == .noneObserved })
        let manageReceipt = try decoder.decode(ActionBatchReceipt.self, from: encoder.encode(#require(manage.structuredContent)))
        #expect(manageReceipt.steps.first?.interference == .unknown)
        #expect(verify.structuredContent?["state"] == .string("satisfied"))
        #expect(verify.structuredContent?["receipt"]?.stringValue?.hasPrefix("verify_") == true)
        #expect(wait.structuredContent?["conditionMet"] == .bool(false))
        #expect(error.isError && error.structuredContent?["retryable"] == .bool(false))
    }
}
