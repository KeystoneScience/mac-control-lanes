import Foundation
import Testing
import MCLContracts
@testable import MCLBrowserCDP

@Suite struct DiscoveryTests {
    @Test func metadataRejectsUnsafeURLsDirectoriesAndFiles() throws {
        let temp = try Scratch()
        let found = try temp.discovery()
        #expect(found.profiles == ["Default", "Profile 1"])
        #expect(found.endpoint.webSocketURL.host == "127.0.0.1")
        #expect(!String(describing: found.endpoint).contains("devtools"))
        for bad in ["0\n/devtools/browser/one", "33\n//bogus.test/", "33\n/devtools/browser/id?target=1", "33\n/devtools/browser/id\nextra", "33\n/devtools/browser/../page"] {
            try temp.write("DevToolsActivePort", bad)
            #expect(throws: MCLError.self) { try ChromeDiscovery(userDataRoot: temp.root) }
        }
        _ = try temp.discovery()
        try temp.write("DevToolsActivePort", "33\n/devtools/browser/id", mode: 0o666)
        #expect(throws: MCLError.self) { try ChromeDiscovery(userDataRoot: temp.root) }
        _ = try temp.discovery()
        let alias = temp.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: temp.root)
        #expect(throws: MCLError.self) { try ChromeDiscovery(userDataRoot: alias) }
        let port = temp.root.appendingPathComponent("DevToolsActivePort")
        try FileManager.default.removeItem(at: port)
        try FileManager.default.createSymbolicLink(at: port, withDestinationURL: temp.root.appendingPathComponent("Local State"))
        #expect(throws: MCLError.self) { try ChromeDiscovery(userDataRoot: temp.root) }
    }

    @Test func shortWaitAndCancellationNeverRestartSharedHandshake() async throws {
        let temp = try Scratch(), endpoint = try temp.discovery().endpoint
        let timers = TestTimers(), handshakes = Handshakes(), fake = FakeCDP()
        let broker = ChromeConsentCoordinator(connect: handshakes.connect, sleep: timers.sleep)
        let first = Task { try await broker.connection(for: endpoint) }
        let second = Task { try await broker.connection(for: endpoint) }
        await timers.callers.wait(for: 2); await handshakes.starts.wait(for: 1)
        second.cancel()
        await #expect(throws: CancellationError.self) { try await second.value }
        await timers.fire(.seconds(25))
        await expectCode(.timeout) { _ = try await first.value }
        let later = Task { try await broker.connection(for: endpoint) }
        await timers.callers.wait(for: 3)
        #expect(await handshakes.starts.total == 1)
        await handshakes.complete(.success(fake))
        #expect(try await later.value === fake)
        #expect(try await broker.connection(for: endpoint) === fake)
    }

    @Test func refusalPersistsUntilGenerationChangeOrExplicitReset() async throws {
        let temp = try Scratch(), endpoint = try temp.discovery().endpoint
        let timers = TestTimers(), handshakes = Handshakes(), fake = FakeCDP()
        let broker = ChromeConsentCoordinator(connect: handshakes.connect, sleep: timers.sleep)
        let receive = Task { try await broker.connection(for: endpoint) }
        await handshakes.starts.wait(for: 1); await handshakes.complete(.failure(fault(.permissionDenied, "Declined")))
        await expectCode(.permissionDenied) { _ = try await receive.value }
        await expectCode(.permissionDenied) { _ = try await broker.connection(for: endpoint) }
        let next = try temp.discovery("two").endpoint
        let again = Task { try await broker.connection(for: next) }
        await handshakes.starts.wait(for: 2); await handshakes.complete(.failure(fault(.permissionDenied, "Declined")))
        await expectCode(.permissionDenied) { _ = try await again.value }
        await broker.resetRefusalAfterUserConsent(for: endpoint)
        await expectCode(.permissionDenied) { _ = try await broker.connection(for: next) }
        await broker.resetRefusalAfterUserConsent(for: next)
        let allowed = Task { try await broker.connection(for: next) }
        await handshakes.starts.wait(for: 3); await handshakes.complete(.success(fake))
        #expect(try await allowed.value === fake)
    }

    @Test func expiredAttemptCannotReplaceNewGeneration() async throws {
        let temp = try Scratch(), endpoint = try temp.discovery().endpoint
        let timers = TestTimers(), handshakes = Handshakes(), fake = FakeCDP()
        let broker = ChromeConsentCoordinator(connect: handshakes.connect, sleep: timers.sleep)
        let old = Task { try await broker.connection(for: endpoint) }
        await timers.handshakes.wait(for: 1); await handshakes.starts.wait(for: 1)
        await timers.fire(.seconds(300)); await expectCode(.timeout) { _ = try await old.value }
        let next = Task { try await broker.connection(for: endpoint) }
        await handshakes.starts.wait(for: 2)
        await handshakes.complete(.success(FakeCDP())); await handshakes.complete(.success(fake))
        #expect(try await next.value === fake)
    }
}
