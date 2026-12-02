import AppKit
import ApplicationServices
import CoreGraphics
import MCLContracts
import Observation
import ServiceManagement

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let runtime: BrokerRuntime
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu(title: "MacControlLanes")
    private let login: SMAppService
    private lazy var onboarding = PermissionsWindowController()
    private let summary = NSMenuItem(), sessions = NSMenuItem(), gui = NSMenuItem(), grants = NSMenuItem(), vm = NSMenuItem()
    private var pause = NSMenuItem(), pair = NSMenuItem(), pairCLI = NSMenuItem(), revoke = NSMenuItem(), loginItem = NSMenuItem()
    private let lockedUseMenu = NSMenu(title: "Locked Use")
    private let lockedUseState = NSMenuItem(), lockedUseToggle = NSMenuItem(), lockedUseRelock = NSMenuItem()
    private var loginPending = false
    private var menuOpen = false
    private var refreshTask: Task<Void, Never>?

    init(runtime: BrokerRuntime, bundleID: String) {
        self.runtime = runtime
        login = SMAppService.agent(plistName: "\(bundleID).login.plist")
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        for line in [summary, sessions, gui, grants, vm] { line.isEnabled = false; menu.addItem(line) }
        menu.addItem(.separator())
        pause = action("Pause All", #selector(togglePause))
        _ = action("Permissions & Onboarding…", #selector(showPermissions))
        pair = action("Pair a Client…", #selector(pairClient))
        pairCLI = action("Pair Local CLI (lanesctl)…", #selector(pairLocalCLI))
        revoke = action("Revoke All Paired Clients", #selector(revokeClients))
        if runtime.lockedUse != nil { installLockedUseMenu() }
        menu.addItem(.separator())
        loginItem = action("Start at Login", #selector(toggleLogin))
        _ = action("Open Config Folder", #selector(openFolder))
        menu.addItem(.separator())
        _ = action("Quit MacControlLanes", #selector(quit), key: "q")
        item.menu = menu
        observeState()
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let entry = menu.addItem(withTitle: title, action: selector, keyEquivalent: key)
        entry.target = self
        return entry
    }

    private func observeState() {
        let snapshot = withObservationTracking { runtime.state.current } onChange: { [weak self] in
            Task { @MainActor in self?.observeState() }
        }
        let symbol = snapshot.isPaused ? "pause.circle.fill" : (snapshot.activeSessions > 0 ? "dot.radiowaves.left.and.right" : "rectangle.connected.to.line.below")
        let description = snapshot.isPaused ? "MacControlLanes paused" : "MacControlLanes active"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = "\(description) · \(snapshot.activeSessions) active sessions"
        summary.title = description
        sessions.title = "Active sessions: \(snapshot.activeSessions) · Paired clients: \(snapshot.pairedClients)"
        gui.title = "GUI session: \(snapshot.sessionState.rawValue)"
        let permissions = snapshot.permissions
        let count = [permissions.accessibility, permissions.eventSynthesis, permissions.screenRecording].filter { $0 == .granted }.count
        grants.title = "Permissions: \(count)/3 granted · Automation per app"
        vm.title = "VM: \(snapshot.vm.rawValue.replacingOccurrences(of: "_", with: " "))"
        pause.title = snapshot.isPaused ? "Resume" : "Pause All"
        pair.isEnabled = !snapshot.isPaused
        pairCLI.isEnabled = !snapshot.isPaused
        revoke.isEnabled = snapshot.pairedClients > 0
        if onboarding.isWindowLoaded { onboarding.update(permissions) }
    }

    func menuWillOpen(_ menu: NSMenu) { menuOpen = true; refreshLogin(); refreshLockedUse(); pollWhileVisible() }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    private func pollWhileVisible() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            repeat {
                guard let self else { return }
                await runtime.refreshStatus()
                try? await Task.sleep(for: .seconds(3))
            } while !Task.isCancelled && (self?.menuOpen == true || self?.onboarding.windowIfLoaded?.isVisible == true)
        }
    }

    private func refreshLogin() {
        let status = login.status
        loginItem.state = status == .enabled ? .on : status == .requiresApproval ? .mixed : .off
        loginItem.title = status == .requiresApproval ? "Start at Login (Approval Required)" : "Start at Login"
        loginItem.isEnabled = !loginPending && status != .notFound
    }

    @objc private func togglePause() {
        do { try runtime.state.setPaused(!runtime.state.snapshot().isPaused) } catch { storageAlert() }
    }

    @objc private func showPermissions() {
        onboarding.present(permissions: runtime.state.snapshot().permissions)
        pollWhileVisible()
    }

    @objc private func pairLocalCLI() {
        let dialog = NSAlert()
        dialog.messageText = "Authorize lanesctl on this Mac?"
        dialog.informativeText = "This replaces the local CLI credential and disconnects its previous sessions. Processes running as you can read the credential."
        dialog.addButton(withTitle: "Cancel"); dialog.addButton(withTitle: "Pair Local CLI")
        guard dialog.runModal() == .alertSecondButtonReturn else { return }
        do {
            let path = ProcessInfo.processInfo.environment["MCL_CONFIG_DIR"] ?? NSHomeDirectory() + "/.config/mac-control-lanes"
            guard path.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
            try runtime.state.pairLocalCLI(config: URL(fileURLWithPath: path, isDirectory: true))
        } catch { storageAlert() }
    }

    @objc private func pairClient() {
        let confirmation = NSAlert()
        confirmation.messageText = "Pair a new control client?"
        confirmation.informativeText = "Anyone with this token can connect as that client. Give it only to a client you trust."
        confirmation.addButton(withTitle: "Cancel")
        confirmation.addButton(withTitle: "Create Token")
        guard confirmation.runModal() == .alertSecondButtonReturn else { return }
        do {
            let credential = try runtime.state.approveClient()
            let alert = NSAlert()
            alert.messageText = "Copy the token into your trusted client"
            alert.informativeText = "Set MCL_CLIENT_ID to \(credential.id.uuidString). Save the token below in your client’s private token file. It won’t be shown again."
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 390, height: 26))
            field.stringValue = credential.token
            field.isEditable = false
            field.isSelectable = true
            field.lineBreakMode = .byClipping
            alert.accessoryView = field
            alert.addButton(withTitle: "Done")
            alert.runModal()
            field.stringValue = ""
        } catch { storageAlert() }
    }

    @objc private func revokeClients() {
        let alert = NSAlert()
        alert.messageText = "Revoke all paired clients?"
        alert.informativeText = "Existing connections lose access immediately. Each client will need a new token."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Revoke All")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do { try runtime.state.revoke() } catch { storageAlert() }
    }

    private func storageAlert() {
        let alert = NSAlert()
        alert.messageText = "The pairing change could not be saved"
        alert.informativeText = "Check ownership, permissions, and free space in the broker’s Application Support folder before restarting it."
        alert.runModal()
    }

    @objc private func toggleLogin() {
        guard !loginPending else { return }
        loginPending = true
        refreshLogin()
        Task {
            defer { loginPending = false; refreshLogin() }
            do {
                switch login.status {
                case .enabled, .requiresApproval: try await login.unregister()
                case .notRegistered:
                    try login.register()
                    if login.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
                default: break
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "Start at Login could not be changed"
                alert.informativeText = "Check the installed app and its entry in System Settings → General → Login Items."
                alert.runModal()
            }
        }
    }

    @objc private func openFolder() {
        let path = ProcessInfo.processInfo.environment["MCL_CONFIG_DIR"] ?? NSHomeDirectory() + "/.config/mac-control-lanes"
        let url = URL(fileURLWithPath: path, isDirectory: true)
        do {
            guard path.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true, NSWorkspace.shared.open(url) else { throw CocoaError(.fileReadUnknown) }
        } catch {
            let alert = NSAlert(); alert.messageText = "The config folder could not be opened"; alert.runModal()
        }
    }
    @objc private func quit() {
        runtime.lockedUse?.shutdown()
        NSApp.terminate(nil)
    }

    // MARK: Locked Use (opt-in; host broker only)

    private func installLockedUseMenu() {
        let parent = menu.addItem(withTitle: "Locked Use", action: nil, keyEquivalent: "")
        lockedUseMenu.autoenablesItems = false
        lockedUseState.isEnabled = false
        lockedUseMenu.addItem(lockedUseState)
        lockedUseMenu.addItem(.separator())
        for (entry, title, selector) in [(lockedUseToggle, "Enable Locked Use…", #selector(toggleLockedUse)),
                                         (lockedUseRelock, "Relock Now", #selector(relockNow))] {
            entry.title = title
            entry.action = selector
            entry.target = self
            lockedUseMenu.addItem(entry)
        }
        menu.setSubmenu(lockedUseMenu, for: parent)
        refreshLockedUse()
    }

    private func refreshLockedUse() {
        guard let coordinator = runtime.lockedUse else { return }
        let status = coordinator.status()
        lockedUseState.title = "Status: " + LockedUseCoordinator.menuTitle(for: status)
        lockedUseToggle.title = status.enabled ? "Disable Locked Use" : "Enable Locked Use…"
        lockedUseToggle.state = status.enabled ? .on : .off
        lockedUseToggle.isEnabled = status.installed || status.enabled
        lockedUseRelock.isEnabled = true
    }

    @objc private func toggleLockedUse() {
        guard let coordinator = runtime.lockedUse else { return }
        let enable = !coordinator.status().enabled
        if enable {
            let alert = NSAlert()
            alert.messageText = "Allow automation to unlock this Mac while it is locked?"
            alert.informativeText = "Paired clients will be able to unlock the console briefly behind a privacy curtain. Any keypress or pointer movement relocks immediately and pauses Locked Use until you unlock manually."
            alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Enable Locked Use")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        do { try coordinator.setEnabled(enable) } catch {
            let alert = NSAlert()
            alert.messageText = enable ? "Locked Use could not be enabled" : "Locked Use could not be disabled"
            alert.informativeText = enable ? "Install it first with sudo lanesctl locked-use install, then try again." : "Check the broker’s Application Support folder, then try again."
            alert.runModal()
        }
        refreshLockedUse()
    }

    @objc private func relockNow() {
        runtime.lockedUse?.relockNow()
        refreshLockedUse()
    }
}

@MainActor
private final class PermissionsWindowController: NSWindowController {
    private var statuses: [NSTextField] = []
    var windowIfLoaded: NSWindow? { window }

    init() {
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 330), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "MacControlLanes — Permissions & Onboarding"
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace]
        super.init(window: panel)
        buildContent(in: panel)
    }

    required init?(coder: NSCoder) { nil }

    private func buildContent(in panel: NSWindow) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        let intro = NSTextField(wrappingLabelWithString: "Grant only what your tasks need. Clicking Request registers MacControlLanes in System Settings and opens the matching privacy pane. Automation is authorized separately for each target app.")
        intro.preferredMaxLayoutWidth = 550
        stack.addArrangedSubview(intro)
        let rows: [(String, String, String)] = [
            ("Accessibility", "Privacy_Accessibility", "accessibility"),
            ("Event Posting", "Privacy_Accessibility", "event"),
            ("Screen Recording", "Privacy_ScreenCapture", "screen"),
            ("Input Monitoring", "Privacy_ListenEvent", "listen"),
            ("Automation", "Privacy_Automation", "automation"),
        ]
        for (title, pane, kind) in rows {
            let label = NSTextField(labelWithString: title)
            label.widthAnchor.constraint(equalToConstant: 130).isActive = true
            let status = NSTextField(labelWithString: "Not checked")
            status.textColor = .secondaryLabelColor
            status.widthAnchor.constraint(equalToConstant: 130).isActive = true
            statuses.append(status)
            let button = NSButton(title: kind == "automation" ? "Open Settings" : "Request & Open Settings", target: self, action: #selector(openSettings(_:)))
            button.identifier = NSUserInterfaceItemIdentifier("\(kind)|\(pane)")
            button.setAccessibilityLabel("Open System Settings for \(title)")
            let row = NSStackView(views: [label, status, button]); row.spacing = 10
            stack.addArrangedSubview(row)
        }
        if let content = panel.contentView {
            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
                stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            ])
        }
    }

    func present(permissions: PermissionSnapshot) {
        update(permissions)
        guard let panel = window else { return }
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main ?? NSScreen.screens.first
        if let frame = screen?.visibleFrame {
            let origin = NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2)
            panel.setFrameOrigin(origin)
        } else {
            panel.center()
        }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    func update(_ permissions: PermissionSnapshot) {
        let listen: PermissionGrant = CGPreflightListenEventAccess() ? .granted : .denied
        for (index, grant) in [permissions.accessibility, permissions.eventSynthesis, permissions.screenRecording, listen, permissions.automation].enumerated() where statuses.indices.contains(index) {
            switch grant {
            case .granted:
                statuses[index].stringValue = "Granted"
                statuses[index].textColor = .systemGreen
            case .denied:
                statuses[index].stringValue = "Not granted"
                statuses[index].textColor = .secondaryLabelColor
            case .unsupported:
                statuses[index].stringValue = "Unsupported"
                statuses[index].textColor = .secondaryLabelColor
            case .unknown:
                statuses[index].stringValue = index == 4 ? "Per target app" : "Not verified"
                statuses[index].textColor = .secondaryLabelColor
            }
        }
    }

    @objc private func openSettings(_ button: NSButton) {
        guard let raw = button.identifier?.rawValue else { return }
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "accessibility":
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case "event":
            _ = CGRequestPostEventAccess()
        case "screen":
            _ = CGRequestScreenCaptureAccess()
        case "listen":
            _ = CGRequestListenEventAccess()
        default: break
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(parts[1])") {
            NSWorkspace.shared.open(url)
        }
    }
}
