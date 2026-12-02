import Foundation
import MCLContracts

public struct TabGroupKey: Sendable, Hashable {
    public let profileBinding: String, browserGeneration: UInt64, sessionAlias: String, windowID: Int
}

/// Fresh observations from the trusted adapter, not fields accepted from extension messages.
/// `targets` must cover every normal page in the proven profile context, not just one window.
public struct TabGroupEvidence: Sendable {
    public struct Target: Sendable {
        public let id: String, url: String, opener: String?, owner: String?, windowID: Int
        public let born: Date
        public init(id: String, url: String, opener: String? = nil, owner: String? = nil, windowID: Int, born: Date) {
            self.id = id; self.url = url; self.opener = opener; self.owner = owner; self.windowID = windowID; self.born = born
        }
    }
    public struct Tab: Sendable {
        public let id: Int, url: String, opener: Int?, groupID: Int?, windowID: Int, groupCapable: Bool
        public let born: Date
        public init(id: Int, url: String, opener: Int? = nil, groupID: Int? = nil, windowID: Int, groupCapable: Bool, born: Date) {
            self.id = id; self.url = url; self.opener = opener; self.groupID = groupID == -1 ? nil : groupID; self.windowID = windowID; self.groupCapable = groupCapable; self.born = born
        }
    }
    public let profileBinding: String, browserGeneration: UInt64, verifiedWindowNamespace: Bool
    public let tabs: [Tab], targets: [Target]
    public init(profileBinding: String, browserGeneration: UInt64, verifiedWindowNamespace: Bool, tabs: [Tab], targets: [Target]) {
        self.profileBinding = profileBinding; self.browserGeneration = browserGeneration; self.verifiedWindowNamespace = verifiedWindowNamespace
        self.tabs = tabs; self.targets = targets
    }
}

public enum TabGroupDecision: Sendable {
    case none, command([String: JSONValue]), verifyAttachment(ticket: UUID, targetID: String)
}

public actor TabGroupsV2Coordinator {
    public static let hostName = MCLConstants.tabGroupsHostName, extensionID = MCLConstants.tabGroupsExtensionID
    public static let origin = "chrome-extension://" + extensionID + "/"
    private static let palette = ["blue", "purple", "cyan", "green", "pink", "orange", "yellow", "red"]
    private let profile: String, generation: UInt64, clock: @Sendable () -> Date
    private let revoked: @Sendable (String, String) -> Void
    private struct Intent { let key: TabGroupKey, tab: Int, target: String, nonce: String? }
    private struct Marker { let session: String, title: String, target: String, window: Int, expires: Date }
    private struct Share { let key: TabGroupKey, tab: Int, target: String, url: String, group: Int }
    private var epoch: UUID?, inbound = 0, outbound = 0, colorIndex = 0
    private var markers: [String: Marker] = [:], groups: [TabGroupKey: Int] = [:], intents: [String: Intent] = [:]
    private var owned: [Int: Intent] = [:], styles: [String: (String, String)] = [:], confirmed = Set<Int>()
    private var pending: [UUID: Share] = [:], shares: [Int: Share] = [:]

    public init(profileBinding: String, browserGeneration: UInt64, now: @escaping @Sendable () -> Date = { Date() }, onRevocation: @escaping @Sendable (String, String) -> Void = { _, _ in }) {
        profile = profileBinding; generation = browserGeneration; clock = now; revoked = onRevocation
    }

    /// The transport authenticates the native peer before calling this method. A v1 companion
    /// cannot attest window-scoped events or preserve renames; do not downgrade its authority.
    public func connect(hostName: String, origin: String, hello: [String: JSONValue]) throws -> UUID {
        guard hostName == Self.hostName, origin == Self.origin else { throw failure(.unauthorized) }
        guard hello["type"] == .string("hello"), hello["version"] == .int(2) else { throw MCLError(code: .unsupported, message: "companion_upgrade_required") }
        if let epoch { disconnect(channel: epoch); throw failure(.ambiguousTarget) }
        let channel = UUID(); epoch = channel; inbound = 0; outbound = 0
        return channel
    }

    /// Broker registers the fresh, private nonce only after proving the CDP marker target.
    public func expectMarker(_ nonce: String, targetID: String, sessionAlias: String, label: String, windowID: Int) throws {
        markers = markers.filter { $0.value.expires >= clock() }
        guard nonce.utf8.count == 24, nonce.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !sessionAlias.isEmpty, sessionAlias.utf8.count <= 128, windowID >= 0, markers[nonce] == nil, markers.count < 64 else { throw failure(.invalidRequest) }
        markers[nonce] = Marker(session: sessionAlias, title: label, target: targetID, window: windowID, expires: clock().addingTimeInterval(15))
    }

    private func key(_ alias: String, _ window: Int) -> TabGroupKey {
        TabGroupKey(profileBinding: profile, browserGeneration: generation, sessionAlias: alias, windowID: window)
    }
    private func valid(_ evidence: TabGroupEvidence) -> Bool {
        evidence.profileBinding == profile && evidence.browserGeneration == generation && evidence.verifiedWindowNamespace
    }
    private func style(_ alias: String, _ label: String) {
        if styles[alias] == nil {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            styles[alias] = (String((trimmed.isEmpty ? "Agent" : trimmed).unicodeScalars.prefix(20)), Self.palette[colorIndex]); colorIndex = (colorIndex + 1) % Self.palette.count
        }
    }
    private func envelope(_ type: String, _ key: TabGroupKey, _ op: String) -> Arguments {
        outbound += 1
        return ["type": .string(type), "version": .int(2), "epoch": .string(epoch!.uuidString), "seq": .int(Int64(outbound)), "opId": .string(op),
                "sessionId": .string(key.sessionAlias), "sessionAlias": .string(key.sessionAlias), "windowAlias": .string("w\(key.windowID)"), "windowId": .int(Int64(key.windowID))]
    }
    private func group(_ intent: Intent) -> TabGroupDecision {
        guard intents.count < 64, owned[intent.tab] == nil, !owned.values.contains(where: { $0.target == intent.target }),
              !intents.values.contains(where: { $0.key == intent.key }), shares[intent.tab] == nil else { return .none }
        let op = UUID().uuidString
        var command = envelope(intent.nonce == nil ? "groupByOpener" : "groupByNonce", intent.key, op)
        command["tabId"] = .int(Int64(intent.tab)); command["nonce"] = intent.nonce.map(JSONValue.string)
        if let id = groups[intent.key] { command["groupId"] = .int(Int64(id)) }
        else if let style = styles[intent.key.sessionAlias] { command["title"] = .string(style.0); command["color"] = .string(style.1) }
        command["preserveExistingStyle"] = .bool(true)
        owned[intent.tab] = intent; intents[op] = intent
        return .command(command)
    }

    private func verifiedShare(_ share: Share, _ evidence: TabGroupEvidence) -> Bool {
        guard valid(evidence), groups[share.key] == share.group, owned[share.tab] == nil,
              let tab = one(evidence.tabs.filter { $0.id == share.tab }), tab.groupCapable, tab.groupID == share.group,
              tab.windowID == share.key.windowID, tab.url == share.url, ordinaryURL(tab.url) != nil,
              one(evidence.tabs.filter { $0.url == share.url })?.id == share.tab,
              let match = one(evidence.targets.filter { $0.url == tab.url }), match.id == share.target,
              match.windowID == tab.windowID, match.owner == nil else { return false }
        return !owned.values.contains { $0.target == match.id }
    }
    private func one<T>(_ array: [T]) -> T? { array.count == 1 ? array[0] : nil }
    private func revoke(_ tab: Int) {
        pending = pending.filter { $0.value.tab != tab }
        if let old = shares.removeValue(forKey: tab) { revoked(old.key.sessionAlias, old.target) }
    }

    public func receive(_ message: [String: JSONValue], channel: UUID, evidence: TabGroupEvidence) throws -> TabGroupDecision {
        guard channel == epoch else { throw failure(.unauthorized) }
        guard message["epoch"] == .string(channel.uuidString), message["version"] == .int(2),
              let sequence = integer(message["seq"]), sequence > 0, let type = message["type"]?.stringValue else { disconnect(channel: channel); throw failure(.unauthorized) }
        if sequence <= inbound { return .none }
        guard sequence == inbound + 1 else { disconnect(channel: channel); throw failure(.securityUnverified) }
        inbound = sequence
        for share in shares.values where !verifiedShare(share, evidence) { revoke(share.tab) }
        pending = pending.filter { verifiedShare($0.value, evidence) }
        let tabID = integer(message["tabId"]), window = integer(message["windowId"]), groupID = integer(message["groupId"])
        let alias = (message["sessionAlias"] ?? message["sessionId"])?.stringValue
        switch type {
        case "userTabLeft", "tabRemoved", "tabDetached", "tabReplaced":
            guard let tabID else { disconnect(channel: channel); throw failure(.invalidRequest) }
            revoke(tabID)
            confirmed.remove(tabID)
            owned.removeValue(forKey: tabID); intents = intents.filter { $0.value.tab != tabID }
        case "groupRemoved", "windowRemoved":
            guard type == "groupRemoved" ? groupID != nil : window != nil else { disconnect(channel: channel); throw failure(.invalidRequest) }
            for (key, id) in groups where type == "groupRemoved" ? id == groupID : key.windowID == window { retire(key) }
            if type == "windowRemoved" {
                markers = markers.filter { $0.value.window != window }
                for intent in intents.values where intent.key.windowID == window { retire(intent.key) }
            }
        case "nonceSeen":
            guard valid(evidence), let nonce = message["nonce"]?.stringValue, let marker = markers.removeValue(forKey: nonce), marker.expires >= clock(),
                  let target = one(evidence.targets.filter { $0.id == marker.target }), target.windowID == marker.window, target.owner == marker.session,
                  let url = ordinaryURL(target.url), url.scheme == "http", url.host == "127.0.0.1", url.port != nil, url.path == "/session-init/" || url.path == "/session-init",
                  url.query == nil, url.fragment == "mcl=" + nonce,
                  let tab = one(evidence.tabs.filter { $0.url == target.url }), tab.windowID == marker.window, tab.groupCapable, tab.groupID == nil,
                  tabID == nil || tabID == tab.id, window == nil || window == marker.window else { return .none }
            style(marker.session, marker.title)
            return group(Intent(key: key(marker.session, marker.window), tab: tab.id, target: target.id, nonce: nonce))
        case "grouped", "ack":
            guard let op = message["opId"]?.stringValue, let intent = intents.removeValue(forKey: op) else { return .none }
            guard valid(evidence), intent.tab == tabID, intent.key.sessionAlias == alias,
                  intent.key.windowID == window, let groupID, groupID >= 0,
                  message["nonce"]?.stringValue == intent.nonce,
                  groups[intent.key] == nil || groups[intent.key] == groupID,
                  !groups.contains(where: { $0.key != intent.key && $0.value == groupID }),
                  let tab = one(evidence.tabs.filter { $0.id == tabID }), tab.groupCapable, tab.groupID == groupID, tab.windowID == window,
                  let target = one(evidence.targets.filter { $0.id == intent.target }), target.owner == alias, target.windowID == window,
                  target.url == tab.url, ordinaryURL(target.url) != nil else { owned.removeValue(forKey: intent.tab); return .none }
            groups[intent.key] = groupID; confirmed.insert(intent.tab)
        case "nack":
            if let op = message["opId"]?.stringValue, let intent = intents.removeValue(forKey: op) { owned.removeValue(forKey: intent.tab) }
        case "userTabJoined":
            guard let tabID else { disconnect(channel: channel); throw failure(.invalidRequest) }
            revoke(tabID)
            guard valid(evidence), let window, let alias, let groupID = groups[key(alias, window)], groupID == integer(message["groupId"]),
                  let url = message["url"]?.stringValue, let target = one(evidence.targets.filter { $0.url == url }), pending.count < 64,
                  !shares.values.contains(where: { $0.target == target.id }), !pending.values.contains(where: { $0.target == target.id }) else { return .none }
            let share = Share(key: key(alias, window), tab: tabID, target: target.id, url: url, group: groupID)
            guard verifiedShare(share, evidence) else { return .none }
            let ticket = UUID(); pending[ticket] = share
            return .verifyAttachment(ticket: ticket, targetID: target.id)
        default: disconnect(channel: channel); throw failure(.unsupported)
        }
        return .none
    }

    public func confirmShare(ticket: UUID, channel: UUID, attachedTarget: String, evidence: TabGroupEvidence) -> Bool {
        guard channel == epoch, let share = pending.removeValue(forKey: ticket), share.target == attachedTarget, verifiedShare(share, evidence),
              !shares.values.contains(where: { $0.target == attachedTarget }) else { return false }
        shares[share.tab] = share; return true
    }
    public func isShared(target: String, sessionAlias: String, channel: UUID) -> Bool {
        channel == epoch && shares.values.contains { $0.target == target && $0.key.sessionAlias == sessionAlias }
    }
    public func groupID(sessionAlias: String, windowID: Int) -> Int? { groups[key(sessionAlias, windowID)] }

    public func groupPopup(targetID: String, sessionAlias: String, channel: UUID, evidence: TabGroupEvidence) -> TabGroupDecision {
        guard channel == epoch, valid(evidence), let target = one(evidence.targets.filter { $0.id == targetID }), target.owner == sessionAlias,
              let opener = target.opener, let proof = one(owned.values.filter { $0.target == opener && $0.key.sessionAlias == sessionAlias }),
              groups[proof.key] != nil, confirmed.contains(proof.tab),
              let parentTarget = one(evidence.targets.filter { $0.id == opener }), parentTarget.owner == sessionAlias, parentTarget.windowID == proof.key.windowID,
              let parent = one(evidence.tabs.filter { $0.id == proof.tab }), parent.windowID == proof.key.windowID, parent.groupID == groups[proof.key],
              parentTarget.url == parent.url, parent.groupCapable,
              (0...5).contains(clock().timeIntervalSince(target.born)), ordinaryURL(target.url) != nil else { return .none }
        func compatible(_ tab: TabGroupEvidence.Tab, _ page: TabGroupEvidence.Target) -> Bool {
            tab.opener == proof.tab && page.opener == opener && tab.windowID == page.windowID && abs(tab.born.timeIntervalSince(page.born)) <= 2
        }
        guard let tab = one(evidence.tabs.filter { compatible($0, target) }), tab.groupCapable, tab.url == target.url,
              one(evidence.targets.filter { compatible(tab, $0) })?.id == target.id else { return .none }
        let destination = key(sessionAlias, tab.windowID)
        guard tab.groupID == nil || tab.groupID == groups[destination] else { return .none }
        return group(Intent(key: destination, tab: tab.id, target: target.id, nonce: nil))
    }

    private func retire(_ key: TabGroupKey) {
        for share in shares.values where share.key == key { revoke(share.tab) }
        pending = pending.filter { $0.value.key != key }; intents = intents.filter { $0.value.key != key }
        confirmed.subtract(owned.values.filter { $0.key == key }.map(\.tab))
        owned = owned.filter { $0.value.key != key }; groups.removeValue(forKey: key)
    }
    public func releaseSession(_ alias: String, channel: UUID) -> [[String: JSONValue]] {
        guard epoch == channel else { return [] }
        let keys = Set(groups.keys.filter { $0.sessionAlias == alias } + owned.values.filter { $0.key.sessionAlias == alias }.map(\.key))
        markers = markers.filter { $0.value.session != alias }; styles.removeValue(forKey: alias)
        return keys.map { key in
            retire(key)
            var message = envelope("releaseSession", key, UUID().uuidString); message["ungroupShared"] = .bool(false)
            return message
        }
    }
    public func disconnect(channel: UUID) {
        guard channel == epoch else { return }
        epoch = nil
        for share in shares.values { revoked(share.key.sessionAlias, share.target) }
        pending.removeAll(); shares.removeAll(); intents.removeAll(); groups.removeAll(); owned.removeAll(); confirmed.removeAll(); markers.removeAll(); styles.removeAll()
    }
}
