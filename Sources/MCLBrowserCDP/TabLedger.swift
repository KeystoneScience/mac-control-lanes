import Foundation
import MCLContracts

public struct TabLedgerKey: Hashable, Sendable {
    public let root: URL
    public let browserGeneration: UUID
    public let profileBinding: String
    public let sessionGeneration: UUID
    public let tabHandle: String
}

public struct TabCloseReport: Equatable, Sendable {
    public internal(set) var attempted = 0
    public internal(set) var closed = 0
    public internal(set) var failed = 0
    public internal(set) var unknown = 0
    public internal(set) var sharedReleased = 0
    public internal(set) var detachErrors = 0
    public internal(set) var scratchPreserved = 0
}

public struct ScopedCDPEvent: Sendable {
    public let clientID: UUID
    public let tabHandle: String
    public let event: CDPEvent
}

public actor TabLedger {
    private struct Tab: Sendable {
        let key: TabLedgerKey
        var info: CDPTargetInfo
        var provenance: TabProvenance
        var attachment: String?
        var authority = PageDocumentAuthority()
    }
    private struct Client {
        let profile: String
        let context: String
        let role: CDPClientRole
        let baseline: Set<String>
        var tabs: [String: Tab] = [:]
    }
    private struct Route: Equatable {
        let client: UUID
        let handle: String
        let target: String
        let parent: String?
    }
    private enum ResultKind { case closed, failed, unknown, preserved }
    private let root: URL
    private let generation = UUID()
    private let transport: any CDPTransportProtocol
    private let worker: HeadlessWorkerLease?
    private let deliver: @Sendable (ScopedCDPEvent) -> Void
    private var clients: [UUID: Client] = [:]
    private let registeredProfiles: Set<String>?
    private let endpoint: ChromeEndpoint?
    private var profileContexts: [String: String] = [:]
    private var seen: Set<String>
    private var routes: [String: Route] = [:]
    private var quarantines: [String: (parent: String, nonce: UUID)] = [:]
    private var retiring: Set<String> = []
    private var closes: [String: Task<ResultKind, Never>] = [:]
    private var teardowns: [UUID: Task<TabCloseReport, Never>] = [:]
    private var finished: [UUID: TabCloseReport] = [:]
    private var finishedOrder: [UUID] = []
    private var live = true
    private var reader: Task<Void, Never>?

    init(root: URL, transport: any CDPTransportProtocol, initialTargetIDs: Set<String>, worker: HeadlessWorkerLease? = nil,
         registeredProfiles: Set<String>? = nil, endpoint: ChromeEndpoint? = nil,
         deliver: @escaping @Sendable (ScopedCDPEvent) -> Void = { _ in }) {
        self.root = root; self.transport = transport; self.seen = initialTargetIDs; self.worker = worker; self.deliver = deliver
        self.registeredProfiles = registeredProfiles
        self.endpoint = endpoint
    }

    /// Broker control plane only. Own the upstream event stream once, not once per MCP client.
    public static func start(discovery: ChromeDiscovery, worker: HeadlessWorkerLease? = nil, coordinator: ChromeConsentCoordinator = .shared,
                             deliver: @escaping @Sendable (ScopedCDPEvent) -> Void) async throws -> TabLedger {
        if let worker {
            guard worker.isRunning, worker.listeningURL == discovery.endpoint.webSocketURL, worker.priorEndpoint != discovery.endpoint.revision,
                  try TrustedDirectory(worker.profileRoot, privateMode: true).identity == discovery.endpoint.identity else {
                throw fault(.securityUnverified, "Worker lease does not match endpoint root")
            }
        }
        let transport = try await coordinator.connection(for: discovery.endpoint)
        return try await LedgerRegistry.shared.open(discovery: discovery, coordinator: coordinator, transport: transport, worker: worker, deliver: deliver)
    }

    fileprivate func observe(endpoint: ChromeEndpoint, coordinator: ChromeConsentCoordinator) {
        reader = Task { [weak self, transport] in
            for await event in transport.events {
                guard let self else { return }
                _ = await self.route(event)
            }
            await self?.lostConnection()
            await LedgerRegistry.shared.remove(transport)
            await coordinator.disconnected(transport, for: endpoint)
        }
    }
    private func lostConnection() {
        live = false; routes.removeAll(); quarantines.removeAll(); clients.removeAll()
        seen.removeAll(); profileContexts.removeAll(); finished.removeAll(); finishedOrder.removeAll()
    }

    private func currentDiscovery() throws -> ChromeDiscovery {
        guard live, let endpoint else { throw fault(.securityUnverified, "No authenticated Chrome endpoint") }
        let current = try ChromeDiscovery(userDataRoot: root)
        guard current.endpoint == endpoint else { throw fault(.staleRef, "Chrome endpoint has changed") }
        return current
    }

    /// Broker-only: resolve exactly one configured directory without returning a target or profile inventory.
    public func resolveProfileContext(profileDirectory: String, evidence: ProfileContextBinding.Evidence) async throws -> ProfileContextBinding {
        let singleDefault: Bool
        switch evidence { case .explicitDefault: singleDefault = true; case .attestedPage: singleDefault = false }
        let identity = try currentDiscovery().configuredProfile(profileDirectory, singleDefault: singleDefault)
        let context: String?
        switch evidence {
        case .explicitDefault:
            let reply = try await transport.send("Target.getBrowserContexts", params: [:], sessionId: nil)
            context = reply["defaultBrowserContextId"]?.stringValue
        case let .attestedPage(targetID, approvedURL):
            guard !targetID.isEmpty, CDPPolicyGuard.permittedChildURL(approvedURL) else { throw fault(.securityUnverified, "Invalid profile witness") }
            let reply = try await transport.send("Target.getTargetInfo", params: ["targetId": .string(targetID)], sessionId: nil)
            guard let info = CDPTargetInfo(reply["targetInfo"]), info.type == "page", info.targetID == targetID, info.url == approvedURL else {
                throw fault(.securityUnverified, "Profile witness no longer matches")
            }
            context = info.browserContextID
        }
        guard let context, !context.isEmpty, try currentDiscovery().configuredProfile(profileDirectory, singleDefault: singleDefault) == identity else {
            throw fault(.securityUnverified, "Chrome did not prove a profile context")
        }
        return ProfileContextBinding(profileDirectory: profileDirectory, contextID: context, ledgerGeneration: generation,
                                     directoryIdentity: identity, requiresSingleDefault: singleDefault)
    }

    public func openSession(binding: ProfileContextBinding, role: CDPClientRole = .operatorClient) throws -> UUID {
        guard binding.ledgerGeneration == generation,
              try currentDiscovery().configuredProfile(binding.profileDirectory, singleDefault: binding.requiresSingleDefault) == binding.directoryIdentity else {
            throw fault(.staleRef, "Profile binding does not belong to this generation")
        }
        return try openSession(profileBinding: binding.profileDirectory, browserContextID: binding.contextID, role: role)
    }

    /// The surrounding broker supplies the authenticated profile/context binding; never accept either from a tool argument.
    public func openSession(profileBinding: String, browserContextID: String, role: CDPClientRole = .operatorClient) throws -> UUID {
        guard live, TrustedDirectory.component(profileBinding), !browserContextID.isEmpty,
              registeredProfiles?.contains(profileBinding) != false else { throw fault(.securityUnverified, "Missing live profile proof") }
        guard profileContexts[profileBinding].map({ $0 == browserContextID }) ?? true,
              !profileContexts.contains(where: { $0.key != profileBinding && $0.value == browserContextID }) else {
            throw fault(.foreignContextDenied, "Conflicting profile/context binding")
        }
        profileContexts[profileBinding] = browserContextID
        let id = UUID()
        clients[id] = Client(profile: profileBinding, context: browserContextID, role: role, baseline: seen)
        return id
    }

    public func tabs(clientID: UUID) -> [BrowserTabSummary] {
        (clients[clientID]?.tabs.values.map { BrowserTabSummary(handle: $0.key.tabHandle, provenance: $0.provenance, title: "", url: $0.info.url) } ?? [])
            .sorted { $0.handle < $1.handle }
    }

    private func owner(of target: String) -> (UUID, String)? {
        for (id, client) in clients {
            if let entry = client.tabs.first(where: { $0.value.info.targetID == target }) { return (id, entry.key) }
        }
        return nil
    }

    @discardableResult
    func record(_ info: CDPTargetInfo, attachment: String?, as provenance: TabProvenance, clientID: UUID) throws -> TabLedgerKey {
        guard live, let client = clients[clientID] else { throw fault(.staleRef, "Agent session ended") }
        guard info.type == "page", CDPPolicyGuard.permittedURL(info.url), !info.targetID.isEmpty,
              provenance != .unowned else { throw fault(.privilegedFrameDenied, "Page is not eligible") }
        guard info.browserContextID == client.context else { throw fault(.foreignContextDenied, "Page profile is not proven") }
        guard !retiring.contains(info.targetID), owner(of: info.targetID) == nil,
              attachment.map({ !$0.isEmpty && routes[$0] == nil }) ?? true else { throw fault(.busy, "Page already claimed") }
        guard provenance == .borrowed || !client.baseline.contains(info.targetID) else { throw fault(.unauthorized, "Pre-existing page cannot be adopted") }
        guard provenance != .untouchedInitial || info.url == "about:blank" else { throw fault(.invalidRequest, "Scratch page must be blank") }
        let handle = UUID().uuidString
        let key = TabLedgerKey(root: root, browserGeneration: generation, profileBinding: client.profile,
                               sessionGeneration: clientID, tabHandle: handle)
        seen.insert(info.targetID)
        clients[clientID]?.tabs[handle] = Tab(key: key, info: info, provenance: provenance, attachment: attachment)
        if let attachment { routes[attachment] = Route(client: clientID, handle: handle, target: info.targetID, parent: nil) }
        return key
    }

    public func createTab(clientID: UUID, url: String = "about:blank", initialScratch: Bool = false) async throws -> TabLedgerKey {
        guard live, let client = clients[clientID], client.role == .operatorClient else { throw fault(.permissionDenied, "Session cannot create tabs") }
        guard CDPPolicyGuard.permittedURL(url), !initialScratch || url == "about:blank" else { throw fault(.privilegedFrameDenied, "Not a permitted URL") }
        let result = try await transport.send("Target.createTarget", params: ["url": .string(url), "background": .bool(true),
                                               "browserContextId": .string(client.context)], sessionId: nil)
        guard let target = result["targetId"]?.stringValue else { throw fault(.outcomeUnknown, "No target creation receipt") }
        return try await acquire(target: target, expectedURL: nil, provenance: initialScratch ? .untouchedInitial : .created, clientID: clientID)
    }

    /// Called only after a trusted user-share receipt, not by an agent supplying a target ID.
    public func borrowSharedPage(clientID: UUID, targetID: String, approvedURL: String) async throws -> TabLedgerKey {
        try await acquire(target: targetID, expectedURL: approvedURL, provenance: .borrowed, clientID: clientID)
    }

    private var attaching: Set<String> = []
    private func acquire(target: String, expectedURL: String?, provenance: TabProvenance, clientID: UUID,
                         opener: TabLedgerKey? = nil) async throws -> TabLedgerKey {
        guard live, let client = clients[clientID], !target.isEmpty, owner(of: target) == nil, !retiring.contains(target),
              attaching.insert(target).inserted else { throw fault(.busy, "Page is unavailable") }
        defer { attaching.remove(target) }
        func verify(_ result: CDPFields) throws -> CDPTargetInfo {
            guard let info = CDPTargetInfo(result["targetInfo"]), info.targetID == target,
                  info.browserContextID == client.context else { throw fault(.foreignContextDenied, "Target profile proof failed") }
            guard info.type == "page", CDPPolicyGuard.permittedURL(info.url), expectedURL.map({ $0 == info.url }) ?? true else {
                throw fault(.privilegedFrameDenied, "Target no longer matches approved page")
            }
            if let opener {
                guard let parent = clients[clientID]?.tabs[opener.tabHandle], parent.key == opener, parent.attachment != nil,
                      closes[opener.tabHandle] == nil, info.openerID == parent.info.targetID else { throw fault(.staleRef, "Popup opener is no longer proven") }
            }
            return info
        }
        _ = try verify(await transport.send("Target.getTargetInfo", params: ["targetId": .string(target)], sessionId: nil))
        guard live, clients[clientID] != nil else { throw fault(.staleRef, "Session ended before attach") }
        let result = try await transport.send("Target.attachToTarget", params: ["targetId": .string(target), "flatten": .bool(true)], sessionId: nil)
        guard let session = result["sessionId"]?.stringValue, !session.isEmpty, routes[session] == nil else { throw fault(.securityUnverified, "Unproven attachment") }
        do {
            let info = try verify(await transport.send("Target.getTargetInfo", params: [:], sessionId: session))
            let key = try record(info, attachment: session, as: provenance, clientID: clientID)
            do {
                _ = try await transport.send("Target.setAutoAttach", params: ["autoAttach": .bool(true), "flatten": .bool(true),
                                              "waitForDebuggerOnStart": .bool(false)], sessionId: session)
                guard live, clients[clientID]?.tabs[key.tabHandle]?.attachment == session else { throw fault(.staleRef, "Attachment revoked") }
                _ = try await transport.send("Page.enable", params: [:], sessionId: session)
                guard live, clients[clientID]?.tabs[key.tabHandle]?.attachment == session else { throw fault(.staleRef, "Attachment revoked") }
                _ = try await transport.send("Runtime.enable", params: [:], sessionId: session)
            } catch { revoke(clientID, key.tabHandle); throw error }
            guard clients[clientID]?.tabs[key.tabHandle]?.attachment == session else { throw fault(.staleRef, "Attachment revoked") }
            return key
        } catch {
            _ = try? await transport.send("Target.detachFromTarget", params: ["sessionId": .string(session)], sessionId: nil)
            throw error
        }
    }

    public func send(clientID: UUID, tabHandle: String?, method: String, params: CDPFields = [:], expectedLoaderID: String? = nil) async throws -> CDPFields {
        guard live, let client = clients[clientID] else { throw fault(.staleRef, "Agent session unavailable") }
        guard params["browserContextId"].map({ $0 == .string(client.context) }) ?? true else { throw fault(.foreignContextDenied, "Foreign or unknown browser context") }
        let tab: Tab?
        if let tabHandle { tab = client.tabs[tabHandle] }
        else if CDPPolicyGuard.cookieMethods[method] != nil {
            tab = client.tabs.values.filter { $0.attachment != nil && closes[$0.key.tabHandle] == nil }.sorted { $0.key.tabHandle < $1.key.tabHandle }.first
        } else { throw fault(.permissionDenied, "Raw browser-root commands are not available") }
        guard let tab, let session = tab.attachment, !attaching.contains(tab.info.targetID), closes[tab.key.tabHandle] == nil else { throw fault(.unauthorized, "No attached page in this session") }
        if method == "Page.close" {
            guard params.isEmpty, expectedLoaderID == nil else { throw fault(.invalidRequest, "Unexpected close parameters") }
            try await closeTab(clientID: clientID, tabHandle: tab.key.tabHandle); return [:]
        }
        let command = try CDPPolicyGuard.command(method, params: params, role: client.role, target: tab.info, provenance: tab.provenance, context: client.context, worker: worker)
        if CDPPolicyGuard.guardedDocuments.contains(method) || (method == "Page.navigate" && expectedLoaderID != nil) {
            return try await sendDocumentCommand(command, tab: tab, session: session, expectedLoaderID: expectedLoaderID)
        }
        guard expectedLoaderID == nil else { throw fault(.unsupported, "This command does not support a loader precondition") }
        if method == "Page.navigate", tab.provenance == .untouchedInitial { clients[clientID]?.tabs[tab.key.tabHandle]?.provenance = .created }
        let reply = try await transport.send(command.method, params: command.params, sessionId: session)
        guard live, clients[clientID]?.tabs[tab.key.tabHandle]?.attachment == session, closes[tab.key.tabHandle] == nil else {
            throw fault(.outcomeUnknown, "Page authority changed during request")
        }
        return reply
    }

    private func sendDocumentCommand(_ command: CDPPolicyGuard.Command, tab: Tab, session: String, expectedLoaderID: String?) async throws -> CDPFields {
        let id = tab.key.sessionGeneration, handle = tab.key.tabHandle, method = command.method
        func current() throws -> Tab {
            guard live, let active = clients[id]?.tabs[handle], closes[handle] == nil, active.attachment == session,
                  routes[session] == Route(client: id, handle: handle, target: tab.info.targetID, parent: nil) else {
                throw fault(.staleRef, "Page authority has ended")
            }
            guard active.authority.childIDs.isEmpty else { throw fault(.privilegedFrameDenied, "Embedded frame coverage is not proven") }
            return active
        }
        _ = try current()
        let tree = try await transport.send("Page.getFrameTree", params: [:], sessionId: session)
        let document = try PageDocument(tree)
        let active = try current()
        guard active.authority.revision == tab.authority.revision, expectedLoaderID.map({ $0 == document.loaderID }) ?? true else {
            throw fault(.staleRef, "Document changed before dispatch")
        }
        if let previous = active.authority.document, previous != document { clients[id]?.tabs[handle]?.authority.invalidate() }
        clients[id]?.tabs[handle]?.authority.document = document
        let authority = try current().authority
        let fields = try authority.validated(command, document: document)
        if method == "Page.getFrameTree" { return tree }
        if method == "Page.navigateToHistoryEntry" {
            let history = try await transport.send("Page.getNavigationHistory", params: [:], sessionId: session)
            guard try PageDocumentAuthority.checkedHistory(history).contains(where: { $0["id"] == fields["entryId"] && $0["url"]?.stringValue.map(CDPPolicyGuard.permittedChildURL) == true }) else {
                throw fault(.privilegedFrameDenied, "Requested history entry is not an ordinary web page")
            }
            guard try current().authority.revision == authority.revision else { throw fault(.staleRef, "History authority changed") }
        }
        if method == "Page.navigate", tab.provenance == .untouchedInitial { clients[id]?.tabs[handle]?.provenance = .created }
        let reply = try await transport.send(method, params: fields, sessionId: session)
        do {
            _ = try current()
            if ["Page.navigate", "Page.reload", "Page.navigateToHistoryEntry"].contains(method) { return reply }
            let after = try await transport.send("Page.getFrameTree", params: [:], sessionId: session)
            guard try PageDocument(after) == document, try current().authority.revision == authority.revision else { throw fault(.staleRef, "Document changed during request") }
        } catch {
            if method.hasPrefix("Input.") || CDPPolicyGuard.runtimeActions.contains(method) || ["DOM.focus", "DOM.scrollIntoViewIfNeeded", "Page.navigate", "Page.reload", "Page.navigateToHistoryEntry"].contains(method) {
                throw fault(.outcomeUnknown, "Page authority changed after dispatch")
            }
            throw error
        }
        guard let result = try clients[id]?.tabs[handle]?.authority.recordReply(reply, for: method, params: fields, document: document) else {
            throw fault(.staleRef, "Page authority has ended")
        }
        return result
    }

    private func revoke(_ id: UUID, _ handle: String) {
        if let session = clients[id]?.tabs[handle]?.attachment { removeBranch(session) }
        clients[id]?.tabs[handle] = nil
    }
    private func removeBranch(_ session: String) {
        var pending = [session]
        while let next = pending.popLast() {
            pending += routes.compactMap { $0.value.parent == next ? $0.key : nil }
            quarantines = quarantines.filter { $0.value.parent != next }
            routes[next] = nil
        }
    }

    private func quarantine(_ child: String, parent: String, paused: Bool) -> Task<Void, Never> {
        let nonce = UUID()
        quarantines[child] = (parent, nonce)
        return Task { [transport] in
            guard quarantines[child]?.nonce == nonce else { return }
            if paused {
                _ = try? await transport.send("Runtime.runIfWaitingForDebugger", params: [:], sessionId: child)
                guard quarantines[child]?.nonce == nonce else { return }
            }
            _ = try? await transport.send("Target.detachFromTarget", params: ["sessionId": .string(child)], sessionId: parent)
            if quarantines[child]?.nonce == nonce { quarantines[child] = nil }
        }
    }

    /// Events come only from the upstream transport. Effects run separately so a stalled child cannot block revocations.
    @discardableResult
    func route(_ event: CDPEvent) -> Task<Void, Never>? {
        guard live else { return nil }
        let info = CDPTargetInfo(event.params["targetInfo"])
        if event.sessionId == nil {
            switch event.method {
            case "Target.targetCreated":
                guard let info, seen.insert(info.targetID).inserted, let opener = info.openerID,
                      let (id, handle) = owner(of: opener), let client = clients[id], let parent = client.tabs[handle],
                      client.role == .operatorClient, parent.provenance != .borrowed, parent.attachment != nil, closes[handle] == nil, info.browserContextID == client.context,
                      info.type == "page", CDPPolicyGuard.permittedURL(info.url) else { return nil }
                if parent.provenance == .untouchedInitial { clients[id]?.tabs[handle]?.provenance = .created }
                return Task { _ = try? await acquire(target: info.targetID, expectedURL: nil, provenance: .createdPopup, clientID: id, opener: parent.key) }
            case "Target.targetInfoChanged": if let info { seen.insert(info.targetID); return changed(info) }
            case "Target.targetDestroyed":
                if let target = event.params["targetId"]?.stringValue {
                    seen.remove(target)
                    if let (id, handle) = owner(of: target) { revoke(id, handle) }
                }
            case "Target.detachedFromTarget":
                if let session = event.params["sessionId"]?.stringValue, let route = routes[session], route.parent == nil {
                    removeBranch(session); clients[route.client]?.tabs[route.handle]?.attachment = nil
                    clients[route.client]?.tabs[route.handle]?.authority = .init()
                }
            default: break
            }
            return nil
        }
        guard let session = event.sessionId, let route = routes[session], let client = clients[route.client],
              let tab = client.tabs[route.handle] else { return nil }
        if route.parent == nil { clients[route.client]?.tabs[route.handle]?.authority.observe(event, targetID: route.target) }
        switch event.method {
        case "Target.attachedToTarget":
            guard let child = event.params["sessionId"]?.stringValue, !child.isEmpty, child != session, routes[child] == nil, quarantines[child] == nil else { return nil }
            let paused = event.params["waitingForDebugger"] == .bool(true)
            guard let info, info.type == "iframe", info.browserContextID == client.context, CDPPolicyGuard.permittedChildURL(info.url),
                  !routes.values.contains(where: { $0.target == info.targetID }) else {
                return quarantine(child, parent: session, paused: paused)
            }
            let childRoute = Route(client: route.client, handle: route.handle, target: info.targetID, parent: session)
            routes[child] = childRoute
            if paused { return Task { [transport] in
                guard routes[child] == childRoute else { return }
                _ = try? await transport.send("Runtime.runIfWaitingForDebugger", params: [:], sessionId: child)
            } }
        case "Target.detachedFromTarget":
            if let child = event.params["sessionId"]?.stringValue {
                if quarantines[child]?.parent == session { quarantines[child] = nil }
                if routes[child]?.parent == session { removeBranch(child) }
            }
        case "Target.targetInfoChanged":
            if let info, routes.values.contains(where: { $0.handle == route.handle && $0.target == info.targetID }) { return changed(info) }
        case "Page.frameNavigated":
            if route.parent == nil, event.params["frame"]?["parentId"] == nil, let url = event.params["frame"]?["url"]?.stringValue {
                return changed(CDPTargetInfo(targetID: tab.info.targetID, type: "page", url: url, browserContextID: client.context))
            }
            if route.parent != nil, event.params["frame"]?["id"] == .string(route.target) {
                return changed(CDPTargetInfo(targetID: route.target, type: "iframe", url: event.params["frame"]?["url"]?.stringValue ?? "", browserContextID: client.context))
            }
        default:
            if CDPPolicyGuard.pageEvents.contains(event.method) {
                let fields = event.params.filter { ["timestamp", "name"].contains($0.key) }
                deliver(ScopedCDPEvent(clientID: route.client, tabHandle: route.handle, event: CDPEvent(event.method, fields)))
            }
        }
        return nil
    }

    private func changed(_ info: CDPTargetInfo) -> Task<Void, Never>? {
        if let (id, handle) = owner(of: info.targetID), let client = clients[id], let tab = client.tabs[handle] {
            if info.type == "page", info.browserContextID == client.context, CDPPolicyGuard.permittedURL(info.url) {
                clients[id]?.tabs[handle]?.info = info
                if tab.provenance == .untouchedInitial, info.url != "about:blank" { clients[id]?.tabs[handle]?.provenance = .created }
            } else {
                revoke(id, handle)
                if let session = tab.attachment { return Task { [transport] in _ = try? await transport.send("Target.detachFromTarget", params: ["sessionId": .string(session)], sessionId: nil) } }
            }
        } else if let (child, route) = routes.first(where: { $0.value.target == info.targetID }), let parent = route.parent,
                  info.type != "iframe" || info.browserContextID != clients[route.client]?.context || !CDPPolicyGuard.permittedChildURL(info.url) {
            removeBranch(child)
            return quarantine(child, parent: parent, paused: false)
        }
        return nil
    }

    private func beginClose(_ tab: Tab) -> Task<ResultKind, Never> {
        if let pending = closes[tab.key.tabHandle] { return pending }
        let task = Task { [transport] () -> ResultKind in
            if tab.provenance == .untouchedInitial {
                guard let session = tab.attachment,
                      let result = try? await transport.send("Target.getTargetInfo", params: [:], sessionId: session),
                      let info = CDPTargetInfo(result["targetInfo"]), info.targetID == tab.info.targetID, info.type == "page",
                      info.browserContextID == tab.info.browserContextID, info.url == "about:blank" else { return .preserved }
            }
            do {
                let response = try await transport.send("Target.closeTarget", params: ["targetId": .string(tab.info.targetID)], sessionId: nil)
                switch response["success"] { case .bool(true): return .closed; case .bool(false): return .failed; default: return .unknown }
            } catch let error as MCLError where [.invalidRequest, .permissionDenied, .unauthorized].contains(error.code) { return .failed }
            catch { return .unknown }
        }
        closes[tab.key.tabHandle] = task
        return task
    }

    public func closeTab(clientID: UUID, tabHandle: String) async throws {
        guard live, let client = clients[clientID], let tab = client.tabs[tabHandle] else { throw fault(.unauthorized, "Tab is not owned") }
        guard tab.provenance != .borrowed else { throw fault(.borrowedTabCloseDenied, "Borrowed tabs may only be released") }
        guard client.role == .operatorClient else { throw fault(.permissionDenied, "Observer cannot close a tab") }
        let result = await beginClose(tab).value
        if clients[clientID]?.tabs[tabHandle] != nil {
            if result != .failed { revoke(clientID, tabHandle) }
            if result == .unknown || result == .preserved, let session = tab.attachment { _ = try? await transport.send("Target.detachFromTarget", params: ["sessionId": .string(session)], sessionId: nil) }
        }
        closes[tabHandle] = nil
        switch result {
        case .closed: return
        case .failed: throw fault(.invalidRequest, "Chrome declined to close the page")
        case .unknown: throw fault(.outcomeUnknown, "Page close was not confirmed")
        case .preserved: throw fault(.staleRef, "Scratch page is no longer proven untouched")
        }
    }

    public func detachSession(clientID: UUID) async -> TabCloseReport { await finish(clientID, explicit: false) }
    public func closeSession(clientID: UUID) async -> TabCloseReport { await finish(clientID, explicit: true) }

    private func finish(_ id: UUID, explicit: Bool) async -> TabCloseReport {
        if let report = finished[id] { return report }
        if let task = teardowns[id] { return await task.value }
        guard let client = clients.removeValue(forKey: id) else { return TabCloseReport() }
        for tab in client.tabs.values { if let session = tab.attachment { removeBranch(session) } }
        let work = client.tabs.values.map { tab in
            retiring.insert(tab.info.targetID)
            let shouldClose = explicit ? [.created, .createdPopup].contains(tab.provenance) : tab.provenance == .untouchedInitial
            return (tab, closes[tab.key.tabHandle] ?? (shouldClose ? beginClose(tab) : nil))
        }
        let task = Task { [transport] in
            var report = TabCloseReport()
            for (tab, attempt) in work {
                if tab.provenance == .borrowed { report.sharedReleased += 1 }
                if let attempt {
                    report.attempted += 1
                    switch await attempt.value {
                    case .closed: report.closed += 1; continue
                    case .failed: report.failed += 1
                    case .unknown: report.unknown += 1
                    case .preserved: report.attempted -= 1; report.scratchPreserved += 1
                    }
                }
                if let session = tab.attachment {
                    do { _ = try await transport.send("Target.detachFromTarget", params: ["sessionId": .string(session)], sessionId: nil) }
                    catch { report.detachErrors += 1 }
                }
            }
            return report
        }
        teardowns[id] = task
        let report = await task.value
        for (tab, _) in work { retiring.remove(tab.info.targetID); closes[tab.key.tabHandle] = nil }
        if live {
            if finishedOrder.count == 256 { finished[finishedOrder.removeFirst()] = nil }
            finished[id] = report; finishedOrder.append(id)
        }
        teardowns[id] = nil
        return report
    }
}

private actor LedgerRegistry {
    static let shared = LedgerRegistry()
    private var entries: [ObjectIdentifier: (HeadlessWorkerLease?, Task<TabLedger, any Error>)] = [:]

    func open(discovery: ChromeDiscovery, coordinator: ChromeConsentCoordinator, transport: any CDPTransportProtocol, worker: HeadlessWorkerLease?,
              deliver: @escaping @Sendable (ScopedCDPEvent) -> Void) async throws -> TabLedger {
        let id = ObjectIdentifier(transport), endpoint = discovery.endpoint
        if let entry = entries[id] {
            guard entry.0 === worker else { throw fault(.securityUnverified, "Conflicting upstream trust role") }
            return try await entry.1.value
        }
        let task = Task {
            if let worker {
                let processes = try await transport.send("SystemInfo.getProcessInfo", params: [:], sessionId: nil)
                guard worker.isRunning, processes["processInfo"]?.arrayValue?.contains(where: {
                    $0["type"] == .string("browser") && $0["id"] == .int(Int64(worker.processID))
                }) == true else { throw fault(.securityUnverified, "CDP endpoint does not belong to the launched worker") }
            }
            _ = try await transport.send("Target.setDiscoverTargets", params: ["discover": .bool(true)], sessionId: nil)
            let baseline = try await transport.send("Target.getTargets", params: [:], sessionId: nil)
            guard let targets = baseline["targetInfos"]?.arrayValue else { throw fault(.securityUnverified, "No initial target inventory") }
            let ids = try targets.map { target in
                guard let id = target["targetId"]?.stringValue, !id.isEmpty else { throw fault(.securityUnverified, "Incomplete initial target inventory") }
                return id
            }
            let ledger = TabLedger(root: endpoint.root, transport: transport, initialTargetIDs: Set(ids), worker: worker, registeredProfiles: Set(discovery.profiles), endpoint: endpoint, deliver: deliver)
            await ledger.observe(endpoint: endpoint, coordinator: coordinator)
            return ledger
        }
        entries[id] = (worker, task)
        do { return try await task.value } catch {
            entries[id] = nil; await transport.shutdown(); await coordinator.disconnected(transport, for: endpoint); throw error
        }
    }
    func remove(_ transport: any CDPTransportProtocol) { entries[ObjectIdentifier(transport)] = nil }
}
