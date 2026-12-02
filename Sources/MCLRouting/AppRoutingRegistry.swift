import MCLContracts

public struct AppRoutingRegistry: AppRouterProtocol {
    public enum BrowserSurface: Sendable {
        case page
        case nativeChrome
    }

    public init() {}

    public func supportedBundleIDs() -> [String] {
        ["com.apple.Notes", "com.apple.Safari", "com.google.Chrome", "com.apple.MobileSMS", "com.apple.mail",
         "com.apple.finder", "com.apple.Terminal", "com.googlecode.iterm2", "com.microsoft.VSCode",
         "com.todesktop.230313mzl4w4u92", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "us.zoom.xos",
         "com.linear", "com.apple.systempreferences", "com.apple.Preview", "com.apple.iCal", "com.apple.reminders",
         "com.apple.dt.Xcode", "com.apple.TextEdit"].sorted()
    }

    public func route(bundleID: String, intent: DesktopIntent) -> AppRouteDecision {
        route(bundleID: bundleID, intent: intent, browserSurface: .page)
    }

    public func route(bundleID: String, intent: DesktopIntent, browserSurface: BrowserSurface) -> AppRouteDecision {
        let bundle = bundleID.lowercased()
        let selectedText = intent == .type && ["com.apple.notes", "com.apple.textedit"].contains(bundle)
        let tiers: [DispatchTier]
        let notes: String
        if Self.isProtectedSurface(bundleID: bundle) {
            tiers = []
            notes = "Use the authorized credential or system permission flow."
        } else {
            tiers = switch intent {
            case .observe, .launch: [.documentCommand, .accessibility]
            case .click, .scroll, .menu, .ax: [.accessibility, .pidQuartz, .controlledForeground]
            case .type where selectedText: [.accessibility, .controlledForeground]
            case .type, .setValue: [.documentCommand, .accessibility, .controlledForeground]
            case .press: [.documentCommand, .controlledForeground]
            case .selectText: [.accessibility, .controlledForeground]
            case .drag, .hover: [.pidQuartz, .controlledForeground]
            }
            notes = selectedText ? "Prefer AXSelectedText at the verified selection." : "Use the first qualified tier for the exact target."
        }
        return AppRouteDecision(bundleID: bundleID, intent: intent, preferredTiers: tiers, preferSelectedText: selectedText, notes: notes)
    }
}
