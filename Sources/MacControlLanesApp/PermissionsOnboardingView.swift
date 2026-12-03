import AppKit
import MCLContracts
import SwiftUI

@MainActor
final class PermissionsOnboardingModel: ObservableObject {
    @Published private(set) var permissions = PermissionRequester.snapshot()
    @Published private(set) var localCLIPaired = false
    @Published private(set) var isRequesting = false
    @Published private(set) var screenRecordingChanged = false
    @Published private(set) var tabGroups: TabGroupsExtensionStatus?
    @Published private(set) var settingUpTabGroups = false
    @Published private(set) var showAgentCursors: Bool
    @Published var showAdvanced = false
    @Published var feedback: String?

    var onDone: (() -> Void)?
    var onPairCLI: (() -> Void)?

    private var lastScreenRecordingStatus: PermissionRequester.Status?
    private let cursorManager: AgentCursorOverlayManager

    init(cursorManager: AgentCursorOverlayManager = .shared) {
        self.cursorManager = cursorManager
        showAgentCursors = cursorManager.isEnabled
        cursorManager.observeEnabled { [weak self] value in
            self?.showAgentCursors = value
        }
    }

    func update(permissions _: PermissionSnapshot, localCLIPaired: Bool) {
        let next = PermissionRequester.snapshot()
        if let previous = lastScreenRecordingStatus,
           previous != .granted,
           next.screenRecording == .granted
        {
            screenRecordingChanged = true
        }
        lastScreenRecordingStatus = next.screenRecording
        self.permissions = next
        self.localCLIPaired = localCLIPaired
        showAgentCursors = cursorManager.isEnabled
    }

    func setShowAgentCursors(_ value: Bool) {
        cursorManager.isEnabled = value
    }

    func request(_ permission: PermissionRequester.Permission) {
        guard !isRequesting else { return }
        isRequesting = true
        defer { isRequesting = false }

        _ = PermissionRequester.shared.request(permission)
        switch permission {
        case .accessibility:
            feedback = "Opening Accessibility in System Settings — turn on Mac Control Lanes."
        case .screenRecording:
            feedback = "Opening Screen Recording in System Settings — turn on Mac Control Lanes, then click Restart App."
        case .inputMonitoring:
            feedback = "Opening Input Monitoring — turn on Mac Control Lanes. If it doesn't appear automatically, click Reveal App below and drag MacControlLanes.app into the list."
        case .eventPosting:
            feedback = "Opening Accessibility — Event Posting shares the Accessibility toggle on macOS."
        case .automation:
            feedback = "macOS asks for App Automation automatically the first time an app is controlled."
        }
        update(permissions: PermissionSnapshot(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown), localCLIPaired: localCLIPaired)
    }

    func revealApp() {
        PermissionRequester.shared.revealAppInFinder()
        feedback = "MacControlLanes.app is highlighted in Finder — you can drag it right into any System Settings privacy list."
    }

    func refreshTabGroups() async {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome")
        let status = await Task.detached(priority: .utility) { TabGroupsExtensionStatus.inspect(chromeRoot: root) }.value
        if !Task.isCancelled { tabGroups = status }
    }

    func setUpTabGroups() {
        guard !settingUpTabGroups else { return }
        settingUpTabGroups = true
        Task {
            feedback = await PermissionRequester.shared.openChromeTabGroupsSetup()
            await refreshTabGroups()
            settingUpTabGroups = false
        }
    }

    func relaunch() {
        PermissionRequester.shared.relaunchApp()
    }

    func dismiss() {
        onDone?()
    }

    func pairCLI() {
        onPairCLI?()
    }
}

struct PermissionsOnboardingView: View {
    @ObservedObject var model: PermissionsOnboardingModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    requiredSection
                    optionalSection
                    if model.screenRecordingChanged {
                        relaunchBanner
                    }
                    if let feedback = model.feedback {
                        feedbackBanner(feedback)
                    }
                    moreDetailsSection
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 620)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .interpolation(.high)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .shadow(color: .black.opacity(0.14), radius: 4, y: 2)

            VStack(alignment: .leading, spacing: 3) {
                Text("Mac Control Lanes")
                    .font(.title2.weight(.semibold))
                Text("Allow your AI assistant to see and use apps on your Mac.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
            statusPill
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
    }

    private var requiredSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Required Setup")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            permissionRow(
                step: 1,
                permission: .accessibility,
                icon: "hand.raised.fill",
                tint: .blue,
                description: "Click buttons and type into apps in the background without stealing your focus.",
                prominent: model.permissions.accessibility != .granted)

            permissionRow(
                step: 2,
                permission: .screenRecording,
                icon: "rectangle.dashed.badge.record",
                tint: .purple,
                description: "Take screenshots of app windows when your assistant needs to see what's on screen.",
                prominent: model.permissions.accessibility == .granted && model.permissions.screenRecording != .granted)
        }
    }

    private var optionalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Optional")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            permissionRow(
                step: nil,
                permission: .inputMonitoring,
                icon: "keyboard.badge.eye",
                tint: .orange,
                description: "Detects if you touch your keyboard or mouse during Locked Use and relocks right away.",
                prominent: false)

            setupRow(title: "Show Agent Cursors", icon: "cursorarrow.motionlines", tint: .blue,
                     description: "Shows a translucent, color-coded cursor for each active assistant so you can see what it's doing.") {
                Toggle("Show Agent Cursors", isOn: Binding(
                    get: { model.showAgentCursors },
                    set: { model.setShowAgentCursors($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            setupRow(title: "Chrome Colored Tab Groups", icon: "rectangle.stack.badge.plus", tint: .indigo,
                     description: "Groups automated Chrome tabs into colored tabs so you can tell them apart from yours.") {
                if let status = model.tabGroups {
                    VStack(alignment: .trailing, spacing: 4) {
                        if status.loaded > 0 {
                            Label("Loaded (\(status.loaded))", systemImage: "checkmark.circle.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.green)
                                .help("Enabled in \(status.loaded) of \(status.profiles) Chrome profiles. This does not check the native connection.")
                        }
                        if status.loaded == 0 || status.loaded < status.profiles {
                            Button(status.loaded == 0 ? "Set Up" : "Add More", action: model.setUpTabGroups)
                                .buttonStyle(.bordered)
                                .controlSize(status.loaded == 0 ? .regular : .small)
                                .disabled(model.settingUpTabGroups)
                        }
                    }
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking Chrome profiles")
                }
            }
        }
    }

    private func permissionRow(
        step: Int?,
        permission: PermissionRequester.Permission,
        icon: String,
        tint: Color,
        description: String,
        prominent: Bool) -> some View
    {
        let status = model.permissions.status(for: permission)
        let isGranted = status == .granted
        return setupRow(title: permission.title, step: step, icon: isGranted ? "checkmark" : icon,
                        tint: isGranted ? .green : tint, description: description, granted: isGranted) {
            if isGranted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.green)
            } else if prominent {
                Button("Allow") { model.request(permission) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isRequesting)
            } else {
                Button("Allow") { model.request(permission) }
                    .buttonStyle(.bordered)
                    .disabled(model.isRequesting)
            }
        }
    }

    private func setupRow(title: String, step: Int? = nil, icon: String, tint: Color, description: String,
                          granted: Bool = false, @ViewBuilder action: () -> some View) -> some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.13))
                    .frame(width: 38, height: 38)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let step {
                        Text("Step \(step)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    Text(title)
                        .font(.body.weight(.semibold))
                }
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)
            action()
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.68), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(granted ? Color.green.opacity(0.28) : Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private var moreDetailsSection: some View {
        DisclosureGroup(isExpanded: $model.showAdvanced) {
            VStack(alignment: .leading, spacing: 10) {
                detailRow(
                    title: "Event Posting",
                    status: model.permissions.eventPosting == .granted ? "Allowed" : "Follows Accessibility",
                    granted: model.permissions.eventPosting == .granted,
                    actionTitle: "Settings")
                {
                    model.request(.eventPosting)
                }
                detailRow(
                    title: "App Automation",
                    status: "Prompted per app",
                    granted: nil,
                    actionTitle: "Settings")
                {
                    _ = PermissionRequester.shared.openSettings(for: .automation)
                }
                detailRow(
                    title: "Local Assistant Link",
                    status: model.localCLIPaired ? "Connected" : "Not connected",
                    granted: model.localCLIPaired,
                    actionTitle: model.localCLIPaired ? nil : "Connect")
                {
                    model.pairCLI()
                }
            }
            .padding(.top, 8)
        } label: {
            Text("More details")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private func detailRow(
        title: String,
        status: String,
        granted: Bool?,
        actionTitle: String?,
        action: @escaping () -> Void) -> some View
    {
        HStack {
            Text(title)
                .font(.caption.weight(.medium))
            Spacer()
            Text(status)
                .font(.caption)
                .foregroundStyle(granted == true ? .green : .secondary)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.permissions.requiredPermissionsGranted ? .green : .orange)
                    .frame(width: 8, height: 8)
                Text(model.permissions.requiredPermissionsGranted ? "Ready to use" : "Waiting for permissions")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Reveal App", action: model.revealApp)
                .buttonStyle(.bordered)
                .controlSize(.regular)

            Button("Restart App", action: model.relaunch)
                .buttonStyle(.bordered)
                .controlSize(.regular)

            Button("Done", action: model.dismiss)
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
    }

    private var statusPill: some View {
        let ready = model.permissions.requiredPermissionsGranted
        let left = model.permissions.requiredRemainingCount
        return Label(
            ready ? "All Set" : "\(left) \(left == 1 ? "step" : "steps") left",
            systemImage: ready ? "checkmark.circle.fill" : "circle.dashed")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(ready ? .green : .orange)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background((ready ? Color.green : Color.orange).opacity(0.13), in: Capsule())
    }

    private func feedbackBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.blue)
                .padding(.top, 1)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var relaunchBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Restart needed for Screen Recording")
                    .font(.caption.weight(.semibold))
                Text("macOS requires restarting Mac Control Lanes after enabling Screen Recording.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Restart App", action: model.relaunch)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(12)
        .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private final class PermissionsOnboardingWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class PermissionsWindowController: NSWindowController, NSWindowDelegate {
    static let contentSize = NSSize(width: 560, height: 620)

    private let model = PermissionsOnboardingModel()
    private var refreshTask: Task<Void, Never>?
    private var tabGroupsTask: Task<Void, Never>?

    var windowIfLoaded: NSWindow? { window }

    init() {
        let panel = PermissionsOnboardingWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        panel.title = "Setup & Permissions"
        panel.isReleasedWhenClosed = false
        panel.titlebarAppearsTransparent = false
        panel.titleVisibility = .visible
        panel.isOpaque = true
        panel.backgroundColor = .windowBackgroundColor
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.moveToActiveSpace]
        super.init(window: panel)
        panel.delegate = self
        model.onDone = { [weak self] in self?.closeWindow() }
        let hosting = NSHostingController(rootView: PermissionsOnboardingView(model: model))
        hosting.view.frame = NSRect(origin: .zero, size: Self.contentSize)
        panel.contentViewController = hosting
        panel.setContentSize(Self.contentSize)
    }

    required init?(coder: NSCoder) { nil }

    func present(permissions: PermissionSnapshot, localCLIPaired: Bool, onPairCLI: @escaping () -> Void) {
        model.onPairCLI = onPairCLI
        model.update(permissions: permissions, localCLIPaired: localCLIPaired)
        guard let panel = window else { return }
        panel.setContentSize(Self.contentSize)
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main ?? NSScreen.screens.first
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        } else {
            panel.center()
        }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        startPolling()
    }

    func closeWindow() {
        window?.close()
    }

    func update(_ permissions: PermissionSnapshot, localCLIPaired: Bool) {
        model.update(permissions: permissions, localCLIPaired: localCLIPaired)
    }

    func setUpTabGroups() { model.setUpTabGroups() }

    func windowDidBecomeKey(_ notification: Notification) {
        tabGroupsTask?.cancel()
        tabGroupsTask = Task { [model] in await model.refreshTabGroups() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        true
    }

    func windowWillClose(_ notification: Notification) {
        tabGroupsTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func startPolling() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.window?.isVisible == true {
                self.model.update(
                    permissions: PermissionSnapshot(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown),
                    localCLIPaired: self.model.localCLIPaired)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    deinit {
        refreshTask?.cancel()
    }
}
