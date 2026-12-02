import MCLContracts
import MCLRouting
import Testing

private let nativeApps = [
    "com.apple.Notes", "com.apple.MobileSMS", "com.apple.mail", "com.apple.finder", "com.apple.Terminal",
    "com.googlecode.iterm2", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.tinyspeck.slackmacgap",
    "com.hnc.Discord", "us.zoom.xos", "com.linear", "com.apple.Preview", "com.apple.iCal", "com.apple.reminders",
    "com.apple.dt.Xcode", "com.apple.TextEdit",
]
private let browsers = ["com.apple.Safari", "com.google.Chrome"]

@Suite("App routing registry") struct AppRoutingRegistryTests {
    let registry = AppRoutingRegistry()

    @Test func knownAppsRemainDiscoverable() {
        #expect(registry.supportedBundleIDs() == (nativeApps + browsers + ["com.apple.systempreferences"]).sorted())
    }

    @Test(arguments: nativeApps + browsers + ["com.apple.systempreferences", "org.example.Unknown", "COM.APPLE.NOTES"])
    func ordinaryAppsUseQualifiedBackgroundRoutesBeforeForeground(_ bundle: String) {
        for intent in DesktopIntent.allCases {
            let result = registry.route(bundleID: bundle, intent: intent)
            let selection = intent == .type && ["com.apple.notes", "com.apple.textedit"].contains(bundle.lowercased())
            let expected: [DispatchTier] = switch intent {
            case .launch, .observe: [.documentCommand, .accessibility]
            case .click, .ax, .menu, .scroll: [.accessibility, .pidQuartz, .controlledForeground]
            case .type where selection: [.accessibility, .controlledForeground]
            case .type, .setValue: [.documentCommand, .accessibility, .controlledForeground]
            case .press: [.documentCommand, .controlledForeground]
            case .selectText: [.accessibility, .controlledForeground]
            case .drag, .hover: [.pidQuartz, .controlledForeground]
            }
            #expect(result.preferredTiers == expected)
            #expect(result.bundleID == bundle && result.intent == intent)
            #expect(result.preferSelectedText == selection)
            #expect(!result.requiresExplicitSendApproval)
        }
    }
}
