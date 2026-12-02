import Foundation
import Testing
import MCLContracts
@testable import MCLBrowserCDP

@Suite struct DiscoveryTests {
    @Test func chrome158ActivePortResolvesSystemVarAliasButRejectsProfileSymlinks() throws {
        let temp = try Scratch(in: URL(fileURLWithPath: "/private/var/tmp")), uuid = UUID().uuidString.lowercased()
        let alias = URL(fileURLWithPath: "/var/tmp").appendingPathComponent(temp.root.lastPathComponent)
        let profile = temp.root.appendingPathComponent("Profile 1")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        _ = try temp.discovery()
        for (separator, end) in [("\n", ""), ("\n", "\n"), ("\r\n", "\r\n")] {
            try temp.write("DevToolsActivePort", "65241\(separator)/devtools/browser/\(uuid)\(end)")
            let discovery = try ChromeDiscovery(userDataRoot: alias)
            #expect(discovery.endpoint == (try ChromeDiscovery(userDataRoot: temp.root)).endpoint)
            #expect(discovery.endpoint.webSocketURL.port == 65241 && discovery.endpoint.webSocketURL.path == "/devtools/browser/\(uuid)")
            #expect(try discovery.configuredProfile("Profile 1", singleDefault: false) == TrustedDirectory(profile).identity)
        }
        let link = temp.root.appendingPathComponent("redirect")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: temp.root)
        #expect(throws: MCLError.self) { try ChromeDiscovery(userDataRoot: alias.appendingPathComponent("redirect")) }
    }

    @Test func sameAddressNewFileDuringConsentCannotPublishOldHandshake() async throws {
        let temp = try Scratch(), endpoint = try temp.discovery().endpoint, handshake = Handshakes(), oldTransport = FakeCDP()
        let broker = ChromeConsentCoordinator(connect: handshake.connect)
        let old = Task { try await broker.connection(for: endpoint) }
        await handshake.starts.wait(for: 1)
        try FileManager.default.removeItem(at: temp.root.appendingPathComponent("DevToolsActivePort"))
        let replacement = try temp.discovery().endpoint
        #expect(endpoint != replacement && endpoint.webSocketURL == replacement.webSocketURL)
        await handshake.complete(.success(oldTransport)); await expectCode(.staleRef) { _ = try await old.value }
        var events = oldTransport.events.makeAsyncIterator(); #expect(await events.next() == nil)
        let fresh = Task { try await broker.connection(for: replacement) }
        await handshake.starts.wait(for: 2); let successor = FakeCDP(); await handshake.complete(.success(successor))
        #expect(try await fresh.value === successor)
    }

    @Test func rewrittenPortFileCannotSilentlyResetInteractiveRefusal() async throws {
        let temp = try Scratch(), original = try temp.discovery().endpoint, starts = Counter()
        let broker = ChromeConsentCoordinator(connect: { _ in await starts.increment(); throw fault(.permissionDenied, "Declined") })
        await expectCode(.permissionDenied) { _ = try await broker.connection(for: original) }
        try FileManager.default.removeItem(at: temp.root.appendingPathComponent("DevToolsActivePort"))
        let replacement = try temp.discovery().endpoint
        await broker.resetRefusalAfterUserConsent(for: original)
        await expectCode(.permissionDenied) { _ = try await broker.connection(for: replacement) }
        #expect(await starts.total == 1)
        await broker.resetRefusalAfterUserConsent(for: replacement)
        await expectCode(.permissionDenied) { _ = try await broker.connection(for: replacement) }
        #expect(await starts.total == 2)
    }

    @Test func metadataRejectsUnsafeURLsDirectoriesAndFiles() throws {
        let temp = try Scratch()
        let found = try temp.discovery()
        #expect(found.profiles == ["Default", "Profile 1"])
        #expect(found.endpoint.webSocketURL.host == "127.0.0.1")
        #expect(!String(describing: found.endpoint).contains("devtools"))
        for invalid in [#"{"profile":{"info_cache":{"Default":null}}}"#, #"{"profile":{"info_cache":{"../Default":{}}}}"#, "not JSON"] {
            try temp.write("Local State", invalid)
            #expect(throws: MCLError.self) { try ChromeDiscovery(userDataRoot: temp.root) }
        }
        _ = try temp.discovery()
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
