import MCLContracts
import MCLRouting
import Testing

@Suite("Protected surfaces")
struct ProtectedSurfacesTests {
    private let registry = AppRoutingRegistry()

    @Test(arguments: [
        "com.apple.Passwords", "COM.APPLE.PASSWORDS", "com.apple.keychainaccess", "com.apple.SecurityAgent",
        "com.apple.TCC", "com.apple.tccd", "com.apple.CoreAuthUI", "com.agilebits.onepassword7",
        "com.1password.1password.browser-helper", "com.bitwarden.desktop", "com.bitwarden.desktop.helper",
        "com.apple.settings.PrivacySecurity.extension", "com.apple.settings.TouchID.extension",
    ])
    func protectedApplicationsAreBlockedWithoutWindowMetadata(_ bundleID: String) {
        #expect(registry.isProtectedSurface(bundleID: bundleID, role: nil, subrole: nil, windowTitle: nil))
        for intent in DesktopIntent.allCases {
            #expect(registry.route(bundleID: bundleID, intent: intent).preferredTiers.isEmpty)
        }
    }

    @Test func secureFieldsAreProtectedAsRoleOrSubrole() {
        #expect(registry.isProtectedSurface(
            bundleID: "com.apple.Notes", role: "AXSecureTextField", subrole: nil, windowTitle: "Work notes"
        ))
        #expect(registry.isProtectedSurface(
            bundleID: "com.apple.TextEdit", role: "AXTextField", subrole: "AXSecureTextField", windowTitle: nil
        ))
    }

    @Test(arguments: [
        "Authentication Required", "Enter your password to continue", "Unlock 1Password", "Bitwarden",
        "Credential Prompt", "Use Touch ID to unlock", "TCC Prompt",
        "“TextEdit” would like to access files in your Documents folder.",
        "“Notes” wants to control “System Events”.",
        "Allow “Chrome” to find devices on local networks?",
    ])
    func detectsCredentialSheetsAndPermissionDialogs(_ title: String) {
        #expect(registry.isProtectedSurface(
            bundleID: "org.example.Host", role: "AXWindow", subrole: "AXDialog", windowTitle: title
        ))
        #expect(registry.isProtectedSurface(
            bundleID: "org.example.Host", role: "AXSheet", subrole: nil, windowTitle: title
        ))
    }

    @Test func detectsSystemPromptWithoutDialogRole() {
        #expect(registry.isProtectedSurface(
            bundleID: "com.apple.UserNotificationCenter", role: "AXWindow", subrole: nil,
            windowTitle: "“TextEdit” would like to record this computer’s screen."
        ))
        #expect(registry.isProtectedSurface(
            bundleID: "com.apple.Notes", role: "AXWindow", subrole: "AXAuthenticationDialog", windowTitle: nil
        ))
    }

    @Test(arguments: ["Privacy & Security", "Screen & System Audio Recording", "Full Disk Access", "Touch ID & Password"])
    func detectsSensitiveSettingsPanes(_ title: String) {
        #expect(registry.isProtectedSurface(
            bundleID: "com.apple.systempreferences", role: "AXWindow", subrole: "AXStandardWindow", windowTitle: title
        ))
    }

    @Test(arguments: ["com.apple.Notes", "com.apple.TextEdit"],
          ["Untitled", "Password reset checklist", "Bitwarden", "Privacy & Security", "Authentication Required"])
    func ordinaryDocumentTitlesAreNotCredentialSurfaces(_ bundleID: String, _ title: String) {
        #expect(!registry.isProtectedSurface(
            bundleID: bundleID, role: "AXWindow", subrole: "AXStandardWindow", windowTitle: title
        ))
    }

    @Test func ordinaryModalAndSettingsDoNotTriggerGuard() {
        #expect(!registry.isProtectedSurface(
            bundleID: "com.apple.TextEdit", role: "AXSheet", subrole: nil, windowTitle: "Save Document"
        ))
        #expect(!registry.isProtectedSurface(
            bundleID: "com.apple.systempreferences", role: "AXWindow", subrole: nil, windowTitle: "Appearance"
        ))
        #expect(!registry.isProtectedSurface(
            bundleID: "com.bitwarden.desktop-lookalike", role: nil, subrole: nil, windowTitle: nil
        ))
    }
}
