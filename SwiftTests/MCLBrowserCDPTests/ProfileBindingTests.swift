import Foundation
import Testing
import MCLContracts
@testable import MCLBrowserCDP

@Suite struct ProfileBindingTests {
    private func makeProfile(_ name: String, in temp: Scratch) throws {
        try FileManager.default.createDirectory(at: temp.root.appendingPathComponent(name), withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    @Test func explicitDefaultNeedsSingleRegisteredCanonicalProfileAndLiveDefaultID() async throws {
        let temp = try Scratch(), discovery = try temp.discovery(), wire = FakeCDP()
        try makeProfile("Default", in: temp)
        let ledger = try await TabLedger.start(discovery: discovery, coordinator: ChromeConsentCoordinator(connect: { _ in wire })) { _ in }
        for name in ["Default", "../Default", "Unregistered"] {
            await expectCode(.securityUnverified) { _ = try await ledger.resolveProfileContext(profileDirectory: name, evidence: .explicitDefault) }
        }
        #expect(await wire.calls.allSatisfy { $0.method != "Target.getBrowserContexts" })
        try temp.write("Local State", #"{"profile":{"info_cache":{"Default":{}}}}"#)
        await wire.reply("Target.getBrowserContexts", .success(["browserContextIds": .array([.string("not-default")])]))
        await expectCode(.securityUnverified) { _ = try await ledger.resolveProfileContext(profileDirectory: "Default", evidence: .explicitDefault) }
        await wire.reply("Target.getBrowserContexts", .success(["defaultBrowserContextId": .string("ctx")]))
        let binding = try await ledger.resolveProfileContext(profileDirectory: "Default", evidence: .explicitDefault)
        let id = try await ledger.openSession(binding: binding)
        _ = try await ledger.record(target("matching"), attachment: "m", as: .created, clientID: id)
        await expectCode(.foreignContextDenied) { _ = try await ledger.record(target("foreign", context: "other"), attachment: "f", as: .created, clientID: id) }
        _ = try temp.discovery("replaced")
        await expectCode(.staleRef) { _ = try await ledger.openSession(binding: binding) }
        await wire.shutdown()
    }

    @Test func namedProfileNeedsIndependentAttestationAndBindingCannotMoveBetweenLedgers() async throws {
        let temp = try Scratch(), discovery = try temp.discovery(), wire = FakeCDP()
        try makeProfile("Profile 1", in: temp)
        await wire.publish(target("profile-witness"))
        let ledger = try await TabLedger.start(discovery: discovery, coordinator: ChromeConsentCoordinator(connect: { _ in wire })) { _ in }
        for evidence in [ProfileContextBinding.Evidence.attestedPage(targetID: "missing", approvedURL: "https://example.test/"),
                         .attestedPage(targetID: "profile-witness", approvedURL: "https://wrong.test/"),
                         .attestedPage(targetID: "profile-witness", approvedURL: "chrome://settings")] {
            await expectCode(.securityUnverified) { _ = try await ledger.resolveProfileContext(profileDirectory: "Profile 1", evidence: evidence) }
        }
        let evidence = ProfileContextBinding.Evidence.attestedPage(targetID: "profile-witness", approvedURL: "https://example.test/")
        let binding = try await ledger.resolveProfileContext(profileDirectory: "Profile 1", evidence: evidence)
        _ = try await ledger.openSession(binding: binding)
        let other = TabLedger(root: discovery.endpoint.root, transport: FakeCDP(), initialTargetIDs: [], endpoint: discovery.endpoint)
        await expectCode(.staleRef) { _ = try await other.openSession(binding: binding) }
        await expectCode(.foreignContextDenied) { _ = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx") }
        try FileManager.default.moveItem(at: temp.root.appendingPathComponent("Profile 1"), to: temp.root.appendingPathComponent("Prior"))
        try FileManager.default.createSymbolicLink(at: temp.root.appendingPathComponent("Profile 1"), withDestinationURL: temp.root.appendingPathComponent("Prior"))
        await expectCode(.securityUnverified) { _ = try await ledger.openSession(binding: binding) }
        await wire.shutdown()
    }
}
