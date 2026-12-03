import ApplicationServices
import MCLContracts

public struct PermissionProbe: Sendable {
    private let provider: @Sendable () -> PermissionSnapshot

    public init(provider: @escaping @Sendable () -> PermissionSnapshot) { self.provider = provider }

    public init(clipboard: ClipboardPolicy = .readWrite) {
        self.init {
            PermissionSnapshot(accessibility: AXIsProcessTrusted() ? .granted : .denied,
                               screenRecording: CGPreflightScreenCaptureAccess() ? .granted : .denied,
                               eventSynthesis: CGPreflightPostEventAccess() ? .granted : .denied,
                               automation: .unknown, clipboard: clipboard)
        }
    }

    public func currentPermissions() -> PermissionSnapshot { provider() }
}
