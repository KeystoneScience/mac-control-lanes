import MCLContracts

public struct AppRoutingRegistry: AppRouterProtocol {
    public enum BrowserSurface: Sendable {
        case page
        case nativeChrome
    }

    public init() {}

    public func supportedBundleIDs() -> [String] {
        Self.bundleIDs
    }

    public func route(bundleID: String, intent: DesktopIntent) -> AppRouteDecision {
        route(bundleID: bundleID, intent: intent, browserSurface: .page)
    }

    public func route(
        bundleID: String,
        intent: DesktopIntent,
        browserSurface: BrowserSurface
    ) -> AppRouteDecision {
        let rule: Rule
        if Self.isProtectedSurface(bundleID: bundleID) {
            rule = Rule(.blocked, "Protected application; authentication or credential access requires a separate authorized lane.")
        } else if browserSurface == .nativeChrome, Self.browserIDs.contains(bundleID.lowercased()) {
            rule = Rule(.browserChrome, "Use qualified AX/window control only on verified native browser chrome, never on page content.")
        } else {
            rule = Self.rules[bundleID.lowercased()] ?? Self.fallback
        }

        return AppRouteDecision(
            bundleID: bundleID,
            intent: intent,
            preferredTiers: rule.policy.tiers(for: intent),
            preferSelectedText: intent == .type && rule.preferSelectedText,
            requiresExplicitSendApproval: rule.requiresExplicitSendApproval,
            notes: rule.notes
        )
    }
}

private extension AppRoutingRegistry {
    struct Rule: Sendable {
        let policy: TierPolicy
        let notes: String
        let preferSelectedText: Bool
        let requiresExplicitSendApproval: Bool

        init(
            _ policy: TierPolicy,
            _ notes: String,
            preferSelectedText: Bool = false,
            requiresExplicitSendApproval: Bool = false
        ) {
            self.policy = policy
            self.notes = notes
            self.preferSelectedText = preferSelectedText
            self.requiresExplicitSendApproval = requiresExplicitSendApproval
        }
    }

    struct TierPolicy: Sendable {
        let observe: [DispatchTier]
        let launch: [DispatchTier]
        let action: [DispatchTier]
        let type: [DispatchTier]
        let press: [DispatchTier]
        let setValue: [DispatchTier]
        let selectText: [DispatchTier]
        let gesture: [DispatchTier]

        init(
            observe: [DispatchTier] = [.documentCommand, .accessibility],
            launch: [DispatchTier] = [.documentCommand],
            action: [DispatchTier] = [.accessibility, .controlledForeground],
            type: [DispatchTier] = [],
            press: [DispatchTier] = [],
            setValue: [DispatchTier] = [],
            selectText: [DispatchTier] = [],
            gesture: [DispatchTier] = []
        ) {
            self.observe = observe
            self.launch = launch
            self.action = action
            self.type = type
            self.press = press
            self.setValue = setValue
            self.selectText = selectText
            self.gesture = gesture
        }

        func tiers(for intent: DesktopIntent) -> [DispatchTier] {
            switch intent {
            case .observe: observe.filter { $0 != .controlledForeground }
            case .launch: launch.filter { $0 != .controlledForeground }
            case .click, .scroll, .menu, .ax: action
            case .type: type
            case .press: press
            case .setValue: setValue
            case .selectText: selectText
            case .drag, .hover: gesture
            }
        }

        static let nativeText = TierPolicy(
            type: [.accessibility, .controlledForeground], press: [.controlledForeground],
            selectText: [.accessibility], gesture: [.controlledForeground]
        )
        static let documentText = TierPolicy(
            type: [.documentCommand, .accessibility, .controlledForeground], press: [.controlledForeground],
            selectText: [.accessibility], gesture: [.controlledForeground]
        )
        static let notes = TierPolicy(
            type: [.accessibility, .controlledForeground], press: [.controlledForeground],
            selectText: [.accessibility], gesture: [.controlledForeground]
        )
        static let browserPage = TierPolicy(
            observe: [.documentCommand], action: [.documentCommand], type: [.documentCommand],
            press: [.documentCommand], setValue: [.documentCommand], selectText: [.documentCommand],
            gesture: [.documentCommand]
        )
        static let browserChrome = TierPolicy(
            observe: [.accessibility], action: [.accessibility], type: [.accessibility],
            selectText: [.accessibility]
        )
        static let composer = TierPolicy(type: [.controlledForeground], press: [.controlledForeground])
        static let terminal = TierPolicy(type: [.documentCommand], press: [.documentCommand])
        static let editor = TierPolicy(
            type: [.documentCommand], press: [.controlledForeground], gesture: [.controlledForeground]
        )
        static let service = TierPolicy(action: [.documentCommand, .accessibility], type: [.documentCommand])
        static let readOnly = TierPolicy(action: [])
        static let blocked = TierPolicy(observe: [], launch: [], action: [])

        static let fallback: TierPolicy = {
            let qualifiedUI: [DispatchTier] = [.accessibility, .pidQuartz, .controlledForeground]
            return TierPolicy(
                observe: [.accessibility], launch: [.accessibility], action: qualifiedUI,
                type: qualifiedUI, press: qualifiedUI, setValue: qualifiedUI,
                selectText: qualifiedUI, gesture: qualifiedUI
            )
        }()
    }

    static let fallback = Rule(
        .fallback,
        "Unknown app: qualify each operation on an exact target. Use PID Quartz only when qualified and foreground only with permission. Launch is a nonactivating readiness check."
    )

    static let browserIDs: Set<String> = ["com.apple.safari", "com.google.chrome"]
    static let entries: [(String, Rule)] = [
        ("com.apple.Notes", Rule(
            .notes,
            "Bind the stable note ID, not the title. Type via qualified AXSelectedText at the checked selection and verify committed content on the same note ID. Never overwrite rich text with AXValue; defer locked notes or edits without proven fidelity.",
            preferSelectedText: true
        )),
        ("com.apple.Safari", Rule(
            .browserPage,
            "Use an owned Safari WebDriver window or an authorized exact-tab Apple Event. No generic CDP or automatic native fallback."
        )),
        ("com.google.Chrome", Rule(
            .browserPage,
            "Route DOM operations through the Chrome CDP browser lane for a dedicated profile, or the authorized paired extension for real Chrome. Bind the owned tab, frame and document; never fall back to native AX for DOM."
        )),
        ("com.apple.MobileSMS", Rule(
            .composer,
            "Read by exact chat ID through the Messages connector. No background composer typing. Sending is a separately approved command to the exact chat or recipient; reconcile uncertain delivery before any retry.",
            requiresExplicitSendApproval: true
        )),
        ("com.apple.mail", Rule(
            .composer,
            "Use the mailbox connector or exact-message Apple Events and prepare unsent drafts separately. Bind sender and recipients, require explicit send approval and reconcile uncertain delivery before any retry.",
            requiresExplicitSendApproval: true
        )),
        ("com.apple.finder", Rule(
            .nativeText,
            "Prefer the scoped filesystem or exact-item Apple Events for file operations. Only use qualified AX for Finder UI; never infer the target from the front-window selection."
        )),
        ("com.apple.Terminal", Rule(
            .terminal,
            "Use a managed PTY or qualified Terminal Apple Events on an exact owned tab. Verify the command by output or exit marker, not scrollback AXValue."
        )),
        ("com.googlecode.iterm2", Rule(
            .terminal,
            "Use a managed PTY or the authorized iTerm2 session API with an exact session ID and verify application output. Never send through the terminal grid AXValue."
        )),
        ("com.microsoft.VSCode", Rule(
            .editor,
            "Prefer an owned file or approved editor extension bound to document URI and version. Do not edit Monaco through AXValue or overwrite a dirty buffer."
        )),
        ("com.todesktop.230313mzl4w4u92", Rule(
            .editor,
            "Use an owned file or an extension qualified for this Cursor build. No assumption of VS Code parity, Monaco AXValue writes or implicit AI composer access."
        )),
        ("com.tinyspeck.slackmacgap", Rule(
            .service,
            "Use the authorized Slack API or an owned web tab. AX is for qualified native controls, not the renderer composer. Sending is not a fallback for drafting."
        )),
        ("com.hnc.Discord", Rule(
            .readOnly,
            "Use a scoped official bot API for authorized bot operations. No normal-user-account UI automation; AX observation only when expressly authorized and permitted."
        )),
        ("us.zoom.xos", Rule(
            .nativeText,
            "Use only qualified exact-window/native-control routes. Verify meeting identity and treat joining, microphone, camera and recording changes as separate authorized operations."
        )),
        ("com.linear", Rule(
            .service,
            "Prefer scoped Linear GraphQL operations with an exact issue ID or an owned web tab; do not treat AX or virtualized lists as the model of record."
        )),
        ("com.apple.systempreferences", Rule(
            .readOnly,
            "Read via a supported per-setting query or bounded AX on a non-sensitive pane. No generic UI writes, protected-setting changes or permission grants."
        )),
        ("com.apple.Preview", Rule(
            .nativeText,
            "Prefer PDFKit on a verified owned copy for supported document operations. AX is for qualified controls, not PDF canvas values, signing or protected document prompts."
        )),
        ("com.apple.iCal", Rule(
            .documentText,
            "Prefer authorized EventKit or qualified exact-event Apple Events. Bind calendar, event and recurrence scope; write-only access does not establish readback."
        )),
        ("com.apple.reminders", Rule(
            .documentText,
            "Prefer authorized EventKit with exact list and reminder IDs and verify by re-fetching. Do not resolve an item by a smart-list title."
        )),
        ("com.apple.dt.Xcode", Rule(
            .editor,
            "Prefer owned workspace files when there is no dirty-buffer conflict. Bound AX to qualified native controls and do not infer the target from the active editor."
        )),
        ("com.apple.TextEdit", Rule(
            .documentText,
            "Prefer owned files with preserved format or a qualified exact document. For live selections use AXSelectedText and verify the committed edit; never replace a dirty or rich document wholesale.",
            preferSelectedText: true
        )),
    ]

    static let bundleIDs = entries.map { $0.0 }.sorted()
    static let rules = Dictionary(uniqueKeysWithValues: entries.map { ($0.0.lowercased(), $0.1) })
}
