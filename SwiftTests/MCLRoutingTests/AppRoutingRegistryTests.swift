import MCLContracts
import MCLRouting
import Testing

private struct AppExpectation: Sendable, CustomTestStringConvertible {
    let bundleID: String
    let click: [DispatchTier]
    let type: [DispatchTier]
    let press: [DispatchTier]
    let observe: [DispatchTier]
    let launch: [DispatchTier]

    var testDescription: String { bundleID }

    init(
        _ bundleID: String,
        _ click: [DispatchTier],
        _ type: [DispatchTier],
        _ press: [DispatchTier],
        _ observe: [DispatchTier],
        _ launch: [DispatchTier] = [.documentCommand]
    ) {
        self.bundleID = bundleID
        self.click = click
        self.type = type
        self.press = press
        self.observe = observe
        self.launch = launch
    }
}

private let nativeAction: [DispatchTier] = [.accessibility, .controlledForeground]
private let foreground: [DispatchTier] = [.controlledForeground]
private let ax: [DispatchTier] = [.accessibility]
private let command: [DispatchTier] = [.documentCommand]
private let commandThenAX: [DispatchTier] = [.documentCommand, .accessibility]
private let commandThenNative: [DispatchTier] = [.documentCommand, .accessibility, .controlledForeground]

private let apps: [AppExpectation] = [
    .init("com.apple.Notes", nativeAction, nativeAction, foreground, commandThenAX),
    .init("com.apple.Safari", command, command, command, command),
    .init("com.google.Chrome", command, command, command, command),
    .init("com.apple.MobileSMS", nativeAction, foreground, foreground, commandThenAX),
    .init("com.apple.mail", nativeAction, foreground, foreground, commandThenAX),
    .init("com.apple.finder", nativeAction, nativeAction, foreground, commandThenAX),
    .init("com.apple.Terminal", nativeAction, command, command, commandThenAX),
    .init("com.googlecode.iterm2", nativeAction, command, command, commandThenAX),
    .init("com.microsoft.VSCode", nativeAction, command, foreground, commandThenAX),
    .init("com.todesktop.230313mzl4w4u92", nativeAction, command, foreground, commandThenAX),
    .init("com.tinyspeck.slackmacgap", commandThenAX, command, [], commandThenAX),
    .init("com.hnc.Discord", [], [], [], commandThenAX),
    .init("us.zoom.xos", nativeAction, nativeAction, foreground, commandThenAX),
    .init("com.linear", commandThenAX, command, [], commandThenAX),
    .init("com.apple.systempreferences", [], [], [], commandThenAX),
    .init("com.apple.Preview", nativeAction, nativeAction, foreground, commandThenAX),
    .init("com.apple.iCal", nativeAction, commandThenNative, foreground, commandThenAX),
    .init("com.apple.reminders", nativeAction, commandThenNative, foreground, commandThenAX),
    .init("com.apple.dt.Xcode", nativeAction, command, foreground, commandThenAX),
    .init("com.apple.TextEdit", nativeAction, commandThenNative, foreground, commandThenAX),
]

@Suite("App routing registry")
struct AppRoutingRegistryTests {
    private let registry = AppRoutingRegistry()

    @Test func registersExactlyTheRequestedApps() {
        let router: any AppRouterProtocol = registry
        #expect(router.supportedBundleIDs() == apps.map(\.bundleID).sorted())
    }

    @Test(arguments: apps)
    private func ordersTiersByAppAndIntent(_ app: AppExpectation) {
        let expectations: [(DesktopIntent, [DispatchTier])] = [
            (.click, app.click), (.type, app.type), (.press, app.press),
            (.observe, app.observe), (.launch, app.launch),
        ]
        for (intent, tiers) in expectations {
            let decision = registry.route(bundleID: app.bundleID, intent: intent)
            #expect(decision.bundleID == app.bundleID)
            #expect(decision.intent == intent)
            #expect(decision.preferredTiers == tiers)
            #expect(decision.notes?.isEmpty == false)
        }
    }

    @Test(arguments: apps.map(\.bundleID) + ["org.example.Unknown", "com.apple.Passwords"],
          [DesktopIntent.observe, .launch])
    func observationAndLaunchNeverUseForeground(_ bundleID: String, _ intent: DesktopIntent) {
        for surface in [AppRoutingRegistry.BrowserSurface.page, .nativeChrome] {
            let decision = registry.route(bundleID: bundleID, intent: intent, browserSurface: surface)
            #expect(!decision.preferredTiers.contains(.controlledForeground))
        }
    }

    @Test(arguments: DesktopIntent.allCases)
    func unknownAppUsesConservativeOrder(_ intent: DesktopIntent) {
        let decision = registry.route(bundleID: "org.example.Unknown", intent: intent)
        let expected: [DispatchTier] = switch intent {
        case .observe, .launch: [.accessibility]
        default: [.accessibility, .pidQuartz, .controlledForeground]
        }
        #expect(decision.preferredTiers == expected)
        #expect(!decision.preferSelectedText)
        #expect(!decision.requiresExplicitSendApproval)
    }

    @Test func notesUsesCheckedSelectionAndForbidsWholeValueOverwrite() {
        let typing = registry.route(bundleID: "com.apple.Notes", intent: .type)
        #expect(typing.preferSelectedText)
        #expect(typing.preferredTiers == [.accessibility, .controlledForeground])
        #expect(typing.notes?.contains("stable note ID") == true)
        #expect(typing.notes?.contains("same note ID") == true)
        #expect(typing.notes?.contains("AXSelectedText") == true)
        #expect(registry.route(bundleID: "com.apple.Notes", intent: .setValue).preferredTiers.isEmpty)
        #expect(!registry.route(bundleID: "com.apple.Notes", intent: .observe).preferSelectedText)
    }

    @Test(arguments: ["com.apple.MobileSMS", "com.apple.mail"], DesktopIntent.allCases)
    func sendApprovalIsNotLostWhenIntentChanges(_ bundleID: String, _ intent: DesktopIntent) {
        #expect(registry.route(bundleID: bundleID, intent: intent).requiresExplicitSendApproval)
    }

    @Test(arguments: ["com.google.Chrome", "com.apple.Safari"],
          [DesktopIntent.click, .type, .observe])
    func nativeBrowserChromeIsSeparateFromPageRouting(_ bundleID: String, _ intent: DesktopIntent) {
        let page = registry.route(bundleID: bundleID, intent: intent, browserSurface: .page)
        let native = registry.route(bundleID: bundleID, intent: intent, browserSurface: .nativeChrome)
        #expect(page.preferredTiers == [.documentCommand])
        #expect(native.preferredTiers == [.accessibility])
        #expect(native.notes?.contains("never on page content") == true)
    }

    @Test func chromePrefersCDPAndSafariUsesWebDriver() {
        #expect(registry.route(bundleID: "com.google.Chrome", intent: .type).notes?.contains("Chrome CDP") == true)
        #expect(registry.route(bundleID: "com.apple.Safari", intent: .type).notes?.contains("Safari WebDriver") == true)
    }

    @Test func caseInsensitiveLookupPreservesSuppliedIdentity() {
        let decision = registry.route(bundleID: "COM.APPLE.NOTES", intent: .type)
        #expect(decision.bundleID == "COM.APPLE.NOTES")
        #expect(decision.preferSelectedText)
    }
}
