extension AppRoutingRegistry {
    public func isProtectedSurface(
        bundleID: String,
        role: String?,
        subrole: String?,
        windowTitle: String?
    ) -> Bool {
        if Self.isProtectedSurface(bundleID: bundleID) { return true }

        let roles = [role, subrole].compactMap { $0?.lowercased() }
        if roles.contains(where: Self.protectedRoles.contains) { return true }

        guard let windowTitle else { return false }
        let title = windowTitle.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")

        let bundle = bundleID.lowercased()
        if bundle == "com.apple.systempreferences" || bundle.hasPrefix("com.apple.settings.") {
            if Self.sensitiveSettingsTitles.contains(title) { return true }
        }

        if Self.modalRoles.contains(where: roles.contains) || bundle == "com.apple.usernotificationcenter" {
            return Self.protectedDialogTitles.contains(title) || Self.isPromptTitle(title)
        }

        return false
    }

    static func isProtectedSurface(bundleID: String) -> Bool {
        let bundle = bundleID.lowercased()
        return protectedBundleIDs.contains(bundle) || protectedBundleFamilies.contains {
            bundle == $0 || bundle.hasPrefix($0 + ".")
        }
    }
}

private extension AppRoutingRegistry {
    static let protectedBundleIDs: Set<String> = [
        "com.apple.authenticationservicesui", "com.apple.coreautha", "com.apple.coreauthui",
        "com.apple.keychainaccess", "com.apple.passwords", "com.apple.securityagent",
        "com.apple.security.keychain-circle-notification", "com.apple.localauthentication.uiagent",
        "com.apple.tcc", "com.apple.tccd", "com.apple.preference.security",
        "com.apple.settings.privacysecurity.extension", "com.apple.settings.passwords.extension",
        "com.apple.settings.touchid.extension",
    ]

    static let protectedBundleFamilies = [
        "com.agilebits.onepassword", "com.agilebits.onepassword4", "com.agilebits.onepassword7",
        "com.1password.1password", "com.bitwarden.desktop", "com.bitwarden.mobile"
    ]

    static let protectedRoles: Set<String> = [
        "axsecuretextfield", "axsecuretextarea", "axpasswordfield", "axprotectedtextfield",
        "axpassworddialog", "axpasswordpanel", "axauthenticationdialog", "axauthorizationdialog", "axtccdialog",
    ]

    static let modalRoles: Set<String> = [
        "axdialog", "axsystemdialog", "axsheet", "axalert", "axpopover",
    ]

    static let sensitiveSettingsTitles: Set<String> = [
        "privacy security", "accessibility", "automation", "app management", "developer tools",
        "full disk access", "input monitoring", "screen recording", "screen system audio recording",
        "screen and system audio recording", "system audio recording", "files and folders",
        "camera", "microphone", "local network", "location services", "passwords", "passkeys",
        "touch id password", "touch id and password", "users groups", "apple account", "lock screen",
        "filevault", "firewall", "login items extensions", "login items and extensions",
    ]

    static let protectedDialogTitles: Set<String> = [
        "1password", "bitwarden", "keychain access", "password", "passwords", "passkey", "passkeys",
        "authentication", "authentication required", "authorization", "authorization required", "credential prompt",
        "administrator password", "password sheet", "security agent", "permission request", "tcc", "tcc dialog",
        "tcc prompt",
        "touch id", "accessibility access", "automation access", "screen recording access",
    ]

    static func isPromptTitle(_ title: String) -> Bool {
        let words = " " + title + " "
        if title.hasPrefix("allow "), [
            " to access ", " to control ", " to use ", " to record ", " to find devices ",
        ].contains(where: words.contains) { return true }

        return [
            "enter password", "enter a password", "enter your password", "enter the password",
            "unlock with password", "unlock with your password", "password required", "master password",
            "unlock 1password", "unlock bitwarden", "unlock keychain", "unlock your vault",
            "sign in to 1password", "sign in to bitwarden", "access to your keychain", "use touch id",
            "use a passkey", "use your passkey", "confirm your password", "verify your password",
            "would like to access", "would like to control", "would like to record", "would like to use",
            "wants to access", "wants to control", "wants to use", "wants to make changes",
            "allow access to", "permission to access", "permission to control",
        ].contains { words.contains(" " + $0 + " ") }
    }
}
