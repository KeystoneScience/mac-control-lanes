import Foundation
import MCLBrowserEngine
import MCLContracts
import Testing

private struct GroupFixture {
    typealias Tab = TabGroupEvidence.Tab
    typealias Target = TabGroupEvidence.Target
    static let now = Date(timeIntervalSince1970: 1234)
    static let nonce = String(repeating: "a", count: 24)
    static let marker = "http://127.0.0.1:1234/session-init/#mcl=" + nonce
    let coordinator: TabGroupsV2Coordinator, channel: UUID
    var seq = 0, tabs: [Tab] = [], targets: [Target] = []
    init() async throws {
        coordinator = TabGroupsV2Coordinator(profileBinding: "p", browserGeneration: 1, now: { Self.now })
        channel = try await coordinator.connect(hostName: TabGroupsV2Coordinator.hostName, origin: TabGroupsV2Coordinator.origin, hello: ["type": .string("hello"), "version": .int(2)])
    }
    func evidence(verified: Bool = true) -> TabGroupEvidence { .init(profileBinding: "p", browserGeneration: 1, verifiedWindowNamespace: verified, tabs: tabs, targets: targets) }
    mutating func event(_ type: String, _ args: Fields, verified: Bool = true) async throws -> TabGroupDecision {
        seq += 1
        return try await coordinator.receive(args.merging(["type": .string(type), "seq": .int(Int64(seq)), "version": .int(2), "epoch": .string(channel.uuidString)]) { _, new in new }, channel: channel, evidence: evidence(verified: verified))
    }
    func tab(_ id: Int, url: String, group: Int? = nil, window: Int = 1, opener: Int? = nil) -> Tab {
        .init(id: id, url: url, opener: opener, groupID: group, windowID: window, groupCapable: true, born: Self.now)
    }
    func target(_ id: String, url: String, owner: String? = nil, window: Int = 1, opener: String? = nil) -> Target {
        .init(id: id, url: url, opener: opener, owner: owner, windowID: window, born: Self.now)
    }
    mutating func establish() async throws -> Fields {
        try await coordinator.expectMarker(Self.nonce, targetID: "parent", sessionAlias: "s", label: String(repeating: "🧑‍💻", count: 12), windowID: 1)
        tabs = [tab(1, url: Self.marker)]; targets = [target("parent", url: Self.marker, owner: "s")]
        guard case .command(let command) = try await event("nonceSeen", ["nonce": .string(Self.nonce)]) else { throw FixtureIssue.missing }
        tabs = [tab(1, url: Self.marker, group: 9)]
        _ = try await event("grouped", command.merging(["groupId": .int(9)]) { _, new in new })
        return command
    }
    mutating func join(verified: Bool = true) async throws -> TabGroupDecision {
        try await event("userTabJoined", ["url": .string("https://shared.test/"), "tabId": .int(3), "windowId": .int(1), "groupId": .int(9), "sessionId": .string("s")], verified: verified)
    }
    mutating func addShared() {
        tabs.append(tab(3, url: "https://shared.test/", group: 9)); targets.append(target("share", url: "https://shared.test/"))
    }
    enum FixtureIssue: Error { case missing }
}

@Suite struct TabGroupsV2Tests {
    @Test func partialPipeWritesAndReadsAcrossFrameBoundaries() throws {
        let pipe = Pipe(), message: Fields = ["content": .string(String(repeating: "🪶", count: 78))]
        let expected: [Fields] = [["type": .string("hello")], message]
        for item in expected {
            try NativeMessagingFrames.write(item) { bytes in
                let count = min(3, bytes.count)
                try pipe.fileHandleForWriting.write(contentsOf: Data(bytes.prefix(count)))
                return count
            }
        }
        try pipe.fileHandleForWriting.close(); defer { try? pipe.fileHandleForReading.close() }
        var decoder = NativeMessagingFrames(), received: [Fields] = []
        while let bytes = try pipe.fileHandleForReading.read(upToCount: 7), !bytes.isEmpty {
            try decoder.feed(bytes)
            while let item = decoder.next() { received.append(item) }
        }
        try decoder.finish(); #expect(received == expected)
        for count in [0, -1, 70000] { #expect(throws: MCLError.self) { try NativeMessagingFrames.write(message) { _ in count } } }
    }

    @Test func realUngroupedSentinelAndNackCanRetry() async throws {
        var fixture = try await GroupFixture()
        fixture.tabs = [fixture.tab(1, url: GroupFixture.marker, group: -1)]; fixture.targets = [fixture.target("parent", url: GroupFixture.marker, owner: "s")]
        for _ in 0..<2 {
            try await fixture.coordinator.expectMarker(GroupFixture.nonce, targetID: "parent", sessionAlias: "s", label: "Test", windowID: 1)
            guard case .command(let command) = try await fixture.event("nonceSeen", ["nonce": .string(GroupFixture.nonce)]) else { Issue.record("reservation survived nack"); return }
            _ = try await fixture.event("nack", command)
        }
    }

    @Test func duplicateExtensionTabsCannotGrantOrRetainShare() async throws {
        var fixture = try await GroupFixture(); _ = try await fixture.establish(); fixture.addShared()
        guard case .verifyAttachment(let ticket, let target) = try await fixture.join() else { throw GroupFixture.FixtureIssue.missing }
        #expect(await fixture.coordinator.confirmShare(ticket: ticket, channel: fixture.channel, attachedTarget: target, evidence: fixture.evidence()))
        fixture.tabs.append(fixture.tab(7, url: "https://shared.test/", window: 2))
        _ = try await fixture.event("tabRemoved", ["tabId": .int(101)])
        #expect(await !fixture.coordinator.isShared(target: target, sessionAlias: "s", channel: fixture.channel))
        if case .none = try await fixture.join() {} else { Issue.record("ambiguous extension-side tab") }
    }

    @Test func framingAndBoundedBackpressure() throws {
        var stream = NativeMessagingFrames()
        let message: Fields = ["type": .string("grouped"), "label": .string("💙")]
        let frame = try NativeMessagingFrames.encode(message)
        #expect(frame[0] == UInt8(frame.count - 4) && frame[1...3].allSatisfy { $0 == 0 })
        for byte in frame { try stream.feed(Data([byte])) }
        try stream.feed(frame + frame); try stream.finish()
        #expect(stream.next() == message); #expect(stream.next() == message); #expect(stream.next() == message); #expect(stream.next() == nil)
        #expect(throws: MCLError.self) { try stream.feed(frame) }
        for invalid in [Data([0,0,0,0]), Data([1,0,1,0]), Data([2,0,0,0,91,93]), Data([1,0,0,0,125])] {
            var bad = NativeMessagingFrames(); #expect(throws: MCLError.self) { try bad.feed(invalid) }; #expect(bad.ended)
        }
        var partial = NativeMessagingFrames(); try partial.feed(frame.dropLast()); #expect(throws: MCLError.self) { try partial.finish() }
        var busy = NativeMessagingFrames()
        for _ in 0..<64 { try busy.feed(frame) }; #expect(throws: MCLError.self) { try busy.feed(frame) }
        #expect(throws: MCLError.self) { try NativeMessagingFrames.encode(["x": .string(String(repeating: "y", count: 65536))]) }
    }

    @Test func markerMultiwindowAmbiguityStyleAndOwnIntent() async throws {
        var fixture = try await GroupFixture()
        let first = try await fixture.establish()
        #expect(first["title"]?.stringValue?.unicodeScalars.count == 20); #expect(first["color"] == .string("blue"))
        #expect(await fixture.coordinator.groupID(sessionAlias: "s", windowID: 1) == 9)
        let url = "https://popup.test/"
        fixture.targets.append(fixture.target("popup", url: url, owner: "s", window: 2, opener: "parent"))
        fixture.tabs.append(fixture.tab(2, url: url, window: 2, opener: 1))
        fixture.tabs.append(fixture.tab(3, url: url, window: 2, opener: 1))
        if case .none = await fixture.coordinator.groupPopup(targetID: "popup", sessionAlias: "s", channel: fixture.channel, evidence: fixture.evidence()) {} else { Issue.record("ambiguous extension popup") }
        fixture.tabs.removeLast(); fixture.targets.append(fixture.target("competitor", url: url, window: 2, opener: "parent"))
        if case .none = await fixture.coordinator.groupPopup(targetID: "popup", sessionAlias: "s", channel: fixture.channel, evidence: fixture.evidence()) {} else { Issue.record("ambiguous CDP popup") }
        fixture.targets.removeLast()
        guard case .command(let command) = await fixture.coordinator.groupPopup(targetID: "popup", sessionAlias: "s", channel: fixture.channel, evidence: fixture.evidence()) else { throw GroupFixture.FixtureIssue.missing }
        #expect(command["windowId"] == .int(2)); #expect(command["groupId"] == nil); #expect(command["color"] == first["color"]); #expect(command["url"] == nil)
        fixture.tabs[1] = fixture.tab(2, url: url, group: 10, window: 2, opener: 1)
        _ = try await fixture.event("grouped", command.merging(["groupId": .int(10)]) { _, new in new })
        #expect(await fixture.coordinator.groupID(sessionAlias: "s", windowID: 2) == 10)
        #expect(await fixture.coordinator.groupID(sessionAlias: "s", windowID: 1) == 9)
        fixture.targets.append(fixture.target("other", url: "https://extra.test/", owner: "s", opener: "parent")); fixture.tabs.append(fixture.tab(4, url: "https://extra.test/", opener: 1))
        guard case .command(let existing) = await fixture.coordinator.groupPopup(targetID: "other", sessionAlias: "s", channel: fixture.channel, evidence: fixture.evidence()) else { throw GroupFixture.FixtureIssue.missing }
        #expect(existing["title"] == nil && existing["color"] == nil && existing["groupId"] == .int(9))
        fixture.tabs[2] = fixture.tab(4, url: "https://extra.test/", group: 9, opener: 1)
        if case .none = try await fixture.event("userTabJoined", ["tabId": .int(4), "groupId": .int(9), "windowId": .int(1), "sessionId": .string("s"), "url": .string("https://extra.test/")]) {} else { Issue.record("own pending intent became a share") }
    }

    @Test(arguments: ["userTabLeft", "tabRemoved", "groupRemoved", "windowRemoved", "disconnect", "releaseSession"]) func dragRequiresPostAttachProofAndRevokes(event: String) async throws {
        var fixture = try await GroupFixture(); _ = try await fixture.establish(); fixture.addShared()
        if case .none = try await fixture.join(verified: false) {} else { Issue.record("unverified namespace") }
        fixture.targets.append(fixture.target("duplicate", url: "https://shared.test/", window: 2))
        if case .none = try await fixture.join() {} else { Issue.record("duplicate URL across profile") }
        fixture.targets.removeLast()
        guard case .verifyAttachment(let ticket, let target) = try await fixture.join() else { throw GroupFixture.FixtureIssue.missing }
        #expect(await !fixture.coordinator.isShared(target: target, sessionAlias: "s", channel: fixture.channel))
        #expect(await fixture.coordinator.confirmShare(ticket: ticket, channel: fixture.channel, attachedTarget: target, evidence: fixture.evidence()))
        #expect(await fixture.coordinator.isShared(target: target, sessionAlias: "s", channel: fixture.channel))
        if event == "disconnect" { await fixture.coordinator.disconnect(channel: fixture.channel) }
        else if event == "releaseSession" { _ = await fixture.coordinator.releaseSession("s", channel: fixture.channel) }
        else { _ = try await fixture.event(event, ["tabId": .int(3), "groupId": .int(9), "windowId": .int(1)]) }
        #expect(await !fixture.coordinator.isShared(target: target, sessionAlias: "s", channel: fixture.channel))
        #expect(await !fixture.coordinator.confirmShare(ticket: ticket, channel: fixture.channel, attachedTarget: target, evidence: fixture.evidence()))
    }

    @Test func leaveDuringAttachAndSequencingFailClosed() async throws {
        var fixture = try await GroupFixture(); _ = try await fixture.establish(); fixture.addShared()
        guard case .verifyAttachment(let ticket, let target) = try await fixture.join() else { throw GroupFixture.FixtureIssue.missing }
        _ = try await fixture.event("userTabLeft", ["tabId": .int(3)])
        #expect(await !fixture.coordinator.confirmShare(ticket: ticket, channel: fixture.channel, attachedTarget: target, evidence: fixture.evidence()))
        fixture.seq += 1
        await #expect(throws: MCLError.self) { _ = try await fixture.join() }
        #expect(await fixture.coordinator.groupID(sessionAlias: "s", windowID: 1) == nil)
    }

    @Test func differentExtensionAndLegacyHelloRejected() async throws {
        let coordinator = TabGroupsV2Coordinator(profileBinding: "p", browserGeneration: 1)
        for (origin, version) in [("chrome-extension://other/", 2), (TabGroupsV2Coordinator.origin, 1)] {
            await #expect(throws: MCLError.self) { try await coordinator.connect(hostName: TabGroupsV2Coordinator.hostName, origin: origin, hello: ["type": .string("hello"), "version": .int(Int64(version))]) }
        }
    }
}
