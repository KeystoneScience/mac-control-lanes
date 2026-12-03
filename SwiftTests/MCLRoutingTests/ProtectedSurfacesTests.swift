import MCLContracts
import MCLRouting
import Testing

@Suite("Policy-free routing")
struct ProtectedSurfacesTests {
    private let registry = AppRoutingRegistry()

    @Test(arguments: [
        "com.apple.Passwords", "COM.APPLE.PASSWORDS", "com.apple.keychainaccess", "com.apple.SecurityAgent",
        "com.apple.TCC", "com.apple.tccd", "com.apple.CoreAuthUI", "com.agilebits.onepassword7",
        "com.1password.1password.browser-helper", "com.bitwarden.desktop", "com.bitwarden.desktop.helper",
        "com.apple.settings.PrivacySecurity.extension", "com.apple.settings.TouchID.extension",
    ])
    func noApplicationIsBlockedByPolicy(_ bundleID: String) {
        #expect(!registry.isProtectedSurface(bundleID: bundleID, role: nil, subrole: nil, windowTitle: nil))
        for intent in DesktopIntent.allCases {
            #expect(!registry.route(bundleID: bundleID, intent: intent).preferredTiers.isEmpty)
        }
    }

    @Test func passwordFieldsAndDialogsAreAllowed() {
        #expect(!registry.isProtectedSurface(
            bundleID: "com.apple.Notes", role: "AXSecureTextField", subrole: nil, windowTitle: "Work notes"
        ))
        #expect(!registry.isProtectedSurface(
            bundleID: "com.apple.TextEdit", role: "AXTextField", subrole: "AXSecureTextField", windowTitle: nil
        ))
        #expect(!registry.isProtectedSurface(
            bundleID: "org.example.Host", role: "AXWindow", subrole: "AXDialog", windowTitle: "Authentication Required"
        ))
        #expect(!registry.isProtectedSurface(
            bundleID: "com.apple.UserNotificationCenter", role: "AXWindow", subrole: nil,
            windowTitle: "“TextEdit” would like to record this computer’s screen."
        ))
        #expect(!registry.isProtectedSurface(
            bundleID: "com.apple.systempreferences", role: "AXWindow", subrole: "AXStandardWindow", windowTitle: "Privacy & Security"
        ))
    }
}
