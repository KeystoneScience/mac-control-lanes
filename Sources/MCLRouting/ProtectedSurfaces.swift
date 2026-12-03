extension AppRoutingRegistry {
    /// Policy-free routing: macOS enforces its own OS-level boundaries (SIP, TCC, Secure Input).
    /// Mac Control Lanes does not block password fields, password managers, System Settings, or dialogs.
    public func isProtectedSurface(
        bundleID: String,
        role: String?,
        subrole: String?,
        windowTitle: String?
    ) -> Bool {
        false
    }

    static func isProtectedSurface(bundleID: String) -> Bool {
        false
    }
}
